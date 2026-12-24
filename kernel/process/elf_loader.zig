//! Layer 3 ELF64 W^X executable loader and Linux psABI stack builder.
//! The caller owns a fresh address space until every image and the stack
//! have passed validation. On failure it tears down the entire new space.
//!
//! Validates native 64-bit little-endian ELF executables (`ET_EXEC` and `ET_DYN`),
//! rejects any segment violating W^X (`PF_W | PF_X`), maps all `PT_LOAD` segments
//! into a target `mm.AddressSpace`, synchronizes instruction caches through the HAL,
//! initializes `brk`, and builds a 16-byte-aligned Linux ELF psABI user stack
//! containing `argc`, `argv[]`, `envp[]`, and `auxv[]`.

const std = @import("std");
const mem = std.mem;
const mm_as = @import("../memory/address_space.zig");
const mm_addr = @import("../memory/addr.zig");
const hal = @import("../hal/hal.zig");
const usage = @import("cater_abi").posix.usage;
const align_util = @import("../lib/align.zig");
const entropy = @import("../drivers/entropy/service.zig");
const vfs = @import("../fs/vfs/mod.zig");

const page_size = mm_addr.page_size;

/// A dedicated RX page above the stack keeps the signal stack non-executable.
pub const signal_trampoline = mm_as.user_stack_top + page_size;

const elf_magic = [4]u8{ 0x7F, 'E', 'L', 'F' };
const elf_class_64: u8 = 2;
const elf_data_lsb: u8 = 1;
const et_exec: u16 = 2;
const et_dyn: u16 = 3;
const pt_load: u32 = 1;
const pt_dynamic: u32 = 2;
const pt_interp: u32 = 3;
const pf_x: u32 = 1;
const pf_w: u32 = 2;
const pf_r: u32 = 4;

const default_pie_base: u64 = 0x0000_0000_0040_0000;
const interpreter_base: u64 = mm_as.user_mmap_base - 256 * 1024 * 1024;

/// Standard Linux ELF auxiliary vector (`auxv`) tag constants.
const AuxTag = struct {
    const null_tag: u64 = 0;
    const phdr: u64 = 3;
    const phent: u64 = 4;
    const phnum: u64 = 5;
    const pagesz: u64 = 6;
    const base: u64 = 7;
    const flags: u64 = 8;
    const entry: u64 = 9;
    const uid: u64 = 11;
    const euid: u64 = 12;
    const gid: u64 = 13;
    const egid: u64 = 14;
    const clktck: u64 = 17;
    const secure: u64 = 23;
    const random: u64 = 25;
    const execfn: u64 = 31;
};

/// 64-byte ELF64 file header wire layout.
const Elf64Ehdr = extern struct {
    e_ident: [16]u8,
    e_type: u16,
    e_machine: u16,
    e_version: u32,
    e_entry: u64,
    e_phoff: u64,
    e_shoff: u64,
    e_flags: u32,
    e_ehsize: u16,
    e_phentsize: u16,
    e_phnum: u16,
    e_shentsize: u16,
    e_shnum: u16,
    e_shstrndx: u16,
};

/// 56-byte ELF64 program header wire layout.
const Elf64Phdr = extern struct {
    p_type: u32,
    p_flags: u32,
    p_offset: u64,
    p_vaddr: u64,
    p_paddr: u64,
    p_filesz: u64,
    p_memsz: u64,
    p_align: u64,
};

comptime {
    std.debug.assert(@sizeOf(Elf64Ehdr) == 64);
    std.debug.assert(@sizeOf(Elf64Phdr) == 56);
}

/// Errors produced when validating or loading an ELF64 executable image.
pub const ElfLoadError = error{
    InvalidElf,
    UnsupportedArch,
    WxViolation,
    SegmentOutOfBounds,
    TooManyArguments,
    StackOverflow,
    IoError,
} || mm_as.AddressSpaceError || vfs.VfsError;

/// Entry coordinates returned after successfully loading an ELF64 image into an `AddressSpace`.
pub const LoadResult = struct {
    entry_pc: u64,
    user_sp: u64,
    brk_base: u64,
};

