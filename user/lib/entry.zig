//! Common U-mode process entry runtime linking `crt0_riscv64.S` to each user application's `main`.
//!
//! Unpacks the Linux RISC-V ELF psABI stack (`argc`, `argv[]`, `envp[]`), installs a
//! freestanding `std.debug.FullPanic` handler writing to stderr, invokes
//! `app.main(args)` or `app.main(args, env)`, and terminates cleanly via `SYS_exit_group`.

const std = @import("std");
const cater = @import("cater");
const app = @import("app");

/// Zig 0.17.1 userspace panic hook writing diagnostics to stderr and exiting with status 127.
pub const panic = std.debug.FullPanic(userPanic);

fn userPanic(msg: []const u8, ret_addr: ?usize) noreturn {
    cater.io.eprint("\n[USER PANIC] {s} (ret_addr=0x{x})\n", .{ msg, ret_addr orelse 0 });
    cater.posix.exitGroup(127);
}

/// C-ABI startup entry invoked by `user/lib/crt0_riscv64.S:_start` with the initial psABI stack pointer.
export fn _cater_user_entry(raw_sp: [*]const usize) callconv(.c) noreturn {
    const argc = raw_sp[0];
    const max_args: usize = 32;
    const count = @min(argc, max_args);

    var args_storage: [max_args][:0]const u8 = undefined;
    for (0..count) |i| {
        const cstr: [*:0]const u8 = @ptrFromInt(raw_sp[1 + i]);
        args_storage[i] = std.mem.span(cstr);
    }

    // The environment immediately follows the null argv terminator. Only
    // programs that request this borrowed second argument receive it.
    const exit_code = if (@typeInfo(@TypeOf(app.main)).@"fn".param_types.len == 2)
        app.main(args_storage[0..count], @as(cater.command.Environment, @ptrCast(raw_sp + argc + 2)))
    else
        app.main(args_storage[0..count]);
    cater.posix.exitGroup(exit_code);
}
