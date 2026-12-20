//! A snapshot of a pack library. Serialize changes to one Library and one
//! host slot. Borrowed metadata expires on refresh or successful publication.
//! File handles are independent and thread-safe while their versions are pinned.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
pub const block = @import("blockdev.zig");
pub const bind = @import("bind.zig").bind;
pub const disk = @import("format.zig");
pub const lease = @import("lease.zig");
pub const File = @import("file.zig");
const Library = @This();
const BlockDev = block.BlockDev;
const Lease = lease.Lease;
const Transfer = @import("transfer.zig");

allocator: Allocator,
arena: std.heap.ArenaAllocator,
dev: BlockDev,
header: disk.Header,
table: disk.Table,

pub const FormatOptions = struct {
    table_bytes: u32 = disk.default_table_bytes,
    uuid: ?disk.Uuid = null,
};

pub const Writer = struct {
    host: lease.Host,
    clock: lease.Clock,
    /// Upload only if no sealed version has this name under the lease.
    create_only: bool = false,
    progress: ?Progress = null,
    // Called for each obsolete version with the first protecting slot, if any.
    // Borrowed values expire on return. Publication can still fail afterwards.
    collection: ?struct {
        ctx: *anyopaque,
        visit: *const fn (*anyopaque, disk.Pack, ?*const lease.Slot) anyerror!void,
    } = null,
};

pub const Progress = Transfer.Progress;

pub const Source = @import("source.zig");
const Sha256 = @import("sha256.zig");

pub const Collection = struct {
    versions: usize = 0,
    file_bytes: u64 = 0,
    orphan_bytes: u64 = 0,
    pinned_versions: usize = 0,
};

/// Destructively initialize an exclusively owned namespace.
pub fn format(io: Io, dev: BlockDev, opts: FormatOptions) !void {
    var uuid: disk.Uuid = undefined;
    if (opts.uuid) |id| {
        uuid = id;
    } else {
        io.random(&uuid);
        uuid[6] = uuid[6] & 15 | 64;
        uuid[8] = uuid[8] & 63 | 128;
    }
    var h: disk.Header = .{
        .uuid = uuid,
        .generation = 0,
        .active = 1,
        .table_bytes = opts.table_bytes,
        .lba_bytes = dev.lba_bytes,
    };
    try h.validate(dev);
    // New libraries need at least one full file allocation after both tables.
    if (dev.capacity_bytes - h.dataOffset() < disk.alignment) return error.InvalidGeometry;
    const zero: disk.Page = @splat(0);
    for (0..3 + disk.host_count) |i| try dev.writeAt(&zero, i * disk.page);
    try dev.flush();
    const empty: disk.Table = .{ .high_water = h.dataOffset() };
    var buf: disk.Page = undefined;
    try writeSnapshot(dev, &h, &empty, &buf, null);
    h.active = 0;
    h.generation = 1;
    try writeSnapshot(dev, &h, &empty, &buf, null);
}

fn writeSnapshot(dev: BlockDev, h: *disk.Header, table: *const disk.Table, buf: []u8, guard: ?*Lease) !void {
    h.used = try table.encodedSize(h.table_bytes);
    @memset(buf, 0);
    try table.encode(buf[0..h.used]);
    h.table_crc = disk.Crc.hash(buf[0..h.used]);
    // The send deadline covers an entire writeAt. Recheck the lease for
    // each default-sized chunk, then flush the complete inactive table once.
    var chunks = std.mem.window(u8, buf, disk.default_table_bytes, disk.default_table_bytes);
    var pos = h.tableOffset();
    while (chunks.next()) |chunk| {
        if (guard) |l| try l.write(chunk, pos) else try dev.writeAt(chunk, pos);
        pos += chunk.len;
    }
    try dev.flush();
    const off = @as(u64, h.active) * disk.page;
    if (guard) |l| try l.write(&h.encode(), off) else try dev.writeAt(&h.encode(), off);
    try dev.flush();
}

