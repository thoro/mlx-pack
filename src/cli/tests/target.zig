const std = @import("std");
const disk = @import("disk");
const Target = @import("emu").Target;

fn reply(comptime fmt: []const u8, args: anytype) !void {
    var buf: [128]u8 = undefined;
    const line = try std.fmt.bufPrint(&buf, fmt ++ "\n", args);
    if (std.c.write(1, line.ptr, line.len) != line.len) return error.NoDriver;
}

// Bypass upload's path check on an idle, disposable namespace. A real
// table CRC and superblock make the decoder examine the second file even
// when only the first file was requested.
fn writePack(backing: []u8, path: []const u8) !void {
    var h: disk.Header = .{
        .uuid = @splat(1),
        .generation = 1,
        .lba_bytes = disk.page,
        .table_bytes = disk.default_table_bytes,
        .active = 0,
    };
    var files = [_]disk.File{
        .{ .path = "safe", .offset = h.dataOffset(), .length = 0, .crc32c = 0 },
        .{ .path = path, .offset = h.dataOffset(), .length = 0, .crc32c = 0 },
    };
    var table: disk.Table = .{ .high_water = h.dataOffset() };
    defer table.packs.deinit(std.heap.c_allocator);
    try table.packs.append(std.heap.c_allocator, .{
        .name = "paths",
        .ref = .{ .id = 1, .generation = 1 },
        .state = .sealed,
        .writer_id = 1,
        .created_ms = 0,
        .files = &files,
    });
    h.used = try table.encodedSize(h.table_bytes);
    const data = backing[h.tableOffset()..][0..h.used];
    try table.encode(data);
    h.table_crc = disk.Crc.hash(data);
    backing[0..disk.page].* = h.encode();
}

/// Expose a temporary sparse file over loopback. The driver plants and
/// removes signatures between commands and checks the target's counters.
pub fn main(init: std.process.Init) !void {
    const args = init.minimal.args.vector;
    const file = try std.Io.Dir.cwd().openFile(init.io, std.mem.span(args[1]), .{ .mode = .read_write });
    defer file.close(init.io);
    const backing = try std.posix.mmap(null, try file.length(init.io), .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, file.handle, 0);
    defer std.posix.munmap(backing);
    const t = try Target.start(std.heap.c_allocator, backing, .{
        .records = 1,
        .discovery_suffix = false,
        .uuid = @splat(1),
        .nsid = try std.fmt.parseInt(u32, std.mem.span(args[2]), 10),
        .lba_shift = try std.fmt.parseInt(u5, std.mem.span(args[3]), 10),
    });
    defer t.stop();
    // The delay per request for 's', so smaller payloads take as long.
    const slow_ms = if (args.len > 4) try std.fmt.parseInt(u32, std.mem.span(args[4]), 10) else 20;
    try reply("{d}", .{t.port});
    var cmd: u8 = undefined;
    while (std.c.read(0, @ptrCast(&cmd), 1) == 1) {
        switch (cmd) {
            'q' => break,
            '0'...'8' => {
                const paths = [_][]const u8{ "second", "../x", "/abs", "a/../../b", "a//b", "a/./b", "a\x00b", "a/", &@as([256]u8, @splat('x')) };
                try writePack(backing, paths[cmd - '0']);
                try reply("1", .{});
            },
            's', 'n' => {
                t.slow_ms.store(if (cmd == 's') slow_ms else 0, .release);
                try reply("{d}", .{t.reads.load(.acquire)});
            },
            'x', 'X' => {
                if (cmd == 'x') t.drop_reads.store(1, .release);
                try reply("{d}", .{t.partial_reads.load(.acquire)});
            },
            'd', 'f', 'r' => {
                t.drop_writes.store(switch (cmd) {
                    'd' => 1,
                    'f' => 100,
                    else => 0,
                }, .release);
                try reply("{d}", .{t.partial_writes.load(.acquire)});
            },
            'b' => try reply("{d} {d}", .{ t.read_bytes.load(.acquire), t.write_bytes.load(.acquire) }),
            't' => try reply("{d} {d} {d}", .{ t.reads.load(.acquire), t.writes.load(.acquire), t.flushes.load(.acquire) }),
            else => return error.BadCommand,
        }
    }
}
