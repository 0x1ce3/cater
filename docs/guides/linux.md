# Linux programs and threads

For examples that use `musl-test`, `dynamic-test` or `glibc-test`,
boot with `zig build run -Dprobes=true -j1`. Keep any other options shown
for the example. See [boot configurations](../getting-started.md#boot-configurations).

## Choosing a binary

Run `busybox uname -m` in Cater to check the current machine. A data disk
can move between guests, but ELF programs and shared libraries must match
that machine. For example, a copy of `/bin/echo` saved on AArch64 still
needs an AArch64 guest. The interactive shell reports an invalid format
or wrong architecture for `ENOEXEC`. A missing command has a separate
diagnostic.

To check file exchange, start `zig build run -Darch=aarch64 -j1` and
use a new directory on the interactive data disk.

```sh
mkdir /data/arm-demo
echo shared > /data/arm-demo/message
cp /bin/echo /data/arm-demo/echo
/data/arm-demo/echo hello
poweroff
```

From the same host directory start `zig build run -Darch=x86_64 -j1`.
Read the message with `cat /data/arm-demo/message`. Running
`/data/arm-demo/echo hello` now reports the incompatible executable.
Run `/bin/echo hello` to use the current guest's binary.

## Static Linux programs

Run these commands in the Cater shell after `zig build run -Dprobes=true -j1`. The first prints `musl-test passed`. The pipeline and the final read should both print `hello Cater`.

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

The verification image includes a [musl C program](../../userspace/probes/linux/musl_test.c) and the target's pinned BusyBox 1.37.0 musl executable. Zig builds the probe and extracts BusyBox without Docker or a separate cross compiler. Plain `cp`, `cat` and `ls` still select the Cater tools. See [Linux compatibility](../userspace/overview.md#static-linux-programs) for the tested subset, dependency details and limitations.

## GNU programs

These commands use the target's glibc 2.41 loader and libraries.

```sh
getconf GNU_LIBC_VERSION
glibc-test
glibc-test --threads
glibc-test --processes
glibc-test --waitv
/usr/gnu/busybox sh -c "printf 'one\\ntwo\\n' | /usr/gnu/busybox wc -l"
```

Expect `glibc 2.41`, four pass messages and the line count `2`.
The [C probe](../../userspace/probes/linux/glibc_test.c) checks TLS, mutex owner
death, condition variables, barriers, a semaphore timeout, reader-writer
locks, fork isolation, child TLS and spawning an executable. The
[vector wait probe](../../userspace/probes/linux/futex_vector.c) covers requeue,
signal interruption, single completion and a shared word across fork.
The absolute BusyBox
path selects the GNU build. The default `busybox` command still uses
the static musl binary. See the [installed runtime](../userspace/overview.md#gnu-runtime)
for library and syscall limits.

## Dynamic Linux programs

Run these commands in the Cater shell to check shared libraries and try Alpine's dynamically linked BusyBox. In the second command, use `/lib/ld-musl-aarch64.so.1` on Arm and `/lib/ld-musl-x86_64.so.1` on x86-64.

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

[`threads`](../../userspace/apps/process/threads.zig) starts 1–16 workers with the [Cater SDK](../../userspace/sdk/thread.zig). It prints the process ID, each thread ID, its CPU and its affinity mask. On the default four-hart machine the last line reads `Joined 8 workers on 4 CPUs`.

Both Linux probes accept `--threads`, `--futex` and `--lifecycle`. The last check deliberately faults a child after another thread makes the page read-only. A warning for that child followed by `musl lifecycle passed` is expected. With a writable data disk, `musl-test --thread-mappings` checks concurrent page faults and writeback through a temporary file on `/data`. See [thread and futex support](../userspace/processes.md#threads-and-futexes) for limits.
