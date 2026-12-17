//! Kernel panic handler, frame-pointer unwinder, and in-memory ELF symbolizer.
//!
//! Wired into Zig 0.17.1's `std.debug.FullPanic`. On panic, switches logging
//! to lock-free emergency mode, halts peer CPUs (once SMP is initialized),
//! walks the call frame chain (`@frameAddress()`), and resolves function names
//! directly from the unstripped kernel ELF image supplied in `BootInfo`.

const std = @import("std");
const elf = std.elf;
const log = @import("log.zig");

/// Optional callback registered by HAL/SMP to freeze peer CPUs during panic.
pub const StopPeersFn = *const fn () void;

/// Optional callback registered by platform shutdown driver to fail QEMU cleanly in test mode.
pub const FailShutdownFn = *const fn (u16) noreturn;

var kernel_elf_bytes: ?[]const u8 = null;
var stop_peers_fn: ?StopPeersFn = null;
var fail_shutdown_fn: ?FailShutdownFn = null;
var panic_in_progress: std.atomic.Value(u32) = .init(0);

/// Provides the raw unstripped kernel ELF bytes for `.symtab`/`.strtab` symbol resolution.
pub fn setKernelElf(elf_bytes: ?[]const u8) void {
    kernel_elf_bytes = elf_bytes;
}

/// Registers an SMP broadcast stop hook to freeze peer CPUs on fatal errors.
pub fn setStopPeersHook(hook: StopPeersFn) void {
    stop_peers_fn = hook;
}

/// Registers a test-mode failure exit hook (e.g., `sifive_test` fail exit) for CI diagnostics.
pub fn setFailShutdownHook(hook: FailShutdownFn) void {
    fail_shutdown_fn = hook;
}

/// Primary panic entry compatible with Zig 0.17.1 `std.debug.FullPanic`.
pub fn panicHandler(msg: []const u8, first_trace_addr: ?usize) noreturn {
    log.enterEmergencyMode();

    const prev = panic_in_progress.fetchAdd(1, .seq_cst);
    if (prev > 0) {
        log.writeRaw("\r\n[PANIC] Recursive or concurrent panic detected; halting immediately.\r\n");
        haltOrExit();
    }

    if (stop_peers_fn) |stop| stop();

    log.writeRaw("\r\n================================================================\r\n");
    log.printRaw("KERNEL PANIC: {s}\r\n", .{msg});
    if (first_trace_addr) |addr| {
        printResolvedFrame(0, addr);
    }
    log.writeRaw("Stack backtrace:\r\n");
    dumpBacktrace(@frameAddress(), first_trace_addr);
    log.writeRaw("================================================================\r\n");

    haltOrExit();
}

/// Walks the frame-pointer chain starting from `initial_fp` (`s0` on riscv64).
///
/// With `.omit_frame_pointer = false`, standard RISC-V 64 frames store:
///   `*(fp - 8)`  = saved return address (`ra`)
///   `*(fp - 16)` = saved caller frame pointer (`prev_fp`)
/// Both `_start` and `_ap_start` clear `fp = 0` to terminate unwinding safely.
pub fn dumpBacktrace(initial_fp: usize, first_pc: ?usize) void {
    var frame_idx: usize = 0;
    if (first_pc) |pc| {
        printResolvedFrame(frame_idx, pc);
        frame_idx += 1;
    }

    var fp = initial_fp;
    const max_frames: usize = 32;
    while (frame_idx < max_frames) : (frame_idx += 1) {
        // Validate frame pointer alignment and higher-half canonical bounds before dereferencing.
        if (fp == 0 or (fp & 0x7) != 0 or fp < 0xFFFF_8000_0000_0000) break;
        const ra_ptr: *const usize = @ptrFromInt(fp - 8);
        const prev_fp_ptr: *const usize = @ptrFromInt(fp - 16);
        const ra = ra_ptr.*;
        const prev_fp = prev_fp_ptr.*;

        if (ra == 0) break;
        printResolvedFrame(frame_idx, ra -| 4);

        // Guard against corrupted or circular stacks.
        if (prev_fp <= fp or prev_fp - fp > 64 * 1024) break;
        fp = prev_fp;
    }
}

