//! Version 1. All integers are little endian. Two 4 KiB superblocks at
//! fixed addresses identify separate tables. Neither uses native Zig layout.
const std = @import("std");
const block = @import("blockdev.zig");
const Allocator = std.mem.Allocator;
const Reader = std.Io.Reader;
const Writer = std.Io.Writer;

pub const Crc = @import("crc32c.zig").Crc;
pub const page = 4096;
pub const Page = [page]u8;
pub const alignment = 16384;
pub const journal_offset = 2 * page;
pub const host_offset = 3 * page;
pub const host_count = 256;
const tables_start = host_offset + host_count * page;
pub const default_table_bytes = 16 * 1024 * 1024;
pub const Uuid = [16]u8;
pub const magic = "MLXPACK1";
pub const version = 1;

pub const Header = struct {
    uuid: Uuid,
    generation: u64,
    lba_bytes: u32,
    table_bytes: u32,
    used: u32 = 0,
    table_crc: u32 = 0,
    active: u1,

    /// Address of the table belonging to this copy.
    pub fn tableOffset(h: Header) u64 {
        return tables_start + @as(u64, h.active) * h.table_bytes;
    }

    /// First allocatable file offset, after both metadata regions.
    pub fn dataOffset(h: Header) u64 {
        return std.mem.alignForward(u64, tables_start + 2 * @as(u64, h.table_bytes), alignment);
    }

    /// Reject geometry that would require partial device blocks or overlap metadata.
    pub fn validate(h: Header, dev: block.BlockDev) !void {
        if (h.lba_bytes != dev.lba_bytes or !std.math.isPowerOfTwo(h.lba_bytes) or
            h.lba_bytes > page or h.table_bytes == 0 or h.table_bytes % page != 0 or
            h.used > h.table_bytes or h.dataOffset() > dev.capacity_bytes)
            return error.InvalidGeometry;
    }

    /// Encode a commit. The final byte changes on every reuse of the slot.
    pub fn encode(h: Header) Page {
        var buf: Page = @splat(0);
        var w = Writer.fixed(&buf);
        w.writeAll(magic) catch unreachable;
        w.writeInt(u32, version, .little) catch unreachable;
        w.writeAll(&h.uuid) catch unreachable;
        w.writeInt(u64, h.generation, .little) catch unreachable;
        w.writeInt(u32, h.lba_bytes, .little) catch unreachable;
        w.writeInt(u32, h.table_bytes, .little) catch unreachable;
        w.writeInt(u32, h.used, .little) catch unreachable;
        w.writeInt(u32, h.table_crc, .little) catch unreachable;
        w.writeInt(u64, h.tableOffset(), .little) catch unreachable;
        w.writeInt(u64, host_offset, .little) catch unreachable;
        w.writeInt(u64, h.dataOffset(), .little) catch unreachable;
        w.writeInt(u64, journal_offset, .little) catch unreachable;
        std.mem.writeInt(u32, buf[page - 5 ..][0..4], Crc.hash(buf[0 .. page - 5]), .little);
        buf[page - 1] = @truncate(h.generation / 2);
        return buf;
    }

    /// Validate one 4 KiB discovery probe or superblock, including region addresses.
    pub fn decode(buf: *const Page, slot: u1) !Header {
        if (!std.mem.eql(u8, buf[0..8], magic) or
            std.mem.readInt(u32, buf[page - 5 ..][0..4], .little) != Crc.hash(buf[0 .. page - 5]))
            return error.BadHeader;
        var r = Reader.fixed(buf[8..]);
        if (try r.takeInt(u32, .little) != version) return error.UnsupportedVersion;
        const h: Header = .{
            .uuid = (try r.takeArray(16)).*,
            .generation = try r.takeInt(u64, .little),
            .lba_bytes = try r.takeInt(u32, .little),
            .table_bytes = try r.takeInt(u32, .little),
            .used = try r.takeInt(u32, .little),
            .table_crc = try r.takeInt(u32, .little),
            .active = slot,
        };
        if (try r.takeInt(u64, .little) != h.tableOffset() or
            try r.takeInt(u64, .little) != host_offset or
            try r.takeInt(u64, .little) != h.dataOffset() or
            try r.takeInt(u64, .little) != journal_offset or
            buf[page - 1] != @as(u8, @truncate(h.generation / 2))) return error.BadHeader;
        return h;
    }
};

