//! Zig gives the same contract imported through two module paths distinct
//! type identities. Bridge those types without casting vtables or payloads.
const block = @import("blockdev.zig");

/// Adapt a parent module's device. Pass bind(@import("blockdev.zig"), &dev).
/// Keep dev at a stable address as long as any snapshot or file handle uses it.
pub fn bind(comptime shared: type, dev: *const shared.BlockDev) block.BlockDev {
    const Adapter = struct {
        fn original(ctx: *anyopaque) *const shared.BlockDev {
            return @ptrCast(@alignCast(ctx));
        }
        fn read(ctx: *anyopaque, dst: []u8, off: u64) block.Error!void {
            return original(ctx).readAt(dst, off);
        }
        fn write(ctx: *anyopaque, src: []const u8, off: u64) block.Error!void {
            return original(ctx).writeAt(src, off);
        }
        fn flush(ctx: *anyopaque) block.Error!void {
            return original(ctx).flush();
        }
        fn batch(ctx: *anyopaque, ranges: []block.Range) block.Error!void {
            var buf: [64]shared.Range = undefined;
            var left = ranges;
            var failed = false;
            while (left.len != 0) {
                const n = @min(buf.len, left.len);
                for (buf[0..n], left[0..n]) |*out, in| out.* = .{ .dst = in.dst, .off = in.off };
                original(ctx).readBatch(buf[0..n]) catch |err| {
                    failed = true;
                    if (err != error.Io) for (buf[0..n]) |*r| {
                        r.status = err;
                    };
                };
                for (left[0..n], buf[0..n]) |*out, in| out.status = in.status;
                left = left[n..];
            }
            if (failed) return error.Io;
        }
    };
    return .{
        .ctx = @ptrCast(@constCast(dev)),
        .lba_bytes = dev.lba_bytes,
        .capacity_bytes = dev.capacity_bytes,
        .vtable = &.{ .readAt = Adapter.read, .writeAt = Adapter.write, .readBatch = Adapter.batch, .flush = Adapter.flush },
    };
}

test "adapter forwards all contract operations and batch statuses" {
    const t = @import("std").testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var d = try @import("blockdev_file.zig").create(t.io, tmp.dir, "ns", 4096, 512);
    defer d.close();
    const original = d.dev();
    const dev = bind(block, &original);
    var bytes: [512]u8 = @splat(1);
    try dev.writeAt(&bytes, 0);
    try dev.flush();
    try dev.readAt(&bytes, 512);
    try t.expectEqual(0, bytes[0]);
    var ranges = [_]block.Range{ .{ .off = 1, .dst = &bytes }, .{ .off = 0, .dst = &bytes } };
    try t.expectError(error.Io, dev.readBatch(&ranges));
    try t.expect(ranges[0].status.? == error.Unaligned and ranges[1].status == null);
    try t.expectEqual(1, bytes[0]);
}
