//! A caller-owned config snapshot. Serialize reload and accesses to borrowed
//! data. Keep the last good configuration if parsing a replacement fails.
const std = @import("std");
const Io = std.Io;
const Config = @This();
const placement = @import("placement.zig");

pub const Path = struct { traddr: []const u8, trsvcid: u16 };
pub const Target = struct {
    transport: enum { tcp } = .tcp,
    subnqn: []const u8,
    nsid: u32 = 1,
    paths: []const Path,
};
pub const Pack = struct {
    target: []const u8,
    cache_dir: []const u8,
    placement: []const placement.Rule = &.{},
};
pub const Host = struct {
    slot: u8,
    name: []const u8,
    sync_slot: ?u8 = null,
    max_rate_mib_s: u32 = 0,

    /// Reserve a separate slot so sync never overwrites a running reader's pins.
    pub fn identity(h: Host, sync: bool) @import("lease.zig").Host {
        const slot = if (sync) h.sync_slot orelse (h.slot ^ 128) else h.slot;
        return .{ .slot = slot, .name = h.name, .id = std.hash.Wyhash.hash(slot, h.name) | 1 };
    }
};

pub const Data = struct {
    // Older library-only clients need neither field.
    host: ?Host = null,
    tree_root: ?[]const u8 = null,
    local_reserve_gib: u64 = 96,
    io_timeout_s: u32 = 30,
    targets: std.json.ArrayHashMap(Target),
    packs: std.json.ArrayHashMap(Pack),

    fn validate(data: *const Data) !void {
        const disk = @import("format.zig");
        if (data.io_timeout_s == 0) return error.InvalidTimeout;
        if (data.host) |h| {
            if (h.name.len == 0 or h.name.len > 127 or h.sync_slot == h.slot) return error.InvalidHost;
            for (h.name) |c| if (!std.ascii.isAlphanumeric(c) and c != '.' and c != '_' and c != '-') return error.InvalidHost;
        }
        if (data.tree_root) |root| {
            if (!std.mem.startsWith(u8, root, "/") or !disk.validPath(root[1..])) return error.InvalidTreeRoot;
        }
        for (data.targets.map.keys(), data.targets.map.values()) |name, target| {
            if (!disk.validName(name) or std.mem.eql(u8, name, ".mlx-pack-index")) return error.InvalidTarget;
            if (target.paths.len == 0 or target.subnqn.len == 0 or target.nsid == 0) return error.InvalidTarget;
            for (target.paths) |p| if (p.traddr.len == 0 or p.trsvcid == 0) return error.InvalidTarget;
        }
        for (data.packs.map.keys(), data.packs.map.values()) |name, p| {
            if (!disk.validName(name)) return error.InvalidPack;
            if (!data.targets.map.contains(p.target)) return error.UnknownTarget;
            if (p.cache_dir.len == 0 or std.mem.findScalar(u8, p.cache_dir, 0) != null) return error.InvalidCacheDir;
        }
    }

    /// Resolve a file using this configuration's cache directory and reserve.
    pub fn decide(data: *const Data, name: []const u8, path: []const u8, size: u64) !placement.Decision {
        const pack = data.packs.map.get(name) orelse return error.PackNotFound;
        return placement.resolve(pack.placement, path, size, pack.cache_dir, data.local_reserve_gib, placement.available);
    }
};

allocator: std.mem.Allocator,
io: Io,
dir: Io.Dir,
path: []const u8,
parsed: ?std.json.Parsed(Data) = null,
mtime: i96 = 0,
inode: Io.File.INode = 0,

/// Load an initial snapshot. The directory is borrowed, the path is copied.
pub fn open(a: std.mem.Allocator, io: Io, dir: Io.Dir, path: []const u8) !Config {
    var c: Config = .{ .allocator = a, .io = io, .dir = dir, .path = try a.dupe(u8, path) };
    errdefer c.deinit();
    _ = try c.reload();
    return c;
}

/// Release the parsed configuration and its source path.
pub fn deinit(c: *Config) void {
    if (c.parsed) |*p| p.deinit();
    c.allocator.free(c.path);
    c.* = undefined;
}

