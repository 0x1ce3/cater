//! Automated U-Mode Integration Self-Test Suite (`/bin/utest`).
//!
//! Runs as PID 1 in hardware RISC-V U-mode (`SPP=0`, `SUM=0`) during
//! `zig build test-qemu`, verifying 40 end-to-end userspace suites across both
//! `posix_linux` and `cater_native` personalities before powering off QEMU.

const std = @import("std");
const mem = std.mem;
const cater = @import("cater");
const posix = cater.abi.posix;
const native = cater.abi.native;

/// Read-only `.rodata` sentinel used to verify `SUM=0` `usercopy` rejects writes to RO user memory.
const ro_sentinel: []const u8 = "CATER-RODATA-IMMUTABLE-GUARD-2026";

/// PID 1 `/bin/utest` entry point.
pub fn main(args: []const [:0]const u8) u8 {
    if (args.len == 3 and mem.eql(u8, args[1], "--socket-child")) return socketChild(args[2]);
    cater.io.writeAll(1, "\n[UTEST] === Starting Cater U-Mode Integration Suite (PID 1) ===\n");

    suite1PrivilegeAndUsercopy();
    suite2DynamicMemoryAndWx();
    suite3VfsAndMmapFile();
    suite4CowForkAndWait4();
    suite5ExecvePipeAndPsAbi();
    suite6UmodeFaultContainment();
    suite7CaterNativeCapabilities();
    suite8Storage();
    suite9Network();
    suite10Dns();
    suite11Tcp();
    suite12Sockets();
    suite13Datagrams();
    suite14ParallelTcp();
    suite15TcpCapacity();
    suite16Listeners();
    suite17Echo();
    suite18Poll();
    suite19Nonblocking();
    suite20EventServer();
    suite21Peers();
    suite22Messages();
    suite23UdpService();
    suite24Resolver();
    suite25Batch();
    suite26Transfers();
    suite27Wakeups();
    suite28Streams();
    suite29Mixed();
    suite30Moves();
    suite31Mappings();
    suite32Directories();
    suite33Tools();
    suite34Resizing();
    suite35Paging();
    suite36Linux();
    suite37BusyBox();
    suite38Shell();
    suite39Signals();
    suite40Entropy();

    cater.io.writeAll(1, "[UTEST] === All 40 U-Mode Integration Suites Passed ===\n");
    cater.io.writeAll(1, "[KTEST] ALL TESTS PASSED\n");
    cater.native.debugPoweroff(0);
}

fn assert(cond: bool, msg: []const u8) void {
    if (!cond) {
        cater.io.eprint("[UTEST] FAIL: {s}\n", .{msg});
        cater.native.debugPoweroff(1);
    }
}

// ---------------------------------------------------------------------------
// Suite 1: U-Mode Privilege, uname & Permanent SUM=0 usercopy Guards
// ---------------------------------------------------------------------------

fn suite1PrivilegeAndUsercopy() void {
    assert(cater.posix.getpid() == 1, "suite1: expected PID 1");

    var uts: posix.UtsName = .{};
    assert(cater.posix.uname(&uts) == 0, "suite1: uname failed");
    assert(mem.startsWith(u8, &uts.sysname, "Cater\x00"), "suite1: uname sysname mismatch");
    assert(mem.startsWith(u8, &uts.machine, "riscv64\x00"), "suite1: uname machine mismatch");

    // Kernel higher-half address must return -EFAULT.
    const efault = posix.negErrno(.EFAULT);
    assert(cater.posix.writeRaw(1, 0xFFFF_FFFF_8000_0000, 16) == efault, "suite1: kernel ptr write did not return -EFAULT");
    assert(cater.posix.readRaw(0, 0, 16) == efault, "suite1: NULL ptr read did not return -EFAULT");
    // Writing into a read-only `.rodata` page through `SYS_read` must fail immediately with -EFAULT.
    assert(
        cater.posix.readRaw(0, @intFromPtr(ro_sentinel.ptr), 8) == efault,
        "suite1: read into .rodata did not return -EFAULT",
    );

    cater.io.writeAll(1, "[UTEST] [PASS 1/40] U-mode PID 1, uname & SUM=0 usercopy -EFAULT guards\n");
}

// ---------------------------------------------------------------------------
// Suite 2: Dynamic Memory (`brk`, `mmap`, `munmap`) & W^X Enforcement
// ---------------------------------------------------------------------------

fn suite2DynamicMemoryAndWx() void {
    const initial_brk = cater.posix.brk(0);
    assert(initial_brk >= 0x40_0000, "suite2: invalid initial brk");

    const grown = cater.posix.brk(initial_brk + 8192);
    assert(grown == initial_brk + 8192, "suite2: brk grow failed");

    const heap_ptr: [*]volatile u8 = @ptrFromInt(initial_brk);
    heap_ptr[0] = 0xA5;
    heap_ptr[4096] = 0x5A;
    heap_ptr[8191] = 0xCC;
    assert(heap_ptr[0] == 0xA5 and heap_ptr[4096] == 0x5A and heap_ptr[8191] == 0xCC, "suite2: brk memory mismatch");
    assert(cater.posix.brk(initial_brk) == initial_brk, "suite2: brk shrink failed");

    // Anonymous mmap + munmap.
    const map_rc = cater.posix.mmap(
        0,
        16384,
        posix.PROT_READ | posix.PROT_WRITE,
        posix.MAP_PRIVATE | posix.MAP_ANONYMOUS,
        -1,
        0,
    );
    assert(map_rc > 0, "suite2: anonymous mmap failed");
    const map_va: u64 = @intCast(map_rc);
    const map_ptr: [*]volatile u64 = @ptrFromInt(map_va);
    map_ptr[0] = 0x1122_3344_5566_7788;
    map_ptr[2047] = 0x8877_6655_4433_2211;
    assert(map_ptr[0] == 0x1122_3344_5566_7788 and map_ptr[2047] == 0x8877_6655_4433_2211, "suite2: mmap readback failed");
    assert(cater.posix.munmap(map_va, 16384) == 0, "suite2: munmap failed");

    // W^X enforcement: PROT_WRITE | PROT_EXEC must be denied with -EACCES.
    const rwx_rc = cater.posix.mmap(
        0,
        4096,
        posix.PROT_READ | posix.PROT_WRITE | posix.PROT_EXEC,
        posix.MAP_PRIVATE | posix.MAP_ANONYMOUS,
        -1,
        0,
    );
    assert(rwx_rc == posix.negErrno(.EACCES), "suite2: RWX mmap was not rejected");

    cater.io.writeAll(1, "[UTEST] [PASS 2/40] Dynamic memory (brk, mmap, munmap) & W^X enforcement\n");
}

// ---------------------------------------------------------------------------
// Suite 3: VFS (tarfs, ramfs, devfs, pipe2, file-backed mmap)
// ---------------------------------------------------------------------------

fn suite3VfsAndMmapFile() void {
    // 1. Read + file-backed mmap `/etc/motd` from tarfs.
    const motd_fd: i32 = @intCast(cater.posix.open("/etc/motd", posix.O_RDONLY, 0));
    assert(motd_fd >= 0, "suite3: open /etc/motd failed");
    var motd_buf: [128]u8 = undefined;
    const motd_n = cater.posix.read(motd_fd, &motd_buf);
    assert(motd_n > 10, "suite3: read /etc/motd failed");
    const motd_len: usize = @intCast(motd_n);

    const mapped_rc = cater.posix.mmap(0, 4096, posix.PROT_READ, posix.MAP_PRIVATE, motd_fd, 0);
    assert(mapped_rc > 0, "suite3: file mmap /etc/motd failed");
    const mapped_va: u64 = @intCast(mapped_rc);
    const mapped_bytes: [*]const u8 = @ptrFromInt(mapped_va);
    assert(mem.eql(u8, mapped_bytes[0..motd_len], motd_buf[0..motd_len]), "suite3: file mmap mismatch");
    assert(cater.posix.munmap(mapped_va, 4096) == 0, "suite3: file munmap failed");
    assert(cater.posix.close(motd_fd) == 0, "suite3: close motd failed");

    // 2. Create, write, lseek, read, fstat, getdents64, unlink in `/tmp` (ramfs).
    const tmp_fd: i32 = @intCast(cater.posix.open(
        "/tmp/utest.txt",
        posix.O_RDWR | posix.O_CREAT | posix.O_TRUNC,
        0o644,
    ));
    assert(tmp_fd >= 0, "suite3: open /tmp/utest.txt failed");
    const msg = "cater-ramfs-umode-check";
    assert(cater.posix.write(tmp_fd, msg) == msg.len, "suite3: ramfs write failed");
    assert(cater.posix.lseek(tmp_fd, 0, posix.SEEK_SET) == 0, "suite3: ramfs lseek failed");
    var read_back: [msg.len]u8 = undefined;
    assert(cater.posix.read(tmp_fd, &read_back) == msg.len, "suite3: ramfs read failed");
    assert(mem.eql(u8, &read_back, msg), "suite3: ramfs payload mismatch");

    var st: posix.Stat = .{};
    assert(cater.posix.fstat(tmp_fd, &st) == 0 and st.st_size == msg.len, "suite3: fstat size mismatch");
    assert(cater.posix.close(tmp_fd) == 0, "suite3: close tmp_fd failed");

    // Verify `/tmp` directory listing contains `utest.txt`.
    const dir_fd: i32 = @intCast(cater.posix.open("/tmp", posix.O_RDONLY | posix.O_DIRECTORY, 0));
    assert(dir_fd >= 0, "suite3: open /tmp dir failed");
    var dbuf: [512]u8 = undefined;
    const dn = cater.posix.getdents64(dir_fd, &dbuf);
    assert(dn > 0 and mem.indexOf(u8, dbuf[0..@intCast(dn)], "utest.txt") != null, "suite3: getdents64 missing utest.txt");
    assert(cater.posix.close(dir_fd) == 0, "suite3: close /tmp dir failed");
    assert(cater.posix.unlink("/tmp/utest.txt", 0) == 0, "suite3: unlink /tmp/utest.txt failed");

    // 3. `/dev/zero`, `/dev/null`, and `pipe2`.
    const zfd: i32 = @intCast(cater.posix.open("/dev/zero", posix.O_RDONLY, 0));
    var zbuf: [8]u8 = @splat(0xFF);
    assert(zfd >= 0 and cater.posix.read(zfd, &zbuf) == 8 and zbuf[0] == 0 and zbuf[7] == 0, "suite3: /dev/zero failed");
    _ = cater.posix.close(zfd);

    const nfd: i32 = @intCast(cater.posix.open("/dev/null", posix.O_RDWR, 0));
    assert(nfd >= 0 and cater.posix.write(nfd, "drop") == 4 and cater.posix.read(nfd, &zbuf) == 0, "suite3: /dev/null failed");
    _ = cater.posix.close(nfd);

    var pfds: [2]i32 = .{ -1, -1 };
    assert(cater.posix.pipe2(&pfds, 0) == 0, "suite3: pipe2 failed");
    assert(cater.posix.write(pfds[1], "pipe-ok") == 7, "suite3: pipe write failed");
    var pbuf: [16]u8 = undefined;
    assert(cater.posix.read(pfds[0], &pbuf) == 7 and mem.eql(u8, pbuf[0..7], "pipe-ok"), "suite3: pipe read failed");
    _ = cater.posix.close(pfds[1]);
    assert(cater.posix.read(pfds[0], &pbuf) == 0, "suite3: pipe EOF expected");
    _ = cater.posix.close(pfds[0]);

    cater.io.writeAll(1, "[UTEST] [PASS 3/40] VFS (tarfs, file mmap, ramfs, devfs & pipe2)\n");
}

// ---------------------------------------------------------------------------
// Suite 4: Copy-on-Write `fork` + Hardware U-Mode CoW Break + `wait4`
// ---------------------------------------------------------------------------

fn suite4CowForkAndWait4() void {
    const page_rc = cater.posix.mmap(
        0,
        4096,
        posix.PROT_READ | posix.PROT_WRITE,
        posix.MAP_PRIVATE | posix.MAP_ANONYMOUS,
        -1,
        0,
    );
    assert(page_rc > 0, "suite4: mmap failed");
    const page_va: u64 = @intCast(page_rc);
    const cell: *volatile u64 = @ptrFromInt(page_va);
    cell.* = 0xCAFE_BABE_1234_5678;

    const pid = cater.posix.fork();
    assert(pid >= 0, "suite4: fork failed");
    if (pid == 0) {
        // Child initially sees parent's CoW shared value, then mutates (triggering U-mode store fault -> CoW break).
        assert(cell.* == 0xCAFE_BABE_1234_5678, "suite4: child initial CoW value mismatch");
        cell.* = 0xDEAD_BEEF_8765_4321;
        assert(cell.* == 0xDEAD_BEEF_8765_4321, "suite4: child post-CoW write mismatch");
        cater.posix.exitGroup(42);
    }

    var wstatus: i32 = 0;
    const reaped = cater.posix.wait4(@intCast(pid), &wstatus, 0);
    assert(reaped == pid, "suite4: wait4 returned wrong pid");
    assert(((wstatus >> 8) & 0xFF) == 42, "suite4: child exit code != 42");
    assert(cell.* == 0xCAFE_BABE_1234_5678, "suite4: child CoW write leaked into parent page");
    assert(cater.posix.munmap(page_va, 4096) == 0, "suite4: munmap failed");

    cater.io.writeAll(1, "[UTEST] [PASS 4/40] Copy-on-Write fork, U-mode CoW page break & wait4\n");
}

// ---------------------------------------------------------------------------
// Suite 5: `execve` + Linux psABI `argv` + `pipe2`/`dup3` Redirection
// ---------------------------------------------------------------------------

fn suite5ExecvePipeAndPsAbi() void {
    var fds: [2]i32 = .{ -1, -1 };
    assert(cater.posix.pipe2(&fds, 0) == 0, "suite5: pipe2 failed");

    const pid = cater.posix.fork();
    assert(pid >= 0, "suite5: fork failed");
    if (pid == 0) {
        assert(cater.posix.dup3(fds[1], 1, 0) == 1, "suite5: dup3 stdout failed");
        _ = cater.posix.close(fds[0]);
        _ = cater.posix.close(fds[1]);
        const argv = [_:null]?[*:0]const u8{ "echo", "cater-umode-exec-ok", null };
        const envp = [_:null]?[*:0]const u8{ "PATH=/bin", null };
        _ = cater.posix.execve("/bin/echo", &argv, &envp);
        cater.posix.exitGroup(127);
    }

    _ = cater.posix.close(fds[1]);
    var out_buf: [64]u8 = undefined;
    var total: usize = 0;
    while (total < out_buf.len) {
        const n = cater.posix.read(fds[0], out_buf[total..]);
        if (n <= 0) break;
        total += @intCast(n);
    }
    _ = cater.posix.close(fds[0]);

    var wstatus: i32 = 0;
    assert(cater.posix.wait4(@intCast(pid), &wstatus, 0) == pid, "suite5: wait4 failed");
    assert(wstatus == 0, "suite5: /bin/echo exited non-zero");
    assert(mem.eql(u8, out_buf[0..total], "cater-umode-exec-ok\n"), "suite5: piped execve output mismatch");

    cater.io.writeAll(1, "[UTEST] [PASS 5/40] execve(/bin/echo), psABI argv & pipe2/dup3 stdout capture\n");
}

// ---------------------------------------------------------------------------
// Suite 6: U-Mode Fault Containment (Child NULL Deref -> SIGSEGV, Parent Lives)
// ---------------------------------------------------------------------------

fn suite6UmodeFaultContainment() void {
    const pid = cater.posix.fork();
    assert(pid >= 0, "suite6: fork failed");
    if (pid == 0) {
        const null_ptr: *allowzero volatile u64 = @ptrFromInt(0);
        null_ptr.* = 0xBAD0_CAFE;
        cater.posix.exitGroup(0);
    }

    var wstatus: i32 = 0;
    const reaped = cater.posix.wait4(@intCast(pid), &wstatus, 0);
    assert(reaped == pid, "suite6: wait4 failed");
    assert((wstatus & 0x7F) == posix.SIGSEGV, "suite6: expected SIGSEGV termination status");

    cater.io.writeAll(1, "[UTEST] [PASS 6/40] U-mode fault containment (child SIGSEGV isolated cleanly)\n");
}

// ---------------------------------------------------------------------------
// Suite 7: Dual-Personality Cater Native Capability ABI (`0xCA7E_0000+`)
// ---------------------------------------------------------------------------

fn suite7CaterNativeCapabilities() void {
    // 1. Native `sys_info`.
    var info: native.SysInfo = .{};
    assert(cater.native.sysInfo(&info) == 0, "suite7: sysInfo failed");
    assert(info.version_minor == 2 and info.online_cpus == 4 and info.free_frames > 0, "suite7: sysInfo fields invalid");

    // 2. Native `vmo_create`, `vmo_write`, `vmo_map`, and monotonic `handle_dup` rights attenuation.
    const vmo_rc = cater.native.vmoCreate(4096);
    assert(vmo_rc > 0, "suite7: vmoCreate failed");
    const vmo_h: u32 = @intCast(vmo_rc);

    const secret = "Cater-Native-IPC-VMO-Secret";
    assert(cater.native.vmoWrite(vmo_h, 0, secret) == secret.len, "suite7: vmoWrite failed");

    const map_rc = cater.native.vmoMap(vmo_h, 4096, posix.PROT_READ | posix.PROT_WRITE);
    assert(map_rc > 0, "suite7: vmoMap failed");
    const mapped_ptr: [*]const u8 = @ptrFromInt(@as(u64, @intCast(map_rc)));
    assert(mem.eql(u8, mapped_ptr[0..secret.len], secret), "suite7: vmoMap content mismatch");
    assert(cater.posix.munmap(@intCast(map_rc), 4096) == 0, "suite7: munmap vmo failed");

    const ro_rc = cater.native.handleDup(vmo_h, native.Rights.read | native.Rights.transfer);
    assert(ro_rc > 0, "suite7: handleDup failed");
    const vmo_ro: u32 = @intCast(ro_rc);
    assert(cater.native.vmoWrite(vmo_ro, 0, "nope") == posix.negErrno(.EACCES), "suite7: attenuated RO VMO allowed write");

    // 3. VFS -> VMO export (`file_as_vmo`).
    const motd_fd: i32 = @intCast(cater.posix.open("/etc/motd", posix.O_RDONLY, 0));
    assert(motd_fd >= 0, "suite7: open /etc/motd failed");
    const f_vmo_rc = cater.native.fileAsVmo(motd_fd);
    assert(f_vmo_rc > 0, "suite7: fileAsVmo failed");
    var f_vmo_buf: [16]u8 = undefined;
    assert(cater.native.vmoRead(@intCast(f_vmo_rc), 0, &f_vmo_buf) == 16, "suite7: file VMO read failed");
    assert(mem.startsWith(u8, &f_vmo_buf, "Welcome to Cater"), "suite7: file VMO payload mismatch");
    _ = cater.native.handleClose(@intCast(f_vmo_rc));
    _ = cater.posix.close(motd_fd);

    // 4. Cross-process `channel_create` + `channel_send`/`channel_recv` with attenuated VMO handle transfer!
    var ch: [2]u32 = .{ 0, 0 };
    assert(cater.native.channelCreate(&ch) == 0, "suite7: channelCreate failed");

    const pid = cater.posix.fork();
    assert(pid >= 0, "suite7: fork for channel IPC failed");
    if (pid == 0) {
        _ = cater.native.handleClose(ch[1]);
        const send_rc = cater.native.channelSend(ch[0], "cap-transfer", &.{vmo_ro});
        assert(send_rc == 0, "suite7: child channelSend failed");
        _ = cater.native.handleClose(ch[0]);
        cater.posix.exitGroup(0);
    }

    _ = cater.native.handleClose(ch[0]);
    var rx_bytes: [64]u8 = undefined;
    var rx_handles: [4]u32 = undefined;
    var got_bytes: usize = 0;
    var got_handles: usize = 0;
    const recv_rc = cater.native.channelRecv(ch[1], &rx_bytes, &rx_handles, 0, &got_bytes, &got_handles);
    assert(recv_rc == 0, "suite7: parent channelRecv failed");
    assert(got_bytes == 12 and mem.eql(u8, rx_bytes[0..12], "cap-transfer"), "suite7: channel payload mismatch");
    assert(got_handles == 1, "suite7: expected 1 transferred handle");

    var xfer_buf: [secret.len]u8 = undefined;
    assert(cater.native.vmoRead(rx_handles[0], 0, &xfer_buf) == secret.len, "suite7: transferred VMO read failed");
    assert(mem.eql(u8, &xfer_buf, secret), "suite7: transferred VMO data mismatch");
    assert(
        cater.native.vmoWrite(rx_handles[0], 0, "deny") == posix.negErrno(.EACCES),
        "suite7: transferred attenuated VMO allowed write",
    );
    _ = cater.native.handleClose(rx_handles[0]);
    _ = cater.native.handleClose(ch[1]);
    _ = cater.native.handleClose(vmo_ro);
    _ = cater.native.handleClose(vmo_h);

    var wstatus: i32 = 0;
    assert(cater.posix.wait4(@intCast(pid), &wstatus, 0) == pid and wstatus == 0, "suite7: channel child reap failed");

    // 5. Native zero-copy `process_spawn`.
    const spawn_argv = [_:null]?[*:0]const u8{ "echo", "[UTEST] Native zero-copy process_spawn ok", null };
    const spawn_envp = [_:null]?[*:0]const u8{ "PATH=/bin", null };
    const sp_pid = cater.native.processSpawn("/bin/echo", &spawn_argv, &spawn_envp);
    assert(sp_pid > 0, "suite7: processSpawn failed");
    assert(cater.posix.wait4(@intCast(sp_pid), &wstatus, 0) == sp_pid and wstatus == 0, "suite7: spawned child reap failed");

    cater.io.writeAll(1, "[UTEST] [PASS 7/40] Cater Native ABI (sys_info, VMO, file_as_vmo, Channel cap transfer & spawn)\n");
}

