//! Userspace checks for VM limits, image lifetime and memory reporting.
//! Limit changes stay in disposable children. Waits pin the identity of
//! each observed child until the final memory sample has been read.

const cater = @import("cater");
const api = cater.posix;
const native = cater.native;
const p = cater.abi.posix;
const Memory = cater.abi.native.ProcessMemory;
const support = @import("test_support.zig");
const assert = support.assert;
const passed = support.passed;
const page = 4096;

fn sample(pid: u32) Memory {
    var result: Memory = undefined;
    assert(native.processMemory(pid, &result) == 0, "memory: snapshot");
    assert(result.mapped % page == 0 and result.mapped >= result.resident, "memory: virtual and resident bytes");
    assert(result.peak_resident >= result.resident and result.data + result.stack <= result.mapped, "memory: inconsistent categories");
    return result;
}

fn inspect() void {
    const current = sample(0);
    var limit: p.Rlimit = undefined;
    assert(api.getrlimit(p.RLIMIT_STACK, &limit) == 0 and limit.rlim_cur == 65536 and limit.rlim_max == 1048576, "memory: default stack");
    assert(current.stack == limit.rlim_cur, "memory: initial stack charge");
    // Optimized freestanding programs can have no writable load segments.
    // Measure a known mapping instead of assuming a particular ELF layout.
    const private = api.mmap(0, 1, p.PROT_READ | p.PROT_WRITE, p.MAP_PRIVATE | p.MAP_ANONYMOUS, -1, 0);
    assert(private > 0 and sample(0).data == current.data + page, "memory: private data charge");
    assert(api.munmap(@intCast(private), 1) == 0 and sample(0).data == current.data, "memory: release private data");
    assert(api.syscall2(cater.abi.native.Sys.process_memory, 0, 1) == p.negErrno(.EFAULT), "memory: invalid destination");
    var info: Memory = undefined;
    assert(native.processMemory(0xffff_ffff, &info) == p.negErrno(.ESRCH), "memory: unknown pid");
    const handle = native.vmoCreate(2 * page);
    assert(handle > 0, "memory: VMO");
    const h: u32 = @intCast(handle);
    const rw = p.PROT_READ | p.PROT_WRITE;
    assert(api.setrlimit(p.RLIMIT_AS, &.{ .rlim_cur = current.mapped + page }) == 0, "memory: cap");
    assert(api.setrlimit(p.RLIMIT_DATA, &.{ .rlim_cur = 0 }) == 0, "memory: data cap");
    assert(native.vmoMap(h, 0, rw) == p.negErrno(.ENOMEM), "memory: VMO overflow");
    const va = native.vmoMap(h, 1, rw);
    assert(va > 0 and native.vmoMap(h, 1, rw) == p.negErrno(.ENOMEM), "memory: partial VMO");
    const mapped = sample(0);
    assert(mapped.data == current.data and mapped.mapped == current.mapped + page, "memory: VMO charges");
    assert(mapped.resident == current.resident + page, "memory: VMO residency");
    assert(api.munmap(@intCast(va), page) == 0 and native.handleClose(h) == 0, "memory: VMO cleanup");
    const after = sample(0);
    assert(after.mapped == current.mapped and after.resident == current.resident and after.peak_resident >= mapped.resident, "memory: release and peak");
    assert(native.processSpawn("/bin/busybox", &.{ "busybox", "true" }, &.{}) == p.negErrno(.ENOMEM), "memory: native spawn data cap");
    assert(api.setrlimit(p.RLIMIT_DATA, &.{}) == 0, "memory: uncap data");
    assert(api.setrlimit(p.RLIMIT_AS, &.{ .rlim_cur = page }) == 0, "memory: shrink limit");
    assert(native.processSpawn("/bin/ps", &.{"ps"}, &.{}) == p.negErrno(.ENOMEM), "memory: native spawn address cap");
    assert(api.setrlimit(p.RLIMIT_AS, &.{}) == 0, "memory: uncap");
    assert(api.setrlimit(p.RLIMIT_STACK, &.{ .rlim_cur = 1, .rlim_max = limit.rlim_max }) == 0, "memory: stack limit");
    assert(native.processSpawn("/bin/ps", &.{"ps"}, &.{}) == p.negErrno(.E2BIG), "memory: native spawn stack cap");
    assert(sample(0).stack == current.stack, "memory: preserve running stack");
    assert(api.setrlimit(p.RLIMIT_STACK, &.{ .rlim_cur = 131089, .rlim_max = limit.rlim_max }) == 0, "memory: stack restore");
    const child = native.processSpawn("/bin/busybox", &.{ "busybox", "sh", "-c", "kill -STOP $$" }, &.{});
    assert(child > 0, "memory: native spawn");
    var stopped: p.SigInfo = undefined;
    assert(api.waitid(p.P_PID, @intCast(child), &stopped, p.WSTOPPED) == 0 and stopped.value == p.SIGSTOP, "memory: wait for native child");
    const live = sample(@intCast(child));
    assert(live.stack == 131072, "memory: native page rounding");
    assert(api.kill(@intCast(child), p.SIGCONT) == 0, "memory: resume native child");
    var status: i32 = -1;
    assert(api.wait4(@intCast(child), &status, 0) == child and status == 0, "memory: collect native child");
}