const Image = struct {
    entry: u64,
    end: u64,
    phdr: u64,
    phent: u16,
    phnum: u16,
    interpreter: ?[]const u8,
};

fn interpreterPath(bytes: []const u8, offset: u64, size: u64) error{InvalidElf}![]const u8 {
    if (size < 2 or size > 256 or offset > bytes.len or size > bytes.len - offset) return error.InvalidElf;
    const path = bytes[offset..][0..size];
    if (path[0] != '/' or path[path.len - 1] != 0 or mem.indexOfScalar(u8, path[0 .. path.len - 1], 0) != null)
        return error.InvalidElf;
    return path[0 .. path.len - 1];
}

fn headerAt(bytes: []const u8, ehdr: *const Elf64Ehdr, index: usize) Elf64Phdr {
    // The caller validated the complete table, including its stride.
    const off = ehdr.e_phoff + index * @sizeOf(Elf64Phdr);
    return mem.bytesToValue(Elf64Phdr, bytes[off..][0..@sizeOf(Elf64Phdr)]);
}

fn dynamicBytes(bytes: []const u8, header: *const Elf64Phdr) error{InvalidElf}!void {
    const size = header.p_filesz;
    const offset = header.p_offset;
    // The runtime linker walks Elf64_Dyn entries until DT_NULL. Do not
    // accept a terminator in a zero-filled page outside the declared table.
    if (size == 0 or size % 16 != 0 or size > header.p_memsz or
        offset > bytes.len or size > bytes.len - offset) return error.InvalidElf;
    var cursor = offset;
    while (cursor < offset + size) : (cursor += 16) {
        if (mem.readInt(u64, bytes[cursor..][0..8], .little) == 0) return;
    }
    return error.InvalidElf;
}

fn containsTable(load: *const Elf64Phdr, table: *const Elf64Phdr) bool {
    if (load.p_type != pt_load or load.p_flags & pf_r == 0 or
        table.p_offset < load.p_offset or table.p_vaddr < load.p_vaddr) return false;
    const delta = table.p_offset - load.p_offset;
    return delta == table.p_vaddr - load.p_vaddr and delta <= load.p_filesz and
        table.p_filesz <= load.p_filesz - delta;
}

