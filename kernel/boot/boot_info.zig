//! Bootloader-agnostic hardware handoff contract (`BootInfo`).
//!
//! Isolates the entire kernel core from specific bootloader structures
//! (Limine, OpenSBI, UEFI stub). Only modules under `kernel/boot/` populate this
//! structure before transferring control to `kernelMain`.

const addr = @import("../lib/addr.zig");

pub const PhysAddr = addr.PhysAddr;
pub const VirtAddr = addr.VirtAddr;

/// Normalized physical memory region classification.
pub const MemoryKind = enum {
    usable,
    bootloader_reclaimable,
    kernel_and_modules,
    framebuffer,
    acpi_reclaimable,
    acpi_nvs,
    reserved,
    bad_memory,
};

/// Single normalized entry in the physical memory map.
pub const MemoryRegion = struct {
    base: PhysAddr,
    length: u64,
    kind: MemoryKind,
};

/// Linear graphics framebuffer parameters supplied by firmware/bootloader.
pub const FramebufferInfo = struct {
    virt_base: VirtAddr,
    phys_base: PhysAddr,
    width: u64,
    height: u64,
    pitch: u64,
    bpp: u16,
    red_mask_size: u8,
    red_mask_shift: u8,
    green_mask_size: u8,
    green_mask_shift: u8,
    blue_mask_size: u8,
    blue_mask_shift: u8,
};

/// Architecture-neutral descriptor for a discoverable logical CPU.
pub const BootCpuDescriptor = struct {
    /// Logical Cater CPU index (`0` is always the bootstrap processor).
    cpu_id: u32,
    /// Hardware architecture CPU ID (RISC-V hartid, x86 LAPIC ID, ARM MPIDR).
    arch_id: u64,
    /// True if this descriptor identifies the bootstrap processor.
    is_bsp: bool,
    /// Opaque handle passed back to the boot/SMP adapter to wake this AP.
    mp_token: ?*anyopaque,
};

/// Bootloader-loaded auxiliary module (such as the USTAR Initrd image).
pub const BootModule = struct {
    phys_base: PhysAddr,
    size: u64,
    path: []const u8,
    cmdline: []const u8,

    /// Returns the module's payload bytes accessed through Cater's HHDM window.
    pub fn bytes(self: BootModule) []const u8 {
        if (self.size == 0) return &.{};
        return self.phys_base.toManyPtr(u8)[0..@intCast(self.size)];
    }
};

/// Firmware-owned pages needed by a physical-mode clock service.
/// The private service root maps only these ranges, never user memory.
pub const FirmwareClock = struct {
    /// The firmware only describes page-aligned physical ranges.
    pub const Range = struct {
        base: PhysAddr,
        pages: usize,
        kind: enum { code, data, device },
    };
    ranges: []const Range,
    entry: VirtAddr,
    sample: *const fn (VirtAddr) ?u64,
};

/// Unified bootloader handoff structure passed once to `kernelMain`.
pub const BootInfo = struct {
    /// Bootloader human-readable identifier (e.g., "Limine").
    bootloader_name: []const u8,
    /// Bootloader version string.
    bootloader_version: []const u8,
    /// Optional Unix time at boot in whole seconds.
    boot_timestamp: ?i64 = null,
    /// Optional live clock service, distinct from the one-time boot timestamp.
    firmware_clock: ?FirmwareClock = null,
    /// Optional kernel command-line string supplied by bootloader configuration.
    cmdline: []const u8 = "",
    /// Hardware ID of the bootstrap CPU.
    arch_bsp_id: u64,
    /// Virtual base address of the Higher-Half Direct Map (HHDM).
    hhdm_offset: u64,
    /// Active virtual memory translation levels (`3` = Sv39, `4` = Sv48 / x86-4lvl).
    paging_levels: u8,
    /// Physical base address where the kernel ELF was loaded.
    kernel_phys_base: PhysAddr,
    /// Virtual base address where the kernel ELF is linked (`0xffffffff80000000`).
    kernel_virt_base: VirtAddr,
    /// Raw in-memory unstripped kernel ELF bytes for in-kernel `.symtab` panic symbolization.
    kernel_elf_bytes: ?[]const u8,
    /// Physical address of the Flattened Device Tree (DTB), if provided by firmware.
    dtb_phys: ?PhysAddr,
    /// Physical address of the ACPI RSDP table, if provided by firmware.
    rsdp_phys: ?PhysAddr,
    /// Primary linear framebuffer, if graphics output is available.
    framebuffer: ?FramebufferInfo,
    /// Normalized physical memory map entries.
    memory_map: []const MemoryRegion,
    /// Discovered SMP CPU descriptors (index 0 is guaranteed to be the BSP).
    cpu_descriptors: []const BootCpuDescriptor,
    /// Auxiliary boot modules loaded into RAM (e.g. `/boot/initrd.tar`).
    modules: []const BootModule = &.{},
};
