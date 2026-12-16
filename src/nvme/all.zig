const std = @import("std");
const t = std.testing;
const net = @import("net.zig");
const ctrl = @import("controller.zig");
const discovery = @import("discovery.zig");
const Target = @import("emu_target.zig").Target;
const options: ctrl.Options = .{ .host_id = @splat(1), .host_nqn = "nqn.2026-01.test:host" };

test "numeric addresses" {
    try t.expectError(error.BadAddress, net.connect("bad", 1, net.until(10)));
}

test "admin Connect, readiness polling, identify and queue negotiation" {
    var mem: [16384]u8 = undefined;
    const target = try Target.start(t.allocator, &mem, .{ .nsid = 3, .cpda = 31, .queues = 2, .ready_after = 2, .c2h_chunk = 512, .success = false });
    defer target.stop();
    const c = try ctrl.Controller.open(target.path(), options);
    defer c.close();
    try t.expectEqual(0x1234, c.conn.cntlid);
    try t.expectEqual(0x10400, c.version);
    try t.expectEqual(10000, target.kato.load(.acquire));
    const info = try c.info();
    try t.expectEqual(3, info.nn);
    try t.expectEqual(10, info.kas);
    try t.expectEqual(8, info.mdts);
    try t.expectEqual(516, info.ioccsz);
    try t.expectEqual(8192, info.inline_bytes);
    const ns = try c.namespace(3);
    try t.expectEqual(mem.len, ns.capacity_bytes);
    try t.expectEqual(4096, ns.lba_bytes);
    try t.expectError(error.NoNamespace, c.namespace(2));
    try c.checkAna(ns.group);
    try t.expectEqual(2, try c.setQueues(4));
    try c.keepAlive();
    try t.expectEqual(1, target.keepalives.load(.acquire));
}

test "discovery retries changed generation and parses every page" {
    const target = try Target.start(t.allocator, &.{}, .{});
    defer target.stop();
    target.change_gen.store(true, .release);
    const list = try discovery.discover(t.allocator, "127.0.0.1", target.port, options);
    defer list.deinit();
    try t.expectEqual(2, list.generation);
    try t.expectEqual(11, list.entries.len);
    try t.expectEqual(10, target.log_pages.load(.acquire));
    try t.expectEqual(0, target.kato.load(.acquire));
    for (list.entries, 1..) |entry, i| {
        try t.expectEqual(3, entry.trtype);
        try t.expectEqual(1, entry.adrfam);
        try t.expectEqual(2, entry.subtype);
        try t.expectEqual(i, entry.portid);
        try t.expectEqual(0xffff, entry.cntlid);
        try t.expectEqual(target.port, try std.fmt.parseInt(u16, entry.trsvcid, 10));
        try t.expectEqualStrings("127.0.0.1", entry.traddr);
        try t.expectEqualStrings("nqn.2026-01.test:memory.2", entry.subnqn);
    }
}

const block = @import("contract.zig");
const nvme = @import("blockdev.zig");
const Pool = nvme.Pool(block);
const Source = struct {
    list: []const ctrl.Path,
    calls: usize = 0,

    fn current(ctx: *anyopaque) []const ctrl.Path {
        const self: *Source = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        return self.list;
    }

    fn paths(self: *Source) nvme.Paths {
        return .{ .ctx = self, .current = current };
    }
};

test "BlockDev inline write, R2T windows, multi-PDU reads and flush" {
    var mem: [65536]u8 = @splat(0);
    const target = try Target.start(t.allocator, &mem, .{ .cpda = 15, .r2t_chunk = 16384, .max_h2c = 4096, .c2h_chunk = 4096 });
    defer target.stop();
    var source = Source{ .list = &.{target.path()} };
    var pool = try Pool.open(t.allocator, source.paths(), options);
    defer pool.deinit();
    const d = pool.device();
    var data: [65536]u8 = @splat(17);
    try d.writeAt(data[0..4096], 0);
    try t.expectEqual(1, target.inline_writes.load(.acquire));
    try d.writeAt(&data, 0);
    try t.expectEqual(4, target.r2ts.load(.acquire));
    try t.expectEqual(16, target.h2c_pdus.load(.acquire));
    try t.expectEqualSlices(u8, &data, &mem);
    @memset(&data, 0);
    try d.readAt(&data, 0);
    try t.expectEqualSlices(u8, &mem, &data);
    try d.flush();
    try t.expectEqual(1, target.flushes.load(.acquire));
}

// Use libc's optimized comparison even in the default Debug test root.
extern "c" fn memcmp(a: [*]const u8, b: [*]const u8, n: usize) c_int;