pub const PackRef = struct {
    id: u64,
    generation: u64,

    /// A host pin identifies one immutable version.
    pub fn eql(a: PackRef, b: PackRef) bool {
        return a.id == b.id and a.generation == b.generation;
    }
};

pub const File = struct {
    path: []const u8,
    offset: u64,
    length: u64,
    crc32c: u32,
};

pub const Pack = struct {
    name: []const u8,
    ref: PackRef,
    state: enum(u8) { sealed, tombstoned, superseded },
    created_ms: u64,
    writer_id: u64,
    files: []File,
};

pub const Extent = struct {
    offset: u64,
    length: u64,

    fn before(_: void, a: Extent, b: Extent) bool {
        return a.offset < b.offset;
    }
};

/// Size of the file allocation, including unused tail space.
pub fn padded(n: u64) !u64 {
    if (n > std.math.maxInt(u64) - (alignment - 1)) return error.OutOfRange;
    return std.mem.alignForward(u64, n, alignment);
}

fn checkPath(path: []const u8, max_path: usize, max_component: usize) bool {
    if (path.len == 0 or path.len > max_path or std.mem.findScalar(u8, path, 0) != null) return false;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |p| {
        if (p.len == 0 or p.len > max_component or std.mem.eql(u8, p, ".") or std.mem.eql(u8, p, "..")) return false;
    }
    return true;
}

/// Keep the on-disk u16 string limit for upload and existing snapshots.
pub fn validPath(path: []const u8) bool {
    return checkPath(path, 65535, 65535);
}

/// Apply the same rules with tighter byte limits for local extraction.
pub fn validLocalPath(path: []const u8) bool {
    return checkPath(path, 4095, 255);
}

/// A pack name occupies a single component in the virtual directory.
pub fn validName(name: []const u8) bool {
    return validPath(name) and std.mem.findScalar(u8, name, '/') == null;
}

fn writeString(w: *Writer, s: []const u8) !void {
    try w.writeInt(u16, @intCast(s.len), .little);
    try w.writeAll(s);
}

fn readString(r: *Reader) ![]const u8 {
    return r.take(try r.takeInt(u16, .little));
}

