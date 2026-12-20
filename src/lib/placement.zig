//! Glob matching is case sensitive. * and ? stay inside a path component.
//! A whole ** component matches any number of components, including zero.
const std = @import("std");

pub const Mode = enum { local, remote, @"prefer-local" };
pub const Rule = struct { glob: []const u8, mode: Mode };
pub const Decision = struct {
    rule: ?usize,
    requested: Mode,
    resolved: enum { local, remote },
};

// Prefixes of the 64-bit libc statfs ABI through f_fsid. Leave room for
// the unused fields including Darwin's two MAXPATHLEN mount names.
const StatFs = if (@import("builtin").os.tag == .macos) extern struct {
    bsize: u32,
    iosize: i32,
    blocks: u64,
    bfree: u64,
    bavail: u64,
    files: u64,
    ffree: u64,
    fsid: [2]i32,
    rest: [4096]u8,
} else extern struct {
    fs_type: u64,
    bsize: u64,
    blocks: u64,
    bfree: u64,
    bavail: u64,
    files: u64,
    ffree: u64,
    fsid: [2]i32,
    rest: [128]u8,
};
extern "c" fn statfs(path: [*:0]const u8, buf: *StatFs) c_int;

extern "c" fn fstatfs(fd: std.c.fd_t, buf: *StatFs) c_int;

/// Identify the filesystem of an open directory and its available capacity.
pub fn space(dir: std.Io.Dir) !struct { id: u64, available: u64, block_size: u64 } {
    var fs: StatFs = undefined;
    if (fstatfs(dir.handle, &fs) != 0 or fs.bsize == 0) return error.StatFsFailed;
    return .{ .id = @bitCast(fs.fsid), .available = fs.bavail *| fs.bsize, .block_size = fs.bsize };
}

/// Available space for this user, measured on the cache filesystem.
pub fn available(dir: []const u8) !u64 {
    if (std.mem.findScalar(u8, dir, 0) != null) return error.InvalidPath;
    var path: [std.Io.Dir.max_path_bytes + 1]u8 = undefined;
    const z = try std.fmt.bufPrintSentinel(&path, "{s}", .{dir}, 0);
    var fs: StatFs = undefined;
    if (statfs(z, &fs) != 0) return error.StatFsFailed;
    return fs.bavail *| fs.bsize;
}

fn component(glob: []const u8, text: []const u8) bool {
    var g: usize = 0;
    var i: usize = 0;
    var retry: ?usize = null;
    var start: usize = 0;
    while (i < text.len) {
        if (g < glob.len and glob[g] == '*') {
            g += 1;
            retry = g;
            start = i;
        } else if (g < glob.len and (glob[g] == '?' or glob[g] == text[i])) {
            g += 1;
            i += 1;
        } else if (retry) |after| {
            g = after;
            start += 1;
            i = start;
        } else return false;
    }
    return std.mem.allEqual(u8, glob[g..], '*');
}

fn next(path: []const u8) usize {
    return std.mem.findScalar(u8, path, '/') orelse path.len;
}

/// Match an entire relative path, including any directory components.
pub fn matches(glob: []const u8, path: []const u8) bool {
    var g = glob;
    var p = path;
    var retry: ?[]const u8 = null;
    var start = path;
    while (p.len != 0) {
        const n = next(g);
        const m = next(p);
        if (std.mem.eql(u8, g[0..n], "**")) {
            g = g[@min(n + 1, g.len)..];
            retry = g;
            start = p;
        } else if (g.len != 0 and component(g[0..n], p[0..m])) {
            g = g[@min(n + 1, g.len)..];
            p = p[@min(m + 1, p.len)..];
        } else if (retry) |after| {
            g = after;
            start = start[@min(next(start) + 1, start.len)..];
            p = start;
        } else return false;
    }
    while (g.len != 0) {
        const n = next(g);
        if (!std.mem.eql(u8, g[0..n], "**")) return false;
        g = g[@min(n + 1, g.len)..];
    }
    return true;
}

/// First match wins, with a local default. Supply available for real statfs.
/// If the cache filesystem is unavailable, prefer-local falls back to remote.
pub fn resolve(rules: []const Rule, path: []const u8, size: u64, cache_dir: []const u8, reserve_gib: u64, freeFn: *const fn ([]const u8) anyerror!u64) Decision {
    for (rules, 0..) |r, i| {
        if (!matches(r.glob, path)) continue;
        return .{ .rule = i, .requested = r.mode, .resolved = switch (r.mode) {
            .local => .local,
            .remote => .remote,
            .@"prefer-local" => blk: {
                const free = freeFn(cache_dir) catch break :blk .remote;
                const reserve = reserve_gib *| (1 << 30);
                break :blk if (free >= reserve and size <= free - reserve) .local else .remote;
            },
        } };
    }
    return .{ .rule = null, .requested = .local, .resolved = .local };
}

test "first match, globstar, single component and free space boundary" {
    const t = std.testing;
    const Fake = struct {
        fn space(dir: []const u8) !u64 {
            try t.expectEqualStrings("/ssd", dir);
            return (96 << 30) + 77;
        }
    };
    const rules = [_]Rule{
        .{ .glob = "engram/**", .mode = .@"prefer-local" },
        .{ .glob = "**/*.safetensors", .mode = .remote },
    };
    try t.expect(matches("a/**/b?.*", "a/b1.x"));
    try t.expect(matches("a/**/b?.*", "a/deep/path/b1.x"));
    try t.expect(!matches("*.safetensors", "x/part.safetensors"));
    try t.expect(!matches("a/*/b", "a/b"));
    try t.expect(matches("**/a*/**/b", "x/y/abc/def/b"));
    const d = resolve(&rules, "engram/deep/a.safetensors", 77, "/ssd", 96, Fake.space);
    try t.expectEqual(0, d.rule.?);
    try t.expectEqual(.local, d.resolved);
    try t.expectEqual(.remote, resolve(&rules, "engram/test", 78, "/ssd", 96, Fake.space).resolved);
    try t.expectEqual(.remote, resolve(&rules, "engram/test", 1, "/ssd", 97, Fake.space).resolved);
    try t.expectEqual(.remote, resolve(&rules, "part.safetensors", 0, "", 0, Fake.space).resolved);
    try t.expectEqual(.local, resolve(&rules, "config.json", 0, "", 0, Fake.space).resolved);
    try t.expect(try available(".") > 0);
    try t.expectEqual(.remote, resolve(&rules, "engram/x", 10, "/nonexistent/mlx-pack-cache", 0, available).resolved);
}