fn headers(dev: BlockDev) ![2]?disk.Header {
    var pages: [2]disk.Page = undefined;
    try dev.readAt(std.mem.asBytes(&pages), 0);
    var result: [2]?disk.Header = .{ null, null };
    for (&pages, 0..) |*buf, i| {
        const h = disk.Header.decode(buf, @intCast(i)) catch |err| switch (err) {
            error.BadHeader => continue,
            else => return err,
        };
        try h.validate(dev);
        result[i] = h;
    }
    if (result[0] == null or (result[1] != null and result[1].?.generation > result[0].?.generation))
        std.mem.swap(?disk.Header, &result[0], &result[1]);
    return result;
}

/// Load the newest intact header/table pair. Device errors propagate so a writer
/// cannot mistake a temporarily unreadable current table for an older library.
pub fn open(a: Allocator, dev: BlockDev) !Library {
    for (try headers(dev)) |candidate| {
        const h = candidate orelse continue;
        var arena = std.heap.ArenaAllocator.init(a);
        errdefer arena.deinit();
        const buf = try arena.allocator().alloc(u8, std.mem.alignForward(usize, h.used, disk.page));
        try dev.readAt(buf, h.tableOffset());
        if (disk.Crc.hash(buf[0..h.used]) != h.table_crc) {
            arena.deinit();
            continue;
        }
        const table = try disk.Table.decode(arena.allocator(), buf[0..h.used], h, dev.capacity_bytes);
        return .{ .allocator = a, .arena = arena, .dev = dev, .header = h, .table = table };
    }
    return error.NoValidSuperblock;
}

/// Free this snapshot. The caller retains the device.
pub fn deinit(self: *Library) void {
    self.arena.deinit();
    self.* = undefined;
}

fn latest(self: *const Library) !Library {
    var fresh = try open(self.allocator, self.dev);
    errdefer fresh.deinit();
    if (!std.mem.eql(u8, &self.header.uuid, &fresh.header.uuid) or fresh.header.generation < self.header.generation)
        return error.LibraryChanged;
    return fresh;
}

// A path migration must not cause even a host slot write on a different
// library. Writers still reload the full table after winning the lease.
fn checkNamespace(self: *const Library) !u64 {
    const h = (try headers(self.dev))[0] orelse return error.NoValidSuperblock;
    if (!std.mem.eql(u8, &h.uuid, &self.header.uuid) or h.generation < self.header.generation)
        return error.LibraryChanged;
    return h.generation;
}

fn acquire(self: *const Library, writer: Writer) !Lease {
    _ = try self.checkNamespace();
    return Lease.acquire(self.allocator, self.dev, writer.host, writer.clock);
}

/// Reload after a migration or after other hosts have published.
pub fn refresh(self: *Library) !void {
    const fresh = try self.latest();
    self.deinit();
    self.* = fresh;
}

/// Return current sealed versions. Free the outer slice with a, contents are borrowed.
pub fn listPacks(self: *const Library, a: Allocator) ![]const disk.Pack {
    var visible: std.ArrayList(disk.Pack) = .empty;
    errdefer visible.deinit(a);
    for (self.table.packs.items) |p| if (p.state == .sealed) try visible.append(a, p);
    return visible.toOwnedSlice(a);
}

fn lookup(self: *const Library, name: []const u8) !*disk.Pack {
    for (self.table.packs.items) |*p| {
        if (p.state == .sealed and std.mem.eql(u8, p.name, name)) return p;
    }
    return error.PackNotFound;
}

/// Borrow the file records for the visible version of a pack.
pub fn listFiles(self: *const Library, name: []const u8) ![]const disk.File {
    return (try self.lookup(name)).files;
}

/// Look up the metadata for a single relative path.
pub fn stat(self: *const Library, name: []const u8, path: []const u8) !disk.File {
    for (try self.listFiles(name)) |f| if (std.mem.eql(u8, f.path, path)) return f;
    return error.FileNotFound;
}

/// Obtain a value handle. Pin its ref with heartbeat before doing remote reads.
pub fn openFile(self: *const Library, name: []const u8, path: []const u8) !File {
    return self.fileHandle((try self.lookup(name)).ref, try self.stat(name, path));
}

/// Make a handle from a record and its enclosing version in this snapshot.
pub fn fileHandle(self: *const Library, ref: disk.PackRef, f: disk.File) File {
    return .{ .dev = self.dev, .uuid = self.header.uuid, .ref = ref, .size = f.length, .offset = f.offset, .crc32c = f.crc32c };
}

