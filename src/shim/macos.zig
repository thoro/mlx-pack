const std = @import("std");
const c = std.c;
const Key = @import("pack").Key;
const uf_nodump = 1; // sys/stat.h
extern "c" fn fchflags(fd: c_int, flags: u32) c_int;

// Darwin dev_t is signed. Preserve its bits exactly as the interposer does.
fn key(st: c.Stat) Key {
    return .{ .dev = @as(u32, @bitCast(st.dev)), .ino = st.ino };
}

pub const marker_mode = 0;

/// Size the unreadable file and mark it through the original creation descriptor.
pub fn mark(file: std.Io.File, io: std.Io, size: u64) !void {
    try file.setLength(io, size);
    if (fchflags(file.handle, uf_nodump) != 0) return error.MarkerFailed;
}

/// Check identity and the two-part marker without opening the file for data.
pub fn placeholder(dir: std.Io.Dir, path: [:0]const u8) !struct { key: Key, size: u64 } {
    var st: c.Stat = undefined;
    if (c.fstatat(dir.handle, path, &st, c.AT.SYMLINK_NOFOLLOW) != 0 or
        st.mode != c.S.IFREG or st.flags & uf_nodump == 0 or st.size < 0)
        return error.InvalidPlaceholder;
    // Refuse to publish or serve on mounts that ignore permissions or
    // grant the current user read access through an inherited ACL.
    if (c.faccessat(dir.handle, path, c.R_OK, 0) == 0 or c.errno(-1) != .ACCES)
        return error.UnsafePlaceholder;
    return .{ .key = key(st), .size = @intCast(st.size) };
}

/// Atomically exchange the live tree with its complete staged replacement.
pub fn exchange(parent: std.Io.Dir, name: [:0]const u8, staging: std.Io.Dir, stage: [:0]const u8) !void {
    if (c.renameatx_np(parent.handle, name, staging.handle, stage, .{ .SWAP = true }) != 0)
        return error.TreeExchangeFailed;
}

/// Match an opened directory against the configured tree root.
pub fn directoryKey(dir: std.Io.Dir) !Key {
    var st: c.Stat = undefined;
    if (c.fstat(dir.handle, &st) != 0) return error.InvalidTreeRoot;
    return key(st);
}
