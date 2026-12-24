//! Host verification of the Cater import graph, including inactive CPU targets.
//! The walk owns an arena. Only literal Zig imports create edges, so comments,
//! fixtures and error strings cannot manufacture dependencies.

const std = @import("std");
const mem = std.mem;
const fs = std.fs;
const testing = std.testing;
const Path = []const u8;
const Layer = enum(u8) { base, core, services, executive, personality, root, abi, user, tools, build };

fn eq(a: Path, b: Path) bool {
    return mem.eql(u8, a, b);
}

fn under(path: Path, prefix: Path) bool {
    return mem.startsWith(u8, path, prefix);
}

fn layer(path: Path) !Layer {
    if (under(path, "userspace/")) return .user;
    if (under(path, "abi/")) return .abi;
    if (under(path, "tools/")) return .tools;
    if (under(path, "build/") or eq(path, "build.zig")) return .build;
    if (!under(path, "kernel/")) return error.UnknownTree;
    const name = mem.sliceTo(path["kernel/".len..], '/');
    if (eq(name, "main.zig") or eq(name, "host_tests.zig") or eq(name, "tests") or eq(name, "startup")) return .root;
    const groups = [_][]const Path{
        &.{ "lib", "hal", "boot" },
        &.{"core"},
        &.{ "memory", "objects", "ipc" },
        &.{ "drivers", "fs", "process", "tty", "net", "disk_formats.zig" },
        &.{"syscalls"},
    };
    for (groups, 0..) |group, index| {
        for (group) |dir| if (eq(name, dir)) return @fromBackingInt(@intCast(index));
    }
    return error.UnknownLayer;
}

fn checkRelative(path: Path, from: Layer, dest: Path) !void {
    const to = try layer(dest);
    switch (from) {
        .build => if (to != .build and to != .tools) return error.TargetImport,
        .tools, .abi => if (from != to) return error.TargetImport,
        .user => {
            if (to != .user) return error.KernelImport;
            if (!under(path, "userspace/tests/") and under(dest, "userspace/tests/")) return error.TestImport;
            if (eq(path, "userspace/host_tests.zig")) return;
            if (!eq(fs.path.dirnamePosix(path).?, fs.path.dirnamePosix(dest).?)) return error.UserModuleImport;
            if (mem.endsWith(u8, dest, "/host_tests.zig") or eq(dest, "userspace/sdk/entry.zig")) return error.EntryImport;
        },
        else => {
            if (@backingInt(to) > @backingInt(from)) return error.UpwardImport;
            if ((under(path, "kernel/syscalls/linux/") and under(dest, "kernel/syscalls/native/")) or
                (under(path, "kernel/syscalls/native/") and under(dest, "kernel/syscalls/linux/"))) return error.PersonalityImport;
            if (eq(dest, "kernel/host_tests.zig") or eq(dest, "kernel/main.zig") or eq(dest, "kernel/disk_formats.zig")) return error.EntryImport;
            if (under(dest, "kernel/tests/") and !under(path, "kernel/tests/") and
                !(eq(path, "kernel/main.zig") and eq(dest, "kernel/tests/mod.zig"))) return error.TestImport;
        },
    }
}

