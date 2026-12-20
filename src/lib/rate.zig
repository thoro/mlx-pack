//! One token bucket for the process's file payloads. Control traffic (in
//! particular pin renewal) must never queue behind a throttled transfer.
const std = @import("std");
const block = @import("blockdev.zig");
const io = std.Io.Threaded.global_single_threaded.io();
const second = std.time.ns_per_s;

const Bucket = struct {
    bytes_per_s: u64,
    burst: usize,
    last: i96,
    // Keep fractional bytes as byte-nanoseconds. Even a full bucket fits u64.
    credit: u64,

    fn init(mib: u32, now: i96) Bucket {
        const rate = @as(u64, mib) << 20;
        const burst: usize = @min(rate / 8, 1 << 20);
        return .{ .bytes_per_s = rate, .burst = burst, .last = now, .credit = burst * second };
    }

    // Debit only on success. A late wakeup cannot accumulate extra bursts.
    fn delay(b: *Bucket, bytes: usize, now: i96) u64 {
        const elapsed: u64 = @intCast(now - b.last);
        b.last = now;
        b.credit = @min(b.burst * second, b.credit +| elapsed *| b.bytes_per_s);
        const cost = bytes * second;
        if (b.credit < cost) return std.math.divCeil(u64, cost - b.credit, b.bytes_per_s) catch unreachable;
        b.credit -= cost;
        return 0;
    }
};

var bucket = Bucket.init(0, 0);
var lock: std.Io.Mutex = .init;

fn time() i96 {
    return std.Io.Timestamp.now(io, .awake).nanoseconds;
}

/// Set the rate once at startup, before publishing any file handles. Zero is unlimited.
pub fn configure(mib: u32) void {
    bucket = Bucket.init(mib, time());
}

/// Reserve up to one burst and return the number of bytes to issue now.
/// A whole burst is always a multiple of the source and device alignments.
pub fn admit(remaining: usize) usize {
    if (bucket.burst == 0) return remaining;
    const bytes = @min(remaining, bucket.burst);
    // Serialize admission, including sleeps, and release before any I/O.
    lock.lockUncancelable(io);
    defer lock.unlock(io);
    while (true) {
        const ns = bucket.delay(bytes, time());
        if (ns == 0) return bytes;
        io.sleep(.fromNanoseconds(ns), .awake) catch continue;
    }
}

/// Charge actual aligned bytes. Split even a single large pread into bounded requests.
pub fn readAt(dev: block.BlockDev, dst: []u8, off: u64) block.Error!void {
    if (bucket.burst == 0) return dev.readAt(dst, off);
    var pos: usize = 0;
    while (pos < dst.len) {
        const n = admit(dst.len - pos);
        try dev.readAt(dst[pos..][0..n], off + pos);
        pos += n;
    }
}

/// Preserve individual range errors and the original unthrottled batch path.
pub fn readBatch(dev: block.BlockDev, ranges: []block.Range) block.Error!void {
    if (bucket.burst == 0) return dev.readBatch(ranges);
    var failed = false;
    for (ranges) |*r| {
        r.status = null;
        readAt(dev, r.dst, r.off) catch |err| {
            r.status = err;
            failed = true;
        };
    }
    if (failed) return error.Io;
}

test "read budget caps idle credit and rounds fractional waits up" {
    const t = std.testing;
    var b = Bucket.init(3, 0);
    try t.expectEqual(0, b.delay(b.burst, 0));
    try t.expectEqual(318, b.delay(1, 0));
    try t.expectEqual(1, b.delay(1, 317));
    try t.expectEqual(0, b.delay(1, 318));
    try t.expectEqual(0, b.delay(b.burst, 100 * second));
    try t.expectEqual(second / 8, b.delay(b.burst, 100 * second));
    var fast = Bucket.init(std.math.maxInt(u32), 0);
    try t.expectEqual(1 << 20, fast.burst);
    try t.expectEqual(0, fast.delay(fast.burst, 100 * second));
    try t.expect(fast.delay(4096, 100 * second) > 0);
}
