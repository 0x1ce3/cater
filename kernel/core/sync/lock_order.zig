//! 7-rank SMP lock hierarchy definitions.
//!
//! Codifies the total acquisition order documented in `docs/architecture/concurrency-and-smp.md`
//! so every lock acquisition across Cater explicitly declares its rank.
//! Holding a lock of rank `R` only permits acquiring locks with rank `R' > R`
//! (or same-rank `scheduler_rq` locks in strictly ascending `cpu_id` order).

/// Strictly ordered kernel lock hierarchy ranks (1 = outermost, 7 = leaf).
pub const LockRank = enum(u8) {
    /// Sleepable mutexes (thread context only; `spinlock_depth == 0`, IRQs enabled).
    sleepable_mutex = 1,
    /// Virtual memory address region (`VmAddressRegion`) and address space locks.
    vmar = 2,
    /// Kernel object and capability `HandleTable` locks.
    object_handle = 3,
    /// Bidirectional IPC `Channel` locks.
    ipc_channel = 4,
    /// Slab heap and Buddy physical frame allocator locks.
    memory_alloc = 5,
    /// Per-CPU scheduler `RunQueue` locks (ordered by ascending `cpu_id` if locking two).
    scheduler_rq = 6,
    /// Leaf diagnostic/console output lock (bypassed during fatal panic).
    console_log = 7,
};