/// Check a handle against a freshly opened namespace before resuming I/O there.
pub fn revalidate(self: *const Library, file: File) !void {
    if (std.mem.eql(u8, &self.header.uuid, &file.uuid)) {
        for (self.table.packs.items) |p| if (p.ref.eql(file.ref)) {
            for (p.files) |f| if (f.offset == file.offset and f.length == file.size and f.crc32c == file.crc32c) return;
        };
    }
    return error.PackChanged;
}

/// Update only this host's slot. Newly acquired pins must still be visible
/// after registration. Existing live pins may outlast replacement or removal.
pub fn heartbeat(self: *const Library, host: lease.Host, refs: []const disk.PackRef, clock: lease.Clock) !void {
    try self.updatePins(host, refs, clock, null);
}

/// Re-register the full set provisionally, even across a live lease. Confirm
/// only versions matching this snapshot and report one result per input ref.
/// The original snapshot stays valid. All I/O uses the supplied candidate.
pub fn reassert(self: *const Library, dev: BlockDev, host: lease.Host, refs: []const disk.PackRef, clock: lease.Clock, intact: []bool) !void {
    std.debug.assert(intact.len == refs.len);
    var view = self.*;
    view.dev = dev;
    try view.updatePins(host, refs, clock, intact);
}

fn version(self: *const Library, ref: disk.PackRef) ?disk.Pack {
    for (self.table.packs.items) |p| if (p.ref.eql(ref)) return p;
    return null;
}

fn unchanged(self: *const Library, pack: disk.Pack) bool {
    const expected = self.version(pack.ref) orelse return false;
    if (!std.mem.eql(u8, pack.name, expected.name) or pack.files.len != expected.files.len) return false;
    for (pack.files, expected.files) |f, e| {
        if (!std.mem.eql(u8, f.path, e.path) or f.offset != e.offset or
            f.length != e.length or f.crc32c != e.crc32c) return false;
    }
    return true;
}

fn updatePins(self: *const Library, host: lease.Host, refs: []const disk.PackRef, clock: lease.Clock, intact: ?[]bool) !void {
    const generation = try self.checkNamespace();
    const old = try lease.readSlot(self.dev, host.slot);
    const now = clock.now();
    var continuous = intact == null;
    for (refs) |ref| if (!old.confirmed or !old.protects(ref, now)) {
        continuous = false;
        break;
    };
    try lease.writePins(self.dev, host, refs, now, continuous);
    if (continuous) return;

    // GC sees provisional pins. A failed validation (even if the cleanup
    // write fails) cannot establish a pin that the next call may trust.
    errdefer lease.writePins(self.dev, host, if (old.confirmed and old.live(now)) old.pins() else &.{}, now, true) catch {};
    var fresh = try self.latest();
    defer fresh.deinit();
    // Never use an older A/B fallback to resurrect a possibly collected pack.
    if (fresh.header.generation < generation) return error.LibraryChanged;
    var keep: [lease.max_pins]disk.PackRef = undefined;
    var count: usize = 0;
    for (refs, 0..) |ref, i| {
        const protected = old.confirmed and old.protects(ref, now);
        const pack = fresh.version(ref);
        // A collector may already have scanned an expired slot. Only a
        // continuously protected pin can survive a tombstone or replacement.
        const visible = pack != null and (protected or pack.?.state == .sealed);
        if (intact) |results| {
            results[i] = visible and self.unchanged(pack.?);
            if (!results[i]) continue;
        } else if (!visible) return error.PackChanged;
        keep[count] = ref;
        count += 1;
    }
    const end = clock.now();
    if (end -| now > 3 * @as(u64, host.heartbeat_ms)) return error.PinExpired;
    try lease.writePins(self.dev, host, keep[0..count], end, true);
}

fn nextGeneration(self: *const Library) !u64 {
    return std.math.add(u64, self.header.generation, 1) catch error.GenerationOverflow;
}

fn publish(self: *Library, work: *Library, guard: *Lease) !void {
    work.header.active ^= 1;
    work.header.generation = try work.nextGeneration();
    const size = try work.table.encodedSize(work.header.table_bytes);
    const buf = try self.allocator.alloc(u8, std.mem.alignForward(usize, size, disk.page));
    defer self.allocator.free(buf);
    try writeSnapshot(self.dev, &work.header, &work.table, buf, guard);
    std.mem.swap(Library, self, work);
}

