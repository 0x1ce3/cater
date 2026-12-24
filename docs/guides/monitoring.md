# Clocks and system monitoring

For examples that use `dynamic-test`,
boot with `zig build run -Dprobes=true -j1`. Keep any other options shown
for the example. See [boot configurations](../getting-started.md#boot-configurations).

## Wall clock

```sh
date
date -u +%FT%T.%NZ
date --rtc
date -d @0 -I
date -d 2000-02-29 +%s
busybox hwclock -ru
busybox grep btime /proc/stat
```

[`date`](../../userspace/apps/core/date.zig) reads UTC. Use `-d` to convert Unix seconds with an optional fraction or a calendar date such as `2024-02-29T12:00:00Z`. `-I` prints the date only. `date --help` lists supported formats. `--rtc` samples hardware directly.

The [system clock](../userspace/processes.md#wall-clock-and-deadlines) starts from a live device-tree RTC, the Arm EFI runtime clock or Q35 CMOS. If the live clock is unavailable, Cater uses the firmware boot timestamp when available. Firmware can supply a stale date. With neither source the Unix clock starts at zero. The clock is read-only. Elapsed time, timeouts and CPU counters are independent of the date.

Use `zig build run -Dclock=firmware` to omit hardware or `-Dclock=uptime` to omit both sources. Hardware clock nodes are absent in those modes. `test-qemu` sets the virtual RTC to a leap day on both boots. Interactive runs use the host's current date by default.

## System monitoring

Try these commands in the Cater shell.

```sh
uptime
free -h
vmstat 250ms 4
top -b1n2 -d 250ms -l 6
top -m -p 1
cat /proc/interrupts
dynamic-test --system-cpu
busybox top -bn1
```

[`top`](../../userspace/apps/monitoring/top.zig) takes two samples before drawing the first screen. In a foreground terminal, type `1` to toggle per-CPU rows, `m` to sort by resident memory, `p` to sort by CPU or `q` to quit. Press Enter after each command. `-p 0` selects the monitor itself. `-b` and redirected output default to a single report. Use `-n` to request more. The process column treats one busy CPU as 100%, so a multithreaded program may exceed 100%. A dash means a reading was unavailable or there was no previous sample.

[`uptime`](../../userspace/apps/monitoring/uptime.zig) reports elapsed time and load averages over 1, 5 and 15 minutes. [`free`](../../userspace/apps/monitoring/free.zig) accepts `-b` for bytes, `-k` for KiB, `-m` for MiB and `-h` for scaled units. Used memory includes the cache and slab columns. [`vmstat`](../../userspace/apps/monitoring/vmstat.zig) prints rates since boot followed by interval rates. The count includes that first row. A delay alone repeats until interrupted. Both monitors accept fractional seconds and explicit `ms` or `s` suffixes.

The [monitor SDK](../../userspace/sdk/monitor.zig), [system files](../userspace/processes.md#system-monitoring) and Linux `sysinfo` share measurements. The workload above starts four pinned workers. Two run at a positive nice level. Compare the user and nice columns of `/proc/stat` before and after it runs.

## Process inspection

Run these commands in Cater. PID 1 is the interactive init process.

```sh
ls /proc
cat /proc/1/status
ls /proc/1/task
pfiles -v 1
pfiles -v | cat
busybox ps -T -o pid,ppid,etime,comm,args
busybox lsof
busybox readlink /proc/self/exe
```

[`pfiles`](../../userspace/apps/monitoring/pfiles.zig) lists open files by descriptor. Without a PID, or with `0`, it inspects itself. The pipeline shows a pipe on fd 1. Use `-v` for the offset in bytes, octal flags and inode number. The viewer escapes control characters and reports a missing or changing target as `[unavailable]`.

[Procfs](../userspace/processes.md#process-inspection) resolves `self` and `thread-self` for the calling program. The last command prints `/bin/busybox`. Open a record again to refresh it. `cmdline` contains the original NUL-separated arguments and can include secrets. Every process in this single-user system can inspect them.
