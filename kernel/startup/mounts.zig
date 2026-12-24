//! Bootstrap mount policy. Only the BSP installs volumes, before PID 1.
//! Every successful mount keeps its own reference to the supplied root.

const vfs = @import("../fs/vfs/mod.zig");
const mount_mod = vfs.mount_mod;
const VfsError = vfs.VfsError;
const block = @import("../drivers/block/device.zig");
const fatfs = @import("../fs/fat/vfs.zig");
const extfs = @import("../fs/ext/extfs.zig");
const boot_info = @import("../boot/boot_info.zig");
const mm_slab = @import("../memory/slab.zig");
const log = @import("../core/diagnostics/log.zig");
const tarfs = @import("../fs/tarfs.zig");
const devfs = @import("../fs/devfs.zig");
const console = @import("../tty/console.zig");
const pty = @import("../tty/pty.zig");

fn pollConsole(waiter: ?*@import("../core/sched/io_wait.zig").Waiter) u16 {
    return console.device().poll(waiter);
}

fn readConsole(bytes: []u8, nonblocking: bool) VfsError!usize {
    return console.device().read(bytes, nonblocking);
}

/// Mounts `/`, `/tmp`, `/dev` and `/proc` from `BootInfo.modules`.
pub fn mountRoots(info: *const boot_info.BootInfo) VfsError!void {
    const gpa = mm_slab.allocator();

    // Locate the USTAR Initrd boot module, if provided by Limine.
    var initrd_bytes: []const u8 = &.{};
    var initrd_path: []const u8 = "volatile ext2";
    if (info.modules.len > 0) {
        initrd_bytes = info.modules[0].bytes();
        initrd_path = info.modules[0].path;
    }

    const root_node = if (initrd_bytes.len > 0)
        try tarfs.mountFromBytes(gpa, initrd_bytes)
    else
        try extfs.temporary(gpa);
    defer root_node.release();
    try mount_mod.mount("/", root_node);

    const tmp_root = try extfs.temporary(gpa);
    defer tmp_root.release();
    try mount_mod.mount("/tmp", tmp_root);

    const dev_root = devfs.rootVnode(&.{
        .open_alias = pty.openAlias,
        .open_master = pty.openMaster,
        .lookup = pty.lookup,
        .readdir = pty.readdir,
        .read = readConsole,
        .poll = pollConsole,
        .write = console.write,
    });
    defer dev_root.release();
    try mount_mod.mount("/dev", dev_root);

    const ProcFs = @import("../fs/procfs/mod.zig").FileSystem(
        @import("../process/inspect.zig"),
        @import("../net/status.zig"),
        .{
            .terminal_number = pty.deviceNumberLocked,
            .read_system = @import("../process/monitor.zig").sample,
            .read_links = @import("../net/mod.zig").snapshotLinks,
        },
    );
    const proc_root = try ProcFs.root();
    defer proc_root.release();
    try mount_mod.mount("/proc", proc_root);

    vfs.publish();
    log.info(.vfs, "Mounted VFS: / ({s}, {d} module bytes), /tmp (volatile ext2), /dev (devfs), /proc (procfs)", .{
        initrd_path,
        initrd_bytes.len,
    });
}

/// Mounts the optional writable disk before any application starts.
pub fn mountData(disk: block.Device) VfsError!void {
    var family: @import("../fs/ext/lwext4.zig").Family = undefined;
    const ext = @import("../fs/ext/lwext4.zig").present(disk) catch return error.IoError;
    var fat_label: []const u8 = undefined;
    const root = if (ext) try extfs.mount(mm_slab.allocator(), disk, &family) else try fatfs.mount(mm_slab.allocator(), disk, &fat_label);
    defer root.release();
    try mount_mod.mount("/data", root);
    log.info(.vfs, "Mounted /data ({s})", .{if (ext) @tagName(family) else fat_label});
}

/// Probe read-only sources before starting PID 1. Skip unrelated boot disks.
pub fn mountMedia(disk: block.Device) VfsError!bool {
    const media = @import("../fs/media/mod.zig");
    const family = try media.detect(disk) orelse return false;
    const root = try media.mount(mm_slab.allocator(), disk, family);
    defer root.release();
    try mount_mod.mount("/media", root);
    log.info(.vfs, "Mounted /media ({s}, read-only)", .{@tagName(family)});
    return true;
}
