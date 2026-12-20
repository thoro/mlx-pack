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

test "nvmet reports MAXCMD as a count and may grant more queues than requested" {
    const target = try Target.start(t.allocator, &.{}, .{ .mqes = 15, .queues = 4 });
    defer target.stop();
    const c = try ctrl.Controller.open(target.path(), options);
    defer c.close();
    try t.expectEqual(16, (try c.info()).maxcmd);
    try t.expectEqual(2, try c.setQueues(2));
}

test "nvmet rejects Keep Alive when a normal controller has KATO zero" {
    const target = try Target.start(t.allocator, &.{}, .{});
    defer target.stop();
    var opt = options;
    opt.kato_ms = 0;
    const c = try ctrl.Controller.open(target.path(), opt);
    defer c.close();
    try t.expectError(error.CommandFailed, c.keepAlive());
    const disc = try ctrl.Controller.open(.{ .address = "127.0.0.1", .port = target.port, .subnqn = discovery.nqn }, opt);
    defer disc.close();
    try disc.keepAlive();
}

test "active list never submits either reserved starting identifier" {
    const target = try Target.start(t.allocator, &.{}, .{ .nsid = 0xfffffffe });
    defer target.stop();
    const c = try ctrl.Controller.open(target.path(), options);
    defer c.close();
    var ids: [1024]u32 = undefined;
    try t.expectEqualSlices(u32, &.{0xfffffffe}, try c.active(0xfffffffd, &ids));
    try t.expectError(error.InvalidOptions, c.active(0xfffffffe, &ids));
    try t.expectError(error.InvalidOptions, c.active(0xffffffff, &ids));
}

test "Connect rejects a zero host ID before dialing" {
    var opt = options;
    opt.host_id = @splat(0);
    try t.expectError(error.InvalidOptions, ctrl.Controller.open(.{ .address = "invalid", .subnqn = "nqn.2026-01.test:memory" }, opt));
}

test "Connect status 0x182 means invalid parameter while an I/O command reports read-only" {
    const target = try Target.start(t.allocator, &.{}, .{});
    defer target.stop();
    const tcp = @import("transport.zig");
    try t.expectError(error.CommandFailed, tcp.Connection.open(target.path(), options, 0, 31, 7));
    try t.expectError(error.ReadOnly, (tcp.Completion{ .status = 0x182 }).check());
}

test "Connect allows controller ID zero but rejects reserved IDs" {
    const target = try Target.start(t.allocator, &.{}, .{ .admin_cntlid = 0, .identify_cntlid = 0 });
    defer target.stop();
    const c = try ctrl.Controller.open(target.path(), options);
    defer c.close();
    _ = try c.info();
    const bad = try Target.start(t.allocator, &.{}, .{ .admin_cntlid = 0xfff0 });
    defer bad.stop();
    try t.expectError(error.Protocol, ctrl.Controller.open(bad.path(), options));
}

test "Identify must echo the Connect controller ID" {
    const target = try Target.start(t.allocator, &.{}, .{ .identify_cntlid = 7 });
    defer target.stop();
    const c = try ctrl.Controller.open(target.path(), options);
    defer c.close();
    try t.expectError(error.Protocol, c.info());
}

test "I/O Connect must echo the admin controller ID" {
    const target = try Target.start(t.allocator, &.{}, .{ .io_cntlid = 7 });
    defer target.stop();
    const c = try ctrl.Controller.open(target.path(), options);
    defer c.close();
    _ = try c.setQueues(1);
    try t.expectError(error.Protocol, @import("transport.zig").Connection.open(target.path(), options, 1, 3, c.conn.cntlid));
}

test "Identify rejects unusable I/O controller capabilities" {
    for ([_]@import("emu_target.zig").Config{ .{ .iorcsz = 0 }, .{ .ioccsz = 3 }, .{ .kas = 0 } }) |cfg| {
        const target = try Target.start(t.allocator, &.{}, cfg);
        defer target.stop();
        const c = try ctrl.Controller.open(target.path(), options);
        defer c.close();
        try t.expectError(error.Unsupported, c.info());
    }
}

