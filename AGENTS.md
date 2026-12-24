# AGENTS.md — Cater Engineering Handbook

This document defines the architectural invariants, coding rules, build/test gates, and Git workflow that all human contributors and AI coding agents **must** obey when working in the **Cater** repository.

## 1. Architectural Vision & Invariants

Cater is a **64-bit operating system** written in **Zig 0.17.1**. It boots
RISC-V 64 and AArch64 on QEMU `virt` and x86-64 on `q35`. RISC-V is the
default. Use **Cater Kernel**, **Cater SDK**, **Cater Native ABI** and
**Linux ABI** for the individual components. The repository and Zig
package are `cater`.

### Non-Negotiable Design Rules

1. **Strict Layered Dependencies (Top-Down Only)**:
   - **Public ABI (`abi/`)** provides the `cater_abi` module to kernel and SDK code. Keep wire records independent of both implementations.
   - **Layer 0 (`kernel/lib/`, `kernel/boot/`, `kernel/hal/`)**: Pure freestanding utilities, boot protocol translation (`Limine` -> neutral `BootInfo`), and compile-time verified CPU/ISA HAL (`hal/arch/<arch>`).
   - **Layer 1 (`kernel/core/`)**: Microkernel core (per-CPU context, synchronization, lock hierarchy, scheduler with `satp` switching and SMP `on_cpu` reaping barrier, monotonic time, structured logger, panic unwinder).
   - **Layer 2 (`kernel/memory/`, `kernel/objects/`, `kernel/ipc/`)**: 3-tier memory subsystem (Buddy PMM + `PageFrame` DB, Slab heap, VMAR/VMO, per-process CoW `AddressSpace`, permanent `SUM=0` HHDM `usercopy`), unified reference-counted `ObjectHeader`, capability `Rights` & generation-tagged `HandleTable`, and bidirectional `Channel` IPC.
   - **Layer 3 (`kernel/drivers/`, `kernel/fs/`, `kernel/net/`, `kernel/process/`, `kernel/tty/`)**: Runtime-discovered platform/peripheral drivers (via `libfdt` DTB, including NS16550A RX through PLIC, APLIC or APLIC-IMSIC) behind VTable interfaces, plus modular in-kernel executive subsystems (`kernel/fs/procfs/` process inspection, `kernel/fs/vfs/` VFS + `FileObject` and `kernel/process/` `Process`, `FdTable`, W^X ELF64 loader).
   - **Layer 4 (`kernel/syscalls/`)**: Dual coexisting syscall ABI personalities (`linux` target-specific Linux ABI `< 0xCA7E_0000` and `native` Cater Object/Handle/Channel ABI `>= 0xCA7E_0000`).
   - **Startup** in `kernel/main.zig` and `kernel/startup/` assembles layers and injects devices, mounts and the initial terminal. Keep concrete policies out of lower layers.
   - **Userspace (`userspace/`)**: Standalone U-mode binaries cross-compiled into `initrd.tar`; strictly forbidden from importing internal kernel packages (use only local user modules, the Cater SDK, `std` and `cater_abi`).
   - **Host tools (`tools/`)** access disk formats through `disk_tools` and `disk_formats`. Never pull live mounts, scheduler state, VM or drivers into offline utilities.
   - **Dependency checks** in `tools/checks/layers.zig` reject cycles between files and directories at every depth, invalid layer or module imports and inactive target violations. Keep the graph acyclic within each layer as well.
   - Lower layers **never** import higher layers directly; upward notifications use callbacks, VTables, or trap dispatch hooks.

2. **Zero Architecture Leakage into Core Kernel**:
   - `builtin.cpu.arch` is **strictly forbidden** inside `kernel/core/`, `kernel/memory/`, `kernel/objects/`, `kernel/ipc/`, `kernel/fs/`, `kernel/net/`, `kernel/process/`, `kernel/tty/`, and `kernel/syscalls/`.
   - All CPU-specific operations (CSRs, page table formats, context switching, trap vectors, Per-CPU register binding, IPIs) reside under `kernel/hal/arch/<arch>/` and are statically verified at compile time by `kernel/hal/hal.zig`.
   - Never hardcode board MMIO addresses (such as QEMU `virt` UART `0x1000_0000` or PLIC `0x0C00_0000`) inside `kernel/hal/arch/`; discover platform peripherals dynamically via `kernel/drivers/bus/fdt.zig`.

