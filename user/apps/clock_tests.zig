//! Userspace clock acceptance. Each command runs in a disposable process.
//! No operation sets the virtual machine clock or modifies alarm registers.

const cater = @import("cater");
const api = cater.posix;
const p = cater.abi.posix;
const support = @import("test_support.zig");
const assert = support.assert;
const tool = support.tool;
const passed = support.passed;

fn probe(flag: [*:0]const u8, expected: []const u8) void {
    for ([_][*:0]const u8{ "/bin/musl-test", "/bin/dynamic-test" }) |path|
        support.captureTool(&.{ path, flag }, null, 0, expected, true);
}

fn tools() void {
    const date = "/bin/date";
    tool(&.{date}, 0, " UTC\n");
    tool(&.{ date, "-d", "@0", "-I" }, 0, "1970-01-01\n");
    tool(&.{ date, "-d", "@-0.123", "+%F %T.%N" }, 0, "1969-12-31 23:59:59.877000000\n");
    tool(&.{ date, "-u", "-d", "2000-02-29T00:00:00Z", "+%s %a %j" }, 0, "951782400 Tue 060\n");
    tool(&.{ date, "-d", "2100-02-29" }, 2, "InvalidTime");
    tool(&.{ date, "+%?" }, 2, "InvalidFormat");
    tool(&.{ date, "--rtc", "-d", "@1" }, 2, "usage: date");
}

fn sdk() void {
    var tv: p.Timeval = undefined;
    var ts: p.Timespec = undefined;
    assert(api.gettimeofday(&tv) == 0 and api.clockGettime(p.CLOCK_REALTIME, &ts) == 0, "clock: SDK sample");
    assert(tv.tv_sec < ts.tv_sec or (tv.tv_sec == ts.tv_sec and tv.tv_usec * 1000 <= ts.tv_nsec), "clock: SDK order");
    const fd = api.open("/dev/rtc0", p.O_RDONLY, 0);
    if (fd >= 0) {
        var record: p.RtcTime = undefined;
        assert(api.rtcReadTime(@intCast(fd), &record) == 0 and api.close(@intCast(fd)) == 0, "clock: read hardware");
        _ = cater.datetime.fromRtc(record) catch {
            assert(false, "clock: invalid hardware calendar");
            return;
        };
        tool(&.{ "/bin/date", "--rtc" }, 0, " UTC\n");
    } else {
        assert(fd == p.negErrno(.ENOENT), "clock: missing clock");
        tool(&.{ "/bin/date", "--rtc" }, 1, "NoHardwareClock");
    }
    inline for (.{ "/bin/busybox", "/usr/bin/busybox" }) |bb| {
        tool(&.{ bb, "date", "-u", "+%Z" }, 0, "UTC");
        tool(&.{ bb, "date", "-u", "-d", "@951782400", "+%F" }, 0, "2000-02-29");
        if (fd >= 0) tool(&.{ bb, "hwclock", "-ru" }, 0, "seconds");
    }
}

/// Run the same six suites with RTC, firmware or elapsed-time calibration.
pub fn run() void {
    probe("--wall-clock", "musl Unix time, boot epoch and elapsed clocks passed\n");
    cater.io.writeAll(1, passed(150) ++ "Wall clocks, UTC records, boot time and usercopy faults\n");
    probe("--rtc", "musl hardware clock presence, register reads and ioctl bounds passed\n");
    cater.io.writeAll(1, passed(151) ++ "Hardware clocks, concurrent reads and read-only ioctl handling\n");
    probe("--wall-wait", "musl real and monotonic sleeps, futex and condition deadlines passed\n");
    cater.io.writeAll(1, passed(152) ++ "Real-time waits, absolute sleeps, futexes and pthread timeouts\n");
    probe("--wall-timers", "musl absolute timerfd, pre-boot overruns and POSIX timers passed\n");
    cater.io.writeAll(1, passed(153) ++ "Real-time timers, pre-boot overruns, rearming and signal delivery\n");
    tools();
    cater.io.writeAll(1, passed(154) ++ "UTC calendar tools, leap days, fractions and invalid input\n");
    sdk();
    cater.io.writeAll(1, passed(155) ++ "Clock SDK and BusyBox, date and hardware clock fallback\n");
}
