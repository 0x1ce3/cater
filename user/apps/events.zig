//! Userspace timer and thread wakeup diagnostic. The main thread owns
//! epoll and both eventfds. A joined worker acknowledges one request at
//! a time, so output is never interleaved and acknowledgements cannot merge.

const std = @import("std");
const cater = @import("cater");
const api = cater.posix;
const events = cater.events;
const p = cater.abi.posix;
const io = cater.io;

const Exchange = struct {
    request: i32,
    reply: i32,

    fn worker(raw: usize) usize {
        const self: *const Exchange = @ptrFromInt(raw);
        while (true) {
            var value: u64 = 0;
            if (events.read(self.request, &value) != 0) return 1;
            if (value != 1) return 0;
            if (events.signal(self.reply, 1) != 0) return 1;
        }
    }
};

fn now() !u64 {
    var stamp: p.Timespec = .{};
    if (api.clockGettime(p.CLOCK_MONOTONIC, &stamp) != 0) return error.Clock;
    return @as(u64, @intCast(stamp.tv_sec)) * 1_000_000 + @as(u64, @intCast(stamp.tv_nsec)) / 1000;
}

fn timespec(us: u64) p.Timespec {
    return .{ .tv_sec = @intCast(us / 1_000_000), .tv_nsec = @intCast((us % 1_000_000) * 1000) };
}

fn wait(set: i32, tag: u64) !void {
    var output: [1]p.EpollEvent = undefined;
    const count = api.epollWait(set, &output, 3000);
    if (count == 0) return error.Timeout;
    if (count < 0 or output[0].data != tag or output[0].events != p.POLLIN) return error.UnexpectedEvent;
}

fn measure(link: Exchange, samples: usize, interval_ms: u32) !void {
    const timer: i32 = @intCast(api.timerfdCreate(p.CLOCK_MONOTONIC, p.O_CLOEXEC | p.O_NONBLOCK));
    if (timer < 0) return error.OpenTimer;
    defer _ = api.close(timer);
    const set: i32 = @intCast(api.epollCreate1(p.O_CLOEXEC));
    if (set < 0) return error.OpenSet;
    defer _ = api.close(set);
    const tick = p.EpollEvent{ .events = p.POLLIN | p.EPOLLONESHOT, .data = 1 };
    if (api.epollCtl(set, p.EPOLL_CTL_ADD, timer, &tick) != 0 or
        api.epollCtl(set, p.EPOLL_CTL_ADD, link.reply, &.{ .events = p.POLLIN, .data = 2 }) != 0) return error.Register;

    io.print("SAMPLE  TICKS  LATE(us)  ROUNDTRIP(us)\n", .{});
    const period = @as(u64, interval_ms) * 1000;
    var deadline = try now();
    const spec = p.ItimerSpec{ .interval = timespec(period), .value = timespec(deadline + period) };
    if (api.timerfdSettime(timer, p.TFD_TIMER_ABSTIME, &spec, null) != 0) return error.ArmTimer;
    var missed: u64 = 0;
    var max_delay: u64 = 0;
    var max_trip: u64 = 0;
    for (0..samples) |i| {
        // Suppress further timer delivery until this worker has replied.
        // The timer itself keeps running and counts missed intervals.
        if (i != 0 and api.epollCtl(set, p.EPOLL_CTL_MOD, timer, &tick) != 0) return error.Rearm;
        try wait(set, 1);
        var ticks: u64 = 0;
        if (events.read(timer, &ticks) != 0 or ticks == 0) return error.ReadTimer;
        deadline += period * ticks;
        missed += ticks - 1;
        const start = try now();
        const late = start -| deadline;
        if (events.signal(link.request, 1) != 0) return error.Request;
        try wait(set, 2);
        var reply: u64 = 0;
        if (events.read(link.reply, &reply) != 0 or reply != 1) return error.Reply;
        const trip = try now() - start;
        max_delay = @max(max_delay, late);
        max_trip = @max(max_trip, trip);
        io.print("{d:<8}{d:<7}{d:<10}{d}\n", .{ i + 1, ticks, late, trip });
    }
    io.print("events: samples={d} period_ms={d} missed={d} max_late_us={d} max_roundtrip_us={d}\n", .{ samples, interval_ms, missed, max_delay, max_trip });
}

fn run(samples: usize, interval_ms: u32) !void {
    const request: i32 = @intCast(api.eventfd(0, p.O_CLOEXEC));
    if (request < 0) return error.OpenRequest;
    defer _ = api.close(request);
    const reply: i32 = @intCast(api.eventfd(0, p.O_CLOEXEC | p.O_NONBLOCK));
    if (reply < 0) return error.OpenReply;
    defer _ = api.close(reply);
    const link = Exchange{ .request = request, .reply = reply };
    var worker: cater.Thread = .{};
    try worker.start(Exchange.worker, @intFromPtr(&link));
    const result = measure(link, samples, interval_ms);
    if (events.signal(request, 2) != 0) return error.StopWorker;
    if (try worker.join() != 0) return error.Worker;
    try result;
}

fn usage() u8 {
    io.eprint("usage: events [samples [period-ms]] (both 1-1000)\n", .{});
    return 2;
}

/// Report monotonic deadline lateness and eventfd round trips in microseconds.
pub fn main(args: []const [:0]const u8) u8 {
    if (args.len > 3) return usage();
    const count = if (args.len > 1) std.fmt.parseInt(usize, args[1], 10) catch return usage() else 5;
    const period = if (args.len > 2) std.fmt.parseInt(u32, args[2], 10) catch return usage() else 100;
    if (count == 0 or count > 1000 or period == 0 or period > 1000) return usage();
    run(count, period) catch |err| {
        io.eprint("events: {s}\n", .{@errorName(err)});
        return 1;
    };
    return 0;
}