// The runner requires different markers on two fresh boots of the same disk.
// Reopening the file in the original kernel would also exercise its caches.
fn suite8Storage() void {
    const path = "/data/check.bin";
    const api = cater.posix;
    var expected: [1031]u8 = @splat(0);
    for (expected[0..700], 0..) |*ch, i| ch.* = @truncate(i * 17);
    @memcpy(expected[1025..], "Cater!");

    const existing = api.open(path, posix.O_RDONLY, 0);
    const first = existing == posix.negErrno(.ENOENT);
    if (first) {
        const fd: i32 = @intCast(api.open(path, posix.O_CREAT | posix.O_RDWR, 0o644));
        assert(fd >= 0, "suite8: create failed");
        assert(api.write(fd, expected[0..700]) == 700, "suite8: spanning write failed");
        assert(api.lseek(fd, 1025, posix.SEEK_SET) == 1025, "suite8: seek failed");
        assert(api.write(fd, "Cater") == 5, "suite8: extending write failed");
        assert(api.close(fd) == 0, "suite8: close failed");
        const append_fd: i32 = @intCast(api.open("/data/CHECK.BIN", posix.O_WRONLY | posix.O_APPEND, 0));
        assert(append_fd >= 0 and api.write(append_fd, "!") == 1, "suite8: append failed");
        assert(api.close(append_fd) == 0, "suite8: close after append failed");

        const tmp = "/data/temp.bin";
        const tmp_fd: i32 = @intCast(api.open(tmp, posix.O_CREAT | posix.O_RDWR, 0o644));
        assert(tmp_fd >= 0 and api.write(tmp_fd, &expected) == expected.len, "suite8: second file failed");
        assert(api.unlink(tmp, 0) == posix.negErrno(.EBUSY), "suite8: unlinked an open file");
        _ = api.close(tmp_fd);
        const empty: i32 = @intCast(api.open(tmp, posix.O_RDWR | posix.O_TRUNC, 0));
        assert(empty >= 0 and api.lseek(empty, 0, posix.SEEK_END) == 0, "suite8: truncation failed");
        assert(api.lseek(empty, 100_000_000, posix.SEEK_SET) == 100_000_000, "suite8: large seek failed");
        assert(api.write(empty, "x") == posix.negErrno(.ENOSPC), "suite8: expected ENOSPC");
        _ = api.close(empty);
        assert(api.unlink(tmp, 0) == 0, "suite8: unlink failed");
    }
    assert(api.open("/data/temp.bin", posix.O_RDONLY, 0) == posix.negErrno(.ENOENT), "suite8: deleted entry still visible");
    const fd: i32 = @intCast(if (first) api.open(path, posix.O_RDONLY, 0) else existing);
    assert(fd >= 0, "suite8: reopen failed");
    var st: posix.Stat = .{};
    assert(api.fstat(fd, &st) == 0 and st.st_size == expected.len, "suite8: size mismatch");
    var buf: [expected.len]u8 = undefined;
    assert(api.read(fd, &buf) == buf.len and mem.eql(u8, &buf, &expected), "suite8: content mismatch");
    assert(api.read(fd, &buf) == 0 and api.close(fd) == 0, "suite8: EOF or close failed");

    const dir: i32 = @intCast(api.open("/data", posix.O_RDONLY | posix.O_DIRECTORY, 0));
    const n = api.getdents64(dir, &buf);
    assert(n > 0 and mem.indexOf(u8, buf[0..@intCast(n)], "check.bin") != null, "suite8: directory entry missing");
    _ = api.close(dir);
    checkDirectories(first);

    if (first) {
        cater.io.writeAll(1, "[UTEST] [PASS 8/40] FAT32 saved\n");
    } else {
        cater.io.writeAll(1, "[UTEST] [PASS 8/40] FAT32 restored\n");
    }
}

fn checkDirectories(first: bool) void {
    const api = cater.posix;
    const parent = "/data/Project Notes";
    const folder = parent ++ "/archive";
    const name = "Volume test report.txt";
    const payload = "saved in a subdirectory";
    if (first) {
        assert(api.mkdir(parent, 0o755) == 0, "suite8: mkdir parent failed");
        assert(api.mkdir(folder, 0o755) == 0, "suite8: mkdir child failed");
        const fd: i32 = @intCast(api.open(folder ++ "/" ++ name, posix.O_CREAT | posix.O_WRONLY, 0o644));
        assert(fd >= 0 and api.write(fd, payload) == payload.len, "suite8: nested write failed");
        assert(api.close(fd) == 0, "suite8: nested close failed");
    }
    assert(api.mkdir("/data/project notes", 0o755) == posix.negErrno(.EEXIST), "suite8: duplicate directory");
    assert(api.unlink(folder, 0) == posix.negErrno(.EISDIR), "suite8: unlink directory");
    assert(api.unlink(folder, posix.AT_REMOVEDIR) == posix.negErrno(.ENOTEMPTY), "suite8: removed nonempty directory");
    assert(api.chdir("/data/project NOTES/ARCHIVE") == 0, "suite8: nested chdir failed");
    var buf: [512]u8 = undefined;
    const dir: i32 = @intCast(api.open(".", posix.O_RDONLY | posix.O_DIRECTORY, 0));
    assert(api.getdents64(dir, buf[0..32]) == posix.negErrno(.EINVAL), "suite8: short listing buffer looked like EOF");
    const n = api.getdents64(dir, &buf);
    assert(n > 0 and mem.indexOf(u8, buf[0..@intCast(n)], name) != null, "suite8: long name missing");
    const fd: i32 = @intCast(api.open("../archive/volume test report.TXT", posix.O_RDONLY, 0));
    assert(fd >= 0 and api.read(fd, &buf) == payload.len, "suite8: nested read failed");
    assert(mem.eql(u8, buf[0..payload.len], payload), "suite8: nested payload mismatch");
    assert(api.unlink("volume~1.txt", 0) == posix.negErrno(.EBUSY), "suite8: alias bypassed open file");
    assert(api.close(fd) == 0, "suite8: close report failed");
    if (!first) {
        assert(api.unlink(name, 0) == 0, "suite8: remove report failed");
        assert(api.unlink("./", posix.AT_REMOVEDIR) == posix.negErrno(.EINVAL), "suite8: dot removal allowed");
        assert(api.unlink("..", posix.AT_REMOVEDIR) == posix.negErrno(.EINVAL), "suite8: dot-dot removal allowed");
        assert(api.unlink(folder, posix.AT_REMOVEDIR) == posix.negErrno(.EBUSY), "suite8: removed open directory");
    }
    assert(api.close(dir) == 0 and api.chdir("/") == 0, "suite8: leave directory failed");
    if (!first) {
        assert(api.unlink(folder, posix.AT_REMOVEDIR) == 0, "suite8: remove archive failed");
        assert(api.unlink(parent, posix.AT_REMOVEDIR) == 0, "suite8: remove parent failed");
        assert(api.chdir(parent) == posix.negErrno(.ENOENT), "suite8: removed directory visible");
    }
}

// The same kernel image exercises MMIO and PCI configurations. The host
// runner checks the reported PCI topology against the devices it requested.
fn checkPciInventory() void {
    var entry: native.PciInfo = undefined;
    assert(cater.posix.syscall2(native.Sys.pci_info, 0, 0) == posix.negErrno(.EFAULT), "suite9: PCI output pointer");
    assert(cater.native.pciInfo(std.math.maxInt(u64), &entry) == 0, "suite9: PCI index bounds");
    var count: u64 = 0;
    var disks: u32 = 0;
    var nics: u32 = 0;
    var sources: u32 = 0;
    var bridged = false;
    while (count < 65536) : (count += 1) {
        const rc = cater.native.pciInfo(count, &entry);
        if (rc == 0) break;
        assert(rc == 1 and entry.vendor != 0xffff and entry.slot < 32 and entry.function < 8, "suite9: invalid PCI entry");
        if (entry.vendor != 0x1af4) continue;
        if (entry.device == 0x1042) disks += 1;
        if (entry.device == 0x1044) {
            assert(entry.irq > 0, "suite9: PCI entropy has no IRQ");
            sources += 1;
        }
        if (entry.device == 0x1041) {
            assert(entry.irq > 0, "suite9: PCI Ethernet has no IRQ");
            nics += 1;
            bridged = entry.bus != 0;
        }
    }
    assert(count > 0 and count < 65536, "suite9: incomplete PCI enumeration");
    cater.io.print("[UTEST] PCI inventory: disks={d} nics={d} bridged={}\n", .{ disks, nics, bridged });
    cater.io.print("[UTEST] PCI entropy devices={d}\n", .{sources});
}

fn suite9Network() void {
    checkPciInventory();
    var config: native.NetConfig = .{};
    for (0..600) |_| {
        assert(cater.native.netConfig(&config) == 0, "suite9: no interface configuration");
        if (config.lease_seconds != 0) break;
        _ = cater.posix.nanosleep(&.{ .tv_nsec = 10_000_000 });
    }
    if (config.lease_seconds == 0 or config.dns == 0) {
        cater.io.eprint("[UTEST] DHCP timeout: RX {d}, TX {d}, IRQs {d}\n", .{ config.info.rx_frames, config.info.tx_frames, config.info.interrupts });
        cater.native.debugPoweroff(1);
    }
    var before: native.NetInfo = .{};
    assert(cater.native.netInfo(&before) == 0, "suite9: no network interface");
    const alternate = before.address == 0x0a2a012a;
    assert(if (alternate)
        before.gateway == 0x0a2a0002 and before.prefix_len == 16 and config.dns == 0x0a2a0003
    else
        before.address == 0x0a00020f and before.gateway == 0x0a000202 and before.prefix_len == 24 and config.dns == 0x0a000203, "suite9: IPv4 config");
    assert(mem.eql(u8, &before.mac, "\x52\x54\x00\xca\x7e\x15"), "suite9: MAC mismatch");
    assert(cater.posix.syscall1(native.Sys.net_info, 0) == posix.negErrno(.EFAULT), "suite9: bad output accepted");
    assert(cater.native.ping(0xffffffff) == posix.negErrno(.EINVAL), "suite9: broadcast accepted");
    const first = cater.native.ping(before.gateway);
    assert(first >= 0, "suite9: gateway ARP or ICMP failed");
    // Cross both 8-entry ring boundaries and reuse the resolved neighbor.
    for (0..9) |_| assert(cater.native.ping(before.gateway) >= 0, "suite9: repeated ping failed");
    var after: native.NetInfo = .{};
    assert(cater.native.netInfo(&after) == 0, "suite9: network snapshot failed");
    assert(after.interrupts > before.interrupts and after.tx_frames >= before.tx_frames + 11 and
        after.rx_frames >= before.rx_frames + 11, "suite9: missing interrupt or ring completions");
    cater.io.print("[UTEST] [PASS 9/40] VirtIO Ethernet, ARP and ICMP (10 replies, first RTT {d} us)\n", .{first});
}

fn suite10Dns() void {
    var config: native.NetConfig = .{};
    assert(cater.native.netConfig(&config) == 0, "suite10: missing DHCP config");
    const gateway = config.info.gateway;
    const sys = native.Sys.udp_exchange;
    assert(cater.posix.syscall1(native.Sys.net_config, 0) == posix.negErrno(.EFAULT), "suite10: bad config pointer");
    assert(cater.posix.syscall6(sys, gateway, 0, 0, 0, 0, 0) == posix.negErrno(.EINVAL), "suite10: accepted port zero");
    assert(cater.posix.syscall6(sys, gateway, 53, 0, 1473, 0, 0) == posix.negErrno(.EINVAL), "suite10: accepted oversized UDP");
    assert(cater.posix.syscall6(sys, gateway, 53, 0, 1, 0, 0) == posix.negErrno(.EFAULT), "suite10: invalid request pointer");
    const query = "\xca\x7e\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00\x05cater\x04test\x00\x00\x01\x00\x01";
    assert(cater.posix.syscall6(sys, gateway, 53535, @intFromPtr(query.ptr), query.len, 0, 512) == posix.negErrno(.EFAULT), "suite10: invalid reply pointer");
    var short: [1]u8 = .{0xaa};
    assert(cater.native.udpExchange(gateway, 53535, query, &short) == posix.negErrno(.EINVAL) and short[0] == 0xaa, "suite10: truncated UDP reply");
    const answer = cater.native.lookup("cater.test", gateway, 53535) catch |err| {
        cater.io.eprint("DNS lookup failed: {s}\n", .{@errorName(err)});
        cater.native.debugPoweroff(1);
    };
    assert(answer == 0xc0000211, "suite10: wrong A record");
    var addr: [15]u8 = undefined;
    cater.io.print("[UTEST] [PASS 10/40] DHCP, UDP and DNS (lease {s}/{d}, cater.test = 192.0.2.17)\n", .{
        cater.ipv4.format(config.info.address, &addr), config.info.prefix_len,
    });
}

fn checkedTcp(rc: i64, operation: []const u8) usize {
    if (rc < 0) {
        cater.io.eprint("[UTEST] FAIL: suite11: {s} returned {d}\n", .{ operation, rc });
        cater.native.debugPoweroff(1);
    }
    return @intCast(rc);
}

fn suite11Tcp() void {
    const api = cater.native;
    var info: native.NetInfo = .{};
    assert(api.netInfo(&info) == 0, "suite11: missing interface");
    const gateway = info.gateway;
    assert(api.tcpConnect(gateway, 0) == posix.negErrno(.EINVAL), "suite11: port zero");
    assert(api.tcpConnect(0xffffffff, 53535) == posix.negErrno(.EINVAL), "suite11: broadcast");
    const h: u32 = @intCast(checkedTcp(api.tcpConnect(gateway, 53535), "connect"));
    const ro: u32 = @intCast(checkedTcp(api.handleDup(h, native.Rights.read), "dup"));
    assert(api.tcpWrite(ro, "x") == posix.negErrno(.EACCES), "suite11: read-only write");
    assert(api.tcpShutdown(ro) == posix.negErrno(.EACCES), "suite11: read-only shutdown");
    assert(cater.posix.syscall3(native.Sys.tcp_write, h, 0, 1) == posix.negErrno(.EFAULT), "suite11: bad source");
    var payload: [3001]u8 = undefined;
    for (&payload, 0..) |*byte, i| byte.* = @intCast(i % 251);
    assert(checkedTcp(api.tcpWriteAll(h, &payload), "send") == payload.len, "suite11: short send");
    _ = checkedTcp(api.tcpShutdown(h), "shutdown");
    assert(api.tcpWrite(h, "x") == posix.negErrno(.EPIPE), "suite11: write after FIN");
    assert(api.handleClose(h) == 0, "suite11: close writer");
    var buf: [337]u8 = undefined;
    assert(api.tcpRead(h, &buf) == posix.negErrno(.EBADF), "suite11: stale handle");
    assert(cater.posix.syscall1(native.Sys.tcp_shutdown, @as(u64, ro) + 0x100000000) == posix.negErrno(.EBADF), "suite11: truncated handle");
    assert(cater.posix.syscall3(native.Sys.tcp_read, ro, 0, 12) == posix.negErrno(.EFAULT), "suite11: bad destination");
    var received: usize = 0;
    while (true) {
        const n = checkedTcp(api.tcpRead(ro, &buf), "receive");
        if (n == 0) break;
        assert(received + n <= 2 * payload.len, "suite11: duplicate bytes");
        for (buf[0..n], 0..) |byte, i| assert(byte == payload[(received + i) % payload.len], "suite11: payload mismatch");
        received += n;
    }
    assert(received == 2 * payload.len and api.handleClose(ro) == 0, "suite11: early EOF");
    const drop: u32 = @intCast(checkedTcp(api.tcpConnect(gateway, 53535), "reconnect"));
    _ = checkedTcp(api.tcpWriteAll(drop, "DROP"), "implicit close request");
    assert(api.handleClose(drop) == 0, "suite11: implicit close");
    // A new connection can start while the timer retires the old one.
    const next: u32 = @intCast(checkedTcp(api.tcpConnect(gateway, 53535), "reuse after last close"));
    _ = checkedTcp(api.tcpWriteAll(next, "NEXT"), "second send");
    var len: usize = 0;
    while (len < buf.len) {
        const n = checkedTcp(api.tcpRead(next, buf[len..]), "second receive");
        if (n == 0) break;
        len += n;
    }
    assert(mem.eql(u8, buf[0..len], "done"), "suite11: peer close");
    _ = checkedTcp(api.tcpShutdown(next), "last ACK");
    assert(api.handleClose(next) == 0, "suite11: close");
    cater.io.writeAll(1, "[UTEST] [PASS 11/40] TCP streams (3001 sent, 6002 received, both close orders)\n");
}

// Exercise a real image replacement. The CLOEXEC socket and dup3 alias must
// disappear, while an ordinary duplicate still refers to the connected stream.
fn socketChild(original: []const u8) u8 {
    const api = cater.posix;
    const fd = std.fmt.parseInt(i32, original, 10) catch return 61;
    var st: posix.Stat = .{};
    if (api.fstat(fd, &st) != posix.negErrno(.EBADF)) return 62;
    if (api.fstat(60, &st) != posix.negErrno(.EBADF)) return 63;
    if (api.fstat(59, &st) != 0 or st.st_mode & posix.S_IFMT != posix.S_IFSOCK) return 64;
    if (api.write(59, "EXEC") != 4) return 65;
    return 0;
}

fn checkSocketErrors(fd: i32, peer: *const posix.SockAddrIn) void {
    const api = cater.posix;
    const neg = posix.negErrno;
    assert(api.socket(10, posix.SOCK_STREAM, 0) == neg(.EAFNOSUPPORT), "suite12: address family");
    assert(api.socket(posix.AF_INET, 3, 0) == neg(.ESOCKTNOSUPPORT), "suite12: raw socket type");
    assert(api.socket(posix.AF_INET, posix.SOCK_STREAM, 17) == neg(.EPROTONOSUPPORT), "suite12: protocol");
    assert(api.socket(posix.AF_INET, posix.SOCK_STREAM | 0x40000000, 0) == neg(.EINVAL), "suite12: unknown flags");
    assert(api.socket(posix.AF_INET, posix.SOCK_STREAM | 0x100, 0) == neg(.EINVAL), "suite12: unknown flags");
    assert(api.connect(-1, peer) == neg(.EBADF), "suite12: invalid fd");
    assert(api.connect(0, peer) == neg(.ENOTSOCK), "suite12: console connect");
    assert(api.shutdown(1, posix.SHUT_RD) == neg(.ENOTSOCK), "suite12: console shutdown");
    assert(api.syscall3(posix.Sys.connect, @intCast(fd), 0, 16) == neg(.EFAULT), "suite12: invalid address pointer");
    for ([_]u64{ 0, 15, 129 }) |len| {
        assert(api.syscall3(posix.Sys.connect, @intCast(fd), @intFromPtr(peer), len) == neg(.EINVAL), "suite12: address length");
    }
    var bad = peer.*;
    bad.sin_family = 10;
    assert(api.connect(fd, &bad) == neg(.EAFNOSUPPORT), "suite12: endpoint family");
    assert(api.connect(fd, &posix.SockAddrIn.init(0xffffffff, 80)) == neg(.EINVAL), "suite12: broadcast");
    assert(api.connect(fd, &posix.SockAddrIn.init(peer.addressValue(), 0)) == neg(.EINVAL), "suite12: zero port");
    var buf: [4]u8 = undefined;
    assert(api.read(fd, &buf) == neg(.ENOTCONN), "suite12: unconnected read");
    assert(api.write(fd, "x") == neg(.EPIPE), "suite12: unconnected write");
    assert(api.shutdown(fd, posix.SHUT_WR) == neg(.ENOTCONN), "suite12: unconnected shutdown");
    assert(api.shutdown(fd, 3) == neg(.EINVAL), "suite12: invalid shutdown");
    assert(api.lseek(fd, 0, posix.SEEK_SET) == neg(.ESPIPE), "suite12: socket seek");
    assert(api.mmap(0, 4096, posix.PROT_READ, posix.MAP_PRIVATE, fd, 0) == neg(.ENODEV), "suite12: socket mmap");
    assert(api.dup3(fd, 59, posix.O_NONBLOCK) == neg(.EINVAL), "suite12: dup3 flags");

    // Exhaust descriptors without using more TCP connections. An unsuccessful
    // socket creation must leave the shared file and table reusable.
    var copies: [64]i32 = undefined;
    var count: usize = 0;
    while (count < copies.len) {
        const dup = api.dup(fd);
        if (dup == neg(.EMFILE)) break;
        assert(dup >= 0, "suite12: dup failed before table full");
        copies[count] = @intCast(dup);
        count += 1;
    }
    assert(count > 0 and api.socket(posix.AF_INET, posix.SOCK_STREAM, 0) == neg(.EMFILE), "suite12: descriptor limit");
    for (copies[0..count]) |copy| assert(api.close(copy) == 0, "suite12: cleanup duplicates");
}

fn checkSocketExec(fd: i32) void {
    const api = cater.posix;
    const pid = api.fork();
    assert(pid >= 0, "suite12: fork");
    if (pid == 0) {
        if (api.write(fd, "FORK") != 4) api.exitGroup(51);
        if (api.dup3(fd, 59, 0) != 59 or api.dup3(fd, 60, posix.O_CLOEXEC) != 60) api.exitGroup(52);
        var buf: [12]u8 = @splat(0);
        _ = std.fmt.bufPrint(&buf, "{d}", .{fd}) catch api.exitGroup(53);
        const argv = [_:null]?[*:0]const u8{ "utest", "--socket-child", @ptrCast(&buf), null };
        const envp = [_:null]?[*:0]const u8{ "PATH=/bin", null };
        _ = api.execve("/bin/utest", &argv, &envp);
        api.exitGroup(54);
    }
    var status: i32 = 0;
    assert(api.wait4(@intCast(pid), &status, 0) == pid, "suite12: wait4");
    if (status != 0) cater.io.eprint("[UTEST] socket child status {d}\n", .{status});
    assert(status == 0, "suite12: socket inheritance");
}

