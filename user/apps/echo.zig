//! Userspace echo. All vectors borrow immutable argument storage. Submit
//! the line as a single logical record for pipes and message devices.

const cater = @import("cater");
const api = cater.posix;
const p = cater.abi.posix;

/// Separate the arguments with spaces and finish with a newline.
pub fn main(args: []const [:0]const u8) u8 {
    var parts: [64]p.IoVec = undefined;
    var count: usize = 0;
    if (args.len > 32) return 1;
    if (args.len > 1) {
        for (args[1..], 0..) |arg, i| {
            if (i != 0) {
                parts[count] = p.IoVec.input(" ");
                count += 1;
            }
            parts[count] = p.IoVec.input(arg);
            count += 1;
        }
    }
    parts[count] = p.IoVec.input("\n");
    var pending = parts[0 .. count + 1];
    while (pending.len != 0) {
        const result = api.writev(1, pending);
        if (result == p.negErrno(.EINTR)) continue;
        if (result <= 0) return 1;
        var written: usize = @intCast(result);
        while (pending.len != 0 and written >= pending[0].iov_len) {
            written -= pending[0].iov_len;
            pending = pending[1..];
        }
        if (written != 0) {
            pending[0].iov_base += written;
            pending[0].iov_len -= written;
        }
    }
    return 0;
}
