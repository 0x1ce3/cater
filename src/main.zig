//! Cater Kernel root module and bootstrap orchestrator.
//!
//! Exports `kernelMain` invoked by the bootloader adapter (`src/boot/`) with a
//! normalized `BootInfo` structure, wires Zig's root `panic` handler, and
//! coordinates layered initialization across diagnostics, HAL, FDT drivers,
//! traps/timers, 3-tier memory management, 4-hart SMP, preemptive scheduling,
//! objects and IPC, executive subsystems, and ABI personalities.

const std = @import("std");
const build_options = @import("build_options");
const boot_info = @import("boot/boot_info.zig");
const hal = @import("hal/hal.zig");
const log = @import("ke/log.zig");
const panic_mod = @import("ke/panic.zig");
const time = @import("ke/time.zig");
const percpu = @import("ke/percpu.zig");
const scheduler = @import("ke/sched/scheduler.zig");
const FbConsole = @import("drivers/video/fb_console.zig").FbConsole;
const fdt = @import("drivers/bus/fdt.zig");
const ns16550a = @import("drivers/serial/ns16550a.zig");
const pci = @import("drivers/bus/pci.zig");
const virtio_mmio = @import("drivers/bus/virtio_mmio.zig");
const virtio_pci = @import("drivers/bus/virtio_pci.zig");
const block = @import("drivers/block/device.zig");
const virtio_net = @import("drivers/net/virtio_net.zig");
const ethernet = @import("drivers/net/device.zig");
const virtio_blk = @import("drivers/block/virtio_blk.zig");
const rng = @import("drivers/entropy/device.zig");
const virtio_rng = @import("drivers/entropy/virtio_rng.zig");
const interrupts = @import("drivers/irq/platform.zig");
const sifive_test = @import("drivers/system/sifive_test.zig");
const mm_frame = @import("mm/frame.zig");
const mm_slab = @import("mm/slab.zig");
const mm_kernel = @import("mm/kernel_space.zig");
const subsystems = @import("subsystems/mod.zig");
const personalities = @import("personalities/mod.zig");
const ktest = @import("ktest/mod.zig");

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

    // 3. Discover platform hardware topology via Flattened Device Tree (`libfdt`).
    var timebase_hz: u64 = 10_000_000;
    var dtb_total_size: u64 = 0;
    var device_tree: ?fdt.DeviceTree = null;
    var irq_probe: ?interrupts.Probe = null;
    if (info.dtb_phys) |dtb_phys| {
        if (fdt.DeviceTree.initFromPhys(dtb_phys)) |dt| {
            device_tree = dt;
            dtb_total_size = dt.total_size;
            log.info(.fdt, "Validated DTB at phys=0x{x:0>16} ({d} bytes)", .{
                dtb_phys.value,
                dt.total_size,
            });
            if (dt.readTimebaseFrequency()) |hz| {
                timebase_hz = hz;
            }
            irq_probe = interrupts.Probe.discover(dt);
            discoverPlatformDevices(dt, irq_probe);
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

    // 6. Map FDT-discovered MMIO devices into kernel VMAR and activate UART, interrupt controller and SiFive Test.
    activatePlatformMmioDevices(irq_probe) catch |e| {
        log.err(.fdt, "Failed to map platform MMIO devices: {s}", .{@errorName(e)});
    };

    const rtc_ns = if (build_options.clock == .auto and device_tree != null) blk: {
        const clock = @import("drivers/system/goldfish_rtc.zig").probe(device_tree.?) orelse break :blk null;
        break :blk @import("subsystems/rtc.zig").start(clock);
    } else null;
    const source = time.initWall(rtc_ns, if (build_options.clock == .uptime) null else info.boot_timestamp);
    log.info(.boot, "Wall clock source={s} epoch_us={d}", .{ @tagName(source), time.epochUs() });

    var data_disk: ?block.Device = null;
    var nics: [@import("abi/net_link.zig").capacity]ethernet.Device = undefined;
    var nic_count: usize = 0;
    var entropy: ?rng.Device = null;
    if (device_tree) |dt| {
        const allocator = mm_slab.allocator();
        var slots = virtio_mmio.Iterator{ .tree = dt, .domain = interrupts.routing() };
        while (slots.next()) |regs| {
            if (regs.id == 1 and nic_count < nics.len and interrupts.controller() != null) {
                if (virtio_net.probe(.{ .mmio = regs }, regs.irq, allocator)) |dev| {
                    nics[nic_count] = dev;
                    nic_count += 1;
                }
            }
            if (regs.id == 2 and data_disk == null)
                data_disk = virtio_blk.probe(.{ .mmio = regs }, allocator);
            if (regs.id == 4 and entropy == null and interrupts.controller() != null)
                entropy = virtio_rng.probe(.{ .mmio = regs }, regs.irq, allocator);
        }
        if (pci.Host.discover(dt, allocator, interrupts.routing())) |host| {
            var bus = host;
            bus.prepare(build_options.pci_assignment) catch |err| log.warn(.pci, "PCI resource validation failed ({s})", .{@errorName(err)});
            var messages = interrupts.messages(bus.msi_parent);
            while (bus.next()) |ep| {
                const id = virtio_pci.deviceId(ep) orelse continue;
                if (id == 1 and (nic_count == nics.len or interrupts.controller() == null)) continue;
                if (id == 2 and data_disk != null) continue;
                if (id == 4 and (entropy != null or interrupts.controller() == null)) continue;
                const regs = virtio_pci.Registers.init(ep, messages.offer()) catch |err| {
                    log.warn(.pci, "Skipping VirtIO device {x} ({s})", .{ ep.device, @errorName(err) });
                    continue;
                };
                if (id == 1) {
                    if (virtio_net.probe(.{ .pci = regs }, ep.irq, allocator)) |dev| {
                        regs.describe(ep, dev.irq);
                        messages.commit(dev.irq);
                        nics[nic_count] = dev;
                        nic_count += 1;
                    }
                }
                if (id == 2) {
                    data_disk = virtio_blk.probe(.{ .pci = regs }, allocator);
                    if (data_disk != null) regs.describe(ep, null);
                }
                if (id == 4) {
                    entropy = virtio_rng.probe(.{ .pci = regs }, ep.irq, allocator);
                    if (entropy) |dev| {
                        regs.describe(ep, dev.irq);
                        messages.commit(dev.irq);
                    }
                }
            }
            bus.publish();
        }
    }

    // 7. Wire scheduler, IPI, timer, and panic stop hooks, then enable interrupts on BSP.
    // This frame remains on the BSP idle stack for the lifetime of the kernel.
    const services = @import("ke/sched/resources.zig").Services{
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
        .on_exception = subsystems.proc.process.handleTrapException,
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
    if (entropy) |device| {
        subsystems.entropy.start(device, interrupts.controller().?, @intCast(percpu.current().arch_id));
    } else log.warn(.entropy, "No entropy device, omitting AT_RANDOM", .{});
    subsystems.initAll(info);
    _ = scheduler.spawn("child-reaper", subsystems.proc.process.reapDetached, 0, 0) catch @panic("failed to spawn child reaper");
    if (data_disk) |disk| {
        subsystems.vfs.mountData(disk) catch |err| {
            log.warn(.vfs, "Skipping /data ({s})", .{@errorName(err)});
        };
    }
    subsystems.net.start(nics[0..nic_count], mm_slab.allocator(), interrupts.controller(), @intCast(percpu.current().arch_id)) catch |err| {
        log.warn(.net, "Network unavailable ({s})", .{@errorName(err)});
    };
    personalities.init();

    if (build_options.ktest) {
        _ = scheduler.spawn("ktest-main", ktest.runAll, 0, 0) catch @panic("failed to spawn ktest thread");
    } else {
        const init_path = parseInitPath(info.cmdline);
        const init_pid = subsystems.proc.process.spawnFromVfs(
            null,
            init_path,
            &.{init_path},
            &.{ "PATH=/bin", "TERM=ansi" },
        ) catch |e| {
            log.fatal(.boot, "Failed to spawn PID 1 '{s}': {s}", .{ init_path, @errorName(e) });
            @panic("PID 1 spawn failed");
        };
        log.info(.boot, "Cater Kernel ready on {d} CPUs; spawned PID {d} ({s}) in U-mode", .{
            online,
            init_pid,
            init_path,
        });
    }

    // BSP transitions into its per-CPU idle loop.
    while (true) {
        if (percpu.current().need_resched.swap(false, .acq_rel)) {
            scheduler.yield();
        }
        hal.Cpu.halt();
    }
}

fn parseInitPath(cmdline: []const u8) []const u8 {
    var it = std.mem.tokenizeScalar(u8, cmdline, ' ');
    while (it.next()) |tok| {
        if (std.mem.startsWith(u8, tok, "init=")) {
            const val = tok["init=".len..];
            if (val.len > 0) return val;
        }
    }
    return "/bin/init";
}

fn discoverPlatformDevices(dt: fdt.DeviceTree, probe: ?interrupts.Probe) void {
    const uart_compat = [_][:0]const u8{ "ns16550a", "ns16550" };
    if (dt.findFirstCompatible(&uart_compat)) |node| {
        if (dt.readFirstReg(node)) |reg| {
            const irq = if (probe) |selected| dt.readInterrupt(node, selected.domain) else null;
            ns16550a.primary = ns16550a.Ns16550a.discover(reg.phys_base, reg.size, irq);
            log.info(.fdt, "Discovered NS16550A UART phys=0x{x:0>16} size=0x{x} irq={any}", .{
                reg.phys_base.value,
                reg.size,
                irq,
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

fn activatePlatformMmioDevices(irq_probe: ?interrupts.Probe) !void {
    if (ns16550a.primary.discovered) {
        const va = try mm_kernel.mapMmio(ns16550a.primary.phys_base, ns16550a.primary.mmio_size);
        ns16550a.primary.activateMmio(va);
        log.setSerialSink(ns16550a.primaryWriteByte);
        log.info(.fdt, "Activated MMIO NS16550A UART at virt=0x{x:0>16}", .{va.value});
    }
    if (sifive_test.primary.discovered) {
        const va = try mm_kernel.mapMmio(sifive_test.primary.phys_base, sifive_test.primary.mmio_size);
        sifive_test.primary.activateMmio(va);
        log.info(.fdt, "Activated MMIO SiFive Test Finisher at virt=0x{x:0>16}", .{va.value});
    }
    if (irq_probe) |probe| {
        interrupts.activate(probe, mm_slab.allocator()) catch |err| {
            log.err(.irq, "Cannot activate {s} ({s})", .{ probe.kind.name(), @errorName(err) });
            return;
        };
        const cpu = percpu.current();
        const hart: u32 = @intCast(cpu.arch_id);
        log.info(.irq, "IRQ controller {s} sources={d} cpus={d} hart={d} context={d} messages={d}", .{
            probe.kind.name(),                                          probe.domain.sources, percpu.totalCount(), hart, probe.contexts[cpu.cpu_id],
            if (probe.files) |files| files.identities else @as(u16, 0),
        });
        if (ns16550a.primary.initialized) {
            if (ns16550a.primary.irq_num) |uart_irq| {
                ns16550a.primary.enableRxInterrupt();
                interrupts.controller().?.enableIrq(hart, uart_irq, 1, .serial);
                log.info(.irq, "Enabled UART RX interrupt IRQ {d} on BSP hart {d}", .{ uart_irq, hart });
            }
        }
    } else log.warn(.irq, "No supported supervisor interrupt controller", .{});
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
    // A single hart advances shared timers after releasing its run queue.
    if (percpu.currentCpuId() == 0) {
        @import("subsystems/vfs/log_stream.zig").onTick();
        subsystems.proc.process.timers.onTick();
    }
}

fn returnToUser(frame: *anyopaque) void {
    subsystems.proc.process.signal.onUserReturn(frame);
    scheduler.resumeUser();
}

fn handleExternalIrq() void {
    _ = percpu.current().external_count.fetchAdd(1, .monotonic);
    const ctrl = interrupts.controller() orelse return;
    const hart_id: u32 = @intCast(percpu.current().arch_id);
    while (ctrl.claim(hart_id)) |irq_id| {
        const serial_irq = ns16550a.primary.irq_num == irq_id;
        if (serial_irq) ns16550a.primary.handleIrq(subsystems.terminal.receive);
        // PCI INTx lines can be shared. Acknowledge all matching devices
        // before completing the interrupt at the controller.
        const net_irq = subsystems.net.handleIrq(irq_id);
        const entropy_irq = subsystems.entropy.handleIrq(irq_id);
        if (!serial_irq and !net_irq and !entropy_irq) log.debug(.irq, "Serviced external IRQ {d}", .{irq_id});
        ctrl.complete(hart_id, irq_id);
    }
}
