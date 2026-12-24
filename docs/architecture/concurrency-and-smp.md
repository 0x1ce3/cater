# Concurrency, SMP & Preemptive Scheduler Design

## 1. Day-1 SMP Model

Cater assumes symmetric multiprocessing from initial boot (`-smp 4` by default):

- **Per-CPU State (`src/ke/percpu.zig`)**: A cache-line aligned (`align(64)`) `PerCpu` array is allocated during BSP initialization. Each CPU binds its architectural Per-CPU register (`tp` / `x4` on `riscv64`, explicitly reserved from LLVM codegen via the `reserve_x4` target feature, or `TPIDR_EL1` on AArch64) to `&per_cpu[cpu_id]`. On x86-64 the kernel GS base selects a CPU slot holding that pointer, the kernel stack and the CPU’s descriptor tables.
- **Secondary CPU bring-up.** The Limine adapter publishes one context per CPU. Each HAL installs the CPU binding, exception vector, kernel page table and idle stack before calling the scheduler. The scheduler sets up the local interrupt controller and timer before unmasking interrupts.
- **Inter-Processor Interrupts (IPIs)**: The scheduler uses `hal.Smp.sendIpi()` for remote wakeups and panic stop requests. RISC-V uses the SBI IPI extension, AArch64 uses a targeted SGI and x86-64 sends a local APIC interrupt. Shared TLB invalidation uses SBI RFENCE, broadcast TLBI or an [APIC NMI](../../src/hal/arch/x86_64/apic.zig). The NMI runs on a separate IST stack and clears the CPU’s pending bit only after reloading CR3. This lets a CPU acknowledge while spinning with maskable interrupts disabled.

## 2. Strict 7-Rank Lock Hierarchy (`src/ke/sync/lock_order.zig`)

Deadlocks are prevented by enforcing a total order across lock classes. Code holding a lock at rank `R` may only acquire locks with strictly higher rank `R' > R` (or same-rank RunQueue locks ordered by ascending `cpu_id`):

| Rank | Lock Class | Context Rules |
| :---: | :--- | :--- |
| **1** | Sleepable `Mutex` | Thread context only; `spinlock_depth == 0`, interrupts enabled. |
| **2** | VMAR / AddressSpace lock | Protects virtual region `Treap` and page table updates. |
| **3** | Object / `HandleTable` lock | `IrqSpinLock` protecting handle slot table and object state. |
| **4** | IPC `Channel`, advisory locks, I/O subscriptions and rings | Separate `IrqSpinLock` instances protect the channel, waiter list and device or pipe buffers. Release a ring lock before notifying subscribers. |
| **5** | Memory Allocator (Slab / Buddy PMM) | `IrqSpinLock` protecting slab caches and buddy free lists. |
| **6** | Scheduler `RunQueue` lock | `IrqSpinLock` protecting per-CPU ready queue and thread state transitions. |
| **7** | Console / Log output lock | Leaf `IrqSpinLock`; bypassed via lock-free emergency write on panic. |

### Synchronization Primitives (`src/ke/sync/`)
- **`IrqSpinLock`**: Fair FIFO ticket spinlock that saves and disables local CPU interrupts before spinning, increments `PerCpu.spinlock_depth`, and restores the saved interrupt state on unlock. Prevents single-CPU IRQ-reentry deadlocks and ensures spinlock holders are never preempted.
- **`WaitQueue`**: Intrusive `std.DoublyLinkedList` of blocked `Thread` control blocks.
- **`Mutex`**: Sleepable mutual exclusion lock asserting `spinlock_depth == 0` and interrupts enabled; contended waiters sleep on an internal `WaitQueue` and are awakened deterministically on `unlock()`.

### Directory lifetime and iteration

The working directory slot uses a rank-3 lock. Readers take a vnode reference inside the lock and drop the lock before a path walk. Writers retain the replacement first and release the displaced reference after unlocking. A directory descriptor supplies its own reference. Fork inherits the working directory independently of descriptor and close-on-exec state.