test "SQ flow control requires a response capsule for the queue head" {
    const target = try Target.start(t.allocator, &.{}, .{});
    defer target.stop();
    const c = try ctrl.Controller.open(target.path(), options);
    defer c.close();
    _ = try c.info();
    try t.expectEqual(0, target.data_successes.load(.acquire));
}

test "SQ flow control stops admin commands after 31 omitted head updates" {
    const target = try Target.start(t.allocator, &.{}, .{ .omit_admin_head = true });
    defer target.stop();
    const c = try ctrl.Controller.open(target.path(), options);
    defer c.close();
    for (0..31) |_| _ = try c.info();
    try t.expectError(error.Sequence, c.info());
    try t.expectEqual(31, target.data_successes.load(.acquire));
}

test "SQ flow control rejects an unsolicited disable or impossible Connect head" {
    for ([_]u16{ 0xffff, 32 }) |sqhd| {
        const target = try Target.start(t.allocator, &.{}, .{ .connect_sqhd = sqhd });
        defer target.stop();
        try t.expectError(error.Protocol, ctrl.Controller.open(target.path(), options));
    }
}

test "discovery enables an admin-only controller with zero I/O entry sizes" {
    const target = try Target.start(t.allocator, &.{}, .{ .records = 0 });
    defer target.stop();
    const list = try discovery.discover(t.allocator, "127.0.0.1", target.port, options);
    defer list.deinit();
    try t.expectEqual(0, list.entries.len);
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

test "discovery honors Restart Discovery mid-log and bounds retries" {
    const target = try Target.start(t.allocator, &.{}, .{ .records = 5 });
    defer target.stop();
    target.discovery_restarts.store(1, .release);
    const list = try discovery.discover(t.allocator, "127.0.0.1", target.port, options);
    defer list.deinit();
    try t.expectEqual(2, list.generation);
    for (list.entries) |entry| try t.expectEqualStrings("nqn.2026-01.test:memory.2", entry.subnqn);
    target.discovery_restarts.store(5, .release);
    try t.expectError(error.UnstableLog, discovery.discover(t.allocator, "127.0.0.1", target.port, options));
    try t.expectEqual(1, target.discovery_restarts.load(.acquire));
}

const block = @import("contract.zig");
const nvme = @import("blockdev.zig");
const Pool = nvme.Pool(block);
const Source = struct {
    list: []const ctrl.Path,
    calls: usize = 0,
    replayed: usize = 0,

    fn countRetry(ctx: *anyopaque, _: u64, len: usize) void {
        const self: *Source = @ptrCast(@alignCast(ctx));
        self.replayed += len;
    }

    fn current(ctx: *anyopaque) []const ctrl.Path {
        const self: *Source = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        return self.list;
    }

    fn paths(self: *Source) nvme.Paths {
        return .{ .ctx = self, .current = current };
    }
};

test "disabling SQ flow control allows SUCCESS or a separate response" {
    for ([_]bool{ true, false }) |success| {
        var mem: [4096]u8 = @splat(21);
        const target = try Target.start(t.allocator, &mem, .{ .success = success, .c2h_chunk = 512 });
        defer target.stop();
        var source = Source{ .list = &.{target.path()} };
        var opt = options;
        opt.disable_sqflow = true;
        var pool = try Pool.open(t.allocator, source.paths(), opt);
        defer pool.deinit();
        const before = target.data_successes.load(.acquire);
        var dst: [4096]u8 = undefined;
        try pool.device().readAt(&dst, 0);
        try t.expectEqualSlices(u8, &mem, &dst);
        try t.expectEqual(before + @as(u32, @intFromBool(success)), target.data_successes.load(.acquire));
    }
}

test "SUCCESS alone cannot release an SQ slot while flow control is enabled" {
    var mem: [4096]u8 = @splat(21);
    const first = try Target.start(t.allocator, &mem, .{ .omit_io_head = true });
    defer first.stop();
    const other = try Target.start(t.allocator, &mem, .{});
    defer other.stop();
    var source = Source{ .list = &.{ first.path(), other.path() } };
    var opt = options;
    opt.queues = 1;
    opt.depth = 1;
    var pool = try Pool.open(t.allocator, source.paths(), opt);
    defer pool.deinit();
    var dst: [4096]u8 = undefined;
    try pool.device().readAt(&dst, 0);
    // No other command can supply a head update. Recover on the other path.
    try pool.device().readAt(&dst, 0);
    try t.expectEqual(1, first.reads.load(.acquire));
    try t.expectEqual(1, other.reads.load(.acquire));
}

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

test "unlimited MDTS still respects the nvmet TCP command limit" {
    const bytes = 4 * 1024 * 1024 + 4096;
    const mem = try t.allocator.alloc(u8, bytes);
    defer t.allocator.free(mem);
    const data = try t.allocator.alloc(u8, bytes);
    defer t.allocator.free(data);
    const target = try Target.start(t.allocator, mem, .{ .mdts = 0, .max_h2c = 4 * 1024 * 1024 });
    defer target.stop();
    var source = Source{ .list = &.{target.path()} };
    var opt = options;
    opt.max_bytes = bytes;
    var pool = try Pool.open(t.allocator, source.paths(), opt);
    defer pool.deinit();
    @memset(data, 23);
    try pool.device().writeAt(data, 0);
    @memset(data, 0);
    try pool.device().readAt(data, 0);
    try t.expect(std.mem.allEqual(u8, data, 23));
    try t.expectEqual(2, target.writes.load(.acquire));
    try t.expectEqual(2, target.reads.load(.acquire));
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

test "512-byte LBAs, configured cap, bounds, write protection and independent range results" {
    var backing: [16384]u8 = @splat(35);
    const target = try Target.start(t.allocator, &backing, .{ .lba_shift = 9, .mdts = 0, .ana = false, .inline_bytes = 0 });
    defer target.stop();
    var opt = options;
    opt.max_bytes = 2600;
    opt.kato_ms = 0;
    var source = Source{ .list = &.{target.path()} };
    var pool = try Pool.open(t.allocator, source.paths(), opt);
    defer pool.deinit();
    const d = pool.device();
    try t.expectEqual(512, d.lba_bytes);
    try d.writeAt(&.{}, backing.len);
    try d.readAt(&.{}, backing.len);
    try d.readBatch(&.{});
    var out: [8192]u8 = @splat(0);
    try t.expectError(error.Unaligned, d.writeAt(&out, 1));
    try t.expectError(error.OutOfRange, d.readAt(&out, 0xfffffffffffffe00));
    var ranges = [_]block.Range{
        .{ .off = 1024, .dst = out[0..6144], .status = error.Io },
        .{ .off = 0, .dst = out[6144..6145] },
        .{ .off = 16384, .dst = out[6656..7168] },
        .{ .off = 15360, .dst = out[7168..] },
    };
    try t.expectError(error.Io, d.readBatch(&ranges));
    try t.expect(ranges[0].status == null and ranges[3].status == null);
    try t.expectEqual(error.Unaligned, ranges[1].status.?);
    try t.expectEqual(error.OutOfRange, ranges[2].status.?);
    try t.expect(std.mem.allEqual(u8, out[0..6144], 35));
    try t.expect(std.mem.allEqual(u8, out[7168..], 35));
    try t.expectEqual(4, target.reads.load(.acquire));
    try t.expectEqual(2560, target.largest_read.load(.acquire));
    try d.writeAt(&out, 0);
    try t.expectEqual(4, target.writes.load(.acquire));
    target.read_only.store(true, .release);
    try t.expectError(error.ReadOnly, d.writeAt(&out, 0));
    try t.expectEqual(0, target.kato.load(.acquire));
    try t.expectEqual(0, target.ana_logs.load(.acquire));
    try t.expectEqual(1, source.calls);
}

test "a mid-payload drop uses the updated path list and rejects a different geometry" {
    var a: [32768]u8 = @splat(4);
    var b: [32768]u8 = @splat(9);
    const first = try Target.start(t.allocator, &a, .{});
    defer first.stop();
    const incompatible = try Target.start(t.allocator, &a, .{ .lba_shift = 9 });
    defer incompatible.stop();
    const second = try Target.start(t.allocator, &b, .{ .mdts = 1 });
    defer second.stop();
    var source = Source{ .list = &.{first.path()} };
    var pool = try Pool.open(t.allocator, source.paths(), options);
    defer pool.deinit();
    const d = pool.device();
    source.list = &.{ incompatible.path(), second.path() };
    var out: [32768]u8 = undefined;
    try d.readAt(&out, 0);
    try t.expectEqualSlices(u8, &a, &out);
    try t.expectEqual(1, source.calls);
    first.drop_reads.store(1, .release);
    try d.readAt(&out, 0);
    try t.expectEqualSlices(u8, &b, &out);
    try t.expectEqual(2, source.calls);
    try t.expectEqual(0, incompatible.reads.load(.acquire));
    try t.expectEqual(4, second.reads.load(.acquire));
}

test "a second mid-read disconnect returns PathLost without a third attempt" {
    var backing: [4096]u8 = @splat(9);
    const target = try Target.start(t.allocator, &backing, .{});
    defer target.stop();
    var source = Source{ .list = &.{target.path()} };
    var pool = try Pool.open(t.allocator, source.paths(), options);
    defer pool.deinit();
    var out: [4096]u8 = undefined;
    pool.before_read_retry = Source.countRetry;
    target.drop_reads.store(2, .release);
    try t.expectError(error.PathLost, pool.device().readAt(&out, 0));
    try t.expectEqual(2, target.reads.load(.acquire));
    try t.expectEqual(2, source.calls);
    try pool.device().readAt(&out, 0);
    try t.expectEqualSlices(u8, &backing, &out);
    try t.expectEqual(out.len, source.replayed);
}

test "a timed-out read moves to a responsive path and termination does not replay a write" {
    var backing: [8192]u8 = @splat(7);
    const a = try Target.start(t.allocator, &backing, .{});
    defer a.stop();
    const b = try Target.start(t.allocator, &backing, .{});
    defer b.stop();
    var source = Source{ .list = &.{ a.path(), b.path() } };
    var opt = options;
    opt.timeout_ms = 100;
    opt.queues = 1;
    var pool = try Pool.open(t.allocator, source.paths(), opt);
    defer pool.deinit();
    var out: [8192]u8 = undefined;
    a.slow_ms.store(300, .release);
    try pool.device().readAt(&out, 0);
    try t.expectEqual(1, a.reads.load(.acquire));
    try t.expectEqual(1, b.reads.load(.acquire));
    try t.expectEqualSlices(u8, &backing, &out);
    b.term_next.store(true, .release);
    try t.expectError(error.PathLost, pool.device().writeAt(&out, 0));
    try t.expectEqual(3, source.calls);
    try t.expectEqual(0, a.writes.load(.acquire));
    try t.expectEqual(0, b.writes.load(.acquire));
}

test "keep-alive runs while the first I/O Connect is pending" {
    var mem: [4096]u8 = @splat(21);
    const target = try Target.start(t.allocator, &mem, .{ .slow_io_connect = true });
    defer target.stop();
    var source = Source{ .list = &.{target.path()} };
    var opt = options;
    opt.kato_ms = 1000;
    var pool = try Pool.open(t.allocator, source.paths(), opt);
    defer pool.deinit();
    try t.expect(target.keepalives.load(.acquire) != 0);
    var dst: [4096]u8 = undefined;
    try pool.device().readAt(&dst, 0);
    try t.expectEqualSlices(u8, &mem, &dst);
}

test "ANA can read group 128 beyond the first 4096 bytes" {
    const target = try Target.start(t.allocator, &.{}, .{ .all_ana_groups = true });
    defer target.stop();
    const c = try ctrl.Controller.open(target.path(), options);
    defer c.close();
    try c.checkAna(128);
    try t.expectEqual(2, target.ana_logs.load(.acquire));
    target.ana_state.store(4, .release);
    try t.expectError(error.Inaccessible, c.checkAna(128));
}

test "idle controller closure invalidates every queue before the next read" {
    var mem: [4096]u8 = @splat(21);
    const other = try Target.start(t.allocator, &mem, .{});
    defer other.stop();
    var source = Source{ .list = &.{} };
    var pool = blk: {
        const first = try Target.start(t.allocator, &mem, .{});
        defer first.stop();
        source.list = &.{first.path()};
        var opt = options;
        opt.ana_poll_ms = 0;
        opt.kato_ms = 0;
        break :blk try Pool.open(t.allocator, source.paths(), opt);
    };
    defer pool.deinit();
    source.list = &.{other.path()};
    const deadline = net.until(1000);
    while (!pool.current.?.lost() and net.now() < deadline) net.sleep(1);
    try t.expect(pool.current.?.lost());
    var dst: [4096]u8 = undefined;
    try pool.device().readAt(&dst, 0);
    try t.expectEqual(1, other.reads.load(.acquire));
}

test "ANA polls follow state changes without accumulating undelivered notices" {
    const target = try Target.start(t.allocator, &.{}, .{});
    defer target.stop();
    const c = try ctrl.Controller.open(target.path(), options);
    defer c.close();
    for ([_]u8{ 2, 1, 2, 1 }) |state| {
        target.ana_state.store(state, .release);
        try c.checkAna(7);
    }
    target.ana_state.store(3, .release);
    try t.expectError(error.Inaccessible, c.checkAna(7));
    try t.expectEqual(1, target.ana_notices.load(.acquire));
}

test "KATO keep-alive and ANA log cause failover then PathLost with no accessible path" {
    var mem: [8192]u8 = @splat(23);
    const a = try Target.start(t.allocator, &mem, .{});
    defer a.stop();
    const b = try Target.start(t.allocator, &mem, .{});
    defer b.stop();
    b.ana_state.store(2, .release); // Non-optimized remains usable.
    var source = Source{ .list = &.{ a.path(), b.path() } };
    var opt = options;
    opt.kato_ms = 80;
    opt.ana_poll_ms = 10;
    var pool = try Pool.open(t.allocator, source.paths(), opt);
    defer pool.deinit();
    const limit = net.until(1000);
    while (a.keepalives.load(.acquire) < 2 and net.now() < limit) net.sleep(1);
    try t.expect(a.keepalives.load(.acquire) >= 2);
    a.ana_state.store(3, .release);
    while (!pool.current.?.lost() and net.now() < limit) net.sleep(1);
    try t.expect(pool.current.?.lost());
    try t.expect(a.ana_logs.load(.acquire) > 1);
    var out: [8192]u8 = undefined;
    try pool.device().readAt(&out, 0);
    try t.expectEqual(0, a.reads.load(.acquire));
    try t.expectEqual(1, b.reads.load(.acquire));
    try t.expectEqualSlices(u8, &mem, &out);
    b.ana_state.store(4, .release);
    try t.expectError(error.PathLost, pool.device().readAt(&out, 0));
    a.ana_state.store(15, .release);
    try t.expectError(error.PathLost, pool.device().readAt(&out, 0));
    source.list = &.{};
    try t.expectError(error.PathLost, pool.device().readAt(&out, 0));
    a.ana_state.store(1, .release);
    source.list = &.{a.path()};
    try pool.device().readAt(&out, 0);
}

test "CAP.TO one grants one 500 ms interval" {
    const late = try Target.start(t.allocator, &.{}, .{ .cap_to = 1, .ready_delay_ms = 650 });
    defer late.stop();
    try t.expectError(error.Timeout, ctrl.Controller.open(late.path(), options));
}

test "unrequested IC digests identify the invalid digest field in H2CTermReq" {
    const target = try Target.start(t.allocator, &.{}, .{ .digests = 3 });
    defer target.stop();
    try t.expectError(error.Unsupported, ctrl.Controller.open(target.path(), options));
    const deadline = net.until(1000);
    while (target.host_term.load(.acquire) == 0 and net.now() < deadline) net.sleep(1);
    try t.expectEqual((11 << 16) | 1, target.host_term.load(.acquire));
}

test "IC negotiation rejects invalid MAXH2CDATA and RDY is deadline bounded" {
    const bad = try Target.start(t.allocator, &.{}, .{ .max_h2c = 4098 });
    defer bad.stop();
    try t.expectError(error.Unsupported, ctrl.Controller.open(bad.path(), options));
    const stuck = try Target.start(t.allocator, &.{}, .{ .ready_after = 5000 });
    defer stuck.stop();
    try t.expectError(error.Timeout, ctrl.Controller.open(stuck.path(), options));
}

test "a whole batch survives losing a queue with multiple reads outstanding" {
    var backing: [16 * 4096]u8 = undefined;
    var rng = std.Random.DefaultPrng.init(432);
    rng.random().bytes(&backing);
    // The target waits for command two before dropping the first data PDU.
    const a = try Target.start(t.allocator, &backing, .{ .queues = 1, .reverse_pair = true });
    defer a.stop();
    const b = try Target.start(t.allocator, &backing, .{ .queues = 2 });
    defer b.stop();
    var source = Source{ .list = &.{ a.path(), b.path() } };
    var opt = options;
    opt.depth = 4;
    var pool = try Pool.open(t.allocator, source.paths(), opt);
    defer pool.deinit();
    a.drop_reads.store(1, .release);
    var out: [backing.len]u8 = undefined;
    var ranges: [16]block.Range = undefined;
    for (&ranges, 0..) |*range, i| {
        range.* = .{ .dst = out[i * 4096 ..][0..4096], .off = i * 4096 };
    }
    try pool.device().readBatch(&ranges);
    for (ranges) |r| try t.expect(r.status == null);
    try t.expectEqualSlices(u8, &backing, &out);
    try t.expectEqual(2, source.calls);
    try t.expectEqual(16, b.reads.load(.acquire));
}

test "parallel R2T writes and flushes share one connection without interleaving PDUs" {
    const Writer = struct {
        device: block.BlockDev,
        off: usize,
        bytes: []const u8,
        ok: bool = false,
        fn run(self: *@This()) void {
            self.device.writeAt(self.bytes, self.off) catch return;
            self.device.flush() catch return;
            self.ok = true;
        }
    };
    const size = 128 * 1024;
    const backing = try t.allocator.alloc(u8, 8 * size);
    defer t.allocator.free(backing);
    const input = try t.allocator.alloc(u8, backing.len);
    defer t.allocator.free(input);
    var rng = std.Random.DefaultPrng.init(1234);
    rng.random().bytes(input);
    const target = try Target.start(t.allocator, backing, .{ .queues = 1, .r2t_chunk = 32768, .max_h2c = 4096 });
    defer target.stop();
    var source = Source{ .list = &.{target.path()} };
    var pool = try Pool.open(t.allocator, source.paths(), options);
    defer pool.deinit();
    var writers: [8]Writer = undefined;
    var threads: [8]std.Thread = undefined;
    var started: usize = 0;
    {
        defer for (threads[0..started]) |thread| thread.join();
        for (&writers, &threads, 0..) |*writer, *thread, i| {
            writer.* = .{ .device = pool.device(), .bytes = input[i * size ..][0..size], .off = i * size };
            thread.* = try std.Thread.spawn(.{}, Writer.run, .{writer});
            started += 1;
        }
    }
    for (writers) |writer| try t.expect(writer.ok);
    try t.expectEqual(8, target.flushes.load(.acquire));
    try t.expectEqual(32, target.r2ts.load(.acquire));
    try t.expectEqual(256, target.h2c_pdus.load(.acquire));
    try t.expectEqualSlices(u8, input, backing);
}

test "a timed command waits for queue credit before send and records actual receiver completion" {
    const io = @import("queue.zig");
    var backing: [4096]u8 = @splat(1);
    const target = try Target.start(t.allocator, &backing, .{ .mqes = 1, .queues = 2 });
    defer target.stop();
    const s = try io.Session.open(t.allocator, target.path(), options);
    defer s.release();
    target.slow_ms.store(80, .release);
    var tickets: [2]io.Ticket = undefined;
    var times: [2]io.Timing = undefined;
    var data: [2][4096]u8 = undefined;
    const start = net.now();
    for (&tickets, &times, &data) |*ticket, *time, *dst| s.issueOn(1, ticket, 0, 0, dst, &.{}, time);
    for (&tickets) |*ticket| try t.expectEqual(null, ticket.wait());
    try t.expectEqual(0, times[0].credit_wait_ns);
    try t.expect(times[1].credit_wait_ns > 0);
    try t.expect(times[0].sent >= start);
    try t.expect(times[0].completed <= times[1].sent);
    try t.expect(times[1].completed > times[1].sent);
    try t.expect(times[1].completed <= net.now());
    try t.expectEqual(2, target.queues_used.load(.acquire));
    const calls = s.ioCalls();
    try t.expectEqual(2, calls.sends);
    try t.expect(calls.receives >= 6);
}

test "the usable window respects MAXCMD and MQES independently up to depth 1024" {
    const io = @import("queue.zig");
    var backing: [4096]u8 = @splat(1);
    var opt = options;
    opt.queues = 1;
    opt.depth = 1024;
    for ([_]u16{ 0, 24, 1024 }, [_]u16{ 1024, 1024, 63 }, [_]u16{ 1024, 24, 63 }) |maxcmd, mqes, expected| {
        const target = try Target.start(t.allocator, &backing, .{ .maxcmd = maxcmd, .mqes = mqes });
        defer target.stop();
        const s = try io.Session.open(t.allocator, target.path(), opt);
        defer s.release();
        try t.expectEqual(expected, s.depth);
        try t.expectEqual(expected, s.queues[0].slots.len);
    }
}

test "the validator reads only its candidate and rejection skips that path before replay" {
    const Provider = struct {
        list: []const ctrl.Path,
        pool: ?*Pool = null,
        checks: usize = 0,
        fn paths(ctx: *anyopaque) []const ctrl.Path {
            return @as(*@This(), @ptrCast(@alignCast(ctx))).list;
        }
        fn check(ctx: *anyopaque, _: ctrl.Path, ns: ctrl.Namespace, d: block.BlockDev) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.pool) |p| try t.expect(p.checkout() == null);
            self.checks += 1;
            var header: [4096]u8 = undefined;
            try d.readAt(&header, 0);
            if (ns.identity.uuid[0] != header[0] or header[0] != 3) return error.WrongDevice;
        }
    };
    var good: [8192]u8 = @splat(3);
    var bad: [8192]u8 = @splat(8);
    const first = try Target.start(t.allocator, &good, .{ .uuid = @splat(3) });
    defer first.stop();
    const wrong = try Target.start(t.allocator, &bad, .{ .uuid = @splat(8) });
    defer wrong.stop();
    const last = try Target.start(t.allocator, &good, .{ .uuid = @splat(3) });
    defer last.stop();
    var provider = Provider{ .list = &.{ first.path(), wrong.path(), last.path() } };
    var pool = try Pool.openValidated(t.allocator, .{ .ctx = &provider, .current = Provider.paths }, options, Provider.check);
    defer pool.deinit();
    provider.pool = &pool;
    first.drop_reads.store(1, .release);
    var dst: [4096]u8 = undefined;
    try pool.device().readAt(&dst, 4096);
    try t.expectEqualSlices(u8, good[4096..], &dst);
    try t.expectEqual(3, provider.checks);
    try t.expectEqual(1, wrong.reads.load(.acquire));
    try t.expectEqual(2, last.reads.load(.acquire));
}