3. **64-Bit Higher-Half + HHDM**:
   - Kernel executes in the higher half (`0xFFFF_FFFF_8000_0000` on `riscv64` with `.code_model = .medany`).
   - All usable physical RAM is linearly mapped via the Higher-Half Direct Map (HHDM). Always use strongly typed `mm.PhysAddr` and `mm.VirtAddr` rather than raw `usize` / `u64` integers.

4. **Day-1 SMP Concurrency & Lock Ordering**:
   - Never introduce unprotected mutable global state.
   - Respect the strict 7-rank lock order defined in `docs/architecture/concurrency-and-smp.md` and `kernel/core/sync/lock_order.zig`:
     1. Sleepable `Mutex` (thread context only, `spinlock_depth == 0`, IRQs enabled)
     2. VMAR / AddressSpace lock
     3. Object & `HandleTable` lock (`IrqSpinLock`)
     4. IPC `Channel` lock (`IrqSpinLock`)
     5. Slab / Buddy PMM lock (`IrqSpinLock`)
     6. Scheduler `RunQueue` lock (`IrqSpinLock`, ordered by ascending `cpu_id` when locking two CPUs)
     7. Diagnostic / Console sink lock (`IrqSpinLock`, leaf lock; bypassed lock-free during panic)
   - Never sleep, block, or acquire a `Mutex` while holding any `SpinLock`/`IrqSpinLock`.

5. **Pragmatic Reuse of Proven Dependencies**:
   - External wheels are pinned by exact commit hash in `build.zig.zon` (`limine`, `flanterm`, `dtc/libfdt` and the BusyBox and Alpine musl fixtures).
   - C dependencies must be completely wrapped inside safe, idiomatic Zig modules (`kernel/drivers/bus/fdt.zig`, `kernel/drivers/video/fb_console.zig`). Raw C pointers must never leak into kernel core packages.

## 2. Zig 0.17.1 Conventions & Code Style

- **Formatter**: `zig fmt` is canonical and non-negotiable. Run `zig build fmt` before committing and verify `zig build fmt-check`.
- **Line Endings**: LF (`\n`) everywhere (enforced by `.editorconfig` and `.gitattributes`).
- **Naming**:
  - Types & namespaces returning types: `PascalCase` (`PageFrame`, `VmObject`, `HandleTable`).
  - Functions & methods: `camelCase` (`allocPages`, `switchContext`, `takeForTransfer`).
  - Variables, fields, constants, files, directories: `snake_case` (`ref_count`, `boot_info.zig`).
- **Zig 0.17.1 Specifics**:
  - Prefer `std.lang` over deprecated `std.builtin`.
  - Use lowercase calling conventions: `callconv(.c)`, `callconv(.naked)`.
  - Use `std.debug.FullPanic(fn ([]const u8, ?usize) noreturn)` for root panic wiring.
  - Use intrusive `std.DoublyLinkedList` (`Node` + `@fieldParentPtr`) and `std.Treap` for zero-allocation kernel lists and interval trees.
  - Use unmanaged `std.ArrayList(T)` (`.empty`) and `std.bit_set.Static` / `std.bit_set.Dynamic`.
  - Disable floating-point and vector extensions (`-f`, `-d`, `-v`) in the kernel target and confine user F/D register saves and restores to the RISC-V HAL trap assembly. Reserve `x4` (`tp`) exclusively for Per-CPU context on `riscv64`.
- **Documentation & Comments (100% English)**:
  - Every `.zig` file must begin with a `//!` module doc comment stating responsibility, layer, and concurrency/safety invariants.
  - Every `pub` symbol must have a concise `///` doc comment.
  - Inline comments explain *why* (hardware semantics, memory ordering, lock assumptions), never restate trivial code.
  - All documentation under `docs/`, `AGENTS.md`, `README.md`, code comments, log strings, and Git commits must be in English (`README.zh-CN.md` is the sole Simplified Chinese document).