fn printResolvedFrame(index: usize, address: usize) void {
    if (resolveSymbol(address)) |sym| {
        log.printRaw(
            "  #{d:<2} 0x{x:0>16}  {s}+0x{x}\r\n",
            .{ index, address, sym.name, address - sym.base },
        );
    } else {
        log.printRaw("  #{d:<2} 0x{x:0>16}  <unknown>\r\n", .{ index, address });
    }
}

const ResolvedSymbol = struct {
    name: []const u8,
    base: usize,
};

/// Searches `.symtab` and `.strtab` inside the loaded unstripped kernel ELF for `address`.
fn resolveSymbol(address: usize) ?ResolvedSymbol {
    const bytes = kernel_elf_bytes orelse return null;
    if (bytes.len < @sizeOf(elf.Elf64_Ehdr)) return null;

    const ehdr: *const elf.Elf64_Ehdr = @ptrCast(@alignCast(bytes.ptr));
    if (!std.mem.eql(u8, ehdr.e_ident[0..4], elf.MAGIC)) return null;
    if (ehdr.e_shoff == 0 or ehdr.e_shnum == 0) return null;

    const sh_table_end = ehdr.e_shoff + @as(u64, ehdr.e_shnum) * ehdr.e_shentsize;
    if (sh_table_end > bytes.len) return null;

    const shdrs: [*]const elf.Elf64_Shdr = @ptrCast(@alignCast(bytes.ptr + ehdr.e_shoff));
    var best_name: ?[]const u8 = null;
    var best_base: usize = 0;

    for (0..ehdr.e_shnum) |i| {
        const sh = shdrs[i];
        if (sh.sh_type != elf.SHT_SYMTAB) continue;
        if (sh.sh_link >= ehdr.e_shnum or sh.sh_entsize < @sizeOf(elf.Elf64_Sym)) continue;

        const str_sh = shdrs[sh.sh_link];
        if (sh.sh_offset + sh.sh_size > bytes.len) continue;
        if (str_sh.sh_offset + str_sh.sh_size > bytes.len) continue;

        const strtab = bytes[str_sh.sh_offset .. str_sh.sh_offset + str_sh.sh_size];
        const sym_count = sh.sh_size / sh.sh_entsize;
        for (0..sym_count) |s_idx| {
            const sym_off = sh.sh_offset + s_idx * sh.sh_entsize;
            const sym: *const elf.Elf64_Sym = @ptrCast(@alignCast(bytes.ptr + sym_off));
            if (sym.st_value == 0 or sym.st_name == 0 or sym.st_name >= strtab.len) continue;
            const sym_type = sym.st_info & 0xF;
            if (sym_type != elf.STT_FUNC and sym_type != elf.STT_NOTYPE) continue;

            const name_z: [*:0]const u8 = @ptrCast(strtab.ptr + sym.st_name);
            const name = std.mem.span(name_z);
            // Skip compiler-emitted local labels (e.g. `.Lpcrel_hi*`, `.L0`).
            if (name.len == 0 or name[0] == '.') continue;

            const sym_addr: usize = @intCast(sym.st_value);
            const sym_size: usize = @intCast(sym.st_size);
            const in_range = if (sym_size > 0)
                (address >= sym_addr and address < sym_addr + sym_size)
            else
                (address >= sym_addr and sym_addr > best_base);

            if (in_range and sym_addr >= best_base) {
                best_name = name;
                best_base = sym_addr;
            }
        }
    }

    if (best_name) |n| {
        return .{ .name = n, .base = best_base };
    }
    return null;
}

fn haltOrExit() noreturn {
    if (fail_shutdown_fn) |exit_fn| {
        exit_fn(1);
    }
    while (true) {
        asm volatile ("wfi");
    }
}
