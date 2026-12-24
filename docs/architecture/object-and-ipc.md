# Object Model, Capability Handles & Channel IPC

## 1. Unified Kernel Object Lifecycle (`kernel/objects/object.zig`)

The [object API](../../kernel/objects/object.zig) exports the [intrusive header](../../kernel/core/object_header.zig) used by Layer 1 threads. All kernel object types draw IDs from one atomic counter, including objects created before the first handle table.

Every kernel-managed resource in Cater embeds `ob.ObjectHeader` as a known intrusive field:

```zig
pub const ObjectHeader = struct {
    magic: u32 = 0xCA7E_50B1,
    obj_type: ObjectType,
    ref_count: std.atomic.Value(u32) = .init(1),
    koid: u64,
    vtable: *const ObjectVTable,
};
```

- **Reference Counting**: `retain()` uses `.monotonic` atomic fetch-add; `release()` uses `.acq_rel` fetch-sub (matching standard C++/Rust Arc memory ordering) so all prior mutations by other CPUs happen-before `vtable.destroy(header)` runs when the count reaches zero.
- **Kernel Object ID (`koid`)**: Monotonically allocated 64-bit global identifier uniquely naming every object for diagnostics, tracing, and IPC auditing.
- **Type Safety**: `asObject(comptime T, header)` validates both `header.magic` and `header.obj_type` before computing `@fieldParentPtr("header", header)`.

## 2. Capability Rights & Generation-Tagged Handles (`kernel/objects/rights.zig`, `kernel/objects/handle.zig`)

Inspired by Zircon and seL4 capability tables, access control is attached to **handles** rather than ambient global authority:

- **`Rights` Bitmask**: Packed 32-bit capability set (`read`, `write`, `execute`, `map`, `duplicate`, `transfer`, `wait`, `manage`).
- **Monotonic Attenuation**: `HandleTable.duplicate(handle, new_rights)` requires the source handle to hold `Rights.duplicate` and computes `effective = source.rights.intersect(new_rights)`. Rights can only be reduced, never amplified.
- **ABA Protection**: Every 32-bit `Handle` encodes `{ index: u20, generation: u11, valid: u1 }`. Closing a handle increments the slot's generation counter, guaranteeing that stale handle values fail lookup deterministically even after a slot is reused.

## 3. Bidirectional Channel IPC (`kernel/ipc/channel.zig`)

`Channel` is the foundational message-passing transport connecting kernel subsystems, drivers, and future userspace services:

- **Paired Endpoints**: `Channel.createPair(allocator)` constructs two linked `*Channel` objects (`ep0`, `ep1`), each holding a peer pointer protected by a shared `IrqSpinLock`.
- **Capability Transfer**: A single `ChannelMessage` carries both inline byte payload (up to 4 KiB per message) and an array of up to 8 capability `TransferredHandle` entries (`*ObjectHeader` + attenuated `Rights`):
  - `write(sender_table, payload, handles)` atomically removes each handle from `sender_table` (requiring `Rights.transfer`), enqueues the message onto the peer's inbox, and wakes any thread blocked in the peer's `WaitQueue`.
  - `read(receiver_table, out_bytes, out_handles)` dequeues the oldest message (blocking if empty unless non-blocking mode is selected) and installs the transferred capabilities into `receiver_table`.
- **Lifecycle & Peer Closure**: When the final reference to one endpoint is released, its peer is marked `peer_closed` and blocked readers wake immediately with `error.PeerClosed`. Undelivered messages still queued in a closed endpoint cleanly release every embedded `ObjectHeader` reference on destruction, guaranteeing zero object leaks.

## 4. Executive Subsystems & ABI Personalities (`kernel/`, `kernel/syscalls/`)

- **`kernel/startup/services.zig`**: Defines the `ExecutiveSubsystem` descriptor and registry contract so Phase 2 in-kernel services (VFS, block/network stacks) plug in cleanly via well-typed `Channel` endpoints and `VmObject` buffers.
- **`kernel/syscalls/mod.zig`**: Defines the `SyscallPersonality` ABI dispatch interface separating syscall calling conventions (`cater_native` vs planned `posix_linux`) from Layer 2/3 kernel mechanisms.
