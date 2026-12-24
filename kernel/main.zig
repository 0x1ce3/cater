//! Cater Kernel root module and bootstrap orchestrator.
//!
//! Exports `kernelMain` invoked by the bootloader adapter (`kernel/boot/`) with a
//! normalized `BootInfo` structure, wires Zig's root `panic` handler, and
//! coordinates layered initialization across diagnostics, HAL, FDT drivers,
//! traps/timers, 3-tier memory management, multi-CPU startup, preemptive scheduling,
//! objects and IPC, executive subsystems, and ABI personalities.

const std = @import("std");
const build_options = @import("build_options");
const boot_info = @import("boot/boot_info.zig");
const hal = @import("hal/hal.zig");
const log = @import("core/diagnostics/log.zig");
const panic_mod = @import("core/diagnostics/panic.zig");
const time = @import("core/time.zig");
const percpu = @import("core/percpu.zig");
const scheduler = @import("core/sched/scheduler.zig");
const FbConsole = @import("drivers/video/fb_console.zig").FbConsole;
const platform = @import("drivers/platform.zig");
const serial = @import("drivers/serial/console.zig");
const interrupts = @import("drivers/irq/platform.zig");
const power = @import("drivers/system/power.zig");
const mm_frame = @import("memory/frame.zig");
const mm_slab = @import("memory/slab.zig");
const mm_kernel = @import("memory/kernel_space.zig");
const mounts = @import("startup/mounts.zig");
const process = @import("process/process.zig");
const entropy = @import("drivers/entropy/service.zig");
const terminal = @import("tty/console.zig");
const net = @import("net/mod.zig");
const personalities = @import("syscalls/mod.zig");

// Instantiate only the requested handoff. Device-tree access stays in the driver.
comptime {
    if (build_options.opensbi) {
        @export(&enterFromSbi, .{ .name = "opensbiBootEntry" });
    } else {
        _ = @import("boot/limine.zig");
    }
    @import("fs/runtime.zig").bind(mm_slab.allocator);
}

fn enterFromSbi(hart: u64, dtb: u64, image: u64, mae: u64) callconv(.c) noreturn {
    hal.Mmu.initMemoryAttributes(mae != 0);
    @import("boot/opensbi.zig").enter(@import("drivers/bus/fdt.zig").DeviceTree, hart, .fromInt(dtb), .fromInt(image), @embedFile("cater_archive"));
}

/// Zig 0.17.1 root panic hook routed through Cater's emergency unwinder.
pub const panic = std.debug.FullPanic(panic_mod.panicHandler);

