//! Limine Boot Protocol v11 adapter for Cater.
//!
//! Declares all Limine protocol requests in dedicated linker sections,
//! verifies protocol handoff invariants, translates responses into the
//! bootloader-neutral `boot_info.BootInfo` contract, and transfers control to
//! `kernelMain`. No file outside `kernel/boot/limine.zig` may reference Limine
//! wire formats.

const std = @import("std");
const boot_info = @import("boot_info.zig");
const addr = @import("../lib/addr.zig");

const common_magic_0: u64 = 0xc7b1dd30df4c8b88;
const common_magic_1: u64 = 0x0a82e883a194f07b;

const max_memmap_entries: usize = 256;
const max_cpus: usize = 64;
const max_modules: usize = 8;

const arch = @import("build_options").arch;
const paging_mode: u64 = if (arch == .riscv64) 1 else 0;

// The first word contains both IDs on x86. Arm pads the processor ID
// to a full word, placing MPIDR at the same offset as a RISC-V hart ID.
const MpId = if (arch == .x86_64) u32 else u64;
const LimineMpInfo = extern struct {
    processor: MpId,
    arch_id: MpId,
    reserved: u64,
    goto_address: ?*const fn (*LimineMpInfo) callconv(.c) noreturn,
    extra_argument: u64,
};

const LimineBootloaderInfoResponse = extern struct {
    revision: u64,
    name: ?[*:0]const u8,
    version: ?[*:0]const u8,
};

const LimineBootloaderInfoRequest = extern struct {
    id: [4]u64 = .{ common_magic_0, common_magic_1, 0xf55038d8e2a1202f, 0x279426fcf5f59740 },
    revision: u64 = 0,
    response: ?*LimineBootloaderInfoResponse = null,
};

const LimineDateAtBootResponse = extern struct {
    revision: u64,
    timestamp: i64,
};

const LimineDateAtBootRequest = extern struct {
    id: [4]u64 = .{ common_magic_0, common_magic_1, 0x502746e184c088aa, 0xfbc5ec83e6327893 },
    revision: u64 = 0,
    response: ?*LimineDateAtBootResponse = null,
};

const LimineHhdmResponse = extern struct {
    revision: u64,
    offset: u64,
};

const LimineHhdmRequest = extern struct {
    id: [4]u64 = .{ common_magic_0, common_magic_1, 0x48dcf1cb8ad2b852, 0x63984e959a98244b },
    revision: u64 = 0,
    response: ?*LimineHhdmResponse = null,
};

const LiminePagingModeResponse = extern struct {
    revision: u64,
    mode: u64,
};

const LiminePagingModeRequest = extern struct {
    id: [4]u64 = .{ common_magic_0, common_magic_1, 0x95c1a0edab0944cb, 0xa4e5cb3842f7488a },
    revision: u64 = 1,
    response: ?*LiminePagingModeResponse = null,
    mode: u64 = paging_mode,
    max_mode: u64 = paging_mode,
    min_mode: u64 = 0,
};

const LimineMemmapEntry = extern struct {
    base: u64,
    length: u64,
    entry_type: u64,
};

const LimineMemmapResponse = extern struct {
    revision: u64,
    entry_count: u64,
    entries: [*]*LimineMemmapEntry,
};

const LimineMemmapRequest = extern struct {
    id: [4]u64 = .{ common_magic_0, common_magic_1, 0x67cf3d9d378a806f, 0xe304acdfc50c3c62 },
    revision: u64 = 0,
    response: ?*LimineMemmapResponse = null,
};

const LimineExecutableAddressResponse = extern struct {
    revision: u64,
    physical_base: u64,
    virtual_base: u64,
};

const LimineExecutableAddressRequest = extern struct {
    id: [4]u64 = .{ common_magic_0, common_magic_1, 0x71ba76863cc55f63, 0xb2644a48c516a487 },
    revision: u64 = 0,
    response: ?*LimineExecutableAddressResponse = null,
};

const LimineFile = extern struct {
    revision: u64,
    address: ?[*]const u8,
    size: u64,
    path: ?[*:0]const u8,
    string: ?[*:0]const u8,
    media_type: u32,
    unused: u32,
    tftp_ip: u32,
    tftp_port: u32,
    partition_index: u32,
    mbr_disk_id: u32,
    gpt_disk_uuid: [16]u8,
    gpt_part_uuid: [16]u8,
    part_uuid: [16]u8,
};

