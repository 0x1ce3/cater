//! Cross-platform QEMU RISC-V 64 launcher and headless self-test runner.
//!
//! Automatically discovers EDK2 RISC-V 64 UEFI firmware across Windows and
//! Linux installations, prepares a writable NVRAM vars copy, launches QEMU
//! with `-machine virt,acpi=off` (ensuring EDK2 supplies the Flattened Device
//! Tree to Limine). In test mode two independent boots share one temporary
//! disk and must report the write and readback within their own timeouts.

const std = @import("std");
const Io = std.Io;
const mkimage = @import("mkimage.zig");
const inspect_disk = @import("inspect_disk.zig");
const mem = std.mem;

const pflash_size: usize = 32 * 1024 * 1024;

const default_code_candidates = [_][]const u8{
    "C:\\Program Files\\qemu\\share\\edk2-riscv64-code.fd",
    "/usr/share/qemu-efi-riscv64/RISCV_VIRT_CODE.fd",
    "/usr/share/qemu/edk2-riscv64-code.fd",
    "/usr/share/edk2/riscv/RISCV_VIRT_CODE.fd",
    "/opt/homebrew/share/qemu/edk2-riscv64-code.fd",
};

const default_vars_candidates = [_][]const u8{
    "C:\\Program Files\\qemu\\share\\edk2-riscv64-vars.fd",
    "/usr/share/qemu-efi-riscv64/RISCV_VIRT_VARS.fd",
    "/usr/share/qemu/edk2-riscv64-vars.fd",
    "/usr/share/edk2/riscv/RISCV_VIRT_VARS.fd",
    "/opt/homebrew/share/qemu/edk2-riscv64-vars.fd",
};

