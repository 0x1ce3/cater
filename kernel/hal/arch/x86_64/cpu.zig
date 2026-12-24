//! Layer 0 long-mode CPU state. Each processor reserves one permanent slot
//! before installing its descriptor tables. GS addresses only that slot.
//! Local interrupts remain masked through setup and while switching stacks.

const std = @import("std");
const apic = @import("apic.zig");

const gs_base = 0xc0000101;
const kernel_gs = 0xc0000102;
const Gate = extern struct {
    low: u16,
    segment: u16 = 8,
    ist: u8,
    attributes: u8,
    middle: u16,
    high: u32,
    reserved: u32 = 0,
};

const Local = extern struct {
    pointer: usize,
    kernel_stack: usize,
    user_stack: usize,
    source: u64,
    tss: [104]u8,
    gdt: [7]u64,
    idt: [256]Gate,
    nmi_stack: [1024]u8,
};

comptime {
    std.debug.assert(@offsetOf(Local, "kernel_stack") == 8);
    std.debug.assert(@offsetOf(Local, "user_stack") == 16);
    std.debug.assert(@offsetOf(Local, "tss") + 4 == 36);
    std.debug.assert(@sizeOf(Gate) == 16);
}

var cpus: [64]Local align(64) = undefined;
var allocated = std.atomic.Value(usize).init(0);

fn writeMsr(msr: u32, value: u64) void {
    asm volatile ("wrmsr"
        :
        : [_] "{ecx}" (msr),
          [_] "{eax}" (@as(u32, @truncate(value))),
          [_] "{edx}" (@as(u32, @truncate(value >> 32))),
        : .{ .memory = true });
}

fn readMsr(msr: u32) u64 {
    var low: u32 = undefined;
    var high: u32 = undefined;
    asm volatile ("rdmsr"
        : [_] "={eax}" (low),
          [_] "={edx}" (high),
        : [_] "{ecx}" (msr),
        : .{ .memory = true });
    return (@as(u64, high) << 32) | low;
}

fn local() *Local {
    return @ptrFromInt(readMsr(gs_base));
}

/// Bind this CPU once, before its first exception or scheduler call.
pub fn setPointer(value: usize) void {
    const index = allocated.fetchAdd(1, .monotonic);
    if (index >= cpus.len) @panic("too many CPUs");
    const slot = &cpus[index];
    slot.pointer = value;
    slot.source = 0;
    writeMsr(gs_base, @intFromPtr(slot));
    writeMsr(kernel_gs, 0);
}

/// Read the executive pointer without exposing CPU layout to the scheduler.
pub inline fn getPointer() usize {
    return asm volatile ("movq %%gs:0, %[p]"
        : [p] "=r" (-> usize),
    );
}

/// A fixed-vector interrupt has already been acknowledged by hardware.
pub fn postSource(source: u32) void {
    local().source = source;
}

/// Exactly one claim terminates a fixed-vector dispatch.
pub fn takeSource() ?u32 {
    const slot = local();
    const source = slot.source;
    slot.source = 0;
    return if (source == 0) null else @intCast(source);
}

extern fn pcLoadTables(gdt: *const [10]u8, idt: *const [10]u8) callconv(.c) void;
extern fn pcVectors() callconv(.c) void;
extern fn pcSyscall() callconv(.c) void;

fn descriptor(table: anytype) [10]u8 {
    var result: [10]u8 = undefined;
    std.mem.writeInt(u16, result[0..2], @sizeOf(@TypeOf(table.*)) - 1, .little);
    std.mem.writeInt(u64, result[2..10], @intFromPtr(table), .little);
    return result;
}

