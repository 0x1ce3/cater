# User memory and ELF startup

The [Cater SDK](../../userspace/sdk/cater.zig) exposes `cater.abi`,
`cater.posix` and `cater.native`. The [entry module](../../userspace/sdk/entry.zig)
links the selected program as `app`. [Program names](../../tools/maintenance/artifacts.zig)
stay independent of source directories. Shell and service definitions use
the same bounded grammar through `cater.command.parser`. The SDK never imports
kernel code or command implementations.

## 1. U-Mode Virtual Memory Layout

Except for a temporary shared image during `vfork`, each process has its own hardware page-table root (`hal.Mmu.createUserRoot`) with private user mappings. RISC-V and x86-64 copy the kernel's upper-half entries into each root. AArch64 keeps a separate permanent kernel root. All user mappings sit strictly inside `[0x0000_0000_0001_0000, 0x0000_0040_0000_0000)` (256 GiB, inside the user range on each target):

| Region | Virtual Range | Permissions | Purpose |
| :--- | :--- | :--- | :--- |
| Null Guard | `0x0000_0000_0000_0000` – `0x0000_0000_0000_FFFF` | Unmapped | Deterministic `SIGSEGV` on `NULL` pointer dereference |
| ELF `.text` | `0x0000_0000_0040_0000+` | `U, R, X` | Read+execute user code (`userspace/linker.ld` `PHDRS` `:text`) |
| ELF `.rodata` | Page-aligned above `.text` | `U, R` | Immutable constants (`:rodata`) |
| ELF `.data`/`.bss` | Page-aligned above `.rodata` | `U, R, W` | Writable globals (CoW across `fork`) |
| `brk` Heap | Above highest `PT_LOAD` (`alignUp(..., 4K)`) | `U, R, W` | Dynamic heap controlled via `SYS_brk` (214) |
| `mmap` / VMO Window | `0x0000_0010_0000_0000`+ | Per-VMA (W^X) | `mmap`, file-backed VMO mappings, and `vmo_map` |
| Stack Guard | Below the initial stack | Unmapped | Automatic mapping placement leaves at least one page below the largest stack |
| User Stack | Ends just below `0x0000_003F_FFF0_0000` | `U, R, W` | [Initial stack](processes.md#memory-limits) carrying the target Linux ABI frame, 64 KiB by default |
| Signal restorer | `user_stack_top + 4 KiB` | `U, R, X` | Dedicated page containing the HAL's `rt_sigreturn` stub |
| Kernel Higher Half | `>= 0xFFFF_8000_0000_0000` | Supervisor only | HHDM, `kernelVmar`, kernel ELF (hardware-inaccessible from U-mode) |

---

## 2. CPU binding and interrupt masking

The [Arm vectors](../../kernel/hal/arch/aarch64/trap_entry.S) preserve the
EL0 stack, general registers, `TPIDR_EL0` and FP/SIMD state on the thread's
kernel stack. `TPIDR_EL1` stays bound to the CPU. A device IRQ borrows the
guarded interrupt stack for its handlers, then returns to the thread stack
before preemption. The EL1 entry path sets PAN. The user signal return
path accepts only EL0t and the user condition flags.

The [x86-64 entry code](../../kernel/hal/arch/x86_64/trap_entry.S) uses
`swapgs` on user entry. `syscall` switches to the stack in the kernel GS
slot and synthesizes the same return frame used by exceptions. The TSS
supplies that stack on a ring transition through the IDT. FS belongs to
the user thread. Its base and x87/SSE state follow the saved frame across
preemption and migration. The kernel uses general registers, leaves AVX
disabled and returns through `iretq`. The NMI path has its own IST stack
and needs no GS access.

### RISC-V trap vector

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

The RISC-V guest requires F and D for userspace. A U-mode trap saves all 32 floating-point registers and `fcsr` in the thread's trap frame, then clears `sstatus.FS` before calling Zig. A nested supervisor trap skips that bank. Returning to userspace restores the full bank even after migration. A fork duplicates it and an exec starts with zeros. Kernel compilation still disables floating-point and vector instructions outside the HAL assembly.

## 3. Permanent `sstatus.SUM == 0` `usercopy` & CoW Protocol

Cater keeps hardware `sstatus.SUM == 0` permanently in S-mode so accidental kernel dereferences of user pointers fault immediately in hardware.

- **Safe `usercopy` (`kernel/memory/usercopy.zig`)**:
  - `copyFromUser`, `copyToUser`, `copyStringFromUser`, `readUserValue`, and `writeUserValue` reject addresses outside `[user_va_min, user_va_max)` or overflowing `u64` with `error.BadUserPointer` (`-EFAULT`).
  - Page-by-page translation calls `AddressSpace.pinUserPageForCopy(page_va, is_write)`: under Rank-2 `AddressSpace.lock`, resolves writable CoW or demand-zero faults, verifies `PTE.U == 1` and `PTE.W == 1` (for writes — rejecting writes to `.rodata`/`.text` with `-EFAULT`!), pins the physical frame (`frame.incRef`), unlocks, copies through HHDM (`phys.toManyPtr(u8)`), and releases the pin (`frame.decRef`).
- **SMP-Safe Copy-on-Write (`kernel/memory/address_space.zig`)**:
  - `cloneCow()` demotes private writable leaf PTEs to read-only with a software CoW marker (RISC-V bit 8, AArch64 bit 55 or x86-64 bit 9) in both parent and child, increments `PageFrame.ref_count`, and invalidates writable translations on sibling CPUs before releasing `AddressSpace.lock`.
  - On a write page fault (`handlePageFault`), if `frame.refCount(phys) == 1` (`.acquire` load synchronizing with any peer's `.acq_rel` `decRef`), the sole owner promotes the PTE to writable in place via `remap4k`. If `ref_count > 1`, Cater copies the 4 KiB page FIRST, atomically remaps the PTE to the new frame SECOND, and calls `frame.decRef(old_phys)` THIRD.

---

## 4. ELF64 W^X Loader & Linux startup stack

`kernel/process/elf_loader.zig` validates 64-bit little-endian `ET_EXEC` and `ET_DYN` images matching the HAL machine ID (`EM_RISCV`, `EM_AARCH64` or `EM_X86_64`), strictly rejects any `PT_LOAD` segment with both `PF_W` and `PF_X` (`error.WxViolation` -> `-ENOEXEC`), maps segments with exact permissions, executes `hal.Cpu.syncInstructionCache()`, sets `brk_base`, and populates the 16-byte-aligned initial user stack:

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

## Static Linux programs

[Try the shell commands](../guides/linux.md#static-linux-programs) with `zig build run -Dprobes=true -j1`. The ordinary image includes static
and [dynamic BusyBox](#dynamic-linux-programs), both loaders and `getconf`.
Verification adds the Linux test programs and the two musl test libraries.
Linux executables enter through their own startup code and use target-specific
Linux syscall numbers.

| Executable | Source and build | Exercised behavior |
| --- | --- | --- |
| `/bin/musl-test` | Zig 0.17.1 cross-compiles [a C program](../../userspace/probes/linux/musl_test.c) for the selected `<arch>-linux-musl` target and links it statically with musl's CRT. | `ET_EXEC`, argument and environment vectors, `getauxval`, initialized and zeroed TLS, heap, anonymous mappings, errno, signal masks, rounding modes, fork, exec and wait. |
| `/bin/busybox` | [BusyBox 1.37.0 musl](https://github.com/docker-library/busybox/tree/6cfd37926f21c6aab62861d803f1523a686a5490/latest-1/musl) for RISC-V 64, the [Arm64 build](https://github.com/docker-library/busybox/tree/fe3cdfb17e118bd901c26be42e44f4d59762dcef/latest-1/musl/arm64v8) or the [x86-64 build](https://github.com/docker-library/busybox/tree/8767d2837db77ae4e6a3444c3e4bf5c7f240b753/latest-1/musl/amd64). The [build manifest](../../build.zig.zon) pins the Docker Library Git tree. | Self-relocating static `ET_DYN`, `echo`, `cat`, `ls -1`, `cp` and noninteractive `sh -c` using pipes, tarfs, volatile ext2 and FAT32. |

[The initrd packer](../../tools/image/mktar.zig) reads only the executable backing the hard-linked applets in `latest-1/musl/<platform>/rootfs.tar.gz`. It checks the file's SHA-256 before installing it as `bin/busybox`. The repository stores the dependency pin and no prebuilt executables. BusyBox is GPL-2.0-only. The [upstream source](https://busybox.net/downloads/busybox-1.37.0.tar.bz2) and [pinned build recipe](https://github.com/docker-library/busybox/blob/6cfd37926f21c6aab62861d803f1523a686a5490/latest-1/musl/Dockerfile.builder) describe this separate program.

### Startup contract

The loader accepts a file-backed executable entry and a complete, readable, mapped program header table. The [startup probe](../../userspace/probes/linux/musl_test.c) also checks that a foreign ELF machine returns `ENOEXEC` and leaves a close-on-exec descriptor open. The loader validates [the optional interpreter](#dynamic-linux-programs) and rejects W+X, incompatible page offsets, overlapping load pages, out-of-range segments and incomplete tables with `ENOEXEC` before replacing the old address space or closing descriptors. A PIE uses a fixed load bias of `0x400000`. The runtime locates `PT_TLS` through the program headers and initializes its own TLS and user thread pointer.

The stack includes `AT_PHDR`, `AT_PHENT`, `AT_PHNUM`, `AT_PAGESZ`, `AT_BASE`, `AT_FLAGS`, `AT_ENTRY`, the real and effective user and group IDs, `AT_CLKTCK`, `AT_SECURE`, `AT_EXECFN` and `AT_NULL`. `AT_EXECFN` names the supplied path even when `argv[0]` is an alias. Each vector can contain up to 32 strings of up to 255 bytes excluding NUL. Oversized vectors and strings fail with `E2BIG`. When a device is available, `AT_RANDOM` points to a fresh 16-byte block on the new stack.

### System calls used by the fixtures

- The first musl run reached `set_tid_address` and then faulted on an F/D instruction. The [trap frame](../../kernel/hal/arch/riscv64/trap.zig) now carries user floating-point state. `gettid` and `set_tid_address` return the caller's TID, which equals the PID for the initial thread. `clone` accepts a fork with `SIGCHLD` and a zero stack, a [vfork child](processes.md#process-launch) or a [shared-resource thread](processes.md#threads-and-futexes).
- BusyBox queried IDs and previously attempted credential changes after missing ID calls. Real and effective UID and GID now match the single zero-valued identity in `stat` and the auxiliary vector. There are no credential changes or permission checks based on separate users. `umask` starts at `0022` and affects file and directory creation under `/tmp` and on ext data disks. FAT32 retains its fixed modes.
- `rt_sigprocmask` operates on an eight-byte kernel set, never blocks `SIGKILL` or `SIGSTOP`, and supports a null input to query the current mask. The creation and signal masks survive fork and exec. See [signal delivery](processes.md#signal-delivery) for disposition and wait semantics.
- musl and `ls` use `ioctl(TIOCGWINSZ)` for terminal detection. The [serial console](terminal.md#terminal-control) starts at 80 columns and 24 rows. [Pseudoterminals](terminal.md#pseudoterminals) have their own window sizes. Pipes, nonterminal devices and unknown requests return `ENOTTY`. A bad descriptor returns `EBADF`.
- BusyBox `cat` and `cp` can use [`sendfile` and range copies](files.md#file-and-pipe-transfers). The Cater tools also exercise in-kernel transfers.

Suites 36–133 run on both boots of `zig build test-qemu`. The C probe also attempts eleven invalid ELF images while keeping an `O_CLOEXEC` file open. The parent checks exact output, failure diagnostics and exit status. The BusyBox suite copies an 8211-byte file, verifies it with Cater `cmp` on both boots, copies it back and verifies replacement by a shorter file. The host requires distinct save and restore markers and checks cleanup after recovery. Suite 38 runs `busybox sh -c` with external programs, a three-stage pipeline, append and input redirection, command substitution, a missing command, a background child and `trap`. Suite 39 runs the [musl signal checks](../../userspace/probes/linux/signals.c) and verifies isolation after a malformed signal return. Suite 40 checks [entropy and startup data](#entropy-and-startup-data) with and without a device. Suites 41 and 42 check dynamic linking and memory protections. Suites 43–46 run the same pthread, futex and lifecycle checks in both Linux probes, then verify freestanding threads and interruption of a blocked channel read.

## Dynamic Linux programs

The [interactive examples](../guides/linux.md#dynamic-linux-programs) use the target's musl interpreter. The [build manifest](../../build.zig.zon) pins [Alpine 3.24.4](https://github.com/alpinelinux/docker-alpine/tree/0c9af76133a2dd9a31dedf3600e423087b29a879). The initrd packer copies the two named regular files after checking their sizes and SHA-256 digests. It never follows rootfs links. The kernel has no build-time dependency on a host Linux loader.

| Guest path | Purpose |
| --- | --- |
| `/lib/ld-musl-<arch>.so.1` | Alpine musl 1.2.6-r3, the interpreter and C runtime. The initrd also includes the musl notice under `/etc/musl-COPYRIGHT`. |
| `/usr/bin/busybox` | Alpine BusyBox 1.37.0-r31. Guest tests run `echo`, `cat` and `sh -c` with a pipeline and a second dynamic program. |
| `/bin/dynamic-test` | A [Linux PIE](../../userspace/probes/linux/dynamic_test.c) built with Zig. It checks auxiliary vectors, relocation, TLS, protected RELRO data, symbol lookup and fork isolation. |
| `/lib/libcounter.so` | A [startup dependency](../../userspace/probes/linux/counter.c) with a constructor and thread-local state. |
| `/lib/libplugin.so` | A [runtime dependency](../../userspace/probes/linux/plugin.c) with TLS and multiple zero-filled pages. Tests cover `dlopen`, `dlsym`, `dlerror` and `dlclose`. |

The [ELF loader](../../kernel/process/elf_loader.zig) maps the program and the interpreter in a new address space before replacing the calling image. The kernel accepts one absolute, NUL-terminated `PT_INTERP` path of at most 255 bytes excluding NUL. A missing path returns `ENOENT`. A malformed, repeated or nested interpreter, an out-of-range dynamic table or a table without a terminating entry returns `ENOEXEC`. The interpreter must be an `ET_DYN` image with its program headers at the expected offset. The HAL provides the machine identifier. The old process and close-on-exec descriptors survive validation errors.

[Dynamic linking](https://gabi.xinuos.com/elf/08-dynamic.html) starts at the interpreter entry. `AT_BASE` holds its load bias, 256 MiB below the mmap window. `AT_PHDR`, `AT_PHNUM`, `AT_PHENT`, `AT_ENTRY` and the initial program break refer to the main program. The [musl runtime linker](https://github.com/ifduyue/musl/blob/v1.2.6/ldso/dynlink.c) opens libraries, applies relocations, establishes TLS and requests read-only protection for RELRO. Static images retain an `AT_BASE` of zero. Fixed load biases provide no address randomization. The [GNU runtime](#gnu-runtime) uses the same ELF handoff. Other runtime linkers are untested.

## Entropy and startup data

The [VirtIO entropy driver](../subsystems/drivers.md#8-virtio-entropy) supplies the bytes for [`getrandom`](https://man7.org/linux/man-pages/man2/getrandom.2.html), two read-only character devices and the [`AT_RANDOM` auxiliary vector entry](https://man7.org/linux/man-pages/man3/getauxval.3.html). A successful exec installs 16 fresh bytes at a 16-byte-aligned stack address. Fork inherits the current stack. The musl probe compares the blocks through a pipe without printing them.

- `cater.posix.getrandom(buf, flags)` returns a byte count or a negative errno. The default blocking mode collects small requests up to 256 bytes across refills. Large requests, interruptions after progress and device reads can return a short count. Callers must check the return value.
- `GRND_NONBLOCK` returns `EAGAIN` when the device is busy. `GRND_RANDOM` limits a call to 512 bytes. `GRND_INSECURE` still uses the same hardware. Combining the last two flags or passing unknown bits returns `EINVAL`, even for a zero-length request. A valid empty request succeeds without accessing memory.
- `/dev/random` and `/dev/urandom` share the hardware. Both support `read`, `ppoll` and `O_NONBLOCK`. Each open has independent status flags. Writable opens fail with `EACCES`. A failed transfer reports `EIO` and `POLLERR`. A wait without progress times out after three seconds. A signal can interrupt the wait.
- With no device, nonempty requests return `ENODEV`. Device nodes and `AT_RANDOM` are absent. Failure of an already attached source during startup fails the exec with `EIO`.

Use [the shell checks](../guides/hardware.md#entropy) for the normal case. The second test boot limits QEMU to 127 bytes every 10 ms. The runner requires the matching device and guest markers. Run `zig build test-services -Dvirtio-rng=false` to exercise service startup without the device.

## GNU runtime

The bundled glibc loader requires `AT_RANDOM` at startup. With
`-Dvirtio-rng=false` the kernel deliberately omits this entry. The loader
can fault before the program reaches `main`. Use the default entropy
device for GNU commands and for the complete self-test and PCI suites.
The service test uses the musl shell to check missing device nodes
when the entropy device is disabled.

The same [pinned Docker Library trees](../../build.zig.zon) used for
static BusyBox carry GNU layers in `latest-1/glibc/<platform>`. The
[packer](../../tools/image/mktar.zig) streams each layer once and checks
regular file names, sizes and target-specific SHA-256 values. Applet
links are skipped. The build uses Zig's GNU 2.36 symbol baseline and
the guest runs the packaged 2.41 runtime.

| Guest files | Role |
| --- | --- |
| `/bin/glibc-test` | [PIE and NPTL test](../../userspace/probes/linux/glibc_test.c) linked by Zig |
| `/bin/getconf`, `/usr/gnu/busybox` | Unmodified commands from the selected archive |
| `/lib/ld-linux-riscv64-lp64d.so.1`, `/lib/ld-linux-aarch64.so.1`, `/lib64/ld-linux-x86-64.so.2` | One interpreter selected by target |
| `/lib/libc.so.6`, `/lib/libm.so.6`, `/lib/libpthread.so.0`, `/lib/libresolv.so.2` | GNU runtime and compatibility libraries |

The kernel accepts [Linux mmap hints](https://man7.org/linux/man-pages/man2/mmap.2.html)
`MAP_DENYWRITE`, `MAP_EXECUTABLE` and `MAP_STACK` without changing page
permissions. The loader still enforces W^X. [Suites 273–279](../../userspace/tests/glibc.zig)
exercise the [commands](../guides/linux.md#gnu-programs), process creation
and thread synchronization. The archive does not provide a full GNU
distribution, locale database, additional NSS backends or arbitrary
third-party dependencies. GNU runtime sources and notices are available
from [Debian glibc](https://sources.debian.org/kernel/glibc/).