fn checkSocketIo(fd: i32, alias: i32) void {
    const api = cater.posix;
    assert(api.writeRaw(fd, 0, 1) == posix.negErrno(.EFAULT), "suite12: bad write pointer");
    const data: [5000]u8 = @splat(0x5a);
    const vec = [_]posix.IoVec{
        .{ .iov_base = @intFromPtr(&data), .iov_len = data.len },
        .{ .iov_base = @intFromPtr("DONE"), .iov_len = 4 },
    };
    const first = api.syscall3(posix.Sys.writev, @intCast(alias), @intFromPtr(&vec), vec.len);
    assert(first > 0 and first < data.len, "suite12: short writev");
    var sent: usize = @intCast(first);
    while (sent < data.len) {
        const n = api.write(fd, data[sent..]);
        assert(n > 0, "suite12: write suffix");
        sent += @intCast(n);
    }
    assert(api.write(alias, "DONE") == 4, "suite12: alias write");
    assert(api.shutdown(fd, posix.SHUT_WR) == 0, "suite12: shutdown write");
    assert(api.write(alias, "x") == posix.negErrno(.EPIPE), "suite12: shared shutdown");
    assert(api.close(fd) == 0 and api.close(fd) == posix.negErrno(.EBADF), "suite12: close");
    assert(api.readRaw(alias, @intFromPtr(ro_sentinel.ptr), 4) == posix.negErrno(.EFAULT), "suite12: read-only destination");
    // The first byte is writable. Fault on the second page after the stream
    // has reserved a prefix, then verify the retry still sees byte zero.
    const pages = api.mmap(0, 8192, posix.PROT_READ | posix.PROT_WRITE, posix.MAP_PRIVATE | posix.MAP_ANONYMOUS, -1, 0);
    assert(pages > 0, "suite12: destination mapping");
    const base: u64 = @intCast(pages);
    assert(api.munmap(base + 4096, 4096) == 0, "suite12: unmap guard");
    assert(api.readRaw(alias, base + 4095, 8) == posix.negErrno(.EFAULT), "suite12: cross-page read");
    assert(api.munmap(base, 4096) == 0, "suite12: unmap destination");
    var buf: [32]u8 = undefined;
    var n: usize = 0;
    while (n < buf.len) {
        const got = api.read(alias, buf[n..][0..@min(3, buf.len - n)]);
        assert(got >= 0, "suite12: read");
        if (got == 0) break;
        n += @intCast(got);
    }
    assert(mem.eql(u8, buf[0..n], "shared stream"), "suite12: response");
    assert(api.close(alias) == 0, "suite12: close alias");
}

fn suite12Sockets() void {
    const api = cater.posix;
    var info: native.NetInfo = .{};
    assert(cater.native.netInfo(&info) == 0, "suite12: missing interface");
    const peer = posix.SockAddrIn.init(info.gateway, 53535);
    const fd: i32 = @intCast(api.socket(posix.AF_INET, posix.SOCK_STREAM | posix.SOCK_CLOEXEC, 0));
    assert(fd >= 3, "suite12: socket");
    checkSocketErrors(fd, &peer);
    const alias: i32 = @intCast(api.dup(fd));
    assert(alias >= 0 and api.connect(alias, &peer) == 0, "suite12: connect via alias");
    assert(api.connect(fd, &peer) == posix.negErrno(.EISCONN), "suite12: repeated connect");
    checkSocketExec(fd);
    checkSocketIo(fd, alias);

    const second: i32 = @intCast(api.socket(posix.AF_INET, posix.SOCK_STREAM, posix.IPPROTO_TCP));
    assert(second == fd and api.connect(second, &peer) == 0, "suite12: reuse lowest descriptor");
    assert(api.dup3(second, 59, 0) == 59, "suite12: alias for shutdown");
    assert(api.shutdown(second, posix.SHUT_RD) == 0, "suite12: stop reads");
    var byte: [1]u8 = undefined;
    assert(api.read(59, &byte) == 0, "suite12: EOF across aliases");
    assert(api.write(59, "NEXT") == 4, "suite12: send after read shutdown");
    assert(api.shutdown(59, posix.SHUT_RDWR) == 0, "suite12: full shutdown");
    assert(api.write(second, "x") == posix.negErrno(.EPIPE), "suite12: full shutdown write");
    assert(api.close(59) == 0 and api.close(second) == 0, "suite12: cleanup");
    cater.io.writeAll(1, "[UTEST] [PASS 12/40] POSIX socket descriptors (dup, fork, exec, shutdown and reuse)\n");
}

const udp_query = "\x20\x01\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00\x05cater\x04test\x00\x00\x01\x00\x01";
const dns_size = udp_query.len + 16;

fn openUdp(protocol: u32) i32 {
    const fd = cater.posix.socket(posix.AF_INET, posix.SOCK_DGRAM | posix.SOCK_CLOEXEC, protocol);
    assert(fd >= 3, "suite13: socket");
    return @intCast(fd);
}

fn checkDatagramErrors(fd: i32, peer: *const posix.SockAddrIn) void {
    const api = cater.posix;
    const neg = posix.negErrno;
    const raw: u64 = @intCast(fd);
    var buf: [8]u8 = undefined;
    var local: posix.SockAddrIn = undefined;
    assert(api.socket(posix.AF_INET, posix.SOCK_DGRAM, posix.IPPROTO_TCP) == neg(.EPROTONOSUPPORT), "suite13: wrong protocol");
    assert(api.bind(0, peer) == neg(.ENOTSOCK), "suite13: bind on console");
    assert(api.bind(-1, peer) == neg(.EBADF), "suite13: bind closed descriptor");
    assert(api.bind(fd, peer) == neg(.EADDRNOTAVAIL), "suite13: nonlocal address");
    assert(api.bind(fd, &posix.SockAddrIn.init(0, 68)) == neg(.EADDRINUSE), "suite13: DHCP port");
    assert(api.syscall3(posix.Sys.bind, raw, 0, 16) == neg(.EFAULT), "suite13: invalid bind pointer");
    assert(api.syscall3(posix.Sys.bind, raw, @intFromPtr(peer), 15) == neg(.EINVAL), "suite13: short address");
    assert(api.getsockname(fd, &local) == 0 and local.portValue() == 0 and local.addressValue() == 0, "suite13: unbound local address");
    assert(api.connect(fd, &posix.SockAddrIn.init(peer.addressValue(), 0)) == neg(.EINVAL), "suite13: invalid UDP peer");
    assert(api.shutdown(fd, posix.SHUT_WR) == neg(.ENOTCONN), "suite13: datagram shutdown");
    assert(api.write(fd, "x") == neg(.EDESTADDRREQ), "suite13: missing destination");
    assert(api.sendto(fd, "x", posix.MSG_PEEK, peer) == neg(.EOPNOTSUPP), "suite13: send flags");
    assert(api.recvfrom(fd, &buf, 0x800, null) == neg(.EOPNOTSUPP), "suite13: receive flags");
    assert(api.syscall6(posix.Sys.sendto, raw, 0, 1, 0, @intFromPtr(peer), 16) == neg(.EFAULT), "suite13: invalid payload");
    assert(api.syscall6(posix.Sys.sendto, raw, 0, 1473, 0, @intFromPtr(peer), 16) == neg(.EMSGSIZE), "suite13: oversize datagram");
}

fn checkDatagramQueue(fd: i32, peer: *const posix.SockAddrIn) void {
    const api = cater.posix;
    const raw: u64 = @intCast(fd);
    var buf: [128]u8 = @splat(0xaa);
    var source: posix.SockAddrIn = undefined;
    var second = udp_query.*;
    second[1] = 2;
    assert(api.recvfrom(fd, &buf, posix.MSG_DONTWAIT, null) == posix.negErrno(.EAGAIN), "suite13: empty queue");
    assert(api.sendto(fd, udp_query, 0, peer) == udp_query.len, "suite13: first query");
    assert(api.sendto(fd, &second, 0, peer) == second.len, "suite13: second query");
    // The native exchange must receive its own reply while two are queued.
    assert(cater.native.udpExchange(peer.addressValue(), peer.portValue(), udp_query, &buf) == dns_size, "suite13: native coexistence");
    assert(api.recvfrom(fd, buf[0..2], posix.MSG_PEEK | posix.MSG_TRUNC, &source) == dns_size, "suite13: peek length");
    assert(source.sin_family == posix.AF_INET and source.sin_addr == peer.sin_addr and source.sin_port == peer.sin_port, "suite13: source address");
    assert(buf[0] == 0x20 and buf[1] == 1, "suite13: first ID");
    assert(api.syscall6(posix.Sys.recvfrom, raw, 0, 4, 0, 0, 0) == posix.negErrno(.EFAULT), "suite13: payload fault");
    assert(api.syscall6(posix.Sys.recvfrom, raw, @intFromPtr(&buf), 1, 0, @intFromPtr(&source), 0) == posix.negErrno(.EFAULT), "suite13: length fault");
    var len: u32 = 4;
    assert(api.syscall6(posix.Sys.recvfrom, raw, @intFromPtr(&buf), 1, 0, @intFromPtr(ro_sentinel.ptr), @intFromPtr(&len)) == posix.negErrno(.EFAULT), "suite13: source fault");
    source = posix.SockAddrIn.init(0x11223344, 0);
    buf[3] = 0xaa;
    assert(api.syscall6(posix.Sys.recvfrom, raw, @intFromPtr(&buf), 3, 0, @intFromPtr(&source), @intFromPtr(&len)) == 3, "suite13: prefix");
    assert(buf[1] == 1 and buf[2] == 0x81 and buf[3] == 0xaa, "suite13: prefix bounds");
    assert(len == 16 and source.sin_port == peer.sin_port and source.addressValue() == 0x11223344, "suite13: short source buffer");
    assert(api.read(fd, &buf) == dns_size and buf[1] == 2 and mem.eql(u8, buf[dns_size - 4 .. dns_size], "\xc0\x00\x02\x11"), "suite13: packet boundaries");
    assert(api.recvfrom(fd, &buf, posix.MSG_DONTWAIT, null) == posix.negErrno(.EAGAIN), "suite13: truncated tail");
}

fn checkDatagramSizes(fd: i32, peer: *const posix.SockAddrIn) void {
    const api = cater.posix;
    var payload: [native.udp_max_payload]u8 = @splat(0x5a);
    assert(api.sendto(fd, &payload, 0, peer) == payload.len, "suite13: maximum datagram");
    @memset(&payload, 0);
    assert(api.recvfrom(fd, &payload, 0, null) == payload.len and mem.allEqual(u8, &payload, 0x5a), "suite13: maximum reply");
    assert(api.sendto(fd, "", 0, peer) == 0, "suite13: empty datagram");
    assert(api.recvfrom(fd, &payload, 0, null) == 0, "suite13: empty reply");
    assert(api.sendto(fd, udp_query, 0, peer) == udp_query.len, "suite13: send after empty datagram");
    assert(api.recvfrom(fd, payload[0..0], posix.MSG_TRUNC, null) == dns_size, "suite13: zero capacity");
    assert(api.recvfrom(fd, &payload, posix.MSG_DONTWAIT, null) == posix.negErrno(.EAGAIN), "suite13: zero capacity consumption");
}

fn suite13Datagrams() void {
    const api = cater.posix;
    var info: native.NetInfo = .{};
    assert(cater.native.netInfo(&info) == 0, "suite13: missing interface");
    const peer = posix.SockAddrIn.init(info.gateway, 53535);
    const local = posix.SockAddrIn.init(info.address, 41020);
    const wildcard = posix.SockAddrIn.init(posix.INADDR_ANY, 41020);
    const fd = openUdp(0);
    checkDatagramErrors(fd, &peer);
    assert(api.bind(fd, &local) == 0, "suite13: bind");
    assert(api.bind(fd, &local) == posix.negErrno(.EINVAL), "suite13: rebind");
    const alias: i32 = @intCast(api.dup(fd));
    assert(alias >= 0 and api.close(fd) == 0, "suite13: duplicate");
    const other = openUdp(posix.IPPROTO_UDP);
    assert(api.bind(other, &wildcard) == posix.negErrno(.EADDRINUSE), "suite13: port still pinned");
    var actual: posix.SockAddrIn = undefined;
    assert(api.getsockname(alias, &actual) == 0 and actual.sin_addr == local.sin_addr and actual.sin_port == local.sin_port, "suite13: local endpoint");
    checkDatagramQueue(alias, &peer);
    assert(api.close(alias) == 0 and api.bind(other, &wildcard) == 0, "suite13: reuse after last close");
    const automatic = openUdp(0);
    assert(api.sendto(automatic, udp_query, 0, &peer) == udp_query.len, "suite13: implicit bind");
    assert(api.getsockname(automatic, &actual) == 0 and actual.portValue() >= 49152, "suite13: ephemeral port");
    checkDatagramSizes(other, &peer);
    var reply: [64]u8 = undefined;
    assert(api.recvfrom(automatic, &reply, 0, null) == dns_size and reply[1] == 1, "suite13: independent queues");
    assert(api.close(automatic) == 0 and api.close(other) == 0, "suite13: cleanup");
    const dynamic = openUdp(0);
    assert(api.bind(dynamic, &posix.SockAddrIn.init(0, 0)) == 0 and api.getsockname(dynamic, &actual) == 0 and actual.portValue() >= 49152, "suite13: bind port zero");
    assert(api.close(dynamic) == 0, "suite13: ephemeral cleanup");

    // Descriptor capacity exceeds endpoint capacity. A failed bind must
    // leave the file unbound, and a final close must make room immediately.
    var sockets: [16]i32 = undefined;
    const any = posix.SockAddrIn.init(0, 0);
    for (&sockets) |*slot| {
        slot.* = openUdp(0);
        assert(api.bind(slot.*, &any) == 0, "suite13: allocate endpoint");
    }
    const extra = openUdp(0);
    assert(api.bind(extra, &any) == posix.negErrno(.ENOBUFS), "suite13: endpoint limit");
    assert(api.close(sockets[0]) == 0 and api.bind(extra, &any) == 0, "suite13: endpoint recovery");
    for (sockets[1..]) |slot| assert(api.close(slot) == 0, "suite13: release endpoint");
    assert(api.close(extra) == 0, "suite13: release extra");
    cater.io.writeAll(1, "[UTEST] [PASS 13/40] UDP sockets (bind, datagrams, truncation and port reuse)\n");
}

fn openStream() i32 {
    const fd = cater.posix.socket(posix.AF_INET, posix.SOCK_STREAM | posix.SOCK_CLOEXEC, 0);
    assert(fd >= 3, "TCP: open socket");
    return @intCast(fd);
}

fn tcpFixture() posix.SockAddrIn {
    var info: native.NetInfo = .{};
    assert(cater.native.netInfo(&info) == 0, "TCP: no interface");
    return posix.SockAddrIn.init(info.gateway, 53535);
}

fn localPort(fd: i32, peer: posix.SockAddrIn) u16 {
    const api = cater.posix;
    var remote: posix.SockAddrIn = undefined;
    var local: posix.SockAddrIn = undefined;
    var info: native.NetInfo = .{};
    assert(cater.native.netInfo(&info) == 0, "TCP: missing interface");
    assert(api.getpeername(fd, &remote) == 0 and mem.eql(u8, mem.asBytes(&remote), mem.asBytes(&peer)), "TCP: peer endpoint");
    assert(api.getsockname(fd, &local) == 0 and local.addressValue() == info.address and local.portValue() >= 49152, "TCP: local endpoint");
    return local.portValue();
}

fn expectTimeout(fd: i32, us: u64) void {
    const api = cater.posix;
    var value: posix.Timeval = undefined;
    var len: u32 = @sizeOf(posix.Timeval);
    assert(api.getsockopt(fd, posix.SOL_SOCKET, posix.SO_RCVTIMEO, mem.asBytes(&value), &len) == 0 and len == 16, "timeout: get");
    assert(value.tv_sec == us / 1_000_000 and value.tv_usec == us % 1_000_000, "timeout: value");
}

fn checkOptions(fd: i32, kind: u32) void {
    const api = cater.posix;
    var actual: u32 = 0;
    var len: u32 = 4;
    assert(api.getsockopt(fd, posix.SOL_SOCKET, posix.SO_TYPE, mem.asBytes(&actual), &len) == 0 and actual == kind, "options: type");
    const bad: posix.Timeval = .{ .tv_usec = 1000000 };
    assert(api.setsockopt(fd, posix.SOL_SOCKET, posix.SO_RCVTIMEO, mem.asBytes(&bad)) == posix.negErrno(.EINVAL), "options: invalid timeval");
    assert(api.setsockopt(fd, posix.SOL_SOCKET, posix.SO_RCVTIMEO, "x") == posix.negErrno(.EINVAL), "options: short input");
    assert(api.setsockopt(fd, posix.SOL_SOCKET, posix.SO_TYPE, "x") == posix.negErrno(.ENOPROTOOPT), "options: read only");
    assert(api.syscall6(posix.Sys.getsockopt, @intCast(fd), posix.SOL_SOCKET, posix.SO_TYPE, 0, @intFromPtr(&len), 0) == posix.negErrno(.EFAULT), "options: bad pointer");
    assert(api.setReceiveTimeout(fd, 0) == 0, "options: clear deadline");
    expectTimeout(fd, 0);
    const dup: i32 = @intCast(api.dup(fd));
    assert(api.setReceiveTimeout(dup, 30000) == 0 and api.close(dup) == 0, "options: alias");
    expectTimeout(fd, 30000);
}

fn showNetstat() void {
    runNetstat(false);
}

fn runNetstat(details: bool) void {
    const api = cater.posix;
    const pid = api.fork();
    assert(pid >= 0, "suite14: fork netstat");
    if (pid == 0) {
        const argv = [_:null]?[*:0]const u8{ "netstat", if (details) "-t" else null, null };
        const envp = [_:null]?[*:0]const u8{ "PATH=/bin", null };
        _ = api.execve("/bin/netstat", &argv, &envp);
        api.exitGroup(127);
    }
    var status: i32 = 0;
    assert(api.wait4(@intCast(pid), &status, 0) == pid and status == 0, "suite14: netstat");
}

fn waitForCleanup() void {
    var records: [native.endpoint_capacity]native.EndpointInfo = undefined;
    for (0..300) |_| {
        if (cater.native.netEndpoints(&records) == 0) return;
        _ = cater.posix.nanosleep(&.{ .tv_nsec = 10_000_000 });
    }
    showNetstat();
    assert(false, "TCP: deferred cleanup");
}

fn finishTagged(fd: i32, tag: u8) void {
    const api = cater.posix;
    const request = [_]u8{ 'S', 'L', 'O', 'T', tag };
    var reply: [2]u8 = undefined;
    assert(api.write(fd, &request) == request.len and api.shutdown(fd, posix.SHUT_WR) == 0, "TCP: send tag");
    assert(api.read(fd, &reply) == 1 and reply[0] == tag and api.read(fd, &reply) == 0, "TCP: wrong tag or EOF");
    assert(api.close(fd) == 0, "TCP: close tagged socket");
}

fn checkParallelOpens(peer: *const posix.SockAddrIn) void {
    const api = cater.posix;
    const pid = api.fork();
    assert(pid >= 0, "suite14: fork clients");
    // Both processes issue active opens against the same server without
    // waiting for the other process to finish its handshake or teardown.
    const fd = openStream();
    assert(api.connect(fd, peer) == 0, "suite14: process connect");
    finishTagged(fd, if (pid == 0) 'C' else 'P');
    if (pid == 0) api.exitGroup(0);
    var status: i32 = 0;
    assert(api.wait4(@intCast(pid), &status, 0) == pid and status == 0, "suite14: parallel child");
}