## 3. Source layout and testing

- Register executable names and source paths in `tools/maintenance/artifacts.zig`. Put PID 1 and `svc` in `userspace/init/`, the shell in `userspace/shell/`, daemons in `userspace/services/` and other commands by function in `userspace/apps/`.
- Keep default files in `config/rootfs/etc/`. System release, kernel release and package version belong to `os-release`, `kernel/core/identity.zig` and `build.zig.zon` respectively. Keep `zig build` and `zig build run` free of test executables and probe libraries. Use `-Dprobes=true` for manual validation and `test-qemu` for both self-test suites.
- Keep directories shallow. Add a directory only for an independent responsibility with a clear dependency boundary. Prefer a cohesive file to arbitrary size limits.
- Place small Zig tests next to the implementation. Use a sibling `*_test.zig` for large suites that can use existing APIs. Preserve private interfaces.
- Keep kernel integration tests in `kernel/tests/`, guest suites in `userspace/tests/` and Linux probes in `userspace/probes/linux/`. Commands and the SDK may never import test support. Share helpers only across callers with the same lifetime and cleanup rules.
- Register ABI tests under `abi/mod.zig` and host tests under `kernel/host_tests.zig`, `userspace/host_tests.zig`, `userspace/sdk/host_tests.zig`, `tools/host_tests.zig` or `tools/disk/host_tests.zig`. The layer scanner runs separately. Check guest suite ordering, negative cases, both boots and the host report after changing test dispatch.
- Follow the [test guide](docs/development/testing.md). Use `zig build -j1` on constrained hosts and pass `-j1` to each test command. Do not overlap local builds, QEMU sessions or pruning.
- Keep both READMEs aligned. Put examples in [guides](docs/README.md#using-the-guest), contracts in the reference documents and detailed verification notes in [history](docs/history/).
- Before merging, run `zig build fmt-check`, `zig build test` and `zig build`. Run `zig build test-qemu` for kernel or guest changes and the appropriate device fixtures. Check documentation with `python scripts/check_docs.py` and scripts with `python -B scripts/test_checks.py`.

## 4. Git development workflow

- Update the [roadmap](docs/roadmap.md) after every task, recording scope, completed checks, pending verification and remaining limits. Separate completed work, partial work and plans. End each milestone report with a proposed next milestone, tasks and verification.
- Create a descriptive topic branch from `main`. Use `feat/`, `fix/`, `refactor/`, `docs/`, `test/`, `build/` or `ci/` without tool names. Plan one complete functional area including ABI, SDK, commands, diagnostics, errors, documentation and tests where applicable. Refactor the owning layer when needed.
- Make atomic, formatted, buildable commits. Separate moves from changes in behavior. Follow the [commit guide](CONTRIBUTING.md#commit-messages) and enable `zig build setup-hooks`.
- Use English `type(scope): imperative summary` with one optional lowercase scope. Types are `feat`, `fix`, `refactor`, `perf`, `test`, `docs`, `build`, `ci`, `chore` and `revert`. Prefer stable component names such as `ke`, `net` or `sdk`. Start the summary with a lowercase verb. Use at most 72 characters and no final period.
- Describe the actual change. For nontrivial work add a blank line and explain motivation, constraints and compatibility implications. Use `(M<number>)` only at the end of numbered merge titles. For example, use `feat(log): support system logging and rotation (M68)`.
- Merge once per verified milestone using `git merge --no-ff`. Keep all CI jobs available. Use the [CI selection rules](docs/development/ci.md) for ordinary changes. Request combined acceptance with a separate `CI: full` footer on major module merges. Check hosted results. Do not use skip directives.
- Push only verified `main` to `origin` under the maintainer's authorization. Never force-push or publish work in progress.
- After validation, remove obsolete generated files and temporary logs. Stop builds before `zig build prune`. Preserve `.cater/`, earlier per-family disks, `cater-data.img`, pinned packages, local tools, history and user files.
