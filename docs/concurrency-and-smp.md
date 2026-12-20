# Concurrency, SMP & Preemptive Scheduler Design

## 1. Day-1 SMP Model

Cater assumes symmetric multiprocessing from initial boot (`qemu-system-riscv64 -smp 4`):

- **Per-CPU State (`src/ke/percpu.zig`)**: A cache-line aligned (`align(64)`) `PerCpu` array is allocated during BSP initialization. Each CPU binds its architectural Per-CPU register (`tp` / `x4` on `riscv64`, explicitly reserved from LLVM codegen via the `reserve_x4` target feature) to `&per_cpu[cpu_id]`.
- **Secondary CPU Bring-Up (`src/hal/arch/riscv64/smp.zig`)**: Secondary harts are awakened via Limine's `MpRequest` descriptors (`goto_address` / `extra_argument`). Each secondary hart switches immediately to Cater's W^X kernel root page table (`satp`), binds `tp`, installs `stvec`, enables software (`SSIE`) and timer (`STIE`) interrupts, marks itself online, and enters its per-CPU idle thread.
- **Inter-Processor Interrupts (IPIs)**: Delivered via `hal.Smp.sendIpi()` (SBI `sPI` extension on `riscv64`) for cross-CPU scheduler wakeups, TLB shootdowns (SBI `RFENCE`), and panic stop broadcasts.

## 2. Strict 7-Rank Lock Hierarchy (`src/ke/sync/lock_order.zig`)

Deadlocks are prevented by enforcing a total order across lock classes. Code holding a lock at rank `R` may only acquire locks with strictly higher rank `R' > R` (or same-rank RunQueue locks ordered by ascending `cpu_id`):

| Rank | Lock Class | Context Rules |
| :---: | :--- | :--- |
| **1** | Sleepable `Mutex` | Thread context only; `spinlock_depth == 0`, interrupts enabled. |
| **2** | VMAR / AddressSpace lock | Protects virtual region `Treap` and page table updates. |
| **3** | Object / `HandleTable` lock | `IrqSpinLock` protecting handle slot table and object state. |
| **4** | IPC `Channel` lock | `IrqSpinLock` protecting paired message queues and peer link. |
| **5** | Memory Allocator (Slab / Buddy PMM) | `IrqSpinLock` protecting slab caches and buddy free lists. |
| **6** | Scheduler `RunQueue` lock | `IrqSpinLock` protecting per-CPU ready queue and thread state transitions. |
| **7** | Console / Log output lock | Leaf `IrqSpinLock`; bypassed via lock-free emergency write on panic. |

### Synchronization Primitives (`src/ke/sync/`)
- **`IrqSpinLock`**: Fair FIFO ticket spinlock that saves and disables local CPU interrupts before spinning, increments `PerCpu.spinlock_depth`, and restores the saved interrupt state on unlock. Prevents single-CPU IRQ-reentry deadlocks and ensures spinlock holders are never preempted.
- **`WaitQueue`**: Intrusive `std.DoublyLinkedList` of blocked `Thread` control blocks.
- **`Mutex`**: Sleepable mutual exclusion lock asserting `spinlock_depth == 0` and interrupts enabled; contended waiters sleep on an internal `WaitQueue` and are awakened deterministically on `unlock()`.

## 3. Preemptive Kernel Thread Scheduler (`src/ke/sched/`)

- **Guard-Paged Stacks**: Every spawned kernel thread receives a dedicated `VmAddressRegion` of `20 KiB`: the bottom `4 KiB` page is deliberately left **unmapped** as a hardware guard page, and the top `16 KiB` is backed by an anonymous `VmObject`. Any stack overflow triggers an immediate, diagnosable Page Fault rather than silent heap corruption.
- **Per-CPU RunQueues**: Each CPU maintains an independent `RunQueue` + dedicated `idle` thread executing `hal.Cpu.halt()` (`wfi`).
- **Context Switching (`context.S`)**: Saves and restores callee-saved registers (`ra`, `sp`, `s0`–`s11` on `riscv64`). Newly spawned threads start inside a clean trampoline that releases the previous scheduler lock, enables interrupts, and calls the thread entry function.
- **User thread teardown**. After publishing the zombie and waking waiters, the exiting CPU drops the [process table lock](../src/subsystems/proc/process.zig) with interrupts still masked. It marks the thread exited and switches away. Only the incoming thread publishes `on_cpu = false`. A reaper waits for that release before freeing the stack or address space. Allowing a temporary preemption between zombie publication and exit would make a runnable thread appear safe to reclaim.
- **Stack reuse**. The [kernel VMAR](../src/mm/vmar.zig) invalidates the removed mapping on all harts before releasing the stack pages and unlocking the virtual gap. The creator, final user and reaper can run on different CPUs. RISC-V uses the SBI remote fence extension for this operation.
- **Preemption & Sleep**: A 100 Hz per-CPU SBI timer tick increments `PerCpu.ticks`, wakes expired sleeping threads, and marks `need_resched` when a thread exhausts its time slice (`5` ticks = `50 ms`), triggering safe preemption on trap exit when `spinlock_depth == 0` and `preempt_disable_depth == 0`.
