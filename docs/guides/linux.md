# Linux programs and threads

## Static Linux programs

Run these commands in the Cater shell after `zig build run`. The first prints `musl-test passed`. The pipeline and the final read should both print `hello Cater`.

```sh
musl-test
busybox echo hello Cater | busybox cat
busybox echo hello Cater > /tmp/message
busybox cp /tmp/message /data/message
busybox ls -1 /data
busybox cat /data/message
```

Run `musl-test --signals` to check signal handlers, process control and interrupted I/O. The following BusyBox script prints `caught` followed by `hello Cater`. The outer Cater shell passes the quoted script as a single argument.

```sh
busybox sh -c "trap 'echo caught' USR1; kill -USR1 $$; /bin/echo hello Cater | /bin/cat"
```

The image includes a [musl C program](../../user/linux/musl_test.c) and the target's pinned BusyBox 1.37.0 musl executable. Zig builds the probe and extracts BusyBox without Docker or a separate cross compiler. Plain `cp`, `cat` and `ls` still select the Cater tools. See [Linux compatibility](../userspace/overview.md#static-linux-programs) for the tested subset, dependency details and limitations.

## Dynamic Linux programs

Run these commands in the Cater shell to check shared libraries and try Alpine's dynamically linked BusyBox. On AArch64 use `/lib/ld-musl-aarch64.so.1` in the second command.

```sh
dynamic-test
/lib/ld-musl-riscv64.so.1 --list /bin/dynamic-test
/usr/bin/busybox sh -c 'echo dynamic | /bin/cat'
```

The first line prints `musl dynamic linking passed`. The loader lists `libcounter.so` and `libc.so`. The test also opens `libplugin.so` at runtime. The last command prints `dynamic`. The short name `busybox` still runs the static build in `/bin`. See [dynamic loading](../userspace/overview.md#dynamic-linux-programs) for the tested ABI and limits.

## Threads

Start `zig build run` and try these commands in the guest.

```sh
threads 8
musl-test --threads
dynamic-test --threads
musl-test --futex
dynamic-test --lifecycle
```

[`threads`](../../user/apps/threads.zig) starts 1–16 workers with the [Cater SDK](../../user/lib/thread.zig). It prints the process ID, each thread ID, its CPU and its affinity mask. On the default four-hart machine the last line reads `Joined 8 workers on 4 CPUs`.

Both Linux probes accept `--threads`, `--futex` and `--lifecycle`. The last check deliberately faults a child after another thread makes the page read-only. A warning for that child followed by `musl lifecycle passed` is expected. With a writable data disk, `musl-test --thread-mappings` checks concurrent page faults and writeback through a temporary file on `/data`. See [thread and futex support](../userspace/processes.md#threads-and-futexes) for limits.
