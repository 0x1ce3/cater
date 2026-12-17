//! Cater Kernel root module and bootstrap orchestrator.
//!
//! Exports `kernelMain` invoked by the bootloader adapter (`src/boot/`) with a
//! normalized `BootInfo` structure, wires Zig's root `panic` handler, and
//! coordinates layered initialization across diagnostics, HAL, FDT drivers,
//! traps/timers, memory, SMP, scheduling, and hybrid objects.

const std = @import("std");
const build_options = @import("build_options");
const boot_info = @import("boot/boot_info.zig");
const hal = @import("hal/hal.zig");
const log = @import("ke/log.zig");
const panic_mod = @import("ke/panic.zig");
const time = @import("ke/time.zig");
const fdt = @import("drivers/bus/fdt.zig");
const ns16550a = @import("drivers/serial/ns16550a.zig");
const plic = @import("drivers/irq/plic.zig");
const sifive_test = @import("drivers/system/sifive_test.zig");

// Ensure the Limine boot adapter and its request sections are linked into the kernel binary.
comptime {
    _ = @import("boot/limine.zig");
}

/// Zig 0.17.1 root panic hook routed through Cater's emergency unwinder.
pub const panic = std.debug.FullPanic(panic_mod.panicHandler);

var bsp_arch_id: u32 = 0;

/// Architecture-neutral kernel entry point invoked after bootloader translation.
export fn kernelMain(info: *const boot_info.BootInfo) callconv(.c) noreturn {
    bsp_arch_id = @intCast(info.arch_bsp_id);

    // 1. Bring up early serial sink, panic handler, and trap vector immediately so any boot fault prints diagnostics.
    log.setSerialSink(hal.Console.writeByte);
    panic_mod.setKernelElf(info.kernel_elf_bytes);
    if (build_options.ktest) {
        panic_mod.setFailShutdownHook(sifive_test.failExitCallback);
    }
    hal.Trap.init();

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

    if (info.framebuffer) |fb| {
        log.info(.boot, "Framebuffer {d}x{d} ({d} bpp, pitch={d}), flanterm_active={}", .{
            fb.width,
            fb.height,
            fb.bpp,
            fb.pitch,
            fb_ok,
        });
    }

    // 3. Discover platform devices via Flattened Device Tree (`libfdt`).
    var timebase_hz: u64 = 10_000_000;
    if (info.dtb_phys) |dtb_phys| {
        if (fdt.DeviceTree.initFromPhys(dtb_phys)) |dt| {
            log.info(.fdt, "Validated DTB at phys=0x{x:0>16} ({d} bytes)", .{
                dtb_phys.value,
                dt.total_size,
            });
            if (dt.readTimebaseFrequency()) |hz| {
                timebase_hz = hz;
            }
            discoverPlatformDevices(dt);
        } else |e| {
            log.err(.fdt, "Failed to validate DTB at 0x{x:0>16}: {s}", .{ dtb_phys.value, @errorName(e) });
        }
    } else {
        log.warn(.fdt, "No DTB supplied by firmware; keeping early firmware console", .{});
    }

    // 4. Calibrate monotonic time and install HAL trap vector + IRQ hooks.
    time.init(timebase_hz);
    log.setUptimeProvider(time.uptimeUs);
    log.info(.hal, "Monotonic timer calibrated at {d} Hz (tick={d} Hz)", .{
        time.frequencyHz(),
        time.tick_hz,
    });

    hal.Trap.setHooks(.{
        .on_timer_irq = time.onTimerIrq,
        .on_external_irq = handleExternalIrq,
    });
    hal.Trap.init();
    hal.Cpu.enableCoreInterruptSources();
    time.armNextTick();
    hal.Cpu.enableIrq();

    log.info(.hal, "Trap vector active and interrupts enabled", .{});

    if (build_options.ktest) {
        // Verify real hardware timer interrupts fire cleanly across several jiffies.
        const start_ticks = time.totalTicks();
        while (time.totalTicks() < start_ticks + 5) {
            hal.Cpu.halt();
        }
        const delta_ticks = time.totalTicks() - start_ticks;
        log.info(.ktest, "Milestone 3 HAL/FDT/Trap/Timer check passed (serviced {d} timer IRQs, uptime={d} us)", .{
            delta_ticks,
            time.uptimeUs(),
        });
        log.writeRaw("[KTEST] ALL TESTS PASSED\r\n");
        sifive_test.primary.passExit();
    }

    log.info(.boot, "Bootstrap complete; entering idle WFI loop", .{});
    while (true) {
        hal.Cpu.halt();
    }
}

fn discoverPlatformDevices(dt: fdt.DeviceTree) void {
    // Record FDT physical MMIO ranges; registers are activated once MMIO pages are mapped by VMM.
    const uart_compat = [_][:0]const u8{ "ns16550a", "ns16550" };
    if (dt.findFirstCompatible(&uart_compat)) |node| {
        if (dt.readFirstReg(node)) |reg| {
            const irq = dt.readFirstInterrupt(node);
            ns16550a.primary = ns16550a.Ns16550a.discover(reg.phys_base, reg.size, irq);
            log.info(.fdt, "Discovered NS16550A UART phys=0x{x:0>16} size=0x{x} irq={any}", .{
                reg.phys_base.value,
                reg.size,
                irq,
            });
        } else |_| {}
    }

    const plic_compat = [_][:0]const u8{ "riscv,plic0", "sifive,plic-1.0.0" };
    if (dt.findFirstCompatible(&plic_compat)) |node| {
        if (dt.readFirstReg(node)) |reg| {
            plic.primary = plic.Plic.discover(reg.phys_base, reg.size);
            log.info(.irq, "Discovered PLIC phys=0x{x:0>16} size=0x{x}", .{
                reg.phys_base.value,
                reg.size,
            });
        } else |_| {}
    }

    const test_compat = [_][:0]const u8{ "sifive,test1", "sifive,test0" };
    if (dt.findFirstCompatible(&test_compat)) |node| {
        if (dt.readFirstReg(node)) |reg| {
            sifive_test.primary = sifive_test.SifiveTest.discover(reg.phys_base, reg.size);
            log.info(.fdt, "Discovered SiFive Test device phys=0x{x:0>16} size=0x{x}", .{
                reg.phys_base.value,
                reg.size,
            });
        } else |_| {}
    }
}

fn handleExternalIrq() void {
    if (!plic.primary.initialized) return;
    const ctrl = plic.primary.asController();
    while (ctrl.claim(bsp_arch_id)) |irq_id| {
        log.debug(.irq, "Serviced external IRQ {d}", .{irq_id});
        ctrl.complete(bsp_arch_id, irq_id);
    }
}
