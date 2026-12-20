//! Userspace mapped-file inspector and in-place editor. The process owns a
//! single view, checks the file extent and waits for writeback before exit.

const std = @import("std");
const cater = @import("cater");
const api = cater.posix;
const p = cater.abi.posix;

fn fail(operation: []const u8, result: i64) u8 {
    cater.io.eprint("mmap: {s} failed ({d})\n", .{ operation, result });
    return 1;
}

/// With no offset, print the entire snapshot. Edits never extend the file.
pub fn main(args: []const [:0]const u8) u8 {
    if (args.len != 2 and args.len != 4) {
        cater.io.eprint("usage: mmap file [byte-offset text]\n", .{});
        return 2;
    }
    const editing = args.len == 4;
    const offset = if (editing) std.fmt.parseInt(usize, args[2], 10) catch {
        cater.io.eprint("mmap: expected a nonnegative decimal offset\n", .{});
        return 2;
    } else 0;
    const opened = api.open(args[1].ptr, if (editing) p.O_RDWR else p.O_RDONLY, 0);
    if (opened < 0) return fail("open", opened);
    const fd: i32 = @intCast(opened);
    defer _ = api.close(fd);
    var stat: p.Stat = .{};
    const rc = api.fstat(fd, &stat);
    if (rc < 0) return fail("stat", rc);
    if (stat.st_mode & p.S_IFMT != p.S_IFREG) {
        cater.io.eprint("mmap: expected a regular file\n", .{});
        return 2;
    }
    if (stat.st_size < 0) return fail("size", stat.st_size);
    const size: usize = @intCast(stat.st_size);
    const count = if (editing) args[3].len else size;
    if (offset > size or count > size - offset) {
        cater.io.eprint("mmap: edit exceeds file size ({d} bytes)\n", .{size});
        return 2;
    }
    if (count == 0) return 0;
    const start = offset & ~@as(usize, 4095);
    const skip = offset - start;
    const len = skip + count;
    const mapped = api.mmap(0, len, if (editing) p.PROT_READ | p.PROT_WRITE else p.PROT_READ, if (editing) p.MAP_SHARED else p.MAP_PRIVATE, fd, start);
    if (mapped < 0) return fail("map", mapped);
    const base: u64 = @intCast(mapped);
    const bytes: [*]u8 = @ptrFromInt(base);
    var result: u8 = 0;
    if (editing) {
        @memcpy(bytes[skip..len], args[3]);
        const flushed = api.msync(base, len, p.MS_SYNC);
        if (flushed < 0) result = fail("sync", flushed);
    } else {
        var done: usize = 0;
        while (done < len) {
            const n = api.write(1, bytes[done..len]);
            if (n <= 0) {
                result = fail("output", n);
                break;
            }
            done += @intCast(n);
        }
    }
    const unmapped = api.munmap(base, len);
    if (unmapped < 0) return fail("unmap", unmapped);
    return result;
}