fn suite14ParallelTcp() void {
    const api = cater.posix;
    const peer = tcpFixture();
    const gateway = peer.addressValue();
    checkParallelOpens(&peer);
    waitForCleanup();
    const stalled = openStream();
    var addr: posix.SockAddrIn = undefined;
    assert(api.getsockname(stalled, &addr) == 0 and addr.portValue() == 0, "suite14: unconnected endpoint");
    assert(api.getpeername(stalled, &addr) == posix.negErrno(.ENOTCONN), "suite14: missing peer");
    assert(api.connect(stalled, &peer) == 0, "suite14: stalled connection");
    const port = localPort(stalled, peer);
    const slow = openStream();
    assert(api.connect(slow, &peer) == 0 and localPort(slow, peer) != port, "suite14: second connection");
    const rc = cater.native.tcpConnect(gateway, peer.portValue());
    assert(rc >= 0, "suite14: native connection");
    const h: u32 = @intCast(rc);
    const udp = openUdp(0);
    assert(api.getpeername(udp, &addr) == posix.negErrno(.ENOTCONN), "suite14: UDP peer");
    assert(api.bind(udp, &posix.SockAddrIn.init(0, 0)) == 0, "suite14: UDP bind");
    assert(api.write(stalled, "FILL") == 4, "suite14: fill window");
    var records: [native.endpoint_capacity]native.EndpointInfo = undefined;
    assert(api.syscall2(native.Sys.net_endpoints, 0, 1) == posix.negErrno(.EFAULT), "suite14: snapshot fault");
    assert(cater.native.netEndpoints(records[0..1]) == 1, "suite14: snapshot bound");
    // A TCP sender may hold a short segment when less than one MSS fits.
    // Host tests fill all 12288 bytes deterministically. Here require that a
    // full segment cannot fit and that other sockets still make progress.
    var stalled_bytes: u16 = 0;
    for (0..200) |_| {
        assert(cater.native.netEndpoints(&records) == 4, "suite14: endpoint count");
        for (records[0..3]) |row| {
            assert(row.state == .established and row.remote_port == peer.portValue(), "suite14: TCP state");
            if (row.local_port == port) stalled_bytes = row.rx_bytes;
        }
        if (stalled_bytes > 12288 - 1460) break;
        _ = api.nanosleep(&.{ .tv_nsec = 10_000_000 });
    }
    showNetstat();
    var stats: [native.tcp_capacity]native.TcpStats = undefined;
    assert(api.syscall2(native.Sys.tcp_stats, 0, 1) == posix.negErrno(.EFAULT), "suite14: stats fault");
    assert(cater.native.tcpStats(stats[0..0]) == 0 and cater.native.tcpStats(stats[0..1]) == 1, "suite14: stats capacity");
    assert(cater.native.tcpStats(&stats) == 3, "suite14: TCP flow count");
    var matched = false;
    for (stats[0..3]) |row| {
        if (row.endpoint.local_port != port) continue;
        matched = row.acked == 4 and row.received >= stalled_bytes and row.endpoint.rx_bytes + row.receive_window == 12288 and
            row.cwnd >= row.peer_mss and row.rto_us != 0;
    }
    assert(matched, "suite14: flow statistics");
    runNetstat(true);
    assert(stalled_bytes > 12288 - 1460 and stalled_bytes <= 12288 and records[3].state == .udp_bound, "suite14: receive window or UDP state");
    var buf: [512]u8 = undefined;
    checkOptions(slow, posix.SOCK_STREAM);
    checkOptions(udp, posix.SOCK_DGRAM);
    assert(api.read(slow, &buf) == posix.negErrno(.EAGAIN), "suite14: TCP timeout");
    assert(api.recvfrom(udp, &buf, 0, null) == posix.negErrno(.EAGAIN), "suite14: UDP timeout");
    assert(api.setReceiveTimeout(slow, 2000000) == 0, "suite14: restore timeout");
    assert(cater.native.tcpWriteAll(h, "SLOTN") == 5 and cater.native.tcpShutdown(h) == 0, "suite14: native write");
    assert(cater.native.tcpRead(h, &buf) == 1 and buf[0] == 'N' and cater.native.tcpRead(h, &buf) == 0, "suite14: native reply");
    assert(cater.native.handleClose(h) == 0, "suite14: native close");
    assert(cater.native.ping(gateway) >= 0, "suite14: concurrent ICMP");
    assert((cater.native.lookup("cater.test", gateway, 53535) catch 0) == 0xc0000211, "suite14: concurrent DNS");
    finishTagged(slow, 'P');
    const count = cater.native.netEndpoints(&records);
    assert(count >= 2, "suite14: active endpoints");
    var preserved = false;
    for (records[0..@intCast(count)]) |row| {
        if (row.local_port == port and row.state == .established and row.rx_bytes >= stalled_bytes) preserved = true;
    }
    assert(preserved, "suite14: stalled stream changed during independent I/O");
    var total: usize = 0;
    while (true) {
        const n = api.read(stalled, &buf);
        assert(n >= 0 and mem.allEqual(u8, buf[0..@intCast(n)], 0x6b), "suite14: mixed bytes");
        if (n == 0) break;
        total += @intCast(n);
    }
    assert(total == 16384 and api.shutdown(stalled, posix.SHUT_WR) == 0, "suite14: resume full window");
    assert(api.close(stalled) == 0 and api.close(udp) == 0, "suite14: cleanup");
    waitForCleanup();
    cater.io.writeAll(1, "[UTEST] [PASS 14/40] Parallel TCP (native, POSIX, flow control, timeouts and netstat)\n");
}

fn suite15TcpCapacity() void {
    const api = cater.posix;
    const peer = tcpFixture();
    var fds: [native.tcp_capacity]i32 = undefined;
    var ports: [native.tcp_capacity]u16 = undefined;
    for (&fds, 0..) |*fd, i| {
        fd.* = openStream();
        assert(api.connect(fd.*, &peer) == 0, "suite15: fill table");
        const port = localPort(fd.*, peer);
        assert(mem.indexOfScalar(u16, ports[0..i], port) == null, "suite15: repeated local port");
        ports[i] = port;
    }
    const extra = openStream();
    assert(api.connect(extra, &peer) == posix.negErrno(.ENOBUFS), "suite15: table limit");
    assert(cater.native.tcpConnect(peer.addressValue(), peer.portValue()) == posix.negErrno(.ENOBUFS), "suite15: shared limit");
    const middle = fds.len / 2;
    finishTagged(fds[middle], middle);
    assert(api.connect(extra, &peer) == 0, "suite15: reuse after close");
    assert(mem.indexOfScalar(u16, &ports, localPort(extra, peer)) == null, "suite15: premature port reuse");
    fds[middle] = extra;
    for (0..fds.len) |index| {
        const i = fds.len - 1 - index;
        finishTagged(fds[i], if (i == middle) 0xff else @intCast(i));
    }
    waitForCleanup();
    cater.io.writeAll(1, "[UTEST] [PASS 15/40] TCP capacity (16 concurrent clients, slot reuse and cleanup)\n");
}

fn startClients(request: []const u8) i32 {
    const api = cater.posix;
    const fd = openStream();
    assert(api.connect(fd, &tcpFixture()) == 0, "inbound: control connect");
    assert(api.write(fd, request) == request.len and api.shutdown(fd, posix.SHUT_WR) == 0, "inbound: control send");
    return fd;
}

fn finishClients(fd: i32) void {
    const api = cater.posix;
    var reply: [8]u8 = undefined;
    var used: usize = 0;
    while (used < reply.len) {
        const n = api.read(fd, reply[used..]);
        assert(n >= 0, "inbound: control read");
        if (n == 0) break;
        used += @intCast(n);
    }
    assert(mem.eql(u8, reply[0..used], "OK") and api.close(fd) == 0, "inbound: host verification");
}

fn waitForListener(ready: usize, capacity: usize) void {
    var rows: [native.endpoint_capacity]native.EndpointInfo = undefined;
    for (0..400) |_| {
        const n = cater.native.netEndpoints(&rows);
        assert(n >= 0, "inbound: endpoint query");
        for (rows[0..@intCast(n)]) |row| {
            if (row.state == .listen and row.local_port == 2222 and row.rx_bytes == ready and row.tx_bytes == capacity) return;
        }
        _ = cater.posix.nanosleep(&.{ .tv_nsec = 10_000_000 });
    }
    showNetstat();
    assert(false, "inbound: listener state");
}

fn echoAccepted(fd: i32) void {
    const api = cater.posix;
    var buffer: [32]u8 = undefined;
    var used: usize = 0;
    while (used < buffer.len) {
        const n = api.read(fd, buffer[used..]);
        assert(n >= 0, "suite16: read");
        if (n == 0) break;
        used += @intCast(n);
    }
    assert(used == 5 or used == 6, "suite16: stream size");
    assert(api.write(fd, buffer[0..used]) == used, "suite16: echo");
    assert(api.shutdown(fd, posix.SHUT_WR) == 0 and api.close(fd) == 0, "suite16: close");
}

fn checkAcceptLimit(server: i32) void {
    const api = cater.posix;
    var copies: [64]i32 = undefined;
    var count: usize = 0;
    while (count < copies.len) {
        const rc = api.dup(server);
        if (rc == posix.negErrno(.EMFILE)) break;
        assert(rc >= 0, "suite16: descriptor allocation");
        copies[count] = @intCast(rc);
        count += 1;
    }
    assert(api.accept(server, null) == posix.negErrno(.EMFILE), "suite16: descriptor exhaustion");
    for (copies[0..count]) |fd| assert(api.close(fd) == 0, "suite16: descriptor cleanup");
    waitForListener(2, 2);
}

fn checkListenerCleanup() void {
    const api = cater.posix;
    const any = posix.SockAddrIn.init(0, 2222);
    const server = openStream();
    assert(api.bind(server, &any) == 0 and api.listen(server, 1) == 0, "suite16: pending close setup");
    const control = startClients("DROPQ");
    waitForListener(1, 1);
    assert(api.close(server) == 0, "suite16: pending close");
    const next = openStream();
    assert(api.bind(next, &any) == 0, "suite16: reuse port with pending close");
    finishClients(control);
    assert(api.close(next) == 0, "suite16: release reused port");
    waitForCleanup();

    var bound: [native.listener_capacity]i32 = undefined;
    for (&bound) |*fd| {
        fd.* = openStream();
        assert(api.listen(fd.*, 1) == 0, "suite16: fill binding table");
    }
    const extra = openStream();
    assert(api.listen(extra, 1) == posix.negErrno(.ENOBUFS), "suite16: binding limit");
    for (bound) |fd| assert(api.close(fd) == 0, "suite16: release bindings");
    assert(api.listen(extra, 1) == 0 and api.close(extra) == 0, "suite16: retry binding");
    const active = openStream();
    const local = posix.SockAddrIn.init(0, 41022);
    assert(api.bind(active, &local) == 0 and api.connect(active, &tcpFixture()) == 0, "suite16: bound connect");
    var actual: posix.SockAddrIn = undefined;
    assert(api.getsockname(active, &actual) == 0 and actual.portValue() == local.portValue(), "suite16: selected source");
    finishTagged(active, 'B');
    waitForCleanup();
}

fn suite16Listeners() void {
    const api = cater.posix;
    const neg = posix.negErrno;
    const any = posix.SockAddrIn.init(0, 2222);
    const fd = openStream();
    const replacement = openStream();
    const udp = openUdp(0);
    var local: posix.SockAddrIn = undefined;
    var peer: posix.SockAddrIn = undefined;
    assert(api.listen(0, 2) == neg(.ENOTSOCK) and api.listen(-1, 1) == neg(.EBADF), "suite16: invalid descriptors");
    assert(api.listen(udp, 1) == neg(.EOPNOTSUPP) and api.accept(udp, null) == neg(.EOPNOTSUPP), "suite16: UDP listener");
    assert(api.bind(udp, &any) == 0 and api.close(udp) == 0, "suite16: UDP namespace");
    assert(api.accept(fd, null) == neg(.EINVAL), "suite16: unbound accept");
    assert(api.bind(fd, &tcpFixture()) == neg(.EADDRNOTAVAIL), "suite16: nonlocal bind");
    assert(api.bind(fd, &any) == 0 and api.bind(fd, &any) == neg(.EINVAL), "suite16: bind");
    assert(api.getsockname(fd, &local) == 0 and local.portValue() == 2222, "suite16: local port");
    assert(api.bind(replacement, &any) == neg(.EADDRINUSE), "suite16: duplicate bind");
    assert(api.listen(fd, 0) == 0, "suite16: listen");
    waitForListener(0, 1);
    var enabled: u32 = 0;
    var size: u32 = 4;
    assert(api.getsockopt(fd, posix.SOL_SOCKET, posix.SO_ACCEPTCONN, mem.asBytes(&enabled), &size) == 0 and enabled == 1, "suite16: SO_ACCEPTCONN");
    assert(api.setReceiveTimeout(fd, 30000) == 0 and api.accept(fd, null) == neg(.EAGAIN), "suite16: accept deadline");
    assert(api.accept4(fd, null, 0x40000000) == neg(.EINVAL), "suite16: accept flags");
    assert(api.setReceiveTimeout(fd, 4000000) == 0 and api.listen(fd, 2) == 0, "suite16: resize");
    const alias: i32 = @intCast(api.dup(fd));
    assert(alias >= 0 and api.close(fd) == 0, "suite16: duplicate listener");
    assert(api.connect(alias, &tcpFixture()) == neg(.EINVAL), "suite16: connect listening socket");
    assert(api.fcntl(alias, posix.F_SETFL, posix.O_NONBLOCK) == 0, "suite16: nonblocking listener");
    assert(api.accept(alias, null) == neg(.EAGAIN), "suite16: empty accept");
    var item = [_]posix.PollFd{.{ .fd = alias, .events = posix.POLLIN }};
    assert(api.poll(&item, 0) == 0, "suite16: empty listener readiness");
    const control = startClients("PAIR");
    assert(api.poll(&item, 4000) == 1 and item[0].revents == posix.POLLIN, "suite16: listener ready");
    waitForListener(2, 2);
    showNetstat();
    checkAcceptLimit(alias);
    assert(api.syscall3(posix.Sys.accept, @intCast(alias), @intFromPtr(&peer), 0) == neg(.EFAULT), "suite16: address length fault");
    const first: i32 = @intCast(api.accept(alias, &peer));
    assert(first >= 0 and peer.sin_family == posix.AF_INET and peer.portValue() != 0, "suite16: first accept");
    assert(api.getpeername(first, &local) == 0 and mem.eql(u8, mem.asBytes(&peer), mem.asBytes(&local)), "suite16: peer");
    expectTimeout(first, 4000000);
    assert(api.fcntl(first, posix.F_GETFL, 0) == posix.O_RDWR, "suite16: accept inherited O_NONBLOCK");
    const second: i32 = @intCast(api.accept4(alias, null, posix.SOCK_CLOEXEC | posix.SOCK_NONBLOCK));
    assert(second >= 0 and api.getpeername(second, &local) == 0 and local.sin_port != peer.sin_port, "suite16: distinct peers");
    assert(api.getsockname(second, &local) == 0 and local.portValue() == 2222 and local.addressValue() != 0, "suite16: accepted local");
    assert(api.poll(&item, 0) == 0, "suite16: listener drained");
    assert(api.fcntl(second, posix.F_GETFL, 0) == posix.O_RDWR | posix.O_NONBLOCK, "suite16: accept4 mode");
    assert(api.fcntl(second, posix.F_GETFD, 0) == posix.FD_CLOEXEC, "suite16: accept4 cloexec");
    assert(api.fcntl(second, posix.F_SETFL, 0) == 0, "suite16: restore mode");
    assert(api.close(alias) == 0 and api.bind(replacement, &any) == 0, "suite16: rebind while children active");
    assert(api.close(replacement) == 0, "suite16: replacement close");
    echoAccepted(second);
    echoAccepted(first);
    finishClients(control);
    const automatic = openStream();
    assert(api.listen(automatic, 1000) == 0 and api.getsockname(automatic, &local) == 0 and local.portValue() >= 49152, "suite16: automatic bind");
    assert(api.close(automatic) == 0, "suite16: close automatic listener");
    waitForCleanup();
    checkListenerCleanup();
    cater.io.writeAll(1, "[UTEST] [PASS 16/40] TCP listeners (bind, backlog, accept, close and port reuse)\n");
}

fn suite17Echo() void {
    // Reuse kernel stack addresses across CPUs while handlers and their
    // parent exit, drop inherited sockets and wake wait4 concurrently.
    for (0..4) |_| runForkedEcho();
    cater.io.writeAll(1, "[UTEST] [PASS 17/40] Echo server (four rounds of paired clients and child reaping)\n");
}

fn runForkedEcho() void {
    const api = cater.posix;
    const pid = api.fork();
    assert(pid >= 0, "suite17: fork");
    if (pid == 0) {
        const argv = [_:null]?[*:0]const u8{ "echod", "--fork", "2222", "2", null };
        const envp = [_:null]?[*:0]const u8{ "PATH=/bin", null };
        _ = api.execve("/bin/echod", &argv, &envp);
        api.exitGroup(127);
    }
    waitForListener(0, 8);
    const control = startClients("ECHO");
    finishClients(control);
    var status: i32 = 0;
    assert(api.wait4(@intCast(pid), &status, 0) == pid and status == 0, "suite17: server exit");
    waitForCleanup();
}

fn suite18Poll() void {
    const api = cater.posix;
    const neg = posix.negErrno;
    var pipes: [2]i32 = undefined;
    assert(api.pipe2(&pipes, posix.O_CLOEXEC | posix.O_NONBLOCK) == 0, "suite18: pipe");
    const reader = pipes[0];
    const writer = pipes[1];
    assert(api.fcntl(reader, posix.F_GETFD, 0) == posix.FD_CLOEXEC, "suite18: pipe flags");
    const alias: i32 = @intCast(api.fcntl(reader, posix.F_DUPFD_CLOEXEC, 20));
    assert(alias == 20 and api.fcntl(alias, posix.F_SETFD, 0) == 0, "suite18: duplicate");
    assert(api.fcntl(alias, posix.F_GETFD, 0) == 0 and api.fcntl(reader, posix.F_GETFD, 0) == 1, "suite18: descriptor isolation");
    assert(api.fcntl(reader, posix.F_DUPFD, 64) == neg(.EINVAL) and api.fcntl(-1, posix.F_GETFD, 0) == neg(.EBADF), "suite18: fcntl bounds");
    assert(api.fcntl(alias, 999, 0) == neg(.EINVAL), "suite18: invalid command");
    var events = [_]posix.PollFd{
        .{ .fd = reader, .events = posix.POLLIN, .revents = 0xffff },
        .{ .fd = writer, .events = posix.POLLOUT },
        .{ .fd = -1, .events = 0xffff, .revents = 0xffff },
        .{ .fd = 64 },
        .{ .fd = alias, .events = posix.POLLIN },
    };
    assert(api.ppoll(&events, null) == 2, "suite18: ready count");
    assert(events[0].revents == 0 and events[1].revents == posix.POLLOUT and events[2].revents == 0 and events[3].revents == posix.POLLNVAL, "suite18: selection");
    assert(api.syscall6(posix.Sys.ppoll, 0, 65, 0, 0, 0, 0) == neg(.EINVAL), "suite18: array limit");
    assert(api.syscall6(posix.Sys.ppoll, 0, 1, 0, 0, 0, 0) == neg(.EFAULT), "suite18: null array");
    assert(api.syscall6(posix.Sys.ppoll, 0, 0, 1, 0, 0, 0) == neg(.EFAULT), "suite18: bad timeout");
    assert(api.syscall6(posix.Sys.ppoll, 0, 0, 0, 1, 8, 0) == neg(.EFAULT), "suite18: signal mask");
    assert(api.syscall6(posix.Sys.ppoll, 0, 0, 0, 1, 4, 0) == neg(.EINVAL), "suite18: signal mask size");
    assert(api.ppoll(&events, &.{ .tv_nsec = -1 }) == neg(.EINVAL), "suite18: negative timeout");
    const zero: posix.Timespec = .{};
    assert(api.syscall6(posix.Sys.ppoll, @intFromPtr(ro_sentinel.ptr), 1, @intFromPtr(&zero), 0, 0, 0) == neg(.EFAULT), "suite18: read-only revents");
    var start: posix.Timespec = .{};
    var stop: posix.Timespec = .{};
    assert(api.clockGettime(posix.CLOCK_MONOTONIC, &start) == 0, "suite18: start clock");
    assert(api.poll(events[0..1], 15) == 0 and api.poll(events[0..0], 1) == 0, "suite18: timeout");
    assert(api.clockGettime(posix.CLOCK_MONOTONIC, &stop) == 0, "suite18: stop clock");
    assert((stop.tv_sec - start.tv_sec) * 1_000_000_000 + stop.tv_nsec - start.tv_nsec >= 16_000_000, "suite18: early timeout");
    var page: [4096]u8 = @splat(0x71);
    assert(api.read(reader, &page) == neg(.EAGAIN), "suite18: empty pipe");
    assert(api.write(writer, &page) == page.len and api.write(writer, "x") == neg(.EAGAIN), "suite18: full pipe");
    assert(api.poll(&events, 0) == 3 and events[1].revents == 0 and events[4].revents == posix.POLLIN, "suite18: duplicate readiness");
    assert(api.close(writer) == 0 and api.poll(&events, 0) == 4, "suite18: close writer");
    assert(events[0].revents == posix.POLLIN | posix.POLLHUP and events[1].revents == posix.POLLNVAL, "suite18: buffered hangup");
    assert(api.read(alias, &page) == page.len and api.read(reader, &page) == 0, "suite18: pipe EOF");
    assert(api.poll(events[0..1], 0) == 1 and events[0].revents == posix.POLLHUP, "suite18: drained hangup");
    assert(api.close(reader) == 0 and api.close(alias) == 0, "suite18: cleanup");
    cater.io.writeAll(1, "[UTEST] [PASS 18/40] Descriptor readiness (flags, pipes, deadlines, faults and hangups)\n");
}

fn socketError(fd: i32) u32 {
    var value: u32 = 0xffff;
    var len: u32 = @sizeOf(u32);
    assert(cater.posix.getsockopt(fd, posix.SOL_SOCKET, posix.SO_ERROR, mem.asBytes(&value), &len) == 0 and len == 4, "suite19: SO_ERROR");
    return value;
}

fn waitReady(fd: i32, interest: u16) u16 {
    var item = [_]posix.PollFd{.{ .fd = fd, .events = interest }};
    assert(cater.posix.poll(&item, 5000) == 1, "suite19: readiness deadline");
    return item[0].revents;
}

fn checkAsyncOpen() void {
    const api = cater.posix;
    const neg = posix.negErrno;
    // An unused on-link address in both isolated QEMU subnets never answers ARP.
    const unreachable_peer = posix.SockAddrIn.init((tcpFixture().addressValue() & 0xffffff00) | 200, 53535);
    for (0..2) |attempt| {
        const fd: i32 = @intCast(api.socket(posix.AF_INET, posix.SOCK_STREAM | posix.SOCK_NONBLOCK, 0));
        assert(api.connect(fd, &unreachable_peer) == neg(.EINPROGRESS), "suite19: deferred connect");
        assert(api.connect(fd, &unreachable_peer) == neg(.EALREADY), "suite19: duplicate pending open");
        if (attempt != 0) {
            assert(waitReady(fd, 0) == posix.POLLERR | posix.POLLHUP, "suite19: async failure");
            var size: u32 = 4;
            assert(api.syscall6(posix.Sys.getsockopt, @intCast(fd), posix.SOL_SOCKET, posix.SO_ERROR, 0, @intFromPtr(&size), 0) == neg(.EFAULT), "suite19: SO_ERROR copy fault");
            assert(waitReady(fd, 0) == posix.POLLERR | posix.POLLHUP, "suite19: lost error on copy fault");
            assert(socketError(fd) == @backingInt(posix.Errno.ETIMEDOUT) and socketError(fd) == 0, "suite19: consume pending error once");
            assert(waitReady(fd, 0) == posix.POLLHUP, "suite19: error cleared");
        }
        assert(api.close(fd) == 0, "suite19: cancel or release open");
    }
    waitForCleanup();
}

