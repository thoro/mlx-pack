//! Run with zig run src/nvme/bench.zig -lc -O ReleaseFast.
//! Measure a fixed window on the same queues and ticket API used by BlockDev.
const std = @import("std");
const net = @import("net.zig");
const io = @import("queue.zig");
const emu = @import("emu_target.zig");
const a = std.heap.c_allocator;
const mib = 1024 * 1024;

const Slot = struct {
    ticket: io.Ticket,
    started: u64,
    off: u64,
};

fn run(target: *emu.Target, size: usize, depth: u16, count: usize) !void {
    const slots = try a.alloc(Slot, depth);
    defer a.free(slots);
    const data = try a.alloc(u8, size * depth);
    defer a.free(data);
    const latency = try a.alloc(u64, count);
    defer a.free(latency);
    const s = try io.Session.open(a, target.path(), .{
        .host_id = @splat(1),
        .host_nqn = "nqn.2026-01.test:benchmark",
        .queues = 4,
        .depth = depth / 4,
        .kato_ms = 0,
    });
    defer s.release();
    if (s.queues.len != 4 or s.depth * 4 != depth or size > s.limit) return error.BadNegotiation;
    var rng = std.Random.DefaultPrng.init(12345);
    const blocks = target.backing.len / size;
    var duration: u64 = 0;
    for ([_]usize{ @as(usize, depth) * 4, count }) |n| {
        // Warm up, then time a complete fill, steady state and drain. Retire
        // in issue order so latency includes waiting behind earlier commands.
        const start = net.now();
        var failed = false;
        for (0..n + depth) |i| {
            const index = i % depth;
            const slot = &slots[index];
            if (i >= depth) {
                if (slot.ticket.wait() != null) failed = true;
                latency[i - depth] = net.now() - slot.started;
            }
            if (i < n) {
                const block = if (size == 4096) rng.random().uintLessThan(usize, blocks) else i % blocks;
                slot.off = block * size;
                slot.started = net.now();
                s.issue(&slot.ticket, index, slot.off, data[index * size ..][0..size], &.{});
            }
        }
        duration = net.now() - start;
        if (failed) return error.ReadFailed;
        for (slots, 0..) |slot, index| {
            if (!std.mem.eql(u8, target.backing[slot.off..][0..size], data[index * size ..][0..size])) return error.DataMismatch;
        }
    }
    std.mem.sortUnstable(u64, latency, {}, std.sort.asc(u64));
    var total: u64 = 0;
    for (latency) |ns| total += ns;
    const seconds = @as(f64, @floatFromInt(duration)) / std.time.ns_per_s;
    const iops = @as(f64, @floatFromInt(count)) / seconds;
    std.debug.print("{d} KiB {s}, QD {d}, 4 queues, {d} reads in {d:.3} s, {d:.1} MiB/s, {d:.0} IOPS, latency us mean {d:.1} p50 {d:.1} p99 {d:.1}\n", .{
        size / 1024,                                if (size == 4096) "random" else "sequential", depth,                                                                  count,                                              seconds,
        iops * @as(f64, @floatFromInt(size)) / mib, iops,                                         @as(f64, @floatFromInt(total)) / @as(f64, @floatFromInt(count)) / 1000, @as(f64, @floatFromInt(latency[count / 2])) / 1000, @as(f64, @floatFromInt(latency[count * 99 / 100])) / 1000,
    });
}

/// Benchmark both workloads on an in-process 128 MiB loopback namespace.
pub fn main() !void {
    const backing = try a.alloc(u8, 128 * mib);
    defer a.free(backing);
    var rng = std.Random.DefaultPrng.init(789);
    rng.random().bytes(backing);
    const target = try emu.Target.start(a, backing, .{ .ana = false });
    defer target.stop();
    try run(target, mib, 32, 4096);
    try run(target, 4096, 64, 262144);
}