test "every 4 KiB multiple through 8 MiB reads and writes across MDTS splits" {
    const max = 8 * 1024 * 1024;
    const backing = try t.allocator.alloc(u8, max + 16 * 4096);
    defer t.allocator.free(backing);
    const input = try t.allocator.alloc(u8, backing.len);
    defer t.allocator.free(input);
    const output = try t.allocator.alloc(u8, max);
    defer t.allocator.free(output);
    var prng = std.Random.DefaultPrng.init(4321);
    prng.random().bytes(input);
    const target = try Target.start(t.allocator, backing, .{ .mdts = 6, .success = false });
    defer target.stop();
    var source = Source{ .list = &.{target.path()} };
    var pool = try Pool.open(t.allocator, source.paths(), options);
    defer pool.deinit();
    const d = pool.device();
    var commands: usize = 0;
    for (1..2049) |blocks| {
        const size = blocks * 4096;
        const off = (blocks % 16) * 4096;
        const src = input[15 * 4096 - off ..][0..size];
        const dst = output[0..size];
        const stored = backing[off..][0..size];
        try d.writeAt(src, off);
        try t.expectEqual(0, memcmp(stored.ptr, src.ptr, size));
        @memset(dst, 0);
        try d.readAt(dst, off);
        try t.expectEqual(0, memcmp(stored.ptr, dst.ptr, size));
        commands += (blocks + 63) / 64;
    }
    try t.expectEqual(commands, target.reads.load(.acquire));
    try t.expectEqual(commands, target.writes.load(.acquire));
    try t.expectEqual(256 * 1024, target.largest_read.load(.acquire));
}

const Worker = struct {
    device: block.BlockDev,
    backing: []const u8,
    seed: usize,
    checked: usize = 0,

    fn run(self: *Worker) void {
        const count = 2000;
        var rng = std.Random.DefaultPrng.init(self.seed);
        var ranges: [count]block.Range = undefined;
        const data = std.heap.c_allocator.alloc(u8, count * 4096) catch return;
        defer std.heap.c_allocator.free(data);
        for (&ranges, 0..) |*r, i| {
            const off = rng.random().uintLessThan(usize, self.backing.len / 4096) * 4096;
            r.* = .{ .dst = data[i * 4096 ..][0..4096], .off = off };
        }
        self.device.readBatch(&ranges) catch return;
        for (ranges) |r| {
            if (r.status != null or memcmp(r.dst.ptr, self.backing[r.off..].ptr, 4096) != 0) return;
            self.checked += 1;
        }
    }
};

test "16 simultaneous batches of 2000 random reads use all four queues" {
    const mem = try t.allocator.alloc(u8, 8 * 1024 * 1024);
    defer t.allocator.free(mem);
    var rng = std.Random.DefaultPrng.init(42);
    rng.random().bytes(mem);
    const target = try Target.start(t.allocator, mem, .{});
    defer target.stop();
    var source = Source{ .list = &.{target.path()} };
    var pool = try Pool.open(t.allocator, source.paths(), options);
    defer pool.deinit();
    var workers: [16]Worker = undefined;
    var threads: [16]std.Thread = undefined;
    var started: usize = 0;
    {
        defer for (threads[0..started]) |thread| thread.join();
        for (&workers, &threads, 0..) |*worker, *thread, i| {
            worker.* = .{ .device = pool.device(), .backing = mem, .seed = i };
            thread.* = try std.Thread.spawn(.{}, Worker.run, .{worker});
            started += 1;
        }
    }
    for (workers) |worker| try t.expectEqual(2000, worker.checked);
    try t.expectEqual(0xf, target.queues_used.load(.acquire));
    try t.expectEqual(32000, target.reads.load(.acquire));
    try t.expectEqual(4, target.ios.load(.acquire));
}

test "one queue actually pipelines two commands and accepts reversed completion order" {
    var backing: [8192]u8 = @splat(1);
    @memset(backing[4096..], 2);
    const target = try Target.start(t.allocator, &backing, .{ .queues = 1, .mqes = 2, .reverse_pair = true });
    defer target.stop();
    var source = Source{ .list = &.{target.path()} };
    var pool = try Pool.open(t.allocator, source.paths(), options);
    defer pool.deinit();
    var data: [8192]u8 = undefined;
    var ranges = [_]block.Range{ .{ .off = 0, .dst = data[0..4096] }, .{ .off = 4096, .dst = data[4096..] } };
    try pool.device().readBatch(&ranges);
    try t.expectEqualSlices(u8, &backing, &data);
    try t.expectEqual(1, target.ios.load(.acquire));
}