/// Load private descriptor tables, configure SYSCALL, and keep user pages
/// inaccessible in supervisor mode. User FP and SSE state lives in FXSAVE.
pub fn init() void {
    const slot = local();
    @memset(&slot.tss, 0);
    std.mem.writeInt(u16, slot.tss[102..104], 104, .little);
    std.mem.writeInt(u64, slot.tss[36..44], @intFromPtr(&slot.nmi_stack) + slot.nmi_stack.len, .little);
    const tss = @intFromPtr(&slot.tss);
    slot.gdt = .{
        0,                  0x00af9a000000ffff, 0x00cf92000000ffff,
        0x00cff2000000ffff, 0x00affa000000ffff, 103 | ((tss & 0xffffff) << 16) | (0x89 << 40) | ((tss & 0xff000000) << 32),
        tss >> 32,
    };
    for (&slot.idt, 0..) |*entry, vector| {
        const address = @intFromPtr(&pcVectors) + vector * 16;
        entry.* = .{
            .low = @truncate(address),
            .middle = @truncate(address >> 16),
            .high = @truncate(address >> 32),
            .ist = if (vector == 2) 1 else 0,
            .attributes = if (vector == 3) 0xee else 0x8e,
        };
    }
    pcLoadTables(&descriptor(&slot.gdt), &descriptor(&slot.idt));
    var features: u32 = undefined;
    asm volatile ("mov $7, %%eax\n xor %%ecx, %%ecx\n cpuid"
        : [_] "={ebx}" (features),
        :
        : .{ .rax = true, .rcx = true, .rdx = true });
    const protections = (1 << 7) | (1 << 20);
    if (features & protections != protections) @panic("long mode requires SMEP and SMAP");
    var cr0 = asm volatile ("mov %%cr0, %[v]"
        : [v] "=r" (-> u64),
    );
    cr0 = (cr0 & ~@as(u64, 12)) | 0x10002;
    var cr4 = asm volatile ("mov %%cr4, %[v]"
        : [v] "=r" (-> u64),
    );
    // PGE, PCID, FSGSBASE and OSXSAVE must remain clear.
    cr4 &= ~@as(u64, (1 << 7) | (7 << 16));
    cr4 |= (1 << 9) | (1 << 10) | (1 << 20) | (1 << 21);
    asm volatile ("mov %[a], %%cr0\n mov %[b], %%cr4\n clac"
        :
        : [a] "r" (cr0),
          [b] "r" (cr4),
        : .{ .memory = true });
    writeMsr(0xc0000080, readMsr(0xc0000080) | 0x801);
    writeMsr(0xc0000081, 0x0013000800000000);
    writeMsr(0xc0000082, @intFromPtr(&pcSyscall));
    writeMsr(0xc0000084, 0x47700);
}

/// Wait for a wakeup with interrupts enabled.
pub inline fn halt() void {
    asm volatile ("hlt" ::: .{ .memory = true });
}

/// Hint to the CPU during a busy wait.
pub inline fn pause() void {
    asm volatile ("pause" ::: .{ .memory = true });
}

fn flags() usize {
    return asm volatile ("pushfq\n pop %[v]"
        : [v] "=r" (-> usize),
        :
        : .{ .memory = true });
}

/// Inspect IF without changing the mask.
pub inline fn irqEnabled() bool {
    return flags() & 0x200 != 0;
}

/// Enable maskable interrupts on this CPU.
pub inline fn enableIrq() void {
    asm volatile ("sti" ::: .{ .memory = true });
}

/// Mask interrupts before changing the current thread.
pub inline fn disableIrq() void {
    asm volatile ("cli" ::: .{ .memory = true });
}

/// Save IF for a nested critical section.
pub fn saveAndDisableIrq() usize {
    const saved = flags();
    disableIrq();
    return saved;
}

/// Reopen interrupts only when the outer caller permitted them.
pub fn restoreIrq(saved: usize) void {
    if (saved & 0x200 != 0) enableIrq();
}

/// Order shared memory reads and writes.
pub inline fn memoryBarrier() void {
    asm volatile ("mfence" ::: .{ .memory = true });
}

/// Serialize coherent DMA submissions and device access.
pub const ioBarrier = memoryBarrier;

/// A serializing instruction orders code publication and local fetch.
pub fn syncInstructionCache() void {
    asm volatile ("xor %%eax, %%eax\n cpuid" ::: .{ .rax = true, .rbx = true, .rcx = true, .rdx = true, .memory = true });
}

/// Every remote return through IRET serializes instruction fetch.
pub fn syncSharedInstructions() void {
    syncInstructionCache();
    apic.shootdown();
}

/// Join the local APIC domain only after installing vectors and stacks.
pub const enableCoreInterruptSources = apic.enable;
