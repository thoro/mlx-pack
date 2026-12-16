//! Test device. Set fault between calls to fail the next matching operation.
const std = @import("std");
const Io = std.Io;
const block = @import("blockdev.zig");
const Device = @This();

io: Io,
file: Io.File,
lba: u32,
capacity: u64,
mutex: Io.Mutex = .init,
fault: ?Fault = null,
batches: usize = 0,

pub const Fault = struct {
    op: enum { read, write, flush },
    off: ?u64 = null,
    skip: usize = 0,
    /// Write only this prefix, then return Io.
    prefix: usize = 0,
    /// Instead of failing, corrupt a byte on a successful read.
    corrupt: bool = false,
};

/// Truncate a scratch file and present a sparse namespace.
pub fn create(io: Io, dir: Io.Dir, name: []const u8, capacity: u64, lba: u32) !Device {
    if (lba == 0 or capacity % lba != 0) return error.Unaligned;
    const file = try dir.createFile(io, name, .{ .read = true });
    errdefer file.close(io);
    try file.setLength(io, capacity);
    return .{ .io = io, .file = file, .capacity = capacity, .lba = lba };
}

/// Close after all outstanding operations finish.
pub fn close(self: *Device) void {
    self.file.close(self.io);
}

/// The device must remain at a stable address for the lifetime of the handle.
pub fn dev(self: *Device) block.BlockDev {
    return .{
        .ctx = self,
        .lba_bytes = self.lba,
        .capacity_bytes = self.capacity,
        .vtable = &.{ .readAt = read, .writeAt = write, .flush = flush, .readBatch = batch },
    };
}

fn check(self: *Device, off: u64, len: usize) block.Error!void {
    if (len % self.lba != 0 or off % self.lba != 0) return error.Unaligned;
    if (off > self.capacity or len > self.capacity - off) return error.OutOfRange;
}

fn takeFault(self: *Device, op: @FieldType(Fault, "op"), off: u64) ?Fault {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    const f = self.fault orelse return null;
    if (f.op != op or (f.off != null and f.off.? != off)) return null;
    if (f.skip != 0) {
        self.fault.?.skip -= 1;
        return null;
    }
    self.fault = null;
    return f;
}

fn read(ctx: *anyopaque, dst: []u8, off: u64) block.Error!void {
    const self: *Device = @ptrCast(@alignCast(ctx));
    try self.check(off, dst.len);
    const fault = self.takeFault(.read, off);
    if (fault != null and !fault.?.corrupt) return error.Io;
    const n = self.file.readPositionalAll(self.io, dst, off) catch return error.Io;
    if (n != dst.len) return error.Io;
    if (fault != null and n > 0) dst[0] ^= 1;
}

fn write(ctx: *anyopaque, src: []const u8, off: u64) block.Error!void {
    const self: *Device = @ptrCast(@alignCast(ctx));
    try self.check(off, src.len);
    if (self.takeFault(.write, off)) |f| {
        self.file.writePositionalAll(self.io, src[0..@min(src.len, f.prefix)], off) catch return error.Io;
        return error.Io;
    }
    self.file.writePositionalAll(self.io, src, off) catch return error.Io;
}

fn flush(ctx: *anyopaque) block.Error!void {
    const self: *Device = @ptrCast(@alignCast(ctx));
    if (self.takeFault(.flush, 0) != null) return error.Io;
    self.file.sync(self.io) catch return error.Io;
}

fn batch(ctx: *anyopaque, ranges: []block.Range) block.Error!void {
    const self: *Device = @ptrCast(@alignCast(ctx));
    self.mutex.lockUncancelable(self.io);
    self.batches += 1;
    self.mutex.unlock(self.io);
    var failed = false;
    for (ranges) |*r| {
        r.status = null;
        read(ctx, r.dst, r.off) catch |err| {
            r.status = err;
            failed = true;
        };
    }
    if (failed) return error.Io;
}

test "device enforces the contract and reports each fault" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var d = try create(t.io, tmp.dir, "ns", 1024, 512);
    defer d.close();
    const b = d.dev();
    var data: [512]u8 = @splat(7);
    try t.expectError(error.Unaligned, b.writeAt(&data, 1));
    try t.expectError(error.OutOfRange, b.readAt(&data, 1024));
    d.fault = .{ .op = .write, .prefix = 3 };
    try t.expectError(error.Io, b.writeAt(&data, 0));
    d.fault = .{ .op = .read, .off = 512 };
    var rs = [_]block.Range{ .{ .dst = &data, .off = 512 }, .{ .dst = &data, .off = 0 } };
    try t.expectError(error.Io, b.readBatch(&rs));
    try t.expect(rs[0].status.? == error.Io and rs[1].status == null);
    try t.expectEqualSlices(u8, &.{ 7, 7, 7, 0 }, data[0..4]);
    d.fault = .{ .op = .flush };
    try t.expectError(error.Io, b.flush());
    try b.flush();
}
