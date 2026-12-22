# Cater Userspace Isolation, CoW Memory & Dual Syscall Personalities

This specification documents Cater's Phase 2 hardware ring isolation (`riscv64` U-mode `SPP=0`), permanent `sstatus.SUM == 0` `usercopy` security model, Copy-on-Write (CoW) `AddressSpace`, ELF64 W^X executable loader, and dual coexisting syscall personalities (`posix_linux` and `cater_native`).

---

## 1. U-Mode Virtual Memory Layout

Except for a temporary shared image during `vfork`, each process has its own hardware page-table root (`hal.Mmu.createUserRoot`) that shares the kernel's upper-half top-level entries (`[256..512]`) while keeping lower-half entries (`[0..256]`) private per process. All user mappings sit strictly inside `[0x0000_0000_0001_0000, 0x0000_0040_0000_0000)` (256 GiB, canonical user space on both Sv39 and Sv48):

| Region | Virtual Range | Permissions | Purpose |
| :--- | :--- | :--- | :--- |
| Null Guard | `0x0000_0000_0000_0000` – `0x0000_0000_0000_FFFF` | Unmapped | Deterministic `SIGSEGV` on `NULL` pointer dereference |
| ELF `.text` | `0x0000_0000_0040_0000+` | `U, R, X` | Read+execute user code (`user/linker.ld` `PHDRS` `:text`) |
| ELF `.rodata` | Page-aligned above `.text` | `U, R` | Immutable constants (`:rodata`) |
| ELF `.data`/`.bss` | Page-aligned above `.rodata` | `U, R, W` | Writable globals (CoW across `fork`) |
| `brk` Heap | Above highest `PT_LOAD` (`alignUp(..., 4K)`) | `U, R, W` | Dynamic heap controlled via `SYS_brk` (214) |
| `mmap` / VMO Window | `0x0000_0010_0000_0000`+ | Per-VMA (W^X) | `mmap`, file-backed VMO mappings, and `vmo_map` |
| Stack Guard | Below the initial stack | Unmapped | Automatic mapping placement leaves at least one page below the largest stack |
| User Stack | Ends just below `0x0000_003F_FFF0_0000` | `U, R, W` | [Initial stack](#memory-limits) carrying the Linux RISC-V psABI frame, 64 KiB by default |
| Signal restorer | `user_stack_top + 4 KiB` | `U, R, X` | Dedicated page containing the HAL's `rt_sigreturn` stub |
| Kernel Higher Half | `>= 0xFFFF_8000_0000_0000` | `S-mode (U=0)` | HHDM, `kernelVmar`, kernel ELF (hardware-inaccessible from U-mode) |

---

## 2. Trap Vector `tp` Isolation & Interrupt Masking (`trap_entry.S`)

Because user programs freely control register `x4` (`tp`, used for user TLS in RISC-V psABI), Cater never trusts `tp` upon trapping from U-mode (`sstatus.SPP == 0`):

1. **Kernel-Stack-Top `tp` Save Slot**: Every thread reserves 16 bytes at the top of its 32 KiB kernel stack (`trap_stack_top = raw_stack_top - 16`, 16-byte aligned).
2. **Return to U-Mode (`.Lrestore_from_sp` / `riscvReturnToUser`)**:
   - Masks local interrupts (`csrci sstatus, 2`) and clears `SIE` in the written `sstatus` image (letting `sret` atomically restore `SIE <- SPIE`).
   - When `SPP == 0`, writes the **current hart's** live kernel `PerCpu` pointer into `560(sp)` (`trap_stack_top`), parks `sp + 560` into `sscratch`, restores user `x4` from `32(sp)` and user `sp` from `16(sp)`, and executes `sret`.
3. **Trap From U-Mode (`riscvTrapVector`)**:
   - Swaps `sp <-> sscratch` (`sp = trap_stack_top`), pushes the 560-byte `TrapFrame` (`560(sp) == trap_stack_top`), saves user `x4` to `32(sp)`, clears `sscratch = 0` for nested S-mode traps, and immediately reloads `ld tp, 560(sp)` before entering `riscvTrapDispatch`.
   - CPU-migration safe: whichever hart resumes the thread writes its own `PerCpu` pointer to `560(sp)` before `sret`.
4. **U-Mode Fault Containment**: Any unhandled synchronous exception originating with `from_user == true` (page fault, illegal instruction, breakpoint, bus error) logs the faulting PID, `scause`, `sepc`, and `stval`, and terminates **only** the offending process with POSIX signal status (`SIGSEGV=11`, `SIGILL=4`, `SIGTRAP=5`, `SIGBUS=7`) — never panicking the kernel.

---

The QEMU target requires RISC-V F and D for userspace. A U-mode trap saves all 32 floating-point registers and `fcsr` in the thread's trap frame, then clears `sstatus.FS` before calling Zig. A nested supervisor trap skips that bank. Returning to userspace restores the full bank even after migration. A fork duplicates it and an exec starts with zeros. Kernel compilation still disables floating-point and vector instructions outside the HAL assembly.

## 3. Permanent `sstatus.SUM == 0` `usercopy` & CoW Protocol

Cater keeps hardware `sstatus.SUM == 0` permanently in S-mode so accidental kernel dereferences of user pointers fault immediately in hardware.

- **Safe `usercopy` (`src/mm/usercopy.zig`)**:
  - `copyFromUser`, `copyToUser`, `copyStringFromUser`, `readUserValue`, and `writeUserValue` reject addresses outside `[user_va_min, user_va_max)` or overflowing `u64` with `error.BadUserPointer` (`-EFAULT`).
  - Page-by-page translation calls `AddressSpace.pinUserPageForCopy(page_va, is_write)`: under Rank-2 `AddressSpace.lock`, resolves writable CoW or demand-zero faults, verifies `PTE.U == 1` and `PTE.W == 1` (for writes — rejecting writes to `.rodata`/`.text` with `-EFAULT`!), pins the physical frame (`frame.incRef`), unlocks, copies through HHDM (`phys.toManyPtr(u8)`), and releases the pin (`frame.decRef`).
- **SMP-Safe Copy-on-Write (`src/mm/address_space.zig`)**:
  - `cloneCow()` demotes private writable leaf PTEs to read-only with RISC-V RSW bit 8 (`PteBits.cow`) in both parent and child, increments `PageFrame.ref_count`, and invalidates writable translations on sibling CPUs before releasing `AddressSpace.lock`.
  - On a write page fault (`handlePageFault`), if `frame.refCount(phys) == 1` (`.acquire` load synchronizing with any peer's `.acq_rel` `decRef`), the sole owner promotes the PTE to writable in place via `remap4k`. If `ref_count > 1`, Cater copies the 4 KiB page FIRST, atomically remaps the PTE to the new frame SECOND, and calls `frame.decRef(old_phys)` THIRD.

---

## 4. ELF64 W^X Loader & Linux RISC-V psABI Stack

`src/subsystems/proc/elf_loader.zig` validates 64-bit little-endian `EM_RISCV` (`ET_EXEC` / `ET_DYN`) binaries, strictly rejects any `PT_LOAD` segment with both `PF_W` and `PF_X` (`error.WxViolation` -> `-ENOEXEC`), maps segments with exact permissions, executes `hal.Cpu.syncInstructionCache()` (`fence.i`), sets `brk_base`, and populates the 16-byte-aligned initial user stack:

```text
High Address (user_stack_top)
  +------------------------------+
  | path, envp and argv strings  |
  +------------------------------+
  | 16-byte alignment padding    |
  +------------------------------+
  | auxv[] (AT_PHDR..AT_NULL)    |
  | envp[0..m], NULL             |
  | argv[0..n], NULL             |
  | argc                         |  <-- Initial U-mode `sp` (16-byte aligned)
  +------------------------------+
```

### Static Linux programs

[Try the shell commands](../README.md#static-linux-programs) with the ordinary boot image. Two static Linux executables share the initrd with [two dynamic programs](#dynamic-linux-programs) and the [Cater programs](../tools/artifacts.zig). Both enter through their own Linux startup code and use the standard Linux syscall numbers.

| Executable | Source and build | Exercised behavior |
| --- | --- | --- |
| `/bin/musl-test` | Zig 0.17.1 cross-compiles [a C program](../user/linux/musl_test.c) for `riscv64-linux-musl` and links it statically with musl's CRT. | `ET_EXEC`, argument and environment vectors, `getauxval`, initialized and zeroed TLS, heap, anonymous mappings, errno, signal masks, rounding modes, fork, exec and wait. |
| `/bin/busybox` | [BusyBox 1.37.0 musl](https://github.com/docker-library/busybox/tree/6cfd37926f21c6aab62861d803f1523a686a5490/latest-1/musl) for RISC-V 64. The [build manifest](../build.zig.zon) pins the Docker Library Git tree. | Self-relocating static `ET_DYN`, `echo`, `cat`, `ls -1`, `cp` and noninteractive `sh -c` using pipes, tarfs, ramfs and FAT32. |

[The initrd packer](../tools/mktar.zig) reads only the executable backing the hard-linked applets in `latest-1/musl/riscv64/rootfs.tar.gz`. It checks the file's SHA-256 before installing it as `bin/busybox`. The repository stores the dependency pin and no prebuilt executables. BusyBox is GPL-2.0-only. The [upstream source](https://busybox.net/downloads/busybox-1.37.0.tar.bz2) and [pinned build recipe](https://github.com/docker-library/busybox/blob/6cfd37926f21c6aab62861d803f1523a686a5490/latest-1/musl/Dockerfile.builder) describe this separate program.

#### Startup contract

The loader accepts a file-backed executable entry and a complete, readable, mapped program header table. It validates [the optional interpreter](#dynamic-linux-programs) and rejects W+X, incompatible page offsets, overlapping load pages, out-of-range segments and incomplete tables with `ENOEXEC` before replacing the old address space or closing descriptors. A PIE uses a fixed load bias of `0x400000`. The runtime locates `PT_TLS` through the program headers and initializes its own TLS and user `tp`.

The stack includes `AT_PHDR`, `AT_PHENT`, `AT_PHNUM`, `AT_PAGESZ`, `AT_BASE`, `AT_FLAGS`, `AT_ENTRY`, the real and effective user and group IDs, `AT_CLKTCK`, `AT_SECURE`, `AT_EXECFN` and `AT_NULL`. `AT_EXECFN` names the supplied path even when `argv[0]` is an alias. Each vector can contain up to 32 strings of up to 255 bytes excluding NUL. Oversized vectors and strings fail with `E2BIG`. When a device is available, `AT_RANDOM` points to a fresh 16-byte block on the new stack.

#### System calls used by the fixtures

- The first musl run reached `set_tid_address` and then faulted on an F/D instruction. The [trap frame](../src/hal/arch/riscv64/trap.zig) now carries user floating-point state. `gettid` and `set_tid_address` return the caller's TID, which equals the PID for the initial thread. `clone` accepts a fork with `SIGCHLD` and a zero stack, a [vfork child](#process-launch) or a [shared-resource thread](#threads-and-futexes).
- BusyBox queried IDs and previously attempted credential changes after missing ID calls. Real and effective UID and GID now match the single zero-valued identity in `stat` and the auxiliary vector. There are no credential changes or permission checks based on separate users. `umask` starts at `0022` and affects ramfs file and directory creation. FAT32 retains its fixed modes.
- `rt_sigprocmask` operates on an eight-byte kernel set, never blocks `SIGKILL` or `SIGSTOP`, and supports a null input to query the current mask. The creation and signal masks survive fork and exec. See [signal delivery](#signal-delivery) for disposition and wait semantics.
- musl and `ls` use `ioctl(TIOCGWINSZ)` for terminal detection. The [serial console](#terminal-control) starts at 80 columns and 24 rows. [Pseudoterminals](#pseudoterminals) have their own window sizes. Pipes, nonterminal devices and unknown requests return `ENOTTY`. A bad descriptor returns `EBADF`.
- BusyBox `cat` and `cp` can use [`sendfile` and range copies](#file-and-pipe-transfers). The Cater tools also exercise in-kernel transfers.

Suites 36–133 run on both boots of `zig build test-qemu`. The C probe also attempts eleven invalid ELF images while keeping an `O_CLOEXEC` file open. The parent checks exact output, failure diagnostics and exit status. The BusyBox suite copies an 8211-byte file, verifies it with Cater `cmp` on both boots, copies it back and verifies replacement by a shorter file. The host requires distinct save and restore markers and checks cleanup after recovery. Suite 38 runs `busybox sh -c` with external programs, a three-stage pipeline, append and input redirection, command substitution, a missing command, a background child and `trap`. Suite 39 runs the [musl signal checks](../user/linux/signals.c) and verifies isolation after a malformed signal return. Suite 40 checks [entropy and startup data](#entropy-and-startup-data) with and without a device. Suites 41 and 42 check dynamic linking and memory protections. Suites 43–46 run the same pthread, futex and lifecycle checks in both Linux probes, then verify freestanding threads and interruption of a blocked channel read.

### Dynamic Linux programs

The [interactive examples](../README.md#dynamic-linux-programs) use a RISC-V 64 musl interpreter. The [build manifest](../build.zig.zon) pins [Alpine 3.24.4](https://github.com/alpinelinux/docker-alpine/tree/0c9af76133a2dd9a31dedf3600e423087b29a879/riscv64). The initrd packer copies the two named regular files after checking their sizes and SHA-256 digests. It never follows rootfs links. The kernel has no build-time dependency on a host Linux loader.

| Guest path | Purpose |
| --- | --- |
| `/lib/ld-musl-riscv64.so.1` | Alpine musl 1.2.6-r3, the interpreter and C runtime. The initrd also includes the musl notice under `/etc/musl-COPYRIGHT`. |
| `/usr/bin/busybox` | Alpine BusyBox 1.37.0-r31. Guest tests run `echo`, `cat` and `sh -c` with a pipeline and a second dynamic program. |
| `/bin/dynamic-test` | A [Linux PIE](../user/linux/dynamic_test.c) built with Zig. It checks auxiliary vectors, relocation, TLS, protected RELRO data, symbol lookup and fork isolation. |
| `/lib/libcounter.so` | A [startup dependency](../user/linux/counter.c) with a constructor and thread-local state. |
| `/lib/libplugin.so` | A [runtime dependency](../user/linux/plugin.c) with TLS and multiple zero-filled pages. Tests cover `dlopen`, `dlsym`, `dlerror` and `dlclose`. |

The [ELF loader](../src/subsystems/proc/elf_loader.zig) maps the program and the interpreter in a new address space before replacing the calling image. The kernel accepts one absolute, NUL-terminated `PT_INTERP` path of at most 255 bytes excluding NUL. A missing path returns `ENOENT`. A malformed, repeated or nested interpreter, an out-of-range dynamic table or a table without a terminating entry returns `ENOEXEC`. The interpreter must be an `ET_DYN` image with its program headers at the expected offset. The HAL provides the machine identifier. The old process and close-on-exec descriptors survive validation errors.

[Dynamic linking](https://gabi.xinuos.com/elf/08-dynamic.html) starts at the interpreter entry. `AT_BASE` holds its load bias, 256 MiB below the mmap window. `AT_PHDR`, `AT_PHNUM`, `AT_PHENT`, `AT_ENTRY` and the initial program break refer to the main program. The [musl runtime linker](https://github.com/ifduyue/musl/blob/v1.2.6/ldso/dynlink.c) opens libraries, applies relocations, establishes TLS and requests read-only protection for RELRO. Static images retain an `AT_BASE` of zero. Fixed load biases provide no address randomization. Other runtime linkers are untested.

### Entropy and startup data

The [VirtIO entropy driver](vfs-and-drivers.md#8-virtio-entropy) supplies the bytes for [`getrandom`](https://man7.org/linux/man-pages/man2/getrandom.2.html), two read-only character devices and the [`AT_RANDOM` auxiliary vector entry](https://man7.org/linux/man-pages/man3/getauxval.3.html). A successful exec installs 16 fresh bytes at a 16-byte-aligned stack address. Fork inherits the current stack. The musl probe compares the blocks through a pipe without printing them.

- `cater.posix.getrandom(buf, flags)` returns a byte count or a negative errno. The default blocking mode collects small requests up to 256 bytes across refills. Large requests, interruptions after progress and device reads can return a short count. Callers must check the return value.
- `GRND_NONBLOCK` returns `EAGAIN` when the device is busy. `GRND_RANDOM` limits a call to 512 bytes. `GRND_INSECURE` still uses the same hardware. Combining the last two flags or passing unknown bits returns `EINVAL`, even for a zero-length request. A valid empty request succeeds without accessing memory.
- `/dev/random` and `/dev/urandom` share the hardware. Both support `read`, `ppoll` and `O_NONBLOCK`. Each open has independent status flags. Writable opens fail with `EACCES`. A failed transfer reports `EIO` and `POLLERR`. A wait without progress times out after three seconds. A signal can interrupt the wait.
- With no device, nonempty requests return `ENODEV`. Device nodes and `AT_RANDOM` are absent. Failure of an already attached source during startup fails the exec with `EIO`.

Use [the shell checks](../README.md#entropy) for the normal case. The second test boot limits QEMU to 127 bytes every 10 ms. The runner requires the matching device and guest markers. Run `zig build test-qemu -Dvirtio-rng=false` to exercise the absent-device path.

### Threads and futexes

A [process](../src/subsystems/proc/process.zig) owns the address space, file mappings, descriptor and capability tables, working directory, creation mask, signal dispositions and child list. Each [task](../src/subsystems/proc/task.zig) has a TID, kernel stack, user register state, signal mask, alternate stack, directed queue, robust-list head and clear-on-exit word. Up to 64 tasks can run or wait in one group. The scheduler assigns new threads in round-robin order across [allowed CPUs](#cpu-affinity). `getcpu` returns the current logical CPU and node zero.

- The [Linux clone interface](https://man7.org/linux/man-pages/man2/clone.2.html) accepts the shared VM, filesystem, descriptor, signal-handler and thread-group flags together. The RISC-V HAL installs the supplied stack and optional TLS pointer. TID stores complete before the new thread enters user mode. Unsupported sharing combinations return `EINVAL`.
- A fork from a worker creates one child thread with its own PID, the caller's mask and an independent copy-on-write address space. A successful exec stops the other tasks and waits for the [last context switches](concurrency-and-smp.md#thread-lifetime). The surviving thread takes the process ID. Failed image validation leaves the group intact.
- `exit` leaves the group running until its last thread exits. `exit_group` and unhandled fatal signals interrupt sibling waits. The parent receives one wait status. `set_tid_address` installs a 32-bit word for an exit-time zero store and wake. Exec discards that pointer.

The [futex queues](../src/subsystems/proc/futex.zig) support [compare and wait](https://man7.org/linux/man-pages/man2/FUTEX_WAIT.2const.html), bounded wakes, [bitsets](https://man7.org/linux/man-pages/man2/FUTEX_WAIT_BITSET.2const.html) and [conditional or unconditional requeue](https://man7.org/linux/man-pages/man2/FUTEX_CMP_REQUEUE.2const.html). Ordinary waits use relative time. Bitset waits use absolute monotonic deadlines by default. `FUTEX_CLOCK_REALTIME` selects an absolute [Unix deadline](#wall-clock-and-deadlines). Check the word again after waking. Mismatches return `EAGAIN`, expiry returns `ETIMEDOUT` and invalid alignment or a zero bitset returns `EINVAL`. The kernel handles non-PI [robust lists](https://man7.org/linux/man-pages/man2/set_robust_list.2.html) on exit and exec, examining at most 2048 links plus the pending entry. Priority inheritance, wake operations with arithmetic and `clone3` remain unsupported.

The [SDK](../user/lib/thread.zig) exposes `cater.Thread.start` and `join` for one owner. Keep the thread object and its argument at stable addresses until join completes. The worker returns a machine word. Its 64 KiB stack has a 4 KiB inaccessible guard. Freestanding workers use explicit arguments. The musl runtime supplies TLS to its own pthreads. Try the [shell commands](../README.md#threads) or inspect the [synchronization](../user/linux/threads.c), [futex](../user/linux/futex.c) and [lifecycle](../user/linux/lifecycle.c) checks.

### CPU affinity

The [Linux affinity calls](https://man7.org/linux/man-pages/man2/sched_setaffinity.2.html) address one live TID. Zero selects the caller. The initial task gets all online CPUs. A pthread, a fork or vfork child and a native spawn inherit the creating thread's effective mask. Exec preserves it. Cater has one user identity and up to 64 logical CPUs. No public TID names a kernel thread.

- `sched_setaffinity` takes a nonempty byte buffer. It zero-extends short masks, reads at most eight bytes and keeps the online subset. An empty effective set returns `EINVAL` and leaves the old mask intact.
- `sched_getaffinity` needs at least eight bytes and a multiple of eight. The raw call writes one 64-bit word and returns eight. The musl wrapper clears the rest of a larger `cpu_set_t`. Invalid buffers return `EFAULT` and missing tasks return `ESRCH`.
- A self update takes effect before the next user instruction. A remote update publishes the mask and requests a [handoff](concurrency-and-smp.md#cpu-migration) if necessary. The call can finish before the other thread moves. A blocked task keeps its deadline, wait queue or stopped state.
- The [SDK](../user/lib/posix.zig) exposes `getAffinity` and `setAffinity`. [`native.threads(pid, records)`](../user/lib/native.zig) takes one thread group snapshot, up to 64 records of 64 bytes. Zero selects the current PID. Each row includes PID, TID, owning CPU, scheduler state, policy, nice value, reset flag, mask, completed moves, user and system microseconds, and voluntary and involuntary switches. A zombie has no live members. A reaped PID returns `ESRCH`.

[`taskset` and `ps -L`](../README.md#cpu-affinity) use the same calls. As in [taskset(1)](https://man7.org/linux/man-pages/man1/taskset.1.html), `-c` enables CPU lists and `-p` operates on an existing task. `-a` visits a snapshot of the PID's threads. Concurrent exits can yield partial success. Kernel scheduling stays per CPU, with no work stealing or hotplug.

Suites 105–110 cover the [SDK and commands](../user/apps/affinity_tests.zig), the static BusyBox applet and both [musl probes](../user/linux/affinity.c). Run `--affinity`, `--migrate`, `--remote-affinity` or `--affinity-race` on a four-hart guest with the full mask. Concurrent tests follow directed CPU timers, floating-point state, TLS, waiting readers and clocks sampled while two controllers update one TID.

### Scheduling and priority

The [Linux scheduling interface](https://man7.org/linux/man-pages/man7/sched.7.html) addresses one live TID. Zero means the caller. Cater implements `SCHED_OTHER`, `SCHED_BATCH` and `SCHED_IDLE` with static priority zero. A [per-CPU scheduler](concurrency-and-smp.md#weighted-scheduling) accounts actual service. `sched_rr_get_interval` reports the nominal slice, 10–50 ms. FIFO and round-robin policies report priority ranges of 1–99. Invalid priorities give `EINVAL`. Valid FIFO, RR or deadline admission requests give `EPERM`.

[`getpriority` and `setpriority`](https://man7.org/linux/man-pages/man2/getpriority.2.html) select one thread, a process group or a real UID. Zero selects the caller, its group or its UID. UID 0 is the only user. A group query reports the lowest nice value. A group update changes eligible members and returns `EACCES` if any target denies a boost. The kernel clamps requests to −20 through 19 and returns `20 - nice` on a raw query. The [SDK](../user/lib/posix.zig) converts this back to a signed value through the output parameter of `getPriority`. A missing target gives `ESRCH`.

The [target's limit](#resource-limits) must allow a lower nice value or a move out of idle. Policy calls report `EPERM` on denial. Fork, new threads and native launch inherit policy and nice from the creating thread. The sticky `SCHED_RESET_ON_FORK` flag clears on the child and resets a negative nice value to zero. Exec preserves all settings. The new `policy`, `nice` and `reset_on_fork` fields occupy previously reserved bytes in each 64-byte native thread snapshot.

[`sched_getattr` and `sched_setattr`](https://man7.org/linux/man-pages/man2/sched_setattr.2.html) exchange a 56-byte [record](../src/abi/posix.zig). A 48-byte prefix is supported, including a zero input size for the setter. Larger records up to 4096 bytes require a zero extension on input. An invalid setter size or nonzero extension gives `E2BIG` and writes back 56 if possible. The getter clears the requested extension. Reset on fork, keep policy and keep parameters are supported. Unknown flags give `EINVAL`. Custom time slices give `EOPNOTSUPP`. Utilization clamps, privileged boosts and real-time scheduling remain open.

Suites 111–116 cover [SDK and command behavior](../user/apps/scheduling_tests.zig), BusyBox and [both musl builds](../user/linux/scheduling.c). Run `--sched`, `--sched-attr`, `--sched-life`, `--priority`, `--sched-threads` and `--sched-shares` with default settings. [`--sched-stats`](../README.md#scheduling-and-priority) prints two longer samples using thread CPU clocks. The controller on CPU 0 swaps the nice values of two continuously runnable workers on CPU 2. Neither worker yields or calls into the kernel during measurement.

### Process launch

Musl implements [`vfork`](https://man7.org/linux/man-pages/man2/vfork.2.html) and its spawn operations with `clone(CLONE_VM | CLONE_VFORK | SIGCHLD, stack, ...)`. The child gets a PID, descriptor table, handles, working directory reference and signal state of its own. It shares the parent's [process image](../src/subsystems/proc/image.zig) and file mappings. The caller waits for a successful exec or final exit. Sibling threads can keep running. A failed exec returns its error to the child, which still has to exec or exit. Only a successful replacement detaches the child from the borrowed image.

A nonzero stack must be 16-byte aligned with writable space below its top. Use `execve` or `_exit` immediately in a `vfork` child. Code that needs setup should use `posix_spawn`. The [launch checks](../user/linux/launch.c) exercise file actions, a changed directory, process groups, a signal mask, PATH lookup, execution failure, automatic reaping, shared file writeback and termination of the creator. Arbitrary combinations of shared resources and `clone3` remain unsupported.

### Wall clock and deadlines

The boot CPU maps an enabled [Goldfish clock](../src/drivers/system/goldfish_rtc.zig) using the device tree. Reading the low register latches the high word. The [RTC service](../src/subsystems/rtc.zig) serializes these reads. It releases its lock before calendar conversion and usercopy. The low and high words form a single nanosecond count as in [QEMU's device](https://github.com/qemu/qemu/blob/master/hw/rtc/goldfish_rtc.c).

The [clock origin](../src/ke/epoch.zig) subtracts elapsed microseconds from the first usable sample. The fallback is Limine's whole-second boot timestamp, which can be stale. If neither is available the origin is zero. The origin stays constant after bootstrap. `CLOCK_REALTIME`, [`gettimeofday`](https://man7.org/linux/man-pages/man2/gettimeofday.2.html), `/proc/stat` and UDP timestamps use this origin. The optional legacy timezone record is zeroed. `CLOCK_MONOTONIC` and `CLOCK_BOOTTIME` use elapsed time. Cater has no suspend accounting or system clock adjustment.

- Absolute [sleeps](https://man7.org/linux/man-pages/man2/clock_nanosleep.2.html) and futex bitset waits on the Unix clock subtract the origin and treat past dates as due. Relative waits use elapsed time.
- Absolute [POSIX timers](https://man7.org/linux/man-pages/man2/timer_settime.2.html) and [timer descriptors](https://man7.org/linux/man-pages/man2/timerfd_create.2.html) keep their original nanosecond deadline for overrun counts. Only the wake deadline is translated and rounded up to a scheduler microsecond. A nonzero time before boot can expire immediately. A zero initial value disarms.
- On hardware-backed boots, `/dev/rtc` and `/dev/rtc0` implement [`RTC_RD_TIME`](https://man7.org/linux/man-pages/man4/rtc.4.html). Request numbers use their low 32 bits. The [record](../src/abi/posix.zig) follows the [Linux RTC calendar](https://github.com/torvalds/linux/blob/master/drivers/rtc/lib.c) with a zero-based month and a one-based day of year. Alarm and write requests are unsupported.
- [`cater.datetime`](../user/lib/datetime.zig) parses and formats UTC years 1 through 9999, including negative Unix seconds. [`date`](../README.md#wall-clock) uses the system clock by default and samples the hardware with `--rtc`. The [clock probes](../user/linux/clock.c) cover both musl runtimes. Suites 150–155 also exercise the SDK, the installed commands and both BusyBox builds.

### CPU time and resource usage

The [clock interface](https://man7.org/linux/man-pages/man2/clock_gettime.2.html) reads [Unix and elapsed time](#wall-clock-and-deadlines) and scheduled CPU time at one-microsecond resolution. `CLOCK_PROCESS_CPUTIME_ID` sums the calling process's live and retired tasks. `CLOCK_THREAD_CPUTIME_ID` measures the caller alone. The negative IDs used by `clock_getcpuclockid` and `pthread_getcpuclockid` select visible process leaders or threads in the caller's group. Dynamic virtual clocks count user time, while profiling and scheduling clocks count both modes. Stale IDs give `EINVAL`. `clock_getres` accepts a null destination.

[`getrusage`](https://man7.org/linux/man-pages/man2/getrusage.2.html) accepts `RUSAGE_SELF`, `RUSAGE_THREAD` and `RUSAGE_CHILDREN`. [`times`](https://man7.org/linux/man-pages/man2/times.2.html) returns elapsed ticks since boot and optionally writes process and child ticks. Both `AT_CLKTCK` and the conversion use 100 ticks per second.

| Field | Cater measurement |
| --- | --- |
| `ru_utime` and `ru_stime` | User and kernel intervals while scheduled. A process retains its totals through exec. |
| `ru_maxrss` | Peak resident user page mappings in KiB, shared by the process's threads. Separate virtual aliases each count once. Child totals retain the largest peak. |
| `ru_minflt` and `ru_majflt` | Resolved user traps. A file page fetched from storage is major. Cached pages and CoW are minor. Kernel copies and eager mappings are excluded. |
| `ru_nvcsw` and `ru_nivcsw` | Actual switches while blocked and while runnable, respectively. Yielding to another runnable task counts in the latter group. |

Other fields are zero. The fourth argument of `wait4` and fifth argument of the raw `waitid` syscall accept the [Linux record](../src/abi/usage.zig). Stop, resume and `WNOWAIT` can return a snapshot. A `WNOHANG` miss leaves the usage buffer alone. Only the winning final wait charges the parent. The result includes descendants the child collected. `SIGCHLD` carries the child's own user and kernel ticks in signal and descriptor records.

Suites 80–85 cover both [musl runtimes](../user/linux/usage.c), SDK waits, concurrent collection, memory peaks through exec, [command timing](../README.md#cpu-time-and-resource-usage) and launch behavior. Suite 35 distinguishes disk misses from alias hits over two boots.

### Interval and POSIX timers

The [interval calls](https://man7.org/linux/man-pages/man2/setitimer.2.html) exchange a pair of timevals. A zero initial value or a null replacement disarms the timer. The SDK's `alarm` shares the real timer and rounds the previous remainder up to seconds.

| Selector | Clock | Signal |
| --- | --- | --- |
| `ITIMER_REAL` | Elapsed time | `SIGALRM` |
| `ITIMER_VIRTUAL` | User time across all threads | `SIGVTALRM` |
| `ITIMER_PROF` | User and kernel time across all threads | `SIGPROF` |

Each process can [create](https://man7.org/linux/man-pages/man2/timer_create.2.html) 16 POSIX timers. An exhausted table returns `EAGAIN`. Timers support the elapsed and CPU clocks above, including dynamic IDs. A fixed thread clock binds to the creator. A default event requests `SIGALRM` with the timer ID as its value. `SIGEV_NONE` allows queries without notification, `SIGEV_SIGNAL` targets the group and `SIGEV_THREAD_ID` targets one live member. Musl implements `SIGEV_THREAD` callbacks using a helper thread. A departing thread disables timers bound to its clock or TID. They remain deletable.

`timer_settime` accepts a relative or `TIMER_ABSTIME` initial value and a relative period. A past absolute deadline is serviced immediately. Scheduled notifications use a 100 Hz tick. Phase is preserved across missed periods. Standard signals coalesce. A pending `SI_TIMER` record carries a value, timer ID and [overrun count](https://man7.org/linux/man-pages/man2/timer_getoverrun.2.html) capped at `INT_MAX`. A handler, signal wait or successful `signalfd` read updates `timer_getoverrun`. Deletion withdraws pending records for that ID. Fork starts with no timers. Successful exec keeps the interval timers and removes POSIX timers and their queued notifications.

[CPU sleeps](https://man7.org/linux/man-pages/man2/clock_nanosleep.2.html) can wait for another thread or a process. A thread cannot sleep on its own thread clock (`EINVAL`). A process sleep needs other running threads to advance its clock. An interrupted relative wait reports remaining CPU time. See [timed commands](../README.md#timed-commands) for CPU budgets.

Suites 86–91 exercise [the SDK and commands](../user/apps/timer_tests.zig) and [both Linux probes](../user/linux/timers.c). Use `--itimer`, `--timers`, `--cpu-timers`, `--timer-life` and `--cpu-sleep` to repeat the libc checks.

### Resource limits

The [limit table](../src/subsystems/proc/limits.zig) belongs to the process. Threads share it. Fork and vfork copy the soft and hard limits, and exec preserves them. `getrlimit`, `setrlimit` and `prlimit64` use two 64-bit values. All bits set means unlimited. A PID of zero selects the caller. A thread ID selects its process. In Cater's single-user model a process may read any visible pair and change its own limits or a live direct child's. See the [Linux interface](https://man7.org/linux/man-pages/man2/getrlimit.2.html) and [command examples](../README.md#resource-limits).

A soft limit above the hard limit gives `EINVAL`. Raising the hard limit gives `EPERM`. `prlimit64` reads the replacement first, exchanges both values together and returns the previous pair. An invalid result pointer gives `EFAULT` after the exchange. Lowering a ceiling leaves existing resources intact.

| Resource | Enforcement |
| --- | --- |
| `NICE` | The soft limit starts at zero and the hard limit at 20. A boost to nice N needs at least `20 - N`. Leaving idle also requires permission for the old nice value. See [scheduling](#scheduling-and-priority). |
| `NOFILE` | The next descriptor number must be below the soft limit, initially 64. Duplicates, pipe ends, sockets and received descriptors share this rule. A new [local socket](https://man7.org/linux/man-pages/man7/unix.7.html) descriptor transfer fails with `ETOOMANYREFS` if the shared user's outstanding count already exceeds the sender's limit. Peeking leaves the references in flight. |
| `FSIZE` | Regular file writes, append, positional I/O, `sendfile`, `copy_file_range`, `splice` and growth by truncation use a byte ceiling. A crossing write can return a short count. Starting at the ceiling or growing beyond it by truncation gives `EFBIG` and `SIGXFSZ`. Shortening a file is allowed. |
| `CPU` | The 100 Hz timer checks CPU seconds across all threads. The soft limit delivers `SIGXCPU`, repeated once per additional consumed second. The hard limit delivers `SIGKILL` and takes precedence. Child clocks start from zero. |
| `NPROC` | The shared real UID accounts for live tasks, creations in progress and unreaped leaders. A new process or thread can fail with `EAGAIN`. |
| `SIGPENDING` | The shared real UID accounts for queued real-time signals and POSIX timer reservations. A pending timer signal consumes its existing reservation. Standard signals coalesce. Exhaustion gives `EAGAIN`. |

The last four limits in this table start unlimited. Three additional [memory limits](#memory-limits) control mapping growth and program launch. Fixed entries report unlimited for `RSS` and `RTTIME` and zero for `CORE`, `MEMLOCK`, `LOCKS`, `MSGQUEUE` and `RTPRIO`. Changing a fixed pair within its ceiling gives `EOPNOTSUPP`. Independent kernel capacities still apply.

The [vector operations](https://man7.org/linux/man-pages/man2/pwritev2.2.html) take up to 64 entries. Positional I/O leaves the cursor alone. The v2 calls accept an offset of -1 to use the cursor. `pwritev2` accepts `RWF_APPEND` or `RWF_NOAPPEND` to override the open description for one call. A regular file write gathers up to one page before locking the file. Larger requests can interleave between pages. The filesystem selects EOF and checks the ceiling under the same lock for each append.

Suites 92–98 cover [the SDK, prlimit and BusyBox](../user/apps/limit_tests.zig) and [both Linux runtimes](../user/linux/limits.c). Run `--limits`, `--fd-limits`, `--file-limits`, `--task-limits`, `--cpu-limits` and `--vector-files` to repeat the Linux checks. `--rights` also checks the in-flight count.

### Memory limits

`RLIMIT_AS` and `RLIMIT_DATA` start unlimited. `RLIMIT_STACK` starts at 64 KiB with a 1 MiB hard limit. The [Linux resource interface](https://man7.org/linux/man-pages/man2/getrlimit.2.html) takes bytes. Cater accounts for [whole pages](memory-management.md#mapping-budgets) and checks only increases in each category.

| Limit | What counts |
| --- | --- |
| `AS` | All mapped user addresses, including program and interpreter segments, the signal trampoline, initial stack, heap, protection guards, VMOs and reserved file ranges. Unmapped holes cost nothing. |
| `DATA` | Writable private segments, heap pages, writable private mappings and thread stacks allocated as ordinary writable memory. The initial stack, shared VMOs and shared mappings have separate treatment. |
| `STACK` | The initial stack of the next successful exec or native spawn. Cater reserves this many bytes rounded down to whole pages. The stack does not grow on demand. Changing the limit keeps the running stack intact. |

Over-budget `mmap` and `mprotect` calls return `ENOMEM`. A failed `brk` expansion returns the previous break. A failed fixed replacement preserves the original mappings. `fork` copies existing ranges even if a ceiling has been lowered. Each image owns its later changes. A `vfork` child uses its own limits against the shared address space until it replaces that image or exits.

Exec constructs a new image with its own accounting. Mapping failures return `ENOMEM`. A stack smaller than a page, or one unable to hold the startup strings, vectors and auxiliary data, returns `E2BIG`. The old image, sibling threads and close-on-exec descriptors survive a failed load. An application that needs more stack after startup can fault with `SIGSEGV`. Choose a larger stack **before** launching it.

The [SDK](../user/lib/native.zig) call `processMemory(pid, result)` returns five unsigned 64-bit byte counts in `ProcessMemory`. PID zero means the caller. Mapped, resident, private data and initial stack counts describe one image. Resident counts include shared pages once per mapping. Peak residency spans exec and matches the units of `ru_maxrss` after conversion to KiB. Zombies report only their peak. A missing PID returns `ESRCH`. [`ps -m`](../README.md#memory-limits) prints KiB and displays a dash if the task disappears after the process list was read.

Suites 99–104 check [native observations and launch](../user/apps/memory_tests.zig), [Linux mapping limits](../user/linux/memory.c) and both BusyBox shells. Run `--vm-limits`, `--vm-files`, `--vm-race` or `--vm-exec` with either musl probe. The file check needs a writable `/data` volume. The protection and stack checks intentionally fault a disposable child.

### System monitoring

[`cater.monitor`](../user/lib/monitor.zig) exposes machine totals and online CPU rows. The [native ABI](../src/abi/monitor.zig) uses byte and microsecond counters. The older `sys_info` call retains its original 48-byte layout. `system_stats` writes a 160-byte header, then up to 64 rows of 72 bytes each. A zero capacity does not access the row pointer. A short request still receives full totals. A bad destination returns `EFAULT` and an earlier copy may already have completed.

The [read-only system records](../src/subsystems/procfs/system.zig) use the same [measurement sources](concurrency-and-smp.md#system-accounting). Each open holds one immutable record, so a reader can split a line across calls or seek back after the workload changes.

| Path | Units and scope |
| --- | --- |
| [`/proc/stat`](https://man7.org/linux/man-pages/man5/proc_stat.5.html) | Aggregate and per-CPU rows in 100 Hz ticks. User, positive-nice user, kernel and idle time are disjoint. The aggregate converts summed microseconds to ticks once. `intr` counts timer, software and external entries. `ctxt` counts actual switches, `processes` counts new non-idle tasks including kernel workers, and `procs_running` includes ready and running tasks. |
| [`/proc/uptime`](https://man7.org/linux/man-pages/man5/proc_uptime.5.html) | Elapsed seconds followed by idle seconds summed over CPUs. The second value can exceed the first. |
| [`/proc/loadavg`](https://man7.org/linux/man-pages/man5/proc_loadavg.5.html) | One, five and fifteen minute averages, current runnable and live task counts, and the highest published user TID. The scheduler has no separate uninterruptible disk-wait state. Linux `sysinfo.loads` uses a scale of 65,536 per task. |
| [`/proc/meminfo`](https://man7.org/linux/man-pages/man5/proc_meminfo.5.html) | KiB of managed RAM, free pages, FAT32 mapping cache and active slab pages. `MemAvailable` conservatively reports immediately free frames. The cache counts each resident slot once across shared aliases. Slab excludes direct large allocations. |
| `/proc/interrupts` | Per-CPU counts for timer interrupts, IPIs and external trap entries, followed by a claim count for each [external source](vfs-and-drivers.md#interrupt-routing) and its registered devices. Several devices can share one source. |
| `/proc/cpuinfo` and `/proc/version` | Logical CPU numbers, hardware IDs, machine name, counter frequency and kernel release. The counter frequency is separate from the processor clock speed. |

`btime` is the Unix origin rounded down to whole seconds. IRQ duration, I/O wait, steal and guest times are not separately tracked. The counts for occupied file slots exclude anonymous memory and boot archive payloads. CPU rows are sampled in turn. Two opens can straddle an accounting update, and a task can migrate between CPU reads.

[`top`](../user/apps/top.zig) uses process clock deltas relative to elapsed time. Its `live` state covers sleeping and runnable processes. A multithreaded process can exceed 100% while each CPU row sums to 100% over a nonempty interval. Reports match previous measurements by PID or CPU ID. [`vmstat`](../user/apps/vmstat.zig) uses the measured interval for interrupt and switch rates, including time spent printing. Its first row covers time since boot. Memory reported by [`free`](../user/apps/free.zig) includes cached and slab memory within used bytes.

Suites 142–149 exercise [Linux readers](../user/linux/monitor.c), four pinned workers, load decay inputs, allocation pressure, file-cache reuse and eviction, task churn, [native copy boundaries](../user/apps/monitor_tests.zig) and both BusyBox builds. The [serial host test](../tools/terminal_script.zig) changes the live `top` display and exits before the session recorder starts.

### Process inspection

The read-only [procfs mount](vfs-and-drivers.md#2-mount-topology--filesystems) lists one directory per published PID. `self` resolves to the caller's PID. `thread-self` resolves to its `PID/task/TID` directory. Each live thread appears under `task`, including the leader. A numeric nonleader TID also works directly under `/proc` but stays out of the root listing. See the [thread directory conventions](https://man7.org/linux/man-pages/man5/proc_pid_task.5.html).

| Path relative to a process or task | Contents |
| --- | --- |
| `comm` and `cmdline` | A 15-byte name with control characters replaced and a final newline, or the original NUL-terminated argument strings including empty arguments. Fork inherits the image. Only a successful exec replaces it. Later edits to the user stack do not change this copy. |
| `stat` and `statm` | [52 fields](https://man7.org/linux/man-pages/man5/proc_pid_stat.5.html) with CPU and start times in 100 Hz ticks, virtual size in bytes and RSS in pages. `statm` uses pages throughout. Unmeasured counters, addresses, text and shared RSS fields are zero. Parse numeric fields after the final closing parenthesis. |
| `status` and `limits` | Identity, state, process group, session, task count, memory, signals, CPU mask and switch counts. `limits` gives soft and hard values for the [implemented resources](#resource-limits). |
| `cwd` and `exe` | Links to the working directory and executable. `AT_EXECFN` preserves the path used to invoke a program, which may itself have been a link. |
| `fd/N` and `fdinfo/N` | A [link to an open object](https://man7.org/linux/man-pages/man5/proc_pid_fd.5.html) and a [record](https://man7.org/linux/man-pages/man5/proc_pid_fdinfo.5.html) with byte position, octal flags including `O_CLOEXEC`, and inode. Pipes and sockets include the inode in their labels. Event descriptors identify their kind. |

A process record totals group CPU time. A task record uses the thread's own runtime, mask, placement and start time. Memory and descriptors belong to the process. An open file holds stable bytes for short reads, `pread64` and seeks. Path metadata advertises size zero until open. Directory numbers are captured at open and each subsequent path lookup checks the live object. Reopen to refresh. Separate opens can observe different instants. A zombie retains final statistics and an empty argument list until reaped. Its `cwd` and `exe` are unavailable.

[`cater.procfs`](../user/lib/procfs.zig) detects incomplete files and links. [`pfiles`](../user/apps/pfiles.zig) checks the inode after a verbose lookup and retries changes. A close and reopen of the same inode can still race this display. An unlinked file without a reverse path can have valid descriptor metadata and no printable path. Reopening a regular file through `fd/N` starts a fresh cursor. Anonymous streams, sockets and event objects reject reopen with `ENXIO`. Reopening a terminal invokes its device open rules, including slave locking and exclusive mode.

All processes share one user identity. Arguments and open files are visible to peers. There are no environment, full memory map, namespace or writable control files. Linux [`sysinfo`](https://man7.org/linux/man-pages/man2/sysinfo.2.html) reports uptime rounded up to seconds, live tasks and managed and free RAM in bytes. The [system statistics](#system-monitoring) also supply load averages. Swap and untracked memory classes read zero.

Suites 134–141 run [both musl builds](../user/linux/procfs.c), [SDK and command checks](../user/apps/proc_tests.zig), and both BusyBox builds. They cover retained snapshots, failed and successful exec, concurrent replacement, thread exit, `ps`, `lsof`, `pidof`, `pgrep`, `pstree` and `readlink`.

### Process groups and child waits

Try [`ps`, `setsid` and `timeout -g`](../README.md#process-groups-and-sessions). A process group identifies a job. Several jobs can share a session. Threads of one process share both IDs. The initial process leads its own group and session. A fork or Cater native spawn inherits both IDs. Exec preserves them.

- [`setpgid`](https://man7.org/linux/man-pages/man2/setpgid.2.html) moves the caller or its direct child to an existing group in the same session. A zero target selects the caller. A zero group selects the target's PID. A parent can move a forked child up to its first successful exec. It gets `EACCES` afterward. A native spawn starts with an image and already passed that boundary. A session leader cannot change groups.
- [`setsid`](https://man7.org/linux/man-pages/man2/setsid.2.html) starts a new session and group using the caller's PID. It returns `EPERM` if a group already has that ID. Use `getsid` and `getpgid` with zero for the caller or a positive process or live thread ID.
- [`kill`](https://man7.org/linux/man-pages/man2/kill.2.html) accepts a positive PID, zero for the current group, a number below -1 for a named group, or -1 for a broadcast excluding PID 1 and the caller. Cater has a single user identity. Signal zero probes existence. One successful target suffices. The SDK's `killpg` accepts zero or group IDs above one to avoid accidentally broadcasting. The default action of a fatal signal is blocked for PID 1.
- A stopped group that loses its last outside parent in the same session receives `SIGHUP` and then `SIGCONT`. Reparenting to PID 1 does not restore that relationship. A default terminal stop signal is ignored in an orphaned group. `SIGSTOP` still stops it.
- [`wait4` and `waitid`](https://man7.org/linux/man-pages/man2/wait.2.html) consider only children. For `wait4`, zero selects the caller's group as of syscall entry, numbers below -1 select a named group, -1 selects any child and a positive PID names one child. `waitid` accepts `P_PID`, `P_PGID` or `P_ALL` and requires at least one of `WEXITED`, `WSTOPPED` and `WCONTINUED`. `WNOWAIT` leaves the event for a later call. With `WNOHANG`, an eligible child without a matching transition returns a zeroed record. No eligible children gives `ECHILD`. The optional [resource record](#cpu-time-and-resource-usage) is available on either wait. PID descriptors remain unsupported.

The [native process list](../src/abi/native.zig) reports up to 64 running, stopped and unreaped processes. Each 52-byte record holds four IDs, a thread count, a state, a name length and a zero-padded 32-byte executable basename. The [viewer](../user/apps/ps.zig) sorts by PID and replaces terminal controls in names. The snapshot omits command arguments and environment strings.

Suites 70–75 exercise membership, orphaning, group delivery, concurrent waits, diagnostics and grouped deadlines. Repeat the [Linux probes](../user/linux/processes.c) using `musl-test` or `dynamic-test` with `--groups`, `--waitid` or `--job-signals`.

### Terminal control

The initial session controls `/dev/console`. Its members can also open `/dev/tty`. Fork and native spawn inherit the association and exec preserves it. `setsid` or a nonleader's `TIOCNOTTY` removes that process's association. Opening the alias then returns `ENXIO`. An eligible session leader may use [TIOCSCTTY](https://man7.org/linux/man-pages/man2/TIOCSCTTY.2const.html) on an unowned console. Stealing it from another session is unsupported. Leader exit or detachment clears the session's association, flushes input and sends `SIGHUP` then `SIGCONT` to the foreground group.

| [Linux control](../src/abi/terminal.zig) | Cater behavior |
| --- | --- |
| `TCGETS`, `TCSETS`, `TCSETSW`, `TCSETSF` | Copy the 36-byte kernel [termios](https://man7.org/linux/man-pages/man3/termios.3.html) record. Writes drain synchronously. The flushing variant drops pending input. Only line discipline zero is available. |
| `TCFLSH`, `TCSBRK`, `FIONREAD` | Validate the queue selector, support `tcdrain` and count readable bytes. An empty EOF mark wakes a reader without contributing a byte. |
| `TIOCGPGRP`, `TIOCSPGRP`, `TIOCGSID` | Query the controlling session or its [foreground group](https://man7.org/linux/man-pages/man3/tcsetpgrp.3.html). The new group must exist in that session. |
| `TIOCGWINSZ`, `TIOCSWINSZ` | Store the [window dimensions](https://man7.org/linux/man-pages/man2/TIOCGWINSZ.2const.html) in software. An actual change sends `SIGWINCH` to the foreground group. |

The [input discipline](../src/subsystems/tty/line.zig) holds 4096 entries shared by completed records and a partial line. Canonical input reserves space for a terminator. Reads stop at a line boundary, a configured EOF or the caller's byte limit. Editing supports UTF-8 character erase, word erase, line kill and literal input. The supported translation flags include `ICRNL`, `IGNCR`, `INLCR`, `ISTRIP` and output `OPOST|ONLCR`. Input, quit and suspend characters signal the current foreground group with `ISIG` enabled. They discard pending input unless `NOFLSH` is set. Baud and hardware control fields are descriptive. The serial console has no modem control, software flow control or automatic host window tracking.

| Noncanonical `VMIN` | `VTIME` in tenths of a second | Completion |
| --- | --- | --- |
| 0 | 0 | Immediately return the available bytes, including zero. |
| Positive | 0 | Wait for the smaller of `VMIN` and the request size. |
| 0 | Positive | Wait for the first byte or return zero at the deadline. |
| Positive | Positive | Wait for the first byte without a timer. Each further byte restarts the interval until the minimum or timeout. |

`O_NONBLOCK` returns queued bytes or `EAGAIN` when a wait would be needed. A background read sends `SIGTTIN` to its group. Blocking or ignoring that signal makes the read fail with `EIO`. A background mode change or foreground transfer sends `SIGTTOU`. The same rule applies to output when `TOSTOP` is set. Masked or ignored `SIGTTOU` permits the operation. An orphaned group gets `EIO` when a terminal stop would otherwise be required. Stops preserve the original monotonic deadline for [interrupted sleeps](https://man7.org/linux/man-pages/man2/restart_syscall.2.html). A caught signal can still interrupt a sleep and return the remaining time.

The [shell](../user/apps/shell_jobs.zig) blocks its control signals and watches a signal descriptor beside stdin. A shared [launch gate](../user/lib/job_gate.zig) keeps children from executing before both sides have joined the pipeline group and the foreground transfer has completed. Wait records belong to individual PIDs, including when a leader exits before another member. `timeout -g` can lend its terminal to its child group and reflect a stop to the supervising shell. Normal exits preserve deliberate changes made by `stty`.

musl resolves the device name through [readlinkat](https://man7.org/linux/man-pages/man2/readlink.2.html) on [`/proc/self/fd/N`](#process-inspection). The result is truncated to the output size without a trailing NUL. A retained vnode follows renames.

Suites 76–79 run both [Linux terminal probes](../user/linux/terminal.c), both BusyBox builds and a real [serial dialogue](../tools/terminal_script.zig). The host waits for each shell character echo before sending the next character. Silent and binary inputs use a separate 20 ms spacing. Each guest must acknowledge the expected sequence, restore the parent group and settings, and leave no waitable child. Try the [interactive examples](../README.md#terminal-and-shell-jobs).

### Pseudoterminals

A [Unix98 pseudoterminal](https://man7.org/linux/man-pages/man7/pty.7.html) has a master for a supervisor and a slave for the program. Opening `/dev/ptmx` creates a locked `/dev/pts/N`. A fresh slave starts in canonical mode with echo, `IXON` and a zero-sized window. A master write becomes input to the line discipline. Slave output and input echo return to the master. A caller can use [`openpty` or `forkpty`](https://man7.org/linux/man-pages/man3/openpty.3.html) with either bundled musl runtime.

| Operation | Behavior |
| --- | --- |
| `TIOCGPTN`, `TIOCSPTLCK`, `TIOCGPTLCK` | Query the index or change and inspect the open lock. Opening a locked slave returns `EIO`. Existing opens remain usable. |
| [`TIOCGPTPEER`](https://man7.org/linux/man-pages/man2/TIOCGPTPEER.2const.html) | Open the peer through a retained master. Supports access mode, `O_NOCTTY`, `O_NONBLOCK`, `O_CLOEXEC` and `O_LARGEFILE`. A full descriptor table returns `EMFILE` before opening the peer. |
| `TIOCEXCL`, `TIOCNXCL`, `TIOCGEXCL` | Set, clear or query slave exclusivity. New opens of an exclusive slave return `EBUSY`. |
| [`TIOCPKT`, `TIOCGPKT`](https://man7.org/linux/man-pages/man2/TIOCPKT.2const.html) | Master packet mode prefixes data with zero. Control reads return one status byte. Flush, stop, start and changes in default flow characters generate status. Pending control sets `POLLPRI` and wakes exceptional `select` and priority epoll interests. |
| `TCXONC`, `TIOCSIG` | Suspend or resume output, send a flow byte or inject `SIGINT`, `SIGQUIT` or `SIGTSTP` into the foreground group. With `IXON` enabled, unquoted stop and start bytes work even at input capacity. |
| `FIONREAD`, `TIOCOUTQ` | Read the available payload count, excluding packet tags, or the driver backlog. Transmission to the opposite queue is synchronous, so the latter reports zero. |

A session leader without a controlling terminal can acquire a readable, unowned slave on open. Use `O_NOCTTY` to suppress this and [`TIOCSCTTY`](https://man7.org/linux/man-pages/man2/TIOCSCTTY.2const.html) for explicit acquisition. Each `/dev/tty` open stays with that terminal across later detachment and reassignment. A master can inspect the peer session and foreground group and resize the window without joining the session. The [SDK](../user/lib/pty.zig) exposes `open`, `number`, `name`, `setLocked`, `resize`, `login` and `fork`. Use `fork` from a single-threaded launcher. It waits for the child to install standard descriptors before reporting success.

Each direction has 4096 slots. A full queue can cause a short write or `EAGAIN`. Output expansion never splits a CR LF pair. The master can drain remaining output after the last slave closes, then reads return `EIO` until the slave reopens. The final master close removes the numbered path, hangs up the session and wakes blocked readers and writers. Slaves then read EOF and writes return `EIO`. The system has one [device namespace](vfs-and-drivers.md#pseudoterminal-lifetime) with 16 pairs, no separate devpts mounts and no hardware modem control.

[Suites 117–125](../user/apps/pty_tests.zig) test the SDK, descriptor transfer, standard stream replacement, snapshots and a [BusyBox recording](../README.md#pseudoterminals). The [musl probes](../user/linux/pty.c) accept `--pty`, `--pty-control`, `--pty-session`, `--pty-jobs`, `--pty-packets`, `--pty-pressure`, `--pty-wait` and `--pty-pool`. Run the pool probe with no other pairs allocated. Interactive `sh` keeps Cater job control. `/bin/sh -c` invokes the pinned BusyBox shell with the original arguments and environment.

### Recording and playback

[`script`](../user/apps/script.zig) starts an interactive shell, a shell command with `-c` or an explicit program and arguments after `--`. It owns the master of a new controlling session. Run it in the foreground with standard streams open. `-e` returns the child's status, including 128 plus the signal number. Invalid options return 2, recorder errors return 125 and a failed exec returns 126 or 127 with `-e`.

The [relay](../user/apps/terminal_relay.zig) saves the outer terminal, passes its original modes and size to the slave and switches the outer terminal to raw mode. It polls the master, standard streams and a signal descriptor. A resize updates the peer and signals its foreground job. A stopped child causes the recorder to restore the outer terminal and stop itself. Foreground resume restores raw input and continues the child. Shell jobs support Ctrl+Z inside a recording. A directly launched session leader forms an orphaned group and ignores default job-control stops. `SIGSTOP` still works. The recorder forwards `SIGINT` and `SIGQUIT` to the inner foreground group. `SIGTERM` and `SIGHUP` also reach the session leader with a 500 ms grace period before escalation. The relay drains output queued at child exit even if other processes retain the slave.

Pipe input disables initial echo. At EOF the relay sends two enabled EOF characters in canonical mode so a final unterminated line and the subsequent empty read can both complete. A raw PTY has no input half-close. Give such applications an explicit end command. Echoed input appears in the output. There is no independent keystroke log.

[Transcripts](../user/apps/transcript.zig) hold only raw terminal output. Each classic [`script` timing record](https://man7.org/linux/man-pages/man1/script.1.html) contains elapsed seconds with six fractional digits, a space, the positive byte count and LF. The static BusyBox applets read and write this format. The recorder checks regular files and inode identities before truncation. Use a single writer. `-a` validates a supplied timing file before appending. On a failed block write, both files are truncated to their last complete offsets. `-f` syncs after each block. A crash between writes can still leave a mismatched pair.

[`scriptreplay`](../user/apps/scriptreplay.zig) checks all timing lines and cumulative lengths before playback. `--check` reports block count, bytes and original duration. Keep both files unchanged until replay finishes. The [divisor and delay cap](https://man7.org/linux/man-pages/man1/scriptreplay.1.html) apply to each interval. The player accumulates absolute monotonic deadlines and copies data in blocks of at most 4096 bytes. It accepts classic output-only timings up to 80 bytes per line. Multi-stream logs and terminal emulation remain outside this format.

[Suites 126–133](../user/apps/recording_tests.zig) include [scripted serial input](../tools/terminal_script.zig), a recording carried across two boots and [musl tests](../user/linux/recording.c) for resize, silent input, suspend and resume, binary streams, shutdown and file limits. See [shell examples](../README.md#recording-a-terminal-session).

### Signal delivery

Each process has a [signal state](../src/subsystems/proc/signals.zig) protected by the process table lock. Signals 1–31 coalesce, retaining the first sender. Signals 32–64 share 32 entries per queue. `SIGKILL` has priority, followed by directed signals and then process signals. Each queue orders eligible numbers lowest first and keeps FIFO order within a number. A full queue returns `EAGAIN`. Positive PID and TID targeting, signal zero probes and `SI_QUEUE` application values work. A process-directed signal selects one unmasked member. `tkill` and `tgkill` target one TID and the latter checks group membership. See [interval timers](#interval-and-posix-timers) for signal sources. Core dumps remain open.

- A fork copies dispositions, the mask and the alternate stack. The pending set starts empty. A successful exec keeps ignored dispositions, pending signals and the mask, resets caught handlers and disables the alternate stack.
- The [return hook](../src/subsystems/proc/signal_delivery.zig) runs after syscalls, resolved user faults and interrupts from U-mode. An unhandled synchronous exception terminates the faulting process. A handler receives the signal number, `siginfo_t` and a [RISC-V context](../src/hal/arch/riscv64/signal.zig) on a 16-byte aligned user stack. The frame includes the user PC, integer registers, floating-point state and saved mask. Signal return rebuilds privileged status from constants. An inaccessible or malformed return frame terminates the caller with `SIGSEGV`.
- `SA_ONSTACK`, `SA_SIGINFO`, `SA_NODEFER`, `SA_RESETHAND`, `SA_RESTART`, `SA_NOCLDSTOP` and `SA_NOCLDWAIT` are supported. A signal handler normally blocks its own signal and all signals in its action mask. The alternate stack must hold at least 2048 bytes. Its active range cannot be replaced during a handler.
- `wait4` accepts `WNOHANG`, `WUNTRACED` and `WCONTINUED`. An explicit `SIG_IGN` for `SIGCHLD` or `SA_NOCLDWAIT` sends exited children to the kernel reaper. With the default disposition the parent still collects status. `SIGSTOP` and `SIGCONT` suspend and resume user execution.
- An eligible signal interrupts pipe, console and channel I/O, socket waits, futexes, poll, sleep or child waits. `SA_RESTART` can replay a read, write, accept, single-message transfer, untimed futex wait or child wait with no committed result. Timed socket receives, poll and sleep return `EINTR`. Relative sleeps report the remaining time. Partial writes return their byte count. A broken write can deliver `SIGPIPE` alongside `EPIPE`. `MSG_NOSIGNAL` suppresses that notification on sends.

See the [Linux signal overview](https://man7.org/linux/man-pages/man7/signal.7.html) and [RISC-V context definition](https://github.com/torvalds/linux/blob/master/arch/riscv/include/uapi/asm/ucontext.h) for the upstream interfaces.

---

## 5. Dual Coexisting Syscall Personalities (`src/abi/`, `src/personalities/`)

`personalities.handleUserSyscall` advances `sepc += 4` prior to dispatch (ensuring `fork` children resume after `ecall` and `execve` can cleanly replace `sepc`), enables interrupts in thread context, and routes by `a7`:

### Linux RISC-V 64 POSIX Personality (`a7 < 0xCA7E_0000`, `src/personalities/posix.zig`)

| Syscall | ID (`a7`) | Description |
| :--- | :---: | :--- |
| `getcwd` / `chdir` / `fchdir` | `17` / `49` / `50` | Query the working directory or change it by path or descriptor |
| `eventfd2` | `19` | Open an [event counter or semaphore](#event-descriptors) |
| `epoll_create1` / `epoll_ctl` / `epoll_pwait` | `20` / `21` / `22` | Create, change or wait on an interest set |
| `dup` / `dup3` | `23` / `24` | Duplicate POSIX file descriptors with optional `O_CLOEXEC` |
| `fcntl` | `25` | Duplicate descriptors, control close-on-exec and change blocking mode, resize pipes and manage [record locks](#advisory-locks) |
| `inotify_init1` / `inotify_add_watch` / `inotify_rm_watch` | `26` / `27` / `28` | Open a [file notification queue](#file-notifications), add or update a watch, or remove one |
| `ioctl` | `29` | Read or change the [terminal session, foreground job, line modes and window](#terminal-control) or manage [pseudoterminals](#pseudoterminals), or read the [hardware clock](#wall-clock-and-deadlines) |
| `flock` | `32` | Acquire, convert or release a [whole-file lock](#advisory-locks) |
| `mkdirat` / `unlinkat` | `34` / `35` | Create or unlink files and empty directories on writable mounts |
| `truncate` / `ftruncate` | `45` / `46` | Resize a regular file by path or writable descriptor |
| `renameat2` | `276` | Move an entry within a writable mount |
| `getrandom` | `278` | Read [entropy](#entropy-and-startup-data) into a writable buffer |
| `fsync` / `fdatasync` | `82` / `83` | Flush file data and metadata through the block device |
| `msync` | `227` | Synchronize shared mappings with `MS_SYNC` |
| `mincore` | `232` | Query page presence in the calling address space |
| `openat` / `close` | `56` / `57` | Open VFS `FileObject` into `FdTable` / close descriptor |
| `pipe2` | `59` | Create connected POSIX anonymous pipe pair |
| `getdents64` | `61` | Read Linux `linux_dirent64` directory entries |
| `lseek` / `read` / `write` / `readv` / `writev` | `62` / `63` / `64` / `65` / `66` | File, pipe, socket and console I/O. Seek by byte on regular files or by entry on directories. |
| `pread64` / `pwrite64` | `67` / `68` | Use a supplied regular file offset without changing the file position |
| `preadv` / `pwritev` | `69` / `70` | Scatter or gather at a supplied offset |
| `sendfile` | `71` | Copy a regular file to an output descriptor with an optional input offset |
| `pselect6` / `ppoll` | `72` / `73` | Wait on descriptor sets or a poll array with a temporary signal mask |
| `signalfd4` | `74` | Open or update a [signal descriptor](#signal-descriptors) |
| `vmsplice` / `splice` / `tee` | `75` / `76` / `77` | Move or duplicate a [pipe prefix](#file-and-pipe-transfers) |
| `readlinkat` | `78` | Inspect a [procfs link](#process-inspection) relative to a directory descriptor or by absolute path |
| `fstatat` / `fstat` | `79` / `80` | Populate the 128-byte Linux [file record](#file-timestamps) |
| `timerfd_create` / `timerfd_settime` / `timerfd_gettime` | `85` / `86` / `87` | Open, arm, disarm or query a pollable timer |
| `utimensat` | `88` | [Set file times](#file-timestamps) by path or open descriptor |
| `exit` / `exit_group` | `93` / `94` | Terminate one task or the entire thread group |
| `waitid` | `95` | Inspect or consume [child transitions](#process-groups-and-child-waits) |
| `set_tid_address` | `96` | Register the exit-clear address and return the Linux thread ID |
| `futex` | `98` | Compare, wait, wake and requeue aligned words |
| `set_robust_list` / `get_robust_list` | `99` / `100` | Register or inspect a thread's robust mutex list within its group |
| `nanosleep` | `101` | Interruptible relative sleep |
| `getitimer` / `setitimer` | `102` / `103` | Query and replace [interval timers](#interval-and-posix-timers) |
| `timer_create` / `timer_gettime` / `timer_getoverrun` / `timer_settime` / `timer_delete` | `107`–`111` | Manage [POSIX timers](#interval-and-posix-timers) |
| `clock_gettime` / `clock_getres` / `clock_nanosleep` | `113`–`115` | Read, query and wait on [Unix](#wall-clock-and-deadlines), [elapsed and CPU clocks](#cpu-time-and-resource-usage) |
| `syslog` | `116` | Read [system logs](#system-logs), set the clear mark and control kernel console thresholds |
| `sched_setparam` / `sched_setscheduler` / `sched_getscheduler` / `sched_getparam` | `118`–`121` | Manage a task's [scheduling policy and parameters](#scheduling-and-priority) |
| `sched_setaffinity` / `sched_getaffinity` | `122` / `123` | Set or read the [allowed CPUs](#cpu-affinity) of one live task |
| `sched_yield` | `124` | Voluntarily yield CPU |
| `sched_get_priority_max` / `sched_get_priority_min` / `sched_rr_get_interval` | `125`–`127` | Query [priority ranges and nominal slices](#scheduling-and-priority) |
| `kill` / `tkill` / `tgkill` | `129`–`131` | Signal a process, process group or specific thread |
| `sigaltstack` / `rt_sigsuspend` | `132` / `133` | Manage the alternate stack or wait with a temporary mask |
| `rt_sigaction` / `rt_sigprocmask` | `134` / `135` | Query or update a disposition or the blocked set |
| `rt_sigpending` / `rt_sigtimedwait` | `136` / `137` | Query or consume pending signals |
| `rt_sigqueueinfo` / `rt_sigreturn` | `138` / `139` | Queue a value or restore a signal frame |
| `setpriority` / `getpriority` | `140` / `141` | Change or read [nice values](#scheduling-and-priority) |
| `times` | `153` | Elapsed, process and child ticks |
| `setpgid` / `getpgid` / `getsid` / `setsid` | `154`–`157` | Manage process groups and sessions |
| `uname` | `160` | Report `Cater 0.2.0 riscv64` system identification |
| `getrlimit` / `setrlimit` | `163` / `164` | Query or change a [resource limit](#resource-limits) |
| `getrusage` | `165` | Measure thread, process or collected child resources |
| `umask` | `166` | Exchange the process creation mask |
| `getcpu` | `168` | Query the caller's CPU and NUMA node |
| `gettimeofday` | `169` | Read [Unix time](#wall-clock-and-deadlines) and an optional UTC timezone record |
| `getuid` / `geteuid` / `getgid` / `getegid` | `174`–`177` | Query the single user and group identity |
| `getpid` / `getppid` / `gettid` | `172` / `173` / `178` | Process and thread identifiers |
| `sysinfo` | `179` | Read [uptime, load averages, task count and RAM](#system-monitoring) |
| `socket` | `198` | Create an IPv4 or [local socket](#named-local-sockets) with optional nonblocking I/O |
| `socketpair` | `199` | Create a connected [local socket pair](#local-socket-pairs) with optional nonblocking and close-on-exec flags |
| `bind` | `200` | Reserve an IPv4 port or bind a local name |
| `listen` / `accept` / `accept4` | `201` / `202` / `242` | Queue TCP or local connections and accept a new descriptor |
| `getsockname` / `getpeername` | `204` / `205` | Query IPv4 endpoints or counted local addresses |
| `setsockopt` / `getsockopt` | `208` / `209` | Manage socket timeouts and credentials or query type, domain, protocol, listener state and pending error |
| `connect` / `shutdown` | `203` / `210` | Select a peer or shut down one or both directions |
| `sendto` / `recvfrom` | `206` / `207` | Send or receive a connected stream prefix or one record |
| `sendmsg` / `recvmsg` | `211` / `212` | Gather or scatter data with UDP metadata or local file descriptors and credentials |
| `recvmmsg` / `sendmmsg` | `243` / `269` | Receive or send a batch of socket messages |
| `brk` / `munmap` / `mmap` | `214` / `215` / `222` | Dynamic heap, anonymous & file-backed W^X mappings |
| `mprotect` | `226` | Change a [private mapping](#file-mappings-and-writeback) under W^X |
| `clone` / `execve` / `wait4` | `220` / `221` / `260` | CoW `fork`, `vfork`, threads, ELF replacement and reaping with resource records |
| `rt_tgsigqueueinfo` | `240` | Queue a signal value for a specified thread of a process |
| `prlimit64` | `261` | Exchange a process's soft and hard limits |
| `sched_setattr` / `sched_getattr` | `274` / `275` | Set or read [extended scheduling attributes](#scheduling-and-priority) |
| `copy_file_range` | `285` | Copy between regular files with independent optional offsets |
| `preadv2` / `pwritev2` | `286` / `287` | Use [positional vectors](#resource-limits) with a cursor option and write append flags |
| `statx` | `291` | Read [extended metadata](#file-timestamps) and optional birth time |
| `epoll_pwait2` | `441` | Wait with a relative timespec and an optional signal mask |

### File and pipe transfers

The [SDK](../user/lib/posix.zig) exposes the Linux calls directly. Callers loop on short transfers. Each successful [transfer](../src/personalities/transfers.zig) accepts at most 4096 bytes. Non-null offsets are signed 64-bit values and must be writable. They advance by the accepted count with no change to the corresponding open description. A null offset selects the shared cursor for a regular file. A bad offset pointer fails before delivery. Concurrent unmapping during the final copy back can still produce `EFAULT` after data has moved.

| Call | Sources and destinations | Important cases |
| --- | --- | --- |
| [`copy_file_range`](https://man7.org/linux/man-pages/man2/copy_file_range.2.html) | Regular files including RAM and FAT32 | Flags must be zero. Append destinations return `EBADF`. For a shared inode, the entire range after EOF and file size clipping must be disjoint, including bytes beyond this call's buffer. |
| [`sendfile`](https://man7.org/linux/man-pages/man2/sendfile.2.html) | A regular input, optional input offset and writable destination | Self-copy, append and negative offsets fail with `EINVAL`. An output pipe can take a short prefix. |
| [`splice`](https://man7.org/linux/man-pages/man2/splice.2.html) | At least one anonymous pipe. The other end may be a different pipe, a regular file, `/dev/null`, `/dev/zero`, a local stream or TCP over IPv4 or IPv6. | Offsets on streams return `ESPIPE`. The input retains any unaccepted bytes. |
| [`tee`](https://man7.org/linux/man-pages/man2/tee.2.html) | Two distinct pipes | Duplicate a prefix and leave the input readable. The caller must arrange to consume that prefix before duplicating the next one. |
| [`vmsplice`](https://man7.org/linux/man-pages/man2/vmsplice.2.html) | Up to 64 vectors, with direction selected by the pipe end | Gather on the write end and scatter on the read end. Invalid payloads do not consume a reservation. |

`SPLICE_F_NONBLOCK` applies to a single call and leaves the descriptor flags intact. `SPLICE_F_MOVE`, `SPLICE_F_MORE` and `SPLICE_F_GIFT` are accepted as hints. All paths copy through bounded buffers. User pages remain owned by their mappings. Blocking calls honor interruptions and [signal restart rules](#signal-delivery). A broken output pipe can raise `SIGPIPE`. Regular file writes also observe [`RLIMIT_FSIZE`](#resource-limits).

Use `fcntl(F_GETPIPE_SZ)` or `fcntl(F_SETPIPE_SZ)` on either end to read or change the [shared pipe capacity](vfs-and-drivers.md#anonymous-pipes). The SDK provides `pipeCapacity` and `bytesAvailable`. The latter uses `ioctl(FIONREAD)`. `/proc/PID/fdinfo/N` reports `pipe-bytes` and `pipe-size` together. [Suites 217–228](../user/apps/transfer_tests.zig) include both [musl clients](../user/linux/transfers.c), independent and shared cursors, invalid vectors, socket backpressure, threaded resize and cross-boot comparisons.

### Advisory locks

The [SDK](../user/lib/posix.zig) provides `flock(fd, operation)` and `recordLock(fd, command, &lock)`. The latter passes the [32-byte RISC-V layout](../src/abi/posix.zig) to `fcntl`. The signed 64-bit start and length occupy offsets 8 and 16. The signed PID begins at offset 24. Set `l_pid` to zero on input for all OFD commands.

| Interface | Request | Ownership and conflicts |
| --- | --- | --- |
| [`flock`](https://man7.org/linux/man-pages/man2/flock.2.html) | `LOCK_SH`, `LOCK_EX` or `LOCK_UN`, optionally `LOCK_NB` | The open file description owns the whole file lock. Independent opens compete. A conversion can lose the previous grant even when the new request fails. |
| [Process record locks](https://man7.org/linux/man-pages/man2/F_SETLK.2const.html) | `F_GETLK`, `F_SETLK`, `F_SETLKW` | Threads of a process share all grants on an inode. Closing any descriptor for that inode releases them. A forked child starts without process grants. |
| OFD record locks | `F_OFD_GETLK`, `F_OFD_SETLK`, `F_OFD_SETLKW` | The description owns its ranges. Process and OFD locks conflict even in the same process. Separate descriptions are distinct owners. |

Description locks survive `dup`, fork and descriptor passing until unlocked or the last reference goes away. Close-on-exec and descriptor replacement apply the same release rules as close. All three forms support regular files and directories. Shared locks coexist, while a writer excludes other owners of overlapping bytes in its lock family. The kernel never enforces these locks on data access.

The [personality](../src/personalities/file_locks.zig) resolves `SEEK_SET`, `SEEK_CUR` and `SEEK_END` once. A positive length includes the starting byte. A negative length ends one byte before the start, and zero extends through future growth. A negative first byte gives `EINVAL`. Arithmetic beyond the representable offset gives `EOVERFLOW`. Reads require a readable descriptor and writes require a writable descriptor when setting a range. A query accepts either access mode and reports a conflicting absolute range, with PID `-1` for an OFD owner. A miss changes only `l_type` to `F_UNLCK`.

An immediate conflict returns `EAGAIN`. Blocking commands wait regardless of `O_NONBLOCK` and can return `EINTR` or restart after signal handling. Process wait cycles return `EDEADLK`. Whole-file and OFD requests have no cycle detection. A full [registry](vfs-and-drivers.md#advisory-locks) returns `ENOLCK`. No mandatory locks, leases or remote lock manager are implemented.

Suites 229–240 exercise the SDK, [commands](../README.md#advisory-locks), FAT32 across boots and [both musl clients](../user/linux/locks.c). They include queued descriptor rights, signal restart, concurrent close, six competing writers, exhausted split capacity and exit cleanup.

### System logs

The [Linux syslog syscall](https://man7.org/linux/man-pages/man2/syslog.2.html) and the [libc syslog API](https://man7.org/linux/man-pages/man3/syslog.3.html) use different transports. `cater.posix.klogctl` accesses kernel history. Musl `openlog` and `syslog` send AF_UNIX datagrams to a running receiver. [Start a receiver](../README.md#system-logs) before using `logger` without `-k`.

| Kernel interface | Position and lifetime |
| --- | --- |
| `/dev/kmsg` | A fresh open starts at the oldest retained entry. `dup`, `fork` and descriptor transfer share a position. Reopening a descriptor path creates a new reader. |
| `/proc/kmsg` and `klogctl(2, ...)` | All readers share a byte position in the classic stream. The first record can be split across reads. A later record waits if it does not fit. |
| `klogctl(3, ...)` and `klogctl(4, ...)` | Return the newest whole classic lines that fit after the clear mark. Action 4 advances that mark through the sampled end only after successful copyout. |
| `klogctl(5, ...)` | Advance the clear mark without discarding history or consuming classic bytes. |

Actions 0 and 1 succeed without changing state. Actions 6 and 7 silence ordinary console diagnostics and restore the previous threshold. Action 8 sets a threshold from 1 through 8. The console emits kernel messages below that number. Actions 9 and 10 report unread classic bytes and the maximum snapshot size in bytes. The [ABI](../src/abi/kmsg.zig) gives each operation a name.

One successful `read` or `readv` from [`/dev/kmsg`](https://github.com/torvalds/linux/blob/v6.18/Documentation/ABI/testing/dev-kmsg) returns one `priority,sequence,microseconds,flags;text` line. The flags field is currently `-`. `SEEK_SET`, `SEEK_DATA` and `SEEK_END` with offset zero select the oldest entry, the clear mark and the next future entry. Other offsets fail with `ESPIPE`. Unsupported origins fail with `ENXIO`. An undersized buffer gets `EINVAL` with the record still pending. Both streams reject positional reads and mappings. Nonblocking reads on an empty stream return `EAGAIN`. Blocking reads support signals and restart.

Readers may use poll or epoll. A reader overtaken by the ring observes `POLLIN | POLLERR | POLLPRI`. Its next read returns `EPIPE` and moves the cursor to the oldest remaining entry. The [SDK reader](../user/lib/logs.zig) reports `Overrun` and borrows its own buffer until the next read. `next(0)` drains, `next(null)` waits and a positive timeout is in nanoseconds.

Each write to `/dev/kmsg` accepts at most 960 input bytes and 960 escaped text bytes. One trailing newline is optional. A decimal priority in angle brackets selects the facility and severity. Missing or invalid prefixes use `user.warning`. The kernel reserves facility zero and maps attempted userspace writes to the user facility. Control bytes, backslashes and bytes outside printable ASCII are escaped. Applications cannot select a kernel console sink.

[Suites 257–272](../user/apps/log_tests.zig) exercise the commands, both BusyBox builds, FAT32 archives and [both musl clients](../user/linux/logs.c). They check partial classic reads, failed copyout, filtering, overrun, restart, four concurrent writers, shared readers, verified credentials and replacement sockets. The receiver runs in the foreground. Its optional count includes filtered datagrams. There is no automatic startup or remote forwarding.

### File notifications

The [inotify ABI](../src/abi/inotify.zig) uses Linux RISC-V syscall numbers 26–28. [`inotifyInit1`](../user/lib/posix.zig) accepts `O_NONBLOCK` and `O_CLOEXEC`. The returned read-only descriptor supports `dup`, fork, descriptor passing, `F_SETFL`, `FIONREAD`, `poll`, `select` and epoll. Aliases compete for the same stream. A separate open queue receives an independent copy.

Use `inotifyAddWatch(fd, path, mask)` to obtain a positive watch descriptor. Relative names use the caller's working directory. A second request for the same inode replaces its mask unless `IN_MASK_ADD` extends it or `IN_MASK_CREATE` rejects it with `EEXIST`. Combining the two, passing zero or specifying unknown bits returns `EINVAL`. Defined report bits are accepted on input for Linux compatibility. `IN_ONLYDIR` requires a directory, `IN_DONT_FOLLOW` stops before following the last link and `IN_EXCL_UNLINK` suppresses later activity on an unlinked child. `IN_ONESHOT` retires a watch after one match. `inotifyRmWatch(fd, wd)` removes it explicitly. Both paths queue `IN_IGNORED`. Unknown watch numbers return `EINVAL`.

Each [event](https://man7.org/linux/man-pages/man7/inotify.7.html) starts with a signed watch number and unsigned mask, cookie and name length, each 32 bits. The optional direct child name includes its terminator and zero padding to a multiple of 16 bytes. A watch on the subject itself reports no name. `read` and `readv` deliver whole records. If the first record does not fit, the call fails with `EINVAL`. A bad destination preserves the failed record. A caller may receive the successful prefix before the error. Empty nonblocking reads return `EAGAIN`. Blocking reads are interruptible. `FIONREAD` reports queued wire bytes.

The [SDK reader](../user/lib/notify.zig) owns a nonblocking, close-on-exec queue. `next(null)` waits indefinitely, `next(0)` drains without sleeping and a positive timeout uses a monotonic nanosecond budget. The borrowed name remains valid until the next call. Treat `IN_Q_OVERFLOW` as a request to rescan the underlying state. [`inotify` and `tail`](../README.md#file-notifications-and-log-following) demonstrate filtering and log rotation.

[Suites 241–256](../user/apps/notify_tests.zig) check the SDK, file transfers, FAT32 across boots, both BusyBox builds, command output, file truncation and replacement. [Both musl clients](../user/linux/notify.c) exercise record boundaries, scattered copy failures, epoll, descriptor lifetime, queue pressure, concurrent readers and signal restart.

### File timestamps

The [metadata personality](../src/personalities/file_metadata.zig) shares one retained target between lookup and the filesystem operation. `stat`, `fstat` and `fstatat` return signed seconds and normalized nanoseconds. [`statx`](https://man7.org/linux/man-pages/man2/statx.2.html) returns a 256-byte record. It reports `STATX_BASIC_STATS` and adds `STATX_BTIME` only for a known birth date. Unsupported extension fields are zero. The reserved request bit and simultaneous force-sync and cache-only flags return `EINVAL`. Local metadata is already in memory. Neither flag forces data writeback.

[`utimensat`](https://man7.org/linux/man-pages/man2/utimensat.2.html) copies and validates both times before mutation. A null pair selects the current instant for both fields. `UTIME_NOW` selects that sample for one field. `UTIME_OMIT` preserves a field. Two omissions succeed without lookup. Other nanosecond values must be in 0…999999999. A null path and zero flags implement `futimens` on an open file. An empty string and `AT_EMPTY_PATH` also select the descriptor. `AT_SYMLINK_NOFOLLOW` selects the link itself. Read-only trees reject updates with `EROFS`. Cater uses a single user identity.

The [SDK](../user/lib/posix.zig) exposes all three entry points. [`stat` and `touch`](../README.md#file-timestamps) can exchange values with BusyBox. [Suites 156–163](../user/apps/timestamp_tests.zig) check both [musl builds](../user/linux/file_times.c), failed requests, racing updates, mapped writes, recursive copies and a [FAT32 remount](vfs-and-drivers.md#file-times).

### Directory descriptors

Open a directory with `O_RDONLY | O_DIRECTORY`. The [SDK](../user/lib/posix.zig) accepts the resulting descriptor as the base for `openat`, `mkdirat`, `unlinkat`, `fstatat` and either side of `renameat2`. Each absolute path ignores its base. For a relative path, `AT_FDCWD` selects the calling process's working directory. Other bases must be open directories. An invalid descriptor gives `EBADF` and an ordinary file gives `ENOTDIR`.

`fchdir(fd)` pins the directory independently of the descriptor. Closing `fd` leaves the working directory in place. Fork inherits it and exec preserves it. After a directory or ancestor moves, `getcwd` reports the new spelling, and `..` follows the new parent. Each input path fits in 256 bytes including NUL. `getcwd` accepts paths up to 4096 bytes including NUL and returns that byte count. A short caller buffer gives `ERANGE`. Beyond the kernel limit, `getcwd` gives `ENAMETOOLONG` and relative operations remain available.

- `openat` with `O_CREAT | O_EXCL` rejects an existing name with `EEXIST`. An exhausted descriptor table returns `EMFILE` before creation or truncation.
- `fstatat(fd, "", &st, AT_EMPTY_PATH)` inspects the open object, including a regular file. With `AT_FDCWD` it inspects the working directory. `AT_SYMLINK_NOFOLLOW` is accepted. Cater currently has no symbolic links.
- `unlinkat` accepts zero for files or `AT_REMOVEDIR` for empty directories. Mount roots are protected. The final mutation component must be a name other than `.` or `..`.
- `getdents64` returns aligned records. A buffer too small for the next entry gives `EINVAL`. A failed user copy leaves the cursor unchanged. Duplicates and inherited descriptors share one cursor. `lseek(fd, 0, SEEK_SET)` rewinds it. `SEEK_CUR` reports or adjusts an entry index. Changes to the directory can reorder entries between reads.

The [directory iterator](../user/lib/directory.zig) validates record lengths, terminators and names before exposing a borrowed name. [File tools](../README.md#copying-and-comparing-trees) use a bounded walk with a separate iterator in each frame. The kernel only receives individual names below the starting directory.

### Moving files

The [SDK](../user/lib/posix.zig) implements `rename(old, new)` using `renameat2` with `AT_FDCWD` twice and flags zero. `RENAME_NOREPLACE` rejects an existing destination with `EEXIST`. Other flags return `EINVAL`. The [shell examples](../README.md#moving-and-editing-files) use the same calls.

A successful move retains the source inode, offset and any open views. A closed file or empty directory of the same type can be replaced. A busy destination or mount root returns `EBUSY`, a nonempty directory returns `ENOTEMPTY` and moving a directory inside itself returns `EINVAL`. Moving across mounts returns `EXDEV`. Both `/tmp` and `/data` support moves. FAT32 rejects an open replacement target. In `/tmp` an open regular file can be replaced and its old descriptors retain their original contents. Both mounts protect directories held open or used as working directories from removal or replacement.

### File mappings and writeback

Use a readable regular file, a nonzero length, a page-aligned byte offset and exactly one of `MAP_PRIVATE` and `MAP_SHARED`. `MAP_FIXED` is available for private mappings. Overwriting a shared file range fails with `EBUSY`.

- `MAP_PRIVATE` and native `file_as_vmo` make eager snapshots, including pending shared edits. Only the requested private pages are copied. The final partial page is zero-filled. Access to a whole page beyond the snapshot raises `SIGBUS`. A private store stays local and follows copy-on-write across `fork`. Resizing the original leaves a snapshot unchanged.
- `MAP_SHARED` on `/data` reserves the requested address range. The file interval must fit the 32-bit FAT32 offset space. Empty files and ranges extending beyond EOF are allowed. The [pager](memory-management.md#shared-file-pages) loads pages on first access from either userspace or a kernel user copy. Shared writes require `O_RDWR`. Shared executable views are rejected.

[`mprotect`](https://man7.org/linux/man-pages/man2/mprotect.2.html) checks a page-aligned private range before changing permissions. An unmapped gap returns `ENOMEM`, an invalid mask or alignment returns `EINVAL`, and writable executable pages or shared mappings return `EACCES`. `PROT_NONE` retains the underlying frames and rejects both user instructions and kernel copies. See [private page protections](memory-management.md#private-page-protections).

For shared mappings, independent opens, aliases and children share file contents. Descriptor reads see mapped stores. Descriptor writes and appends update resident pages. The mapping pins the file after `close`. Unlinking a mapped file or replacing it as a rename destination returns `EBUSY`.

#### Changing the file size

`truncate(path, bytes)` resizes an existing regular file on `/data` or `/tmp`. `ftruncate(fd, bytes)` requires a writable descriptor and preserves its position. A negative length or a read-only descriptor gives `EINVAL`. Sizes exceeding 32 bits give `EFBIG`. Insufficient FAT32 space gives `ENOSPC` and leaves the previous size intact. If a conflicting kernel copy still pins an affected page, retry after `EBUSY`.

A successful resize leaves the virtual range in place. Bytes after EOF in the last partial page read as zero initially. Stores there do not extend the file or survive growth. A user instruction touching a page wholly beyond EOF terminates the process with `SIGBUS`. A kernel user copy to or from that page reports `EFAULT`. Growth can make that same address usable again. It exposes zero-filled bytes even after a prior shrink. `O_TRUNC` applies the same rules.

#### Residency and writeback

`mincore(address, length, vector)` needs an aligned start, a positive length and one output byte per rounded page. Bit zero reports a present translation in the calling process. A cached page can still require a first fault in another alias or a forked child. A hole returns `ENOMEM`. The [shell probe](../README.md#resizing-and-probing-files) measures the page count before and after reading one byte.

- `msync(address, length, MS_SYNC)` uses a page-aligned address and a positive length. It rounds the end up, checks coverage and writes only file bytes in the selected pages. Holes return `ENOMEM`. Other flags return `EINVAL`. Private and anonymous ranges require no file writes.
- `fsync` and `fdatasync` both flush the whole file, required metadata and the device cache. Directory sync issues a device barrier. Synchronizing a pipe or console returns `EINVAL`.
- `munmap` writes overlapping shared pages before releasing them. Middle cuts preserve both remaining ranges and their file offsets. A writeback failure keeps the range mapped. A fixed anonymous mapping cannot silently replace a shared file range.
- `execve` flushes before switching images. Exit tries to flush writable views and logs errors. Use explicit sync to observe failures while the caller can still respond.

The shared cache holds at most 64 pages per file and writes modified bytes back before eviction. The [process table of mapped ranges](../src/subsystems/proc/file_mappings.zig) lives above the memory manager and performs disk I/O outside page-table locks. Writeback compares a stable page copy with disk contents. Applications must coordinate concurrent writers and sync calls. See [write ordering and failures](vfs-and-drivers.md#write-ordering-and-failures) for crash guarantees.

### Descriptor flags and readiness

The [SDK](../user/lib/posix.zig) exposes [`fcntl`](https://man7.org/linux/man-pages/man2/fcntl.2.html), [`ppoll`](https://man7.org/linux/man-pages/man2/poll.2.html) and a millisecond `poll` wrapper. The kernel uses the [generic Linux syscall numbers](https://github.com/torvalds/linux/blob/master/include/uapi/asm-generic/unistd.h). [`echod`](../user/apps/echod.zig) shows how a single process can serve multiple clients.

| Operation | Scope and effect |
| --- | --- |
| `F_GETFD`, `F_SETFD` | Inspect or set `FD_CLOEXEC` on just this descriptor. |
| `F_DUPFD`, `F_DUPFD_CLOEXEC` | Allocate the lowest free descriptor at or above the argument. Only the second command sets close-on-exec on the new descriptor. |
| `F_GETLK`, `F_SETLK`, `F_SETLKW` | Query, change or wait for [process record locks](#advisory-locks). |
| `F_OFD_GETLK`, `F_OFD_SETLK`, `F_OFD_SETLKW` | Use the same signed intervals with an open file description as the owner. |
| `F_GETPIPE_SZ`, `F_SETPIPE_SZ` | Inspect or resize a [pipe](#file-and-pipe-transfers) using either end. |
| `F_GETFL`, `F_SETFL` | Read file status flags or change `O_NONBLOCK` on a socket, pipe end, event descriptor or supported character device. Aliases from `dup` and `fork` see the same mode. The access mode stays fixed. The 64-bit ABI accepts the `O_LARGEFILE` bit supplied by musl without changing file behavior. Other mutable flags are unsupported. |

Each `PollFd` occupies eight bytes. Set `fd` and `events` before calling `ppoll(fds, timeout)`. The result counts entries with nonzero `revents`, including duplicate descriptors. The kernel ignores negative numbers, reports `POLLNVAL` for an invalid nonnegative descriptor and writes only `revents`. `POLLERR` and `POLLHUP` are reported even if omitted from `events`.

- `POLLIN` indicates a completed connection on a listener, data or EOF on a stream, or a queued UDP packet of any length. A pipe can report buffered data and a hangup together. Drain the bytes before closing.
- `POLLOUT` indicates write readiness. A TCP send may still be short. Keep the unsent suffix and wait for the next writable result. `POLLRDHUP` requests notification when the stream's read side shuts down.
- Regular files are always ready. The console checks the line discipline's committed input and its current readiness threshold without consuming bytes. Each pipe end reports its own buffer state and peer closure.

A null timeout waits indefinitely. A zero `Timespec` takes one snapshot. Positive timeouts use the monotonic clock and round up to microseconds. The SDK's `poll` accepts a negative millisecond count for an indefinite wait. Up to 64 entries are allowed. An optional eight-byte signal mask replaces the blocked set for the wait. On interruption the signal frame restores the original mask when the handler returns. The kernel [subscribes before sampling](concurrency-and-smp.md#io-waits-and-deadlines) and rescans on a matching event or deadline. Each scan reacquires the current file for each descriptor. No driver lock or descriptor reference spans the sleep. A readiness result can become stale if an alias consumes the data first.

Use `cater.native.ioStats(&stats)` around a call to measure the current thread. The 40-byte `IoStats` record has five cumulative `u64` fields. `scans` counts descriptor passes. `sleeps` counts actual I/O parks, including transport waits. `notifications` and `timeouts` count the winning wakeups. `avoided_sleeps` counts a notification or deadline observed just before parking. Other scheduling, timer interrupts and ordinary blocking pipe reads do not contribute. The [mixed echo server](../user/apps/muxd.zig) prints the sleep and wake totals at exit.

The [`pselect6` syscall](https://man7.org/linux/man-pages/man2/select.2.html) accepts an exclusive upper bound and separate read, write and exception sets. The SDK's `pselect` and musl's `select` use the same [wait path](../src/personalities/multiplex.zig) as `ppoll`. The kernel accepts bounds up to 1024 and copies only the necessary 64-bit words. Each selected fd below the bound must be open and below 64 or the call fails with `EBADF`. Empty sets work as timed waits. Readiness counts bits across all sets, so the same fd can count twice. Hangup wakes readers and errors wake both readers and writers. The exception set reports priority data.

The sixth argument points to a mask pointer and an eight-byte mask length. A null mask keeps the caller's current mask. The raw syscall attempts to write back the remaining relative time. The SDK preserves the supplied timespec. Interrupted waits restore the original mask on the signal return path, including when a handler runs.

### Signal descriptors

Block the required signals in each relevant thread before creating a [`signalfd`](https://man7.org/linux/man-pages/man2/signalfd.2.html). A process-directed signal can otherwise reach an unblocked thread. Use `cater.posix.signalfd(-1, &mask, flags)` to create a descriptor. Creation accepts `O_NONBLOCK` and `O_CLOEXEC`. Supplying an existing descriptor replaces its filter across duplicates without changing those flags. The filter excludes `SIGKILL` and `SIGSTOP`.

- `read` and `readv` return whole 128-byte records, up to 128 per call. Only the first record can block. An empty nonblocking read returns `EAGAIN`, a short buffer returns `EINVAL` and writes fail with `EBADF`. A copy fault preserves the undelivered signal. A completed prefix still counts. [`readSignals`](../user/lib/events.zig) returns a record count or a negative errno.
- Each read checks the current thread's pending queue, then the shared process queue. A duplicate, an inherited descriptor and a descriptor received through `SCM_RIGHTS` all use the reader's queues. An inherited epoll registration stays scoped to the process that added it. Register the descriptor in a new set in the child.
- [`queueSignal`](../user/lib/posix.zig) uses `rt_sigqueueinfo` or [`rt_tgsigqueueinfo`](https://man7.org/linux/man-pages/man2/rt_sigqueueinfo.2.html) for a process or a particular TID. Cater accepts `SI_QUEUE` and supplies the sender PID. Records expose the integer and pointer representations of the value, or the status for child transitions. Standard signals coalesce. Each queue holds 32 real-time records.

[Timed commands](../README.md#timed-commands) combine a blocked `SIGCHLD`, a signal descriptor, a monotonic timer and `pselect`. With `--cpu`, the parent binds a POSIX timer to the child's process clock before releasing its exec gate. The grace period still uses a monotonic deadline. The supervisor checks child status before waiting and again before processing an expired timer. The child restores the caller's signal mask and `SIGCHLD` disposition before [PATH lookup and exec](../user/lib/command.zig). A Cater app can receive the initial environment as an optional second argument to `main`.

Suites 63–69 run [musl probes](../user/linux/signal_files.c) for set conversion, record delivery, competing readers, lifetime, thread selection and signal forwarding. They also exercise SDK descriptor transfer, command output, timeout escalation and exit codes. Run `musl-test` or `dynamic-test` with `--pselect`, `--signalfd`, `--signalfd-life`, `--signalfd-threads` or `--timeout` to repeat individual Linux checks.

### Event descriptors

[Run the diagnostic](../README.md#event-descriptors) or try `musl-test --eventfd`, `dynamic-test --timerfd`, `musl-test --epoll` and `dynamic-test --epoll-wait`. The [two Linux probes](../user/linux/events.c) exercise the same interfaces. Suites 57–60 cover their behavior. Suites 61–62 cover [SDK](../user/lib/events.zig) descriptor transfer and the command.

#### Counters and timers

- [`eventfd`](https://man7.org/linux/man-pages/man2/eventfd.2.html) initializes a shared 64-bit counter from an unsigned 32-bit value. Write an eight-byte integer to add to it. The all-ones value is invalid. The largest stored value is one less than that. An increment that would exceed the limit waits for credit. Reads take the whole value or one unit with `EFD_SEMAPHORE`. A zero counter blocks a reader.
- [`timerfdCreate`](https://man7.org/linux/man-pages/man2/timerfd_create.2.html) opens a disarmed timer. Use `timerfdSettime` with an `ItimerSpec` holding the interval followed by the first expiration. Zero value disarms it. Zero interval requests one shot. `TFD_TIMER_ABSTIME` selects absolute deadlines. A read returns the accumulated expiration count. `timerfdGettime` reports the remaining time and interval without consuming ticks.
- `CLOCK_REALTIME` uses the [Unix origin](#wall-clock-and-deadlines). `CLOCK_MONOTONIC` and `CLOCK_BOOTTIME` use elapsed time. `TFD_TIMER_CANCEL_ON_SET` is accepted but cannot fire. The 100 Hz scheduler can deliver multiple expirations in one wake. The next deadline stays on the original schedule.
- Both sources accept `O_NONBLOCK` and `O_CLOEXEC`. The former changes blocked operations to `EAGAIN`. Reads require room for at least eight bytes. A failed output copy preserves the record. Use `cater.events.read` for either kind and `cater.events.signal` to increment a counter. Both return zero on success or a negative errno.

#### Poll sets

Use `epollCreate1` with zero or `O_CLOEXEC`. Pass [`epollCtl`](https://man7.org/linux/man-pages/man2/epoll_ctl.2.html) a target fd and an `EpollEvent` with event bits and a 64-bit caller token. RISC-V uses a 16-byte record with the token at offset eight. Add, modify or delete a subscription with `EPOLL_CTL_ADD`, `EPOLL_CTL_MOD` or `EPOLL_CTL_DEL`. Deletion ignores the event pointer.

The default delivers level-triggered events. `EPOLLET` reports new activity. Use nonblocking files and drain until `EAGAIN`. `EPOLLONESHOT` disables an interest after a successful delivery. Modify it to rearm it. Errors and hangups are reported even without an explicit request. `POLLRDHUP` requires an explicit request. `ppoll` on the set itself previews readability without consuming events.

[`epollWait`](https://man7.org/linux/man-pages/man2/epoll_wait.2.html) accepts milliseconds. Zero takes a snapshot and negative values wait indefinitely. `epollPwait` adds a temporary signal mask. `epollPwait2` uses a relative timespec or null for an indefinite wait. A successful prefix is returned if a later output record faults. A later call can retrieve the undelivered record.

| Case | Cater behavior |
| --- | --- |
| Descriptor reuse | [Interests](https://man7.org/linux/man-pages/man7/epoll.7.html) track the original number and open description. A duplicate may have its own token. The last reference removes all its interests. |
| Capacity | Each set supports 64 interests. A full set returns `ENOSPC`. Short output buffers rotate through ready slots. |
| Nesting | One outer set can watch inner sets. A self-reference fails with `EINVAL`. Cycles and deeper nesting fail with `ELOOP`. |
| Regular files | Registration fails with `EPERM`. The SDK wait set uses `poll` for redirected regular files. |
| Other flags | Exclusive wake and power management flags are unsupported. |

The [echo servers](../user/apps/echo_loop.zig) use `cater.events.WaitSet` with one slot per descriptor. Keep the same slot across waits. Call `remove` before closing or replacing an fd. The caller closes each watched file. Deinitializing the set closes only its own descriptor.

### Local socket pairs

Use [`socketpair`](https://man7.org/linux/man-pages/man2/socketpair.2.html) with `AF_UNIX`, protocol zero and a type below. Both descriptors refer to independent endpoints. Add `SOCK_NONBLOCK` or `SOCK_CLOEXEC` at creation. Both address queries return only the two-byte family for an unnamed pair. The [SDK](../user/lib/local.zig) and [`fdcat`](../README.md#local-sockets) show the complete exchange.

| Type | Data and boundaries |
| --- | --- |
| `SOCK_STREAM` | Each write can make up to 4096 bytes of progress. Reads may return a prefix. Send at least one payload byte with rights. The first consumed byte takes the rights. |
| `SOCK_DGRAM`, `SOCK_SEQPACKET` | Each send queues one record of 0–4096 bytes. Larger sends fail with `EMSGSIZE`. A short receive discards the suffix and reports `MSG_TRUNC`. Passing this flag on input returns the original record length. |

Each direction holds eight segments. A full queue applies backpressure. `O_NONBLOCK` and `MSG_DONTWAIT` return `EAGAIN` when an operation would wait. `SO_RCVTIMEO` and `SO_SNDTIMEO` use relative timevals. An interrupted timed wait returns `EINTR` even with `SA_RESTART`. Use `ppoll` to observe data, space, peer write shutdown (`POLLRDHUP`) and hangup. A closed read direction prevents further peer sends. Already buffered messages remain readable. Suppress `SIGPIPE` on a failed send with `MSG_NOSIGNAL`.

[Local control messages](https://man7.org/linux/man-pages/man7/unix.7.html) use `SOL_SOCKET`. [Message dispatch](../src/personalities/messages.zig) passes the following operations to the [control parser](../src/personalities/local_controls.zig) and [transport](../src/subsystems/net/local.zig).

- `SCM_RIGHTS` shares the same open file description, including its offset and status flags. Send up to 64 descriptors within 1024 bytes of control data. One invalid number fails the whole send. Cyclic socket references fail with `ELOOP`. Exceeding the 64-queue traversal bound gives `ENOBUFS`.
- `SO_PEERCRED` reports the peer identity at pair creation. Enable `SO_PASSCRED` to receive the actual sender's `SCM_CREDENTIALS` after a fork. Explicit credentials must match the caller's process ID and the single supported UID and GID, both zero. A mismatch gives `EPERM`.
- [`recvmsg`](https://man7.org/linux/man-pages/man2/recvmsg.2.html) emits credentials first. It installs only complete descriptor numbers that fit both the control buffer and the receiving table. `MSG_CTRUNC` signals any lost control data. `MSG_CMSG_CLOEXEC` sets close-on-exec on every received descriptor. Each successful `MSG_PEEK` returns fresh descriptors while preserving the message. Close them even when peeking.
- A failed copy to user memory cancels the descriptor reservations and leaves the message available for retry. A normal read without a control buffer consumes the corresponding rights. The SDK's `Received.close` releases all descriptors still owned by that result.

### Named local sockets

Open `socket(AF_UNIX, type, 0)` with any of the three [pair types](#local-socket-pairs). Both forms support descriptor passing and the same queue limits. See [Linux local addresses](https://man7.org/linux/man-pages/man7/unix.7.html), the [Cater SDK](../user/lib/local.zig) and [shell examples](../README.md#local-sockets).

| Address | Binding and lifetime |
| --- | --- |
| Family only | `getsockname` returns two bytes for an unnamed endpoint. A two-byte `bind` requests an abstract name with five hexadecimal digits. `SO_PASSCRED` also requests an automatic name on an unbound connect or datagram send. |
| Abstract | The first byte of `sun_path` is zero. The other 0–107 bytes count exactly, including embedded and trailing zeros. Names are scoped to the socket type and disappear on final close. The CLI writes an initial `@` for the first zero. |
| Pathname | Resolve absolute or relative paths from the caller's current directory. Only ramfs under `/tmp` supports socket inodes. An input pathname can fill all 108 bytes. Address queries include one terminating zero in the reported length, even if the output buffer is shorter. |

Pathnames use `S_IFSOCK`, `DT_SOCK` and mode `0777 & ~umask`. Opening such a path as a regular file returns `ENXIO`. Rename preserves its inode. Unlink removes the name while established connections and accepted files continue to work. A closed socket leaves a stale name until unlink. Binding a taken name gives `EADDRINUSE`. Connecting to a missing path gives `ENOENT`, a stale one gives `ECONNREFUSED`, and a mismatched socket type at a path gives `EPROTOTYPE`. Fat volumes cannot store socket nodes. Cater currently uses a single user and group and has no per-user access checks for socket paths.

For streams and sequenced packets, bind a name and call `listen`. The backlog is clamped to 1–64. A [connect](https://man7.org/linux/man-pages/man2/connect.2.html) to a full queue waits for space within `SO_SNDTIMEO` or returns `EAGAIN` if nonblocking. The client may send before acceptance. A listener becomes readable when a child is ready. [Accept](https://man7.org/linux/man-pages/man2/accept.2.html) uses the listener's nonblocking mode and receive timeout. A full descriptor table or invalid output address leaves the connection available. `accept4` can set `SOCK_NONBLOCK` and `SOCK_CLOEXEC` on the new descriptor. The child inherits the listener's timeouts and credential option at connection time. Peer credentials identify the listening and connecting processes. Shutting down the listener's read side retires pending connections. Accepted endpoints keep operating independently.

Datagrams can use per-message names with `sendto`, `sendmsg` or `sendmmsg`. A connected receiver filters senders by endpoint identity. Select `AF_UNSPEC` to disconnect a named datagram socket. Unnamed senders produce a zero-length source in `recvfrom` or `recvmsg`. A queued message retains its original source name even after the sender closes. Reusing a name cannot redirect a connected or blocked send to another process.

The SDK exposes `local.Address.abstract` and `local.Address.pathname`, `local.socket`, `bind`, `connect`, `accept`, `address`, `sendTo` and `Received.source`. Call `cater.posix.listen` or `cater.posix.disconnect` for family-independent operations. The single-use `fdcat --listen` command calls `cater.native.localUnlink` to remove its original path safely. If the path is relative, cleanup resolves it against the current directory. Manual cleanup may be necessary after termination by a signal.

### Network interfaces

Cater uses [stable names and indexes](../src/abi/net_link.zig) for [up to four Ethernet adapters and loopback](../README.md#multiple-network-interfaces). The [Linux interface queries](https://man7.org/linux/man-pages/man7/netdevice.7.html) accept a 40-byte `ifreq`. Use `SIOCGIFINDEX` and `SIOCGIFNAME` to convert a name or number. `SIOCGIFFLAGS`, `SIOCGIFMTU`, `SIOCGIFTXQLEN`, `SIOCGIFHWADDR`, `SIOCGIFADDR`, `SIOCGIFNETMASK` and `SIOCGIFBRDADDR` return current values. `SIOCGIFCONF` uses a 16-byte `ifconf`. A null buffer asks for the number of bytes needed. A short buffer gets only complete IPv4 records. An unknown interface returns `ENODEV`.

Use [`SO_BINDTODEVICE`](https://man7.org/linux/man-pages/man7/socket.7.html) with a name or `SO_BINDTOIFINDEX` with a 32-bit index on IPv4 and IPv6 datagram and stream sockets. Set the option before binding, joining a group or opening a connection. An empty name or zero index clears it. Once a port or membership exists the selection is fixed. Aliases refer to the same setting. Reading a name requires space for `IFNAMSIZ` and returns the length including NUL, or zero for automatic placement. [SDK calls](../user/lib/posix.zig) `bindInterface` and `boundInterface` use indexes. A packet selector, scoped destination and explicit device must agree. An invalid combination returns `EINVAL`.

[Network records](https://man7.org/linux/man-pages/man5/proc_pid_net.5.html) are available under `/proc/net`, `/proc/self/net` and the corresponding live process and task directories. Each open captures one [immutable sample](../src/subsystems/procfs/network.zig). Seeking to zero rereads the same sample. Reopen to refresh it. All tasks share the boot network.

| File | Contents |
| --- | --- |
| `dev` | [Interface statistics](https://docs.kernel.org/networking/statistics.html) in 16 columns. Ethernet bytes include frame headers. Loopback combines both IP families without link headers. Unmeasured error counters stay zero. |
| `if_inet6` | IPv6 address bytes, index, prefix length, scope and address flags in hexadecimal, followed by the interface name. |
| `route` | Direct IPv4 prefixes and default gateways. Destination, next hop and mask use network bytes read as native 32-bit integers. |
| `ipv6_route` | Loopback, link-local, advertised on-link prefixes and usable default routers. Addresses are 32 hexadecimal digits in network order. |
| `arp` | Each adapter's unexpired IPv4 next hop, hardware address and device name. |

### Linux route netlink

Use `socket(AF_NETLINK, SOCK_RAW | SOCK_CLOEXEC, NETLINK_ROUTE)` or `SOCK_DGRAM`. The [routing socket](../src/subsystems/net/netlink_socket.zig) supports kernel unicast and read-only discovery. A bind to port zero, a connect or the first send assigns a unique port ID, preferring the process ID. A port belongs to the open socket across `dup` and `fork`. Closing the last reference releases it and any queued replies. The kernel peer has port zero and no groups.

The [shared ABI](../src/abi/netlink.zig) follows the [Linux netlink envelope](https://man7.org/linux/man-pages/man7/netlink.7.html) and [routing messages](https://man7.org/linux/man-pages/man7/rtnetlink.7.html). Integer fields are native-endian except for IP address bytes. Start each message and attribute at a four-byte boundary. Set `NLM_F_REQUEST` and choose a sequence number. Use `NLM_F_DUMP` to enumerate a table. A one-byte family selector also works for dumps. Family zero includes both address families.

| Request | Single query | Returned data |
| --- | --- | --- |
| `RTM_GETLINK` | Index or `IFLA_IFNAME` | Hardware type, flags, name, address, broadcast, MTU, carrier, state, transmit queue length and 32/64-bit statistics |
| `RTM_GETADDR` | Address with optional index | IPv4, link-local IPv6, SLAAC and loopback addresses with masks, state and lifetimes |
| `RTM_GETROUTE` | Exact `RTA_DST` with optional `RTA_SRC` and `RTA_OIF` | Output device, preferred source, prefix length, table, gateway and metric when present |
| `RTM_GETNEIGH` | Destination and index | Current ARP peer or IPv6 neighbor state, router flag and MAC when resolved |

For a [multipart reply](https://docs.kernel.org/userspace-api/netlink/intro.html), match both sequence and local port ID and drain `NLM_F_MULTI` records through `NLMSG_DONE`. A command error arrives as `NLMSG_ERROR` with a negative errno and the original request. A successful acknowledged single request has error value zero. Link, address, route and neighbor changes and group subscriptions return `EPERM`. There is no user-to-user delivery, policy routing or asynchronous change feed.

A send accepts up to 1024 bytes of complete messages. Malformed envelopes fail with `EINVAL` and oversized sends with `EMSGSIZE`. Each socket queues four transactions. Each transaction fits 6144 bytes and 32 datagrams. Capacity failure returns `ENOBUFS` without queuing a partial transaction. A 2048-byte receive buffer holds any one datagram. A shorter receive discards its unread tail unless `MSG_PEEK` is set. `MSG_TRUNC` can request the full length. A failed copy leaves the datagram available. Readiness, nonblocking I/O, `SO_RCVTIMEO`, vectors and message batches use the same queue.

[Static and dynamic musl](../user/linux/netlink.c) use this interface for `if_nameindex` and `getifaddrs`. The [Cater SDK](../user/lib/routes.zig) exposes `routes.list(family, index, out)` and `routes.lookup(destination, index)`. Zero selects the automatic interface or all interfaces for a list. The [command examples](../README.md#route-queries) compare `netinfo -r` with BusyBox `ip`.

### Local IPv4 addresses

Use `127.0.0.1` or `localhost` to reach services inside Cater. The SDK resolves `localhost` directly and musl reads `/etc/hosts`. [Local routes](vfs-and-drivers.md#ipv4-loopback) work before DHCP and without a NIC. A missing Ethernet device makes `net_info` and `net_config` return `-ENODEV`. The separate `loopback_info` snapshot always uses a 48-byte `LoopbackInfo` with six 64-bit counters for packets, bytes, ICMP, UDP, TCP and routing drops.

A [local address](https://man7.org/linux/man-pages/man7/ip.7.html) and a port form a binding. Distinct explicit addresses can share a port. A wildcard bind reserves that port across all local addresses. A wildcard active open selects `127.0.0.1` for loopback destinations and the assigned Ethernet address otherwise. Binding a loopback source restricts sends to local routes. A socket accepted on a wildcard listener reports the actual destination, including an alias. See [examples](../README.md#ipv4-loopback).

### IPv4 stream sockets

The [POSIX SDK](../user/lib/posix.zig) supports blocking and nonblocking IPv4 TCP clients and [servers](#tcp-listeners). The syscall numbers follow the [Linux generic syscall table](https://github.com/torvalds/linux/blob/master/include/uapi/asm-generic/unistd.h). See [httpget](../user/apps/httpget.zig) for a complete caller.

1. Call [`socket`](https://man7.org/linux/man-pages/man2/socket.2.html) with `AF_INET`, `SOCK_STREAM` and protocol `0` or `IPPROTO_TCP`. Add `SOCK_CLOEXEC` to close this descriptor on a successful `execve`. Add `SOCK_NONBLOCK` to enable [nonblocking I/O](#descriptor-flags-and-readiness).
2. Build the peer with `SockAddrIn.init(address, port)` and pass its address to [`connect`](https://man7.org/linux/man-pages/man2/connect.2.html). Both constructor inputs use host byte order. The 16-byte [IPv4 address structure](https://man7.org/linux/man-pages/man7/ip.7.html) contains a native-endian family, a big-endian port and address, and eight padding bytes. The raw syscall copies 16 to 128 bytes and decodes the first 16.
3. Use `read`, `write` and `writev`. Retry short writes from the first unsent byte, even within a vector. A failed receive copy returns `EFAULT` and leaves the bytes queued for retry. A zero-byte result from a nonempty read indicates EOF.
4. [`shutdown`](https://man7.org/linux/man-pages/man2/shutdown.2.html) affects every descriptor sharing the connection. `SHUT_WR` sends FIN and permits further reads. Later writes fail with `EPIPE`. `SHUT_RD` discards queued input and makes subsequent reads return EOF. `SHUT_RDWR` applies both operations. Close each descriptor with `close`.

For a nonblocking [`connect`](https://man7.org/linux/man-pages/man2/connect.2.html), `EINPROGRESS` means the kernel started the open. Wait for `POLLOUT` or an error and then read `SO_ERROR`. A successful open reports zero. A failed open reports a positive errno. Close the failed socket before retrying with a new one. Closing a pending connection cancels it.

A nonblocking read with no data and no EOF returns `EAGAIN`. A socket `write` returns the number of bytes the kernel retained for transmission. One call accepts at most 4096 bytes across up to eight segments. Earlier unacknowledged data can coexist with new writes while the send ring, peer window and congestion window allow progress. A blocking write waits for that credit. A nonblocking write with no credit returns `EAGAIN`. Wait for `POLLOUT` and retry the unsent suffix. `SHUT_WR` queues FIN after the last data acknowledgment. The receive direction remains open.

`dup`, `dup3` and `fork` share one open file description. Close-on-exec belongs to each descriptor individually. The final file reference releases the [TCP stream](vfs-and-drivers.md#tcp-client). `fstat` reports `S_IFSOCK`. Seeking returns `ESPIPE` and file-backed `mmap` returns `ENODEV`.

The interface supports up to 16 TCP flows across native clients, POSIX clients and inbound connections. Unconnected sockets use no slots. A full table returns `ENOBUFS` and the same descriptor can retry after a slot becomes available. Repeating `connect` on a connected socket returns `EISCONN`. A second attempt during an active open returns `EALREADY`. An unconnected read or shutdown returns `ENOTCONN`, and an unconnected write returns `EPIPE`. `connect` and `shutdown` distinguish a closed descriptor (`EBADF`) from an open file of another kind (`ENOTSOCK`).

#### Stream messages

`send` and `recv` in the [SDK](../user/lib/posix.zig) use `sendto` and `recvfrom` with null address arguments. TCP already has a peer. A supplied send destination with nonzero length returns `EISCONN`. The output source length is zero. `MSG_DONTWAIT` applies only to this call, including through aliases. Sends accept `MSG_NOSIGNAL` to report `EPIPE` without delivering `SIGPIPE`. Receives accept `MSG_PEEK` to inspect the current prefix without consuming it or granting window credit.

`sendmsg` and `recvmsg` use the same `MsgHdr` and 64-vector bound as UDP. A TCP call may stop anywhere in a vector, including at the end of the contiguous receive ring span. A send gathers at most 4096 bytes. A receive publishes the payload and all result fields before consuming bytes. A bad destination can leave partial copies in user memory, but a retry still sees the original bytes. A successful TCP receive clears the source length, control length and flags. Unsupported flags and outgoing ancillary data return `EOPNOTSUPP`.

For `sendmmsg` and `recvmmsg`, up to 64 entries share one retained socket. The return value counts entries. Check `msg_len` for the byte count of each. A short send ends the batch, so resume at the unsent suffix of its final entry before sending later entries. A receive batch uses one relative deadline. `MSG_WAITFORONE` switches to nonblocking mode after the first result. A zero-length stream result ends the batch after publishing that entry. With nonempty buffers this denotes EOF. TCP preserves byte order and has no message boundaries.

### TCP listeners

The [echo server](../user/apps/echod.zig) demonstrates the complete passive open path. The syscall numbers follow the [Linux generic table](https://github.com/torvalds/linux/blob/master/include/uapi/asm-generic/unistd.h). The SDK uses the same `SockAddrIn` representation for active and passive opens.

1. Open `socket(AF_INET, SOCK_STREAM, 0)`. Use `bind` to select a local IPv4 address or `INADDR_ANY`. Port zero requests an ephemeral port. A nonlocal address returns `EADDRNOTAVAIL` and a conflicting binding returns `EADDRINUSE`. TCP and UDP have separate port spaces. A client can also bind before `connect`.
2. Call `listen(fd, backlog)`. An unbound socket gets an ephemeral port automatically. Cater supports eight explicit TCP bindings and clamps the queue limit to 1–16. A new limit leaves existing children queued. Use `getsockname` to discover the port.
3. Call [`accept` or `accept4`](https://man7.org/linux/man-pages/man2/accept.2.html) to get a new socket for the oldest completed handshake. Pass a null peer pointer to omit the address. Otherwise supply a 32-bit length pointer as for `getpeername`. `accept4` accepts any combination of `SOCK_NONBLOCK` and `SOCK_CLOEXEC`, including zero. The listener's blocking mode controls the wait. Plain `accept` always returns a blocking child. Other flags return `EINVAL`. Each accepted file inherits the receive timeout. Close-on-exec is set only when requested on the accepted descriptor.
4. Use ordinary stream I/O on each child. Closing the last listener reference discards pending handshakes and unaccepted children. Already accepted streams continue to work and the server port can be rebound.

An empty nonblocking listener returns `EAGAIN` immediately. On a blocking listener `SO_RCVTIMEO` controls the wait for a connection. Expiry returns `EAGAIN`. A full descriptor table returns `EMFILE` before dequeue. The kernel reserves an invisible descriptor before waiting and publishes it after copying the optional peer address. A failed address copy releases the new file and reservation. A datagram socket cannot listen or accept (`EOPNOTSUPP`).

### Socket addresses and options

`getsockname` returns the local address and port of a TCP or UDP socket. Both fields are zero before a TCP bind or open. `getpeername` returns the remote TCP or UDP endpoint or `ENOTCONN` for an unconnected socket. Both syscalls accept a `SockAddrIn` buffer and a pointer to its 32-bit capacity. A short buffer receives a prefix and the returned length is still 16.

The common [socket options](https://man7.org/linux/man-pages/man7/socket.7.html) use `SOL_SOCKET`. UDP also supports [IP-level options](#udp-control-messages). `getsockopt` returns the actual number of bytes copied. Unknown options and attempts to set `SO_TYPE`, `SO_ERROR` or `SO_ACCEPTCONN` return `ENOPROTOOPT`.

| Option | Value | Behavior |
| --- | --- | --- |
| `SO_TYPE` | 32-bit integer | Read-only `SOCK_STREAM` or `SOCK_DGRAM` |
| `SO_ERROR` | 32-bit integer | Read and clear the pending TCP error or UDP port refusal shared by all aliases. A failed user copy preserves the error for retry. |
| `SO_ACCEPTCONN` | 32-bit integer | Read-only, 1 for a listening socket and 0 otherwise |
| `SO_RCVTIMEO` | 16-byte `Timeval` | Seconds and microseconds as signed 64-bit integers. Defaults to eight seconds for TCP and one second for UDP. Zero disables the receive deadline. |

`setReceiveTimeout(fd, us)` accepts microseconds. Each receive samples the shared socket setting at entry, including reads through duplicated or inherited descriptors. An idle read returns `EAGAIN` on expiry and can be retried. The transport has separate handshake and retransmission deadlines. A terminal TCP timeout returns `ETIMEDOUT`.

### IPv6 stream sockets

Use `socket(AF_INET6, SOCK_STREAM | SOCK_CLOEXEC, IPPROTO_TCP)` or protocol zero. Stream calls accept the same [address layout](#ipv6-datagram-sockets) as UDP. Bind to `::` for all local IPv6 addresses. A link-local peer needs the Ethernet zone, which can also come from an explicit link-local bind. IPv4-mapped addresses are unsupported. `IPV6_V6ONLY` returns one and accepts one before binding or connecting. `IPV6_MTU` on a connected stream reports the local or advertised link MTU. `SO_DOMAIN` stays `AF_INET6` across `accept4`.

The [shared stream implementation](../src/subsystems/net/socket.zig) preserves [listener semantics](#tcp-listeners), vector I/O, `MSG_PEEK`, timeouts and half-close. A nonblocking connect returns `EINPROGRESS` while [neighbor discovery](vfs-and-drivers.md#ipv6-discovery-and-routing) or the handshake proceeds. Wait for writability or error and read `SO_ERROR`. A failed copy preserves that error for a later read. A missed neighbor yields `EHOSTUNREACH`, an unavailable route yields `ENETUNREACH` and a peer refusing a SYN yields `ECONNREFUSED`. The two families have independent port reservations and each has room for eight bindings and 16 streams. A connection within the guest uses two stream slots.

The [SDK](../user/lib/posix.zig) provides `bind6`, `connect6`, `accept6`, `getsockname6` and `getpeername6`. The [Endpoint union](../user/lib/inet.zig) builds and parses numeric socket addresses. `native.resolveEndpoint` also accepts hostnames and `native.resolve6` returns the first matching AAAA answer. The `resolver.lookup` result type selects A or AAAA regardless of the server family. The [command examples](../README.md#ipv6-streams-and-dns) cover both.

### IPv6 datagram sockets

Use `socket(AF_INET6, SOCK_DGRAM | SOCK_CLOEXEC, IPPROTO_UDP)` or protocol zero. Each [Linux IPv6 socket](https://man7.org/linux/man-pages/man7/ipv6.7.html) uses a 28-byte `sockaddr_in6`. The port and 16 address octets are in network order. The final `sin6_scope_id` is a host-order interface index. Use the [owner's index](#network-interfaces) as the zone for a link-local address. A bound device can supply a missing zone. The [address library](../user/lib/ipv6.zig) accepts a numeric or named suffix and emits compressed [IPv6 text](https://www.rfc-editor.org/rfc/rfc5952.html). Use `::` for a wildcard bind and `::1` for loopback. `IPV6_V6ONLY` stays enabled. Use a separate IPv4 socket for mapped destinations.

The [shared datagram implementation](../src/subsystems/net/datagram.zig) preserves the IPv4 receive reservation, peer filtering, readiness, timeouts, shutdown and failed-copy rollback rules. IPv6 has its own 16 slots, four receive packets per file and eight memberships per socket. A membership acquired before bind reserves a slot without assigning a port. `SO_REUSEADDR` permits shared bindings when every overlapping socket opts in. `IPV6_JOIN_GROUP` and `IPV6_LEAVE_GROUP` take a 20-byte `ipv6_mreq`. `IPV6_MULTICAST_IF`, `IPV6_MULTICAST_LOOP`, `IPV6_MULTICAST_HOPS` and `IPV6_MULTICAST_ALL` control output and delivery. A zero group hop limit allows local copies only.

Set `IPV6_RECVPKTINFO`, `IPV6_RECVHOPLIMIT`, `IPV6_RECVTCLASS` and `IPV6_RECVORIGDSTADDR` to receive the ingress interface, destination, hop limit, traffic class and original socket address. `SO_TIMESTAMPNS` and `SO_RXQ_OVFL` add arrival time and cumulative drops. The [SDK](../user/lib/udp6.zig) enables these with `enableInfo` and decodes them with `receive`. Use `send` with [per-message controls](https://www.rfc-editor.org/rfc/rfc3542.html) to override `IPV6_PKTINFO`, `IPV6_HOPLIMIT` and `IPV6_TCLASS`. The same records work with `sendmmsg` and `recvmmsg`.

A cold nonblocking send returns `EAGAIN` and starts [neighbor discovery](vfs-and-drivers.md#ipv6-discovery-and-routing) without retaining the payload. Wait for `POLLOUT` and retry. A missing route returns `ENETUNREACH` and a failed lookup returns `EHOSTUNREACH`. With a connected socket `IPV6_MTU` reports the link MTU. Payloads above MTU minus 48 bytes fail with `EMSGSIZE`. A port-unreachable quote matching the last connected transmission raises `ECONNREFUSED` once. Other ICMPv6 errors and path MTU discovery are not implemented.

### IPv4 datagram sockets

Use `socket(AF_INET, SOCK_DGRAM | SOCK_CLOEXEC, IPPROTO_UDP)` to open a UDP socket. Protocol `0` selects UDP as well. See the [SDK wrappers](../user/lib/posix.zig) and [DNS lookup](../user/lib/native.zig) for a working caller. Cater implements a subset of the [Linux UDP interface](https://man7.org/linux/man-pages/man7/udp.7.html).

- `bind` accepts `INADDR_ANY`, a local IPv4 address, a multicast group or a recognized broadcast address. A zero port requests an ephemeral port. `getsockname` returns the local address and port, both zero before binding. The first successful `connect`, explicit send or receive can bind an unbound socket. The binding and receive queue survive `dup` and `fork` until the final file reference is released.
- [`sendto`](https://man7.org/linux/man-pages/man2/sendto.2.html) takes an optional destination `SockAddrIn` and accepts `MSG_DONTWAIT` and `MSG_NOSIGNAL`. A successful call sends one complete datagram of 0 to 1472 bytes. Larger messages return `EMSGSIZE`. A blocking ARP miss may wait up to one second for the next hop. With `O_NONBLOCK` or `MSG_DONTWAIT`, a cold route triggers an ARP request and returns `EAGAIN` without queuing the payload. Wait for `POLLOUT` before retrying. Sending never waits for the peer's application to respond.
- [`recvfrom`](https://man7.org/linux/man-pages/man2/recvfrom.2.html) returns one packet, including a possible empty packet. A short buffer receives a prefix and discards the tail. `MSG_TRUNC` returns the original packet length. `MSG_PEEK` leaves the packet queued. `MSG_DONTWAIT` or `O_NONBLOCK` returns `EAGAIN` immediately for an empty queue. Otherwise the [receive timeout](#socket-addresses-and-options) applies. A nonempty `read` buffer receives one datagram without source metadata.
- The raw receive syscall accepts a null source pointer. If supplied, the source address uses the same layout as TCP. Pass its capacity through a 32-bit length pointer. The kernel writes at most that many address bytes and returns the full length of 16 through the pointer. A copy fault leaves the packet available for retry.

The [port table](vfs-and-drivers.md#udp-sockets) rejects conflicting bindings and DHCP port 68 with `EADDRINUSE`, foreign addresses with `EADDRNOTAVAIL` and a full table with `ENOBUFS`. A repeated bind on the same socket returns `EINVAL`. A send with neither a default peer nor an explicit destination returns `EDESTADDRREQ`.

#### Broadcast and multicast

The [Cater SDK](../user/lib/udp.zig) accepts addresses in host order. Linux callers pass IPv4 addresses in network byte order and interface indexes in native order. A port can be shared only when all overlapping sockets enable [`SO_REUSEADDR`](https://man7.org/linux/man-pages/man7/socket.7.html) before the conflicting bind. Use `cater.udp.reuseAddress` to set this flag. Unicast picks one eligible receiver. Broadcast and multicast can reach several independent queues.

| Option | Behavior |
| --- | --- |
| `SOL_SOCKET / SO_BROADCAST` | `broadcast(fd, true)` enables sending to `255.255.255.255` or the current subnet broadcast. Both `connect` and send check this flag and return `EACCES` without it. Receiving needs no permission. |
| `IP_ADD_MEMBERSHIP`, `IP_DROP_MEMBERSHIP` | `join` and `leave` take a group and an interface. Linux accepts an 8-byte `ip_mreq` or 12-byte [`ip_mreqn`](https://man7.org/linux/man-pages/man2/IP_ADD_MEMBERSHIP.2const.html). The address range is `224.0.0.1` through `239.255.255.255`. |
| `IP_MULTICAST_IF` | `multicastInterface` selects the sending interface. The [Linux option](https://man7.org/linux/man-pages/man2/IP_MULTICAST_IF.2const.html) also accepts a four-byte local address and reads back the selected address. Zero restores automatic selection. |
| `IP_MULTICAST_TTL` | `multicastTtl` sets a separate 0–255 hop limit. Zero keeps delivery local. The default is 1 and a 32-bit −1 resets it. |
| `IP_MULTICAST_LOOP` | `multicastLoop` enables or disables local copies of outgoing multicast. Enabled by default. |
| `IP_MULTICAST_ALL` | `multicastAll(fd, false)` limits this socket to its own subscriptions. The [default](https://man7.org/linux/man-pages/man2/IP_MULTICAST_ALL.2const.html) allows groups joined on the incoming interface by any socket. Local address, port and connected peer filters still apply. |

All `IP_*` options use `IPPROTO_IP`. Use a [device index](#network-interfaces) or a local unicast address to select an interface. Automatic selection uses the bound unicast source when sending, then the leased Ethernet address if available, falling back to loopback. An unknown or inconsistent index returns `ENODEV`. An unavailable address returns `EADDRNOTAVAIL`. Each descriptor alias shares the same outgoing settings and up to eight group/interface pairs. A pre-bind join occupies one UDP table entry but leaves the port at zero. A duplicate join returns `EADDRINUSE`, a missing membership returns `EADDRNOTAVAIL` on leave and a full list returns `ENOBUFS`. Final close releases the subscriptions.

For group traffic `IP_PKTINFO` supplies the receiving unicast address in `ipi_spec_dst` and the actual destination in `ipi_addr`. `IP_RECVORIGDSTADDR` preserves the destination and port. Use [`netstat -g`](../README.md#broadcast-and-multicast) to see these bindings. The native `udpGroups` and `groupStats` calls return independent snapshots. [Packet delivery](vfs-and-drivers.md#ipv4-group-delivery) and [both musl probes](../user/linux/groups.c) cover the error paths and filtering rules.

#### Connected UDP

The [`udp` client](../user/apps/udp.zig) uses `connect` and `sendmsg`, followed by `read` or `recvmsg`. See the [two-way demo](../README.md#udp-client-and-server) for host and guest commands.

1. Use [`connect`](https://man7.org/linux/man-pages/man2/connect.2.html) with a valid IPv4 destination and nonzero port. This operation selects a peer without sending a handshake. A wildcard binding reports the selected source address while connected. `getpeername` returns the selected peer.
2. `write`, `writev`, or a send without a destination uses the selected peer. An explicit `sendto` or `sendmsg` destination overrides it for that packet alone. Only incoming datagrams matching both peer address and port enter the receive queue. A valid empty packet is readable and consumes one receive operation.
3. Call `connect` again to change peers. `disconnect(fd)` passes `AF_UNSPEC` and retains the bound port. A change of peer discards stale queued packets and resets direction and error state. A failed change preserves the old association. A reserved packet or error being copied can temporarily return `EBUSY`. Both `dup` and `fork` share the association.
4. On a connected endpoint, `SHUT_RD` lets the reader drain existing packets and then returns EOF. `SHUT_WR` prevents further sends with `EPIPE`. `SHUT_RDWR` reports a hangup. `POLLERR` indicates a pending [ICMP port refusal](vfs-and-drivers.md#udp-sockets). `SO_ERROR` or the next transfer consumes it.

#### Vectors and batches

Each [`MsgHdr`](../src/abi/posix.zig) contains a pointer to at most 64 `IoVec` entries. `IoVec.input` and `IoVec.output` wrap user buffers. [`sendmsg`](https://man7.org/linux/man-pages/man2/sendmsg.2.html) gathers one datagram. The combined payload must fit 1472 bytes. [`recvmsg`](https://man7.org/linux/man-pages/man2/recvmsg.2.html) scatters one packet and updates the optional source length. Short buffers set `msg_flags` to `MSG_TRUNC`. Pass `MSG_TRUNC` as an input flag to return the original length. `MSG_PEEK` retains the packet. A fault copying a later vector or result field also retains the packet. The optional control buffer carries [per-message IPv4 options](#udp-control-messages).

[`sendmmsg`](https://man7.org/linux/man-pages/man2/sendmmsg.2.html) and [`recvmmsg`](https://man7.org/linux/man-pages/man2/recvmmsg.2.html) process up to 64 `MMsgHdr` entries in order. Each entry represents a separate datagram. The return value counts completed messages, including empty ones. Each `msg_len` records a byte count. On partial success retry only the unprocessed suffix. An error on the first message returns a negative errno.

The optional relative `Timespec` is an input shared by the entire receive batch. `MSG_WAITFORONE` waits for the first packet and then drains available packets. `MSG_DONTWAIT` or `O_NONBLOCK` disables waiting. An empty queue at the deadline returns `EAGAIN` if there has been no progress. The four-packet queue still limits how many packets can arrive before a reader must drain it. See [stream messages](#stream-messages) for TCP short counts and EOF.

#### UDP control messages

The [SDK](../user/lib/udp.zig) provides `cater.udp.send`, `enableInfo` and `receive`. A [Linux control message](https://man7.org/linux/man-pages/man3/cmsg.3.html) has a 16-byte header followed by its payload. Headers start at eight-byte offsets. Use `CMSG_SPACE` to allocate and `CMSG_LEN` for the length in the header. The [ABI reader and writer](../src/abi/cmsg.zig) accept unaligned buffers and clear output padding.

| Level | Option | Behavior on UDP sockets |
| --- | --- | --- |
| `IPPROTO_IP` | `IP_PKTINFO` | Receive [interface and destination](https://man7.org/linux/man-pages/man2/IP_PKTINFO.2const.html) in a 12-byte `InPktInfo`. Index 2 identifies `127/8`. Assigned addresses keep the owning [interface](#network-interfaces) on local delivery. Both addresses use wire byte order. On send, zero selects the default. An unknown or mismatched interface returns `ENODEV` and an unavailable `ipi_spec_dst` returns `EADDRNOTAVAIL`. |
| `IPPROTO_IP` | `IP_TTL`, `IP_TOS` | Set defaults or override a single send. TTL accepts a 32-bit integer from 1 to 255. A socket setting of −1 restores 64. Per-message type of service accepts an integer or byte from 0 to 255. |
| `IPPROTO_IP` | `IP_RECVTTL`, `IP_RECVTOS` | Return [TTL](https://man7.org/linux/man-pages/man2/IP_RECVTTL.2const.html) as an integer and type of service as one byte in `IP_TTL` and `IP_TOS` records. |
| `IPPROTO_IP` | `IP_RECVORIGDSTADDR` | Return the original local address and port as an `IP_ORIGDSTADDR` record containing `SockAddrIn`. |
| `SOL_SOCKET` | `SO_TIMESTAMP`, `SO_TIMESTAMPNS` | Select a single arrival timestamp format, `Timeval` or `Timespec`. The explicit time64 variants also work. A queued datagram keeps its original arrival time. Readout uses Unix microseconds even after a peek or copy fault. |
| `SOL_SOCKET` | `SO_RXQ_OVFL` | Include the cumulative 32-bit queue overflow count at arrival when nonzero. Peer filtering and a change of peer do not increment it. |

A send accepts up to 256 control bytes. An oversized list returns `EMSGSIZE`. Invalid headers, unsupported kinds and out-of-range per-message values return `EINVAL`. A blocking ARP lookup preserves the selected settings. Each batch entry samples its own options.

A receive writes only the control bytes that fit and reports their length in `msg_controllen`. If fewer than 16 bytes remain for a new record, it omits the record. If a complete header fits, it can return a partial payload with the shortened length. Missing tail padding alone does not set [`MSG_CTRUNC`](https://man7.org/linux/man-pages/man2/recvmsg.2.html). Check that flag separately from payload `MSG_TRUNC`. A peek or failed user copy retains the original arrival time and queue position. An empty datagram carries metadata. A drained socket after read shutdown returns EOF with no controls.

### Cater Native Capability Personality (`a7 >= 0xCA7E_0000`, `src/personalities/native.zig`)

| Syscall | ID (`a7`) | Description |
| :--- | :---: | :--- |
| `sys_info` | `0xCA7E_0000` | Copy `SysInfo` telemetry (version, CPUs, RAM frames, uptime, processes) |
| `vmo_create` / `vmo_map` | `0xCA7E_0001` / `0xCA7E_0002` | Allocate anonymous `VmObject` handle / map into user space with rights check |
| `vmo_read` / `vmo_write` | `0xCA7E_0003` / `0xCA7E_0004` | Read/write VMO contents via `usercopy` respecting capability rights |
| `io_stats` | `0xCA7E_0005` | Copy the calling thread’s [I/O wait counters](#descriptor-flags-and-readiness) to `a0` |
| `system_stats` | `0xCA7E_0006` | Copy [system totals](#system-monitoring) to `a0` and up to `a2` CPU rows to `a1`. Return the number of rows written. |
| `channel_create` | `0xCA7E_0010` | Create paired bidirectional `Channel` capability handles |
| `channel_send` / `channel_recv` | `0xCA7E_0011` / `0xCA7E_0012` | Send/receive inline bytes + transferred capability handles across processes |
| `handle_close` / `handle_dup` | `0xCA7E_0020` / `0xCA7E_0021` | Close handle or duplicate with monotonically attenuated `Rights` |
| `file_as_vmo` | `0xCA7E_0030` | Export open POSIX fd (`FileObject`) as a read-only mappable `VmObject` handle |
| `process_spawn` | `0xCA7E_0040` | Zero-copy native process spawn from VFS without intermediate `fork` |
| `processes` | `0xCA7E_0041` | Copy up to 64 process records to the buffer in `a0` (record capacity in `a1`) |
| `process_memory` | `0xCA7E_0042` | Read the [memory usage](#memory-limits) of PID `a0` into a 40-byte record at `a1` |
| `threads` | `0xCA7E_0043` | Copy [thread records](#cpu-affinity) for PID `a0` to `a1` up to capacity `a2` and return the count |
| `terminals` | `0xCA7E_0044` | Copy up to `a1` [terminal records](#pseudoterminals) to `a0` and return the count. Each record uses 36 bytes. Index -1 denotes the serial console. |
| `net_info` | `0xCA7E_0050` | Copy a 40-byte `NetInfo` snapshot to the user address in `a0` |
| `net_ping` | `0xCA7E_0051` | Send one ICMP echo to the IPv4 address in `a0` and return the round-trip time in microseconds |
| `net_config` | `0xCA7E_0052` | Copy a 48-byte `NetConfig` containing the original `NetInfo`, DNS server and remaining lease seconds to `a0` |
| `udp_exchange` | `0xCA7E_0053` | Send one UDP datagram and return the number of bytes copied from the first matching response |
| `tcp_connect` | `0xCA7E_0054` | Open a stream to IPv4 address `a0` and TCP port `a1`. Return a native handle. |
| `tcp_write` | `0xCA7E_0055` | Write a prefix from `a1` of up to `a2` bytes to handle `a0` and return the acknowledged count. |
| `tcp_read` | `0xCA7E_0056` | Read from handle `a0` into `a1` with capacity `a2`. A nonempty read returns zero on orderly EOF. |
| `tcp_shutdown` | `0xCA7E_0057` | Finish writes on handle `a0` and wait for acknowledgment. Reads remain available. |
| `net_endpoints` | `0xCA7E_0058` | Copy up to `a1` interface endpoints to the array at `a0` and return the number of records copied. |
| `tcp_stats` | `0xCA7E_0059` | Copy up to `a1` TCP flow records to the array at `a0` and return the count. |
| `local_sockets` | `0xCA7E_005A` | Read up to eight local endpoints at `a0`, bounded by the capacity in `a1`, with IDs strictly greater than `a2`. |
| `local_unlink` | `0xCA7E_005B` | Atomically remove the original pathname binding of local socket fd `a0` if its inode still matches. |
| `loopback_info` | `0xCA7E_005C` | Copy 48 bytes of [loopback counters](#local-ipv4-addresses) to the address in `a0` |
| `udp_groups` | `0xCA7E_005D` | Copy up to `a1` [UDP group records](#broadcast-and-multicast) of 84 bytes to `a0` and return the count, at most 16 |
| `group_stats` | `0xCA7E_005E` | Copy 80 bytes of broadcast, multicast, local delivery and IGMP counters to `a0` |
| `pci_info` | `0xCA7E_0060` | Copy one 16-byte `PciInfo` entry at index `a0` to user address `a1` |
| `pci_resources` | `0xCA7E_0061` | Copy the 80-byte `PciResources` entry at index `a0` to user address `a1` |
| `irq_info` | `0xCA7E_0062` | Copy one 32-byte `IrqInfo` record from registration index `a0` to user address `a1` |
| `pci_interrupt` | `0xCA7E_0063` | Copy one 12-byte `PciInterrupt` record from PCI index `a0` to user address `a1` |
| `ipv6_info` | `0xCA7E_0068` | Copy the 248-byte address, lifetime and counter snapshot to `a0`. |
| `neighbors6` | `0xCA7E_0069` | Copy up to `a1` 32-byte neighbor records to `a0` and return the count, at most 16. |
| `ping6` | `0xCA7E_006A` | Send an echo to the 16 address bytes at `a0` with zone `a1`. Return elapsed microseconds after resolution. |
| `udp6_info` | `0xCA7E_006B` | Copy up to `a1` 48-byte UDPv6 records to `a0` and return the count, at most 16. |
| `tcp6_info` | `0xCA7E_006C` | Copy up to `a1` 96-byte IPv6 stream and listener records to `a0` and return the count, at most 24. |
| `tcp_connect6` | `0xCA7E_006D` | Open a native stream using the 16 address bytes at `a0`, host-order port `a1` and interface zone `a2`. |
| `link_info` | `0xCA7E_0070` | Copy one 312-byte `LinkInfo` for index `a0` to `a1`. Includes flags, MTU, IRQ, IPv4 lease and IPv6 state. |
| `link_neighbors` | `0xCA7E_0071` | Copy up to `a2` IPv6 neighbors of Ethernet index `a0` to `a1`. Return the record count. |
| `link_ping` | `0xCA7E_0072` | Send an IPv4 echo on index `a0` to the host-order address in `a1`. |
| `link_ping6` | `0xCA7E_0073` | Send an IPv6 echo on index `a0` to 16 address bytes at `a1` with zone `a2`. |
| `debug_poweroff` | `0xCA7E_00FF` | Controlled QEMU/platform shutdown via SiFive Test Finisher |

`pci_info` returns 1 for an entry, 0 at the end of the boot inventory and `-EFAULT` for an invalid output buffer when an entry exists. The read-only record contains the bus, slot, function, vendor and device IDs, class, subclass, programming interface, revision, header type and routed INTx IRQ. A zero IRQ means no route was found. The ABI exposes no configuration writes, BAR addresses or DMA mappings.

`pci_resources` uses the same inventory indexes, return values and error handling. The SDK exposes `native.pciResources` and `lspci -v` displays the result. The six `bars` entries contain sizes in bytes. Only the low slot of a 64-bit BAR has a size. The `wide`, `prefetch`, `assigned` and `pending` masks use one bit per low slot. The last two identify [kernel placement](vfs-and-drivers.md#enumeration-and-resource-ownership) and an outstanding request respectively. Other populated slots retain firmware assignments.

`rom` gives the reserved expansion ROM size. A bridge reports its secondary and subordinate bus numbers and the byte counts in `memory_window` and `prefetch_window`. Bit 0 of `flags` indicates successful resource validation. Bits 1 and 2 identify changes to the ordinary and prefetchable windows. Bit 3 indicates a 64-bit prefetchable window. Bit 4 (`bus_assigned`) marks a kernel-numbered bridge. The low and high bus numbers in `secondary` and `subordinate` are inclusive. The snapshot keeps bus, slot and function order even when the [discovery walk](vfs-and-drivers.md#enumeration-and-resource-ownership) retries a subtree. A clear validation bit means that only the basic inventory can be trusted.

#### PCI interrupt inventory

`native.pciInterrupt(index, &record)` uses the same index as `pci_info`. The result is 1 for a record, 0 at the end or a negative errno for a copy failure. `PciInfo.irq` still describes the INTx pin. `PciInterrupt.source` identifies the active interrupt and is zero for polling or unbound functions. The mode distinguishes unbound, polling, INTx and MSI-X. A bound device reports the table size in `vectors`. The zero-based `vector` and `queue` fields use `0xffff` for an absent mapping. `fallback` distinguishes no table, no target, an unusable table and a rejected binding. No address is exposed. Compare [`lspci -v`](../README.md#pci-interrupt-modes) against the [active controllers](vfs-and-drivers.md#pci-message-interrupts).

#### External interrupt inventory

`native.irqInfo(index, &info)` returns one for a copied record, zero after the last route and a negative errno on copy failure. The index starts at zero and stays stable after boot. `source` is the controller identity. `kind` identifies PLIC, direct APLIC or APLIC-IMSIC. `cpu` and `hart` name the same target in Cater and firmware numbering. `context` is its position in `interrupts-extended`. `wired_limit` and `message_limit` are inclusive maxima. Zero means there are no message files. `isMessage()` identifies a dedicated device interrupt above the wired range on the supervisor IMSIC. `owners` uses bit 0 for UART, bit 1 for entropy and bits 2 through 5 for Ethernet devices in interface order. `deliveries` counts claims once per source, including on shared lines. [`irqstat`](../README.md#interrupts) and `/proc/interrupts` read counters without consuming hardware interrupts. Two independently read records can reflect different instants.

IPv4 addresses are unsigned 32-bit integers with the first octet in bits 31–24. For example, `10.0.2.2` is `0x0a000202`. The kernel copies the interface snapshot through `usercopy`. The ping call accepts one local or remote unicast address and returns a signed result. A negative result reports `ENODEV` for a missing interface, `EINVAL` for an invalid target, `EBUSY` for a concurrent probe, `ETIMEDOUT` for an unanswered request or `EIO` for a failed device.

A zero lease duration means DHCP is still negotiating. A zero DNS address means the lease supplied no resolver. The original `net_info` ABI remains 40 bytes. Native IPv4 ICMP and UDP requests share one pending exchange on each interface. They return `-EAGAIN` when a required lease is unavailable or the route changes, and `-EBUSY` when the slot is occupied.

`udp_exchange` takes a remote IPv4 address in `a0`, a nonzero port in `a1`, the request pointer and length in `a2` and `a3`, and the response pointer and capacity in `a4` and `a5`. Address and port are numeric values in host byte order. The kernel copies the request before transmission and copies the reply after releasing the network mutex. Invalid user memory returns `-EFAULT`. Requests above 1472 bytes and insufficient reply capacity return `-EINVAL` without partial delivery. A closed local destination returns `-ECONNREFUSED`. The one-second timeout includes ARP. The SDK retains `udpExchange` for native callers. `lookup` and `resolve` use [datagram sockets](#ipv4-datagram-sockets).

Each thread lazily allocates its own 4 KiB scratch page for synchronous POSIX I/O. A blocked syscall retains exclusive access until it returns. Keeping this page off the 32 KiB guarded kernel stack leaves space for FAT32 journal writes and nested timer traps. CI runs the QEMU suites in debug and safe builds to exercise both code layouts.

### Network diagnostics

`netinfo -a` shows both families and `netinfo -i NAME` selects one interface. `netinfo -6` displays [IPv6 configuration](vfs-and-drivers.md#ipv6-discovery-and-routing), router, resolver, echo, UDP and MLD counters and neighbor states. The [native records](../src/abi/native.zig) use absolute uptime microseconds for expiry. `netstat -6` lists TCP and UDP separately. A UDP subscription before bind has port zero. Its row includes the scope, queue depth, drops and membership count.

`netstat -6t` uses `tcp6Info` to show live IPv6 streams and listeners. Each `Tcp6Info` holds two address arrays in network order, host-order ports, queue sizes, state and the timing and loss counters below. `NDP` denotes an unresolved neighbor. A listener reports pending children, the number ready to accept and the backlog limit. Both families keep closing streams visible while a FIN is outstanding. An already failed or fully closed stream disappears after its last reference is released, even before the timer recycles its storage.

`netstat -x` uses [`localSockets`](../user/lib/native.zig) to read local sockets across processes, including unnamed and pending endpoints. Each 144-byte record contains endpoint and peer IDs, the peer PID when known, type, state, queued segments or connections, capacity, unread bytes, queued file count, read and write shutdown flags, and the original bound name. Names escape control bytes, whitespace, backslashes and literal `@` using hexadecimal escapes. Start with ID zero and resume after the last returned ID. Each page is consistent under the transport lock. Across pages the set may change. A closed cursor does not interrupt enumeration.

[`netstat`](../user/apps/netstat.zig) calls `netEndpoints` to list TCP listeners, connections and UDP bindings across processes. The kernel snapshots up to 40 [`EndpointInfo`](../src/abi/native.zig) records under the interface mutex and releases it before copying the occupied prefix to user memory. Each 24-byte record contains numeric addresses and ports in host byte order, queue byte counts, peer window, queued UDP packet count, state and retry count. No packet contents, kernel pointers or process handles are exported. The TCP send queue excludes SYN and FIN. UDP packet counts include zero-length datagrams. For a `LISTEN` row, `Recv-Q` shows completed connections waiting for acceptance and `Send-Q` shows the backlog limit. The snapshot also reports total pending handshakes and ready children in `rx_packets`. A `SYN_RECV` row denotes a handshake awaiting its final ACK. UDP rows show `BOUND` or `CONNECTED` and the selected remote address. The final two bytes of the record hold the saturating `udp_drops` counter. It includes peer mismatches, queue overflow, packets rejected after read shutdown and stale packets discarded on peer changes. TCP rows show zero in this column.

`netstat -t` calls [`tcpStats`](../user/lib/native.zig) for up to 16 live TCP flows. Each 72-byte `TcpStats` begins with the unchanged `EndpointInfo`. The kernel copies out a single coherent snapshot. Capacity zero returns zero, and a bad destination for a nonempty result returns `-EFAULT`. Listeners and UDP sockets appear only in the general listing.

| Fields in `netstat -t` | Meaning |
| --- | --- |
| `MSS`, `cwnd`, `ssthresh` | Peer segment limit, congestion window and slow-start threshold in bytes. |
| `peer`, `local`, `flight`, `peak` | Peer and local advertised windows, current and peak unacknowledged payload bytes. |
| `acked`, `received`, `ready`, `sparse` | Total acknowledged and in-order bytes, readable bytes and bytes waiting behind gaps. |
| `srtt`, `rto` | Smoothed round-trip time and current retry interval in microseconds. A zero RTT means no unambiguous measurement yet. |
| `retransmits`, `reordered`, `probes` | Retransmissions, segments that added out-of-order bytes and zero-window probes. A retained byte sent as a probe counts in both probe and retransmission totals. |

### TCP stream handles

The [TCP client](vfs-and-drivers.md#tcp-client) takes a nonzero port in host byte order. Call `tcpConnect` with a host-order IPv4 address or `tcpConnect6` with a 16-byte IPv6 address and a scope. Pass zone 1 for a link-local peer and zero otherwise. Both calls return a generation-checked handle with read, write, duplicate and transfer rights. Use `handleClose` on every exit path. A duplicate with only read rights can drain bytes but cannot write or call `tcpShutdown`. One reader and one writer may operate concurrently.

`tcpWrite` waits for acknowledgment of a prefix of up to 4096 bytes across at most eight segments. `tcpWriteAll` loops over the unsent suffix. `tcpRead` returns available contiguous bytes and advances the stream only after usercopy succeeds. A faulting copy returns `-EFAULT` and leaves those bytes available. `tcpShutdown` finishes the local write direction and a subsequent write returns `-EPIPE`. Closing the last reference schedules cleanup even when a process exits without an explicit shutdown.

A refused open returns `-ECONNREFUSED`. A reset after connection returns `-ECONNRESET`. A full table returns `-ENOBUFS`. A second reader or writer on an already busy direction sees `-EBUSY`. A lease change invalidates the connection with `-EAGAIN`. Waits for incoming data or window space time out after eight seconds. An unacknowledged write timeout ends the connection so callers cannot accidentally continue with an ambiguous byte count.