/// Architecture-neutral kernel entry point invoked after bootloader translation.
export fn kernelMain(info: *const boot_info.BootInfo) callconv(.c) noreturn {
    // 1. Bring up early serial sink, panic handler, Per-CPU BSP binding, and trap vector immediately.
    log.setSerialSink(if (serial.probeIsa()) &serial.writeByte else &hal.Console.writeByte);
    panic_mod.setKernelElf(info.kernel_elf_bytes);
    if (build_options.ktest) {
        panic_mod.setFailShutdownHook(power.failExit);
    }
    percpu.initBsp(info);
    log.setCpuIdProvider(percpu.currentCpuId);
    hal.Trap.init();

    // 2. Initialize graphical Flanterm console if firmware supplied a framebuffer.
    var console = if (info.framebuffer) |fb| FbConsole.init(fb) else FbConsole{};
    const fb_ok = console.isActive();
    if (fb_ok) log.setFramebufferSink(&console, writeFramebuffer);

    log.info(.boot, "Cater Kernel booting (bootloader={s} {s})", .{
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

    // Discover the FDT before switching roots. ACPI clocks need the kernel MMIO mapper.
    var board = platform.Board.discover(info);
    if (board.frequency != 0) {
        time.init(board.frequency);
        log.setUptimeProvider(time.uptimeUs);
    }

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
    mm_kernel.init(info, if (board.tree) |dt| dt.total_size else 0) catch |e| {
        log.fatal(.mm, "Failed to initialize kernel address space: {s}", .{@errorName(e)});
        @panic("kernel address space init failed");
    };

    const needs_calibration = board.frequency == 0;
    board.activate(info) catch |err| {
        log.err(.boot, "Platform activation failed ({s})", .{@errorName(err)});
        if (needs_calibration) @panic("missing platform clock");
    };
    if (needs_calibration) {
        time.init(board.frequency);
        log.setUptimeProvider(time.uptimeUs);
    }

    const rtc_ns = if (build_options.clock == .auto) blk: {
        const clock = board.clock(info) orelse break :blk null;
        break :blk @import("drivers/system/clock.zig").start(clock);
    } else null;
    const source = time.initWall(rtc_ns, if (build_options.clock == .uptime) null else info.boot_timestamp);
    log.info(.boot, "Wall clock source={s} epoch_us={d}", .{ @tagName(source), time.epochUs() });

    var devices = @import("startup/devices.zig").discover(&board, mm_slab.allocator());

    // 7. Wire scheduler, IPI, timer, and panic stop hooks, then enable interrupts on BSP.
    // This frame remains on the BSP idle stack for the lifetime of the kernel.
    const services = @import("core/sched/resources.zig").Services{
        .allocator = mm_slab.allocator(),
        .root = mm_kernel.rootPageTable(),
        .map_stack = mm_kernel.mapStack,
        .unmap_stack = mm_kernel.unmapStack,
        .init_secondary = interrupts.initSecondary,
    };
    scheduler.initBsp(&services) catch @panic("BSP scheduler init failed");
    time.setSchedulerTickHook(handleTick);
    panic_mod.setStopPeersHook(scheduler.broadcastStopPeers);
    hal.Trap.setHooks(.{
        .irq_stack_top = scheduler.irqStackTop,
        .on_unhandled_irq = reportInterrupt,
        .on_timer_irq = time.onTimerIrq,
        .on_software_ipi = scheduler.onSoftwareIpi,
        .on_external_irq = handleExternalIrq,
        .on_syscall = personalities.handleUserSyscall,
        .on_exception = process.handleTrapException,
        .on_user_trap = scheduler.enterKernel,
        .on_user_return = returnToUser,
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

    // 9. Initialize Layer 3 Executive Subsystems and Layer 4 ABI Personalities.
    if (devices.entropy) |device| {
        entropy.start(device, interrupts.controller().?, @intCast(percpu.current().arch_id));
    } else log.warn(.entropy, "No entropy device, omitting AT_RANDOM", .{});
    mounts.mountRoots(info) catch |err| {
        log.fatal(.vfs, "Cannot mount the root namespace ({s})", .{@errorName(err)});
        @panic("root filesystem initialization failed");
    };
    _ = scheduler.spawn("child-reaper", process.reapDetached, 0, 0) catch @panic("failed to spawn child reaper");
    if (devices.drives.writable) |disk| {
        mounts.mountData(disk) catch |err| {
            log.warn(.vfs, "Skipping /data ({s})", .{@errorName(err)});
        };
    }
    for (devices.drives.sources[0..devices.drives.count]) |disk| {
        const mounted = mounts.mountMedia(disk) catch |err| {
            log.warn(.vfs, "Skipping /media ({s})", .{@errorName(err)});
            continue;
        };
        if (mounted) break;
    }
    net.start(devices.nics[0..devices.nic_count], mm_slab.allocator(), interrupts.controller(), @intCast(percpu.current().arch_id)) catch |err| {
        log.warn(.net, "Network unavailable ({s})", .{@errorName(err)});
    };
    personalities.init();

    if (build_options.ktest) {
        _ = scheduler.spawn("ktest-main", @import("tests/mod.zig").runAll, 0, 0) catch @panic("failed to spawn ktest thread");
    } else {
        @import("startup/userspace.zig").launch(info.cmdline, online);
    }

    // BSP transitions into its per-CPU idle loop.
    while (true) {
        if (percpu.current().need_resched.swap(false, .acq_rel)) {
            scheduler.yield();
        }
        hal.Cpu.halt();
    }
}

fn writeFramebuffer(context: *anyopaque, bytes: []const u8) void {
    const console: *FbConsole = @ptrCast(@alignCast(context));
    console.write(bytes);
}

fn reportInterrupt(code: u64, pc: u64) void {
    log.warn(.hal, "Unhandled interrupt code={d} pc=0x{x:0>16}", .{ code, pc });
}

fn handleTick() void {
    scheduler.onTimerTick();
    // A single CPU advances shared timers after releasing its run queue.
    if (percpu.currentCpuId() == 0) {
        @import("fs/vfs/log_stream.zig").onTick();
        process.timers.onTick();
    }
}

fn returnToUser(frame: *anyopaque) void {
    @import("process/signal_return.zig").onUserReturn(frame);
    scheduler.resumeUser();
}

fn handleExternalIrq() void {
    const ctrl = interrupts.controller() orelse return;
    const hart_id: u32 = @intCast(percpu.current().arch_id);
    var counted = false;
    while (ctrl.claim(hart_id)) |irq_id| {
        switch (interrupts.classify(irq_id)) {
            .timer_irq => {
                time.onTimerIrq();
                ctrl.complete(hart_id, irq_id);
                continue;
            },
            .software_ipi => {
                ctrl.complete(hart_id, irq_id);
                scheduler.onSoftwareIpi();
                continue;
            },
            else => {},
        }
        if (!counted) {
            _ = percpu.current().external_count.fetchAdd(1, .monotonic);
            counted = true;
        }
        const serial_irq = serial.handleIrq(irq_id, terminal.receive);
        // PCI INTx lines can be shared. Acknowledge all matching devices
        // before completing the interrupt at the controller.
        const net_irq = net.handleIrq(irq_id);
        const entropy_irq = entropy.handleIrq(irq_id);
        if (!serial_irq and !net_irq and !entropy_irq) log.debug(.irq, "Serviced external IRQ {d}", .{irq_id});
        ctrl.complete(hart_id, irq_id);
    }
}