fn mapImage(target_as: *mm_as.AddressSpace, elf_bytes: []const u8, is_interpreter: bool, budget: mm_as.Budget) ElfLoadError!Image {
    if (elf_bytes.len < @sizeOf(Elf64Ehdr)) return error.InvalidElf;
    const ehdr = mem.bytesToValue(Elf64Ehdr, elf_bytes[0..@sizeOf(Elf64Ehdr)]);

    if (!mem.eql(u8, ehdr.e_ident[0..4], &elf_magic)) return error.InvalidElf;
    if (ehdr.e_ident[4] != elf_class_64 or ehdr.e_ident[5] != elf_data_lsb) return error.InvalidElf;
    if (ehdr.e_type != et_exec and ehdr.e_type != et_dyn) return error.InvalidElf;
    if (is_interpreter and ehdr.e_type != et_dyn) return error.InvalidElf;
    if (ehdr.e_machine != hal.elf_machine) return error.UnsupportedArch;
    if (ehdr.e_ident[6] != 1 or ehdr.e_version != 1 or ehdr.e_ehsize != @sizeOf(Elf64Ehdr)) return error.InvalidElf;
    if (ehdr.e_phnum == 0 or ehdr.e_phentsize != @sizeOf(Elf64Phdr)) return error.InvalidElf;

    const ph_table_bytes = @as(u64, ehdr.e_phnum) * @as(u64, ehdr.e_phentsize);
    const ph_table_end = std.math.add(u64, ehdr.e_phoff, ph_table_bytes) catch return error.InvalidElf;
    if (ph_table_end > elf_bytes.len) return error.InvalidElf;

    const load_bias: u64 = if (is_interpreter) interpreter_base else if (ehdr.e_type == et_dyn) default_pie_base else 0;
    var interpreter: ?[]const u8 = null;
    var dynamic: ?Elf64Phdr = null;
    var max_vaddr: u64 = mm_as.user_va_min;
    var phdr_vaddr: u64 = 0;
    const entry_pc = std.math.add(u64, ehdr.e_entry, load_bias) catch return error.SegmentOutOfBounds;
    var executable_entry = false;

    for (0..ehdr.e_phnum) |i| {
        const phdr = headerAt(elf_bytes, &ehdr, i);
        if (phdr.p_type == pt_interp) {
            if (is_interpreter or interpreter != null) return error.InvalidElf;
            interpreter = try interpreterPath(elf_bytes, phdr.p_offset, phdr.p_filesz);
        }
        if (phdr.p_type == pt_dynamic) {
            if (dynamic != null) return error.InvalidElf;
            try dynamicBytes(elf_bytes, &phdr);
            dynamic = phdr;
        }
        if (phdr.p_type != pt_load) continue;
        if (phdr.p_filesz > phdr.p_memsz) return error.InvalidElf;
        if (phdr.p_memsz == 0) continue;
        if (phdr.p_vaddr % page_size != phdr.p_offset % page_size) return error.InvalidElf;
        const file_end = std.math.add(u64, phdr.p_offset, phdr.p_filesz) catch return error.InvalidElf;
        if (file_end > elf_bytes.len) return error.InvalidElf;

        const is_r = (phdr.p_flags & pf_r) != 0;
        const is_w = (phdr.p_flags & pf_w) != 0;
        const is_x = (phdr.p_flags & pf_x) != 0;
        if (is_w and is_x) return error.WxViolation;

        const seg_vaddr = std.math.add(u64, phdr.p_vaddr, load_bias) catch return error.SegmentOutOfBounds;
        const seg_end = std.math.add(u64, seg_vaddr, phdr.p_memsz) catch return error.SegmentOutOfBounds;
        // Bound the untrusted endpoint before rounding up to the next page.
        if (seg_end >= mm_as.user_mmap_base) return error.SegmentOutOfBounds;
        const page_start = align_util.alignDown(@intCast(seg_vaddr), page_size);
        const page_end = align_util.alignUp(@intCast(seg_end), page_size);
        if (page_start < mm_as.user_va_min or page_end >= mm_as.user_mmap_base) {
            return error.SegmentOutOfBounds;
        }

        if ((!is_r and !is_x) or (is_w and !is_r)) return error.InvalidElf;
        target_as.mapSegmentZeroed(page_start, page_end - page_start, .{ .read = is_r, .write = is_w, .execute = is_x }, false, budget) catch |err| switch (err) {
            error.AlreadyMapped => return error.InvalidElf,
            else => return err,
        };
        if (phdr.p_filesz > 0) {
            const f_start: usize = @intCast(phdr.p_offset);
            const f_len: usize = @intCast(phdr.p_filesz);
            try target_as.writeInitialImageBytes(seg_vaddr, elf_bytes[f_start .. f_start + f_len]);
        }

        if (is_r and ehdr.e_phoff >= phdr.p_offset and ph_table_end <= file_end) {
            phdr_vaddr = seg_vaddr + (ehdr.e_phoff - phdr.p_offset);
        }
        if (page_end > max_vaddr) max_vaddr = page_end;
        if (is_x and entry_pc >= seg_vaddr and entry_pc < seg_vaddr + phdr.p_filesz) executable_entry = true;
    }

    // musl scans the complete in-memory program header table to locate PT_TLS.
    if (!executable_entry or phdr_vaddr == 0) return error.InvalidElf;
    if (is_interpreter and (dynamic == null or phdr_vaddr != load_bias + ehdr.e_phoff)) return error.InvalidElf;
    if (dynamic) |table| {
        for (0..ehdr.e_phnum) |i| {
            const load = headerAt(elf_bytes, &ehdr, i);
            if (containsTable(&load, &table)) break;
        } else return error.InvalidElf;
    }
    return .{
        .entry = entry_pc,
        .end = max_vaddr,
        .phdr = phdr_vaddr,
        .phent = ehdr.e_phentsize,
        .phnum = ehdr.e_phnum,
        .interpreter = interpreter,
    };
}

