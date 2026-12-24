# Scheduling and process control

For examples that use `musl-test` or `dynamic-test`,
boot with `zig build run -Dprobes=true -j1`. Keep any other options shown
for the example. See [boot configurations](../getting-started.md#boot-configurations).

## Scheduling and priority

Use [`nice`](../../userspace/apps/process/nice.zig) to start a command at a lower CPU share, [`renice`](../../userspace/apps/process/renice.zig) to set an absolute value on a live thread, and [`chrt`](../../userspace/apps/process/chrt.zig) to inspect or select a policy. Try these on a four-hart guest.

```sh
nice
nice -n 5 chrt -p 0
taskset 2 nice -n 5 chrt -bR 0 ps -L -t -p 0
prlimit --nice=20: nice -n 8 nice -n -8 nice
musl-test --sched-stats
```

The third command runs on CPU 1 and shows `BATCH*` with `+5`. The star marks reset on fork. The fourth permits its child to restore nice 0. The last pins two busy workers to CPU 2, swaps their priorities and prints each thread's measured CPU time. With nice 0 and 5, expect about three to one over several seconds.

For an existing task, replace `TID` in `renice 6 -p TID` or `chrt -bp 0 TID`. Use `chrt -ap PID` to inspect a whole process. The [scheduler](../userspace/processes.md#scheduling-and-priority) supports normal, batch and idle work. Raising priority or leaving idle requires a sufficient nice limit. Real-time and deadline admission are unavailable.

## CPU affinity

Use [`taskset`](../../userspace/apps/process/taskset.zig) to choose where a command and its workers can run. On the default four-hart guest, the first command reports `0-3`. Hexadecimal mask `2` selects CPU 1. The third command distributes eight workers across CPUs 0 and 2.

```sh
taskset -pc 0
taskset 2 threads 4
taskset -c 0,2 threads 8
ps -L -t
musl-test --migrate
dynamic-test --remote-affinity
```

`ps -L` shows the thread ID, CPU, effective hexadecimal mask, migration count, policy, nice value and state. Add `-t` for CPU milliseconds. To change a live thread, use `taskset -pc 1,3 TID` with the number from `ps -L`. Use `-apc` with a PID for every thread in a process snapshot. The command reports failures per TID and keeps successful changes. Zero selects the command itself.

A blocked thread keeps its current wait and moves before it returns to userspace. The CPU column can temporarily fall outside a new mask. [CPU placement](../userspace/processes.md#cpu-affinity) is per thread. The scheduler has no automatic load balancing or CPU hotplug.

## Event descriptors

Use [`events`](../../userspace/apps/process/events.zig) to measure timer delivery and the cost of waking a worker and receiving its reply. In the guest, run

```sh
events
events 10 5
musl-test --epoll
dynamic-test --epoll-wait
```

The first argument sets the number of samples and the second sets the period in milliseconds. Both accept 1–1000. The defaults are 5 samples and 100 ms. Each line shows the number of elapsed intervals, the delay since the latest deadline and the round trip through two eventfds. Times are in microseconds. The `missed` total counts extra expirations combined into reads. Host load and console output can affect the results.

The [SDK](../userspace/files.md#event-descriptors) also supports one-shot timers, event counters and epoll. The default `echod` and `muxd` loops use the same wait set.

## Timed commands

Use `timeout` for elapsed time or `timeout --cpu` for CPU time. The sleeping command below finishes normally. The shell loop runs until it spends its CPU budget.

```sh
echo hello | timeout 2s cat
timeout -v -k 200ms 100ms busybox sleep 5
time -v timeout --cpu 100ms busybox sleep 0.35
timeout -v --cpu 50ms busybox sh -c 'while :; do :; done'
musl-test --itimer
dynamic-test --cpu-timers
musl-test --signalfd
dynamic-test --timeout
```

[`timeout`](../../userspace/apps/process/timeout.zig) accepts seconds by default or a duration ending in `ms`, `s`, `m` or `h`. Zero disables the deadline. On expiration it sends `TERM` (override with `-s`), waits one second (override with `-k`) and sends `KILL` if needed. It forwards `HUP`, `INT` and `TERM` to its direct child by default. Use `-g` to target a new process group, including workers left in it when the leader exits during the grace period. It returns 124 on timeout. Use `--preserve-status` for the child's status, including 128 plus the signal number on termination. Errors in the supervisor, execution failures and missing commands return 125, 126 and 127 respectively.

With `--cpu` a [process timer](../userspace/processes.md#interval-and-posix-timers) measures user and kernel time across all threads in the direct child. Separate child processes have their own clocks. Sleeping or waiting for input can take arbitrarily long. The `-g` option expands the signal recipients while keeping the same CPU clock. The `-k` grace period always uses elapsed time.

## CPU time and resource usage

Use [`time`](../../userspace/apps/process/time.zig) to compare elapsed seconds (`real`) with CPU seconds spent in userspace (`user`) and the kernel (`sys`). A sleeping command can run for a full second while using very little CPU. Parallel threads can use more than one CPU second per elapsed second.

```text
time -p busybox sleep 1
time -v threads 8
ps -t -s 0
busybox time -v echo sample
musl-test --cpu-clocks
dynamic-test --child-usage
musl-test --vfork
dynamic-test --spawn
```

`time` writes its report to stderr, so pipelines still carry the command's output. The default and `-p` print six fractional digits. `-v` adds CPU percentage, peak resident memory in KiB, page faults, context switches and the exit code. The report includes descendants collected by the command. An interrupted command returns 128 plus its signal number. The launch error codes match [`timeout`](#timed-commands).

Use `ps -t` for each process's accumulated CPU milliseconds. A dash means the clock could no longer be read. Both BusyBox builds support `time`. See [Linux resource records](../userspace/processes.md#cpu-time-and-resource-usage) for the measured counters and [process launch](../userspace/processes.md#process-launch) for the supported spawn operations.

## Resource limits

[`prlimit`](../../userspace/apps/process/prlimit.zig) prints the resource name, soft limit and hard limit. Use `-p PID` to inspect an existing process or supply a command to run it with new limits. The shell keeps its original limits.

```sh
prlimit
prlimit -p 1 --nofile
prlimit --nofile=8: --fsize=4096 -- prlimit --nofile --fsize
prlimit --nofile=7: busybox sh -c 'ulimit -n'
time -v prlimit --cpu=1:2 busybox sh -c 'while :; do :; done'
musl-test --limits
dynamic-test --file-limits
```

A single value sets both limits. In `8:` the hard limit stays unchanged. `:20` changes only the hard limit. `unlimited` is valid when the hard limit permits it. A process can lower its hard limit permanently. `nofile` limits new descriptor numbers, `fsize` limits file growth in bytes and `cpu` counts CPU seconds across the process's threads. `nproc` and `sigpending` limit new tasks and signal reservations for the shared user. See [resource accounting](../userspace/processes.md#resource-limits) for fixed entries and errors.

## Memory limits

`ps -m` shows virtual size, resident memory, private writable data, the initial stack and peak residency in KiB. Add `-t` for CPU time. `-p 0` selects the running `ps` process.

```sh
ps -m
ps -t -m -p 0
prlimit --stack=131072: ps -m -p 0
prlimit --as=16777216: --data=4194304: --stack=131072: busybox sh -c 'ulimit -s; ulimit -d; ulimit -v'
musl-test --vm-limits
dynamic-test --vm-race
```

The third command starts `ps` with a 128 KiB stack. The BusyBox shell prints `128`, `4096` and `16384` in KiB. The launcher accepts **bytes**. `--as` limits all mapped ranges, including sparse file reservations. `--data` limits writable private data, including heap and thread mappings. `--stack` sizes the next program's initial stack. It defaults to 64 KiB and can grow to 1 MiB at launch. A running program keeps its existing stack. See [memory limits and launch errors](../userspace/processes.md#memory-limits) for details.