fn checkAsyncTcp() void {
    const api = cater.posix;
    const neg = posix.negErrno;
    const fd = openStream();
    const alias: i32 = @intCast(api.fcntl(fd, posix.F_DUPFD, 10));
    assert(alias == 10 and api.fcntl(alias, posix.F_GETFD, 0) == 0, "suite19: duplicate socket");
    const pid = api.fork();
    assert(pid >= 0, "suite19: fork flags");
    if (pid == 0) {
        if (api.fcntl(alias, posix.F_SETFL, posix.O_RDWR | posix.O_NONBLOCK) != 0) api.exitGroup(1);
        api.exitGroup(0);
    }
    var status: i32 = 0;
    assert(api.wait4(@intCast(pid), &status, 0) == pid and status == 0, "suite19: shared flags");
    assert(api.fcntl(fd, posix.F_GETFL, 0) == posix.O_RDWR | posix.O_NONBLOCK, "suite19: flag sharing across fork");
    assert(api.connect(fd, &tcpFixture()) == neg(.EINPROGRESS), "suite19: start TCP");
    assert(waitReady(alias, posix.POLLOUT) == posix.POLLOUT and socketError(alias) == 0, "suite19: finish TCP");
    assert(api.close(fd) == 0, "suite19: retain alias");
    var payload: [3001]u8 = undefined;
    assert(api.read(alias, &payload) == neg(.EAGAIN), "suite19: idle TCP");
    for (&payload, 0..) |*b, i| b.* = @intCast(i % 251);
    var sent: usize = 0;
    while (sent < payload.len) {
        const n = api.write(alias, payload[sent..]);
        if (n == neg(.EAGAIN)) {
            assert(waitReady(alias, posix.POLLOUT) == posix.POLLOUT, "suite19: writable again");
            continue;
        }
        assert(n > 0 and n <= payload.len - sent, "suite19: write progress");
        sent += @intCast(n);
    }
    assert(api.shutdown(alias, posix.SHUT_WR) == 0 and api.write(alias, "x") == neg(.EPIPE), "suite19: deferred FIN");
    var count: usize = 0;
    var buf: [800]u8 = undefined;
    while (true) {
        const mask = waitReady(alias, posix.POLLIN | posix.POLLRDHUP);
        assert(mask & posix.POLLIN != 0, "suite19: read readiness");
        const n = api.read(alias, &buf);
        if (n == 0) {
            assert(mask & (posix.POLLRDHUP | posix.POLLHUP) == posix.POLLRDHUP | posix.POLLHUP, "suite19: stream hangup");
            break;
        }
        assert(n > 0, "suite19: read");
        for (buf[0..@intCast(n)]) |byte| {
            assert(byte == payload[count % payload.len], "suite19: corrupt stream");
            count += 1;
        }
    }
    assert(count == 2 * payload.len and api.close(alias) == 0, "suite19: complete reply");
    waitForCleanup();
}

fn checkMixedPoll(udp: i32) void {
    const api = cater.posix;
    var pipes: [2]i32 = undefined;
    assert(api.pipe2(&pipes, 0) == 0, "suite19: mixed pipe");
    const file: i32 = @intCast(api.open("/etc/motd", posix.O_RDONLY, 0));
    assert(file >= 0, "suite19: mixed file");
    var events: [64]posix.PollFd = @splat(.{});
    events[0] = .{ .fd = file, .events = posix.POLLIN };
    events[1] = .{ .fd = 1, .events = posix.POLLOUT };
    events[2] = .{ .fd = pipes[0], .events = posix.POLLIN };
    events[63] = .{ .fd = udp, .events = posix.POLLIN };
    assert(api.poll(&events, 0) == 3, "suite19: mixed ready count");
    assert(events[0].revents == posix.POLLIN and events[1].revents == posix.POLLOUT and events[2].revents == 0 and events[63].revents == posix.POLLIN, "suite19: mixed results");
    assert(api.close(pipes[0]) == 0 and waitReady(pipes[1], 0) == posix.POLLERR, "suite19: pipe reader gone");
    assert(api.close(pipes[1]) == 0 and api.close(file) == 0, "suite19: mixed cleanup");
}

fn suite19Nonblocking() void {
    const api = cater.posix;
    const neg = posix.negErrno;
    checkAsyncOpen();
    checkAsyncTcp();
    const fd: i32 = @intCast(api.socket(posix.AF_INET, posix.SOCK_DGRAM | posix.SOCK_NONBLOCK, 0));
    var buf: [2]u8 = undefined;
    assert(api.recvfrom(fd, &buf, 0, null) == neg(.EAGAIN) and api.read(fd, &buf) == neg(.EAGAIN), "suite19: idle UDP");
    const peer = tcpFixture();
    var rc = api.sendto(fd, "", posix.MSG_DONTWAIT, &peer);
    if (rc == neg(.EAGAIN)) {
        assert(waitReady(fd, posix.POLLOUT) == posix.POLLOUT, "suite19: UDP ARP");
        rc = api.sendto(fd, "", 0, &peer);
    }
    assert(rc == 0 and waitReady(fd, posix.POLLIN) == posix.POLLIN, "suite19: zero byte packet");
    checkMixedPoll(fd);
    assert(api.recvfrom(fd, &buf, posix.MSG_PEEK, null) == 0 and waitReady(fd, posix.POLLIN) == posix.POLLIN, "suite19: peek readiness");
    assert(api.read(fd, &buf) == 0 and api.recvfrom(fd, &buf, 0, null) == neg(.EAGAIN), "suite19: UDP drained");
    assert(api.close(fd) == 0, "suite19: close UDP");
    waitForCleanup();
    cater.io.writeAll(1, "[UTEST] [PASS 19/40] Nonblocking sockets (connect, SO_ERROR, short writes, EOF and UDP)\n");
}

fn suite20EventServer() void {
    const api = cater.posix;
    const pid = api.fork();
    assert(pid >= 0, "suite20: fork");
    if (pid == 0) {
        const argv = [_:null]?[*:0]const u8{ "echod", "2222", "3", null };
        const envp = [_:null]?[*:0]const u8{ "PATH=/bin", null };
        _ = api.execve("/bin/echod", &argv, &envp);
        api.exitGroup(127);
    }
    waitForListener(0, 8);
    finishClients(startClients("POLL"));
    var status: i32 = 0;
    assert(api.wait4(@intCast(pid), &status, 0) == pid and status == 0, "suite20: server exit");
    waitForCleanup();
    cater.io.writeAll(1, "[UTEST] [PASS 20/40] Event-driven echo (idle peer, binary echo and slot reuse)\n");
}

fn udpFixture() posix.SockAddrIn {
    return posix.SockAddrIn.init(tcpFixture().addressValue(), 53536);
}

fn waitUdp(port: u16, state: native.EndpointState, drops: u16) native.EndpointInfo {
    var rows: [native.endpoint_capacity]native.EndpointInfo = undefined;
    for (0..200) |_| {
        const count = cater.native.netEndpoints(&rows);
        assert(count >= 0, "UDP: snapshot");
        for (rows[0..@intCast(count)]) |row| {
            if (row.local_port == port and row.state == state and row.udp_drops >= drops) return row;
        }
        _ = cater.posix.nanosleep(&.{ .tv_nsec = 10_000_000 });
    }
    showNetstat();
    assert(false, "UDP: missing endpoint or drop");
    unreachable;
}

fn suite21Peers() void {
    const api = cater.posix;
    const neg = posix.negErrno;
    const dns = tcpFixture();
    const echo = udpFixture();
    const fd = openUdp(0);
    var addr: posix.SockAddrIn = undefined;
    var buf: [128]u8 = undefined;
    assert(api.disconnect(fd) == 0 and api.getsockname(fd, &addr) == 0 and addr.sin_port == 0, "suite21: unbound disconnect");
    assert(api.connect(fd, &posix.SockAddrIn.init(0xffffffff, 5555)) == neg(.EINVAL), "suite21: broadcast");
    assert(api.getsockname(fd, &addr) == 0 and addr.sin_port == 0, "suite21: failed connect auto-bound");
    assert(api.connect(fd, &dns) == 0, "suite21: default peer");
    var info: native.NetInfo = .{};
    assert(cater.native.netInfo(&info) == 0 and api.getsockname(fd, &addr) == 0 and addr.addressValue() == info.address, "suite21: source selection");
    const port = addr.portValue();
    assert(port >= 49152, "suite21: automatic port");
    const alias: i32 = @intCast(api.dup(fd));
    assert(alias >= 0 and api.getpeername(alias, &addr) == 0 and addr.sin_port == dns.sin_port and addr.sin_addr == dns.sin_addr, "suite21: peer alias");
    assert(api.connect(alias, &posix.SockAddrIn.init(info.gateway, 0)) == neg(.EINVAL), "suite21: invalid reconnect");
    assert(api.sendto(alias, "foreign", 0, &echo) == 7, "suite21: override");
    const row = waitUdp(port, .udp_connected, 1);
    assert(row.rx_packets == 0 and row.remote_address == info.gateway and row.remote_port == 53535, "suite21: sender filter");
    showNetstat();
    assert(api.recvfrom(fd, &buf, posix.MSG_DONTWAIT, null) == neg(.EAGAIN), "suite21: filtered packet queued");
    assert(api.write(fd, udp_query) == udp_query.len and api.read(alias, &buf) == dns_size, "suite21: default unaffected");
    assert(api.sendto(fd, udp_query, 0, null) == udp_query.len and waitReady(alias, posix.POLLIN) == posix.POLLIN, "suite21: queued before change");
    const pid = api.fork();
    assert(pid >= 0, "suite21: fork");
    if (pid == 0) {
        if (api.connect(alias, &echo) != 0) api.exitGroup(1);
        api.exitGroup(0);
    }
    var status: i32 = 0;
    assert(api.wait4(@intCast(pid), &status, 0) == pid and status == 0, "suite21: peer change");
    assert(api.getpeername(fd, &addr) == 0 and addr.sin_port == echo.sin_port, "suite21: fork peer");
    assert(api.fcntl(alias, posix.F_SETFL, posix.O_NONBLOCK) == 0 and api.read(fd, &buf) == neg(.EAGAIN), "suite21: stale packet");
    assert(api.write(fd, "next") == 4 and waitReady(fd, posix.POLLIN) == posix.POLLIN, "suite21: new peer");
    assert(api.read(alias, &buf) == 4 and mem.eql(u8, buf[0..4], "next"), "suite21: echo");
    assert(api.disconnect(alias) == 0 and api.getpeername(fd, &addr) == neg(.ENOTCONN), "suite21: disconnect");
    assert(api.getsockname(fd, &addr) == 0 and addr.portValue() == port and addr.addressValue() == 0, "suite21: restore wildcard");
    assert(api.write(fd, "x") == neg(.EDESTADDRREQ), "suite21: missing peer");
    assert(api.sendto(fd, "any", 0, &echo) == 3 and waitReady(fd, posix.POLLIN) == posix.POLLIN, "suite21: explicit send");
    assert(api.recvfrom(fd, &buf, 0, &addr) == 3 and addr.sin_port == echo.sin_port, "suite21: unfiltered");
    assert(api.close(alias) == 0 and api.close(fd) == 0, "suite21: cleanup");
    const server = openUdp(0);
    const explicit = posix.SockAddrIn.init(info.address, port);
    assert(api.bind(server, &explicit) == 0 and api.connect(server, &echo) == 0, "suite21: bind before connect");
    assert(api.write(server, "end") == 3 and waitReady(server, posix.POLLIN) == posix.POLLIN, "suite21: queue at shutdown");
    assert(api.shutdown(server, posix.SHUT_WR) == 0 and api.write(server, "x") == neg(.EPIPE), "suite21: closed writer");
    assert(api.shutdown(server, posix.SHUT_RD) == 0 and api.read(server, &buf) == 3 and api.read(server, &buf) == 0, "suite21: drain then EOF");
    assert(waitReady(server, posix.POLLIN | posix.POLLOUT) == posix.POLLIN | posix.POLLHUP, "suite21: shutdown state");
    assert(api.disconnect(server) == 0 and api.getsockname(server, &addr) == 0 and addr.sin_addr == explicit.sin_addr and addr.sin_port == explicit.sin_port, "suite21: preserve explicit bind");
    assert(api.close(server) == 0, "suite21: close explicit socket");
    waitForCleanup();
    cater.io.writeAll(1, "[UTEST] [PASS 21/40] Connected UDP (filter, switch, disconnect, fork and shutdown)\n");
}

fn suite22Messages() void {
    const api = cater.posix;
    const neg = posix.negErrno;
    const peer = udpFixture();
    const fd = openUdp(0);
    var addr: posix.SockAddrIn = undefined;
    const src = [_]posix.IoVec{ posix.IoVec.input("abc"), .{}, posix.IoVec.input("def\x00g") };
    var msg = posix.MsgHdr.init(&src);
    assert(api.sendmsg(fd, &msg, 0) == neg(.EDESTADDRREQ), "suite22: no peer");
    msg.msg_name = @intFromPtr(&peer);
    msg.msg_namelen = @sizeOf(posix.SockAddrIn);
    assert(api.sendmsg(fd, &msg, 0) == 8, "suite22: explicit sendmsg");
    var first: [2]u8 = undefined;
    var last: [8]u8 = undefined;
    var dst = [_]posix.IoVec{ posix.IoVec.output(&first), .{}, .{ .iov_len = 2 } };
    var out = posix.MsgHdr.init(&dst);
    out.msg_name = @intFromPtr(&addr);
    out.msg_namelen = 16;
    assert(api.recvmsg(fd, &out, 0) == neg(.EFAULT), "suite22: fault in final vector");
    dst[2] = posix.IoVec.output(last[0..2]);
    out.msg_name = @intFromPtr(ro_sentinel.ptr);
    assert(api.recvmsg(fd, &out, 0) == neg(.EFAULT), "suite22: source fault");
    out.msg_name = @intFromPtr(&addr);
    out.msg_namelen = 4;
    assert(api.recvmsg(fd, &out, posix.MSG_PEEK | posix.MSG_TRUNC) == 8, "suite22: peek full length");
    assert(out.msg_flags == posix.MSG_TRUNC and out.msg_namelen == 16 and addr.sin_port == peer.sin_port, "suite22: output lengths");
    assert(api.recvmsg(fd, &out, 0) == 4 and out.msg_flags == posix.MSG_TRUNC, "suite22: truncated count");
    assert(mem.eql(u8, &first, "ab") and mem.eql(u8, last[0..2], "cd") and addr.sin_addr == peer.sin_addr, "suite22: vector contents");
    assert(api.recvmsg(fd, &out, posix.MSG_DONTWAIT) == neg(.EAGAIN), "suite22: one message");
    assert(api.connect(fd, &peer) == 0 and api.writev(fd, &src) == 8, "suite22: writev");
    dst[2] = posix.IoVec.output(&last);
    assert(api.readv(fd, &dst) == 8 and mem.eql(u8, last[0..6], "cdef\x00g"), "suite22: atomic readv");
    const bad = [_]posix.IoVec{ src[0], .{ .iov_len = 1 } };
    assert(api.writev(fd, &bad) == neg(.EFAULT), "suite22: no send on source fault");
    const huge = [_]posix.IoVec{ src[0], .{ .iov_len = native.udp_max_payload } };
    assert(api.writev(fd, &huge) == neg(.EMSGSIZE), "suite22: aggregate size limit");
    msg.msg_controllen = 8;
    assert(api.sendmsg(fd, &msg, 0) == neg(.EOPNOTSUPP), "suite22: unsupported ancillary data");
    msg = .{ .msg_iovlen = 65 };
    assert(api.sendmsg(fd, &msg, 0) == neg(.EMSGSIZE), "suite22: vector limit");
    assert(api.syscall3(posix.Sys.readv, @intCast(fd), 0, 65) == neg(.EINVAL), "suite22: readv limit");
    assert(api.syscall3(posix.Sys.recvmsg, @intCast(fd), 0, 0) == neg(.EFAULT), "suite22: header fault");
    msg = .{};
    assert(api.sendmsg(fd, &msg, 0) == 0 and api.recvmsg(fd, &out, 0) == 0 and out.msg_flags == 0, "suite22: empty packet");
    assert(api.write(fd, "") == 0 and api.read(fd, &first) == 0, "suite22: empty write");
    assert(api.close(fd) == 0, "suite22: close");
    waitForCleanup();
    cater.io.writeAll(1, "[UTEST] [PASS 22/40] UDP messages (scatter, gather, faults and truncation)\n");
}

fn suite23UdpService() void {
    const api = cater.posix;
    const pid = api.fork();
    assert(pid >= 0, "suite23: fork");
    if (pid == 0) {
        const argv = [_:null]?[*:0]const u8{ "udpechod", "2223", "3", null };
        const envp = [_:null]?[*:0]const u8{ "PATH=/bin", null };
        _ = api.execve("/bin/udpechod", &argv, &envp);
        api.exitGroup(127);
    }
    _ = waitUdp(2223, .udp_bound, 0);
    finishClients(startClients("UDP-SERVER"));
    var status: i32 = 0;
    assert(api.wait4(@intCast(pid), &status, 0) == pid and status == 0, "suite23: service exit");
    waitForCleanup();
    cater.io.writeAll(1, "[UTEST] [PASS 23/40] UDP echo service (two host peers and binary datagrams)\n");
}

fn suite24Resolver() void {
    const api = cater.posix;
    const gateway = tcpFixture().addressValue();
    const answer = cater.native.lookup("large.test", gateway, 53535) catch |err| {
        cater.io.eprint("suite24: DNS fallback failed ({s})\n", .{@errorName(err)});
        cater.native.debugPoweroff(1);
    };
    assert(answer == 0xc0000211, "suite24: TCP DNS answer");
    waitForCleanup();
    var fds: [2]i32 = undefined;
    assert(api.pipe2(&fds, 0) == 0, "suite24: pipe");
    const pid = api.fork();
    assert(pid >= 0, "suite24: fork");
    if (pid == 0) {
        if (api.dup3(fds[1], 1, 0) != 1) api.exitGroup(2);
        _ = api.close(fds[0]);
        _ = api.close(fds[1]);
        var text: [16]u8 = undefined;
        const ip = cater.ipv4.format(gateway, text[0..15]);
        text[ip.len] = 0;
        const argv = [_:null]?[*:0]const u8{ "udp", text[0..ip.len :0].ptr, "53536", "cater-udp", "2000", null };
        const envp = [_:null]?[*:0]const u8{ "PATH=/bin", null };
        _ = api.execve("/bin/udp", &argv, &envp);
        api.exitGroup(127);
    }
    _ = api.close(fds[1]);
    var a: [5]u8 = undefined;
    var b: [4]u8 = undefined;
    const vec = [_]posix.IoVec{ posix.IoVec.output(&a), posix.IoVec.output(&b) };
    assert(api.readv(fds[0], &vec) == 9 and mem.eql(u8, &a, "cater") and mem.eql(u8, &b, "-udp"), "suite24: UDP command");
    _ = api.close(fds[0]);
    var status: i32 = 0;
    assert(api.wait4(@intCast(pid), &status, 0) == pid and status == 0, "suite24: command exit");
    waitForCleanup();
    cater.io.writeAll(1, "[UTEST] [PASS 24/40] DNS TCP fallback and UDP client\n");
}

fn suite25Batch() void {
    const api = cater.posix;
    const neg = posix.negErrno;
    const fd = openUdp(0);
    assert(api.connect(fd, &udpFixture()) == 0, "suite25: peer");
    const vectors = [_]posix.IoVec{ posix.IoVec.input("one"), .{}, posix.IoVec.input("three") };
    var tx: [3]posix.MMsgHdr = @splat(.{});
    var rx: [3]posix.MMsgHdr = @splat(.{});
    var data: [3][4]u8 = undefined;
    var outputs: [3]posix.IoVec = undefined;
    for (0..3) |i| {
        tx[i].msg_hdr = posix.MsgHdr.init(vectors[i..][0..1]);
        outputs[i] = posix.IoVec.output(&data[i]);
        rx[i].msg_hdr = posix.MsgHdr.init(outputs[i..][0..1]);
    }
    assert(api.sendmmsg(fd, &tx, 0) == 3 and tx[0].msg_len == 3 and tx[1].msg_len == 0 and tx[2].msg_len == 5, "suite25: batch send counts");
    const deadline = posix.Timespec{ .tv_sec = 2 };
    assert(api.recvmmsg(fd, &rx, posix.MSG_TRUNC, &deadline) == 3, "suite25: receive batch");
    assert(rx[0].msg_len == 3 and rx[1].msg_len == 0 and rx[2].msg_len == 5 and rx[2].msg_hdr.msg_flags == posix.MSG_TRUNC, "suite25: receive counts");
    assert(mem.eql(u8, data[0][0..3], "one") and mem.eql(u8, &data[2], "thre"), "suite25: message order");
    assert(api.recvmmsg(fd, &rx, 0, &.{}) == neg(.EAGAIN), "suite25: zero deadline");
    assert(api.recvmmsg(fd, &rx, 0, &.{ .tv_nsec = -1 }) == neg(.EINVAL), "suite25: invalid deadline");
    assert(api.syscall4(posix.Sys.sendmmsg, @intCast(fd), 0, 65, 0) == neg(.EINVAL), "suite25: batch bound");
    assert(api.syscall4(posix.Sys.sendmmsg, @intCast(fd), 0, 1, 0) == neg(.EFAULT), "suite25: invalid array");
    tx[1].msg_hdr.msg_iov = 0;
    tx[1].msg_len = 999;
    assert(api.sendmmsg(fd, &tx, 0) == 1 and tx[1].msg_len == 999, "suite25: partial send");
    assert(api.recvmmsg(fd, &rx, posix.MSG_WAITFORONE, &deadline) == 1, "suite25: first response only");
    assert(api.sendmmsg(fd, tx[0..1], 0) == 1 and api.sendmmsg(fd, tx[2..], 0) == 1, "suite25: prepare partial receive");
    outputs[1].iov_base = 0;
    assert(api.recvmmsg(fd, &rx, 0, &deadline) == 1, "suite25: partial receive");
    outputs[1] = posix.IoVec.output(&data[1]);
    assert(api.recvmmsg(fd, rx[1..2], posix.MSG_DONTWAIT, null) == 1 and mem.eql(u8, &data[1], "thre"), "suite25: failed packet retained");
    assert(api.recvmmsg(fd, &rx, 0, &.{ .tv_nsec = 15_000_000 }) == neg(.EAGAIN), "suite25: batch deadline");
    assert(api.close(fd) == 0, "suite25: close");
    waitForCleanup();
    cater.io.writeAll(1, "[UTEST] [PASS 25/40] UDP batches (partial success, deadlines and retry)\n");
}

