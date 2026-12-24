//! Host-side EDK2 selection for the QEMU launcher. Pair read-only code
//! with a sibling variable template and write only the private pflash copy.

const std = @import("std");
const Io = std.Io;
const mem = std.mem;
const ovmf = @import("ovmf.zig");
const arch = @import("guest").arch;

const Pair = struct {
    code: []const u8,
    vars: []const u8,
};

const bundle = Pair{
    .code = "edk2-" ++ @tagName(arch) ++ "-code.fd",
    .vars = "edk2-" ++ (if (arch == .x86_64) "i386" else @tagName(arch)) ++ "-vars.fd",
};

const directories = [_][]const u8{
    "C:\\Program Files\\qemu\\share",
    switch (arch) {
        .x86_64 => "/usr/share/OVMF",
        .aarch64 => "/usr/share/AAVMF",
        .riscv64 => "/usr/share/qemu-efi-riscv64",
    },
    "/usr/share/qemu",
    switch (arch) {
        .x86_64 => "/usr/share/edk2/x64",
        .aarch64 => "/usr/share/edk2/aarch64",
        .riscv64 => "/usr/share/edk2/riscv",
    },
    "/opt/homebrew/share/qemu",
};

const names = switch (arch) {
    .x86_64 => [_]Pair{
        .{ .code = "OVMF_CODE_4M.fd", .vars = "OVMF_VARS_4M.fd" },
        bundle,
        .{ .code = "OVMF_CODE.fd", .vars = "OVMF_VARS.fd" },
    },
    .aarch64 => [_]Pair{
        .{ .code = "AAVMF_CODE.fd", .vars = "AAVMF_VARS.fd" },
        bundle,
        .{ .code = "QEMU_EFI-pflash.fd", .vars = "QEMU_EFI-vars.fd" },
    },
    .riscv64 => [_]Pair{
        .{ .code = "RISCV_VIRT_CODE.fd", .vars = "RISCV_VIRT_VARS.fd" },
        bundle,
        .{ .code = "edk2-riscv-code.fd", .vars = "edk2-riscv-vars.fd" },
    },
};