/// Map the program and its optional PT_INTERP before committing the exec.
/// AT_ENTRY, AT_PHDR and the initial break always describe the main program.
pub fn loadIntoAddressSpace(
    target_as: *mm_as.AddressSpace,
    elf_bytes: []const u8,
    path: []const u8,
    argv: []const []const u8,
    envp: []const []const u8,
    budget: mm_as.Budget,
) ElfLoadError!LoadResult {
    const stack_bytes = try budget.stackBytes();
    const program = try mapImage(target_as, elf_bytes, false, budget);
    var entry_pc = program.entry;
    if (program.interpreter) |name| {
        const interpreter = try vfs.openExecutable(null, name);
        defer interpreter.release();
        const bytes = try vfs.readContentsAlloc(target_as.allocator, interpreter);
        defer target_as.allocator.free(bytes);
        const loader = try mapImage(target_as, bytes, true, budget);
        entry_pc = loader.entry;
    }
    try target_as.mapSegmentZeroed(signal_trampoline, page_size, .{ .read = true, .write = false, .execute = true }, false, budget);
    try target_as.writeInitialImageBytes(signal_trampoline, hal.Trap.Signal.trampoline);
    hal.Cpu.syncInstructionCache();

    const brk_base = program.end;
    target_as.initBrk(brk_base);

    // The initial stack is a separate charge from private writable data.
    const stack_base = mm_as.user_stack_top - stack_bytes;
    try target_as.mapSegmentZeroed(stack_base, stack_bytes, .{ .read = true, .write = true, .execute = false }, true, budget);

    const user_sp = try populatePsAbiStack(
        target_as,
        stack_base,
        mm_as.user_stack_top,
        path,
        argv,
        envp,
        program,
    );

    return .{
        .entry_pc = entry_pc,
        .user_sp = user_sp,
        .brk_base = brk_base,
    };
}

fn populatePsAbiStack(
    target_as: *mm_as.AddressSpace,
    stack_base: u64,
    stack_top: u64,
    path: []const u8,
    argv: []const []const u8,
    envp: []const []const u8,
    program: Image,
) ElfLoadError!u64 {
    const max_args: usize = 32;
    if (argv.len > max_args or envp.len > max_args) return error.TooManyArguments;

    var sp = stack_top;
    var env_ptrs: [max_args]u64 = @splat(0);
    var argv_ptrs: [max_args]u64 = @splat(0);

    // AT_EXECFN must survive an arbitrary argv[0], including a multicall applet name.
    const execfn = try pushString(target_as, stack_base, &sp, path);
    for (envp, 0..) |value, i| env_ptrs[i] = try pushString(target_as, stack_base, &sp, value);
    for (argv, 0..) |value, i| argv_ptrs[i] = try pushString(target_as, stack_base, &sp, value);

    // Align downward to 16 bytes before laying out pointer vectors + auxv.
    sp &= ~@as(u64, 15);

    var random_address: u64 = 0;
    if (entropy.present()) {
        var block: [16]u8 = undefined;
        defer std.crypto.secureZero(u8, &block);
        if (sp - stack_base < block.len) return error.StackOverflow;
        _ = entropy.read(&block, .startup) catch return error.IoError;
        sp -= block.len;
        try target_as.writeInitialImageBytes(sp, &block);
        random_address = sp;
    }

    const entries = [_][2]u64{
        .{ AuxTag.phdr, program.phdr },
        .{ AuxTag.phent, program.phent },
        .{ AuxTag.phnum, program.phnum },
        .{ AuxTag.pagesz, page_size },
        .{ AuxTag.base, if (program.interpreter != null) interpreter_base else 0 },
        .{ AuxTag.flags, 0 },
        .{ AuxTag.entry, program.entry },
        .{ AuxTag.uid, 0 },
        .{ AuxTag.euid, 0 },
        .{ AuxTag.gid, 0 },
        .{ AuxTag.egid, 0 },
        .{ AuxTag.clktck, usage.user_hz },
        .{ AuxTag.secure, 0 },
        .{ AuxTag.execfn, execfn },
        .{ if (random_address != 0) AuxTag.random else AuxTag.null_tag, random_address },
        .{ AuxTag.null_tag, 0 },
    };
    const auxv = entries[0..if (random_address != 0) entries.len else entries.len - 1];

    const total_words: usize = 1 + argv.len + 1 + envp.len + 1 + auxv.len * 2;
    const vector_bytes = align_util.alignUp(total_words * @sizeOf(u64), 16);
    if (sp - stack_base < vector_bytes) return error.StackOverflow;
    const final_sp = sp - vector_bytes;
    std.debug.assert((final_sp & 15) == 0);

    var cursor = final_sp;
    const argc_val: u64 = argv.len;
    try writeU64(target_as, &cursor, argc_val);
    for (0..argv.len) |idx| {
        try writeU64(target_as, &cursor, argv_ptrs[idx]);
    }
    try writeU64(target_as, &cursor, 0);
    for (0..envp.len) |idx| {
        try writeU64(target_as, &cursor, env_ptrs[idx]);
    }
    try writeU64(target_as, &cursor, 0);
    for (auxv) |pair| {
        try writeU64(target_as, &cursor, pair[0]);
        try writeU64(target_as, &cursor, pair[1]);
    }

    return final_sp;
}

