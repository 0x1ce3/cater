//! Interactive launcher and isolated QEMU fixtures.
//! Build graph only. All paths and steps belong to the current builder.

const std = @import("std");

const images = @import("images.zig");
const BootMode = @import("kernel.zig").BootMode;

/// Keep command-line policy local to the launcher.
pub fn register(b: *std.Build, qemu_runner_exe: *std.Build.Step.Compile, config: images.Config, guests: images.Set, ktest: bool) void {
    const arch = config.arch;
    const clock = config.clock;
    const smp_count = b.option(u32, "smp", "Number of QEMU virtual CPUs (default: 4)") orelse 4;
    const qemu = b.option([]const u8, "qemu", "Override the QEMU executable used for run and test-qemu");
    const udp_port = b.option(u16, "udp-port", "Forward a host loopback UDP port to guest port 2223");
    const echo_port = b.option(u16, "echo-port", "Forward a host loopback TCP port to guest port 2222");
    const Mode = @import("../tools/qemu/irq_mode.zig").Mode;
    const irq = b.option(Mode, "irq", "Interrupt controller (plic, aplic, imsic, gicv3 or ioapic)") orelse switch (arch) {
        .riscv64 => Mode.plic,
        .aarch64 => Mode.gicv3,
        .x86_64 => Mode.ioapic,
    };
    if ((irq == .gicv3) != (arch == .aarch64) or (irq == .ioapic) != (arch == .x86_64)) @panic("invalid interrupt controller for the selected CPU");
    const imsic_guests = b.option(u8, "imsic-guests", "Guest interrupt files per hart for -Dirq=imsic (0 to 7)") orelse 0;
    if (imsic_guests > 7 or (irq != .imsic and imsic_guests != 0)) @panic("invalid IMSIC guest file count");
    const msix = b.option(bool, "msix", "Expose MSI-X on PCI network and entropy devices") orelse true;
    const irq_options = [_][]const u8{ "--irq", @tagName(irq), "--imsic-guests", b.fmt("{d}", .{imsic_guests}), "--no-msix" };
    const irq_args = irq_options[0..if (msix) 4 else 5];
    const virtio_pci = b.option(bool, "virtio-pci", "Use modern PCI VirtIO devices instead of MMIO in QEMU") orelse (arch == .x86_64);
    if (arch == .x86_64 and !virtio_pci) @panic("Q35 requires PCI VirtIO");
    const net_links = b.option(u8, "net-links", "Ethernet adapters in the interactive guest (1 to 4)") orelse 1;
    if (net_links < 1 or net_links > 4) @panic("-Dnet-links must be in 1..4");
    const virtio_net = b.option(bool, "virtio-net", "Attach Ethernet for interactive runs") orelse true;
    const virtio_rng = b.option(bool, "virtio-rng", "Attach a VirtIO entropy source in QEMU") orelse true;
    const fw_code = b.option([]const u8, "fw-code", "Override path to EDK2 UEFI code firmware");
    const fw_vars = b.option([]const u8, "fw-vars", "Override path to EDK2 UEFI vars firmware");
    const fw_dir = b.option([]const u8, "fw-dir", "Limit EDK2 discovery to one installation");
    if (fw_dir != null and (fw_code != null or fw_vars != null)) @panic("use -Dfw-dir or explicit firmware paths");

    // An opt-in loopback peer for interactive transfers and measurements.
    const echo_step = b.step("tcp-echo", "Serve TCP echo on host loopback port 53538");
    const echo = b.addRunArtifact(qemu_runner_exe);
    echo.addArg("--tcp-echo");
    echo_step.dependOn(&echo.step);

    // Interactive QEMU run step.
    const run_step = b.step("run", "Boot Cater in interactive QEMU (Flanterm + serial)");
    const DataFs = enum { fat12, fat16, fat32, exfat, ext2, ext3, ext4 };
    const data_fs = b.option(DataFs, "data-fs", "Interactive filesystem (fat12, fat16, fat32, exfat, ext2, ext3 or ext4)") orelse .fat32;
    const media = b.option([]const u8, "media", "Read-only ISO 9660 or NTFS volume for /media");
    const serial_log = b.option(bool, "serial-log", "Save an interactive serial transcript under .cater/logs") orelse false;
    const run_qemu = b.addRunArtifact(qemu_runner_exe);
    if (serial_log and !ktest) run_qemu.addArg("--serial-log");
    if (!ktest and data_fs != .fat32) run_qemu.addArg(b.fmt("--data-{s}", .{@tagName(data_fs)}));
    if (media) |path| run_qemu.addArgs(&.{ "--media-image", path });
    run_qemu.addArgs(irq_args);
    run_qemu.addArg("--image");
    run_qemu.addFileArg(guests.selected.disk_img);
    run_qemu.addArgs(&.{ "--smp", b.fmt("{d}", .{smp_count}) });
    if (ktest) run_qemu.addArgs(&.{ "--test", "--clock", @tagName(clock) });
    if (udp_port) |port| run_qemu.addArgs(&.{ "--udp-port", b.fmt("{d}", .{port}) });
    if (echo_port) |port| run_qemu.addArgs(&.{ "--echo-port", b.fmt("{d}", .{port}) });
    if (qemu) |path| run_qemu.addArgs(&.{ "--qemu", path });
    if (virtio_pci) run_qemu.addArg("--virtio-pci");
    if (!virtio_rng) run_qemu.addArg("--no-rng");
    if (!virtio_net) run_qemu.addArg("--no-net");
    if (net_links > 1) run_qemu.addArgs(&.{ "--net-links", b.fmt("{d}", .{net_links}) });
    if (fw_code) |p| run_qemu.addArgs(&.{ "--fw-code", p });
    if (fw_dir) |p| run_qemu.addArgs(&.{ "--fw-dir", p });
    if (fw_vars) |p| run_qemu.addArgs(&.{ "--fw-vars", p });
    run_step.dependOn(&run_qemu.step);

    // Only the dedicated PCI fixture image can reset firmware assignments.
    inline for (.{ BootMode.selftest, BootMode.pci_assignment }) |mode| {
        const assignment = mode == .pci_assignment;
        const image = if (assignment) guests.pci_assignment else guests.selftest;
        const step = if (assignment)
            b.step("test-pci", "Restore PCI bus numbers, memory BARs and bridge windows across two test boots")
        else
            b.step("test-qemu", "Run headless SMP, storage and network tests across two QEMU boots");
        const runner = b.addRunArtifact(qemu_runner_exe);
        runner.addArgs(irq_args);
        runner.addArg("--image");
        runner.addFileArg(image.disk_img);
        runner.addArgs(&.{ "--smp", b.fmt("{d}", .{smp_count}), "--test", "--clock", @tagName(clock) });
        if (qemu) |path| runner.addArgs(&.{ "--qemu", path });
        if (assignment or virtio_pci) runner.addArg("--virtio-pci");
        if (assignment) runner.addArg("--pci-assignment");
        if (!virtio_rng) runner.addArg("--no-rng");
        if (fw_code) |p| runner.addArgs(&.{ "--fw-code", p });
        if (fw_dir) |p| runner.addArgs(&.{ "--fw-dir", p });
        if (fw_vars) |p| runner.addArgs(&.{ "--fw-vars", p });
        step.dependOn(&runner.step);
    }

    inline for (.{
        .{ "msix", "Check dedicated messages and shared PCI pins on four Ethernet links" },
        .{ "links", "Verify offline routing, two Ethernet adapters, Linux queries and concurrent traffic" },
        .{ "groups", "Verify IPv4 broadcast, multicast and IGMP on an isolated Ethernet link" },
        .{ "ipv6", "Verify IPv6 discovery, routing, UDP and MLD on an isolated Ethernet link" },
        .{ "exchange", "Exchange files on a private disk (-- save|check ID)" },
        .{ "fat12", "Check a private fat12 disk over two boots (-- [--seed IMAGE] [--save NEW])" },
        .{ "fat16", "Check a private fat16 disk over two boots (-- [--seed IMAGE] [--save NEW])" },
        .{ "fat32", "Check a private fat32 disk over two boots (-- [--seed IMAGE] [--save NEW])" },
        .{ "exfat", "Check a private exfat disk over two boots (-- [--seed IMAGE] [--save NEW])" },
        .{ "ext2", "Check a private ext2 disk over two boots (-- [--seed IMAGE] [--save NEW])" },
        .{ "ext3", "Check a private ext3 disk over two boots (-- [--seed IMAGE] [--save NEW])" },
        .{ "ext4", "Check a private ext4 disk over two boots (-- [--seed IMAGE] [--save NEW])" },
        .{ "media", "Read a separate -Dmedia image and copy files to a private -Ddata-fs disk" },
        .{ "services", "Check PID 1 service control and persistent startup across two normal boots" },
    }) |fixture| {
        const step = b.step("test-" ++ fixture[0], fixture[1]);
        const runner = b.addRunArtifact(qemu_runner_exe);
        const mixed = comptime std.mem.eql(u8, fixture[0], "msix");
        if (mixed) {
            switch (arch) {
                .riscv64 => runner.addArgs(&.{ "--irq", "imsic", "--imsic-guests", "7" }),
                .aarch64 => runner.addArgs(&.{ "--irq", "gicv3" }),
                .x86_64 => runner.addArgs(&.{ "--irq", "ioapic" }),
            }
        } else runner.addArgs(irq_args);
        runner.addArg("--image");
        // Exercise the shipped archive on two full PID 1 boots.
        const production = comptime std.mem.eql(u8, fixture[0], "services");
        runner.addFileArg(if (production) guests.system.disk_img else guests.verification.disk_img);
        runner.addArgs(&.{ "--smp", b.fmt("{d}", .{smp_count}) });
        if (qemu) |path| runner.addArgs(&.{ "--qemu", path });
        if (mixed or virtio_pci) runner.addArg("--virtio-pci");
        if (!virtio_rng) runner.addArg("--no-rng");
        if (fw_code) |p| runner.addArgs(&.{ "--fw-code", p });
        if (fw_dir) |p| runner.addArgs(&.{ "--fw-dir", p });
        if (fw_vars) |p| runner.addArgs(&.{ "--fw-vars", p });
        if (comptime std.mem.eql(u8, fixture[0], "media")) {
            if (media) |path| runner.addArgs(&.{ "--media-image", path });
            runner.addArg(b.fmt("--data-{s}", .{@tagName(data_fs)}));
        }
        runner.addArg("--" ++ fixture[0]);
        if (comptime std.mem.eql(u8, fixture[0], "exchange") or @hasField(DataFs, fixture[0])) runner.addPassthruArgs();
        step.dependOn(&runner.step);
    }
}
