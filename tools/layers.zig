//! Host checks for the kernel layer graph. Read sources relative to the
//! repository root and inspect Zig tokens without executing target code.
//! Imports in comments and diagnostic strings cannot affect the result.

const std = @import("std");
const mem = std.mem;
const fs = std.fs;
const testing = std.testing;

const Layer = enum(u8) { base, core, services, executive, personality, root, user };

fn layer(path: []const u8) !Layer {
    var fields = mem.tokenizeAny(u8, path, "/\\");
    const tree = fields.next() orelse return error.UnknownTree;
    if (mem.eql(u8, tree, "userspace")) return .user;
    if (mem.eql(u8, tree, "abi")) return .base;
    if (!mem.eql(u8, tree, "kernel")) return error.UnknownTree;
    const name = fields.next() orelse return error.UnknownTree;
    // Offline disk tools share layer 3 decoders with the mounted filesystems.
    if (mem.eql(u8, name, "disk_tools.zig") or mem.eql(u8, name, "fat_image.zig") or mem.eql(u8, name, "ext_image.zig")) return .executive;
    if (mem.endsWith(u8, name, ".zig") or mem.eql(u8, name, "tests") or mem.eql(u8, name, "startup")) return .root;
    const groups = [_][]const []const u8{
        &.{ "lib", "hal", "boot" },
        &.{"core"},
        &.{ "memory", "objects", "ipc" },
        &.{ "drivers", "fs", "process", "tty", "net" },
        &.{"syscalls"},
    };
    for (groups, 0..) |group, index| {
        for (group) |dir| if (mem.eql(u8, name, dir)) return @fromBackingInt(@intCast(index));
    }
    return error.UnknownLayer;
}

fn isGuestTest(path: []const u8) bool {
    var parts = mem.tokenizeAny(u8, path, "/\\");
    return mem.eql(u8, parts.next() orelse "", "userspace") and mem.eql(u8, parts.next() orelse "", "tests");
}

fn checkPath(path: []const u8, from: Layer, name: []const u8) !void {
    if (!mem.endsWith(u8, name, ".zig")) {
        // App and SDK modules are provided by the user build graph.
        if (from == .user) {
            for ([_][]const u8{ "std", "cater_abi", "app", "cater" }) |pkg|
                if (mem.eql(u8, pkg, name)) return;
            return error.KernelImport;
        }
        return;
    }
    const dest = try fs.path.resolveAlloc(testing.allocator, &.{ fs.path.dirname(path) orelse ".", name });
    defer testing.allocator.free(dest);
    const to = try layer(dest);
    if ((from == .user) != (to == .user)) return error.KernelImport;
    if (from == .user and !isGuestTest(path) and isGuestTest(dest)) return error.TestImport;
    if (@backingInt(to) > @backingInt(from)) return error.UpwardImport;
}

fn checkFile(path: []const u8, bytes: [:0]const u8) !void {
    const from = try layer(path);
    var lexer = std.zig.Tokenizer.init(bytes);
    while (true) {
        const token = lexer.next();
        switch (token.tag) {
            .eof => return,
            .identifier => {
                if (from == .core or from == .services or from == .personality or (from == .executive and mem.indexOf(u8, path, "drivers") == null)) {
                    var look = lexer;
                    if (!mem.eql(u8, bytes[token.loc.start..token.loc.end], "builtin")) continue;
                    for ([_][]const u8{ ".", "cpu", ".", "arch" }) |want| {
                        const t = look.next();
                        if (!mem.eql(u8, bytes[t.loc.start..t.loc.end], want)) break;
                    } else return error.ArchitectureLeak;
                }
            },
            .builtin => {
                if (!mem.eql(u8, bytes[token.loc.start..token.loc.end], "@import")) continue;
                if (lexer.next().tag != .l_paren) return error.MissingImport;
                const arg = lexer.next();
                if (arg.tag != .string_literal) return error.MissingImport;
                const name = try std.zig.string_literal.parseAlloc(testing.allocator, bytes[arg.loc.start..arg.loc.end]);
                defer testing.allocator.free(name);
                try checkPath(path, from, name);
            },
            else => {},
        }
    }
}

test "production sources respect kernel layering and userspace isolation" {
    const io = testing.io;
    const alloc = testing.allocator;
    for ([_][]const u8{ "abi", "kernel", "userspace" }) |tree| {
        const dir = try std.Io.Dir.cwd().openDir(io, tree, .{ .iterate = true });
        defer dir.close(io);
        var walker = try dir.walk(alloc);
        defer walker.deinit();
        while (try walker.next(io)) |entry| {
            if (entry.kind != .file or !mem.endsWith(u8, entry.basename, ".zig")) continue;
            const path = try fs.path.join(alloc, &.{ tree, entry.path });
            defer alloc.free(path);
            const bytes = try entry.dir.readFileAllocOptions(io, entry.basename, alloc, .unlimited, .of(u8), 0);
            defer alloc.free(bytes);
            checkFile(path, bytes) catch |err| {
                std.debug.print("Dependency check failed in {s} ({s})\n", .{ path, @errorName(err) });
                return err;
            };
        }
    }
}

test "reject upward imports and CPU switches but ignore comments and strings" {
    try testing.expectError(error.TestImport, checkFile("userspace/apps/cat.zig",
        \\const runner = @import("../tests/support.zig");
    ));
    try checkFile("kernel/tests/io.zig",
        \\const vfs = @import("../fs/vfs/mod.zig");
    );
    try testing.expectError(error.UpwardImport, checkFile("kernel/core/time.zig",
        \\const suite = @import("../tests/mod.zig");
    ));
    try checkFile("kernel/syscalls/native/mod.zig",
        \\const exit = @import("../../drivers/system/sifive_test.zig");
    );
    try testing.expectError(error.UpwardImport, checkFile("kernel/core/sched/test.zig",
        \\const vmo = @import("../../memory/vmo.zig");
    ));
    try testing.expectError(error.KernelImport, checkFile("userspace/sdk/test.zig",
        \\const task = @import("../../kernel/process/task.zig");
    ));
    try testing.expectError(error.ArchitectureLeak, checkFile("kernel/memory/test.zig",
        \\const cpu = builtin.cpu .arch;
    ));
    try checkFile("kernel/core/test.zig",
        \\// @import("../memory/foo.zig")
        \\const message = "builtin.cpu.arch";
        \\const addr = @import("../lib/addr.zig");
    );
}