/// Host CLI entry point.
pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);

    if (args.len == 2 and mem.eql(u8, args[1], "--tcp-echo")) {
        const address: Io.net.IpAddress = .{ .ip4 = .loopback(53538) };
        var server = try address.listen(io, .{ .reuse_address = true });
        defer server.deinit(io);
        std.debug.print("TCP echo listening on 127.0.0.1:53538\n", .{});
        serveTcp(io, &server, .echo);
        return error.EchoServerStopped;
    }

    var image_path: ?[]const u8 = null;
    var vars_out_path: []const u8 = "zig-out/firmware/edk2-riscv64-vars.fd";
    var fw_code_override: ?[]const u8 = null;
    var fw_vars_override: ?[]const u8 = null;
    var smp_str: []const u8 = "4";
    var memory_str: []const u8 = "256M";
    var test_mode: bool = false;
    var pci = false;
    var rng = true;
    var executable: []const u8 = "qemu-system-riscv64";
    var headless: bool = false;
    var expect_marker: []const u8 = "[KTEST] ALL TESTS PASSED";
    var timeout_sec: u64 = 60;
    var echo_port: ?u16 = null;
    var udp_port: ?u16 = null;

    var idx: usize = 1;
    while (idx < args.len) : (idx += 1) {
        const arg = args[idx];
        if (mem.eql(u8, arg, "--image") and idx + 1 < args.len) {
            idx += 1;
            image_path = args[idx];
        } else if (mem.eql(u8, arg, "--vars-out") and idx + 1 < args.len) {
            idx += 1;
            vars_out_path = args[idx];
        } else if (mem.eql(u8, arg, "--fw-code") and idx + 1 < args.len) {
            idx += 1;
            fw_code_override = args[idx];
        } else if (mem.eql(u8, arg, "--fw-vars") and idx + 1 < args.len) {
            idx += 1;
            fw_vars_override = args[idx];
        } else if (mem.eql(u8, arg, "--smp") and idx + 1 < args.len) {
            idx += 1;
            smp_str = args[idx];
        } else if (mem.eql(u8, arg, "--memory") and idx + 1 < args.len) {
            idx += 1;
            memory_str = args[idx];
        } else if (mem.eql(u8, arg, "--expect") and idx + 1 < args.len) {
            idx += 1;
            expect_marker = args[idx];
        } else if (mem.eql(u8, arg, "--timeout") and idx + 1 < args.len) {
            idx += 1;
            timeout_sec = try std.fmt.parseInt(u64, args[idx], 10);
        } else if (mem.eql(u8, arg, "--qemu") and idx + 1 < args.len) {
            idx += 1;
            executable = args[idx];
        } else if (mem.eql(u8, arg, "--udp-port") and idx + 1 < args.len) {
            idx += 1;
            udp_port = try std.fmt.parseInt(u16, args[idx], 10);
            if (udp_port == 0) return error.InvalidArguments;
        } else if (mem.eql(u8, arg, "--echo-port") and idx + 1 < args.len) {
            idx += 1;
            echo_port = try std.fmt.parseInt(u16, args[idx], 10);
            if (echo_port == 0) return error.InvalidArguments;
        } else if (mem.eql(u8, arg, "--virtio-pci")) {
            pci = true;
        } else if (mem.eql(u8, arg, "--no-rng")) {
            rng = false;
        } else if (mem.eql(u8, arg, "--test")) {
            test_mode = true;
            headless = true;
        } else if (mem.eql(u8, arg, "--headless")) {
            headless = true;
        } else {
            std.debug.print("qemu_runner: unknown argument: {s}\n", .{arg});
            return error.InvalidArguments;
        }
    }

    const img = image_path orelse {
        std.debug.print("qemu_runner: missing required --image <path>\n", .{});
        return error.MissingImage;
    };

    const fw_code = findFirmware(io, fw_code_override, &default_code_candidates) orelse {
        std.debug.print("qemu_runner: could not locate edk2-riscv64-code.fd; pass -Dfw-code=<path>\n", .{});
        return error.FirmwareNotFound;
    };
    const fw_vars_src = findFirmware(io, fw_vars_override, &default_vars_candidates);

    try prepareWritableVars(io, arena, fw_vars_src, vars_out_path);

    // Test boots share only their own scratch disk. Interactive data lives
    // outside the build cache so installing a new kernel preserves user files.
    const data_path = if (test_mode) blk: {
        var nonce: u64 = undefined;
        io.random(mem.asBytes(&nonce));
        const path = try std.fmt.allocPrint(arena, "zig-out/img/ktest-{x}.img", .{nonce});
        try mkimage.createDataDisk(io, arena, path);
        break :blk path;
    } else blk: {
        const path = "cater-data.img";
        if (!fileExists(io, path)) try mkimage.createDataDisk(io, arena, path);
        break :blk path;
    };
    defer if (test_mode) Io.Dir.cwd().deleteFile(io, data_path) catch {};

    const pflash0 = try std.fmt.allocPrint(arena, "if=pflash,format=raw,unit=0,readonly=on,file={s}", .{fw_code});
    const pflash1 = try std.fmt.allocPrint(arena, "if=pflash,format=raw,unit=1,file={s}", .{vars_out_path});
    const drive_hd0 = try std.fmt.allocPrint(arena, "if=none,format=raw,id=hd0,readonly=on,file={s}", .{img});
    const drive_data = try std.fmt.allocPrint(arena, "if=none,format=raw,id=data,file={s}", .{data_path});

    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{
        executable,
        "-machine",
        "virt,acpi=off",
        "-cpu",
        "rv64",
        "-smp",
        smp_str,
        "-m",
        memory_str,
        "-no-reboot",
        "-drive",
        pflash0,
        "-drive",
        pflash1,
        "-drive",
        drive_hd0,
        "-device",
        if (pci) "virtio-blk-pci,disable-legacy=on,drive=hd0,bootindex=1" else "virtio-blk-device,drive=hd0,bootindex=1",
        "-drive",
        drive_data,
        "-device",
        if (pci) "virtio-blk-pci,disable-legacy=on,drive=data" else "virtio-blk-device,drive=data",
        "-device",
        "bochs-display",
    });

    if (headless) {
        try argv.appendSlice(arena, &.{ "-display", "none", "-serial", "stdio" });
    } else {
        try argv.appendSlice(arena, &.{ "-serial", "stdio" });
    }

    const rng_index = argv.items.len + 1;
    if (rng) try argv.appendSlice(arena, &.{ "-device", if (pci) "virtio-rng-pci,disable-legacy=on" else "virtio-rng-device" });
    const netdev_index = argv.items.len + 1;
    // Test and opt-in interactive listeners are visible on host loopback only.
    const forward = if (test_mode) @as(?u16, 53536) else echo_port;
    var network: []const u8 = if (forward) |port|
        try std.fmt.allocPrint(arena, "user,id=net0,ipv6=off,hostfwd=tcp:127.0.0.1:{d}-10.0.2.15:2222", .{port})
    else
        "user,id=net0,ipv6=off";
    const udp_forward = if (test_mode) @as(?u16, 53537) else udp_port;
    if (udp_forward) |port| network = try std.fmt.allocPrint(arena, "{s},hostfwd=udp:127.0.0.1:{d}-10.0.2.15:2223", .{ network, port });
    try argv.appendSlice(arena, &.{ "-netdev", network });
    const mmio_net = "virtio-net-device,netdev=net0,mac=52:54:00:ca:7e:15";
    const pci_net = "virtio-net-pci,disable-legacy=on,netdev=net0,mac=52:54:00:ca:7e:15";
    const common_len = argv.items.len;
    try argv.appendSlice(arena, &.{ "-device", if (pci) pci_net else mmio_net });
    if (!test_mode) {
        var child = try std.process.spawn(io, .{
            .argv = argv.items,
            .stdin = .inherit,
            .stdout = .inherit,
            .stderr = .inherit,
        });
        const term = try child.wait(io);
        if (!term.success()) {
            std.debug.print("qemu_runner: QEMU exited with status: {f}\n", .{term});
            return error.QemuFailed;
        }
        return;
    }

    // SLIRP maps the guest gateway to host loopback. Both fixtures stay
    // local and share a port number across the two transport protocols.
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(53535) };
    const socket = address.bind(io, .{ .mode = .dgram, .protocol = .udp }) catch |err| {
        std.debug.print("Cannot bind the DNS test server to 127.0.0.1:53535 ({s})\n", .{@errorName(err)});
        return err;
    };
    defer socket.close(io);
    var dns = try io.concurrent(serveDns, .{ io, socket });
    defer dns.cancel(io);

    const other: Io.net.IpAddress = .{ .ip4 = .loopback(53536) };
    const echo = try other.bind(io, .{ .mode = .dgram, .protocol = .udp });
    defer echo.close(io);
    var datagrams = try io.concurrent(serveUdp, .{ io, echo });
    defer datagrams.cancel(io);

    var server = address.listen(io, .{ .reuse_address = true }) catch |err| {
        std.debug.print("Cannot listen on TCP 127.0.0.1:53535 ({s})\n", .{@errorName(err)});
        return err;
    };
    defer server.deinit(io);
    var tcp = try io.concurrent(serveTcp, .{ io, &server, TcpMode.fixture });
    defer tcp.cancel(io);

    if (!pci) try argv.appendSlice(arena, &.{ "-global", "virtio-mmio.force-legacy=true" });
    try runTestBoot(io, arena, argv.items, timeout_sec, expect_marker, pci, rng, .first);
    const original = try inspect_disk.expect(io, data_path, .clean);
    try recoveryFixture(io, data_path, .stage);
    const projected = try inspect_disk.expect(io, data_path, .replay);
    // The fixture erases home sectors but retains their logged contents.
    // The projected namespace must still describe the first guest's files.
    if (original.files != projected.files or original.directories != projected.directories or
        original.long_names != projected.long_names or original.bytes != projected.bytes or
        original.free_clusters != projected.free_clusters) return error.BadProjectedVolume;
    // A different lease and prefix expose a guest that still hardcodes SLIRP defaults.
    argv.items[netdev_index] = "user,id=net0,ipv6=off,net=10.42.0.0/16,host=10.42.0.2,dns=10.42.0.3,dhcpstart=10.42.1.42,hostfwd=tcp:127.0.0.1:53536-10.42.1.42:2222,hostfwd=udp:127.0.0.1:53537-10.42.1.42:2223";
    if (pci) {
        // The second boot must find the NIC behind a firmware-configured
        // bridge and route its INTx pin through a different root slot.
        argv.shrinkRetainingCapacity(common_len);
        try argv.appendSlice(arena, &.{
            "-device", "pcie-root-port,id=netport,addr=6,chassis=1",
            "-device", pci_net ++ ",bus=netport,addr=0",
        });
    } else argv.items[argv.items.len - 1] = "virtio-mmio.force-legacy=false";
    // Force short completions and waiting for refills on the second boot.
    if (rng) argv.items[rng_index] = try std.fmt.allocPrint(arena, "{s},max-bytes=127,period=10", .{argv.items[rng_index]});
    try runTestBoot(io, arena, argv.items, timeout_sec, expect_marker, pci, rng, .second);
    try recoveryFixture(io, data_path, .verify);
    const final = try inspect_disk.expect(io, data_path, .clean);
    // Only /check.bin should remain on the scratch disk after reboot.
    if (final.files != 1 or final.directories != 1 or final.bytes != 1031) return error.IncompleteGuestCleanup;
}

