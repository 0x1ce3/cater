//! Architecture-neutral MMU mapping attributes and error contracts.
//!
//! Used by Layer 2 virtual memory (`kernel/memory/vmar.zig`, `kernel/memory/vmo.zig`) to
//! manipulate hardware page tables without knowing hardware PTE bit layouts.

const addr = @import("../lib/addr.zig");

/// Address in the machine's physical address space.
pub const PhysAddr = addr.PhysAddr;
/// Address in a virtual mapping.
pub const VirtAddr = addr.VirtAddr;

/// Architecture-independent virtual memory protection and caching flags.
pub const PageFlags = packed struct(u16) {
    readable: bool = true,
    writable: bool = false,
    executable: bool = false,
    user: bool = false,
    global: bool = false,
    device: bool = false,
    cow: bool = false,
    framebuffer: bool = false,
    _reserved: u8 = 0,

    /// Standard kernel read+execute code mapping.
    pub const kernel_rx: PageFlags = .{ .readable = true, .executable = true, .global = true };
    /// Standard kernel read-only data mapping.
    pub const kernel_ro: PageFlags = .{ .readable = true, .global = true };
    /// Standard kernel read+write non-executable data mapping.
    pub const kernel_rw: PageFlags = .{ .readable = true, .writable = true, .global = true };
    /// Standard kernel read+write non-executable device MMIO mapping.
    pub const kernel_mmio: PageFlags = .{ .readable = true, .writable = true, .global = true, .device = true };
    /// Standard user-mode read+execute code mapping (non-global).
    pub const user_rx: PageFlags = .{ .readable = true, .executable = true, .user = true };
    /// Standard user-mode read-only data mapping (non-global).
    pub const user_ro: PageFlags = .{ .readable = true, .user = true };
    /// Standard user-mode read+write non-executable data mapping (non-global).
    pub const user_rw: PageFlags = .{ .readable = true, .writable = true, .user = true };
};

/// Result returned when inspecting a mapped hardware leaf PTE.
pub const LeafMapping = struct {
    phys: PhysAddr,
    flags: PageFlags,
    size: PageSize,
};

/// Supported hardware translation page sizes.
pub const PageSize = enum(usize) {
    size_4k = 4096,
    size_2m = 2 * 1024 * 1024,
    size_1g = 1024 * 1024 * 1024,
};

/// Errors returned by HAL MMU translation and page-table operations.
pub const MapError = error{
    OutOfMemory,
    AlreadyMapped,
    NotMapped,
    InvalidAlignment,
    UnsupportedPageSize,
    InvalidAddress,
};

/// Callback type supplying zeroed 4 KiB physical page frames for intermediate page tables.
pub const FrameAllocFn = *const fn () ?PhysAddr;

/// Callback type releasing 4 KiB physical page frames owned by torn-down page tables.
pub const FrameFreeFn = *const fn (PhysAddr) void;