fn suite26Transfers() void {
    const api = cater.posix;
    waitForCleanup();
    const gateway = tcpFixture().addressValue();
    var text: [16]u8 = undefined;
    const ip = cater.ipv4.format(gateway, text[0..15]);
    text[ip.len] = 0;
    const host = text[0..ip.len :0].ptr;
    const envp = [_:null]?[*:0]const u8{ "PATH=/bin", null };
    var pipe: [2]i32 = undefined;
    assert(api.pipe2(&pipe, 0) == 0, "suite26: pipe");
    const sender = api.fork();
    assert(sender >= 0, "suite26: fork client");
    if (sender == 0) {
        if (api.dup3(pipe[1], 1, 0) != 1) api.exitGroup(2);
        _ = api.close(pipe[0]);
        _ = api.close(pipe[1]);
        const argv = [_:null]?[*:0]const u8{ "tcp", host, "53535", "/data/check.bin", null };
        _ = api.execve("/bin/tcp", &argv, &envp);
        api.exitGroup(127);
    }
    _ = api.close(pipe[1]);
    var bytes: [1032]u8 = undefined;
    var got: usize = 0;
    while (got < bytes.len) {
        const n = api.read(pipe[0], bytes[got..]);
        assert(n >= 0, "suite26: read echo");
        if (n == 0) break;
        got += @intCast(n);
    }
    _ = api.close(pipe[0]);
    var status: i32 = 0;
    assert(api.wait4(@intCast(sender), &status, 0) == sender and status == 0, "suite26: file transfer");
    assert(got == 1031, "suite26: file size");
    const file: i32 = @intCast(api.open("/data/check.bin", posix.O_RDONLY, 0));
    var expected: [1031]u8 = undefined;
    assert(file >= 0 and api.read(file, &expected) == got and api.close(file) == 0, "suite26: read file");
    assert(mem.eql(u8, &expected, bytes[0..got]), "suite26: file contents");
    waitForCleanup();

    const bench = api.fork();
    assert(bench >= 0, "suite26: fork benchmark");
    if (bench == 0) {
        const argv = [_:null]?[*:0]const u8{ "tcp", "--bench", host, "53535", "65539", "4", null };
        _ = api.execve("/bin/tcp", &argv, &envp);
        api.exitGroup(127);
    }
    assert(api.wait4(@intCast(bench), &status, 0) == bench and status == 0, "suite26: benchmark");
    waitForCleanup();
    var stats: [native.tcp_capacity]native.TcpStats = undefined;
    assert(cater.native.tcpStats(&stats) == 0, "suite26: flow cleanup");
    cater.io.writeAll(1, "[UTEST] [PASS 26/40] TCP transfers (binary file and four concurrent echo streams)\n");
}

fn suite27Wakeups() void {
    const api = cater.posix;
    const udp = openUdp(0);
    assert(api.connect(udp, &udpFixture()) == 0, "suite27: connect");
    var pipe: [2]i32 = undefined;
    var noise: [2]i32 = undefined;
    assert(api.pipe2(&pipe, 0) == 0 and api.pipe2(&noise, 0) == 0, "suite27: pipes");
    const alias: i32 = @intCast(api.dup(pipe[0]));
    const worker = api.fork();
    assert(worker >= 0, "suite27: fork");
    if (worker == 0) {
        _ = api.nanosleep(&.{ .tv_nsec = 30_000_000 });
        if (api.write(noise[1], "x") != 1) api.exitGroup(1);
        api.exitGroup(0);
    }
    var set: [64]posix.PollFd = @splat(.{ .fd = udp, .events = posix.POLLIN });
    set[0].fd = 0;
    set[1].fd = pipe[0];
    set[2].fd = alias;
    var before: native.IoStats = .{};
    var after: native.IoStats = .{};
    assert(api.syscall1(native.Sys.io_stats, 0) == posix.negErrno(.EFAULT), "suite27: bad counters");
    assert(cater.native.ioStats(&before) == 0 and api.poll(&set, 120) == 0, "suite27: quiet deadline");
    assert(cater.native.ioStats(&after) == 0, "suite27: counters");
    cater.io.print("[UTEST] idle 120 ms, 64 fds, scans={d} sleeps={d} signals={d} timeouts={d}\n", .{
        after.scans - before.scans, after.sleeps - before.sleeps, after.notifications - before.notifications, after.timeouts - before.timeouts,
    });
    assert(after.scans == before.scans + 2 and after.sleeps == before.sleeps + 1 and after.timeouts == before.timeouts + 1 and after.notifications == before.notifications, "suite27: unnecessary wake");
    var status: i32 = 0;
    assert(api.wait4(@intCast(worker), &status, 0) == worker and status == 0, "suite27: noise");
    var unrelated: [1]u8 = undefined;
    assert(api.read(noise[0], &unrelated) == 1 and unrelated[0] == 'x', "suite27: unrelated data");
    assert(api.close(noise[0]) == 0 and api.close(noise[1]) == 0, "suite27: noise cleanup");

    const child = api.fork();
    assert(child >= 0, "suite27: fork writer");
    if (child == 0) {
        _ = api.nanosleep(&.{ .tv_nsec = 25_000_000 });
        if (api.write(pipe[1], "w") != 1 or api.close(pipe[1]) != 0) api.exitGroup(1);
        _ = api.nanosleep(&.{ .tv_nsec = 25_000_000 });
        if (api.shutdown(udp, posix.SHUT_RD) != 0) api.exitGroup(2);
        api.exitGroup(0);
    }
    assert(api.close(pipe[1]) == 0, "suite27: release writer");
    assert(api.poll(set[1..3], 2000) == 2 and set[1].revents & posix.POLLIN != 0 and set[2].revents & posix.POLLIN != 0, "suite27: both aliases");
    var buf: [1]u8 = undefined;
    assert(api.read(alias, &buf) == 1 and buf[0] == 'w', "suite27: read alias");
    assert(api.poll(set[1..3], 2000) == 2 and set[1].revents == posix.POLLHUP and set[2].revents == posix.POLLHUP, "suite27: final close");
    assert(api.setReceiveTimeout(udp, 2000000) == 0 and api.recv(udp, &buf, 0) == 0, "suite27: shared shutdown");
    assert(api.wait4(@intCast(child), &status, 0) == child and status == 0, "suite27: worker exit");
    assert(api.close(pipe[0]) == 0 and api.close(alias) == 0 and api.close(udp) == 0, "suite27: cleanup");
    assert(api.poll(set[0..0], 5) == 0, "suite27: cancelled deadlines");
    cater.io.writeAll(1, "[UTEST] [PASS 27/40] Event waits (idle, unrelated traffic, aliases, close and shutdown)\n");
}

fn suite28Streams() void {
    const api = cater.posix;
    const neg = posix.negErrno;
    const fd = openStream();
    const peer = tcpFixture();
    assert(api.connect(fd, &peer) == 0, "suite28: connect");
    const alias: i32 = @intCast(api.dup(fd));
    var buf: [8]u8 = undefined;
    const flags = api.fcntl(fd, posix.F_GETFL, 0);
    assert(api.recv(alias, &buf, posix.MSG_DONTWAIT) == neg(.EAGAIN) and api.fcntl(fd, posix.F_GETFL, 0) == flags, "suite28: per-call flags");
    const src = [_]posix.IoVec{ posix.IoVec.input("N"), .{}, posix.IoVec.input("EXT") };
    var msg = posix.MsgHdr.init(&src);
    msg.msg_controllen = 1;
    assert(api.sendmsg(alias, &msg, 0) == neg(.EOPNOTSUPP), "suite28: controls");
    msg.msg_controllen = 0;
    assert(api.sendto(fd, "!", 0, &peer) == neg(.EISCONN), "suite28: destination");
    assert(api.sendmsg(fd, &msg, posix.MSG_NOSIGNAL) == 4, "suite28: gather");
    assert(waitReady(fd, posix.POLLRDHUP) & posix.POLLRDHUP != 0, "suite28: peer EOF");
    var dst = [_]posix.IoVec{ posix.IoVec.output(buf[0..2]), .{}, .{ .iov_len = 2 } };
    var out = posix.MsgHdr.init(&dst);
    assert(api.recvmsg(fd, &out, 0) == neg(.EFAULT), "suite28: faulting vector");
    assert(api.syscall6(posix.Sys.recvfrom, @intCast(fd), @intFromPtr(&buf), 4, 0, @intFromPtr(&peer), @intFromPtr(ro_sentinel.ptr)) == neg(.EFAULT), "suite28: metadata fault");
    dst[2] = posix.IoVec.output(buf[2..]);
    out.msg_namelen = 16;
    out.msg_controllen = 64;
    out.msg_flags = 0xffff;
    assert(api.recvmsg(alias, &out, posix.MSG_PEEK) == 4 and mem.eql(u8, buf[0..4], "done"), "suite28: peek");
    assert(out.msg_namelen == 0 and out.msg_controllen == 0 and out.msg_flags == 0, "suite28: stream fields");
    assert(api.recv(fd, buf[0..1], posix.MSG_PEEK) == 1 and buf[0] == 'd', "suite28: repeated peek");
    assert(api.readv(alias, &dst) == 4 and mem.eql(u8, buf[0..4], "done"), "suite28: shared prefix");
    assert(api.recvmsg(fd, &out, 0) == 0 and api.shutdown(fd, posix.SHUT_WR) == 0, "suite28: EOF");
    assert(api.send(alias, "!", posix.MSG_NOSIGNAL) == neg(.EPIPE), "suite28: broken pipe");
    assert(api.close(fd) == 0 and api.close(alias) == 0, "suite28: aliases");

    const echo = openStream();
    assert(api.connect(echo, &peer) == 0, "suite28: batch connect");
    var outputs = [_]posix.IoVec{ posix.IoVec.output(buf[0..2]), posix.IoVec.output(buf[2..4]) };
    var rx = [_]posix.MMsgHdr{ .{ .msg_hdr = posix.MsgHdr.init(outputs[0..1]) }, .{ .msg_hdr = posix.MsgHdr.init(outputs[1..]) } };
    assert(api.recvmmsg(echo, &rx, 0, &.{ .tv_nsec = 20_000_000 }) == neg(.EAGAIN), "suite28: receive deadline");
    const input = [_]posix.IoVec{ posix.IoVec.input("CT"), posix.IoVec.input("CP") };
    var tx = [_]posix.MMsgHdr{ .{ .msg_hdr = posix.MsgHdr.init(input[0..1]) }, .{ .msg_hdr = posix.MsgHdr.init(input[1..]) } };
    assert(api.sendmmsg(echo, &tx, 0) == 2 and tx[0].msg_len == 2 and tx[1].msg_len == 2, "suite28: batch send");
    assert(api.recvmmsg(echo, &rx, 0, &.{ .tv_sec = 3 }) == 2 and rx[0].msg_len == 2 and rx[1].msg_len == 2 and mem.eql(u8, buf[0..4], "CTCP"), "suite28: batch echo");
    var block: [4101]u8 = undefined;
    for (&block, 0..) |*byte, i| byte.* = @truncate(i * 37);
    const large = [_]posix.IoVec{posix.IoVec.input(&block)};
    tx[0].msg_hdr = posix.MsgHdr.init(&large);
    tx[1].msg_len = 999;
    assert(api.sendmmsg(echo, &tx, 0) == 1 and tx[0].msg_len > 0 and tx[0].msg_len < block.len and tx[1].msg_len == 999, "suite28: short send stops batch");
    assert(api.shutdown(echo, posix.SHUT_WR) == 0, "suite28: half close");
    var chunk: [512]u8 = undefined;
    var total: usize = 0;
    while (true) {
        const n = api.recv(echo, &chunk, 0);
        assert(n >= 0, "suite28: echo");
        if (n == 0) break;
        const end = total + @as(usize, @intCast(n));
        assert(end <= tx[0].msg_len and mem.eql(u8, block[total..end], chunk[0..@intCast(n)]), "suite28: no skipped bytes");
        total = end;
    }
    assert(total == tx[0].msg_len and api.recvmmsg(echo, &rx, posix.MSG_WAITFORONE, null) == 1 and rx[0].msg_len == 0, "suite28: single EOF");
    assert(api.close(echo) == 0, "suite28: close");
    waitForCleanup();
    cater.io.writeAll(1, "[UTEST] [PASS 28/40] Stream messages (peek, gather, faults, batches, short sends and EOF)\n");
}

fn suite29Mixed() void {
    const api = cater.posix;
    var pipe: [2]i32 = undefined;
    assert(api.pipe2(&pipe, posix.O_CLOEXEC) == 0, "suite29: control pipe");
    const pid = api.fork();
    assert(pid >= 0, "suite29: fork");
    if (pid == 0) {
        if (api.dup3(pipe[0], 0, 0) != 0) api.exitGroup(126);
        const argv = [_:null]?[*:0]const u8{ "muxd", null };
        const envp = [_:null]?[*:0]const u8{ "PATH=/bin", null };
        _ = api.execve("/bin/muxd", &argv, &envp);
        api.exitGroup(127);
    }
    assert(api.close(pipe[0]) == 0, "suite29: release reader");
    waitForListener(0, 8);
    _ = waitUdp(2223, .udp_bound, 0);
    finishClients(startClients("MUX"));
    assert(api.write(pipe[1], "q") == 1 and api.close(pipe[1]) == 0, "suite29: drain");
    var status: i32 = 0;
    assert(api.wait4(@intCast(pid), &status, 0) == pid and status == 0, "suite29: service exit");
    waitForCleanup();
    cater.io.writeAll(1, "[UTEST] [PASS 29/40] Mixed echo (slow reader, TCP, UDP and pipe control)\n");
}

const archive = "/data/Release folder";
const moved_path = archive ++ "/Release notes.txt";
const mapped_path = archive ++ "/Mapped file.bin";

fn suite30Moves() void {
    const api = cater.posix;
    const neg = posix.negErrno;
    const cwd = posix.AT_FDCWD;
    const src = "/data/source.tmp";
    var st: posix.Stat = .{};
    const first = api.stat(archive, &st) == neg(.ENOENT);
    if (first) {
        assert(api.mkdir("/data/staging", 0o755) == 0, "suite30: staging");
        assert(api.mkdir("/data/staging/sub", 0o755) == 0, "suite30: nested directory");
        assert(api.rename("/data/staging", "/data/staging/sub/invalid") == neg(.EINVAL), "suite30: cycle");
        assert(api.rename("/data/staging/sub", archive) == 0, "suite30: move directory");
        assert(api.unlink("/data/staging", posix.AT_REMOVEDIR) == 0, "suite30: old parent");
        const fd: i32 = @intCast(api.open(src, posix.O_CREAT | posix.O_RDWR, 0o644));
        const target: i32 = @intCast(api.open(moved_path, posix.O_CREAT | posix.O_RDWR, 0o644));
        assert(fd >= 0 and target >= 0 and api.write(fd, "moved") == 5 and api.write(target, "old") == 3, "suite30: files");
        assert(api.renameat2(cwd, src, cwd, moved_path, posix.RENAME_NOREPLACE) == neg(.EEXIST), "suite30: no replace");
        assert(api.rename(src, moved_path) == neg(.EBUSY) and api.close(target) == 0, "suite30: busy target");
        assert(api.rename(src, "/tmp/bad") == neg(.EXDEV), "suite30: cross mount");
        assert(api.renameat2(cwd, src, cwd, moved_path, 2) == neg(.EINVAL), "suite30: flags");
        assert(api.renameat2(63, "source.tmp", cwd, moved_path, 0) == neg(.EBADF), "suite30: directory base");
        assert(api.rename("/data", archive) == neg(.EBUSY), "suite30: mount root");
        assert(api.rename(src, "/data/.") == neg(.EINVAL), "suite30: dot");
        assert(api.rename(src, moved_path) == 0, "suite30: replace");
        assert(api.stat(src, &st) == neg(.ENOENT) and api.stat(moved_path, &st) == 0, "suite30: publication");
        const ino = st.st_ino;
        assert(api.fstat(fd, &st) == 0 and st.st_ino == ino, "suite30: source identity");
        assert(api.write(fd, "!") == 1 and api.fdatasync(fd) == 0 and api.close(fd) == 0, "suite30: live write");
        const dir: i32 = @intCast(api.open(archive, posix.O_RDONLY | posix.O_DIRECTORY, 0));
        assert(dir >= 0 and api.fsync(dir) == 0 and api.close(dir) == 0, "suite30: directory sync");
    }
    var buf: [16]u8 = undefined;
    const fd: i32 = @intCast(api.open(moved_path, posix.O_RDONLY, 0));
    assert(fd >= 0 and api.read(fd, &buf) == 6 and mem.eql(u8, buf[0..6], "moved!"), "suite30: verify contents");
    assert(api.close(fd) == 0 and api.fsync(fd) == neg(.EBADF) and api.fsync(1) == neg(.EINVAL), "suite30: sync errors");
    assert(api.stat(src, &st) == neg(.ENOENT), "suite30: old name");
    cater.io.writeAll(1, if (first) "[UTEST] [PASS 30/40] FAT32 moves saved\n" else "[UTEST] [PASS 30/40] FAT32 moves restored\n");
}

fn suite31Mappings() void {
    const api = cater.posix;
    const neg = posix.negErrno;
    const page = 4096;
    const length = 2 * page + 5;
    const rw = posix.PROT_READ | posix.PROT_WRITE;
    const original = "/data/map.tmp";
    const existing = api.open(mapped_path, posix.O_RDONLY, 0);
    const first = existing == neg(.ENOENT);
    if (first) {
        const fd: i32 = @intCast(api.open(original, posix.O_RDWR | posix.O_CREAT, 0o644));
        assert(fd >= 0 and api.lseek(fd, length - 1, posix.SEEK_SET) == length - 1 and api.write(fd, "!") == 1, "suite31: grow file");
        const wo: i32 = @intCast(api.open(original, posix.O_WRONLY, 0));
        assert(api.mmap(0, page, rw, posix.MAP_PRIVATE, wo, 0) == neg(.EACCES) and cater.native.fileAsVmo(wo) == neg(.EACCES), "suite31: write-only descriptor");
        assert(api.close(wo) == 0, "suite31: close writer");
        const ro: i32 = @intCast(api.open(original, posix.O_RDONLY, 0));
        assert(api.mmap(0, page, rw, posix.MAP_SHARED, ro, 0) == neg(.EACCES), "suite31: access");
        assert(api.mmap(0, page, rw, posix.MAP_PRIVATE, fd, 1) == neg(.EINVAL), "suite31: unaligned offset");
        assert(api.mmap(0, page, rw, posix.MAP_SHARED, fd, 1 << 32) == neg(.EINVAL), "suite31: offset overflow");
        const rc = api.mmap(0, length, rw, posix.MAP_SHARED, fd, 0);
        assert(rc > 0, "suite31: shared");
        const base: u64 = @intCast(rc);
        const view: [*]volatile u8 = @ptrFromInt(base);
        const second = api.mmap(0, page, posix.PROT_READ, posix.MAP_SHARED, ro, page);
        assert(second > 0, "suite31: second mapping");
        const alias: [*]const volatile u8 = @ptrFromInt(@as(u64, @intCast(second)));
        view[0] = 'A';
        view[page] = 'B';
        view[length] = 'X';
        assert(alias[0] == 'B' and view[length - 1] == '!', "suite31: page alias");
        assert(api.rename(original, mapped_path) == 0, "suite31: rename mapped");
        assert(api.write(fd, "x") == 1 and view[length] == 'x', "suite31: grow through descriptor");
        assert(api.ftruncate(fd, length) == 0 and view[length] == 0, "suite31: clear truncated tail");
        assert(api.lseek(fd, 1, posix.SEEK_SET) == 1 and api.write(fd, "D") == 1 and view[1] == 'D', "suite31: descriptor writes");
        var bytes: [2]u8 = undefined;
        assert(api.read(ro, &bytes) == 2 and mem.eql(u8, &bytes, "AD"), "suite31: descriptor reads");
        const snapshot = api.mmap(0, page, rw, posix.MAP_PRIVATE, ro, page);
        assert(snapshot > 0, "suite31: private");
        const private: [*]volatile u8 = @ptrFromInt(@as(u64, @intCast(snapshot)));
        assert(private[0] == 'B', "suite31: private snapshot");
        private[0] = 'Z';
        assert(api.msync(@intCast(snapshot), page, posix.MS_SYNC) == 0 and alias[0] == 'B', "suite31: private isolation");
        assert(api.munmap(@intCast(snapshot), page) == 0, "suite31: drop private");
        const vmo = cater.native.fileAsVmo(ro);
        assert(vmo > 0 and cater.native.vmoRead(@intCast(vmo), 0, &bytes) == 2 and mem.eql(u8, &bytes, "AD"), "suite31: VMO export");
        assert(cater.native.handleClose(@intCast(vmo)) == 0, "suite31: release snapshot");
        assert(api.fsync(fd) == 0 and api.close(ro) == 0 and api.close(fd) == 0, "suite31: close before unmap");
        assert(api.unlink(mapped_path, 0) == neg(.EBUSY), "suite31: mapping pins file");
        assert(api.msync(base + 1, page, posix.MS_SYNC) == neg(.EINVAL) and api.msync(base, page, 0) == neg(.EINVAL), "suite31: invalid sync");
        assert(api.mmap(base, page, rw, posix.MAP_FIXED | posix.MAP_ANONYMOUS | posix.MAP_PRIVATE, -1, 0) == neg(.EBUSY), "suite31: fixed overlap");
        const pid = api.fork();
        assert(pid >= 0, "suite31: fork");
        if (pid == 0) {
            view[page + 1] = 'F';
            api.exitGroup(0);
        }
        var status: i32 = 0;
        assert(api.wait4(@intCast(pid), &status, 0) == pid and status == 0 and alias[1] == 'F', "suite31: fork sharing");
        assert(api.munmap(@intCast(second), page) == 0, "suite31: release second map");
        assert(api.munmap(base + page, page) == 0, "suite31: split");
        assert(api.msync(base, length, posix.MS_SYNC) == neg(.ENOMEM), "suite31: unmapped hole");
        view[2 * page] = 'C';
        assert(api.msync(base + 2 * page, 5, posix.MS_SYNC) == 0, "suite31: offset after split");
        view[2] = 'U';
        assert(api.munmap(base, length) == 0, "suite31: flush on unmap");
    }
    const fd: i32 = @intCast(if (first) api.open(mapped_path, posix.O_RDONLY, 0) else existing);
    var st: posix.Stat = .{};
    assert(fd >= 0 and api.fstat(fd, &st) == 0 and st.st_size == length, "suite31: no tail growth");
    var buf: [length]u8 = undefined;
    var done: usize = 0;
    while (done < buf.len) {
        const n = api.read(fd, buf[done..]);
        assert(n > 0, "suite31: reopen");
        done += @intCast(n);
    }
    assert(api.read(fd, &buf) == 0 and api.close(fd) == 0, "suite31: end of file");
    assert(mem.eql(u8, buf[0..3], "ADU") and mem.eql(u8, buf[page..][0..2], "BF") and buf[2 * page] == 'C' and buf[length - 1] == '!', "suite31: persistent offsets");
    assert(mem.allEqual(u8, buf[3..page], 0) and mem.allEqual(u8, buf[page + 2 .. 2 * page], 0), "suite31: sparse zeros");
    if (!first) {
        assert(api.unlink(mapped_path, 0) == 0 and api.unlink(moved_path, 0) == 0, "suite31: remove");
        assert(api.unlink(archive, posix.AT_REMOVEDIR) == 0, "suite31: mapping cleanup");
    }
    cater.io.writeAll(1, if (first) "[UTEST] [PASS 31/40] File mappings saved\n" else "[UTEST] [PASS 31/40] File mappings restored\n");
}

