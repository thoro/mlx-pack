const std = @import("std");
const linux = std.os.linux;

// Match the O_PATH probe in preload.c, even when the index is unreadable.
pub const marker_mode = linux.S.ISVTX;

/// Size the file created with the sticky-only marker.
pub fn mark(file: std.Io.File, io: std.Io, size: u64) !void {
    try file.setLength(io, size);
}

/// Identify a marked sparse file without opening it for data.
pub fn placeholder(dir: std.Io.Dir, path: [:0]const u8) !struct { key: @import("pack").Key, size: u64 } {
    var st: linux.Statx = undefined;
    const rc = linux.statx(dir.handle, path, linux.AT.SYMLINK_NOFOLLOW, .{
        .TYPE = true,
        .MODE = true,
        .INO = true,
        .SIZE = true,
    }, &st);
    if (linux.errno(rc) != .SUCCESS or st.mode != (linux.S.IFREG | marker_mode))
        return error.InvalidPlaceholder;
    return .{ .key = .{ .dev = (@as(u64, st.dev_major) << 32) | st.dev_minor, .ino = st.ino }, .size = st.size };
}

/// Publish the directory and its index in a single rename on the same filesystem.
pub fn exchange(parent: std.Io.Dir, name: [:0]const u8, staging: std.Io.Dir, stage: [:0]const u8) !void {
    const rc = linux.renameat2(parent.handle, name, staging.handle, stage, .{ .EXCHANGE = true });
    if (linux.errno(rc) != .SUCCESS) return error.TreeExchangeFailed;
}

/// Check root identity without reconstructing the caller's path.
pub fn directoryKey(dir: std.Io.Dir) !@import("pack").Key {
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(dir.handle, "", linux.AT.EMPTY_PATH, .{ .INO = true }, &st)) != .SUCCESS)
        return error.InvalidTreeRoot;
    return .{ .dev = (@as(u64, st.dev_major) << 32) | st.dev_minor, .ino = st.ino };
}