Each FAT or ext volume has a sleepable mutex protecting its namespace, including the private ext2 volume at `/tmp`. A nonempty directory cannot be removed. A walker retains the next directory under the filesystem lock before releasing its previous reference. Each successful move increments an atomic generation before unlocking. `getcwd` retries if the generation changes while it assembles the path.

Each directory `FileObject` has a sleepable cursor mutex. `getdents64` holds it while gathering records and copying them to userspace, then advances the cursor on success. Directory seeks take the same mutex. Neither operation holds the descriptor table lock during filesystem access. Filesystem code never takes the cursor mutex.

### File mapping lifetime

The [file range table](../../src/subsystems/proc/file_mappings.zig) belongs to one [process image](../../src/subsystems/proc/image.zig). Threads and temporary `vfork` children see the same table. The address space's sleepable `mapping_mutex` serializes live range changes, writeback, fork snapshots and faults that need a provider. A range pins the shared backing and its owner vnode. The volume mutex protects lookup by stable FAT record, cache removal, file I/O and the two scratch pages used to compare pending stores with disk. Fork and middle unmaps retain the backing before publishing another range.

A missing page releases the rank-2 address-space lock before taking the mapping mutex. It then revalidates the mapping and checks whether another thread has already installed the page before taking the volume mutex. User faults enable interrupts while the pager may sleep. The pager loads the page, checks the range again under its address-space lock and records the translation before releasing the volume mutex. Fork inherits the range and file offset. Children install shared translations on first access. Private pages follow the usual CoW rules.

The volume mutex also protects the reverse mapping from file offsets to address spaces and virtual addresses. Eviction and resize remove each affected translation under its own address-space lock, drop that lock and issue a synchronous HAL TLB invalidation across harts. The cache retains the frame throughout. A surviving usercopy pin prevents reuse. Truncation leaves the old file intact if a pin blocks the operation.

Unmap synchronizes the affected range and detaches its resident entries before changing the VMA. If the VMA split fails, the original range can fault back in. Exec and exit detach all translations before releasing their backing references. Exit performs writeback with interrupts enabled before publishing the zombie. Vnode destructors perform no disk I/O.

### Terminal ownership and job control