// Independently construct the on-disk state after a commit but before its
// home writes. The exclusive temporary test image is closed by both guests.
// Both the first FAT sector and the root directory require replay to mount.
fn recoveryFixture(io: Io, path: []const u8, action: enum { stage, verify }) !void {
    const file = try Io.Dir.cwd().openFile(io, path, .{ .mode = .read_write });
    defer file.close(io);
    const Sector = [512]u8;
    const Crc = std.hash.Crc32;
    var boot: Sector = undefined;
    var header: Sector = undefined;
    var root: Sector = undefined;
    var first: Sector = undefined;
    var second: Sector = undefined;
    if (try file.readPositionalAll(io, &boot, 0) != 512 or !mem.eql(u8, boot[71..82], "CATER DATA ")) return error.BadTestVolume;
    const sectors = mem.readInt(u32, boot[32..36], .little);
    const count = mem.readInt(u32, boot[36..40], .little);
    if (count == 0 or count > 1024 or boot[14] != 32 or boot[16] != 2) return error.BadTestVolume;
    const lba = 32 + 2 * count;
    if (try file.readPositionalAll(io, &header, 8 * 512) != 512 or !mem.allEqual(u8, &header, 0) or
        try file.readPositionalAll(io, &root, lba * 512) != 512 or root[0] == 0 or
        try file.readPositionalAll(io, &first, 32 * 512) != 512 or
        try file.readPositionalAll(io, &second, (32 + count) * 512) != 512 or
        !mem.eql(u8, &first, &second)) return error.IncompleteRecovery;
    if (action == .verify) {
        std.debug.print("[qemu_runner] Recovered FAT mirror and directory, journal clean\n", .{});
        return;
    }
    @memcpy(header[0..8], "CATERJ01");
    header[8] = 2;
    header[9] = 1;
    mem.writeInt(u32, header[12..16], count, .little);
    mem.writeInt(u32, header[16..20], sectors, .little);
    mem.writeInt(u32, header[20..24], Crc.hash(&second), .little);
    header[32] = 1;
    mem.writeInt(u32, header[160..164], lba, .little);
    mem.writeInt(u32, header[252..256], Crc.hash(&root), .little);
    mem.writeInt(u32, header[508..512], Crc.hash(header[0..508]), .little);
    try file.writePositionalAll(io, &root, 9 * 512);
    try file.writePositionalAll(io, &header, 8 * 512);
    const blank: Sector = @splat(0);
    try file.writePositionalAll(io, &blank, 32 * 512);
    try file.writePositionalAll(io, &blank, lba * 512);
    try file.sync(io);
}

