//! Host-side unit test entry aggregating all architecture-independent kernel modules.
//!
//! Keeps module root at `src/` so relative cross-package imports remain within
//! the module boundary.

comptime {
    _ = @import("abi/mod.zig");
    _ = @import("abi/linux_call.zig");
    _ = @import("boot/efi.zig");
    _ = @import("hal/arch/aarch64/mmu.zig");
    _ = @import("hal/arch/aarch64/trap.zig");
    _ = @import("hal/arch/aarch64/signal.zig");
    _ = @import("abi/cmsg.zig");
    _ = @import("abi/usage.zig");
    _ = @import("personalities/local_controls.zig");
    _ = @import("personalities/select_sets.zig");
    _ = @import("subsystems/net/local_index.zig");
    _ = @import("subsystems/vfs/event_state.zig");
    _ = @import("subsystems/vfs/timestamps.zig");
    _ = @import("subsystems/vfs/pipe_buffer.zig");
    _ = @import("subsystems/vfs/lock_state.zig");
    _ = @import("subsystems/vfs/notify_state.zig");
    _ = @import("subsystems/procfs/locks.zig");
    _ = @import("subsystems/timer.zig");
    _ = @import("drivers/bus/pci_layout.zig");
    _ = @import("drivers/bus/msix.zig");
    _ = @import("drivers/bus/pci_resources.zig");
    _ = @import("drivers/bus/pci_config.zig");
    _ = @import("drivers/bus/pci_buses.zig");
    _ = @import("drivers/irq/layout.zig");
    _ = @import("drivers/irq/its.zig");
    _ = @import("drivers/irq/irq_test.zig");
    _ = @import("drivers/entropy/virtio_rng.zig");
    _ = @import("ke/sched/runtime.zig");
    _ = @import("ke/epoch.zig");
    _ = @import("ke/sched/meter.zig");
    _ = @import("ke/sched/cpu_set.zig");
    _ = @import("ke/sched/fair.zig");
    _ = @import("lib/align.zig");
    _ = @import("lib/bitmap.zig");
    _ = @import("lib/ring_buffer.zig");
    _ = @import("mm/addr.zig");
    _ = @import("mm/frame.zig");
    _ = @import("mm/footprint.zig");
    _ = @import("mm/slab.zig");
    _ = @import("ob/handle.zig");
    _ = @import("subsystems/entropy.zig");
    _ = @import("subsystems/proc/elf_loader.zig");
    _ = @import("subsystems/net/ipv4.zig");
    _ = @import("subsystems/net/rtnetlink.zig");
    _ = @import("subsystems/net/route.zig");
    _ = @import("subsystems/net/tcp_table.zig");
    _ = @import("subsystems/net/mld.zig");
    _ = @import("subsystems/net/ipv6.zig");
    _ = @import("subsystems/net/udp6.zig");
    _ = @import("subsystems/net/igmp.zig");
    _ = @import("subsystems/net/neighbor.zig");
    _ = @import("subsystems/net/autoconf.zig");
    _ = @import("subsystems/net/ipv6_wire.zig");
    _ = @import("subsystems/net/ip_options.zig");
    _ = @import("subsystems/proc/signals.zig");
    _ = @import("subsystems/proc/child_wait.zig");
    _ = @import("subsystems/proc/usage.zig");
    _ = @import("subsystems/proc/timers.zig");
    _ = @import("subsystems/proc/limits.zig");
    _ = @import("subsystems/proc/scheduling.zig");
    _ = @import("subsystems/tty/line.zig");
    _ = @import("subsystems/tty/output.zig");
    _ = @import("subsystems/proc/futex.zig");
    _ = @import("ke/log_history.zig");
    _ = @import("subsystems/procfs/key.zig");
    _ = @import("subsystems/procfs/records.zig");
    _ = @import("subsystems/procfs/system.zig");
    _ = @import("subsystems/procfs/network.zig");
    _ = @import("subsystems/vfs/mount.zig");
    _ = @import("subsystems/vfs/vnode.zig");
    _ = @import("subsystems/vfs/fat32_test.zig");
}