The rank-3 process lifecycle lock protects the [per-terminal](../../src/subsystems/tty/terminal.zig) session, foreground group, window, modes and input queue. The [supervisor interrupt controller](../subsystems/drivers.md#interrupt-routing) routes UART input to the boot hart. A control character selects all recipients under the same lifecycle lock that serializes foreground changes, fork, session detachment and exit. Serial echo runs after unlocking. Long word erasure emits a bounded cursor operation instead of holding the CPU for a full input buffer of repeated backspaces.

A reader registers an I/O waiter before taking the lifecycle lock. It rechecks the foreground group on every wake and starts a new read timer after a mode change or flush. No copy to userspace, console write or blocking wait holds the lifecycle lock. Group membership changes wake readers to revalidate access. An interrupted timed sleep can enter the usual stop transition, atomically drop the lifecycle lock on the child wait queue and continue against its original deadline.

Each [pseudoterminal](../userspace/terminal.md#pseudoterminals) has separate notification keys for master and slave activity. The same lifecycle lock orders control changes, line edits, output packets, last close and a bounded inventory snapshot. Master writes process up to 256 input bytes per lock acquisition. Echo reserves room for one bounded erase before processing input. Flow control and flushing signals can cross a full queue. A blocked writer releases all locks before waiting for the peer to consume data. Terminal links in the process table are borrowed under the lifecycle lock and disappear before a slot can be reused.

### Advisory file locks

The [descriptor table](../../src/subsystems/proc/fd_table.zig) holds rank 3 while validating a process lock request against the retained description and while withdrawing process locks on close. A request that slept must validate again. An intervening descriptor replacement cannot move its lock to a different file. OFD and whole-file requests retain their description throughout. The last strong release drops those grants before freeing the object.

The rank-4 [registry](../../src/subsystems/vfs/advisory.zig) protects grants, wait records and the staging bank. No allocator, usercopy, sleeping wait or output formatting runs under that lock. The process deadlock check walks current blocking grants and pending process requests across inodes, visiting each pending request at most once.

A blocking request subscribes to a stable inode bucket before testing for conflict. A deferred cancellation retires its wait record on interruption or retry. Release also wakes a blocked process operation whose descriptor closed without a grant. Hash collisions cause a recheck. The registry lock is released before notifying the I/O wait list.

### Kernel log publication

[Kernel logging](../../src/ke/log.zig) prepares a bounded printable message before taking the rank-7 diagnostic lock. That lock serializes console output and the [256 retained entries](../../src/ke/log_history.zig). Concurrent CPUs may sample time in a different order from publication. Each new timestamp is at least the last published timestamp. Panic output bypasses the ring. Raw console writes never enter the history.

The kernel sets an atomic change flag after publication. CPU 0 drains the flag on a timer tick after the scheduler releases its run queue, then notifies the I/O wait list. An application append wakes readers directly after releasing the diagnostic lock. Neither path acquires the wait list lock while holding the diagnostic lock.

[Log readers](../../src/subsystems/vfs/log_stream.zig) register interest before checking for input and release their reader mutex before parking. Each copy samples one bounded record while holding the diagnostic lock, then releases that lock before touching userspace. The per-description mutex protects a shared device position during copyout. A separate mutex protects the system-wide classic position. Overwrite can move the classic position during a fault, so the commit checks both the original sequence and the byte offset. Clear operations only advance a boundary and never rewind it.

### File notification delivery

A rank-4 [registry](../../src/subsystems/vfs/notify.zig) serializes watch updates, ring claims and changes to the parent/component pair. A filesystem may hold its mount mutex when publishing a committed directory change. An access or close can read the same pair under the registry lock alone. No queue retains the filesystem target. The last release detaches the queue under the registry lock. A pending wake batch holds numeric keys only. Notifications are sent after dropping the registry lock.

A read subscribes before inspecting the head. It claims one complete event and copies the encoded bytes outside the registry. Success consumes exactly that record and faults release the claim without advancing the cursor. A producer never coalesces with an in-flight head. A second reader can proceed after the claim is released. Descriptor snapshots copy watch numbers, inode numbers, masks and queue length under the same lock and format them after unlocking.

### Pipe reservations

Each end pins the shared ring. The [reader](../../src/subsystems/vfs/pipe.zig) subscribes before checking the queue and copies one prefix under the rank-4 lock. At most one reader owns the head. The claimed bytes count toward occupancy, so append and resize preserve them. Completion consumes only the accepted prefix and releases the rest. A failed copy or destination write releases the claim with zero consumption. A full destination pipe causes a retry after dropping the source claim. Two pipe locks are never held together.

Resize allocates outside the lock, rechecks the current byte count while locked and copies the logical sequence including wraparound. The old buffer is freed after unlocking. Notifications wake blocked readers and writers after the ring becomes observable, including atomic writers waiting for more than one free byte. Separate readable and writable edges support epoll.

[Regular file transfers](../../src/subsystems/vfs/file_object.zig) take shared cursor mutexes in order of the open description addresses. Explicit offsets skip their cursor. A file-to-pipe transfer releases its cursor before sleeping for output space and samples it again after waking. Local streams and TCP reserve input before the pipe append and commit only if the append succeeds.

### I/O waits and deadlines

The [I/O waiter](../../src/ke/sync/io_wait.zig) links one stack node per call under a rank-4 IRQ lock. Its keys are object addresses used only for equality. A `ppoll` scan registers the descriptor table and at most two keys per entry before sampling state. Closing or replacing a file wakes the table subscribers. Each new scan looks up the current file again. Reusing an address may force an extra scan, but the subscriber never follows a stale pointer.

1. A provider publishes state before signaling. Registering first ensures an earlier change is visible in the predicate and a later change sets the notification bit. A transport wait registers under the interface mutex and releases it before parking.
2. A latched event skips the sleep. Otherwise the [scheduler](../../src/ke/sched/scheduler.zig) takes the home run queue at rank 6 while holding the subscription lock, marks the thread `waiting_io` and links a finite deadline into the sleep list. It releases the outer lock with interrupts still disabled before switching.
3. The timer and notifier both take the home queue. Only the winner removes a finite timer and moves the thread to the ready list. A late notification cannot wake an ordinary mutex wait. An infinite wait has no timer node.
4. The caller unregisters before the stack frame expires and rechecks the predicate against the original absolute deadline. This also handles a peer consuming the input first. The stack registration ends on immediate return, timeout or copy fault.

Notifications search the active registrations and coalesce repeated signals. The list is bounded by the number of waiting threads and each descriptor scan is bounded by the 64-entry ABI. The 100 Hz scheduler tick still limits timeout precision. The network timer still advances protocol retries and reclaims closed endpoints.

### Event descriptors and epoll

The [counter and timer implementation](../../src/subsystems/vfs/event_file.zig) reserves a read under its rank-3 source lock. It drops the lock during usercopy. Commit subtracts just the sampled count, preserving concurrent writes. A timer replacement increments the revision, so an old read cannot consume a new schedule. An unexpired timer contributes its absolute deadline to the current waiter. A rearm wakes the waiter to recompute that minimum.

The [epoll registry](../../src/subsystems/vfs/event_poll.zig) holds weak links under a separate rank-3 lock. Final file release unlinks every observer before freeing the vnode. A scanner uses [`tryRetain`](../../src/ob/object.zig) while that lock protects storage, releases the lock and asks the source for readiness. It checks the registration token again before claiming a delivery. A concurrent modification or deletion invalidates that token. An output fault releases the claim without disarming the watch. No file reference is dropped under the registry lock.

The rank-4 I/O lock protects a hash table of persistent observer links. A scanner subscribes using a temporary stack waiter before sampling the source. It transfers up to two keys to the observer before unregistering the waiter. A concurrent notification invalidates the aggregate scan. Producers record edge directions and wake matching waits without calling into the VFS or allocating. A two-level nesting limit bounds both forwarding and recursive polls. Each set scans at most 64 slots, rotating after each delivered event.

### Local socket queues and descriptor publication

The [descriptor table](../../src/subsystems/proc/fd_table.zig) pins all source files under one rank-3 lock. A sender drops this lock before entering the [local transport](../../src/subsystems/net/local.zig). One rank-4 lock protects endpoint queues and the [identity and name indexes](../../src/subsystems/net/local_index.zig). The lock serializes graph checks with changes to queued file references. An edge runs from the receiving queue to the inbox of a socket carried in a message. A listener owns its unaccepted children, so the bounded walk visits these edges as well. The check rejects cycles before linking a message.

Peer links contain a boot-unique socket ID and a notification key. Lookups use the ID under the transport lock. The I/O wait code compares the key as an integer and never dereferences it. A blocked sender or connector subscribes to both endpoints before looking up the original peer again. A replacement at the same pathname cannot acquire an old connection.

Path lookup, creation and unlink run outside the transport lock. Binding reserves the endpoint while the ext driver creates a socket inode. The transport publishes the inode number as its lookup key. The optional native cleanup operation snapshots this number and the path under the transport lock, then the ext driver checks the VFS inode and removes the entry under the same mount mutex. A reused disk inode receives a fresh VFS number. A renamed or replaced entry is left alone.

A retained open file description pins the endpoint. A reader reserves the head under the transport lock, then releases the lock before touching the descriptor table or user memory. Writers cannot coalesce into a reserved head. Reserved descriptor numbers stay invisible to lookups, duplication and fork. `finishMany` publishes the group under one table lock after all output copies succeed. On failure it releases every reservation and the head stays queued. `pipe2` and `socketpair` use the same publication rule.

Waiters subscribe before checking readiness. No spinlock spans a sleep. An accept reserves the head until the caller's address copy finishes. Read shutdown detaches every pending child except this reserved head. A failed copy after shutdown detaches that child too. Final close removes the socket ID and moves unread messages and pending accepts to detached lists. A single drainer releases files outside the lock, so nested final closes add work to the lists without recursing down the entire chain of queues.

### Thread lifetime

A process owns its live [tasks](../../src/subsystems/proc/task.zig). The lifecycle lock protects membership, exit status, exec ownership and the retired task count. Creation publishes the task before it becomes runnable. A failed clone discards its unpublished stack. Shared roots require [remote invalidation](memory-management.md#shared-address-spaces) before private frames can be recycled.

An exiting member stops accepting signals, processes its registered robust list and clears the join word. If other members remain, it transfers its task to the reaper with interrupts masked until the final switch. The reaper waits for `on_cpu` to clear before unmapping the kernel stack. It decrements the retired count only after releasing the task. The last member waits for that count to reach zero, releases shared resources and publishes one wait status. The parent or detached-child reaper waits for the final stack before freeing the address space. Exec uses the same drain with one surviving member.

Each process owns one live image reference and one page-table root reference. The last live owner finishes file mappings in thread context. Exec then activates its replacement before dropping the old root. An exiting process keeps its root through the last task's `on_cpu` barrier. A killed creator can therefore leave its `vfork` child running without invalidating the child's stack or shared mappings.

A `vfork` caller waits on the parent's child queue under the lifecycle lock. Every wake repeats the PID lookup, including after automatic reaping. No child pointer crosses a sleep. Exec clears the child's pending state after installing its new image. Exit clears it on publication of the zombie. Signals that could run a handler on a borrowed user stack remain pending. A fatal kill, group exit or concurrent exec can end the caller's wait without returning it to the old user context.

### CPU migration

The [scheduler](../../src/ke/sched/scheduler.zig) publishes the effective CPU mask under the task's rank-6 queue lock. A remote running target outside that mask receives an IPI. Queued, stopped and sleeping threads keep their membership. A thread can reach the transfer point only on its private stack with interrupts masked and no lock held, after any signal delivery and before resuming user accounting.

1. The old CPU selects an allowed destination and verifies it again under its queue lock. The thread becomes ready but stays off both ready lists. The source selects another thread or its own idle context and switches the page table and stack.
2. The incoming context records the move, clears `on_cpu` and publishes the new owner with release ordering. The moving thread is still live. Only a thread that published its final exit can be reaped. The source drops its lock before publishing work to the destination, so opposing moves cannot deadlock.
3. The destination resumes the saved context with its own per-CPU binding, synchronizes the instruction cache and checks the latest mask before returning. An update during transfer may require another move.
4. Usage readers, wakeups and affinity writers acquire the recorded owner's queue and recheck ownership under the lock. A mismatch retries from the current owner. The process lifecycle lock stabilizes task membership for snapshots. Usercopy follows release of all scheduler and lifecycle locks.

### CPU accounting

The [scheduler](../../src/ke/sched/scheduler.zig) samples a single monotonic timestamp at a switch. The home run queue protects each thread's current interval, accumulated times, resolved page faults and switch counts. The trap hook closes the user interval on entry. Deferred signals finish before user time resumes. Interrupts received in kernel mode continue the kernel interval. A blocked or preempted task accrues no time off CPU.

[Resource sampling](../../src/subsystems/proc/usage.zig) takes the lifecycle lock, then samples one home queue at a time. Task membership stays stable while active intervals are read at successive timestamps. The VM lock serializes the resident count. An atomic high-water mark avoids taking the VM lock from the lifecycle lock. Exec retains the old peak. Retiring threads move their sample into the process total when unlinked. The last thread remains visible until the zombie freezes the total. Only a consuming final wait adds the whole subtree to its parent.

### System accounting

Each [run queue](../../src/ke/sched/scheduler.zig) owns a [CPU meter](../../src/ke/sched/meter.zig). A real switch closes the previous interval and charges the incoming kernel or idle context. Traps and returns use the same timestamp as thread accounting. Changing a running thread's nice level splits its user interval under the owner lock. A thread that exits leaves its charged time in the CPU totals.

The ready tree tracks its size on insertion and removal. Each timer samples the queued entities and the running non-idle thread once per second. Three independent fixed-point exponential averages decay over 60, 300 and 900 seconds. A delayed tick advances the missed seconds using the latest queue depth and exponentiation by squaring. Only the local lock is needed in the timer path. The observer adds CPU averages before converting the 32 fractional bits to the 16 used by Linux.

[Whole-system sampling](../../src/subsystems/monitor.zig) releases the frame, slab and process locks before visiting each online CPU independently. Rows are coherent per CPU. Migration and task exit can change the population between rows. The totals include all online CPUs even when the caller requests a short array. First publication and final exit update the live task counter. Moving to another queue does neither. The [file cache](../../src/subsystems/vfs/fat_vfs.zig) counts occupied slots atomically across separate volumes and final releases. Aliases of one page use one slot.

### Process timers

The [per-process table](../../src/subsystems/proc/timers.zig) holds three interval timers and 16 POSIX slots. The lifecycle lock serializes creation, arming, delivery, thread exit and exec. An ID is reserved before copying it to the caller. The reservation stays hidden during usercopy and a failed copy releases it.

CPU 0 checks the active count after dropping its run queue lock. When work exists it takes the lifecycle lock and samples one home queue at a time. Timers on the same process share a CPU sample. A periodic timer advances by all elapsed periods in one operation. A full real-time queue or a reserved signal keeps the expiration due for retry. A descriptor read records delivery only after successful usercopy.

A CPU sleep links a stack-owned request under the lifecycle lock. The waiter subscribes before checking its deadline. A tick latches completion or clock loss and wakes that request. The waiter unlinks before returning, including on interruption. No polling thread runs against the sleeping process's CPU budget.

### Resource reservations

The [resource table](../../src/subsystems/proc/limits.zig) uses the lifecycle lock for pair exchanges, inheritance and task, signal and timer reservations. A thread creator reserves its slot before copying TIDs. A signal read keeps its charge through usercopy. A POSIX timer reserves one slot at creation and its notification cannot charge the same slot twice. The CPU budget shares the timer scan after the scheduler drops the run queue lock.

Descriptor allocation samples its atomic ceiling under the table lock. The local transport counts queued references while holding the queue lock, including messages reserved for receive. A peek or failed delivery keeps the charge. Consumption and teardown release it before dropping the file references outside the lock.

Regular writes sample the byte ceiling once per system call. They gather one page from userspace before taking the file cursor and filesystem locks. The filesystem chooses the append position and clips the prefix with the same lock held. Size changes check the old length under that lock as well. A rejected operation sends `SIGXFSZ` only after the file locks have been released.

A memory query takes a root reference while the lifecycle lock protects the PID and its current image. It then drops that lock before taking the lower-ranked VM lock. The root reference protects page tables without extending the lifetime of writable file mappings. The last observer can release the old root after exec or reap. Usercopy runs after releasing both locks. See [mapping budgets](memory-management.md#mapping-budgets) for how each check and VMA change share one critical section.

### Futex synchronization

A waiter registers a stack token before testing the user word. The kernel resolves any fault before holding the rank-2 VM lock and compares the aligned word under the rank-3 queue lock. A wake marks the entry and notifies its rank-4 I/O registration. The waiter releases both locks before blocking and removes its entry under the queue lock before returning. A wake that beats cancellation takes priority. Expired entries cannot consume a wake.

Private keys use the address space and user address, so a CoW fault cannot strand a waiter. Shared mappings use a physical word key. A retained frame prevents reuse during a wait. Requeue acquires a reference to the destination before taking the source VM lock. The destination replaces the old key under the queue lock. The [tests](../../user/linux/futex.c) exercise both key types and signal interruption after requeue.

### Process inspection

[Procfs observations](../../src/subsystems/procfs/observe.zig) copy task and process IDs under the lifecycle lock and sort the bounded list after unlocking. A directory retains numbers only. Child lookup validates each identity again. File records own their bytes. These references let readers survive exit without pinning a process table slot.

CPU samples follow the existing lifecycle to run queue order. Memory queries retain the [image](../../src/subsystems/proc/image.zig) and drop the lifecycle lock before taking the VM lock. The executable vnode and argument bytes move together with a successful image replacement. A descriptor lookup pins the process first, drops the lifecycle lock and takes the fd table lock to retain the file and copy its close-on-exec bit together. Cursor reads can then use the file mutex. Formatting, path reconstruction and last-reference release happen outside the table locks.

### Process groups and waits

The [process table](../../src/subsystems/proc/process.zig) publishes a process together with its first task, inherited group and session, and signal state. Failed initialization discards an unstarted task. The process table lock also serializes the parent's final opportunity to set a child's group with the point where exec becomes irreversible. Group signals walk the bounded table under that same lock. A group can outlive its leader.

[Membership changes](../../src/subsystems/proc/groups.zig) collect stopped groups before an exit, reassignment or session change. A second check after the change sends hangup and continue only to newly orphaned groups that still contain a stopped job. No allocation, user copy or blocking operation occurs in either scan.

A wait for the current group binds its selector once. Group changes wake the affected parent for a fresh eligibility check. Consuming a zombie removes it under the lock and wakes other waiters so exactly one thread owns its final reference. A non-consuming wait copies the status while the lock protects it. Both paths release the lock before usercopy. The last owner observes the scheduler's `on_cpu` barrier before reclaiming the stack.

### Process signals

The rank-3 process table lock serializes signal producers, child transitions and reparenting. Process signals select one eligible task under the same lock. A directed queue stays with its TID. Group exit and exec set the interrupt predicate on every departing thread. Signal delivery and the detached-child reaper release the lifecycle lock before user copies or reference drops. The reaper observes the same final `on_cpu` barrier as a parent collecting a zombie.

A [signal file](../../src/subsystems/proc/signal_file.zig) owns a shared atomic filter. A poll or blocking read watches both the filter and the calling process's signal queue before checking pending state. Under the lifecycle lock the reader reserves the oldest matching record for one signal number, then drops the lock for usercopy. The reservation occupies its FIFO slot and prevents other readers and handlers from overtaking it. Commit removes the original record and rollback exposes it again. A concurrent discard invalidates the reservation so completion cannot remove a newly posted replacement. Releasing the reservation wakes competing readers without reporting a fresh input edge.

An interruptible wait has one extra key for the current thread's atomic interrupt flag. After subscribing, it samples the flag with acquire ordering. Posting an eligible signal publishes the flag with release ordering and notifies the key. Channels, pipes and the UART use the same registrations as poll, releasing their rank-4 device locks before notification. A child wait uses its existing queue under the process table lock. Only the user-return hook installs handler frames, so a nested supervisor interrupt cannot redirect a kernel continuation.

## 3. Preemptive Kernel Thread Scheduler (`src/ke/sched/`)

- **Interrupt stacks**. Each online CPU owns a separate 16 KiB VMAR stack with a 4 KiB unmapped guard. The HAL leaves the trap frame on the interrupted stack and runs timer, IPI and device callbacks on the CPU stack with interrupts masked. They cannot block or switch threads. Trap entry on [RISC-V](../../src/hal/arch/riscv64/trap_entry.S), [AArch64](../../src/hal/arch/aarch64/trap_entry.S) and [x86-64](../../src/hal/arch/x86_64/trap_entry.S) restores the interrupted stack before preemption or user return. The first kernel suite checks distinct mappings, guard pages and timer delivery on each CPU.
- **Guard-Paged Stacks**: Every spawned kernel thread receives a dedicated `VmAddressRegion` of `36 KiB`: the bottom `4 KiB` page is deliberately left **unmapped** as a hardware guard page, and the top `32 KiB` is backed by an anonymous `VmObject`. The interrupted thread must accommodate the trap frame and a run queue switch while a syscall may still hold a deep stack of user copies. The third kernel suite checks each worker's guard, touches four pages of live data and verifies that data after a timer interrupt and a yield.
- **Per-CPU RunQueues**: Each CPU maintains an independent `RunQueue` + dedicated `idle` thread executing `hal.Cpu.halt()` (`wfi`).
- **Context Switching (`context.S`)**: Saves and restores callee-saved registers (`ra`, `sp`, `s0`–`s11` on `riscv64`, `x19`–`x30` and the stack pointer on `aarch64`, `rbp`, `rbx`, `r12`–`r15` and `rsp` on `x86_64`). Newly spawned threads start inside a clean trampoline that releases the previous scheduler lock, enables interrupts, and calls the thread entry function.
- **User thread teardown**. After publishing the zombie and waking waiters, the exiting CPU drops the [process table lock](../../src/subsystems/proc/process.zig) with interrupts still masked. It marks the thread exited and switches away. Only the incoming thread publishes `on_cpu = false`. A reaper waits for that release before freeing the stack or address space. Allowing a temporary preemption between zombie publication and exit would make a runnable thread appear safe to reclaim.
- **Stack reuse**. The [kernel VMAR](../../src/mm/vmar.zig) invalidates the removed mapping on all CPUs before releasing the stack pages and unlocking the virtual gap. The creator, final user and reaper can run on different CPUs. RISC-V uses the SBI remote fence extension for this operation.
- **Preemption & Sleep**: A 100 Hz per-CPU SBI timer tick increments `PerCpu.ticks`, wakes expired sleeping threads, and marks `need_resched` when a thread exhausts its time slice (one to five ticks, 10–50 ms), triggering safe preemption on trap exit when `spinlock_depth == 0` and `preempt_disable_depth == 0`.

### Weighted scheduling

Each [ready queue](../../src/ke/sched/fair.zig) stores an intrusive treap keyed by virtual CPU service and a FIFO sequence number. The running entity stays out of the tree. At a tick, a switch or a weight change, the CPU charges the elapsed microseconds to its current thread under the rank-6 lock. Each nice step multiplies the charge rate by about 1.25 using integer arithmetic. Idle-class tasks pay 128 times the default rate and receive one tick per slice. The per-CPU halt thread is separate and runs only when no entity is ready.

The queue advances its minimum service using the current entity and the leftmost node. On wake the queue clamps an old key to that floor. A [migration](#cpu-migration) subtracts the source floor and adds the destination floor, preserving excess service. Sleeping and switching CPUs cannot accumulate credit. Equal keys rotate in arrival order. On preemption the current thread competes with all ready threads. An explicit yield gives one ready peer a turn.

Normal wakeups request dispatch immediately. Batch and idle arrivals can wait until a slice boundary when a normal or batch thread is running. A halted CPU always receives a remote wakeup. A [policy update](../../src/subsystems/proc/scheduling.zig) holds the process lifecycle lock across the permission check and change. It takes the current queue owner lock for each observation, accounts a running interval at the old weight, shortens the remaining slice if needed and requests rescheduling when a competitor is present. A blocked thread keeps its wait registration intact.