fn dependency(alloc: mem.Allocator, path: Path, from: Layer, name: Path) !?Path {
    if (mem.endsWith(u8, name, ".zig")) {
        if (mem.indexOfScalar(u8, name, '\\') != null) return error.NonPortableImport;
        const dest = try fs.path.resolveAllocPosix(alloc, &.{ fs.path.dirnamePosix(path) orelse ".", name });
        try checkRelative(path, from, dest);
        return dest;
    }
    if (eq(name, "std") or eq(name, "builtin")) return null;
    // Generated options have no source dependencies. Each named package
    // below maps to the root used by the build graph.
    switch (from) {
        .build => {},
        .abi => if (eq(name, "guest")) return null,
        .tools => {
            if (eq(name, "guest") or eq(name, "profile")) return null;
            if (eq(name, "disk_tools")) return "tools/disk/mod.zig";
            if (eq(name, "disk_formats") and under(path, "tools/disk/")) return "kernel/disk_formats.zig";
        },
        .user => {
            if (eq(name, "cater_abi")) return "abi/mod.zig";
            if (eq(name, "cater") and (!under(path, "userspace/sdk/") or eq(path, "userspace/sdk/entry.zig"))) return "userspace/sdk/cater.zig";
            // No program or SDK file may import the entry point.
            if (eq(name, "app") and eq(path, "userspace/sdk/entry.zig")) return null;
        },
        else => {
            if (eq(name, "build_options")) return null;
            if (eq(name, "cater_abi")) return "abi/mod.zig";
        },
    }
    return error.UnknownPackage;
}

fn cpuArch(bytes: Path, lexer: std.zig.Tokenizer) bool {
    var look = lexer;
    for ([_]Path{ ".", "cpu", ".", "arch" }) |want| {
        const t = look.next();
        if (!eq(bytes[t.loc.start..t.loc.end], want)) return false;
    }
    return true;
}

fn offline(path: Path) bool {
    return under(path, "abi/") or eq(path, "kernel/disk_formats.zig") or
        eq(path, "kernel/drivers/block/device.zig") or under(path, "kernel/fs/fat/") or
        under(path, "kernel/fs/ext/") or eq(path, "kernel/fs/block_journal.zig") or
        eq(path, "kernel/fs/runtime.zig") or eq(path, "kernel/fs/records.zig") or
        eq(path, "kernel/fs/vfs/timestamps.zig") or eq(path, "kernel/fs/vfs/notify_state.zig");
}

// Test every directory depth. Sibling folders can depend on each other
// through different files without any one file participating in a cycle.
fn component(path: Path, depth: usize) Path {
    var remaining = depth;
    for (path, 0..) |byte, index| {
        if (byte != '/') continue;
        remaining -= 1;
        if (remaining == 0) return path[0..index];
    }
    return path;
}

const Node = struct {
    imports: std.ArrayList(Path) = .empty,
    state: enum { fresh, visiting, done } = .fresh,
    checked_offline: bool = false,
};