// Directory references must survive a move made by another process.
fn checkBases(comptime root: [:0]const u8) void {
    const api = cater.posix;
    const neg = posix.negErrno;
    const directory = posix.O_RDONLY | posix.O_DIRECTORY;
    const remove = posix.AT_REMOVEDIR;
    const name = "a long name.bin";
    const base: i32 = @intCast(api.openat(-42, root.ptr, directory, 0));
    assert(base >= 0 and api.mkdirat(base, "left/", 0o755) == 0 and api.mkdirat(base, "right", 0o755) == 0, "suite32: absolute path and mkdirat");
    const left: i32 = @intCast(api.openat(base, "./left", directory, 0));
    const right: i32 = @intCast(api.openat(left, "../right", directory, 0));
    assert(left >= 0 and right >= 0 and api.mkdirat(left, "child", 0o755) == 0, "suite32: bases");
    const child: i32 = @intCast(api.openat(left, "child", directory, 0));
    assert(child >= 0 and api.fchdir(child) == 0, "suite32: fchdir");
    const create = posix.O_RDWR | posix.O_CREAT | posix.O_EXCL;
    const fd: i32 = @intCast(api.openat(child, name, create, 0o644));
    assert(fd >= 0 and api.write(fd, "abc") == 3, "suite32: exclusive create");
    assert(api.openat(child, name, create | posix.O_TRUNC, 0o644) == neg(.EEXIST), "suite32: exclusive collision");
    var st: posix.Stat = undefined;
    assert(api.fstatat(fd, "", &st, posix.AT_EMPTY_PATH) == 0 and st.st_size == 3, "suite32: empty path");
    const ino = st.st_ino;
    assert(api.fstatat(child, "", &st, 0) == neg(.ENOENT) and api.fstatat(child, name, &st, 1) == neg(.EINVAL), "suite32: stat flags");
    assert(api.fchdir(fd) == neg(.ENOTDIR) and api.openat(fd, ".", directory, 0) == neg(.ENOTDIR), "suite32: regular base");
    assert(api.mkdirat(-42, "bad", 0) == neg(.EBADF) and api.fchdir(-42) == neg(.EBADF), "suite32: bad base");
    assert(api.stat("missing/../" ++ name, &st) == neg(.ENOENT) and api.stat(name ++ "/..", &st) == neg(.ENOTDIR), "suite32: real component walk");
    assert(api.unlinkat(child, name ++ "/", 0) == neg(.ENOTDIR) and api.unlinkat(child, name, 1) == neg(.EINVAL), "suite32: unlink flags");
    assert(api.fstatat(base, "../etc/motd", &st, posix.AT_SYMLINK_NOFOLLOW) == 0, "suite32: ascend from mount");
    assert(api.unlinkat(base, "../tmp", remove) == neg(.EBUSY) and api.mkdirat(child, "..", 0) == neg(.EINVAL), "suite32: protected components");

    // Failed delivery cannot consume records, even through a duplicate.
    var buf: [256]u8 = undefined;
    const copy: i32 = @intCast(api.dup(child));
    assert(copy >= 0 and api.getdents64(copy, buf[0..24]) == neg(.EINVAL), "suite32: short buffer");
    assert(api.syscall3(posix.Sys.getdents64, @intCast(child), 0, buf.len) == neg(.EFAULT), "suite32: failed usercopy");
    const n = api.getdents64(copy, &buf);
    assert(n > 0 and api.getdents64(child, &buf) == 0 and api.lseek(child, 0, posix.SEEK_CUR) == 1, "suite32: shared cursor");
    assert(api.lseek(copy, 0, posix.SEEK_SET) == 0 and api.getdents64(child, &buf) == n, "suite32: rewind directory");
    assert(api.close(copy) == 0, "suite32: close duplicate");

    // Descriptor exhaustion must fail before any destructive open side effect.
    var occupied: [64]i32 = undefined;
    var used: usize = 0;
    while (used < occupied.len) {
        const dup = api.dup(fd);
        if (dup < 0) break;
        occupied[used] = @intCast(dup);
        used += 1;
    }
    assert(api.openat(child, name, posix.O_WRONLY | posix.O_TRUNC, 0) == neg(.EMFILE), "suite32: table full");
    for (occupied[0..used]) |extra| _ = api.close(extra);
    assert(api.fstat(fd, &st) == 0 and st.st_size == 3 and api.close(fd) == 0, "suite32: no truncation");

    const pid = api.fork();
    assert(pid >= 0, "suite32: fork");
    if (pid == 0) {
        if (api.stat(name, &st) != 0 or st.st_ino != ino) api.exitGroup(1);
        if (api.renameat2(base, "left", right, "moved", posix.RENAME_NOREPLACE) != 0) api.exitGroup(2);
        if (api.fchdir(base) != 0) api.exitGroup(3);
        api.exitGroup(0);
    }
    var status: i32 = -1;
    assert(api.wait4(@intCast(pid), &status, 0) == pid and status == 0, "suite32: child move");
    const moved = root ++ "/right/moved/child";
    assert(api.getcwd(buf[0..2]) == neg(.ERANGE) and api.getcwd(&buf) == moved.len + 1 and mem.eql(u8, buf[0..moved.len], moved), "suite32: cwd follows ancestor");
    assert(api.stat(name, &st) == 0 and st.st_ino == ino and api.fstatat(left, "child/" ++ name, &st, 0) == 0 and st.st_ino == ino, "suite32: retained paths");
    assert(api.renameat2(child, name, right, "saved", 0) == 0 and api.unlinkat(right, "saved", 0) == 0, "suite32: two bases");
    assert(api.close(child) == 0 and api.unlinkat(left, "child", remove) == neg(.EBUSY), "suite32: cwd pins directory");
    assert(api.chdir("../../..") == 0 and api.getcwd(&buf) == root.len + 1 and mem.eql(u8, buf[0..root.len], root), "suite32: updated parent chain");
    assert(api.unlinkat(left, "child", remove) == 0 and api.close(left) == 0 and api.unlinkat(right, "moved", remove) == 0, "suite32: remove moved");
    assert(api.close(right) == 0 and api.unlinkat(base, "right", remove) == 0 and api.close(base) == 0 and api.chdir("..") == 0, "suite32: release bases");
}

fn suite32Directories() void {
    checkBases("/tmp");
    checkBases("/data");
    const api = cater.posix;
    var st: posix.Stat = undefined;
    assert(api.stat("/dev/../bin/../etc/motd", &st) == 0, "suite32: device and initrd parents");
    // Build a path longer than one syscall argument without ever flattening it.
    const part = "long-name-long-name-long-name-long-name-long-name-long-name-long-name-long-name-long-name-";
    assert(api.chdir("/tmp") == 0, "suite32: long root");
    for (0..3) |_| assert(api.mkdir(part, 0o755) == 0 and api.chdir(part) == 0, "suite32: long path");
    var buf: [512]u8 = undefined;
    const long_path = "/tmp/" ++ part ++ "/" ++ part ++ "/" ++ part;
    assert(api.getcwd(buf[0..256]) == posix.negErrno(.ERANGE) and api.getcwd(&buf) == long_path.len + 1, "suite32: long cwd length");
    assert(mem.eql(u8, buf[0..long_path.len], long_path) and api.mkdir("leaf", 0o755) == 0, "suite32: long cwd remains usable");
    assert(api.unlink("leaf", posix.AT_REMOVEDIR) == 0, "suite32: leaf cleanup");
    for (0..3) |_| assert(api.chdir("..") == 0 and api.unlink(part, posix.AT_REMOVEDIR) == 0, "suite32: long cleanup");
    assert(api.chdir("/") == 0, "suite32: restore cwd");
    cater.io.writeAll(1, "[UTEST] [PASS 32/40] Directory descriptors and moved working directories\n");
}

// Capture both output streams from the actual installed command.
fn tool(argv: [:null]const ?[*:0]const u8, code: u8, expected: []const u8) void {
    captureTool(argv, null, code, expected, false);
}

fn captureTool(argv: [:null]const ?[*:0]const u8, input: ?[]const u8, code: u8, expected: []const u8, exact: bool) void {
    const api = cater.posix;
    var fds: [2]i32 = undefined;
    assert(api.pipe2(&fds, 0) == 0, "tool: pipe");
    var source: [2]i32 = undefined;
    if (input) |data| {
        assert(data.len <= 1024 and api.pipe2(&source, 0) == 0, "tool: input pipe");
        assert(api.write(source[1], data) == data.len and api.close(source[1]) == 0, "tool: input");
    }
    const pid = api.fork();
    assert(pid >= 0, "tool: fork");
    if (pid == 0) {
        _ = api.close(fds[0]);
        if (api.dup3(fds[1], 1, 0) != 1 or api.dup3(fds[1], 2, 0) != 2) api.exitGroup(126);
        _ = api.close(fds[1]);
        if (input != null) {
            if (api.dup3(source[0], 0, 0) != 0) api.exitGroup(126);
            _ = api.close(source[0]);
        }
        const envp = [_:null]?[*:0]const u8{"PATH=/bin"};
        _ = api.execve(argv[0].?, argv.ptr, &envp);
        api.exitGroup(127);
    }
    _ = api.close(fds[1]);
    if (input != null) _ = api.close(source[0]);
    var buf: [1024]u8 = undefined;
    var total: usize = 0;
    while (true) {
        assert(total < buf.len, "tool: too much output");
        const n = api.read(fds[0], buf[total..]);
        assert(n >= 0, "tool: capture");
        if (n == 0) break;
        total += @intCast(n);
    }
    _ = api.close(fds[0]);
    var status: i32 = -1;
    assert(api.wait4(@intCast(pid), &status, 0) == pid, "tool: wait");
    const matches = if (exact or expected.len == 0) mem.eql(u8, buf[0..total], expected) else mem.indexOf(u8, buf[0..total], expected) != null;
    if (!matches or status != @as(i32, code) << 8) {
        cater.io.eprint("tool {s} {s} status={d} output={s}\n", .{ mem.span(argv[0].?), if (argv.len > 1) mem.span(argv[1].?) else "", status, buf[0..total] });
        assert(false, "tool: tool result");
    }
}

fn suite33Tools() void {
    const api = cater.posix;
    const src = "/tmp/input";
    const dest = "/data/saved tree";
    const name = "long \xc3\xa9 sample.bin";
    const original = src ++ "/sub/" ++ name;
    const saved = dest ++ "/sub/" ++ name;
    const create = posix.O_CREAT | posix.O_EXCL | posix.O_WRONLY;
    var st: posix.Stat = undefined;
    const first = api.stat(dest, &st) == posix.negErrno(.ENOENT);
    assert(api.mkdir(src, 0o755) == 0 and api.mkdir(src ++ "/sub", 0o755) == 0, "suite33: tree");
    var data: [8209]u8 = undefined;
    for (&data, 0..) |*byte, i| byte.* = @truncate(i * 17);
    const input: i32 = @intCast(api.open(original, create, 0o644));
    assert(input >= 0 and api.write(input, &data) == data.len and api.close(input) == 0, "suite33: binary source");
    const empty: i32 = @intCast(api.open(src ++ "/empty", create, 0o644));
    assert(empty >= 0 and api.close(empty) == 0, "suite33: empty file");
    if (first) {
        tool(&.{ "/bin/cp", "-r", src, dest }, 0, "");
        tool(&.{ "/bin/cp", "-r", src, src ++ "/sub/../bad" }, 1, "CopyIntoSelf");
        tool(&.{ "/bin/cp", "-n", src ++ "/empty", saved }, 1, "AlreadyExists");
        tool(&.{ "/bin/cp", saved, dest ++ "/SUB/" ++ name }, 1, "SameFile");
        // A busy replacement fails after staging. The target and parent survive intact.
        const held: i32 = @intCast(api.open(saved, posix.O_RDONLY, 0));
        assert(held >= 0, "suite33: open target");
        tool(&.{ "/bin/cp", src ++ "/empty", saved }, 1, "TargetBusy");
        assert(api.close(held) == 0, "suite33: close target");
    }
    tool(&.{ "/bin/cmp", original, saved }, 0, "");
    tool(&.{ "/bin/cmp", src ++ "/empty", dest ++ "/empty" }, 0, "");
    tool(&.{ "/bin/find", dest, "-name", name }, 0, saved ++ "\n");
    tool(&.{ "/bin/cp", saved, "/tmp" }, 0, "");
    const copy = "/tmp/" ++ name;
    const fd: i32 = @intCast(api.open(copy, posix.O_WRONLY, 0));
    assert(fd >= 0 and api.lseek(fd, 8192, posix.SEEK_SET) == 8192 and api.write(fd, "!") == 1 and api.close(fd) == 0, "suite33: change third block");
    tool(&.{ "/bin/cmp", saved, copy }, 1, "differ: byte 8193");
    tool(&.{ "/bin/cp", src ++ "/empty", copy }, 0, "");
    tool(&.{ "/bin/cmp", copy, saved }, 1, "EOF on");
    tool(&.{ "/bin/cmp", src, saved }, 2, "NotRegular");
    assert(api.unlink(copy, 0) == 0, "suite33: remove copy");
    inline for (.{ src, dest }) |path| {
        if (!first or mem.eql(u8, path, src)) {
            assert(api.unlink(path ++ "/sub/" ++ name, 0) == 0 and api.unlink(path ++ "/empty", 0) == 0, "suite33: remove files");
            assert(api.unlink(path ++ "/sub", posix.AT_REMOVEDIR) == 0 and api.unlink(path, posix.AT_REMOVEDIR) == 0, "suite33: no temporary entries");
        }
    }
    cater.io.writeAll(1, if (first) "[UTEST] [PASS 33/40] File tools saved\n" else "[UTEST] [PASS 33/40] File tools restored and cleaned\n");
}

// The parent keeps both translations installed while a child shortens the
// file. Neither address may continue to expose a retired cache frame.
fn suite34Resizing() void {
    const api = cater.posix;
    const neg = posix.negErrno;
    const path = "/data/resize.bin";
    const page = 4096;
    const rw = posix.PROT_READ | posix.PROT_WRITE;
    const fd: i32 = @intCast(api.open(path, posix.O_CREAT | posix.O_EXCL | posix.O_RDWR, 0o644));
    const ro: i32 = @intCast(api.open(path, posix.O_RDONLY, 0));
    assert(fd >= 0 and ro >= 0, "suite34: descriptors");
    assert(api.ftruncate(-1, 5) == neg(.EBADF) and api.ftruncate(ro, 5) == neg(.EINVAL), "suite34: bad descriptor");
    assert(api.ftruncate(fd, -1) == neg(.EINVAL) and api.truncate(path, 1 << 32) == neg(.EFBIG), "suite34: length bounds");
    assert(api.truncate("/etc/motd", 0) == neg(.EROFS) and api.truncate("/tmp", 0) == neg(.EISDIR), "suite34: target kinds");

    // Reserving one GiB on an empty file must not allocate one GiB of RAM.
    const span = 1 << 30;
    const mapped = api.mmap(0, span, rw, posix.MAP_SHARED, fd, 0);
    const alias_map = api.mmap(0, page, posix.PROT_READ, posix.MAP_SHARED, ro, 2 * page);
    assert(mapped > 0 and alias_map > 0, "suite34: empty shared reservations");
    const base: u64 = @intCast(mapped);
    const alias_base: u64 = @intCast(alias_map);
    const bytes: [*]volatile u8 = @ptrFromInt(base);
    const alias: *const volatile u8 = @ptrFromInt(alias_base);
    var status: [4]u8 = undefined;
    assert(api.mincore(base, 4 * page, &status) == 0 and mem.allEqual(u8, &status, 0), "suite34: lazy start");
    assert(api.mincore(base + 1, page, &status) == neg(.EINVAL) and api.mincore(base, span, &status) == neg(.EINVAL), "suite34: mincore arguments");
    assert(api.syscall3(posix.Sys.mincore, base, page, 0) == neg(.EFAULT), "suite34: bad vector");
    const sink: i32 = @intCast(api.open("/dev/null", posix.O_WRONLY, 0));
    assert(sink >= 0 and api.writeRaw(sink, base, 1) == neg(.EFAULT), "suite34: usercopy past EOF");
    assert(api.lseek(fd, 37, posix.SEEK_SET) == 37 and api.ftruncate(fd, 2 * page + 3) == 0 and api.lseek(fd, 0, posix.SEEK_CUR) == 37, "suite34: grow keeps position");
    assert(api.writeRaw(sink, base + 2 * page, 1) == 1, "suite34: load via usercopy");
    assert(api.mincore(base, 4 * page, &status) == 0 and mem.eql(u8, &status, &.{ 0, 0, 1, 0 }), "suite34: selective residency");
    const motd: i32 = @intCast(api.open("/etc/motd", posix.O_RDONLY, 0));
    assert(motd >= 0 and api.readRaw(motd, base, 1) == 1 and api.close(motd) == 0 and bytes[0] == 'W', "suite34: store via usercopy");
    bytes[page] = 'P';
    bytes[page + 2] = 'X';
    bytes[2 * page] = 'A';
    bytes[2 * page + 8] = 'X';
    assert(alias.* == 'A', "suite34: shared alias");
    assert(api.ftruncate(fd, 0xffff_ffff) == neg(.ENOSPC) and bytes[2 * page] == 'A', "suite34: no-space retry");
    var st: posix.Stat = undefined;
    assert(api.fstat(fd, &st) == 0 and st.st_size == 2 * page + 3, "suite34: unchanged size");
    const appender: i32 = @intCast(api.open(path, posix.O_APPEND | posix.O_WRONLY, 0));
    assert(appender >= 0 and api.write(appender, "abcdef") == 6 and api.close(appender) == 0, "suite34: append through EOF");
    assert(bytes[2 * page + 8] == 'f' and alias.* == 'A', "suite34: append beats padding");
    const child = api.fork();
    assert(child >= 0, "suite34: fork");
    if (child == 0) {
        if (alias.* != 'A' or bytes[page] != 'P') api.exitGroup(1);
        bytes[1] = 'C';
        if (api.truncate(path, page + 2) != 0) api.exitGroup(2);
        api.exitGroup(0);
    }
    var result: i32 = -1;
    assert(api.wait4(@intCast(child), &result, 0) == child and result == 0 and bytes[1] == 'C', "suite34: fork shrink");
    assert(api.mincore(base, 4 * page, &status) == 0 and mem.eql(u8, &status, &.{ 1, 0, 0, 0 }), "suite34: revoke parent");
    assert(api.mincore(alias_base, page, &status) == 0 and status[0] == 0, "suite34: revoke independent alias");
    assert(bytes[page] == 'P' and bytes[page + 2] == 0 and api.writeRaw(sink, alias_base, 1) == neg(.EFAULT), "suite34: prefix and EOF");
    const victim = api.fork();
    assert(victim >= 0, "suite34: fault child");
    if (victim == 0) api.exitGroup(alias.*);
    assert(api.wait4(@intCast(victim), &result, 0) == victim and result & 0x7f == posix.SIGBUS, "suite34: SIGBUS past EOF");
    bytes[page + 9] = '!';
    assert(api.ftruncate(fd, 3 * page) == 0 and bytes[page + 9] == 0 and alias.* == 0, "suite34: regrow clears padding and retired page");
    const reset: i32 = @intCast(api.open(path, posix.O_TRUNC | posix.O_WRONLY, 0));
    assert(reset >= 0 and api.close(reset) == 0 and api.mincore(base, 4 * page, &status) == 0 and mem.allEqual(u8, &status, 0), "suite34: open truncate");
    assert(api.write(fd, "Z") == 1 and bytes[0] == 0 and bytes[37] == 'Z', "suite34: regrow by sparse write");
    assert(api.close(sink) == 0 and api.close(ro) == 0 and api.close(fd) == 0, "suite34: close");
    assert(api.munmap(alias_base, page) == 0 and api.munmap(base, span) == 0, "suite34: detach sparse views");
    assert(api.mincore(base, page, &status) == neg(.ENOMEM) and api.unlink(path, 0) == 0, "suite34: unmapped");
    tool(&.{ "/bin/truncate", "-s", "8193", path }, 0, "");
    tool(&.{ "/bin/mmap", "--probe", path, "8192" }, 0, "pages=3 resident=0->1 offset=8192 value=0x00");
    tool(&.{ "/bin/truncate", "-s", "-1", path }, 2, "nonnegative");
    assert(api.stat(path, &st) == 0 and st.st_size == 8193 and api.unlink(path, 0) == 0, "suite34: tool cleanup");
    tool(&.{ "/bin/truncate", "-s", "100", "/tmp/resize" }, 0, "");
    assert(api.truncate("/tmp/resize", 10) == 0 and api.stat("/tmp/resize", &st) == 0 and st.st_size == 10 and api.unlink("/tmp/resize", 0) == 0, "suite34: RAM resize");
    cater.io.writeAll(1, "[UTEST] [PASS 34/40] Live resize, remote invalidation and SIGBUS\n");
}