pub const Table = struct {
    high_water: u64,
    packs: std.ArrayList(Pack) = .empty,
    free: std.ArrayList(Extent) = .empty,

    /// Carve the first sufficiently large hole or extend the allocation frontier.
    pub fn allocate(t: *Table, size: u64, capacity: u64) !u64 {
        const n = try padded(size);
        if (n == 0) return t.high_water;
        for (t.free.items, 0..) |*e, i| {
            if (e.length < n) continue;
            const start = e.offset;
            e.offset += n;
            e.length -= n;
            if (e.length == 0) _ = t.free.orderedRemove(i);
            return start;
        }
        if (n > capacity - t.high_water) return error.NoSpaceLeft;
        const start = t.high_water;
        t.high_water += n;
        return start;
    }

    /// Reestablish first-fit order after collection and merge adjacent holes.
    pub fn coalesce(t: *Table) void {
        std.mem.sort(Extent, t.free.items, {}, Extent.before);
        var count: usize = 0;
        for (t.free.items) |e| {
            if (count != 0) {
                const prev = &t.free.items[count - 1];
                if (prev.offset + prev.length == e.offset) {
                    prev.length += e.length;
                    continue;
                }
            }
            t.free.items[count] = e;
            count += 1;
        }
        t.free.items.len = count;
    }

    /// Determine the precise required size before writing any file data.
    pub fn encodedSize(t: *const Table, limit: u32) !u32 {
        var n: u64 = 16 + 16 * t.free.items.len;
        for (t.packs.items) |p| {
            n += 39 + p.name.len;
            for (p.files) |f| n += 22 + f.path.len;
        }
        if (n > limit) return error.TableRegionFull;
        return @intCast(n);
    }

    /// Serialize only the used prefix. The caller zero-pads to a device block.
    pub fn encode(t: *const Table, buf: []u8) !void {
        var w = Writer.fixed(buf);
        try w.writeInt(u64, t.high_water, .little);
        try w.writeInt(u32, @intCast(t.packs.items.len), .little);
        try w.writeInt(u32, @intCast(t.free.items.len), .little);
        for (t.packs.items) |p| {
            try writeString(&w, p.name);
            try w.writeInt(u64, p.ref.id, .little);
            try w.writeInt(u64, p.ref.generation, .little);
            try w.writeByte(@backingInt(p.state));
            try w.writeInt(u64, p.created_ms, .little);
            try w.writeInt(u64, p.writer_id, .little);
            try w.writeInt(u32, @intCast(p.files.len), .little);
            for (p.files) |f| {
                try writeString(&w, f.path);
                try w.writeInt(u64, f.offset, .little);
                try w.writeInt(u64, f.length, .little);
                try w.writeInt(u32, f.crc32c, .little);
            }
        }
        for (t.free.items) |e| {
            try w.writeInt(u64, e.offset, .little);
            try w.writeInt(u64, e.length, .little);
        }
        std.debug.assert(w.end == buf.len);
    }

    /// Strings borrow the table buffer. Allocate the remaining metadata in an arena.
    pub fn decode(arena: Allocator, buf: []const u8, h: Header, capacity: u64) !Table {
        var r = Reader.fixed(buf);
        var t: Table = .{ .high_water = try r.takeInt(u64, .little) };
        if (t.high_water < h.dataOffset() or t.high_water > capacity or t.high_water % alignment != 0)
            return error.InvalidTable;
        const packs = try r.takeInt(u32, .little);
        const holes = try r.takeInt(u32, .little);
        var extents: std.ArrayList(Extent) = .empty;
        for (0..packs) |_| {
            const name = try readString(&r);
            if (!validName(name)) return error.InvalidTable;
            const ref: PackRef = .{ .id = try r.takeInt(u64, .little), .generation = try r.takeInt(u64, .little) };
            if (ref.id == 0 or ref.generation > h.generation) return error.InvalidTable;
            const state = std.enums.fromInt(@FieldType(Pack, "state"), try r.takeByte()) orelse return error.InvalidTable;
            const time = try r.takeInt(u64, .little);
            const writer = try r.takeInt(u64, .little);
            const count = try r.takeInt(u32, .little);
            if (count > r.bufferedLen() / 23) return error.InvalidTable;
            const files = try arena.alloc(File, count);
            for (files) |*f| {
                f.* = .{
                    .path = try readString(&r),
                    .offset = try r.takeInt(u64, .little),
                    .length = try r.takeInt(u64, .little),
                    .crc32c = try r.takeInt(u32, .little),
                };
                if (!validPath(f.path) or f.offset % alignment != 0 or f.offset < h.dataOffset() or
                    f.offset > t.high_water) return error.InvalidTable;
                if (f.length != 0) try extents.append(arena, .{ .offset = f.offset, .length = try padded(f.length) });
            }
            try t.packs.append(arena, .{ .name = name, .ref = ref, .state = state, .created_ms = time, .writer_id = writer, .files = files });
        }
        for (0..holes) |_| {
            const e: Extent = .{ .offset = try r.takeInt(u64, .little), .length = try r.takeInt(u64, .little) };
            if (e.length == 0 or e.length % alignment != 0) return error.InvalidTable;
            try t.free.append(arena, e);
            try extents.append(arena, e);
        }
        // Never allow a corrupt free list to direct writes into a sealed file.
        std.mem.sort(Extent, extents.items, {}, Extent.before);
        var cursor = h.dataOffset();
        for (extents.items) |e| {
            if (e.offset != cursor or e.length > t.high_water - cursor) return error.InvalidTable;
            cursor += e.length;
        }
        if (cursor != t.high_water or r.bufferedLen() != 0) return error.InvalidTable;
        return t;
    }
};

test "Castagnoli check vector and table bounds" {
    const t = std.testing;
    try t.expectEqual(@as(u32, 0xe3069283), Crc.hash("123456789"));
    var table: Table = .{ .high_water = alignment };
    try t.expectError(error.TableRegionFull, table.encodedSize(15));
    try t.expectError(error.NoSpaceLeft, table.allocate(1, alignment));
    try t.expectError(error.OutOfRange, padded(std.math.maxInt(u64)));
    var path: [4097]u8 = @splat('x');
    try t.expect(validLocalPath(path[0..255]));
    try t.expect(!validLocalPath(path[0..256]));
    for (0..2048) |i| path[2 * i + 1] = '/';
    try t.expect(validLocalPath(path[0..4095]));
    try t.expect(validPath(&path));
    try t.expect(!validLocalPath(&path));
    for ([_][]const u8{ "", "/abc", "../abc", "dir/../x", "a//b", "x/.", "a\x00b" }) |p| try t.expect(!validPath(p));
}