fn optionalSize(io: Io, path: []const u8) !?u64 {
    const file = Io.Dir.cwd().openFile(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer file.close(io);
    return try file.length(io);
}

const Bank = struct {
    size: usize,
    initialize: bool = false,
};

fn geometry(comptime target: @TypeOf(arch), code: u64, vars: ?u64) !Bank {
    const mib = 1024 * 1024;
    const size: usize = switch (target) {
        .x86_64 => switch (code) {
            4 * mib - ovmf.size => ovmf.size,
            // Legacy OVMF uses different working and spare area offsets.
            // Only its own template can initialize this smaller bank.
            2 * mib - 128 * 1024 => if (vars != null) 128 * 1024 else return error.MissingVarsTemplate,
            else => return error.MismatchedFirmware,
        },
        .riscv64 => 32 * mib,
        .aarch64 => 64 * mib,
    };
    if (target != .x86_64 and code != size) return error.MismatchedFirmware;
    if (vars) |len| {
        if (len == 0 or len > size or (target == .x86_64 and len != size)) return error.MismatchedFirmware;
    }
    return .{ .size = size, .initialize = target == .x86_64 and vars == null };
}

fn findCode(io: Io, arena: mem.Allocator, roots: []const []const u8) ![]const u8 {
    for (roots) |dir| {
        for (names) |pair| {
            const path = try std.fs.path.join(arena, &.{ dir, pair.code });
            if (try optionalSize(io, path) != null) return path;
        }
    }
    return error.FirmwareNotFound;
}

fn sibling(arena: mem.Allocator, code: []const u8) !?[]const u8 {
    for (names) |pair| {
        if (mem.eql(u8, std.fs.path.basename(code), pair.code))
            return try std.fs.path.join(arena, &.{ std.fs.path.dirname(code) orelse ".", pair.vars });
    }
    return null;
}

/// Resolve one firmware pair before creating a writable bank. An explicit
/// missing override is an error even when another installation is usable.
pub fn prepare(io: Io, arena: mem.Allocator, dir: ?[]const u8, code_arg: ?[]const u8, vars_arg: ?[]const u8, dst: []const u8) ![]const u8 {
    if (dir != null and (code_arg != null or vars_arg != null)) return error.InvalidArguments;
    const code = code_arg orelse try findCode(io, arena, if (dir) |root| &.{root} else &directories);
    const code_len = try optionalSize(io, code) orelse return error.FirmwareNotFound;
    var template = vars_arg orelse try sibling(arena, code);
    var vars_len = if (template) |path| try optionalSize(io, path) else null;
    if (vars_arg != null and vars_len == null) return error.MissingVarsTemplate;
    // QEMU 10 ships a common Arm template next to the AArch64 code.
    if (arch == .aarch64 and vars_len == null and mem.eql(u8, std.fs.path.basename(code), bundle.code)) {
        template = try std.fs.path.join(arena, &.{ std.fs.path.dirname(code) orelse ".", "edk2-arm-vars.fd" });
        vars_len = try optionalSize(io, template.?);
    }
    const bank = geometry(arch, code_len, vars_len) catch |err| {
        std.debug.print("[firmware] incompatible code={s} ({d} bytes) vars={s} ({?d} bytes)\n", .{ code, code_len, template orelse "none", vars_len });
        return err;
    };
    const cwd = Io.Dir.cwd();
    const buf = try arena.alloc(u8, bank.size);
    if (vars_len) |len| {
        const src = try cwd.openFile(io, template.?, .{});
        defer src.close(io);
        if (try src.readPositionalAll(io, buf, 0) != len) return error.MismatchedFirmware;
        @memset(buf[@intCast(len)..], 0);
    } else if (bank.initialize) {
        ovmf.initialize(buf[0..ovmf.size]);
    } else @memset(buf, 0);

    // Atomic publication also keeps a stale symlink from redirecting a
    // write into the source template.
    if (mem.eql(u8, code, dst) or (template != null and mem.eql(u8, template.?, dst))) return error.AliasedFirmware;
    try publish(io, cwd, dst, buf);
    std.debug.print("[firmware] code={s} vars={s} bank={d}\n", .{ code, if (vars_len != null) template.? else "generated", bank.size });
    return code;
}

fn publish(io: Io, dir: Io.Dir, dst: []const u8, bytes: []const u8) !void {
    // Linux can use an unnamed temporary file unless replacement is
    // requested at creation time. Atomic.replace needs a named file.
    var out = try dir.createFileAtomic(io, dst, .{ .make_path = true, .replace = true });
    defer out.deinit(io);
    try out.file.writePositionalAll(io, bytes, 0);
    try out.replace(io);
}

test "publish a private flash bank twice without retaining stale bytes" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const path = "firmware/vars.fd";
    try publish(t.io, tmp.dir, path, "original");
    var buf: [16]u8 = undefined;
    try t.expectEqualStrings("original", try tmp.dir.readFile(t.io, path, &buf));
    try publish(t.io, tmp.dir, path, "new");
    try t.expectEqualStrings("new", try tmp.dir.readFile(t.io, path, &buf));
}

test "OVMF code and variable banks must agree on their flash layout" {
    const t = std.testing;
    try t.expect((try geometry(.x86_64, 0x37c000, null)).initialize);
    try t.expect(!(try geometry(.x86_64, 0x37c000, ovmf.size)).initialize);
    try t.expectEqual(0x20000, (try geometry(.x86_64, 0x1e0000, 0x20000)).size);
    try t.expectError(error.MissingVarsTemplate, geometry(.x86_64, 0x1e0000, null));
    try t.expectError(error.MismatchedFirmware, geometry(.x86_64, 0x1e0000, ovmf.size));
    try t.expectError(error.MismatchedFirmware, geometry(.x86_64, 0x37c000, 0x20000));
    try t.expectError(error.MismatchedFirmware, geometry(.x86_64, 0x400000, null));
}

test "virt machine banks reject truncated code and oversized templates" {
    const t = std.testing;
    try t.expectEqual(1 << 25, (try geometry(.riscv64, 1 << 25, 4096)).size);
    try t.expectEqual(1 << 26, (try geometry(.aarch64, 1 << 26, null)).size);
    try t.expectError(error.MismatchedFirmware, geometry(.riscv64, 1 << 25, 1 << 26));
    try t.expectError(error.MismatchedFirmware, geometry(.aarch64, 1 << 25, null));
}

test "template selection is local to the chosen code image" {
    const t = std.testing;
    const path = try std.fs.path.join(t.allocator, &.{ "second", bundle.code });
    defer t.allocator.free(path);
    const vars = (try sibling(t.allocator, path)).?;
    defer t.allocator.free(vars);
    try t.expectEqualStrings("second", std.fs.path.dirname(vars).?);
    try t.expectEqualStrings(bundle.vars, std.fs.path.basename(vars));
    try t.expect(try sibling(t.allocator, "custom.fd") == null);
}
