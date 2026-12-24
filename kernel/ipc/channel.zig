//! Bidirectional capability-carrying `Channel` IPC object.
//!
//! Models Zircon-style paired channel endpoints (`Channel.createPair`). Each
//! endpoint embeds `ob.ObjectHeader` (`ObjectType.channel`). Messages carry
//! both inline byte payloads (up to 4 KiB) and up to 8 transferred capability
//! handles moved atomically from the sender's `HandleTable` to the receiver's
//! `HandleTable`. Closing either endpoint notifies blocked peer readers with
//! `error.PeerClosed` and cleanly releases any unread in-flight objects.

const std = @import("std");
const mem = std.mem;
const ob = @import("../objects/object.zig");
const handle_mod = @import("../objects/handle.zig");
const spinlock = @import("../core/sync/spinlock.zig");
const io_wait = @import("../core/sched/io_wait.zig");

/// Generation-tagged identifier in a process handle table.
pub const Handle = handle_mod.Handle;
/// Per-process owner of capabilities sent or received by IPC.
pub const HandleTable = handle_mod.HandleTable;
/// Retained object and rights while a message is in transit.
pub const TransferredCapability = handle_mod.TransferredCapability;

/// Maximum inline byte payload per channel message.
pub const max_msg_bytes: usize = 4096;
/// Maximum transferred capability handles per channel message.
pub const max_msg_handles: usize = 8;

/// Errors returned by `Channel` IPC operations.
pub const ChannelError = error{
    PeerClosed,
    WouldBlock,
    Interrupted,
    MessageTooLarge,
    TooManyHandles,
    BufferTooSmall,
    HandlesBufferTooSmall,
    OutOfMemory,
} || handle_mod.HandleError;

/// Summary counts returned by `Channel.read()`.
pub const ReadResult = struct {
    bytes_read: usize,
    handles_read: usize,
};

const ChannelMessage = struct {
    node: std.DoublyLinkedList.Node = .{},
    payload: []u8,
    caps: [max_msg_handles]TransferredCapability = undefined,
    cap_count: usize = 0,
};

/// Shared synchronization and inbox state referenced by both paired endpoints.
const ChannelSharedState = struct {
    allocator: mem.Allocator,
    lock: spinlock.IrqSpinLock = spinlock.IrqSpinLock.init(.ipc_channel),
    inboxes: [2]std.DoublyLinkedList = @splat(.{}),
    closed: [2]bool = .{ false, false },
    live_endpoints: u8 = 2,
};

/// Paired channel endpoint pair returned by `Channel.createPair()`.
pub const ChannelPair = struct {
    ep0: *Channel,
    ep1: *Channel,
};

