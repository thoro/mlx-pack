const std = @import("std");

/// Exercise the same Threaded directory, metadata, and file APIs as mlx-serve.
pub fn main(init: std.process.Init) !void {
    const io = init.io;
    if (init.minimal.args.vector.len > 1) return ranges(io);
    const a = init.arena.allocator();
    const dir = try std.Io.Dir.cwd().openDir(io, "tree/lib/model", .{ .iterate = true });
    defer dir.close(io);
    const src = try std.Io.Dir.cwd().openDir(io, "source", .{});
    defer src.close(io);
    var walk = try dir.walk(a);
    defer walk.deinit();
    var seen: usize = 0;
    while (try walk.next(io)) |e| {
        if (e.kind == .directory) continue;
        if (e.kind != .file) return error.BadKind;
        const expected = try src.readFileAlloc(io, e.path, a, .limited(8 << 20));
        const f = try e.dir.openFile(io, e.basename, .{});
        defer f.close(io);
        const info = try dir.statFile(io, e.path, .{});
        if (info.kind != .file or info.size != expected.len or try f.length(io) != expected.len or
            (try f.stat(io)).inode != info.inode) return error.BadStat;
        const got = try a.alloc(u8, expected.len + 1);
        const whole = try dir.readFile(io, e.path, got);
        if (!std.mem.eql(u8, expected, whole)) return error.BadWhole;
        if (expected.len > 4099) {
            @memset(got, 0);
            const n = try f.readPositional(io, &.{ got[0..17], got[17..4097] }, 2);
            if (n != 4097 or !std.mem.eql(u8, expected[2..4099], got[0..n])) return error.BadPositional;
            @memset(got, 0);
            const m = try f.readStreaming(io, &.{ got[0..23], got[23..4098] });
            if (m != 4098 or !std.mem.eql(u8, expected[0..m], got[0..m])) return error.BadStreaming;
        }
        seen += 1;
    }
    if (seen != 4) return error.MissingFiles;
}

const path = "tree/lib/model/weights";

fn passed(call: []const u8, name: []const u8) void {
    std.debug.print("ok call=std.Io.{s} errno=0 file={s}\n", .{ call, name });
}

// Consume an eight-byte header and two disjoint ranges in order. A successful
// call has no defined errno. On failure also preserve the Zig error name.
fn ranges(io: std.Io) !void {
    var name: []const u8 = "tree/lib/model";
    var call: []const u8 = "openDir";
    errdefer std.debug.print("FAIL call=std.Io.{s} errno={d} file={s}\n", .{
        call, @backingInt(std.c.errno(-1)), name,
    });
    const dir = try std.Io.Dir.cwd().openDir(io, name, .{ .iterate = true });
    defer dir.close(io);
    call = "iterate";
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind == .file and std.mem.eql(u8, entry.name, "weights")) break;
    } else return error.MissingFile;
    passed(call, name);

    name = path;
    call = "openFile";
    const file = try dir.openFile(io, "weights", .{});
    defer file.close(io);
    passed(call, name);
    call = "statFile";
    const info = try dir.statFile(io, "weights", .{});
    if (info.kind != .file or info.size != 5271911) return error.BadStat;
    passed(call, name);
    call = "stat";
    const handle = try file.stat(io);
    if (handle.kind != .file or handle.size != info.size or handle.inode != info.inode) return error.BadStat;
    passed(call, name);

    const src = try std.Io.Dir.cwd().openFile(io, "source/weights", .{});
    defer src.close(io);
    var got: [8209]u8 = undefined;
    var expected: [got.len]u8 = undefined;
    for ([_]u64{ 0, 4079, info.size - 4102 }, [_]usize{ 8, 4099, 4102 }, [_]usize{ 0, 8, 4107 }) |off, n, start| {
        call = "readPositionalAll";
        const data = got[start..][0..n];
        if (try file.readPositionalAll(io, data, off) != n) return error.ShortRead;
        const want = expected[start..][0..n];
        if (try src.readPositionalAll(io, want, off) != n or !std.mem.eql(u8, want, data)) return error.BadBytes;
        passed(call, name);
    }
    name = "output/selection";
    call = "writeFile";
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = name, .data = &got });
    var check: [got.len]u8 = undefined;
    if (!std.mem.eql(u8, &expected, try std.Io.Dir.cwd().readFile(io, name, &check))) return error.BadOutput;
    passed(call, name);
}