const Graph = struct {
    alloc: mem.Allocator,
    files: std.StringHashMapUnmanaged(Node) = .empty,
    diagnostics: bool = false,

    fn scan(self: *Graph, path: Path, bytes: [:0]const u8) !void {
        const from = try layer(path);
        const node = try self.files.getOrPut(self.alloc, path);
        if (node.found_existing) return error.DuplicateFile;
        node.value_ptr.* = .{};
        const portable = from == .core or from == .services or from == .personality or
            (from == .executive and !under(path, "kernel/drivers/"));
        var lexer = std.zig.Tokenizer.init(bytes);
        while (true) {
            const token = lexer.next();
            switch (token.tag) {
                .eof => return,
                .identifier => {
                    if (!portable or !eq(bytes[token.loc.start..token.loc.end], "builtin")) continue;
                    if (cpuArch(bytes, lexer)) return error.ArchitectureLeak;
                },
                .builtin => {
                    if (!eq(bytes[token.loc.start..token.loc.end], "@import")) continue;
                    if (lexer.next().tag != .l_paren) return error.MissingImport;
                    const arg = lexer.next();
                    if (arg.tag != .string_literal) return error.MissingImport;
                    const name = try std.zig.string_literal.parseAlloc(self.alloc, bytes[arg.loc.start..arg.loc.end]);
                    if (lexer.next().tag != .r_paren) return error.MissingImport;
                    if (portable and eq(name, "builtin") and cpuArch(bytes, lexer)) return error.ArchitectureLeak;
                    const dep = dependency(self.alloc, path, from, name) catch |err| {
                        if (self.diagnostics) std.debug.print("{s} imports {s}: {s}\n", .{ path, name, @errorName(err) });
                        return err;
                    };
                    if (dep) |dest| try node.value_ptr.imports.append(self.alloc, dest);
                },
                else => {},
            }
        }
    }

    fn read(self: *Graph, dir: std.Io.Dir, name: Path, path: []u8) !void {
        mem.replaceScalar(u8, path, '\\', '/');
        const bytes = try dir.readFileAllocOptions(testing.io, name, testing.allocator, .unlimited, .of(u8), 0);
        defer testing.allocator.free(bytes);
        errdefer std.debug.print("Dependency check failed in {s}\n", .{path});
        try self.scan(path, bytes);
    }

    fn visit(self: *Graph, path: Path) !void {
        const node = self.files.getPtr(path) orelse return error.MissingSource;
        switch (node.state) {
            .done => return,
            .visiting => return error.ImportCycle,
            .fresh => node.state = .visiting,
        }
        for (node.imports.items) |dest| {
            self.visit(dest) catch |err| {
                if (self.diagnostics) std.debug.print("{s} -> {s}\n", .{ path, dest });
                return err;
            };
        }
        node.state = .done;
    }

    fn checkOffline(self: *Graph, path: Path) !void {
        if (!offline(path)) {
            if (self.diagnostics) std.debug.print("Offline disk code reaches {s}\n", .{path});
            return error.LiveKernelImport;
        }
        const node = self.files.getPtr(path) orelse return error.MissingSource;
        if (node.checked_offline) return;
        node.checked_offline = true;
        for (node.imports.items) |dest| try self.checkOffline(dest);
    }

    fn checkComponents(self: *Graph) !void {
        var depth: usize = 1;
        while (true) : (depth += 1) {
            var groups: Graph = .{ .alloc = self.alloc, .diagnostics = self.diagnostics };
            var entries = self.files.iterator();
            var collapsed = false;
            while (entries.next()) |entry| {
                const path = entry.key_ptr.*;
                const from = component(path, depth);
                if (from.len < path.len) collapsed = true;
                const group = try groups.files.getOrPut(self.alloc, from);
                if (!group.found_existing) group.value_ptr.* = .{};
                for (entry.value_ptr.imports.items) |dest| {
                    const to = component(dest, depth);
                    if (!eq(from, to)) try group.value_ptr.imports.append(self.alloc, to);
                }
            }
            // The file graph was already checked, including self-imports.
            if (!collapsed) return;
            try groups.validate();
        }
    }

    fn validate(self: *Graph) !void {
        var paths = self.files.keyIterator();
        while (paths.next()) |path| try self.visit(path.*);
    }
};

test "all source trees respect dependency direction, isolation and acyclic imports" {
    const io = testing.io;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var graph: Graph = .{ .alloc = arena.allocator(), .diagnostics = true };
    try graph.read(.cwd(), "build.zig", try graph.alloc.dupe(u8, "build.zig"));
    for ([_]Path{ "abi", "kernel", "userspace", "tools", "build" }) |tree| {
        const dir = try std.Io.Dir.cwd().openDir(io, tree, .{ .iterate = true });
        defer dir.close(io);
        var walker = try dir.walk(testing.allocator);
        defer walker.deinit();
        while (try walker.next(io)) |entry| {
            if (entry.kind != .file or !mem.endsWith(u8, entry.basename, ".zig")) continue;
            const path = try fs.path.join(graph.alloc, &.{ tree, entry.path });
            try graph.read(entry.dir, entry.basename, path);
        }
    }
    try graph.validate();
    try graph.checkComponents();
    try graph.checkOffline("kernel/disk_formats.zig");
}

fn checkFile(path: Path, bytes: [:0]const u8) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var graph: Graph = .{ .alloc = arena.allocator() };
    try graph.scan(path, bytes);
}

