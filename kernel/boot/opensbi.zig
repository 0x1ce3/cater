//! Layer 0 single-hart SBI handoff. The bootstrap stack and embedded archive
//! live in the kernel image. Only the BSP constructs this immutable BootInfo.

const std = @import("std");
const boot = @import("boot_info.zig");
const addr = @import("../lib/addr.zig");
const hal = @import("../hal/hal.zig");
const PhysAddr = addr.PhysAddr;
const hhdm: u64 = 0xffff_ffc0_0000_0000;
extern const __kernel_start: u8;
extern const __bss_end: u8;
extern fn kernelMain(info: *const boot.BootInfo) callconv(.c) noreturn;

fn stop(message: []const u8) noreturn {
    for (message) |byte| hal.Console.writeByte(byte);
    while (true) hal.Cpu.halt();
}

fn usable(image: PhysAddr, image_end: PhysAddr, dtb: PhysAddr, bank_end: PhysAddr) ?boot.MemoryRegion {
    const window_end = image.alignDown(1 << 30).add(1 << 30);
    const end = PhysAddr.fromInt(@min(window_end.value, bank_end.value, dtb.value)).alignDown(addr.page_size);
    if (!image.isAligned(addr.page_size) or image_end.value <= image.value or !image_end.isAligned(addr.page_size) or
        end.value <= image_end.value or end.value - image_end.value < 32 * 1024 * 1024) return null;
    return .{ .base = image_end, .length = end.value - image_end.value, .kind = .usable };
}

/// Translate the firmware DTB through the injected device tree reader.
/// Restrict the PMM to the first usable interval after the linked image.
pub fn enter(comptime Tree: type, hart: u64, dtb: PhysAddr, image: PhysAddr, archive: []const u8) noreturn {
    addr.setHhdmOffset(hhdm);
    const start = @intFromPtr(&__kernel_start);
    const image_size = @intFromPtr(&__bss_end) - start;
    if (!dtb.isAligned(8) or dtb.value < image.value + image_size or dtb.value % (1 << 30) > (1 << 30) - 40)
        stop("Invalid SBI device tree address\r\n");
    const tree = Tree.initFromPhys(dtb) catch stop("Invalid SBI device tree\r\n");
    if (tree.total_size > (1 << 30) - dtb.value % (1 << 30)) stop("Truncated SBI device tree\r\n");
    const bank_end = tree.contiguousRamEnd(image) catch stop("Invalid SBI RAM map\r\n");
    const regions = [_]boot.MemoryRegion{
        .{ .base = image, .length = image_size, .kind = .kernel_and_modules },
        usable(image, image.add(image_size), dtb, bank_end) orelse stop("No contiguous SBI RAM\r\n"),
    };
    const cpus = [_]boot.BootCpuDescriptor{.{ .cpu_id = 0, .arch_id = hart, .is_bsp = true }};
    const modules = [_]boot.BootModule{.{
        .phys_base = image.add(@intFromPtr(archive.ptr) - start),
        .size = archive.len,
        .path = "/boot/initrd.tar",
        .cmdline = "",
    }};
    const info = boot.BootInfo{
        .bootloader_name = "OpenSBI",
        .bootloader_version = "direct",
        .arch_bsp_id = hart,
        .hhdm_offset = hhdm,
        .paging_levels = 3,
        .kernel_phys_base = image,
        .kernel_virt_base = .fromInt(start),
        .kernel_elf_bytes = null,
        .dtb_phys = dtb,
        .rsdp_phys = null,
        .framebuffer = null,
        .memory_map = &regions,
        .cpu_descriptors = &cpus,
        .modules = &modules,
    };
    kernelMain(&info);
}

test "direct handoff excludes the image, reservations and the DTB page" {
    const image = PhysAddr.fromInt(0x8020_0000);
    const after = image.add(0x40_0000);
    const dtb = PhysAddr.fromInt(0x9400_0570);
    const end = PhysAddr.fromInt(0x9fe0_0000);
    const span = usable(image, after, dtb, end).?;
    try std.testing.expectEqual(after, span.base);
    try std.testing.expectEqual(dtb.alignDown(addr.page_size), span.base.add(span.length));
    try std.testing.expect(usable(image, after, image, end) == null);
    try std.testing.expect(usable(image, after, dtb, after.add(4096)) == null);
    try std.testing.expectEqual(@as(u64, 0x400_0000), usable(image, after, dtb, after.add(0x400_0000)).?.length);
}
