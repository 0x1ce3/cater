//! RISC-V 64 SMP secondary hart launch and Inter-Processor Interrupt support.
//!
//! Coordinates waking secondary harts through `boot/limine.zig` onto Cater's
//! own W^X kernel page table and dedicated guard-paged idle stacks, binds `tp`
//! (`x4`), installs `stvec`, and dispatches SBI IPIs (`sPI`).

const std = @import("std");
const csr = @import("csr.zig");
const sbi = @import("sbi.zig");
const trap = @import("trap.zig");
const mmu = @import("mmu.zig");
const cpu_types = @import("../../cpu.zig");
const limine = @import("../../../boot/limine.zig");

/// Static launch block consumed by `ap_entry.S` before entering Zig on a secondary hart.
const ApLaunchBlock = extern struct {
    satp_value: u64,
    stack_top: usize,
    per_cpu_ptr: usize,
    boot_ctx: *const cpu_types.SecondaryBootContext,
};

comptime {
    std.debug.assert(@offsetOf(ApLaunchBlock, "satp_value") == 0);
    std.debug.assert(@offsetOf(ApLaunchBlock, "stack_top") == 8);
    std.debug.assert(@offsetOf(ApLaunchBlock, "per_cpu_ptr") == 16);
    std.debug.assert(@offsetOf(ApLaunchBlock, "boot_ctx") == 24);
    std.debug.assert(@offsetOf(limine.LimineMpInfo, "extra_argument") == 32);
}

const max_launch_blocks: usize = 64;
var launch_blocks: [max_launch_blocks]ApLaunchBlock = undefined;

extern fn riscvApEntry(mp_info: *limine.LimineMpInfo) callconv(.c) noreturn;

/// Sends a Supervisor Software Interrupt (IPI) to the hart with hardware ID `target_arch_id`.
pub fn sendIpi(target_arch_id: u64) void {
    _ = sbi.sendIpi(1, @intCast(target_arch_id));
}

/// Wakes a secondary RISC-V hart described by `desc` using `ctx`.
pub fn startSecondaryCpu(
    desc: cpu_types.CpuDescriptor,
    ctx: *const cpu_types.SecondaryBootContext,
) bool {
    if (desc.is_bsp or ctx.cpu_id >= max_launch_blocks) return false;

    const root = mmu.PageTableRoot{
        .root_phys = @import("../../../lib/addr.zig").PhysAddr.fromInt(ctx.kernel_pt_root_phys),
        .levels = ctx.paging_levels,
    };

    const slot = &launch_blocks[ctx.cpu_id];
    slot.* = .{
        .satp_value = root.satpValue(),
        .stack_top = ctx.stack_top,
        .per_cpu_ptr = ctx.per_cpu_ptr,
        .boot_ctx = ctx,
    };

    // Ensure the launch block is globally visible before releasing `goto_address`.
    asm volatile ("fence rw, rw" ::: .{ .memory = true });

    return limine.wakeSecondaryCpu(desc, riscvApEntry, @intFromPtr(slot));
}

/// C-ABI Zig entry invoked by `ap_entry.S` after switching `satp`, `sp`, and `tp`.
export fn riscvSecondaryMain(ctx: *const cpu_types.SecondaryBootContext) callconv(.c) noreturn {
    // Install S-mode trap vector and enable SSIE (IPI), STIE (timer), SEIE (external).
    trap.init();
    csr.setSie(csr.Sie.ssie | csr.Sie.stie | csr.Sie.seie);
    ctx.entry_fn(ctx.cpu_id);
}