fn pushString(as: *mm_as.AddressSpace, base: u64, sp: *u64, value: []const u8) ElfLoadError!u64 {
    if (value.len >= sp.* - base) return error.StackOverflow;
    sp.* -= value.len + 1;
    try as.writeInitialImageBytes(sp.*, value);
    try as.writeInitialImageBytes(sp.* + value.len, &.{0});
    return sp.*;
}

fn writeU64(target_as: *mm_as.AddressSpace, cursor: *u64, val: u64) mm_as.AddressSpaceError!void {
    const bytes = mem.asBytes(&val);
    try target_as.writeInitialImageBytes(cursor.*, bytes);
    cursor.* += 8;
}

test "PT_INTERP is a bounded absolute path with exactly one terminal NUL" {
    const t = std.testing;
    try t.expectEqualStrings("/lib/ld", try interpreterPath("xx/lib/ld\x00more", 2, 8));
    try t.expectError(error.InvalidElf, interpreterPath("/lib/ld", 0, 7));
    try t.expectError(error.InvalidElf, interpreterPath("lib/ld\x00", 0, 7));
    try t.expectError(error.InvalidElf, interpreterPath("/a\x00b\x00", 0, 5));
    try t.expectError(error.InvalidElf, interpreterPath("/a\x00", 0, 4));
    try t.expectError(error.InvalidElf, interpreterPath("/a\x00", std.math.maxInt(u64), 3));
    try t.expectError(error.InvalidElf, interpreterPath("/a\x00", 0, 0));
    try t.expectError(error.InvalidElf, interpreterPath("/" ++ @as([255]u8, @splat('x')) ++ "\x00", 0, 257));
}

test "ELF dynamic entries terminate inside a readable file-backed region" {
    const t = std.testing;
    var load = mem.zeroes(Elf64Phdr);
    load.p_type = pt_load;
    load.p_flags = pf_r;
    load.p_filesz = 48;
    load.p_vaddr = 4096;
    var table = mem.zeroes(Elf64Phdr);
    table.p_offset = 16;
    table.p_vaddr = 4096 + 16;
    table.p_filesz = 32;
    table.p_memsz = 32;
    try t.expect(containsTable(&load, &table));
    var bytes: [48]u8 = @splat(1);
    try t.expectError(error.InvalidElf, dynamicBytes(&bytes, &table));
    @memset(bytes[32..40], 0);
    try dynamicBytes(&bytes, &table);
    table.p_vaddr += 1;
    try t.expect(!containsTable(&load, &table));
    table.p_vaddr -= 1;
    load.p_filesz -= 1;
    try t.expect(!containsTable(&load, &table));
    table.p_filesz = 17;
    try t.expectError(error.InvalidElf, dynamicBytes(&bytes, &table));
    table.p_offset = std.math.maxInt(u64);
    table.p_filesz = 16;
    try t.expectError(error.InvalidElf, dynamicBytes(&bytes, &table));
}