// Free extents and high water are committed only by the A/B swap. A single
// durable reservation, keyed to its base generation, accounts for unpublished
// allocations. Aborting it restores the entire prior allocation map atomically.
// A later writer may also roll it back implicitly by replacing the reservation.
fn reserve(self: *const Library, bytes: u64, guard: *Lease) !void {
    var buf: disk.Page = @splat(0);
    if (bytes != 0) {
        @memcpy(buf[0..16], &self.header.uuid);
        std.mem.writeInt(u64, buf[16..24], self.header.generation, .little);
        std.mem.writeInt(u64, buf[24..32], bytes, .little);
        std.mem.writeInt(u32, buf[32..36], disk.Crc.hash(buf[0..32]), .little);
    }
    try guard.write(&buf, disk.journal_offset);
    try self.dev.flush();
}

fn pending(self: *const Library) !u64 {
    var buf: disk.Page = undefined;
    try self.dev.readAt(&buf, disk.journal_offset);
    if (!std.mem.eql(u8, buf[0..16], &self.header.uuid) or
        std.mem.readInt(u64, buf[16..24], .little) != self.header.generation or
        std.mem.readInt(u32, buf[32..36], .little) != disk.Crc.hash(buf[0..32])) return 0;
    return std.mem.readInt(u64, buf[24..32], .little);
}

/// Free space in this snapshot, excluding reservations until collection or the
/// next writer rolls them back. Only whole file allocation units are usable.
pub fn availableBytes(self: *const Library) !u64 {
    var bytes = std.mem.alignBackward(u64, self.dev.capacity_bytes, disk.alignment) - self.table.high_water;
    for (self.table.free.items) |extent| bytes += extent.length;
    return bytes -| try self.pending();
}

fn stream(self: *Library, source: Source, f: *disk.File, buf: []u8, guard: *Lease, progress: ?Progress) !void {
    const reader = if (source.content == .local) try source.open() else null;
    defer if (reader) |r| r.close();
    var sha = Sha256.init();
    var transfer: Transfer = .{
        .dev = self.dev,
        .offset = f.offset,
        .length = f.length,
        .guard = guard,
        .progress = progress,
        .sha256 = if (source.expected_sha256 != null) &sha else null,
        .input = switch (source.content) {
            .bytes => |b| .{ .bytes = b },
            .local => .{ .local = reader.? },
        },
    };
    f.crc32c = try transfer.run(buf);
    if (reader) |r| try r.checkLength();
    if (source.expected_sha256) |want| {
        if (!std.mem.eql(u8, &want, &sha.final())) return error.Sha256Mismatch;
    }
}

fn verifyFiles(self: *const Library, files: []const disk.File, buf: []u8, guard: ?*Lease, progress: ?Progress) !void {
    for (files) |f| {
        var transfer: Transfer = .{
            .dev = self.dev,
            .offset = f.offset,
            .length = f.length,
            .guard = guard,
            .progress = progress,
        };
        if (try transfer.run(buf) != f.crc32c) return error.ChecksumMismatch;
    }
}

/// Read and checksum every byte of a pinned pack.
pub fn verify(self: *const Library, name: []const u8) !void {
    const buf = try self.allocator.alloc(u8, Transfer.buffer_size);
    defer self.allocator.free(buf);
    try self.verifyFiles(try self.listFiles(name), buf, null, null);
}

