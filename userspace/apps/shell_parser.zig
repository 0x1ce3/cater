//! Userspace grammar for bounded pipelines with optional redirection and
//! background execution. All strings borrow one buffer through fork/exec.
//! Parse the entire input before opening a destination or starting a child.

const std = @import("std");

/// Maximum input length in bytes, excluding the line terminator.
pub const max_line = 256;
/// Bound the number of children in one process group.
pub const max_stages = 8;
/// Maximum argv length for each pipeline stage.
pub const max_args = 16;

const Command = struct {
    argv: [max_args][:0]const u8 = undefined,
    count: usize = 0,

    /// Arguments with quoting removed and a NUL terminator for each syscall.
    pub fn args(self: *const Command) []const [:0]const u8 {
        return self.argv[0..self.count];
    }
};

/// The destination applies to the last command in a pipeline.
pub const Output = struct {
    path: [:0]const u8,
    append: bool,
};

/// Commands execute from left to right under a single job number.
pub const Line = struct {
    stages: [max_stages]Command = @splat(.{}),
    count: usize = 1,
    output: ?Output = null,
    background: bool = false,
};

/// Splits unquoted operators and whitespace. Either quote style is literal
/// until its matching delimiter, with no expansion or escape processing.
pub fn parse(input: []const u8, storage: *[max_line + 1]u8) !Line {
    if (input.len > max_line) return error.LineTooLong;
    var line = Line{};
    var command = &line.stages[0];
    var redirect: ?bool = null;
    var i: usize = 0;
    var pos: usize = 0;
    while (i < input.len) {
        const ch = input[i];
        if (ch == ' ' or ch == '\t') {
            i += 1;
            continue;
        }
        if (ch == '&') {
            if (std.mem.trim(u8, input[i + 1 ..], " \t").len != 0) return error.InvalidSyntax;
            line.background = true;
            break;
        }
        if (line.output != null) return error.InvalidSyntax;
        if (ch == '|' or ch == '>') {
            if (command.count == 0 or redirect != null) return error.InvalidSyntax;
            i += 1;
            if (ch == '|') {
                if (line.count == max_stages) return error.TooManyStages;
                command = &line.stages[line.count];
                line.count += 1;
            } else {
                const append = i < input.len and input[i] == '>';
                if (append) i += 1;
                redirect = append;
            }
            continue;
        }

        const start = pos;
        var quote: ?u8 = null;
        while (i < input.len) : (i += 1) {
            const c = input[i];
            if (c == 0) return error.InvalidSyntax;
            if (quote) |q| {
                if (c == q) {
                    quote = null;
                    continue;
                }
            } else switch (c) {
                '\'', '"' => {
                    quote = c;
                    continue;
                },
                ' ', '\t', '|', '>', '&' => break,
                else => {},
            }
            storage[pos] = c;
            pos += 1;
        }
        if (quote != null) return error.UnclosedQuote;
        // Each non-final terminator replaces at least one separator.
        storage[pos] = 0;
        const word = storage[start..pos :0];
        pos += 1;
        if (redirect) |append| {
            if (word.len == 0) return error.InvalidSyntax;
            line.output = .{ .path = word, .append = append };
        } else {
            if (command.count == max_args) return error.TooManyArguments;
            if (command.count == 0 and word.len == 0) return error.InvalidSyntax;
            command.argv[command.count] = word;
            command.count += 1;
        }
    }
    if (command.count == 0 or (redirect != null and line.output == null)) return error.InvalidSyntax;
    return line;
}

test "quoted operators, empty arguments and adjacent fragments survive a pipeline" {
    var storage: [max_line + 1]u8 = undefined;
    const line = try parse("echo 'a | b > c' \"\"|cat>>/data/\"Notes 1\"/'my file'.txt ", &storage);
    try std.testing.expectEqual(3, line.stages[0].count);
    try std.testing.expectEqualStrings("a | b > c", line.stages[0].args()[1]);
    try std.testing.expectEqualStrings("", line.stages[0].args()[2]);
    try std.testing.expectEqualStrings("cat", line.stages[1].args()[0]);
    try std.testing.expect(line.output.?.append);
    try std.testing.expectEqualStrings("/data/Notes 1/my file.txt", line.output.?.path);
    const simple = try parse("mkdir '/data/new folder'", &storage);
    try std.testing.expectEqualStrings("/data/new folder", simple.stages[0].args()[1]);
    try std.testing.expect(simple.output == null);
}

test "only an unquoted final ampersand backgrounds the whole job" {
    var storage: [max_line + 1]u8 = undefined;
    const line = try parse("echo 'a&b'|cat>>'c&d'&  ", &storage);
    try std.testing.expect(line.background and line.output.?.append);
    try std.testing.expectEqualStrings("a&b", line.stages[0].args()[1]);
    try std.testing.expectEqualStrings("c&d", line.output.?.path);
    try std.testing.expect(!(try parse("echo '&'", &storage)).background);
    for ([_][]const u8{ "&", "echo&&", "echo& cat", "cat >&", "cat | &", "echo >x & > y" }) |bad|
        try std.testing.expectError(error.InvalidSyntax, parse(bad, &storage));
}

test "malformed or truncated lines never produce an executable command" {
    var storage: [max_line + 1]u8 = undefined;
    for ([_][]const u8{ "|cat", "cat|", "cat||cat", "a|b||c", "a|>b", ">out", "a>>>b", "a > ", "a > ''", "a > b c", "a > b | c", "a>b>c", "''>b", "a\x00b" }) |bad| {
        try std.testing.expectError(error.InvalidSyntax, parse(bad, &storage));
    }
    try std.testing.expectError(error.UnclosedQuote, parse("echo > 'a file", &storage));
    try std.testing.expectError(error.TooManyArguments, parse("a b c d e f g h i j k l m n o p q", &storage));
    const bytes: [max_line + 1]u8 = @splat('a');
    try std.testing.expectError(error.LineTooLong, parse(&bytes, &storage));
    const full = try parse(bytes[0..max_line], &storage);
    try std.testing.expectEqual(max_line, full.stages[0].args()[0].len);
}

test "pipelines share one final output and reject empty or excess stages" {
    const t = std.testing;
    var storage: [max_line + 1]u8 = undefined;
    const line = try parse("echo 'x|y' | tee /tmp/a | cat|cat|cat|cat|cat|cat >> 'my file' &", &storage);
    try t.expectEqual(max_stages, line.count);
    try t.expect(line.background and line.output.?.append);
    try t.expectEqualStrings("my file", line.output.?.path);
    try t.expectEqualStrings("x|y", line.stages[0].args()[1]);
    try t.expectEqualStrings("/tmp/a", line.stages[1].args()[1]);
    for (line.stages[2..]) |*stage| try t.expectEqualStrings("cat", stage.args()[0]);
    try t.expectError(error.TooManyStages, parse("a|b|c|d|e|f|g|h|i", &storage));
    for ([_][]const u8{ "a|b|", "a|b | >out", "a|b >out|c", "a|b|&", "a|''|c" }) |bad|
        try t.expectError(error.InvalidSyntax, parse(bad, &storage));
}
