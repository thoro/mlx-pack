//! The contract between the NVMe client (src/nvme/) and the pack library (src/lib/): a block device both sides use.
//! Offsets and lengths are byte values that must be multiples of `lba_bytes`. Every call is thread-safe.

const std = @import("std");

pub const Error = error{ Io, Timeout, PathLost, Unaligned, OutOfRange, ReadOnly, Closed };

/// One range of a batch read: `dst.len` bytes at byte offset `off`. `status` is set per range.
pub const Range = struct {
    dst: []u8,
    off: u64,
    status: ?Error = null,
};

pub const BlockDev = struct {
    ctx: *anyopaque,
    vtable: *const VTable,
    lba_bytes: u32,
    capacity_bytes: u64,

    pub const VTable = struct {
        readAt: *const fn (ctx: *anyopaque, dst: []u8, off: u64) Error!void,
        writeAt: *const fn (ctx: *anyopaque, src: []const u8, off: u64) Error!void,
        /// Issues every range, waits for all; returns error.Io when any range failed (see each `status`).
        readBatch: *const fn (ctx: *anyopaque, ranges: []Range) Error!void,
        flush: *const fn (ctx: *anyopaque) Error!void,
    };

    pub fn readAt(self: BlockDev, dst: []u8, off: u64) Error!void {
        return self.vtable.readAt(self.ctx, dst, off);
    }
    pub fn writeAt(self: BlockDev, src: []const u8, off: u64) Error!void {
        return self.vtable.writeAt(self.ctx, src, off);
    }
    pub fn readBatch(self: BlockDev, ranges: []Range) Error!void {
        return self.vtable.readBatch(self.ctx, ranges);
    }
    pub fn flush(self: BlockDev) Error!void {
        return self.vtable.flush(self.ctx);
    }
};
