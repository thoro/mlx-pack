const std = @import("std");
const pack = @import("pack");
const Library = pack.lib.Library;
const nvme = pack.nvme;
const a = std.heap.c_allocator;

fn current(ptr: *anyopaque) []const nvme.Path {
    const p: *nvme.Path = @ptrCast(@alignCast(ptr));
    return p[0..1];
}

fn eq(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}

/// Format, mutate or inspect the loopback library from a separate session.
pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const args = init.minimal.args.vector;
    const op = std.mem.span(args[1]);
    var config = try pack.lib.Config.open(a, io, .cwd(), try pack.configPath());
    defer config.deinit();
    const data = try config.get();
    if (eq(op, "bench-direct") or eq(op, "bench-shim")) return benchmark(io, data, eq(op, "bench-direct"));
    const target = data.targets.map.get("lib").?;
    var path: nvme.Path = .{ .address = "127.0.0.1", .port = target.paths[0].trsvcid, .subnqn = target.subnqn };
    var pool = try nvme.Pool(pack.lib.block).open(a, .{ .ctx = &path, .current = current }, .{
        .host_id = @splat(1),
        .host_nqn = "nqn.2026-01.test:writer",
        .nsid = target.nsid,
        .queues = 2,
        .depth = 16,
    });
    defer pool.deinit();
    const dev = pool.device();
    if (eq(op, "format") or eq(op, "pair")) try Library.format(io, dev, .{ .table_bytes = 1 << 20 });
    var library = try Library.open(a, dev);
    defer library.deinit();
    const writer: Library.Writer = .{ .host = .{ .id = 1, .slot = 0, .name = "writer", .lease_ms = 250 }, .clock = .system(&io) };
    if (eq(op, "pins")) {
        const slot = try Library.lease.readSlot(dev, data.host.?.slot);
        std.debug.print("{d} {d}\n", .{ slot.count, slot.heartbeat });
    } else if (eq(op, "remove")) {
        try library.rm(writer, "model");
    } else if (eq(op, "gc")) {
        const result = try library.gc(writer, false);
        std.debug.print("{d}\n", .{result.pinned_versions});
    } else if (eq(op, "collect")) {
        const old = try library.stat("model", "weights");
        const slot = try Library.lease.readSlot(dev, data.host.?.slot);
        if (!slot.confirmed or slot.count != 2 or slot.live(writer.clock.now())) return error.StillLive;
        try library.rm(writer, "model");
        const gc = try library.gc(writer, false);
        if (gc.versions != 1) return error.NotCollected;
        const poison = try a.alloc(u8, gc.file_bytes);
        defer a.free(poison);
        @memset(poison, 0x55);
        _ = try library.upload(writer, "reuse", &.{.{ .path = "poison", .content = .{ .bytes = poison } }});
        const other = try library.stat("reuse", "poison");
        if (other.offset > old.offset or other.offset + other.length < old.offset + old.length) return error.NoReuse;
    } else if (eq(op, "format") or eq(op, "pair") or eq(op, "replace")) {
        const dir = try std.Io.Dir.cwd().openDir(io, "source", .{ .iterate = true });
        defer dir.close(io);
        _ = try library.uploadDir(writer, "model", io, dir);
        if (!eq(op, "format")) _ = try library.uploadDir(writer, "new", io, dir);
    } else return error.BadCommand;
}

fn now(io: std.Io) i96 {
    return std.Io.Timestamp.now(io, .awake).nanoseconds;
}

fn cpuTime() !i96 {
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(.THREAD_CPUTIME_ID, &ts) != 0) return error.Clock;
    return @as(i96, ts.sec) * std.time.ns_per_s + ts.nsec;
}

// Run both routes at depth one, reversing order on alternate runs in test.sh.
fn benchmark(io: std.Io, config: *const pack.lib.Config.Data, direct: bool) !void {
    const expected = try std.Io.Dir.cwd().readFileAlloc(io, "source/weights", a, .limited(8 << 20));
    defer a.free(expected);
    var session: pack.Session = undefined;
    var file: Library.File = undefined;
    var fd: c_int = -1;
    if (direct) {
        try session.open(io, config.targets.map.get("lib").?, config.host.?.identity(false));
    } else {
        fd = std.c.open("tree/lib/model/weights", .{ .ACCMODE = .RDONLY });
        if (fd < 0) return error.OpenFailed;
    }
    defer if (direct) session.deinit() else {
        _ = std.c.close(fd);
    };
    if (direct) {
        file = try session.library.openFile("model", "weights");
        try session.pin(file.ref);
    }
    const buf = try a.alloc(u8, 1 << 20);
    defer a.free(buf);
    for ([_]usize{ 4096, 1 << 20 }, [_]usize{ 8192, 512 }) |size, count| {
        var ranges = [_]pack.lib.block.Range{
            .{ .off = 0, .dst = buf[0..524288] }, .{ .off = 524288, .dst = buf[524288..] },
        };
        const vectors = [_]std.c.iovec{
            .{ .base = buf.ptr, .len = 524288 }, .{ .base = buf.ptr + 524288, .len = 524288 },
        };
        var start: i96 = 0;
        var cpu_start: i96 = 0;
        for (0..count + 32) |i| {
            const offset = ((i * 373) % 1024) * 4096;
            if (i == 32) {
                cpu_start = try cpuTime();
                start = now(io);
            }
            if (direct) {
                if (size == 4096) {
                    if (try file.readAt(buf[0..size], offset) != size) return error.ShortRead;
                } else {
                    ranges[0].off = offset;
                    ranges[1].off = offset + 524288;
                    try file.readBatch(&ranges);
                }
            } else {
                const n = if (size == 4096) std.c.pread(fd, buf.ptr, size, @intCast(offset)) else std.c.preadv(fd, &vectors, 2, @intCast(offset));
                if (n != size) return error.ShortRead;
            }
            if (i < 32 and !eq(buf[0..size], expected[offset..][0..size])) return error.BadRead;
        }
        const elapsed = now(io) - start;
        const cpu = try cpuTime() - cpu_start;
        const last = (((count + 31) * 373) % 1024) * 4096;
        if (!eq(buf[0..size], expected[last..][0..size])) return error.BadRead;
        std.debug.print("{s} {d} B {d} ns/call {d} caller CPU ns/call\n", .{ if (direct) "direct" else "shim", size, @divTrunc(elapsed, count), @divTrunc(cpu, count) });
    }
}