test "targets without namespace descriptors can still supply fixed Identify fields" {
    var mem: [4096]u8 = @splat(0);
    const target = try Target.start(t.allocator, &mem, .{ .descriptors = false });
    defer target.stop();
    const c = try ctrl.Controller.open(target.path(), options);
    defer c.close();
    try t.expectEqualDeep(ctrl.Identity{}, (try c.namespace(1)).identity);
}

test "a planned replacement keeps the old queues available through validation and the last borrower" {
    const Provider = struct {
        path: ctrl.Path,
        pool: ?*Pool = null,
        old: ?*tcp.Session = null,
        released: usize = 0,
        const tcp = @import("queue.zig");

        fn paths(ctx: *anyopaque) []const ctrl.Path {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return (&self.path)[0..1];
        }
        fn release(ctx: *anyopaque, _: []const ctrl.Path) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.released += 1;
        }
        fn check(ctx: *anyopaque, _: ctrl.Path, ns: ctrl.Namespace, _: block.BlockDev) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.pool) |p| {
                const live = p.checkout().?;
                defer live.release();
                try t.expect(live == self.old);
            }
            if (ns.identity.uuid[0] != 1) return error.WrongDevice;
        }
    };
    var data: [4096]u8 = @splat(1);
    const first = try Target.start(t.allocator, &data, .{ .uuid = @splat(1) });
    defer first.stop();
    const wrong = try Target.start(t.allocator, &data, .{ .uuid = @splat(2) });
    defer wrong.stop();
    const next = try Target.start(t.allocator, &data, .{ .uuid = @splat(1), .nsid = 7 });
    defer next.stop();
    var provider = Provider{ .path = first.path() };
    var pool = try Pool.openValidated(t.allocator, .{
        .ctx = &provider,
        .current = Provider.paths,
        .release = Provider.release,
    }, options, Provider.check);
    defer pool.deinit();
    provider.pool = &pool;
    const old = pool.checkout().?;
    defer old.release();
    provider.old = old;
    provider.path = wrong.path();
    try t.expectError(error.PathLost, pool.move());
    const still = pool.checkout().?;
    try t.expect(still == old);
    still.release();
    provider.path = next.path();
    pool.opt.nsid = 7;
    try pool.move();
    try t.expectEqual(3, provider.released);
    const live = pool.checkout().?;
    defer live.release();
    try t.expect(live != old);
    try t.expectEqual(7, live.ns.nsid);
    var dst: [4096]u8 = undefined;
    try Pool.direct(old).readAt(&dst, 0);
    try t.expectEqualSlices(u8, &data, &dst);
    try t.expectEqual(1, first.reads.load(.acquire));
}

test "expired writer send budget blocks inline and split writes even with an idle queue" {
    var backing: [16384]u8 = @splat(1);
    const target = try Target.start(t.allocator, &backing, .{});
    defer target.stop();
    var source = Source{ .list = &.{target.path()} };
    var opt = options;
    opt.max_bytes = 4096;
    var pool = try Pool.open(t.allocator, source.paths(), opt);
    defer pool.deinit();
    pool.write_timeout_ms = 0;
    const bytes: [16384]u8 = @splat(2);
    try t.expectError(error.Timeout, pool.device().writeAt(&bytes, 0));
    const s = pool.checkout().?;
    defer s.release();
    var ticket: @import("queue.zig").Ticket = undefined;
    s.issueWrite(&ticket, 0, bytes[0..4096], 0);
    try t.expect(ticket.wait().? == error.PathLost);
    try t.expectEqual(0, target.writes.load(.acquire));
}