/// Stream one pack, verify it on the device, then publish. A sealed name
/// returns PackExists in create-only mode. Otherwise retain old blocks until gc.
pub fn upload(self: *Library, writer: Writer, name: []const u8, sources: []const Source) !disk.PackRef {
    if (!disk.validName(name)) return error.InvalidName;
    var guard = try self.acquire(writer);
    errdefer guard.release() catch {};
    try guard.start();
    var work = try self.latest();
    defer work.deinit();
    const a = work.arena.allocator();
    const generation = try work.nextGeneration();
    var id = generation;
    for (work.table.packs.items) |*p| {
        if (std.mem.eql(u8, p.name, name)) {
            id = p.ref.id;
            if (p.state == .sealed) {
                if (writer.create_only) return error.PackExists;
                p.state = .superseded;
            }
        }
    }
    const ref: disk.PackRef = .{ .id = id, .generation = generation };
    const files = try a.alloc(disk.File, sources.len);
    var paths = std.StringHashMap(void).init(self.allocator);
    defer paths.deinit();
    var bytes: u64 = 0;
    var payload: u64 = 0;
    for (sources, files) |s, *f| {
        if (!disk.validPath(s.path)) return error.InvalidPath;
        if ((try paths.getOrPut(s.path)).found_existing) return error.DuplicatePath;
        f.* = .{ .path = try a.dupe(u8, s.path), .offset = try work.table.allocate(s.size(), self.dev.capacity_bytes), .length = s.size(), .crc32c = 0 };
        bytes += try disk.padded(s.size());
        payload += s.size();
    }
    // Every intermediate directory must remain distinct from all file names.
    for (sources) |s| {
        for (s.path, 0..) |ch, i| {
            if (ch == '/' and paths.contains(s.path[0..i])) return error.ConflictingPath;
        }
    }
    try work.table.packs.append(a, .{
        .name = try a.dupe(u8, name),
        .ref = ref,
        .state = .sealed,
        .writer_id = writer.host.id,
        .created_ms = writer.clock.now(),
        .files = files,
    });
    _ = try work.table.encodedSize(work.header.table_bytes);
    const buf = try self.allocator.alignedAlloc(u8, Source.buffer_alignment, Transfer.buffer_size);
    defer self.allocator.free(buf);
    if (writer.progress) |p| try p.update(p.ctx, .begin, payload);
    try work.reserve(bytes, &guard);
    for (sources, files) |s, *f| try work.stream(s, f, buf, &guard, writer.progress);
    try self.dev.flush();
    try work.verifyFiles(files, buf, &guard, writer.progress);
    try self.publish(&work, &guard);
    try guard.release();
    return ref;
}

/// Recursively stream regular files from an iterable directory. Reject symlinks.
pub fn uploadDir(self: *Library, writer: Writer, name: []const u8, io: Io, dir: Io.Dir) !disk.PackRef {
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    return self.upload(writer, name, try Source.walk(arena.allocator(), io, dir));
}

/// Hide the current version without freeing any blocks.
pub fn rm(self: *Library, writer: Writer, name: []const u8) !void {
    var guard = try self.acquire(writer);
    errdefer guard.release() catch {};
    try guard.start();
    var work = try self.latest();
    defer work.deinit();
    (try work.lookup(name)).state = .tombstoned;
    try self.publish(&work, &guard);
    try guard.release();
}

/// Report or reclaim unpinned obsolete versions and aborted reservations.
/// A dry run neither acquires the lease nor writes to the namespace.
pub fn gc(self: *Library, writer: Writer, dry_run: bool) !Collection {
    var guard: ?Lease = if (dry_run) null else try self.acquire(writer);
    errdefer if (guard) |*l| l.release() catch {};
    if (guard) |*l| try l.start();
    var work = try self.latest();
    defer work.deinit();
    const now = writer.clock.now();
    const slots = try lease.readAll(self.allocator, self.dev);
    defer self.allocator.free(slots);
    var result: Collection = .{ .orphan_bytes = try work.pending() };
    if (dry_run) for (slots) |*s| {
        if (s.state == .held and s.expires > now) result.orphan_bytes = 0;
    };
    var keep: usize = 0;
    for (work.table.packs.items) |p| {
        var pin: ?*const lease.Slot = null;
        if (p.state != .sealed) {
            for (slots) |*s| if (s.protects(p.ref, now)) {
                pin = s;
                result.pinned_versions += 1;
                break;
            };
            if (writer.collection) |c| try c.visit(c.ctx, p, pin);
        }
        if (p.state == .sealed or pin != null) {
            work.table.packs.items[keep] = p;
            keep += 1;
            continue;
        }
        result.versions += 1;
        for (p.files) |f| {
            const n = try disk.padded(f.length);
            if (n == 0) continue;
            try work.table.free.append(work.arena.allocator(), .{ .offset = f.offset, .length = n });
            result.file_bytes += n;
        }
    }
    if (guard) |*l| {
        if (result.orphan_bytes > 0) try work.reserve(0, l);
        if (result.versions != 0) {
            work.table.packs.items.len = keep;
            work.table.coalesce();
            try self.publish(&work, l);
        }
        try l.release();
    }
    return result;
}
