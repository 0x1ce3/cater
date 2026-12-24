//! Host-side unit test entry aggregating all architecture-independent kernel modules.
//!
//! Keeps module root at `kernel/` so relative cross-package imports remain within
//! the module boundary.

const std = @import("std");

fn allocationSource() std.mem.Allocator {
    return std.testing.allocator;
}

comptime {
    @import("fs/runtime.zig").bind(allocationSource);
    _ = @import("boot/efi.zig");
    _ = @import("boot/opensbi.zig");
    _ = @import("hal/cpu.zig");
    _ = @import("hal/arch/riscv64/mmu.zig");
    _ = @import("hal/arch/aarch64/mmu.zig");
    _ = @import("hal/arch/aarch64/trap.zig");
    _ = @import("hal/arch/aarch64/signal.zig");
    _ = @import("hal/arch/x86_64/mmu.zig");
    _ = @import("hal/arch/x86_64/trap.zig");
    _ = @import("hal/arch/x86_64/signal.zig");
    _ = @import("syscalls/linux/local_controls.zig");
    _ = @import("syscalls/linux/select_sets.zig");
    _ = @import("net/socket/local_index.zig");
    _ = @import("fs/events/state.zig");
    _ = @import("fs/vfs/timestamps.zig");
    _ = @import("fs/vfs/pipe_buffer.zig");
    _ = @import("fs/locks/state.zig");
    _ = @import("fs/vfs/notify_state.zig");
    _ = @import("fs/procfs/locks.zig");
    _ = @import("core/deadline.zig");
    _ = @import("drivers/system/cmos.zig");
    _ = @import("drivers/bus/acpi.zig");
    _ = @import("drivers/bus/q35.zig");
    _ = @import("drivers/bus/pci_layout.zig");
    _ = @import("drivers/bus/msix.zig");
    _ = @import("drivers/bus/pci_resources.zig");
    _ = @import("drivers/bus/pci_config.zig");
    _ = @import("drivers/bus/pci_buses.zig");
    _ = @import("drivers/bus/irq_layout.zig");
    _ = @import("drivers/irq/ioapic.zig");
    _ = @import("drivers/irq/its.zig");
    _ = @import("drivers/irq/irq_test.zig");
    _ = @import("drivers/entropy/virtio_rng.zig");
    _ = @import("core/sched/runtime.zig");
    _ = @import("core/epoch.zig");
    _ = @import("core/sched/meter.zig");
    _ = @import("core/sched/cpu_set.zig");
    _ = @import("core/sched/fair.zig");
    _ = @import("lib/align.zig");
    _ = @import("lib/bitmap.zig");
    _ = @import("lib/ring_buffer.zig");
    _ = @import("memory/addr.zig");
    _ = @import("memory/frame.zig");
    _ = @import("memory/footprint.zig");
    _ = @import("memory/slab.zig");
    _ = @import("objects/handle.zig");
    _ = @import("drivers/entropy/service.zig");
    _ = @import("process/fd_table.zig");
    _ = @import("process/elf_loader.zig");
    _ = @import("net/ipv4/mod.zig");
    _ = @import("net/netlink/rtnetlink.zig");
    _ = @import("net/route.zig");
    _ = @import("net/tcp/table.zig");
    _ = @import("net/ipv6/mld.zig");
    _ = @import("net/ipv6/mod.zig");
    _ = @import("net/udp/udp6.zig");
    _ = @import("net/ipv4/igmp.zig");
    _ = @import("net/ipv6/neighbor.zig");
    _ = @import("net/ipv6/autoconf.zig");
    _ = @import("net/ipv6/wire.zig");
    _ = @import("net/ipv4/ip_options.zig");
    _ = @import("process/signals.zig");
    _ = @import("process/child_wait.zig");
    _ = @import("process/usage.zig");
    _ = @import("process/timers.zig");
    _ = @import("process/limits.zig");
    _ = @import("process/scheduling.zig");
    _ = @import("tty/line.zig");
    _ = @import("tty/output.zig");
    _ = @import("process/futex.zig");
    _ = @import("core/diagnostics/log_history.zig");
    _ = @import("fs/procfs/key.zig");
    _ = @import("fs/procfs/records.zig");
    _ = @import("fs/procfs/system.zig");
    _ = @import("fs/procfs/network.zig").Renderer(@import("net/status.zig").Row);
    _ = @import("fs/vfs/mount.zig");
    _ = @import("fs/vfs/vnode.zig");
    _ = @import("fs/media/reader.zig");
    _ = @import("fs/fat/fatfs.zig");
    _ = @import("fs/fat/volume.zig");
    _ = @import("fs/fat/time.zig");
    _ = @import("fs/ext/lwext4.zig");
}