const TcpMode = enum { fixture, echo };

fn serveTcp(io: Io, server: *Io.net.Server, mode: TcpMode) void {
    var clients: Io.Group = .init;
    defer clients.cancel(io);
    while (true) {
        const stream = server.accept(io) catch |err| {
            if (err != error.Canceled) std.debug.print("TCP server accept: {s}\n", .{@errorName(err)});
            return;
        };
        // A blocked client must not prevent accept or a different reply.
        clients.concurrent(io, serveClient, .{ io, stream, mode }) catch |err| {
            stream.close(io);
            std.debug.print("TCP server worker: {s}\n", .{@errorName(err)});
            return;
        };
    }
}

fn serveClient(io: Io, stream: Io.net.Stream, mode: TcpMode) void {
    defer stream.close(io);
    const result = if (mode == .echo) echoTcp(io, stream, &.{}) else replyTcp(io, stream);
    result catch |err| {
        if (err != error.Canceled) std.debug.print("TCP server exchange: {s}\n", .{@errorName(err)});
    };
}

fn sendAll(io: Io, stream: Io.net.Stream, data: []const u8) !void {
    var scratch: [512]u8 = undefined;
    var writer = stream.writer(io, &scratch);
    try writer.interface.writeAll(data);
    try writer.interface.flush();
}

fn checkEcho(io: Io, stream: Io.net.Stream, expected: []const u8) !void {
    var buf: [1024]u8 = undefined;
    var count: usize = 0;
    while (true) {
        var parts = [_][]u8{&buf};
        const n = try stream.read(io, &parts);
        if (n == 0) break;
        if (count + n > expected.len or !mem.eql(u8, buf[0..n], expected[count..][0..n])) return error.BadEcho;
        count += n;
    }
    if (count != expected.len) return error.ShortEcho;
}

fn inboundClients(io: Io, app: bool) !void {
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(53536) };
    const first = try address.connect(io, .{ .mode = .stream, .protocol = .tcp });
    defer first.close(io);
    const second = try address.connect(io, .{ .mode = .stream, .protocol = .tcp });
    defer second.close(io);
    var payload: [6145]u8 = undefined;
    for (&payload, 0..) |*byte, i| byte.* = @truncate(i * 37);
    const data: []const u8 = if (app) &payload else "first";
    try sendAll(io, first, data);
    try sendAll(io, second, "second");
    try second.shutdown(io, .send);
    // The server must service the second client before the first reaches EOF.
    if (app) try checkEcho(io, second, "second");
    try first.shutdown(io, .send);
    if (!app) try checkEcho(io, second, "second");
    try checkEcho(io, first, data);
}

// Keep the first peer idle through both later transfers. A server that
// blocks in accept, read or write cannot finish this exchange.
fn eventClients(io: Io) !void {
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(53536) };
    const idle = try address.connect(io, .{ .mode = .stream, .protocol = .tcp });
    defer idle.close(io);
    var payload: [8193]u8 = undefined;
    for (&payload, 0..) |*byte, i| byte.* = @truncate(i * 43);
    for ([_][]const u8{ &payload, "next" }) |bytes| {
        const active = try address.connect(io, .{ .mode = .stream, .protocol = .tcp });
        defer active.close(io);
        try sendAll(io, active, bytes);
        try active.shutdown(io, .send);
        try checkEcho(io, active, bytes);
    }
    try sendAll(io, idle, "last");
    try idle.shutdown(io, .send);
    try checkEcho(io, idle, "last");
}

fn finishUpload(io: Io, stream: Io.net.Stream, data: []const u8) !void {
    try sendAll(io, stream, data);
    try stream.shutdown(io, .send);
}

// Withhold all reads from the large stream until two UDP peers and another
// TCP stream complete. The writer may still be stalled when draining begins.
fn mixedClients(io: Io) !void {
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(53536) };
    const slow = try address.connect(io, .{ .mode = .stream, .protocol = .tcp });
    defer slow.close(io);
    var payload: [131075]u8 = undefined;
    for (&payload, 0..) |*byte, i| byte.* = @truncate(i * 59 + i / 4096);
    try sendAll(io, slow, payload[0..16384]);
    var writer = try io.concurrent(finishUpload, .{ io, slow, payload[16384..] });
    defer _ = writer.cancel(io) catch {};
    const fast = try address.connect(io, .{ .mode = .stream, .protocol = .tcp });
    defer fast.close(io);
    try finishUpload(io, fast, "quick\\x00peer");
    try testUdpService(io);
    try checkEcho(io, fast, "quick\\x00peer");
    try checkEcho(io, slow, &payload);
    try writer.await(io);
}

fn serveUdp(io: Io, socket: Io.net.Socket) void {
    var buf: [1472]u8 = undefined;
    while (true) {
        const msg = socket.receive(io, &buf) catch return;
        socket.send(io, &msg.from, msg.data) catch return;
    }
}

fn udpClient(io: Io, socket: Io.net.Socket, bytes: []const u8) !void {
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(53537) };
    try socket.send(io, &address, bytes);
    var buf: [1472]u8 = undefined;
    const reply = try socket.receive(io, &buf);
    if (!mem.eql(u8, reply.data, bytes)) return error.BadEcho;
}