// Force replacement of dirty pages while a second view still maps the
// oldest page. Both boots verify every marker, including the partial tail.
fn suite35Paging() void {
    const api = cater.posix;
    const page = 4096;
    const count = 73;
    const length = (count - 1) * page + 17;
    const name = "/data/paging.bin";
    var st: posix.Stat = undefined;
    const first = api.stat(name, &st) == posix.negErrno(.ENOENT);
    const fd: i32 = @intCast(api.open(name, posix.O_RDWR | posix.O_CREAT, 0o644));
    assert(fd >= 0, "suite35: open");
    if (first) assert(api.ftruncate(fd, length) == 0, "suite35: grow");
    assert(api.fstat(fd, &st) == 0 and st.st_size == length, "suite35: file length");
    const addr = api.mmap(0, length, posix.PROT_READ | posix.PROT_WRITE, posix.MAP_SHARED, fd, 0);
    const alias_addr = api.mmap(0, page, posix.PROT_READ, posix.MAP_SHARED, fd, 0);
    assert(addr > 0 and alias_addr > 0, "suite35: views");
    const base: u64 = @intCast(addr);
    const alias_base: u64 = @intCast(alias_addr);
    const view: [*]volatile u8 = @ptrFromInt(base);
    const alias: *const volatile u8 = @ptrFromInt(alias_base);
    var vec: [count]u8 = undefined;
    assert(api.mincore(base, length, &vec) == 0 and mem.allEqual(u8, &vec, 0), "suite35: sparse start");
    assert(alias.* == @as(u8, if (first) 0 else 1), "suite35: first page alias");
    for (0..count) |i| {
        const marker: u8 = @intCast(i + 1);
        if (first) view[i * page] = marker;
        assert(view[i * page] == marker and view[i * page + 1] == 0, "suite35: forward pass");
    }
    assert(api.mincore(base, length, &vec) == 0 and vec[0] == 0 and mem.countScalar(u8, &vec, 1) == 64, "suite35: bounded working set");
    assert(api.mincore(alias_base, page, &vec) == 0 and vec[0] == 0 and alias.* == 1, "suite35: alias revoked and refaulted");
    if (first) view[length - 1] = '!';
    assert(view[length - 1] == '!' and view[length] == 0, "suite35: partial page");
    var i: usize = count;
    while (i > 0) {
        i -= 1;
        assert(view[page * i] == i + 1, "suite35: dirty eviction survived");
    }
    assert(api.fdatasync(fd) == 0 and api.close(fd) == 0, "suite35: sync and close");
    assert(api.munmap(alias_base, page) == 0 and api.munmap(base + page, page) == 0, "suite35: split");
    assert(api.mincore(base, 3 * page, &vec) == posix.negErrno(.ENOMEM), "suite35: hole");
    // Reaching the far end after a split must keep the original file offset.
    assert(view[length - 1] == '!' and view[2 * page] == 3, "suite35: split offset");
    assert(api.munmap(base, page) == 0 and api.munmap(base + 2 * page, length - 2 * page) == 0, "suite35: unmap");
    if (!first) assert(api.unlink(name, 0) == 0, "suite35: cleanup");
    cater.io.writeAll(1, if (first) "[UTEST] [PASS 35/40] Paging saved (73 pages, 64 resident)\n" else "[UTEST] [PASS 35/40] Paging restored and cleaned (73 pages, 64 resident)\n");
}

fn suite36Linux() void {
    const api = cater.posix;
    captureTool(&.{ "/bin/musl-test", "two words", "" }, null, 0, "musl-test passed\n", true);
    assert(api.gettid() == api.getpid() and api.getuid() == api.geteuid() and api.getgid() == api.getegid(), "suite36: identity");
    var size: posix.Winsize = undefined;
    assert(api.windowSize(1, &size) == 0 and size.cols == 80 and size.rows == 24, "suite36: console size");
    assert(api.windowSize(-1, &size) == posix.negErrno(.EBADF), "suite36: invalid descriptor");
    assert(api.syscall3(posix.Sys.ioctl, 1, posix.TIOCGWINSZ, 0) == posix.negErrno(.EFAULT), "suite36: ioctl usercopy");
    var mask: u64 = 0x40201;
    assert(api.sigprocmask(posix.SIG_SETMASK, &mask, &mask) == 0 and mask == 0, "suite36: signal mask exchange");
    assert(api.syscall4(posix.Sys.rt_sigprocmask, posix.SIG_SETMASK, @intFromPtr(&mask), 1, 8) == posix.negErrno(.EFAULT), "suite36: mask usercopy");
    assert(api.sigprocmask(posix.SIG_SETMASK, &mask, &mask) == 0 and mask == 0x201, "suite36: mask after fault");
    assert(api.syscall4(posix.Sys.rt_sigprocmask, 0, 0, 0, 4) == posix.negErrno(.EINVAL), "suite36: signal set size");
    const old = api.umask(0o077);
    assert(old == 0o022 and api.mkdir("/tmp/private", 0o777) == 0, "suite36: umask");
    var st: posix.Stat = undefined;
    assert(api.stat("/tmp/private", &st) == 0 and st.st_mode & 0o777 == 0o700, "suite36: private mode");
    assert(api.umask(@intCast(old)) == 0o077 and api.unlink("/tmp/private", posix.AT_REMOVEDIR) == 0, "suite36: restore umask");

    const src: i32 = @intCast(api.open("/etc/motd", posix.O_RDONLY, 0));
    var pipe: [2]i32 = undefined;
    assert(src >= 0 and api.pipe2(&pipe, posix.O_NONBLOCK) == 0, "suite36: pipe");
    assert(api.windowSize(pipe[0], &size) == posix.negErrno(.ENOTTY), "suite36: pipe size");
    var offset: i64 = -1;
    assert(api.sendfile(pipe[1], src, &offset, 3) == posix.negErrno(.EINVAL), "suite36: negative offset");
    assert(api.syscall4(posix.Sys.sendfile, @intCast(pipe[1]), @intCast(src), @intFromPtr(ro_sentinel.ptr), 3) == posix.negErrno(.EFAULT), "suite36: read-only offset");
    offset = 11;
    assert(api.sendfile(pipe[1], src, &offset, 5) == 5 and offset == 16, "suite36: explicit offset");
    assert(api.lseek(src, 0, posix.SEEK_CUR) == 0 and api.sendfile(pipe[1], src, null, 7) == 7, "suite36: implicit offset");
    var buf: [32]u8 = undefined;
    assert(api.read(pipe[0], &buf) == 12 and mem.eql(u8, buf[0..12], "CaterWelcome"), "suite36: sendfile bytes");
    assert(api.close(pipe[0]) == 0 and api.sendfile(pipe[1], src, null, 2) == posix.negErrno(.EPIPE), "suite36: broken pipe");
    assert(api.lseek(src, 0, posix.SEEK_CUR) == 7 and api.close(pipe[1]) == 0 and api.close(src) == 0, "suite36: failed sendfile consumed input");

    // The parent's and child's sendfile calls share a cursor but use
    // separate pipes. Each half must arrive once, in either scheduling order.
    const shared: i32 = @intCast(api.open("/etc/motd", posix.O_RDONLY, 0));
    var left: [2]i32 = undefined;
    var right: [2]i32 = undefined;
    assert(shared >= 0 and api.pipe2(&left, 0) == 0 and api.pipe2(&right, 0) == 0, "suite36: shared input");
    const child = api.fork();
    assert(child >= 0, "suite36: fork");
    if (child == 0) api.exitGroup(if (api.sendfile(left[1], shared, null, 12) == 12) 0 else 1);
    assert(api.sendfile(right[1], shared, null, 12) == 12, "suite36: parent transfer");
    var status: i32 = -1;
    assert(api.wait4(@intCast(child), &status, 0) == child and status == 0, "suite36: child transfer");
    assert(api.close(left[1]) == 0 and api.close(right[1]) == 0, "suite36: close writers");
    assert(api.read(left[0], buf[0..12]) == 12 and api.read(right[0], buf[12..24]) == 12, "suite36: shared reads");
    const greeting = "Welcome to Cater Kernel\n";
    assert(mem.eql(u8, buf[0..24], greeting) or
        (mem.eql(u8, buf[0..12], greeting[12..]) and mem.eql(u8, buf[12..24], greeting[0..12])), "suite36: duplicate input");
    assert(api.close(shared) == 0 and api.close(left[0]) == 0 and api.close(right[0]) == 0, "suite36: close readers");

    const too_long: [256:0]u8 = @splat('x');
    const large_env = [_:null]?[*:0]const u8{&too_long};
    const too_many: [33:null]?[*:0]const u8 = @splat("a");
    const env = [_:null]?[*:0]const u8{};
    assert(api.execve("/bin/echo", &env, &large_env) == posix.negErrno(.E2BIG), "suite36: oversized env string");
    assert(api.execve("/bin/echo", &too_many, &env) == posix.negErrno(.E2BIG), "suite36: oversized argv");
    assert(api.execve("/etc/motd", &env, &env) == posix.negErrno(.ENOEXEC), "suite36: malformed ELF");
    cater.io.writeAll(1, "[UTEST] [PASS 36/40] Linux musl startup, TLS, floating point, fork, exec and sendfile\n");
}

fn suite37BusyBox() void {
    const api = cater.posix;
    const bb = "/bin/busybox";
    const dir = "/tmp/linux";
    const src = dir ++ "/source.bin";
    const disk = "/data/linux.bin";
    const copy = dir ++ "/copy.bin";
    const motd = dir ++ "/greeting";
    var st: posix.Stat = undefined;
    const first = api.stat(disk, &st) == posix.negErrno(.ENOENT);
    assert(api.mkdir(dir, 0o755) == 0, "suite37: mkdir");
    captureTool(&.{ bb, "echo", "two words", "Cater" }, null, 0, "two words Cater\n", true);
    captureTool(&.{ bb, "cat" }, "stdin\x00pipe\n", 0, "stdin\x00pipe\n", true);
    tool(&.{ bb, "cp", "/etc/motd", motd }, 0, "");
    captureTool(&.{ bb, "ls", "-1", dir }, null, 0, "greeting\n", true);
    captureTool(&.{ bb, "cat", motd }, null, 0, "Welcome to Cater Kernel\n", true);
    tool(&.{ bb, "cat", "/tmp/linux/missing" }, 1, "No such file or directory");
    tool(&.{ bb, "cp", "/tmp/linux/missing", motd }, 1, "No such file or directory");

    // Cross two sendfile boundaries and verify the final short chunk with the
    // independent Cater comparator, including after journal replay.
    var bytes: [8211]u8 = undefined;
    for (&bytes, 0..) |*byte, i| byte.* = @truncate(i * 19 + i / 4096);
    const fd: i32 = @intCast(api.open(src, posix.O_CREAT | posix.O_EXCL | posix.O_WRONLY, 0o644));
    assert(fd >= 0 and api.write(fd, &bytes) == bytes.len and api.close(fd) == 0, "suite37: binary source");
    if (first) tool(&.{ bb, "cp", src, disk }, 0, "");
    tool(&.{ bb, "ls", "-1", "/data" }, 0, "linux.bin");
    tool(&.{ "/bin/cmp", src, disk }, 0, "");
    tool(&.{ bb, "cp", disk, copy }, 0, "");
    tool(&.{ "/bin/cmp", src, copy }, 0, "");
    tool(&.{ bb, "cp", motd, copy }, 0, "");
    tool(&.{ "/bin/cmp", copy, "/etc/motd" }, 0, "");
    assert(api.unlink(src, 0) == 0 and api.unlink(copy, 0) == 0 and api.unlink(motd, 0) == 0 and api.unlink(dir, posix.AT_REMOVEDIR) == 0, "suite37: ramfs cleanup");
    if (!first) assert(api.unlink(disk, 0) == 0, "suite37: disk cleanup");
    cater.io.writeAll(1, if (first) "[UTEST] [PASS 37/40] BusyBox saved (8211 bytes)\n" else "[UTEST] [PASS 37/40] BusyBox restored and cleaned (8211 bytes)\n");
}

fn suite38Shell() void {
    const bb = "/bin/busybox";
    const command = "/bin/echo 'shell pipe' | /bin/cat | /bin/busybox cat > /tmp/sh-out; " ++
        "echo appended >> /tmp/sh-out; /bin/cat < /tmp/sh-out; " ++
        "(exit 23); echo status=$?; exit 7";
    captureTool(&.{ bb, "sh", "-c", command }, null, 7, "shell pipe\nappended\nstatus=23\n", true);
    assert(cater.posix.unlink("/tmp/sh-out", 0) == 0, "suite38: redirection cleanup");
    captureTool(&.{ bb, "sh", "-c", "trap 'echo caught' USR1; kill -USR1 $$; echo resumed" }, null, 0, "caught\nresumed\n", true);
    captureTool(&.{ bb, "sh", "-c", "read name; echo \"hello $name\"; (exit 12) & wait $!; echo child=$?" }, "Cater Kernel\n", 0, "hello Cater Kernel\nchild=12\n", true);
    captureTool(&.{ bb, "sh", "-c", "echo $(/bin/echo hi); /no-such-command 2>/dev/null; echo missing=$?" }, null, 0, "hi\nmissing=127\n", true);
    cater.io.writeAll(1, "[UTEST] [PASS 38/40] BusyBox shell, traps, pipes, redirection and status\n");
}

fn suite39Signals() void {
    captureTool(&.{ "/bin/musl-test", "--signals" }, null, 0, "musl signals passed\n", true);
    const neg = posix.negErrno;
    const api = cater.posix;
    const ignore = posix.SigAction{ .handler = posix.SIG_IGN };
    assert(api.sigaction(posix.SIGKILL, &ignore, null) == neg(.EINVAL), "suite39: SIGKILL");
    assert(api.sigaction(posix.SIGSTOP, &ignore, null) == neg(.EINVAL), "suite39: SIGSTOP");
    assert(api.syscall4(posix.Sys.rt_sigaction, posix.SIGUSR1, @intFromPtr(&ignore), 1, 8) == neg(.EFAULT), "suite39: action usercopy");
    var action: posix.SigAction = undefined;
    assert(api.sigaction(posix.SIGUSR1, null, &action) == 0 and action.handler == posix.SIG_DFL, "suite39: disposition changed after fault");
    assert(api.kill(999999, 0) == neg(.ESRCH) and api.kill(1, 65) == neg(.EINVAL), "suite39: pid checks");
    const child = api.fork();
    assert(child >= 0, "suite39: child");
    if (child == 0) {
        _ = api.syscall0(posix.Sys.rt_sigreturn);
        api.exitGroup(77);
    }
    var status: i32 = -1;
    assert(api.wait4(@intCast(child), &status, 0) == child and status == posix.SIGSEGV, "suite39: malformed signal frame");
    cater.io.writeAll(1, "[UTEST] [PASS 39/40] Linux signals and invalid return containment\n");
}

fn suite40Entropy() void {
    const api = cater.posix;
    const neg = posix.negErrno;
    var buf: [1234]u8 = undefined;
    assert(api.syscall3(posix.Sys.getrandom, 0, 0, 0) == 0, "suite40: zero count");
    assert(api.getrandom(&buf, 8) == neg(.EINVAL), "suite40: unknown flag");
    assert(api.getrandom(&buf, posix.GRND_RANDOM | posix.GRND_INSECURE) == neg(.EINVAL), "suite40: incompatible flags");
    const first = api.getrandom(&buf, 0);
    if (first == neg(.ENODEV)) {
        assert(api.getrandom(&buf, posix.GRND_INSECURE | posix.GRND_NONBLOCK) == neg(.ENODEV), "suite40: no fallback");
        assert(api.open("/dev/random", posix.O_RDONLY, 0) == neg(.ENOENT), "suite40: missing random");
        assert(api.open("/dev/urandom", posix.O_RDONLY, 0) == neg(.ENOENT), "suite40: missing urandom");
        captureTool(&.{ "/bin/musl-test", "--entropy" }, null, 0, "musl entropy unavailable\n", true);
        cater.io.writeAll(1, "[UTEST] [PASS 40/40] Entropy unavailable, no device nodes or AT_RANDOM\n");
        return;
    }
    assert(first > 0 and first < buf.len, "suite40: large short read");
    assert(api.getrandom(buf[0..256], posix.GRND_INSECURE) == 256, "suite40: complete small read");
    const limited = api.getrandom(&buf, posix.GRND_RANDOM);
    assert(limited > 0 and limited <= 512, "suite40: random limit");
    const attempted = api.getrandom(&buf, posix.GRND_NONBLOCK);
    assert(attempted == neg(.EAGAIN) or (attempted > 0 and attempted < buf.len), "suite40: nonblocking");
    assert(api.syscall3(posix.Sys.getrandom, @intFromPtr(ro_sentinel.ptr), 2, 0) == neg(.EFAULT), "suite40: read-only");
    assert(api.syscall3(posix.Sys.getrandom, std.math.maxInt(u64), 2, 0) == neg(.EFAULT), "suite40: overflow");
    assert(api.syscall3(posix.Sys.getrandom, 0, 1, 0) == neg(.EFAULT), "suite40: null address");
    const pages = api.mmap(0, 8192, posix.PROT_READ | posix.PROT_WRITE, posix.MAP_PRIVATE | posix.MAP_ANONYMOUS, -1, 0);
    assert(pages > 0, "suite40: mapping");
    const base: u64 = @intCast(pages);
    assert(api.syscall3(posix.Sys.getrandom, base + 4095, 16, 0) == 16, "suite40: cross-page copy");
    assert(api.munmap(base + 4096, 4096) == 0, "suite40: unmap guard");
    assert(api.syscall3(posix.Sys.getrandom, base + 4095, 16, 0) == neg(.EFAULT), "suite40: unmapped tail");
    assert(api.munmap(base, 4096) == 0, "suite40: unmap destination");

    assert(api.open("/dev/random", posix.O_RDWR, 0) == neg(.EACCES), "suite40: read-only node");
    const fd: i32 = @intCast(api.open("/dev/random", posix.O_NONBLOCK, 0));
    const other: i32 = @intCast(api.open("/dev/random", posix.O_RDONLY, 0));
    const urandom: i32 = @intCast(api.open("/dev/urandom", posix.O_RDONLY, 0));
    const alias: i32 = @intCast(api.dup(fd));
    assert(fd >= 0 and other >= 0 and urandom >= 0 and alias >= 0, "suite40: open devices");
    assert(api.fcntl(alias, posix.F_GETFL, 0) == posix.O_NONBLOCK and api.fcntl(other, posix.F_GETFL, 0) == 0, "suite40: independent opens");
    var events = [_]posix.PollFd{.{ .fd = fd, .events = posix.POLLIN | posix.POLLOUT }};
    assert(api.poll(&events, 3000) == 1 and events[0].revents == posix.POLLIN, "suite40: entropy poll");
    assert(api.read(fd, &buf) > 0, "suite40: nonblocking read");
    assert(api.fcntl(alias, posix.F_SETFL, 0) == 0 and api.fcntl(fd, posix.F_GETFL, 0) == 0, "suite40: alias mode");
    assert(api.read(urandom, &buf) > 0 and api.read(alias, &buf) > 0, "suite40: device reads");
    var children: [4]i32 = undefined;
    for (&children) |*id| {
        id.* = @intCast(api.fork());
        assert(id.* >= 0, "suite40: consumer fork");
        if (id.* == 0) {
            for (0..8) |_| {
                if (api.getrandom(buf[0..256], 0) != 256 or api.read(urandom, buf[0..16]) <= 0) api.exitGroup(1);
            }
            api.exitGroup(0);
        }
    }
    for (children) |child| {
        var status: i32 = -1;
        assert(api.wait4(child, &status, 0) == child and status == 0, "suite40: concurrent refills");
    }
    for ([_]i32{ fd, alias, other, urandom }) |descriptor| assert(api.close(descriptor) == 0, "suite40: close");
    captureTool(&.{ "/bin/musl-test", "--entropy" }, null, 0, "musl entropy passed\n", true);
    cater.io.writeAll(1, "[UTEST] [PASS 40/40] VirtIO entropy, getrandom, device reads and AT_RANDOM\n");
}
