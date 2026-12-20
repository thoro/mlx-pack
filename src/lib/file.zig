//! An immutable, allocation-free file handle. Keep ref pinned while reading.
const std = @import("std");
const disk = @import("format.zig");
const block = @import("blockdev.zig");
const File = @This();
const rate = @import("rate.zig");
const Sha256 = @import("sha256.zig");
const Transfer = @import("transfer.zig");
const source = @import("source.zig");
pub const buffer_size = Transfer.buffer_size;

dev: block.BlockDev,
uuid: disk.Uuid,
ref: disk.PackRef,
offset: u64,
size: u64,
crc32c: u32,

/// Compare the payload of a same-sized local file with this record.
pub fn matchesChecksum(self: File, io: std.Io, local: std.Io.File, buf: []u8) !bool {
    var crc = disk.Crc.init();
    var off: u64 = 0;
    while (off < self.size) {
        const len = @min(buf.len, self.size - off);
        if (try local.readPositionalAll(io, buf[0..len], off) != len) return false;
        crc.update(buf[0..len]);
        off += len;
    }
    return crc.final() == self.crc32c;
}

/// Compute both checksums of the pinned bytes in one ordered transfer.
/// Return the actual SHA-256 even on CRC mismatch for verification reports.
pub fn checksums(self: File, buf: []u8) !struct { sha256: Sha256.Digest, crc_ok: bool } {
    var sha = Sha256.init();
    var transfer: Transfer = .{ .dev = self.dev, .offset = self.offset, .length = self.size, .sha256 = &sha };
    const crc = try transfer.run(buf);
    return .{ .sha256 = sha.final(), .crc_ok = crc == self.crc32c };
}

/// Stream to a fresh temporary file, verify and fsync before publication.
/// Keep the version pinned and supply at least buffer_size bytes of scratch.
/// The written payload bypasses the page cache, as source reads do.
pub fn copyTo(self: File, io: std.Io, local: std.Io.File, buf: []u8) !void {
    try source.uncachedWrites(local);
    var transfer: Transfer = .{
        .dev = self.dev,
        .offset = self.offset,
        .length = self.size,
        .cache = .{ .io = io, .file = local },
    };
    if (try transfer.run(buf) != self.crc32c) return error.ChecksumMismatch;
    try local.sync(io);
    source.dropWritten(local);
}

/// Read up to dst.len bytes, returning a short count at EOF.
pub fn readAt(self: File, dst: []u8, off: u64) block.Error!usize {
    const n = @min(dst.len, self.size -| off);
    if (n == 0) return 0;
    const lba = self.dev.lba_bytes;
    if (n % lba == 0 and off % lba == 0) {
        try rate.readAt(self.dev, dst[0..n], self.offset + off);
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
        rate.readBatch(self.dev, ops[0..count]) catch |err| {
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
