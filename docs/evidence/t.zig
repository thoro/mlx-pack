const std = @import("std");
pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const path = "/tmp/claude-0/s/587087408229/scratchpad/preload-test";
    var dir = try std.Io.Dir.openDirAbsolute(io, path, .{});
    defer dir.close(io);
    var buf: [64]u8 = undefined;
    std.debug.print("-- std.Io readFile\n", .{});
    const got = try dir.readFile(io, "data.bin", &buf);
    std.debug.print("-- got {d} bytes; std.Io openFile + readPositional\n", .{got.len});
    const f = try dir.openFile(io, "data.bin", .{});
    defer f.close(io);
    var v = [_][]u8{buf[0..8]};
    const n = try f.readPositional(io, &v, 4);
    std.debug.print("-- readPositional {d}; std.c.pread\n", .{n});
    _ = std.c.pread(f.handle, &buf, 8, 0);
    std.debug.print("-- done\n", .{});
}
