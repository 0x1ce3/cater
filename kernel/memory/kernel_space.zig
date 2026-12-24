//! Kernel Address Space builder and W^X page table activation.
//!
//! Constructs Cater's own higher-half root page table (replacing Limine's boot
//! page table), enforces strict W^X permissions across kernel ELF sections
//! (`.text` RX, `.rodata` RO, `.data`/`.bss` RW), maps the complete HHDM
//! (including framebuffer & DTB), activates the new root, and provides dynamic
//! `kernelVmar()` and `mapMmio()` services.

const std = @import("std");
const addr = @import("addr.zig");
const frame = @import("frame.zig");
const slab = @import("slab.zig");
const vmo_mod = @import("vmo.zig");
const vmar_mod = @import("vmar.zig");
const hal = @import("../hal/hal.zig");
const boot_info = @import("../boot/boot_info.zig");
const align_util = @import("../lib/align.zig");
const log = @import("../core/diagnostics/log.zig");

/// Address in the machine's physical address space.
pub const PhysAddr = addr.PhysAddr;
/// Address in a virtual mapping.
pub const VirtAddr = addr.VirtAddr;
/// Architecture-independent page permissions and attributes.
pub const PageFlags = hal.mmu_types.PageFlags;
/// Number of bytes in a base page.
pub const page_size = addr.page_size;

const size_2m: usize = 2 * 1024 * 1024;

// Linker-script exported higher-half section boundaries (`kernel/boot/kernel.ld`).
extern const __text_start: u8;
extern const __text_end: u8;
extern const __rodata_start: u8;
extern const __rodata_end: u8;
extern const __data_start: u8;
extern const __bss_end: u8;

var kernel_pt_root: hal.Mmu.PageTableRoot = undefined;
var kernel_vmar_storage: vmar_mod.VmAddressRegion = undefined;
var kernel_space_ready: bool = false;

/// Builds Cater's W^X kernel page table, activates it on the BSP, and initializes `kernelVmar`.
pub fn init(info: *const boot_info.BootInfo, dtb_size: u64) !void {
    const root = try hal.Mmu.createRoot(info.paging_levels, frame.allocZeroedPage);

    // 1. Map kernel ELF sections with strict W^X permissions.
    const text_start = @intFromPtr(&__text_start);
    const text_end = @intFromPtr(&__text_end);
    const rodata_start = @intFromPtr(&__rodata_start);
    const rodata_end = @intFromPtr(&__rodata_end);
    const data_start = @intFromPtr(&__data_start);
    const bss_end = @intFromPtr(&__bss_end);

    try mapKernelSegment(root, info, text_start, text_end, PageFlags.kernel_rx);
    try mapKernelSegment(root, info, rodata_start, rodata_end, PageFlags.kernel_ro);
    try mapKernelSegment(root, info, data_start, bss_end, PageFlags.kernel_rw);

    // 2. Map all active HHDM memory map regions (usable, bootloader, kernel/ELF, framebuffer, ACPI).
    for (info.memory_map) |region| {
        if (region.length == 0) continue;
        const should_map = switch (region.kind) {
            .usable,
            .bootloader_reclaimable,
            .kernel_and_modules,
            .framebuffer,
            .acpi_reclaimable,
            .acpi_nvs,
            => true,
            .reserved, .bad_memory => false,
        };
        if (!should_map) continue;
        try mapHhdmRange(root, info.hhdm_offset, region.base, region.length, region.kind == .framebuffer);
    }

    // Explicitly ensure the linear framebuffer and DTB stay mapped in HHDM even if firmware classified them reserved.
    if (info.framebuffer) |fb| {
        const fb_bytes = fb.height * fb.pitch;
        if (fb_bytes > 0) {
            try mapHhdmRange(root, info.hhdm_offset, fb.phys_base, fb_bytes, true);
        }
    }
    if (info.dtb_phys) |dtb_pa| {
        const len = if (dtb_size > 0) dtb_size else 64 * 1024;
        try mapHhdmRange(root, info.hhdm_offset, dtb_pa, len, false);
    }
    for (info.modules) |mod| {
        if (mod.size > 0) {
            try mapHhdmRange(root, info.hhdm_offset, mod.phys_base, mod.size, false);
        }
    }

    // 3. Switch hardware page table root to Cater's W^X root page table.
    kernel_pt_root = root;
    root.activate();

    // 4. Initialize the dynamic kernel VMAR in a clean higher-half window disjoint from HHDM and kernel ELF.
    const vmar_base: VirtAddr = if (info.paging_levels >= 4)
        VirtAddr.fromInt(0xFFFF_C000_0000_0000)
    else
        VirtAddr.fromInt(0xFFFF_FFE0_0000_0000);
    const vmar_size: usize = if (info.paging_levels >= 4)
        16 * 1024 * 1024 * 1024 // 16 GiB initial dynamic kernel VMAR window
    else
        4 * 1024 * 1024 * 1024;

    kernel_vmar_storage = vmar_mod.VmAddressRegion.init(
        slab.allocator(),
        kernel_pt_root,
        vmar_base,
        vmar_size,
    );
    kernel_space_ready = true;

    log.info(.mm, "Activated Cater W^X {d}-level kernel page table (root_phys=0x{x:0>16})", .{
        root.levels,
        root.root_phys.value,
    });
    log.info(.mm, "Kernel W^X segments: .text=0x{x}..0x{x} (RX), .rodata=0x{x}..0x{x} (R), .data+.bss=0x{x}..0x{x} (RW)", .{
        text_start,
        text_end,
        rodata_start,
        rodata_end,
        data_start,
        bss_end,
    });
}