fn testUdpService(io: Io) !void {
    const local: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    const first = try local.bind(io, .{ .mode = .dgram, .protocol = .udp });
    defer first.close(io);
    const second = try local.bind(io, .{ .mode = .dgram, .protocol = .udp });
    defer second.close(io);
    var packet: [1472]u8 = undefined;
    for (&packet, 0..) |*byte, i| byte.* = @truncate(i * 17);
    try udpClient(io, first, "first");
    try udpClient(io, second, &packet);
    try udpClient(io, first, "end\x00");
}

const dns_large = "\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00\x05large\x04test\x00\x00\x01\x00\x01";
const dns_answer = "\xc0\x0c\x00\x01\x00\x01\x00\x00\x00\x3c\x00\x04\xc0\x00\x02\x11";

fn replyDnsTcp(io: Io, stream: Io.net.Stream, request: []const u8) !void {
    // Put a large NULL record before the A record so success requires
    // reading across TCP segments. Split the length field across writes.
    var response: [2 + 28 + 12 + 1600 + dns_answer.len]u8 = @splat(0);
    mem.writeInt(u16, response[0..2], response.len - 2, .big);
    @memcpy(response[2..30], request);
    response[4] = 0x81;
    response[5] = 0x80;
    response[9] = 2;
    @memcpy(response[30..42], "\xc0\x0c\x00\x0a\x00\x01\x00\x00\x00\x3c\x06\x40");
    @memcpy(response[1642..], dns_answer);
    try sendAll(io, stream, response[0..1]);
    try sendAll(io, stream, response[1..]);
    try stream.shutdown(io, .send);
}

fn echoTcp(io: Io, stream: Io.net.Stream, prefix: []const u8) !void {
    if (prefix.len != 0) try sendAll(io, stream, prefix);
    var buffer: [8192]u8 = undefined;
    while (true) {
        var parts = [_][]u8{&buffer};
        const n = try stream.read(io, &parts);
        if (n == 0) break;
        try sendAll(io, stream, buffer[0..n]);
    }
    try stream.shutdown(io, .send);
}

fn replyTcp(io: Io, stream: Io.net.Stream) !void {
    var request: [5013]u8 = undefined;
    var count: usize = 0;
    var buffer: [512]u8 = undefined;
    var writer = stream.writer(io, &buffer);
    while (count < request.len) {
        var parts = [_][]u8{request[count..]};
        const n = try stream.read(io, &parts);
        if (n == 0) break;
        count += n;
        // The first read can split the tag or contain a full block. Echo
        // every byte as it arrives, so streams can progress in both directions.
        if (count >= 4 and (mem.eql(u8, request[0..4], "CTCP") or mem.eql(u8, request[0..4], "\x00\x11\x22\x33"))) {
            return echoTcp(io, stream, request[0..count]);
        }
        if (count == 30 and mem.readInt(u16, request[0..2], .big) == 28 and mem.eql(u8, request[4..count], dns_large))
            return replyDnsTcp(io, stream, request[2..count]);
        if (count == 4 and mem.eql(u8, request[0..4], "FILL")) {
            // Send more than one guest window while other clients run.
            const block: [1024]u8 = @splat(0x6b);
            for (0..16) |_| try writer.interface.writeAll(&block);
            try writer.interface.flush();
            try stream.shutdown(io, .send);
            if (try stream.read(io, &parts) != 0) return error.ExpectedEof;
            return;
        }
        if (count == 4 and mem.eql(u8, request[0..4], "NEXT")) {
            // This connection closes in the opposite order.
            try writer.interface.writeAll("done");
            try writer.interface.flush();
            try stream.shutdown(io, .send);
            if (try stream.read(io, &parts) != 0) return error.ExpectedEof;
            return;
        }
    }
    if (count == 5 and mem.eql(u8, request[0..4], "SLOT")) {
        try writer.interface.writeAll(request[4..5]);
        try writer.interface.flush();
        try stream.shutdown(io, .send);
        return;
    }
    if (mem.eql(u8, request[0..count], "DROPQ")) {
        const address: Io.net.IpAddress = .{ .ip4 = .loopback(53536) };
        const queued = try address.connect(io, .{ .mode = .stream, .protocol = .tcp });
        defer queued.close(io);
        try sendAll(io, queued, "unaccepted");
        var byte: [1]u8 = undefined;
        var parts = [_][]u8{&byte};
        const n = queued.read(io, &parts) catch |err| switch (err) {
            error.ConnectionResetByPeer => 0,
            else => return err,
        };
        if (n != 0) return error.ExpectedEof;
        try sendAll(io, stream, "OK");
        try stream.shutdown(io, .send);
        return;
    }
    // The guest signals readiness over its existing outbound test channel.
    if (mem.eql(u8, request[0..count], "UDP-SERVER")) {
        try testUdpService(io);
        try sendAll(io, stream, "OK");
        try stream.shutdown(io, .send);
        return;
    }
    if (mem.eql(u8, request[0..count], "MUX")) {
        try mixedClients(io);
        try sendAll(io, stream, "OK");
        try stream.shutdown(io, .send);
        return;
    }
    if (mem.eql(u8, request[0..count], "POLL")) {
        try eventClients(io);
        try sendAll(io, stream, "OK");
        try stream.shutdown(io, .send);
        return;
    }
    if (mem.eql(u8, request[0..count], "PAIR") or mem.eql(u8, request[0..count], "ECHO")) {
        try inboundClients(io, request[0] == 'E');
        try sendAll(io, stream, "OK");
        try stream.shutdown(io, .send);
        return;
    }
    if (mem.eql(u8, request[0..count], "DROP")) {
        try stream.shutdown(io, .send);
        return;
    }
    if (count == 5012 and mem.eql(u8, request[0..8], "FORKEXEC")) {
        // A short writev must leave the trailing vector untouched.
        if (!mem.allEqual(u8, request[8..5008], 0x5a) or !mem.eql(u8, request[5008..5012], "DONE")) return error.BadPayload;
        try writer.interface.writeAll("shared stream");
        try writer.interface.flush();
        try stream.shutdown(io, .send);
        return;
    }
    // The peer must half-close first. Return two copies to exercise partial reads.
    if (count != 3001) return error.InvalidRequest;
    for (request[0..count], 0..) |byte, i| if (byte != i % 251) return error.BadPayload;
    try writer.interface.writeAll(request[0..count]);
    try writer.interface.writeAll(request[0..count]);
    try writer.interface.flush();
    try stream.shutdown(io, .send);
}

