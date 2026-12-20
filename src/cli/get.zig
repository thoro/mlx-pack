//! Copy one pinned snapshot into ordinary files. Only the operator's root
//! may follow symlinks. All pack components are relative to open directories.
const std = @import("std");
const pack = @import("pack");
const lib = pack.lib;
const File = lib.Library.File;
const Io = std.Io;
const Dir = Io.Dir;
const cli = @import("main.zig");
const Str = []const u8;

const Location = struct {
    dir: Dir,
    missing: bool = false,

    // For a new destination, budget against the closest existing ancestor.
    fn root(io: Io, path: Str) !Location {
        if (path.len == 0) return error.InvalidPath;
        var at = path;
        while (true) {
            const dir = Dir.cwd().openDir(io, at, .{ .iterate = true }) catch |err| {
                if (err != error.FileNotFound or cli.eq(at, ".")) return err;
                at = std.fs.path.dirname(at) orelse ".";
                continue;
            };
            return .{ .dir = dir, .missing = at.len != path.len };
        }
    }

    fn closeChild(loc: Location, io: Io, base: Location) void {
        if (loc.dir.handle != base.dir.handle) loc.dir.close(io);
    }

    // Open only one component per call. O_NOFOLLOW applies to the last
    // component of an openat, even if an earlier check saw a real directory.
    fn parent(base: Location, io: Io, path: Str, create: bool) !Location {
        var loc = base;
        errdefer loc.closeChild(io, base);
        if (loc.missing) return loc;
        var parts = std.mem.splitScalar(u8, path, '/');
        while (parts.next()) |part| {
            if (parts.peek() == null) break;
            const opts: Dir.OpenOptions = .{ .iterate = true, .follow_symlinks = false };
            const next = loc.dir.openDir(io, part, opts) catch |err| blk: {
                if (err != error.FileNotFound) return err;
                if (!create) return .{ .dir = loc.dir, .missing = true };
                loc.dir.createDir(io, part, .default_dir) catch |e| if (e != error.PathAlreadyExists) return e;
                break :blk try loc.dir.openDir(io, part, opts);
            };
            loc.closeChild(io, base);
            loc.dir = next;
        }
        return loc;
    }
};

const Item = struct {
    path: Str,
    file: File,
    skip: bool = false,
    replace: ?Io.File.INode = null,

    fn inspect(item: *Item, io: Io, dir: Dir, force: bool, buf: []u8) !void {
        const name = std.fs.path.basename(item.path);
        const info = dir.statFile(io, name, .{ .follow_symlinks = false }) catch |err| {
            if (err == error.FileNotFound) return;
            return err;
        };
        if (info.kind != .file) return error.NotRegularFile;
        if (info.size == item.file.size) {
            const local = try dir.openFile(io, name, .{ .follow_symlinks = false });
            defer local.close(io);
            if (try item.file.matchesChecksum(io, local, buf)) {
                item.skip = true;
                return;
            }
        }
        if (!force) {
            std.debug.print("Local file differs, use --force to replace it\n", .{});
            return error.FileDiffers;
        }
        item.replace = info.inode;
    }

    fn copy(item: Item, s: *pack.Session, root: Location, buf: []u8) !void {
        const io = s.io;
        const dest = try root.parent(io, item.path, true);
        defer dest.closeChild(io, root);
        const name = std.fs.path.basename(item.path);
        // Request a named sibling so both publication paths use rename.
        var tmp = try dest.dir.createFileAtomic(io, name, .{ .replace = true });
        defer tmp.deinit(io);
        try item.file.copyTo(io, tmp.file, buf);
        if (!s.live()) return error.PinExpired;
        if (item.replace) |inode| {
            const info = try dest.dir.statFile(io, name, .{ .follow_symlinks = false });
            if (info.kind != .file or info.inode != inode) return error.DestinationChanged;
            try tmp.replace(io);
        } else try tmp.link(io);
        while (std.c.fsync(dest.dir.handle) != 0) {
            if (std.c.errno(-1) != .INTR) return error.DirectorySyncFailed;
        }
    }
};

