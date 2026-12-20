//! Build a complete tree off to the side. Only a successful sync becomes visible.
const std = @import("std");
const pack = @import("pack");
const platform = @import("platform");
const lib = pack.lib;
const Dir = std.Io.Dir;
const Allocator = std.mem.Allocator;

const Tree = struct {
    io: std.Io,
    dir: Dir,
    config: *const lib.Config.Data,
    arena: Allocator,
    entries: std.ArrayList(pack.Entry) = .empty,

    fn materialize(tree: *Tree, s: *pack.Session, target: []const u8, p: lib.disk.Pack) !void {
        const a = tree.arena;
        const io = tree.io;
        const prefix = try std.fs.path.join(a, &.{ target, p.name });
        const dir = try tree.dir.createDirPathOpen(io, prefix, .{});
        defer dir.close(io);
        const rules = tree.config.packs.map.get(p.name);
        const configured = rules != null and std.mem.eql(u8, target, rules.?.target);
        var cache: ?lib.Cache = null;
        defer if (cache) |c| c.dir.close(io);
        var pinned = false;
        defer if (pinned) s.unpin(p.ref);

        for (p.files) |f| {
            const path = try a.dupeSentinel(u8, f.path, 0);
            if (std.fs.path.dirname(path)) |parent| try dir.createDirPath(io, parent);
            if (configured and (try tree.config.decide(p.name, path, f.length)).resolved == .local) {
                if (!pinned) {
                    try s.pin(p.ref);
                    pinned = true;
                }
                if (cache == null) {
                    const base = try Dir.cwd().createDirPathOpen(io, rules.?.cache_dir, .{});
                    cache = .{ .dir = base, .io = io, .allocator = std.heap.c_allocator };
                }
                const c = cache.?;
                const file = try s.library.openFile(p.name, path);
                if (!s.live()) return error.PinExpired;
                const src = try c.ensure(file, path);
                defer c.allocator.free(src);
                if (!s.live()) return error.PinExpired;
                c.dir.hardLink(src, dir, path, io, .{}) catch |err| switch (err) {
                    error.CrossDevice, error.OperationUnsupported => try c.dir.copyFile(src, dir, path, io, .{}),
                    else => return err,
                };
            } else {
                const stub = try dir.createFile(io, path, .{ .exclusive = true, .permissions = .fromMode(platform.marker_mode) });
                defer stub.close(io);
                try platform.mark(stub, io, f.length);
                const info = try platform.placeholder(dir, path);
                if (info.size != f.length) return error.InvalidPlaceholder;
                try tree.entries.append(a, .{
                    .key = info.key,
                    .target = target,
                    .pack = try a.dupe(u8, p.name),
                    .path = path,
                    .uuid = s.library.header.uuid,
                    .ref = p.ref,
                });
            }
        }
    }

    fn fill(tree: *Tree) !void {
        const host = (tree.config.host orelse return error.MissingHost).identity(true);
        var it = tree.config.targets.map.iterator();
        while (it.next()) |kv| {
            var s: pack.Session = undefined;
            try s.open(tree.io, kv.value_ptr.*, host);
            defer s.deinit();
            try s.start(null);
            try tree.dir.createDir(tree.io, kv.key_ptr.*, .default_dir);
            for (try s.library.listPacks(tree.arena)) |p| try tree.materialize(&s, kv.key_ptr.*, p);
        }
        const index: pack.Index = .{ .version = 1, .entries = tree.entries.items };
        const bytes = try std.json.Stringify.valueAlloc(tree.arena, index, .{});
        const file = try tree.dir.createFile(tree.io, pack.index_name, .{ .exclusive = true });
        defer file.close(tree.io);
        var checksum: [4]u8 = undefined;
        std.mem.writeInt(u32, &checksum, lib.disk.Crc.hash(bytes), .little);
        try file.writePositionalAll(tree.io, &checksum, 0);
        try file.writePositionalAll(tree.io, bytes, 4);
        try file.sync(tree.io);
    }
};

// A reader holds a shared lock on its index for the process lifetime.
// Garbage collect only directories left by an earlier tree exchange.
fn prune(io: std.Io, retired: Dir) !void {
    var it = retired.iterate();
    while (try it.next(io)) |item| {
        if (item.kind != .directory or !std.mem.startsWith(u8, item.name, "tree-")) continue;
        const dir = try retired.openDir(io, item.name, .{ .follow_symlinks = false });
        defer dir.close(io);
        const index = dir.openFile(io, pack.index_name, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        defer index.close(io);
        if (try index.tryLock(io, .exclusive)) try retired.deleteTree(io, item.name);
    }
}

/// Publish the configured libraries under tree_root.
pub fn sync(io: std.Io, a: Allocator, data: *const lib.Config.Data) !void {
    const root = data.tree_root orelse return error.MissingTreeRoot;
    if (data.targets.map.count() == 0) return error.NoTargets;
    const name = try a.dupeSentinel(u8, std.fs.path.basename(root), 0);
    const parent = try Dir.cwd().createDirPathOpen(io, std.fs.path.dirname(root).?, .{});
    defer parent.close(io);
    const state = try std.fmt.allocPrint(a, ".{s}.mlx-pack", .{name});
    const retired = try parent.createDirPathOpen(io, state, .{ .open_options = .{ .iterate = true, .follow_symlinks = false } });
    defer retired.close(io);
    const lock = try retired.createFile(io, "sync.lock", .{ .truncate = false });
    defer lock.close(io);
    if (!try lock.tryLock(io, .exclusive)) return error.SyncInProgress;
    parent.createDir(io, name, .default_dir) catch |err| if (err != error.PathAlreadyExists) return err;
    const active = try parent.openDir(io, name, .{ .iterate = true, .follow_symlinks = false });
    defer active.close(io);
    var it = active.iterate();
    const empty = try it.next(io) == null;
    if (!empty) {
        const marker = active.openFile(io, pack.index_name, .{ .follow_symlinks = false }) catch return error.UnmanagedDirectory;
        marker.close(io);
    }

    var nonce: u64 = undefined;
    io.random(std.mem.asBytes(&nonce));
    const stage = try std.fmt.allocPrintSentinel(a, "tree-{x}", .{nonce}, 0);
    try retired.createDir(io, stage, .default_dir);
    {
        errdefer retired.deleteTree(io, stage) catch {};
        const dir = try retired.openDir(io, stage, .{});
        defer dir.close(io);
        var tree: Tree = .{ .io = io, .dir = dir, .arena = a, .config = data };
        try tree.fill();
        try platform.exchange(parent, name, retired, stage);
    }
    if (empty) try retired.deleteDir(io, stage);
    try prune(io, retired);
}