/// Return true on a successful change. Stat and read the same open inode
/// to handle atomic replacement even with a coarse filesystem clock.
pub fn reload(c: *Config) !bool {
    const file = try c.dir.openFile(c.io, c.path, .{});
    defer file.close(c.io);
    const info = try file.stat(c.io);
    if (c.parsed != null and c.mtime == info.mtime.nanoseconds and c.inode == info.inode) return false;
    const bytes = try c.allocator.alloc(u8, info.size);
    defer c.allocator.free(bytes);
    if (try file.readPositionalAll(c.io, bytes, 0) != bytes.len) return error.ConfigChanged;
    var parsed = try std.json.parseFromSlice(Data, c.allocator, bytes, .{ .allocate = .alloc_always });
    errdefer parsed.deinit();
    try parsed.value.validate();
    if (c.parsed) |*old| old.deinit();
    c.parsed = parsed;
    c.mtime = info.mtime.nanoseconds;
    c.inode = info.inode;
    return true;
}

/// Check for updates before returning a view valid until the next successful reload.
pub fn get(c: *Config) !*const Data {
    _ = try c.reload();
    return &c.parsed.?.value;
}

test "design JSON, atomic path replacement and invalid reload preserve a usable snapshot" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const json =
        \\{"local_reserve_gib":98,"targets":{"dsv41-r0":{
        \\ "transport":"tcp","subnqn":"nqn.2014-08.org.example:packs","nsid":1,
        \\ "paths":[{"traddr":"192.0.2.10","trsvcid":4420}]}},
        \\ "packs":{"Flash":{"target":"dsv41-r0","cache_dir":".","placement":[
        \\ {"glob":"engram/**","mode":"prefer-local"},
        \\ {"glob":"*.safetensors","mode":"remote"},{"glob":"**","mode":"local"}]}}}
    ;
    try tmp.dir.writeFile(t.io, .{ .sub_path = "config", .data = json });
    var c = try open(t.allocator, t.io, tmp.dir, "config");
    defer c.deinit();
    try t.expect(!try c.reload());
    const same = try tmp.dir.openFile(t.io, "config", .{ .mode = .read_write });
    defer same.close(t.io);
    try same.setTimestamps(t.io, .{ .modify_timestamp = .{ .new = .zero } });
    try t.expect(try c.reload());
    try t.expect(!try c.reload());
    const before = try c.get();
    try t.expectEqual(98, before.local_reserve_gib);
    try t.expectEqual(30, before.io_timeout_s);
    try t.expectEqual(4420, before.targets.map.get("dsv41-r0").?.paths[0].trsvcid);
    try t.expectEqual(.remote, (try before.decide("Flash", "w.safetensors", 1)).resolved);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "next", .data =
        \\{"targets":{"new":{"subnqn":"nqn.test","paths":[{"traddr":"10.0.0.2","trsvcid":4421}]}},"packs":{}}
    });
    try tmp.dir.rename("next", tmp.dir, "config", t.io);
    const after = try c.get();
    try t.expectEqualStrings("10.0.0.2", after.targets.map.get("new").?.paths[0].traddr);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "next", .data =
        \\{"targets":{},"packs":{"bad":{"target":"missing","cache_dir":"/ssd"}}}
    });
    try tmp.dir.rename("next", tmp.dir, "config", t.io);
    try t.expectError(error.UnknownTarget, c.reload());
    try t.expectEqualStrings("nqn.test", after.targets.map.get("new").?.subnqn);
}

test "validate tree and independent reader and sync identities" {
    const t = std.testing;
    const h: Host = .{ .slot = 255, .name = "host-01" };
    var data: Data = .{ .host = h, .tree_root = "/ssd/packs", .targets = .{}, .packs = .{} };
    try data.validate();
    data.io_timeout_s = 0;
    try t.expectError(error.InvalidTimeout, data.validate());
    data.io_timeout_s = 1;
    try data.validate();
    try t.expectEqual(255, h.identity(false).slot);
    try t.expectEqual(127, h.identity(true).slot);
    try t.expect(h.identity(true).id != h.identity(false).id);
    data.host.?.sync_slot = 2;
    try data.validate();
    try t.expectEqual(2, data.host.?.identity(true).slot);
    data.host.?.sync_slot = 255;
    try t.expectError(error.InvalidHost, data.validate());
    for ([_][]const u8{ "", "a/b", "x\x00y", " ", &@as([128]u8, @splat(120)) }) |name| {
        data.host = .{ .slot = 1, .name = name };
        try t.expectError(error.InvalidHost, data.validate());
    }
    try t.expectError(error.Overflow, std.json.parseFromSlice(Host, t.allocator,
        \\{"slot":256,"name":"x"}
    , .{}));
    data.host = h;
    for ([_][]const u8{ "", "/", "/a/..", "a/b", "/a//b", "/a/." }) |root| {
        data.tree_root = root;
        try t.expectError(error.InvalidTreeRoot, data.validate());
    }
}
