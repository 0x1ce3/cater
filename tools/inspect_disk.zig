//! Host-only adapter for offline FAT family checks. Open one read-only file,
//! inspect a bounded snapshot and re-read its contents to detect changes.

const std = @import("std");
const audit = @import("disk_tools").fat;
const Sha256 = std.crypto.hash.sha2.Sha256;

// Match the driver's one-GiB home area and optional recovery log.
const max_bytes = (2 * 1024 * 1024 + audit.tail_sectors) * 512;

/// File contents and digest agreed across two independent reads.
pub const Result = struct {
    report: audit.Report,
    digest: [32]u8,
};

/// Caller must stop all writers. The digest detects changes during the
/// check, but does not replace exclusive access to an offline image.
pub fn check(io: std.Io, alloc: std.mem.Allocator, path: []const u8) !Result {
    const file = try std.Io.Dir.cwd().openFile(io, path, .{ .mode = .read_only });
    defer file.close(io);
    const size = try file.length(io);
    if (size > max_bytes) return error.ImageTooLarge;
    const bytes = try alloc.alloc(u8, @intCast(size));
    defer alloc.free(bytes);
    if (try file.readPositionalAll(io, bytes, 0) != size) return error.ImageChanged;
    var digest: [32]u8 = undefined;
    Sha256.hash(bytes, &digest, .{});
    const report = try @import("disk_tools").images.inspectSnapshot(alloc, bytes);

    var verify = Sha256.init(.{});
    var pos: usize = 0;
    while (pos < bytes.len) {
        const chunk = bytes[pos..][0..@min(256 * 1024, bytes.len - pos)];
        if (try file.readPositionalAll(io, chunk, pos) != chunk.len) return error.ImageChanged;
        verify.update(chunk);
        pos += chunk.len;
    }
    if (try file.length(io) != size or !std.mem.eql(u8, &digest, &verify.finalResult())) return error.ImageChanged;
    return .{ .report = report, .digest = digest };
}

/// Check a closed temporary test disk against the expected recovery state.
pub fn expect(io: std.Io, path: []const u8, expected: audit.Status) !audit.Report {
    const result = try check(io, std.heap.page_allocator, path);
    const r = result.report;
    std.debug.print("[fatcheck] {s} files={d} dirs={d} free={d} sha256={x} unchanged\n", .{
        @tagName(r.status), r.files, r.directories, r.free_clusters, result.digest,
    });
    if (r.status != expected) {
        std.debug.print("[fatcheck] expected {s}, problem={s} location={any}\n", .{
            @tagName(expected), r.problem orelse "unexpected recovery state", r.location,
        });
        return error.DiskCheckFailed;
    }
    return r;
}
