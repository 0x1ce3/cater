//! Cater Kernel root module and bootstrap orchestrator.
//!
//! Exports `kernelMain` invoked by the bootloader adapter (`src/boot/`) with a
//! normalized `BootInfo` structure, wires Zig's root `panic` handler, and
//! coordinates layered initialization across diagnostics, HAL, FDT drivers,
//! traps/timers, 3-tier memory management, SMP, scheduling, and hybrid objects.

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
const mm_frame = @import("mm/frame.zig");
const mm_slab = @import("mm/slab.zig");
const mm_vmo = @import("mm/vmo.zig");
const mm_kernel = @import("mm/kernel_space.zig");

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
    if (info.framebuffer) |fb| {
        log.info(.boot, "Framebuffer {d}x{d} ({d} bpp, pitch={d}), flanterm_active={}", .{
            fb.width,
            fb.height,
            fb.bpp,
            fb.pitch,
            fb_ok,
        });
    }

    // 3. Discover platform hardware topology via Flattened Device Tree (`libfdt`).
    var timebase_hz: u64 = 10_000_000;
    var dtb_total_size: u64 = 0;
    if (info.dtb_phys) |dtb_phys| {
        if (fdt.DeviceTree.initFromPhys(dtb_phys)) |dt| {
            dtb_total_size = dt.total_size;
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
    }

    // 4. Calibrate monotonic time and bring up Tier 1 & Tier 2 memory (Buddy PMM + Slab heap).
    time.init(timebase_hz);
    log.setUptimeProvider(time.uptimeUs);

    mm_frame.setIrqHooks(hal.Cpu.saveAndDisableIrq, hal.Cpu.restoreIrq);
    const pmm_stats = mm_frame.initFromBootInfo(info);
    mm_slab.initKernelHeap(hal.Cpu.saveAndDisableIrq, hal.Cpu.restoreIrq);
    log.info(.mm, "Buddy PMM online: zone_base_pfn=0x{x}, free={d}/{d} frames ({d} MiB)", .{
        pmm_stats.base_pfn,
        pmm_stats.free_frames,
        pmm_stats.managed_usable_frames,
        (pmm_stats.free_frames * mm_frame.page_size) / (1024 * 1024),
    });

    // 5. Build and activate Cater's own W^X kernel page table and dynamic kernel VMAR.
    mm_kernel.init(info, dtb_total_size) catch |e| {
        log.fatal(.mm, "Failed to initialize kernel address space: {s}", .{@errorName(e)});
        @panic("kernel address space init failed");
    };

    // 6. Map FDT-discovered MMIO devices into kernel VMAR and activate hardware UART, PLIC, and SiFive Test.
    activatePlatformMmioDevices() catch |e| {
        log.err(.fdt, "Failed to map platform MMIO devices: {s}", .{@errorName(e)});
    };

    // 7. Wire trap dispatch hooks and enable periodic 100 Hz timer interrupts.
    hal.Trap.setHooks(.{
        .on_timer_irq = time.onTimerIrq,
        .on_external_irq = handleExternalIrq,
    });
    hal.Cpu.enableCoreInterruptSources();
    time.armNextTick();
    hal.Cpu.enableIrq();

    if (build_options.ktest) {
        runMilestone4SelfTest();
        log.writeRaw("[KTEST] ALL TESTS PASSED\r\n");
        sifive_test.primary.passExit();
    }

    log.info(.boot, "Bootstrap complete; entering idle WFI loop", .{});
    while (true) {
        hal.Cpu.halt();
    }
}