/// Single endpoint of a bidirectional kernel IPC `Channel` (`ob.ObjectType.channel`).
pub const Channel = struct {
    /// Unified intrusive kernel object header.
    header: ob.ObjectHeader,
    shared: *ChannelSharedState,
    endpoint_id: u1,

    const object_vtable = ob.ObjectVTable{
        .destroy = destroyFromHeader,
    };

    /// Creates a connected pair of bidirectional `Channel` endpoints (`ref_count = 1` each).
    pub fn createPair(allocator: mem.Allocator) error{OutOfMemory}!ChannelPair {
        const shared = try allocator.create(ChannelSharedState);
        errdefer allocator.destroy(shared);
        shared.* = .{ .allocator = allocator };

        const ep0 = try allocator.create(Channel);
        errdefer allocator.destroy(ep0);
        const ep1 = try allocator.create(Channel);
        errdefer allocator.destroy(ep1);

        ep0.* = .{
            .header = ob.ObjectHeader.init(.channel, &object_vtable),
            .shared = shared,
            .endpoint_id = 0,
        };
        ep1.* = .{
            .header = ob.ObjectHeader.init(.channel, &object_vtable),
            .shared = shared,
            .endpoint_id = 1,
        };

        return .{ .ep0 = ep0, .ep1 = ep1 };
    }

    /// Safely downcasts a generic `*ob.ObjectHeader` to `*Channel`.
    pub fn fromHeader(hdr: *ob.ObjectHeader) ?*Channel {
        return hdr.downcast(Channel, .channel);
    }

    /// Increments the atomic reference count on this endpoint.
    pub fn retain(self: *Channel) void {
        self.header.retain();
    }

    /// Decrements the reference count; notifies peer and cleans up on reaching zero.
    pub fn release(self: *Channel) void {
        self.header.release();
    }

    /// Writes `bytes` and transfers `handles` from `sender_table` into the peer endpoint's inbox.
    ///
    /// If the peer is closed, returns `error.PeerClosed` without consuming sender handles.
    pub fn write(
        self: *Channel,
        sender_table: ?*HandleTable,
        bytes: []const u8,
        handles: []const Handle,
    ) ChannelError!void {
        if (bytes.len > max_msg_bytes) return error.MessageTooLarge;
        if (handles.len > max_msg_handles) return error.TooManyHandles;
        if (handles.len > 0 and sender_table == null) return error.InvalidHandle;

        const alloc = self.shared.allocator;
        const msg = try alloc.create(ChannelMessage);
        errdefer alloc.destroy(msg);

        const payload_copy: []u8 = if (bytes.len > 0) blk: {
            const buf = try alloc.alloc(u8, bytes.len);
            @memcpy(buf, bytes);
            break :blk buf;
        } else &.{};
        errdefer if (payload_copy.len > 0) alloc.free(payload_copy);

        msg.* = .{
            .payload = payload_copy,
            .cap_count = 0,
        };

        // Atomically check peer state before extracting sender capabilities.
        const peer_id: u1 = self.endpoint_id ^ 1;
        {
            const guard = self.shared.lock.lock();
            const is_closed = self.shared.closed[peer_id];
            self.shared.lock.unlock(guard);
            if (is_closed) return error.PeerClosed;
        }

        // Extract transferred handles outside the channel lock (Lock Rank 3 < Rank 4).
        errdefer {
            for (0..msg.cap_count) |i| {
                msg.caps[i].obj.release();
            }
        }
        if (handles.len > 0) {
            const tbl = sender_table.?;
            for (handles) |h| {
                msg.caps[msg.cap_count] = try tbl.takeForTransfer(h);
                msg.cap_count += 1;
            }
        }

        // Enqueue onto peer's inbox and wake any blocked peer reader.
        const guard = self.shared.lock.lock();
        if (self.shared.closed[peer_id]) {
            self.shared.lock.unlock(guard);
            return error.PeerClosed;
        }
        self.shared.inboxes[peer_id].append(&msg.node);
        self.shared.lock.unlock(guard);
        io_wait.notify(&self.shared.inboxes[peer_id]);
    }

    /// Reads the oldest message from this endpoint's inbox, installing transferred handles into `receiver_table`.
    ///
    /// A blocked reader wakes for messages, peer closure or a signal. Register
    /// before checking the inbox so publication cannot race the sleep.
    pub fn read(
        self: *Channel,
        receiver_table: ?*HandleTable,
        byte_buf: []u8,
        handle_buf: []Handle,
        blocking: bool,
    ) ChannelError!ReadResult {
        const self_id = self.endpoint_id;
        const peer_id: u1 = self_id ^ 1;

        var msg: *ChannelMessage = undefined;
        while (true) {
            var keys: [2]usize = undefined;
            var waiter = io_wait.Waiter{ .keys = &keys };
            if (blocking) waiter.watch(&self.shared.inboxes[self_id]);
            defer waiter.cancel();
            const guard = self.shared.lock.lock();
            if (self.shared.inboxes[self_id].first) |node| {
                const candidate: *ChannelMessage = @fieldParentPtr("node", node);
                if (byte_buf.len < candidate.payload.len) {
                    self.shared.lock.unlock(guard);
                    return error.BufferTooSmall;
                }
                if (handle_buf.len < candidate.cap_count) {
                    self.shared.lock.unlock(guard);
                    return error.HandlesBufferTooSmall;
                }
                if (candidate.cap_count > 0 and receiver_table == null) {
                    self.shared.lock.unlock(guard);
                    return error.InvalidHandle;
                }

                _ = self.shared.inboxes[self_id].popFirst();
                self.shared.lock.unlock(guard);
                msg = candidate;
                break;
            }

            if (self.shared.closed[peer_id]) {
                self.shared.lock.unlock(guard);
                return error.PeerClosed;
            }
            if (!blocking) {
                self.shared.lock.unlock(guard);
                return error.WouldBlock;
            }

            self.shared.lock.unlock(guard);
            try waiter.waitInterruptible(std.math.maxInt(u64));
        }

        const alloc = self.shared.allocator;
        const bytes_read = msg.payload.len;
        const handles_read = msg.cap_count;

        if (bytes_read > 0) {
            @memcpy(byte_buf[0..bytes_read], msg.payload);
            alloc.free(msg.payload);
        }

        // Install transferred capabilities into receiver's HandleTable outside the channel lock.
        if (handles_read > 0) {
            const tbl = receiver_table.?;
            var installed: usize = 0;
            errdefer {
                for (installed..handles_read) |i| {
                    msg.caps[i].obj.release();
                }
                alloc.destroy(msg);
            }
            for (0..handles_read) |i| {
                handle_buf[i] = try tbl.adopt(msg.caps[i].obj, msg.caps[i].rights);
                installed += 1;
            }
        }

        alloc.destroy(msg);
        return .{
            .bytes_read = bytes_read,
            .handles_read = handles_read,
        };
    }

    fn destroyFromHeader(hdr: *ob.ObjectHeader) void {
        const self: *Channel = @fieldParentPtr("header", hdr);
        const shared = self.shared;
        const alloc = shared.allocator;
        const self_id = self.endpoint_id;
        const peer_id: u1 = self_id ^ 1;

        var drained_list: std.DoublyLinkedList = .{};
        var free_shared = false;

        {
            const guard = shared.lock.lock();
            shared.closed[self_id] = true;

            // Detach any unread messages queued for this dying endpoint to release outside the lock.
            drained_list = shared.inboxes[self_id];
            shared.inboxes[self_id] = .{};

            shared.live_endpoints -= 1;
            free_shared = (shared.live_endpoints == 0);
            const key = @intFromPtr(&shared.inboxes[peer_id]);
            shared.lock.unlock(guard);
            io_wait.notifyKey(key);
        }

        while (drained_list.popFirst()) |node| {
            const msg: *ChannelMessage = @fieldParentPtr("node", node);
            for (0..msg.cap_count) |i| {
                msg.caps[i].obj.release();
            }
            if (msg.payload.len > 0) alloc.free(msg.payload);
            alloc.destroy(msg);
        }

        alloc.destroy(self);
        if (free_shared) {
            alloc.destroy(shared);
        }
    }
};