const LimineExecutableFileResponse = extern struct {
    revision: u64,
    executable_file: ?*LimineFile,
};

const LimineExecutableFileRequest = extern struct {
    id: [4]u64 = .{ common_magic_0, common_magic_1, 0xad97e90e83f1ed67, 0x31eb5d1c5ff23b69 },
    revision: u64 = 0,
    response: ?*LimineExecutableFileResponse = null,
};

const LimineModuleResponse = extern struct {
    revision: u64,
    module_count: u64,
    modules: [*]*LimineFile,
};

const LimineModuleRequest = extern struct {
    id: [4]u64 = .{ common_magic_0, common_magic_1, 0x3e7e279702be32af, 0xca1c4f3bd1280cee },
    revision: u64 = 0,
    response: ?*LimineModuleResponse = null,
    internal_module_count: u64 = 0,
    internal_modules: ?*const anyopaque = null,
};

const LimineDtbResponse = extern struct {
    revision: u64,
    dtb_ptr: ?*const anyopaque,
};

const LimineDtbRequest = extern struct {
    id: [4]u64 = .{ common_magic_0, common_magic_1, 0xb40ddb48fb54bac7, 0x545081493f81ffb7 },
    revision: u64 = 0,
    response: ?*LimineDtbResponse = null,
};

const LimineRsdpResponse = extern struct {
    revision: u64,
    address: ?*const anyopaque,
};

const LimineRsdpRequest = extern struct {
    id: [4]u64 = .{ common_magic_0, common_magic_1, 0xc5e77b6b397e7b43, 0x27637845accdcf3c },
    revision: u64 = 0,
    response: ?*LimineRsdpResponse = null,
};

const EfiTableRequest = extern struct {
    id: [4]u64 = .{ common_magic_0, common_magic_1, 0x5ceba5163eaaf6d6, 0x0a6981610cf65fcc },
    revision: u64 = 0,
    response: ?*Response = null,

    const Response = extern struct { revision: u64, address: ?*const anyopaque };
};

const EfiMapRequest = extern struct {
    id: [4]u64 = .{ common_magic_0, common_magic_1, 0x7df62a431d6872d5, 0xa4fcdfb3e57306c8 },
    revision: u64 = 0,
    response: ?*Response = null,

    const Response = extern struct {
        revision: u64,
        data: ?[*]const u8,
        length: u64,
        stride: u64,
        version: u64,
    };
};

const LimineFramebuffer = extern struct {
    address: ?[*]u8,
    width: u64,
    height: u64,
    pitch: u64,
    bpp: u16,
    memory_model: u8,
    red_mask_size: u8,
    red_mask_shift: u8,
    green_mask_size: u8,
    green_mask_shift: u8,
    blue_mask_size: u8,
    blue_mask_shift: u8,
    unused: [7]u8,
    edid_size: u64,
    edid: ?*const anyopaque,
    mode_count: u64,
    modes: ?*const anyopaque,
};

const LimineFramebufferResponse = extern struct {
    revision: u64,
    framebuffer_count: u64,
    framebuffers: [*]*LimineFramebuffer,
};

const LimineFramebufferRequest = extern struct {
    id: [4]u64 = .{ common_magic_0, common_magic_1, 0x9d5827dcd881dd75, 0xa3148604f6fab11b },
    revision: u64 = 0,
    response: ?*LimineFramebufferResponse = null,
};

const LimineMpResponse = extern struct {
    revision: u64,
    flags: MpId,
    bsp_id: MpId,
    cpu_count: u64,
    cpus: [*]*LimineMpInfo,
};

const LimineMpRequest = extern struct {
    id: [4]u64 = .{ common_magic_0, common_magic_1, 0x95a67b819a1b857e, 0xa0b61b723b6a73e0 },
    revision: u64 = 0,
    response: ?*LimineMpResponse = null,
    flags: u64 = 0,
};

const LimineRiscvBspHartIdResponse = extern struct {
    revision: u64,
    bsp_id: u64,
};

const LimineRiscvBspHartIdRequest = extern struct {
    id: [4]u64 = .{ common_magic_0, common_magic_1, 0x1369359f025525f9, 0x2ff2a56178391bb6 },
    revision: u64 = 0,
    response: ?*LimineRiscvBspHartIdResponse = null,
};

