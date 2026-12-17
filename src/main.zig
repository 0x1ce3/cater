//! Cater Kernel root module and bootstrap orchestrator.
//!
//! Exports `kernelMain` invoked by the bootloader adapter (`src/boot/`) with a
//! normalized `BootInfo` structure, wires Zig's root `panic` handler, and
//! coordinates layered initialization across diagnostics, HAL, FDT drivers,
//! traps/timers, 3-tier memory management, 4-hart SMP, preemptive scheduling,
//! and hybrid objects.

const std = @import("std");
const build_options = @import("build_options");
const boot_info = @import("boot/boot_info.zig");
const hal = @import("hal/hal.zig");
const log = @import("ke/log.zig");
const panic_mod = @import("ke/panic.zig");
const time = @import("ke/time.zig");
const percpu = @import("ke/percpu.zig");
const scheduler = @import("ke/sched/scheduler.zig");
const mutex_mod = @import("ke/sync/mutex.zig");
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

/// Architecture-neutral kernel entry point invoked after bootloader translation.
export fn kernelMain(info: *const boot_info.BootInfo) callconv(.c) noreturn {
    // 1. Bring up early serial sink, panic handler, Per-CPU BSP binding, and trap vector immediately.
    log.setSerialSink(hal.Console.writeByte);
    panic_mod.setKernelElf(info.kernel_elf_bytes);
    if (build_options.ktest) {
        panic_mod.setFailShutdownHook(sifive_test.failExitCallback);
    }
    percpu.initBsp(info);
    log.setCpuIdProvider(percpu.currentCpuId);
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

    // 7. Wire scheduler, IPI, timer, and panic stop hooks, then enable interrupts on BSP.
    scheduler.initCurrentCpu() catch @panic("BSP scheduler init failed");
    time.setSchedulerTickHook(scheduler.onTimerTick);
    panic_mod.setStopPeersHook(scheduler.broadcastStopPeers);
    hal.Trap.setHooks(.{
        .on_timer_irq = time.onTimerIrq,
        .on_software_ipi = scheduler.onSoftwareIpi,
        .on_external_irq = handleExternalIrq,
        .on_irq_exit = scheduler.onIrqExit,
    });
    hal.Cpu.enableCoreInterruptSources();
    time.armNextTick();
    hal.Cpu.enableIrq();

    // 8. Bring up all secondary SMP CPUs onto Cater's W^X kernel page table and scheduler.
    const online = scheduler.bringUpSecondaryCpus(info) catch |e| {
        log.fatal(.smp, "Secondary CPU bring-up failed: {s}", .{@errorName(e)});
        @panic("SMP bring-up failed");
    };
    log.info(.smp, "SMP cluster ready: {d}/{d} CPUs online", .{ online, percpu.totalCount() });

    if (build_options.ktest) {
        // Spawn ktest runner as a real schedulable kernel thread so Mutex/WaitQueue/sleep run in thread context.
        _ = scheduler.spawn("ktest-main", milestone5KtestEntry, 0, 0) catch @panic("failed to spawn ktest thread");
    } else {
        log.info(.boot, "Cater Hybrid Kernel ready on {d} CPUs; entering idle loop", .{online});
    }

    // BSP transitions into its idle loop, preempted whenever runnable threads are scheduled.
    while (true) {
        if (percpu.current().need_resched.swap(false, .acq_rel)) {
            scheduler.yield();
        }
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
        plic.primary.initHartContext(@intCast(percpu.current().arch_id));
        log.info(.irq, "Activated MMIO PLIC at virt=0x{x:0>16}", .{va.value});
    }
    if (sifive_test.primary.discovered) {
        const va = try mm_kernel.mapMmio(sifive_test.primary.phys_base, sifive_test.primary.mmio_size);
        sifive_test.primary.activateMmio(va);
        log.info(.fdt, "Activated MMIO SiFive Test Finisher at virt=0x{x:0>16}", .{va.value});
    }
}

var smp_mutex: mutex_mod.Mutex = .{};
var smp_shared_counter: u64 = 0;
var smp_workers_done: std.atomic.Value(u32) = .init(0);
var smp_cpus_seen_mask: std.atomic.Value(u64) = .init(0);