fn lifecycle() void {
    const baseline = sample(0);
    for (0..4) |_| {
        const raw = api.fork();
        assert(raw >= 0, "memory: child");
        if (raw == 0) {
            const envp = [_:null]?[*:0]const u8{};
            const argv = [_:null]?[*:0]const u8{ "busybox", "true" };
            _ = api.execve("/bin/busybox", &argv, &envp);
            api.exitGroup(127);
        }
        const pid: u32 = @intCast(raw);
        for (0..48) |_| {
            _ = sample(pid);
            _ = api.schedYield();
        }
        var status: i32 = -1;
        assert(api.waitidUsage(p.P_PID, pid, null, p.WEXITED | p.WNOWAIT, null) == 0, "memory: wait for zombie");
        var info = sample(pid);
        assert(info.mapped == 0 and info.resident == 0 and info.peak_resident >= baseline.resident, "memory: zombie peak");
        assert(api.wait4(@intCast(pid), &status, 0) == pid and status == 0, "memory: reap");
        assert(native.processMemory(pid, &info) == p.negErrno(.ESRCH), "memory: reaped pid");
    }
}

fn probe(arg: [*:0]const u8, expected: []const u8) void {
    for ([_][*:0]const u8{ "/bin/musl-test", "/bin/dynamic-test" }) |path|
        support.captureTool(&.{ path, arg }, null, 0, expected, true);
}

/// Exercise the same budgets through the SDK, both musl builds and the CLI.
pub fn run() void {
    const child = api.fork();
    assert(child >= 0, "memory: fork");
    if (child == 0) {
        inspect();
        api.exitGroup(0);
    }
    var status: i32 = -1;
    assert(api.wait4(@intCast(child), &status, 0) == child and status == 0, "memory: child exit");
    lifecycle();
    cater.io.writeAll(1, passed(99) ++ "Memory snapshots, SDK, VMO ceilings, native spawn, exec and reap\n");
    probe("--vm-limits", "musl mapping limits passed\n");
    cater.io.writeAll(1, passed(100) ++ "Mapping limits, heap, protection changes, fixed replacements and rollback\n");
    probe("--vm-files", "musl file mapping limits passed\n");
    cater.io.writeAll(1, passed(101) ++ "File mapping limits, sparse reservations, fork, private snapshots and writeback\n");
    probe("--vm-race", "musl concurrent mapping limits passed\n");
    cater.io.writeAll(1, passed(102) ++ "Concurrent memory limits, six threads, heap, maps and write permissions\n");
    probe("--vm-exec", "musl image limits passed\n");
    cater.io.writeAll(1, passed(103) ++ "Image limits, stack overflow, arguments, failed exec and vfork isolation\n");
    support.tool(&.{ "/bin/ps", "-m", "-t", "-p", "0" }, 0, "STACK(KiB)  PEAK(KiB)    CPU(ms)");
    support.tool(&.{ "/bin/prlimit", "--stack=131089:", "ps", "-m", "-p", "0" }, 0, "       128 ");
    support.tool(&.{ "/bin/prlimit", "--as=4096", "echo", "unreachable" }, 126, "insufficient memory");
    support.tool(&.{ "/bin/prlimit", "--stack=0", "echo" }, 126, "initial stack");
    for ([_][*:0]const u8{ "/bin/busybox", "/usr/bin/busybox" }) |path|
        support.captureTool(&.{ "/bin/prlimit", "--stack=131072:", "--data=4194304:", "--as=16777216:", path, "sh", "-c", "ulimit -s; ulimit -d; ulimit -v" }, null, 0, "128\n4096\n16384\n", true);
    cater.io.writeAll(1, passed(104) ++ "Memory commands, process columns, launch failures and BusyBox ulimit\n");
}