// Limine protocol markers and requests placed in dedicated linker sections.
export var limine_requests_start_marker: [4]u64 linksection(".limine_requests_start") = .{
    0xf6b8f4b39de7d1ae,
    0xfab91a6940fcb9cf,
    0x785c6ed015d3e316,
    0x181e920a7852b9d9,
};

export var limine_base_revision: [3]u64 linksection(".limine_requests") = .{
    0xf9562b2d5c95a6c8,
    0x6a7b384944536bdc,
    if (arch == .riscv64) 3 else 6,
};

export var bootloader_info_req: LimineBootloaderInfoRequest linksection(".limine_requests") = .{};
export var date_at_boot_req: LimineDateAtBootRequest linksection(".limine_requests") = .{};
export var hhdm_req: LimineHhdmRequest linksection(".limine_requests") = .{};
export var paging_mode_req: LiminePagingModeRequest linksection(".limine_requests") = .{};
export var memmap_req: LimineMemmapRequest linksection(".limine_requests") = .{};
export var exec_addr_req: LimineExecutableAddressRequest linksection(".limine_requests") = .{};
export var exec_file_req: LimineExecutableFileRequest linksection(".limine_requests") = .{};
export var module_req: LimineModuleRequest linksection(".limine_requests") = .{};
export var dtb_req: LimineDtbRequest linksection(".limine_requests") = .{};
export var rsdp_req: LimineRsdpRequest linksection(".limine_requests") = .{};
export var fb_req: LimineFramebufferRequest linksection(".limine_requests") = .{};
export var mp_req: LimineMpRequest linksection(".limine_requests") = .{};
export var bsp_id_req: LimineRiscvBspHartIdRequest linksection(".limine_requests") = .{};

var efi_ranges: [max_memmap_entries]boot_info.FirmwareClock.Range = undefined;
const FirmwareRequests = struct {
    export var efi_table_req: EfiTableRequest linksection(".limine_requests") = .{};
    export var efi_map_req: EfiMapRequest linksection(".limine_requests") = .{};
};

fn firmwareClock() ?boot_info.FirmwareClock {
    if (arch != .aarch64) return null;
    const table = @as(*const volatile EfiTableRequest, &FirmwareRequests.efi_table_req).response orelse return null;
    const map = @as(*const volatile EfiMapRequest, &FirmwareRequests.efi_map_req).response orelse return null;
    const data = map.data orelse return null;
    if (map.version != 1 or map.length > 1024 * 1024) return null;
    return @import("efi.zig").clock(table.address orelse return null, data[0..map.length], map.stride, &efi_ranges);
}

export var limine_requests_end_marker: [2]u64 linksection(".limine_requests_end") = .{
    0xadc0e0531bb10d03,
    0x9572709f31764c62,
};

var memmap_storage: [max_memmap_entries]boot_info.MemoryRegion = undefined;
var cpu_storage: [max_cpus]boot_info.BootCpuDescriptor = undefined;
var module_storage: [max_modules]boot_info.BootModule = undefined;
var boot_info_storage: boot_info.BootInfo = undefined;

extern fn kernelMain(info: *const boot_info.BootInfo) callconv(.c) noreturn;

// The BSP fills exactly one permanent slot per AP. Limine observes the
// release store before entering the trampoline on the secondary stack.
const Launch = struct {
    info: *LimineMpInfo,
    entry: boot_info.BootCpuDescriptor.Entry,
    argument: usize,
};
var launches: [max_cpus]Launch = undefined;

fn enterSecondary(info: *LimineMpInfo) callconv(.c) noreturn {
    const launch: *const Launch = @ptrFromInt(info.extra_argument);
    launch.entry(launch.argument);
}

fn wakeSecondaryCpu(cpu: u32, entry: boot_info.BootCpuDescriptor.Entry, argument: usize) bool {
    if (cpu == 0 or cpu >= boot_info_storage.cpu_descriptors.len) return false;
    const launch = &launches[cpu];
    launch.entry = entry;
    launch.argument = argument;
    launch.info.extra_argument = @intFromPtr(launch);
    @atomicStore(
        ?*const fn (*LimineMpInfo) callconv(.c) noreturn,
        &launch.info.goto_address,
        enterSecondary,
        .release,
    );
    return true;
}