fn smpWorkerEntry(worker_idx: usize) void {
    const my_cpu = percpu.currentCpuId();
    _ = smp_cpus_seen_mask.fetchOr(@as(u64, 1) << @intCast(my_cpu), .acq_rel);

    // Concurrent PMM + Slab allocation stress per worker across all CPUs.
    const gpa = mm_slab.allocator();
    for (0..32) |iter| {
        const buf = gpa.alloc(u8, 64 + (iter % 5) * 64) catch @panic("SMP slab OOM");
        @memset(buf, @truncate(worker_idx + iter));
        if (buf[0] != @as(u8, @truncate(worker_idx + iter))) @panic("SMP slab corruption");
        gpa.free(buf);

        const pa = mm_frame.allocPages(0) orelse @panic("SMP buddy OOM");
        mm_frame.freePages(pa, 0);
    }

    // Contended sleepable Mutex increments with explicit yields.
    for (0..50) |_| {
        smp_mutex.lock();
        const cur = smp_shared_counter;
        scheduler.yield();
        smp_shared_counter = cur + 1;
        smp_mutex.unlock();
    }

    _ = smp_workers_done.fetchAdd(1, .acq_rel);
}

fn milestone5KtestEntry(_: usize) void {
    const total = percpu.totalCount();
    if (percpu.onlineCount() != total) @panic("ktest: not all SMP CPUs came online");

    // 1. Verify cross-CPU SBI IPI delivery to every secondary CPU.
    for (1..total) |i| {
        const cid: u32 = @intCast(i);
        const before = percpu.byId(cid).ipi_count.load(.acquire);
        hal.Smp.sendIpi(percpu.byId(cid).arch_id);
        const deadline = time.uptimeUs() + 500_000;
        while (percpu.byId(cid).ipi_count.load(.acquire) == before) {
            if (time.uptimeUs() > deadline) @panic("ktest: SBI IPI delivery timeout");
            hal.Cpu.pause();
        }
    }
    log.info(.ktest, "Verified cross-hart SBI IPI delivery across all {d} CPUs", .{total});

    // 2. Spawn 8 worker threads distributed across all 4 CPUs exercising Slab, Buddy, Mutex, and Yield.
    const worker_count: u32 = 8;
    for (0..worker_count) |i| {
        const target: u32 = @intCast(i % total);
        _ = scheduler.spawn("smp-worker", smpWorkerEntry, i, target) catch @panic("ktest spawn failed");
    }

    while (smp_workers_done.load(.acquire) < worker_count) {
        scheduler.sleepMs(10);
    }

    const expected_counter: u64 = @as(u64, worker_count) * 50;
    if (smp_shared_counter != expected_counter) {
        log.fatal(.ktest, "Mutex counter mismatch: expected {d}, got {d}", .{ expected_counter, smp_shared_counter });
        @panic("ktest: Mutex race detected");
    }

    const mask = smp_cpus_seen_mask.load(.acquire);
    const expected_mask = (@as(u64, 1) << @intCast(total)) - 1;
    if (mask != expected_mask) {
        log.fatal(.ktest, "Workers did not run on all CPUs: mask=0x{x}, expected=0x{x}", .{ mask, expected_mask });
        @panic("ktest: SMP scheduling affinity mismatch");
    }

    log.info(.ktest, "Milestone 5 4-hart SMP, IPI, Mutex & Preemptive Scheduler test passed (counter={d}, cpu_mask=0x{x})", .{
        smp_shared_counter,
        mask,
    });
    log.writeRaw("[KTEST] ALL TESTS PASSED\r\n");
    sifive_test.primary.passExit();
}

fn handleExternalIrq() void {
    if (!plic.primary.initialized) return;
    const hart_id: u32 = @intCast(percpu.current().arch_id);
    const ctrl = plic.primary.asController();
    while (ctrl.claim(hart_id)) |irq_id| {
        log.debug(.irq, "Serviced external IRQ {d}", .{irq_id});
        ctrl.complete(hart_id, irq_id);
    }
}