/// Returns Cater's active kernel root page table descriptor (shared across all SMP CPUs).
pub fn rootPageTable() hal.Mmu.PageTableRoot {
    std.debug.assert(kernel_space_ready);
    return kernel_pt_root;
}

/// Returns the dynamic kernel `VmAddressRegion` for MMIO, VMO mappings, and guard-paged stacks.
pub fn kernelVmar() *vmar_mod.VmAddressRegion {
    std.debug.assert(kernel_space_ready);
    return &kernel_vmar_storage;
}

/// The VMAR retains the stack VMO until unmap, including on a remote CPU.
/// The scheduler keeps just the typed base and the size of the guard.
pub fn mapStack(size: usize, guard: usize) !VirtAddr {
    const vmo = try vmo_mod.VmObject.createAnonymous(slab.allocator(), size);
    defer vmo.release();
    return kernelVmar().mapVmo(vmo, PageFlags.kernel_rw, guard);
}

/// The caller has observed the final release of the stack's on-CPU flag.
pub fn unmapStack(base: VirtAddr, guard: usize) void {
    kernelVmar().unmap(base, guard) catch @panic("invalid scheduler stack mapping");
}

/// Maps a physical MMIO peripheral range into `kernelVmar` via a physical `VmObject`.
///
/// Preserves any sub-page offset in the returned `VirtAddr`.
pub fn mapMmio(phys_base: PhysAddr, size_bytes: u64) !VirtAddr {
    const aligned_pa = phys_base.alignDown(page_size);
    const page_offset = phys_base.value - aligned_pa.value;
    const vmo = try vmo_mod.VmObject.createPhysical(slab.allocator(), phys_base, @intCast(size_bytes));
    defer vmo.release();

    const mapped_base = try kernelVmar().mapVmo(vmo, PageFlags.kernel_mmio, 0);
    return mapped_base.add(page_offset);
}

fn mapKernelSegment(
    root: hal.Mmu.PageTableRoot,
    info: *const boot_info.BootInfo,
    virt_start: usize,
    virt_end: usize,
    flags: PageFlags,
) !void {
    const start = align_util.alignDown(virt_start, page_size);
    const end = align_util.alignUp(virt_end, page_size);
    var va = start;
    while (va < end) : (va += page_size) {
        const offset = va - @as(usize, @intCast(info.kernel_virt_base.value));
        const pa = info.kernel_phys_base.add(offset);
        try root.map(VirtAddr.fromInt(va), pa, .size_4k, flags, frame.allocZeroedPage);
    }
}

fn mapHhdmRange(
    root: hal.Mmu.PageTableRoot,
    hhdm_offset: u64,
    phys_start: PhysAddr,
    length: u64,
    framebuffer: bool,
) !void {
    var flags = PageFlags.kernel_rw;
    flags.framebuffer = framebuffer;
    var pa = phys_start.alignDown(page_size).value;
    const pa_end = PhysAddr.fromInt(phys_start.value + length).alignUp(page_size).value;

    while (pa < pa_end) {
        const va = pa + hhdm_offset;
        const remaining = pa_end - pa;

        // Use 2 MiB huge pages whenever alignment and non-overlap allow for compact tables and lower TLB pressure.
        if (remaining >= size_2m and
            align_util.isAligned(@intCast(pa), size_2m) and
            align_util.isAligned(@intCast(va), size_2m))
        {
            if (root.map(
                VirtAddr.fromInt(va),
                PhysAddr.fromInt(pa),
                .size_2m,
                flags,
                frame.allocZeroedPage,
            )) {
                pa += size_2m;
                continue;
            } else |err| switch (err) {
                error.AlreadyMapped => {}, // Fall through to 4 KiB granularity on partial overlaps
                else => return err,
            }
        }

        if (root.translate(VirtAddr.fromInt(va)) == null) {
            try root.map(
                VirtAddr.fromInt(va),
                PhysAddr.fromInt(pa),
                .size_4k,
                flags,
                frame.allocZeroedPage,
            );
        }
        pa += page_size;
    }
}
