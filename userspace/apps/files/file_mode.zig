//! Userspace chmod mode evaluation. Each operand starts with its own
//! inode mode and a caller-supplied mask. Parsing never mutates the file.

const std = @import("std");
const Error = error{InvalidMode};

fn spread(bits: u32) u32 {
    return (bits & 7) * 0o111;
}

fn clause(text: []const u8, mode: *u32, directory: bool, mask: u32) Error!void {
    var i: usize = 0;
    var classes: u32 = 0;
    while (i < text.len) : (i += 1) {
        classes |= switch (text[i]) {
            'u' => @as(u32, 0o4700),
            'g' => @as(u32, 0o2070),
            'o' => @as(u32, 0o1007),
            'a' => @as(u32, 0o7777),
            else => break,
        };
    }
    if (i == text.len) return error.InvalidMode;
    if (classes == 0) classes = 0o7777 & ~(mask & 0o777);
    while (i < text.len) {
        const op = text[i];
        if (op != '+' and op != '-' and op != '=') return error.InvalidMode;
        i += 1;
        var bits: u32 = 0;
        if (i < text.len and std.mem.indexOfScalar(u8, "ugo", text[i]) != null) {
            const shift: u5 = switch (text[i]) {
                'u' => 6,
                'g' => 3,
                else => 0,
            };
            bits = spread(mode.* >> shift);
            i += 1;
        } else {
            while (i < text.len) : (i += 1) {
                bits |= switch (text[i]) {
                    'r' => @as(u32, 0o444),
                    'w' => @as(u32, 0o222),
                    'x' => @as(u32, 0o111),
                    'X' => @as(u32, if (directory or mode.* & 0o111 != 0) 0o111 else 0),
                    's' => @as(u32, 0o6000),
                    't' => @as(u32, 0o1000),
                    else => break,
                };
            }
        }
        if (op == '=') mode.* &= ~classes;
        if (op == '-') mode.* &= ~(bits & classes) else mode.* |= bits & classes;
    }
}

/// Evaluate octal permissions or comma-separated symbolic changes in order.
pub fn evaluate(text: []const u8, current: u32, directory: bool, mask: u32) Error!u32 {
    if (text.len == 0) return error.InvalidMode;
    if (std.ascii.isDigit(text[0])) {
        if (text.len > 4) return error.InvalidMode;
        for (text) |ch| if (ch < '0' or ch > '7') return error.InvalidMode;
        return std.fmt.parseInt(u32, text, 8) catch return error.InvalidMode;
    }
    var result = current & 0o7777;
    var clauses = std.mem.splitScalar(u8, text, ',');
    while (clauses.next()) |part| try clause(part, &result, directory, mask);
    return result;
}

test "symbolic permissions copy classes and respect masked and explicit changes" {
    const t = std.testing;
    try t.expectEqual(0o640, try evaluate("0640", 0, false, 0o777));
    try t.expectEqual(0o750, try evaluate("u=rwx,g=u-w,o=", 0o4666, false, 0));
    try t.expectEqual(0o644, try evaluate("+rw", 0, false, 0o022));
    try t.expectEqual(0o666, try evaluate("a+rw", 0, false, 0o022));
    try t.expectEqual(0o600, try evaluate("a+X", 0o600, false, 0));
    try t.expectEqual(0o711, try evaluate("a+X", 0o600, true, 0));
    try t.expectEqual(0o7755, try evaluate("ug+s,+t", 0o755, false, 0));
    for ([_][]const u8{ "", "u", "888", "77777", "u+r,", "u+w,,o-r", "o=gx", "ug=z" }) |bad|
        try t.expectError(error.InvalidMode, evaluate(bad, 0, false, 0));
}