fn serveDns(io: Io, socket: Io.net.Socket) void {
    const question = "\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00\x05cater\x04test\x00\x00\x01\x00\x01";
    const answer = dns_answer;
    var buffer: [1472]u8 = undefined;
    while (true) {
        const msg = socket.receive(io, &buffer) catch |err| {
            if (err != error.Canceled) std.debug.print("DNS fixture receive: {s}\n", .{@errorName(err)});
            return;
        };
        // Exercise both ends of the unfragmented UDP size range.
        if (msg.data.len == 0 or (msg.data.len == buffer.len and mem.allEqual(u8, msg.data, 0x5a))) {
            socket.send(io, &msg.from, msg.data) catch return;
            continue;
        }
        if (msg.data.len == dns_large.len + 2 and mem.eql(u8, msg.data[2..], dns_large)) {
            buffer[2] = 0x83;
            buffer[3] = 0x80;
            socket.send(io, &msg.from, msg.data) catch return;
            continue;
        }
        if (msg.data.len != question.len + 2 or !mem.eql(u8, msg.data[2..], question)) continue;
        buffer[2] = 0x81;
        buffer[3] = 0x80;
        buffer[7] = 1;
        @memcpy(buffer[msg.data.len..][0..answer.len], answer);
        socket.send(io, &msg.from, buffer[0 .. msg.data.len + answer.len]) catch return;
    }
}

// Require actual pipelining without imposing a host-dependent speed threshold.
fn multipleSegments(output: []const u8) bool {
    const marker = "KiB/s each way, peak=";
    const start = mem.indexOf(u8, output, marker) orelse return false;
    const rest = output[start + marker.len ..];
    const end = mem.indexOfScalar(u8, rest, ' ') orelse return false;
    const peak = std.fmt.parseInt(u16, rest[0..end], 10) catch return false;
    return peak > 1460;
}

const required_suites = 47;

inline fn passed(comptime index: usize) []const u8 {
    return std.fmt.comptimePrint("[PASS {d}/{d}] ", .{ index, required_suites });
}

fn completeSuites(output: []const u8) bool {
    var tail = output;
    for (1..required_suites + 1) |index| {
        var buf: [48]u8 = undefined;
        const marker = std.fmt.bufPrint(&buf, "[UTEST] [PASS {d}/{d}] ", .{ index, required_suites }) catch unreachable;
        const at = mem.indexOf(u8, tail, marker) orelse {
            std.debug.print("Missing or out of order suite {d}\n", .{index});
            return false;
        };
        tail = tail[at + marker.len ..];
    }
    const summary = std.fmt.comptimePrint("[UTEST] === All {d} U-Mode Integration Suites Passed ===", .{required_suites});
    return mem.indexOf(u8, tail, summary) != null;
}

