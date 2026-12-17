//! Cater Kernel root module and bootstrap orchestrator.
//!
//! Exports `kernelMain` invoked by the bootloader adapter (`src/boot/`) with a
//! normalized `BootInfo` structure, wires Zig's root `panic` handler, and
//! coordinates layered initialization across diagnostics, HAL, drivers, memory,
//! SMP, scheduling, and hybrid objects.

const std = @import("std");
const build_options = @import("build_options");
const boot_info = @import("boot/boot_info.zig");
const log = @import("ke/log.zig");
const panic_mod = @import("ke/panic.zig");
const sbi = @import("hal/arch/riscv64/sbi.zig");

// Ensure the Limine boot adapter and its request sections are linked into the kernel binary.
comptime {
    _ = @import("boot/limine.zig");
}

/// Zig 0.17.1 root panic hook routed through Cater's emergency unwinder.
pub const panic = std.debug.FullPanic(panic_mod.panicHandler);

/// Architecture-neutral kernel entry point invoked after bootloader translation.
export fn kernelMain(info: *const boot_info.BootInfo) callconv(.c) noreturn {
    // 1. Bring up early serial sink immediately so every subsequent phase can log.
    log.setSerialSink(sbi.debugConsoleWriteByte);
    panic_mod.setKernelElf(info.kernel_elf_bytes);
    if (build_options.ktest) {
        panic_mod.setFailShutdownHook(earlyTestFailShutdown);
    }

    // 2. Initialize graphical Flanterm console if firmware supplied a framebuffer.
    const fb_ok = if (info.framebuffer) |fb| log.initFramebuffer(fb) else false;

    log.info(.boot, "Cater Hybrid Kernel booting (bootloader={s} {s})", .{
        info.bootloader_name,
        info.bootloader_version,
    });
    log.info(.boot, "Higher-half paging={d}-level, HHDM=0x{x:0>16}, BSP arch_id={d}, CPUs={d}", .{
        info.paging_levels,
        info.hhdm_offset,
        info.arch_bsp_id,
        info.cpu_descriptors.len,
    });
    log.info(.boot, "Kernel ELF phys=0x{x:0>16}, virt=0x{x:0>16}, raw_elf={d} bytes", .{
        info.kernel_phys_base.value,
        info.kernel_virt_base.value,
        if (info.kernel_elf_bytes) |b| b.len else 0,
    });

    if (info.dtb_phys) |dtb| {
        log.info(.boot, "Device Tree Blob (DTB) phys=0x{x:0>16}", .{dtb.value});
    } else {
        log.warn(.boot, "No DTB supplied by firmware", .{});
    }
    if (info.rsdp_phys) |rsdp| {
        log.info(.boot, "ACPI RSDP phys=0x{x:0>16}", .{rsdp.value});
    }
    if (info.framebuffer) |fb| {
        log.info(.boot, "Framebuffer {d}x{d} ({d} bpp, pitch={d}), flanterm_active={}", .{
            fb.width,
            fb.height,
            fb.bpp,
            fb.pitch,
            fb_ok,
        });
    }

    var usable_bytes: u64 = 0;
    for (info.memory_map) |region| {
        if (region.kind == .usable) usable_bytes += region.length;
    }
    log.info(.boot, "Memory map entries={d}, total usable RAM={d} MiB ({d} bytes)", .{
        info.memory_map.len,
        usable_bytes / (1024 * 1024),
        usable_bytes,
    });

    if (build_options.ktest) {
        log.info(.ktest, "Milestone 2 boot & diagnostics self-check passed", .{});
        log.writeRaw("[KTEST] ALL TESTS PASSED\r\n");
        sbi.systemReset(.shutdown, .no_reason);
    }

    log.info(.boot, "Bootstrap complete; entering idle WFI loop", .{});
    while (true) {
        asm volatile ("wfi");
    }
}

fn earlyTestFailShutdown(code: u16) noreturn {
    _ = code;
    sbi.systemReset(.shutdown, .system_failure);
}