fn discoverPlatformDevices(dt: fdt.DeviceTree) void {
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

fn activatePlatformMmioDevices() !void {
    if (ns16550a.primary.discovered) {
        const va = try mm_kernel.mapMmio(ns16550a.primary.phys_base, ns16550a.primary.mmio_size);
        ns16550a.primary.activateMmio(va);
        log.setSerialSink(ns16550a.primaryWriteByte);
        log.info(.fdt, "Activated MMIO NS16550A UART at virt=0x{x:0>16}", .{va.value});
    }
    if (plic.primary.discovered) {
        const va = try mm_kernel.mapMmio(plic.primary.phys_base, plic.primary.mmio_size);
        plic.primary.activateMmio(va);
        plic.primary.initHartContext(bsp_arch_id);
        log.info(.irq, "Activated MMIO PLIC at virt=0x{x:0>16}", .{va.value});
    }
    if (sifive_test.primary.discovered) {
        const va = try mm_kernel.mapMmio(sifive_test.primary.phys_base, sifive_test.primary.mmio_size);
        sifive_test.primary.activateMmio(va);
        log.info(.fdt, "Activated MMIO SiFive Test Finisher at virt=0x{x:0>16}", .{va.value});
    }
}

fn runMilestone4SelfTest() void {
    const gpa = mm_slab.allocator();
    const before_free = mm_frame.globalStats().free_frames;

    // 1. Exercise Slab allocator + unmanaged ArrayList growth across slab classes and buddy fallback.
    var list: std.ArrayList(u64) = .empty;
    defer list.deinit(gpa);
    for (0..1024) |i| {
        list.append(gpa, i * 17 + 3) catch @panic("ktest slab OOM");
    }
    for (list.items, 0..) |v, i| {
        if (v != i * 17 + 3) @panic("ktest slab data corruption");
    }

    // 2. Exercise VmObject + VmAddressRegion dynamic mapping, read/write, hardware translate, and unmapping.
    const vmo = mm_vmo.VmObject.createAnonymous(gpa, 3 * mm_frame.page_size) catch @panic("ktest VMO create failed");
    const mapped_va = mm_kernel.kernelVmar().mapVmo(vmo, hal.mmu_types.PageFlags.kernel_rw, mm_frame.page_size) catch
        @panic("ktest VMAR map failed");

    const mapped_slice = mapped_va.toManyPtr(u8)[0 .. 3 * mm_frame.page_size];
    const pattern = "Cater Hybrid Kernel VMO/VMAR Mapping OK!";
    @memcpy(mapped_slice[0..pattern.len], pattern);
    mapped_slice[2 * mm_frame.page_size + 123] = 0xA5;

    // Verify reads through the VMO HHDM accessor match writes through the dynamically mapped VMAR virtual address.
    var readback: [pattern.len]u8 = undefined;
    vmo.readBytes(0, &readback) catch @panic("ktest VMO readBytes failed");
    if (!std.mem.eql(u8, &readback, pattern)) @panic("ktest VMO/VMAR coherence mismatch");
    if (mm_kernel.rootPageTable().translate(mapped_va) == null) @panic("ktest MMU translate returned null");

    mm_kernel.kernelVmar().unmap(mapped_va, mm_frame.page_size) catch @panic("ktest VMAR unmap failed");
    vmo.release();
    if (mm_kernel.rootPageTable().translate(mapped_va) != null) @panic("ktest unmapped VA still translated");

    // 3. Verify timer interrupts continue firing cleanly under Cater's own W^X page table.
    const start_ticks = time.totalTicks();
    while (time.totalTicks() < start_ticks + 3) {
        hal.Cpu.halt();
    }

    const after_free = mm_frame.globalStats().free_frames;
    log.info(.ktest, "Milestone 4 memory & MMIO test passed (free_frames before={d}, after={d}, slab_pages={d})", .{
        before_free,
        after_free,
        mm_slab.activeSlabPages(),
    });
}

fn handleExternalIrq() void {
    if (!plic.primary.initialized) return;
    const ctrl = plic.primary.asController();
    while (ctrl.claim(bsp_arch_id)) |irq_id| {
        log.debug(.irq, "Serviced external IRQ {d}", .{irq_id});
        ctrl.complete(bsp_arch_id, irq_id);
    }
}
