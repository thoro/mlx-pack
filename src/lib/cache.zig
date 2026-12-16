//! A local cache rooted at an open, private cache_dir. Sidecars mirror the
//! data paths under <uuid>/<id>/.checksums so pack names cannot collide with them.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const disk = @import("format.zig");
const File = @import("file.zig");
const Cache = @This();

io: Io,
dir: Io.Dir,
allocator: Allocator,

pub const State = enum { missing, stale, cached };

fn key(c: Cache, file: File, rel: []const u8, sidecar: bool) ![]u8 {
    if (!disk.validPath(rel)) return error.InvalidPath;
    return std.fmt.allocPrint(c.allocator, "{s}/{d}/{s}{d}/{s}", .{
        std.fmt.bytesToHex(file.uuid, .lower), file.ref.id,
        if (sidecar) ".checksums/" else "",    file.ref.generation,
        rel,
    });
}

fn metadata(file: File) [12]u8 {
    var bytes: [12]u8 = undefined;
    std.mem.writeInt(u64, bytes[0..8], file.ref.generation, .little);
    std.mem.writeInt(u32, bytes[8..], file.crc32c, .little);
    return bytes;
}

/// Check the sidecar, length and (when requested) actual local file CRC.
pub fn state(c: Cache, file: File, rel: []const u8, verify_bytes: bool) !State {
    const path = try c.key(file, rel, false);
    defer c.allocator.free(path);
    const local = c.dir.openFile(c.io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return .missing,
        else => return err,
    };
    defer local.close(c.io);
    if (try local.length(c.io) != file.size) return .stale;
    const side = try c.key(file, rel, true);
    defer c.allocator.free(side);
    const record = c.dir.openFile(c.io, side, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return .stale,
        else => return err,
    };
    defer record.close(c.io);
    var meta: [13]u8 = undefined;
    const n = try record.readPositionalAll(c.io, &meta, 0);
    if (!std.mem.eql(u8, meta[0..n], &metadata(file))) return .stale;
    if (verify_bytes) {
        const buf = try c.allocator.alloc(u8, 1024 * 1024);
        defer c.allocator.free(buf);
        var crc = disk.Crc.init();
        var off: usize = 0;
        while (off < file.size) {
            const len = @min(buf.len, file.size - off);
            if (try local.readPositionalAll(c.io, buf[0..len], off) != len) return .stale;
            crc.update(buf[0..len]);
            off += len;
        }
        if (crc.final() != file.crc32c) return .stale;
    }
    return .cached;
}

/// Return a verified relative cache path, owned by the caller. Missing or
/// damaged data is streamed from a pinned file and atomically replaced.
pub fn ensure(c: Cache, file: File, rel: []const u8) ![]u8 {
    const path = try c.key(file, rel, false);
    errdefer c.allocator.free(path);
    if (try c.state(file, rel, true) == .cached) return path;

    const opts: Io.Dir.CreateFileAtomicOptions = .{ .replace = true, .make_path = true };
    var tmp = try c.dir.createFileAtomic(c.io, path, opts);
    defer tmp.deinit(c.io);
    const buf = try c.allocator.alloc(u8, 1024 * 1024);
    defer c.allocator.free(buf);
    var crc = disk.Crc.init();
    var off: usize = 0;
    while (off < file.size) {
        const n = try file.readAt(buf, off);
        if (n == 0) return error.UnexpectedEof;
        crc.update(buf[0..n]);
        try tmp.file.writePositionalAll(c.io, buf[0..n], off);
        off += n;
    }
    if (crc.final() != file.crc32c) return error.ChecksumMismatch;
    try tmp.file.sync(c.io);
    try tmp.replace(c.io);

    const side = try c.key(file, rel, true);
    defer c.allocator.free(side);
    var record = try c.dir.createFileAtomic(c.io, side, opts);
    defer record.deinit(c.io);
    try record.file.writePositionalAll(c.io, &metadata(file), 0);
    try record.file.sync(c.io);
    try record.replace(c.io);
    return path;
}

/// List generation directories eligible for pruning for this UUID and pack.
/// Free the result with the cache allocator. No files are removed.
pub fn listStale(c: Cache, uuid: disk.Uuid, current: disk.PackRef) ![]u64 {
    const path = try std.fmt.allocPrint(c.allocator, "{s}/{d}", .{ std.fmt.bytesToHex(uuid, .lower), current.id });
    defer c.allocator.free(path);
    const dir = c.dir.openDir(c.io, path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => return err,
    };
    defer dir.close(c.io);
    var it = dir.iterate();
    var list: std.ArrayList(u64) = .empty;
    errdefer list.deinit(c.allocator);
    while (try it.next(c.io)) |e| {
        if (e.kind != .directory) continue;
        const gen = std.fmt.parseInt(u64, e.name, 10) catch continue;
        if (gen != current.generation) try list.append(c.allocator, gen);
    }
    return list.toOwnedSlice(c.allocator);
}

test "cache checks generation and CRC, avoids duplicate fetches and lists old generations" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const c: Cache = .{ .dir = tmp.dir, .io = t.io, .allocator = t.allocator };
    var d = try @import("blockdev_file.zig").create(t.io, tmp.dir, "ns", 4096, 4096);
    defer d.close();
    const bytes: disk.Page = @splat(18);
    try d.dev().writeAt(&bytes, 0);
    const rel = "nested/index";
    var f: File = .{ .dev = d.dev(), .uuid = @splat(1), .ref = .{ .id = 2, .generation = 3 }, .offset = 0, .size = 777, .crc32c = disk.Crc.hash(bytes[0..777]) };
    try t.expectError(error.InvalidPath, c.ensure(f, "../x"));
    try t.expectEqual(.missing, try c.state(f, rel, true));
    d.fault = .{ .op = .read, .corrupt = true };
    try t.expectError(error.ChecksumMismatch, c.ensure(f, rel));
    try t.expectEqual(.missing, try c.state(f, rel, true));
    const path = try c.ensure(f, rel);
    defer t.allocator.free(path);
    try t.expectEqualStrings("01010101010101010101010101010101/2/3/nested/index", path);
    d.fault = .{ .op = .read };
    const hit = try c.ensure(f, rel);
    defer t.allocator.free(hit);
    try t.expect(d.fault != null);
    d.fault = null;
    const side = try c.key(f, rel, true);
    defer t.allocator.free(side);
    var wrong = metadata(f);
    wrong[0] += 1;
    try tmp.dir.writeFile(t.io, .{ .sub_path = side, .data = &wrong });
    try t.expectEqual(.stale, try c.state(f, rel, false));
    try tmp.dir.writeFile(t.io, .{ .sub_path = side, .data = &metadata(f) });
    var damaged: [777]u8 = @splat(0);
    try tmp.dir.writeFile(t.io, .{ .sub_path = path, .data = &damaged });
    try t.expectEqual(.stale, try c.state(f, rel, true));
    const repaired = try c.ensure(f, rel);
    defer t.allocator.free(repaired);
    try t.expectEqualSlices(u8, bytes[0..777], try c.dir.readFile(t.io, path, &damaged));
    f.ref.generation += 1;
    const updated = try c.ensure(f, rel);
    defer t.allocator.free(updated);
    const stale = try c.listStale(f.uuid, f.ref);
    defer t.allocator.free(stale);
    try t.expectEqualSlices(u64, &.{3}, stale);
}
