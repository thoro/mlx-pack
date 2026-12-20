//! Shared enumeration and cache-bypassing reads for hash and upload.
const std = @import("std");
const Io = std.Io;
const c = std.c;
const Source = @This();
const Sha256 = @import("sha256.zig");
const rate = @import("rate.zig");
const linux = @import("builtin").os.tag == .linux;
const alignment = 4096;
pub const buffer_alignment = std.mem.Alignment.fromByteUnits(alignment);

path: []const u8,
content: union(enum) {
    bytes: []const u8,
    local: struct { dir: Io.Dir, io: Io, size: u64 },
},
expected_sha256: ?Sha256.Digest = null,

/// Length of the payload before any block rounding.
pub fn size(s: Source) u64 {
    return switch (s.content) {
        .bytes => |b| b.len,
        .local => |f| f.size,
    };
}

fn lessThan(_: void, a: Source, b: Source) bool {
    return std.mem.lessThan(u8, a.path, b.path);
}

/// Collect regular files in bytewise path order. Names live in the caller's arena.
pub fn walk(a: std.mem.Allocator, io: Io, dir: Io.Dir) ![]Source {
    var sources: std.ArrayList(Source) = .empty;
    var it = try dir.walk(a);
    defer it.deinit();
    while (try it.next(io)) |e| {
        if (e.kind == .directory) continue;
        if (e.kind != .file) return error.UnsupportedFile;
        if (!@import("format.zig").validPath(e.path)) return error.InvalidPath;
        const info = try e.dir.statFile(io, e.basename, .{ .follow_symlinks = false });
        if (info.kind != .file) return error.UnsupportedFile;
        try sources.append(a, .{ .path = try a.dupe(u8, e.path), .content = .{ .local = .{ .io = io, .dir = dir, .size = info.size } } });
    }
    std.mem.sort(Source, sources.items, {}, lessThan);
    return sources.items;
}

pub const Reader = struct {
    file: Io.File,
    io: Io,
    length: u64,

    /// Close after all outstanding positional reads finish.
    pub fn close(r: Reader) void {
        r.file.close(r.io);
    }

    /// Check for growth, including an initially empty file.
    pub fn checkLength(r: Reader) !void {
        if (try r.file.length(r.io) != r.length) return error.SourceChanged;
    }

    /// Read a whole aligned chunk or the remaining tail. Linux may return
    /// an unaligned EOF count. Never issue another direct read at that offset.
    pub fn read(r: Reader, buf: []u8, off: u64) ![]u8 {
        const len = @min(buf.len, r.length - off);
        var pos: usize = 0;
        while (pos < len) {
            const n = rate.admit(len - pos);
            const request = if (linux) std.mem.alignForward(usize, n, alignment) else n;
            if (try r.file.readPositional(r.io, &.{buf[pos..][0..request]}, off + pos) != n)
                return error.SourceChanged;
            pos += n;
        }
        return buf[0..len];
    }
};

/// Keep a destination's payload out of the page cache. macOS stops caching
/// on this descriptor before the first write. Linux drops the clean pages
/// after `sync` in `dropWritten`, since O_DIRECT writes need aligned tails.
pub fn uncachedWrites(file: std.Io.File) !void {
    if (@import("builtin").os.tag == .macos) {
        if (c.fcntl(file.handle, c.F.NOCACHE, @as(c_int, 1)) != 0) return error.CacheBypassFailed;
    }
}

/// Advise Linux to drop the synced pages of a written file. Best effort:
/// the data is already durable, and only cache residency is at stake.
pub fn dropWritten(file: std.Io.File) void {
    if (linux) _ = std.os.linux.fadvise(file.handle, 0, 0, std.os.linux.POSIX_FADV.DONTNEED);
}

/// Set the cache policy on this descriptor alone, before the first read.
pub fn open(s: Source) !Reader {
    const local = s.content.local;
    const file = try local.dir.openFile(local.io, s.path, .{ .follow_symlinks = false });
    errdefer file.close(local.io);
    if (linux) {
        const direct: c_int = @bitCast(c.O{ .DIRECT = true });
        const flags = c.fcntl(file.handle, c.F.GETFL);
        if (flags < 0 or c.fcntl(file.handle, c.F.SETFL, flags | direct) != 0)
            return error.CacheBypassFailed;
    } else if (@import("builtin").os.tag == .macos) {
        if (c.fcntl(file.handle, c.F.NOCACHE, @as(c_int, 1)) != 0) return error.CacheBypassFailed;
    }
    const reader: Reader = .{ .file = file, .io = local.io, .length = local.size };
    try reader.checkLength();
    return reader;
}

/// Hash a walked file with reusable, page-aligned scratch space.
pub fn hash(s: Source, buf: []u8) !Sha256.Digest {
    const reader = try s.open();
    defer reader.close();
    var sha = Sha256.init();
    var off: u64 = 0;
    while (off < reader.length) {
        const data = try reader.read(buf, off);
        sha.update(data);
        off += data.len;
    }
    try reader.checkLength();
    return sha.final();
}