test "reject upward imports and CPU switches but ignore comments and strings" {
    try testing.expectError(error.TestImport, checkFile("userspace/apps/files/cat.zig",
        \\const runner = @import("../../tests/support.zig");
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
        \\const task = @import("../../kernel/process/table.zig");
    ));
    try testing.expectError(error.ArchitectureLeak, checkFile("kernel/memory/test.zig",
        \\const cpu = builtin.cpu .arch;
    ));
    try testing.expectError(error.ArchitectureLeak, checkFile("kernel/fs/test.zig",
        \\const cpu = @import("builtin").cpu.arch;
    ));
    try checkFile("kernel/core/test.zig",
        \\// @import("../memory/foo.zig")
        \\const message = "builtin.cpu.arch";
        \\const addr = @import("../lib/addr.zig");
    );
}

test "reject host and target leakage through named packages and relative paths" {
    try testing.expectError(error.UnknownPackage, checkFile("userspace/sdk/io.zig",
        \\const disk = @import("disk_tools");
    ));
    try testing.expectError(error.TargetImport, checkFile("abi/mod.zig",
        \\const task = @import("../kernel/process/table.zig");
    ));
    try testing.expectError(error.TargetImport, checkFile("tools/qemu/runner.zig",
        \\const vm = @import("../../kernel/memory/frame.zig");
    ));
    try testing.expectError(error.UnknownPackage, checkFile("tools/qemu/runner.zig",
        \\const disk = @import("disk_formats");
    ));
    try testing.expectError(error.UserModuleImport, checkFile("userspace/sdk/io.zig",
        \\const sh = @import("../shell/main.zig");
    ));
    try testing.expectError(error.TestImport, checkFile("kernel/startup/devices.zig",
        \\const self_test = @import("../tests/mod.zig");
    ));
}

test "canonical imports detect cycles even across sibling subsystems" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var graph: Graph = .{ .alloc = arena.allocator() };
    try graph.scan("kernel/fs/one.zig",
        \\const next = @import("../process/./two.zig");
    );
    try graph.scan("kernel/process/two.zig",
        \\const last = @import("../tty/three.zig");
    );
    try graph.scan("kernel/tty/three.zig",
        \\const first = @import("../fs/on\x65.zig");
    );
    try testing.expectError(error.ImportCycle, graph.validate());
}

test "disk tools cannot reach live kernel services through an intermediate format" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var graph: Graph = .{ .alloc = arena.allocator() };
    try graph.scan("kernel/disk_formats.zig",
        \\const fat = @import("fs/fat/volume.zig");
    );
    try graph.scan("kernel/fs/fat/volume.zig",
        \\const scheduler = @import("../../core/sched/scheduler.zig");
    );
    try testing.expectError(error.LiveKernelImport, graph.checkOffline("kernel/disk_formats.zig"));
}

test "independent files may still create a dependency between components in both directions" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var graph: Graph = .{ .alloc = arena.allocator() };
    try graph.scan("kernel/process/session.zig",
        \\const terminal = @import("../tty/terminal.zig");
    );
    try graph.scan("kernel/tty/terminal.zig", "");
    try graph.scan("kernel/tty/console.zig",
        \\const table = @import("../process/table.zig");
    );
    try graph.scan("kernel/process/table.zig", "");
    try graph.validate();
    try testing.expectError(error.ImportCycle, graph.checkComponents());
    try testing.expectError(error.PersonalityImport, checkFile("kernel/syscalls/native/mod.zig",
        \\const args = @import("../linux/common.zig");
    ));
}

test "nested protocols cannot import each other through unrelated entry points" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var graph: Graph = .{ .alloc = arena.allocator() };
    try graph.scan("kernel/net/ipv6/input.zig",
        \\const ports = @import("../udp/table.zig");
    );
    try graph.scan("kernel/net/udp/table.zig", "");
    try graph.scan("kernel/net/udp/bind.zig",
        \\const config = @import("../ipv6/autoconf.zig");
    );
    try graph.scan("kernel/net/ipv6/autoconf.zig", "");
    try graph.validate();
    try testing.expectError(error.ImportCycle, graph.checkComponents());
}