/// C-ABI entry invoked with interrupts masked on the boot CPU.
export fn limineBootEntry() callconv(.c) noreturn {
    // Reference markers and requests via volatile reads so LTO/DCE never strips them.
    _ = @as(*const volatile [4]u64, &limine_requests_start_marker).*;
    _ = @as(*const volatile [2]u64, &limine_requests_end_marker).*;

    const rev_ptr: *const volatile [3]u64 = &limine_base_revision;
    if (rev_ptr[2] != 0) haltForever();

    const hhdm_resp = (@as(*const volatile LimineHhdmRequest, &hhdm_req)).response orelse haltForever();
    const hhdm_offset = hhdm_resp.offset;
    addr.setHhdmOffset(hhdm_offset);

    const exec_addr_resp = (@as(*const volatile LimineExecutableAddressRequest, &exec_addr_req)).response orelse haltForever();
    const memmap_resp = (@as(*const volatile LimineMemmapRequest, &memmap_req)).response orelse haltForever();

    const paging_levels: u8 = blk: {
        if ((@as(*const volatile LiminePagingModeRequest, &paging_mode_req)).response) |pm| {
            if (arch != .riscv64) {
                if (pm.mode != 0) haltForever();
                break :blk 4;
            }
            break :blk switch (pm.mode) {
                0 => 3, // Sv39
                1 => 4, // Sv48
                2 => 5, // Sv57
                else => 3,
            };
        }
        break :blk 4;
    };

    var bl_name: []const u8 = "Limine";
    var bl_version: []const u8 = "unknown";
    if ((@as(*const volatile LimineBootloaderInfoRequest, &bootloader_info_req)).response) |bi| {
        if (bi.name) |n| bl_name = std.mem.span(n);
        if (bi.version) |v| bl_version = std.mem.span(v);
    }

    // Normalize physical memory map entries.
    const entry_count: usize = @min(@as(usize, @intCast(memmap_resp.entry_count)), max_memmap_entries);
    for (0..entry_count) |i| {
        const entry = memmap_resp.entries[i];
        memmap_storage[i] = .{
            .base = addr.PhysAddr.fromInt(entry.base),
            .length = entry.length,
            .kind = translateMemmapKind(entry.entry_type),
        };
    }

    // Extract optional raw kernel ELF bytes and command line for symbolization & init selection.
    var elf_bytes: ?[]const u8 = null;
    var cmdline: []const u8 = "";
    if ((@as(*const volatile LimineExecutableFileRequest, &exec_file_req)).response) |ef_resp| {
        if (ef_resp.executable_file) |file| {
            if (file.address) |ptr| {
                elf_bytes = ptr[0..@intCast(file.size)];
            }
            if (file.string) |s| {
                cmdline = std.mem.span(s);
            }
        }
    }

    // Extract auxiliary boot modules (such as `/boot/initrd.tar`).
    var module_count: usize = 0;
    if ((@as(*const volatile LimineModuleRequest, &module_req)).response) |mod_resp| {
        const total = @min(@as(usize, @intCast(mod_resp.module_count)), max_modules);
        for (0..total) |i| {
            const m = mod_resp.modules[i];
            const ptr = m.address orelse continue;
            module_storage[module_count] = .{
                .phys_base = pointerToPhys(@intFromPtr(ptr), hhdm_offset),
                .size = m.size,
                .path = if (m.path) |p| std.mem.span(p) else "",
                .cmdline = if (m.string) |s| std.mem.span(s) else "",
            };
            module_count += 1;
        }
    }

    // Translate DTB and RSDP pointers into physical addresses (handling both HHDM & physical forms).
    var dtb_phys: ?addr.PhysAddr = null;
    if ((@as(*const volatile LimineDtbRequest, &dtb_req)).response) |dtb_resp| {
        if (dtb_resp.dtb_ptr) |p| {
            dtb_phys = pointerToPhys(@intFromPtr(p), hhdm_offset);
        }
    }

    var rsdp_phys: ?addr.PhysAddr = null;
    if ((@as(*const volatile LimineRsdpRequest, &rsdp_req)).response) |rsdp_resp| {
        if (rsdp_resp.address) |p| {
            rsdp_phys = pointerToPhys(@intFromPtr(p), hhdm_offset);
        }
    }

    // Extract primary linear framebuffer, if present.
    var fb_info: ?boot_info.FramebufferInfo = null;
    if ((@as(*const volatile LimineFramebufferRequest, &fb_req)).response) |fb_resp| {
        if (fb_resp.framebuffer_count > 0) {
            const fb = fb_resp.framebuffers[0];
            if (fb.address) |fb_ptr| {
                const virt = addr.VirtAddr.fromPtr(fb_ptr);
                fb_info = .{
                    .virt_base = virt,
                    .phys_base = pointerToPhys(virt.value, hhdm_offset),
                    .width = fb.width,
                    .height = fb.height,
                    .pitch = fb.pitch,
                    .bpp = fb.bpp,
                    .red_mask_size = fb.red_mask_size,
                    .red_mask_shift = fb.red_mask_shift,
                    .green_mask_size = fb.green_mask_size,
                    .green_mask_shift = fb.green_mask_shift,
                    .blue_mask_size = fb.blue_mask_size,
                    .blue_mask_shift = fb.blue_mask_shift,
                };
            }
        }
    }

    // Populate SMP CPU descriptors with the BSP placed deterministically at logical index 0.
    var bsp_id: u64 = 0;
    if (arch == .riscv64) {
        if ((@as(*const volatile LimineRiscvBspHartIdRequest, &bsp_id_req)).response) |h|
            bsp_id = h.bsp_id;
    }

    var cpu_count: usize = 0;
    if ((@as(*const volatile LimineMpRequest, &mp_req)).response) |mp_resp| {
        bsp_id = mp_resp.bsp_id;
        const total = @min(@as(usize, @intCast(mp_resp.cpu_count)), max_cpus);

        // Place BSP first so `cpu_id == 0` always refers to the bootstrap CPU.
        for (0..total) |i| {
            const c = mp_resp.cpus[i];
            if (c.arch_id == bsp_id) {
                cpu_storage[0] = .{
                    .cpu_id = 0,
                    .arch_id = c.arch_id,
                    .is_bsp = true,
                };
                cpu_count = 1;
                break;
            }
        }
        if (cpu_count == 0) {
            cpu_storage[0] = .{
                .cpu_id = 0,
                .arch_id = bsp_id,
                .is_bsp = true,
            };
            cpu_count = 1;
        }

        for (0..total) |i| {
            const c = mp_resp.cpus[i];
            if (c.arch_id == bsp_id) continue;
            if (cpu_count >= max_cpus) break;
            launches[cpu_count].info = c;
            cpu_storage[cpu_count] = .{
                .cpu_id = @intCast(cpu_count),
                .arch_id = c.arch_id,
                .is_bsp = false,
                .start = wakeSecondaryCpu,
            };
            cpu_count += 1;
        }
    } else {
        cpu_storage[0] = .{
            .cpu_id = 0,
            .arch_id = bsp_id,
            .is_bsp = true,
        };
        cpu_count = 1;
    }

    boot_info_storage = .{
        .bootloader_name = bl_name,
        .bootloader_version = bl_version,
        .boot_timestamp = if ((@as(*const volatile LimineDateAtBootRequest, &date_at_boot_req)).response) |date| date.timestamp else null,
        .cmdline = cmdline,
        .firmware_clock = firmwareClock(),
        .arch_bsp_id = bsp_id,
        .hhdm_offset = hhdm_offset,
        .paging_levels = paging_levels,
        .kernel_phys_base = addr.PhysAddr.fromInt(exec_addr_resp.physical_base),
        .kernel_virt_base = addr.VirtAddr.fromInt(exec_addr_resp.virtual_base),
        .kernel_elf_bytes = elf_bytes,
        .dtb_phys = dtb_phys,
        .rsdp_phys = rsdp_phys,
        .framebuffer = fb_info,
        .memory_map = memmap_storage[0..entry_count],
        .cpu_descriptors = cpu_storage[0..cpu_count],
        .modules = module_storage[0..module_count],
    };

    kernelMain(&boot_info_storage);
}

fn pointerToPhys(raw_addr: u64, hhdm_offset: u64) addr.PhysAddr {
    if (raw_addr >= hhdm_offset) {
        return addr.PhysAddr.fromInt(raw_addr - hhdm_offset);
    }
    return addr.PhysAddr.fromInt(raw_addr);
}

fn translateMemmapKind(limine_type: u64) boot_info.MemoryKind {
    return switch (limine_type) {
        0 => .usable,
        2 => .acpi_reclaimable,
        3 => .acpi_nvs,
        4 => .bad_memory,
        5 => .bootloader_reclaimable,
        6 => .kernel_and_modules,
        7 => .framebuffer,
        else => .reserved,
    };
}

fn haltForever() noreturn {
    while (true) {
        @import("../hal/hal.zig").Cpu.halt();
    }
}
