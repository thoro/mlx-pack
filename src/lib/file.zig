//! An immutable, allocation-free file handle. Keep ref pinned while reading.
const std = @import("std");
const disk = @import("format.zig");
const block = @import("blockdev.zig");
const File = @This();

dev: block.BlockDev,
uuid: disk.Uuid,
ref: disk.PackRef,
offset: u64,
size: u64,
crc32c: u32,

/// Read up to dst.len bytes, returning a short count at EOF.
pub fn readAt(self: File, dst: []u8, off: u64) block.Error!usize {
    const n = @min(dst.len, self.size -| off);
    if (n == 0) return 0;
    const lba = self.dev.lba_bytes;
    if (n % lba == 0 and off % lba == 0) {
        try self.dev.readAt(dst[0..n], self.offset + off);
    } else {
        var ranges = [_]block.Range{.{ .off = off, .dst = dst[0..n] }};
        self.readBatch(&ranges) catch |err| return ranges[0].status orelse err;
    }
    return n;
}

/// Read exact file-relative ranges. Every range gets its own completion status.
/// Send aligned interiors directly and bounce at most two partial LBAs per range.
pub fn readBatch(self: File, ranges: []block.Range) block.Error!void {
    const width = 8;
    var bounce: [width][2]disk.Page = undefined;
    var ops: [3 * width]block.Range = undefined;
    var parts: [3 * width]struct { owner: *block.Range, dest: []u8, skip: usize } = undefined;
    var failed = false;
    const lba = self.dev.lba_bytes;
    var start: usize = 0;
    while (start < ranges.len) : (start += width) {
        var count: usize = 0;
        for (ranges[start..@min(start + width, ranges.len)], 0..) |*r, i| {
            r.status = null;
            if (r.off > self.size or r.dst.len > self.size - r.off) {
                r.status = error.OutOfRange;
                failed = true;
                continue;
            }
            var dst = r.dst;
            var at = self.offset + r.off;
            while (dst.len != 0) {
                const skip = at % lba;
                const direct = skip == 0 and dst.len >= lba;
                const n = if (direct) dst.len - dst.len % lba else @min(lba - skip, dst.len);
                ops[count] = .{
                    .off = at - skip,
                    .dst = if (direct) dst[0..n] else bounce[i][@intFromBool(skip == 0)][0..lba],
                };
                parts[count] = .{ .owner = r, .dest = if (direct) dst[0..0] else dst[0..n], .skip = skip };
                count += 1;
                at += n;
                dst = dst[n..];
            }
        }
        if (count == 0) continue;
        self.dev.readBatch(ops[0..count]) catch |err| {
            failed = true;
            if (err != error.Io) for (ops[0..count]) |*op| {
                op.status = err;
            };
        };
        for (ops[0..count], parts[0..count]) |op, part| {
            if (op.status) |err| {
                part.owner.status = err;
                failed = true;
            } else if (part.dest.len != 0) {
                @memcpy(part.dest, op.dst[part.skip..][0..part.dest.len]);
            }
        }
    }
    if (failed) return error.Io;
}