fn runTestBoot(
    io: Io,
    arena: mem.Allocator,
    argv: []const []const u8,
    timeout_sec: u64,
    expect_marker: []const u8,
    pci: bool,
    rng: bool,
    boot: enum { first, second },
) !void {
    const storage_marker = if (boot == .first) "FAT32 saved" else "FAT32 restored";
    const lease_marker = if (boot == .first) "lease 10.0.2.15/24" else "lease 10.42.1.42/16";
    const transport = if (pci) "PCI" else if (boot == .first) "MMIO v1" else "MMIO v2";
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .inherit,
    });

    // Spawn a watchdog thread that terminates QEMU if the kernel hangs.
    const WatchdogCtx = struct {
        child: *std.process.Child,
        io: Io,
        done: std.atomic.Value(bool) = .init(false),
        timed_out: std.atomic.Value(bool) = .init(false),
        timeout_sec: u64,

        fn run(ctx: *@This()) void {
            var elapsed_ms: u64 = 0;
            const limit_ms = ctx.timeout_sec * 1000;
            while (elapsed_ms < limit_ms) : (elapsed_ms += 100) {
                if (ctx.done.load(.acquire)) return;
                ctx.io.sleep(.fromMilliseconds(100), .awake) catch return;
            }
            if (!ctx.done.load(.acquire)) {
                ctx.timed_out.store(true, .release);
                ctx.child.kill(ctx.io);
            }
        }
    };

    var watchdog = WatchdogCtx{
        .child = &child,
        .io = io,
        .timeout_sec = timeout_sec,
    };
    const wd_thread = try std.Thread.spawn(.{}, WatchdogCtx.run, .{&watchdog});
    defer {
        watchdog.done.store(true, .release);
        wd_thread.join();
    }

    var captured: std.ArrayList(u8) = .empty;
    var read_buf: [1024]u8 = undefined;
    var stdout_file_buf: [1024]u8 = undefined;
    var stdout_writer: Io.File.Writer = .init(.stdout(), io, &stdout_file_buf);

    if (child.stdout) |pipe_file| {
        var pipe_reader = pipe_file.reader(io, &read_buf);
        var chunk: [512]u8 = undefined;
        while (true) {
            const n = pipe_reader.interface.readSliceShort(&chunk) catch break;
            if (n == 0) break;
            try captured.appendSlice(arena, chunk[0..n]);
            stdout_writer.interface.writeAll(chunk[0..n]) catch {};
            stdout_writer.flush() catch {};
        }
    }

    const term = try child.wait(io);
    watchdog.done.store(true, .release);

    if (watchdog.timed_out.load(.acquire)) {
        std.debug.print("\n[qemu_runner] FAIL: QEMU timed out after {d}s\n", .{timeout_sec});
        return error.QemuTimeout;
    }

    const found_marker = completeSuites(captured.items) and mem.indexOf(u8, captured.items, expect_marker) != null;
    const recovered = mem.indexOf(u8, captured.items, "FAT32 recovery completed (replay)") != null;
    const storage_ok = recovered == (boot == .second) and mem.indexOf(u8, captured.items, storage_marker) != null and
        mem.indexOf(u8, captured.items, if (boot == .first) passed(30) ++ "FAT32 moves saved" else passed(30) ++ "FAT32 moves restored") != null and
        mem.indexOf(u8, captured.items, if (boot == .first) passed(31) ++ "File mappings saved" else passed(31) ++ "File mappings restored") != null and
        mem.indexOf(u8, captured.items, passed(32) ++ "Directory descriptors and moved working directories") != null and
        mem.indexOf(u8, captured.items, if (boot == .first) passed(33) ++ "File tools saved" else passed(33) ++ "File tools restored and cleaned") != null and
        mem.indexOf(u8, captured.items, passed(34) ++ "Live resize, remote invalidation and SIGBUS") != null and
        mem.indexOf(u8, captured.items, if (boot == .first) passed(35) ++ "Paging saved (73 pages, 64 resident)" else passed(35) ++ "Paging restored and cleaned (73 pages, 64 resident)") != null;
    const linux_ok = mem.indexOf(u8, captured.items, passed(36) ++ "Linux musl startup") != null and
        mem.indexOf(u8, captured.items, if (boot == .first) passed(37) ++ "BusyBox saved (8211 bytes)" else passed(37) ++ "BusyBox restored and cleaned (8211 bytes)") != null and
        mem.indexOf(u8, captured.items, passed(38) ++ "BusyBox shell") != null and
        mem.indexOf(u8, captured.items, passed(39) ++ "Linux signals") != null and
        mem.indexOf(u8, captured.items, if (rng) passed(40) ++ "VirtIO entropy" else passed(40) ++ "Entropy unavailable") != null and
        mem.indexOf(u8, captured.items, passed(41) ++ "Dynamic musl") != null and
        mem.indexOf(u8, captured.items, passed(42) ++ "Private mappings") != null and
        mem.indexOf(u8, captured.items, passed(43) ++ "Linux pthreads") != null and
        mem.indexOf(u8, captured.items, passed(44) ++ "Linux futex") != null and
        mem.indexOf(u8, captured.items, passed(45) ++ "Linux thread groups") != null and
        mem.indexOf(u8, captured.items, passed(46) ++ "Cater threads") != null and
        mem.indexOf(u8, captured.items, passed(47) ++ "IPv4 UDP controls") != null;
    const network_ok = mem.indexOf(u8, captured.items, passed(9) ++ "VirtIO Ethernet, ARP and ICMP") != null and
        mem.indexOf(u8, captured.items, passed(10) ++ "DHCP, UDP and DNS") != null and
        mem.indexOf(u8, captured.items, passed(11) ++ "TCP streams") != null and
        mem.indexOf(u8, captured.items, passed(12) ++ "POSIX socket descriptors") != null and
        mem.indexOf(u8, captured.items, passed(13) ++ "UDP sockets") != null and
        mem.indexOf(u8, captured.items, passed(14) ++ "Parallel TCP") != null and
        mem.indexOf(u8, captured.items, passed(15) ++ "TCP capacity") != null and
        mem.indexOf(u8, captured.items, "Recv-Q Send-Q Local address") != null and
        mem.indexOf(u8, captured.items, "us retransmits=") != null and
        mem.indexOf(u8, captured.items, "ESTABLISHED") != null and
        mem.indexOf(u8, captured.items, passed(16) ++ "TCP listeners") != null and
        mem.indexOf(u8, captured.items, passed(17) ++ "Echo server") != null and
        mem.indexOf(u8, captured.items, passed(18) ++ "Descriptor readiness") != null and
        mem.indexOf(u8, captured.items, passed(19) ++ "Nonblocking sockets") != null and
        mem.indexOf(u8, captured.items, passed(20) ++ "Event-driven echo") != null and
        mem.indexOf(u8, captured.items, passed(21) ++ "Connected UDP") != null and
        mem.indexOf(u8, captured.items, passed(22) ++ "UDP messages") != null and
        mem.indexOf(u8, captured.items, passed(23) ++ "UDP echo service") != null and
        mem.indexOf(u8, captured.items, passed(24) ++ "DNS TCP fallback and UDP client") != null and
        mem.indexOf(u8, captured.items, passed(25) ++ "UDP batches") != null and
        mem.indexOf(u8, captured.items, passed(26) ++ "TCP transfers") != null and
        mem.indexOf(u8, captured.items, passed(27) ++ "Event waits") != null and
        mem.indexOf(u8, captured.items, "idle 120 ms, 64 fds, scans=2 sleeps=1 signals=0 timeouts=1") != null and
        mem.indexOf(u8, captured.items, passed(28) ++ "Stream messages") != null and
        mem.indexOf(u8, captured.items, passed(29) ++ "Mixed echo") != null and
        mem.indexOf(u8, captured.items, "muxd: streams=2 datagrams=3 sleeps=") != null and
        mem.indexOf(u8, captured.items, "tcp: 4 streams, 262156 sent, 262156 verified,") != null and
        multipleSegments(captured.items) and
        mem.indexOf(u8, captured.items, "CONNECTED") != null and
        mem.indexOf(u8, captured.items, "udpechod: listening on 0.0.0.0:2223") != null and
        mem.indexOf(u8, captured.items, "(ppoll)") != null and
        mem.indexOf(u8, captured.items, "(fork)") != null and
        mem.indexOf(u8, captured.items, "LISTEN") != null and
        mem.indexOf(u8, captured.items, lease_marker) != null;
    const disk = try std.fmt.allocPrint(arena, "VirtIO block device ({s},", .{transport});
    const nic = try std.fmt.allocPrint(arena, "VirtIO Ethernet ({s},", .{transport});
    const entropy = if (rng) try std.fmt.allocPrint(arena, "VirtIO entropy ({s}, IRQ ", .{transport}) else "No entropy device, omitting AT_RANDOM";
    const rng_inventory = if (rng and pci) "PCI entropy devices=1" else "PCI entropy devices=0";
    const inventory = if (pci)
        (if (boot == .second) "PCI inventory: disks=2 nics=1 bridged=true" else "PCI inventory: disks=2 nics=1 bridged=false")
    else
        "PCI inventory: disks=0 nics=0 bridged=false";
    const transport_ok = mem.indexOf(u8, captured.items, disk) != null and mem.indexOf(u8, captured.items, nic) != null and
        mem.indexOf(u8, captured.items, inventory) != null and mem.indexOf(u8, captured.items, entropy) != null and
        mem.indexOf(u8, captured.items, rng_inventory) != null;
    if (!transport_ok) std.debug.print("Missing {s} disk, NIC, entropy or topology marker\n", .{transport});
    if (!term.success() or !found_marker or !storage_ok or !network_ok or !linux_ok or !transport_ok) {
        std.debug.print(
            "\n[qemu_runner] FAIL: term={f}, marker_found={} (expected \"{s}\"), linux_ok={}, network_ok={}, storage_ok={} (expected \"{s}\")\n",
            .{ term, found_marker, expect_marker, linux_ok, network_ok, storage_ok, storage_marker },
        );
        return error.KernelSelfTestFailed;
    }
}

