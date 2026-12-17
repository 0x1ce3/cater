//! Minimal freestanding C string/memory symbol shim for `dtc/libfdt`.
//!
//! Exports only the string functions not provided by Zig's `compiler_rt`
//! (`memcpy`, `memmove`, `memset`, `memcmp` are supplied by `compiler_rt`).

const std = @import("std");

/// Freestanding `strlen` exported for `libfdt`.
export fn strlen(s: [*:0]const u8) callconv(.c) usize {
    var i: usize = 0;
    while (s[i] != 0) : (i += 1) {}
    return i;
}

/// Freestanding `strnlen` exported for `libfdt`.
export fn strnlen(s: [*]const u8, maxlen: usize) callconv(.c) usize {
    var i: usize = 0;
    while (i < maxlen and s[i] != 0) : (i += 1) {}
    return i;
}

/// Freestanding `strcmp` exported for `libfdt`.
export fn strcmp(a: [*:0]const u8, b: [*:0]const u8) callconv(.c) c_int {
    var i: usize = 0;
    while (a[i] != 0 and a[i] == b[i]) : (i += 1) {}
    return @as(c_int, a[i]) - @as(c_int, b[i]);
}

/// Freestanding `strncmp` exported for `libfdt`.
export fn strncmp(a: [*]const u8, b: [*]const u8, n: usize) callconv(.c) c_int {
    var i: usize = 0;
    while (i < n) : (i += 1) {
        if (a[i] != b[i] or a[i] == 0) {
            return @as(c_int, a[i]) - @as(c_int, b[i]);
        }
    }
    return 0;
}

/// Freestanding `strchr` exported for `libfdt`.
export fn strchr(s: [*:0]const u8, c: c_int) callconv(.c) ?[*]const u8 {
    const target: u8 = @truncate(@as(u32, @bitCast(c)));
    var i: usize = 0;
    while (true) : (i += 1) {
        if (s[i] == target) return s + i;
        if (s[i] == 0) return null;
    }
}

/// Freestanding `strrchr` exported for `libfdt`.
export fn strrchr(s: [*:0]const u8, c: c_int) callconv(.c) ?[*]const u8 {
    const target: u8 = @truncate(@as(u32, @bitCast(c)));
    var last: ?[*]const u8 = null;
    var i: usize = 0;
    while (true) : (i += 1) {
        if (s[i] == target) last = s + i;
        if (s[i] == 0) return last;
    }
}

/// Freestanding `memchr` exported for `libfdt`.
export fn memchr(s: [*]const u8, c: c_int, n: usize) callconv(.c) ?[*]const u8 {
    const target: u8 = @truncate(@as(u32, @bitCast(c)));
    for (0..n) |i| {
        if (s[i] == target) return s + i;
    }
    return null;
}

/// Freestanding `strtoul` exported for `libfdt` property/path numeric parsing.
export fn strtoul(nptr: [*:0]const u8, endptr: ?*?[*]const u8, base_in: c_int) callconv(.c) c_ulong {
    var p: usize = 0;
    while (nptr[p] == ' ' or nptr[p] == '\t' or nptr[p] == '\n' or nptr[p] == '\r') : (p += 1) {}

    var base: u64 = @intCast(base_in);
    if (base == 0) {
        if (nptr[p] == '0') {
            if (nptr[p + 1] == 'x' or nptr[p + 1] == 'X') {
                base = 16;
                p += 2;
            } else {
                base = 8;
                p += 1;
            }
        } else {
            base = 10;
        }
    } else if (base == 16 and nptr[p] == '0' and (nptr[p + 1] == 'x' or nptr[p + 1] == 'X')) {
        p += 2;
    }

    var acc: u64 = 0;
    while (nptr[p] != 0) : (p += 1) {
        const ch = nptr[p];
        const digit: u64 = switch (ch) {
            '0'...'9' => ch - '0',
            'a'...'z' => ch - 'a' + 10,
            'A'...'Z' => ch - 'A' + 10,
            else => break,
        };
        if (digit >= base) break;
        acc = acc *% base +% digit;
    }

    if (endptr) |ep| {
        ep.* = nptr + p;
    }
    return @intCast(acc);
}
