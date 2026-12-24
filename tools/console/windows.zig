//! Windows host console backend. Own the COM handle exclusively and restore
//! the caller's input mode on every exit, including a USB disconnect.

const std = @import("std");
const win = std.os.windows;
const Handle = win.HANDLE;
const Port = @This();

serial: Handle,
input: Handle,
saved_mode: u32,

// Win32 DCB, COMMTIMEOUTS and the KEY_EVENT arm of INPUT_RECORD.
const Dcb = extern struct {
    length: u32 = @sizeOf(Dcb),
    baud: u32,
    flags: u32 = 1, // fBinary only. No parity checks, modem lines or handshakes.
    reserved: u16 = 0,
    xon_limit: u16 = 0,
    xoff_limit: u16 = 0,
    data_bits: u8 = 8,
    parity: u8 = 0,
    stop_bits: u8 = 0,
    xon: u8 = 17,
    xoff: u8 = 19,
    err: u8 = 0,
    eof: u8 = 0,
    event: u8 = 0,
    reserved1: u16 = 0,
};
const Timeouts = extern struct {
    interval: u32 = std.math.maxInt(u32),
    read_multiplier: u32 = 0,
    read_constant: u32 = 0,
    write_multiplier: u32 = 0,
    write_constant: u32 = 1000,
};
const Input = extern struct {
    kind: u16,
    down: i32,
    repeat: u16,
    key: u16,
    scan: u16,
    char: u16,
    state: u32,
};
comptime {
    std.debug.assert(@sizeOf(Dcb) == 28 and @sizeOf(Timeouts) == 20 and @sizeOf(Input) == 20);
}

extern "kernel32" fn CreateFileA([*:0]const u8, u32, u32, ?*anyopaque, u32, u32, ?Handle) callconv(.winapi) Handle;
extern "kernel32" fn CloseHandle(Handle) callconv(.winapi) i32;
extern "kernel32" fn SetCommState(Handle, *const Dcb) callconv(.winapi) i32;
extern "kernel32" fn SetCommTimeouts(Handle, *const Timeouts) callconv(.winapi) i32;
extern "kernel32" fn ReadFile(Handle, [*]u8, u32, *u32, ?*anyopaque) callconv(.winapi) i32;
extern "kernel32" fn WriteFile(Handle, [*]const u8, u32, *u32, ?*anyopaque) callconv(.winapi) i32;
extern "kernel32" fn GetConsoleMode(Handle, *u32) callconv(.winapi) i32;
extern "kernel32" fn SetConsoleMode(Handle, u32) callconv(.winapi) i32;
extern "kernel32" fn WaitForSingleObject(Handle, u32) callconv(.winapi) u32;
extern "kernel32" fn ReadConsoleInputW(Handle, [*]Input, u32, *u32) callconv(.winapi) i32;

fn deviceName(buf: []u8, path: []const u8) ![:0]const u8 {
    if (path.len < 4 or !std.ascii.eqlIgnoreCase(path[0..3], "COM") or path[3] == '0')
        return error.ExpectedComPort;
    for (path[3..]) |c| if (!std.ascii.isDigit(c)) return error.ExpectedComPort;
    // COM10 and higher require the Win32 device namespace.
    return std.fmt.bufPrintSentinel(buf, "\\\\.\\COM{s}", .{path[3..]}, 0) catch error.ExpectedComPort;
}

/// Configure 8N1 and disable local echo, line editing and Ctrl-C processing.
pub fn open(path: [:0]const u8, baud: u32) !Port {
    var name: [32]u8 = undefined;
    const device = try deviceName(&name, path);
    const input = std.Io.File.stdin().handle;
    var mode: u32 = undefined;
    if (GetConsoleMode(input, &mode) == 0) return error.InteractiveTerminalRequired;
    const serial = CreateFileA(device, 0xc0000000, 0, null, 3, 0, null);
    if (serial == win.INVALID_HANDLE_VALUE) return switch (win.GetLastError()) {
        .FILE_NOT_FOUND, .PATH_NOT_FOUND => error.PortNotFound,
        .ACCESS_DENIED, .SHARING_VIOLATION => error.PortBusyOrAccessDenied,
        else => error.OpenFailed,
    };
    errdefer _ = CloseHandle(serial);
    if (SetCommState(serial, &.{ .baud = baud }) == 0 or SetCommTimeouts(serial, &.{}) == 0)
        return error.SerialSetupFailed;
    if (SetConsoleMode(input, mode & ~@as(u32, 7)) == 0) return error.ConsoleSetupFailed;
    return .{ .serial = serial, .input = input, .saved_mode = mode };
}

/// Poll both directions fairly. A nonblocking read plus an idle wait keeps
/// keyboard latency bounded without spinning when the device is silent.
pub fn poll(self: *Port, rx: []u8, keys: []u8) !struct { usize, usize } {
    var received: u32 = undefined;
    if (ReadFile(self.serial, rx.ptr, @intCast(rx.len), &received, null) == 0) return error.SerialReadFailed;
    switch (WaitForSingleObject(self.input, if (received == 0) 8 else 0)) {
        0 => {},
        258 => return .{ received, 0 }, // WAIT_TIMEOUT
        else => return error.ConsoleReadFailed,
    }
    var records: [32]Input = undefined;
    var count: u32 = undefined;
    if (ReadConsoleInputW(self.input, &records, records.len, &count) == 0) return error.ConsoleReadFailed;
    var n: usize = 0;
    for (records[0..count]) |event| {
        if (event.kind != 1 or event.down == 0 or event.char == 0) continue;
        for (0..event.repeat) |_| {
            if (keys.len - n < 3) break;
            n += std.unicode.utf8Encode(event.char, keys[n..]) catch continue;
        }
    }
    return .{ received, n };
}

/// Treat a zero-byte write as a timeout, including unplugged adapters.
pub fn writeAll(self: *Port, bytes: []const u8) !void {
    var rest = bytes;
    while (rest.len != 0) {
        var n: u32 = undefined;
        if (WriteFile(self.serial, rest.ptr, @intCast(rest.len), &n, null) == 0 or n == 0)
            return error.SerialWriteFailed;
        rest = rest[n..];
    }
}

/// Release the terminal and the adapter without sending any more data.
pub fn close(self: *Port) void {
    _ = SetConsoleMode(self.input, self.saved_mode);
    _ = CloseHandle(self.serial);
}

test "only numbered COM ports can enter the Windows device namespace" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("\\\\.\\COM12", try deviceName(&buf, "com12"));
    for ([_][]const u8{ "", "COM", "COM0", "COM1:", "C:\\file", "COM8\\x" }) |path|
        try std.testing.expectError(error.ExpectedComPort, deviceName(&buf, path));
}