fn findFirmware(io: Io, override: ?[]const u8, candidates: []const []const u8) ?[]const u8 {
    if (override) |p| {
        if (fileExists(io, p)) return p;
        return null;
    }
    for (candidates) |cand| {
        if (fileExists(io, cand)) return cand;
    }
    return null;
}

fn fileExists(io: Io, path: []const u8) bool {
    const f = Io.Dir.cwd().openFile(io, path, .{}) catch return false;
    f.close(io);
    return true;
}

fn prepareWritableVars(io: Io, allocator: mem.Allocator, src: ?[]const u8, dst_path: []const u8) !void {
    const cwd = Io.Dir.cwd();
    if (std.fs.path.dirname(dst_path)) |parent| {
        try cwd.createDirPath(io, parent);
    }

    const vars_buf = try allocator.alloc(u8, pflash_size);
    @memset(vars_buf, 0);

    if (src) |src_path| {
        const src_bytes = try cwd.readFileAlloc(io, src_path, allocator, .limited(pflash_size + 4096));
        const copy_len = @min(src_bytes.len, pflash_size);
        @memcpy(vars_buf[0..copy_len], src_bytes[0..copy_len]);
    }

    const out_file = try cwd.createFile(io, dst_path, .{});
    defer out_file.close(io);
    var write_buf: [16 * 1024]u8 = undefined;
    var fw = out_file.writer(io, &write_buf);
    try fw.interface.writeAll(vars_buf);
    try fw.flush();
}