fn preflight(ctx: cli.Context, root: Location, items: []Item, force: bool, buf: []u8) !u64 {
    var required = std.AutoHashMap(u64, u64).init(ctx.a);
    var total: u64 = 0;
    for (items) |*item| {
        errdefer std.debug.print("Checking {f}\n", .{std.zig.fmtString(item.path)});
        const dest = try root.parent(ctx.io, item.path, false);
        defer dest.closeChild(ctx.io, root);
        if (!dest.missing) try item.inspect(ctx.io, dest.dir, force, buf);
        if (item.skip) continue;
        const fs = try lib.placement.space(dest.dir);
        const entry = try required.getOrPut(fs.id);
        if (!entry.found_existing) entry.value_ptr.* = 1 << 20;
        const blocks = try std.math.divCeil(u64, item.file.size, fs.block_size);
        entry.value_ptr.* +|= blocks *| fs.block_size;
        if (entry.value_ptr.* > fs.available) {
            std.debug.print("Insufficient space on destination filesystem, need at least {d} bytes including margin, {d} available\n", .{ entry.value_ptr.*, fs.available });
            return error.NoSpaceLeft;
        }
        total += item.file.size;
    }
    return total;
}

const Row = struct {
    path: Str,
    size_bytes: u64,
    crc32c: Str,
    action: enum { copied, skipped },
};

/// Resolve the entire selection and check capacity before creating any paths.
pub fn get(ctx: cli.Context, s: *pack.Session, target: Str, name: Str, path: Str, files: []const Str, force: bool) !void {
    const p = @import("views.zig").visible(&s.library, name) orelse return error.PackNotFound;
    // The table already passed the upload validator. Check local limits
    // for the whole pack before accepting even a subset.
    var wanted = std.StringHashMap(void).init(ctx.a);
    for (files) |f| try wanted.put(f, {});
    var items: std.ArrayList(Item) = .empty;
    for (p.files) |f| {
        if (!lib.disk.validLocalPath(f.path)) return error.NameTooLong;
        if (files.len == 0 or wanted.remove(f.path))
            try items.append(ctx.a, .{ .path = f.path, .file = s.library.fileHandle(p.ref, f) });
    }
    if (wanted.count() != 0) {
        var it = wanted.keyIterator();
        std.debug.print("Unknown pack file {f}\n", .{std.zig.fmtString(it.next().?.*)});
        return error.FileNotFound;
    }

    try s.start(null);
    try s.pin(p.ref);
    defer s.unpin(p.ref);
    const start = Io.Timestamp.now(ctx.io, .awake);
    const buf = try ctx.a.alloc(u8, File.buffer_size);
    var root = try Location.root(ctx.io, path);
    defer root.dir.close(ctx.io);
    const bytes = try preflight(ctx, root, items.items, force, buf);
    if (!s.live()) return error.PinExpired;
    if (root.missing) {
        const dir = try Dir.cwd().createDirPathOpen(ctx.io, path, .{ .open_options = .{ .iterate = true } });
        root.dir.close(ctx.io);
        root = .{ .dir = dir };
    }

    const rows = try ctx.a.alloc(Row, items.items.len);
    var skipped: usize = 0;
    for (items.items, rows) |item, *row| {
        if (!s.live()) return error.PinExpired;
        if (item.skip) {
            skipped += 1;
        } else {
            errdefer std.debug.print("Copying {f}\n", .{std.zig.fmtString(item.path)});
            try item.copy(s, root, buf);
        }
        row.* = .{
            .path = item.path,
            .size_bytes = item.file.size,
            .crc32c = try std.fmt.allocPrint(ctx.a, "{x:0>8}", .{item.file.crc32c}),
            .action = if (item.skip) .skipped else .copied,
        };
        if (!ctx.json) std.debug.print("{s} {f}\n", .{ @tagName(row.action), std.zig.fmtString(item.path) });
    }
    const speed = cli.rate(bytes, start.durationTo(.now(ctx.io, .awake)).nanoseconds);
    if (ctx.json) return ctx.document(.{
        .target = target,
        .name = name,
        .generation = p.ref.generation,
        .files = rows,
        .bytes_copied = bytes,
        .mib_per_s = speed,
    });
    var table: @import("table.zig").Table(&.{ "TARGET", "NAME", "GEN", "COPIED", "SKIPPED", "BYTES", "MiB/s" }) = .{ .a = ctx.a };
    try table.add(.{ target, name, p.ref.generation, rows.len - skipped, skipped, bytes, speed });
    try table.print(ctx.out);
}
