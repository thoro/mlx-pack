//! Each worker owns a fixed stripe of a file and one reusable buffer.
//! Only the caller consumes completed buffers, strictly in file order.
const std = @import("std");
const rate = @import("rate.zig");
const disk = @import("format.zig");
const Lease = @import("lease.zig").Lease;
const BlockDev = @import("blockdev.zig").BlockDev;
const Transfer = @This();
const Io = std.Io;
const thread_io = Io.Threaded.global_single_threaded.io();
const chunk = 1 << 20;
const depth = 4;
pub const buffer_size = depth * chunk;

pub const Progress = struct {
    pub const Phase = enum { begin, write, readback };
    ctx: *anyopaque,
    // Total source bytes at begin, then completed bytes per chunk.
    update: *const fn (*anyopaque, Phase, u64) anyerror!void,
};

pub const Input = union(enum) { bytes: []const u8, local: @import("source.zig").Reader };

dev: BlockDev,
offset: u64,
length: u64,
guard: ?*const Lease = null,
progress: ?Progress = null,
input: ?Input = null,
cache: ?struct { file: Io.File, io: Io } = null,
sha256: ?*@import("sha256.zig") = null,

// The first error stops submission. Already issued operations retain their
// buffers and file descriptors until the last worker has been joined.
failure: std.atomic.Value(u16) = .init(0),

fn cancel(t: *Transfer, err: anyerror) void {
    _ = t.failure.cmpxchgStrong(0, @intFromError(err), .release, .monotonic);
}

fn check(t: *const Transfer) !void {
    const code = t.failure.load(.acquire);
    if (code != 0) return @errorFromInt(code);
}

// Never sleep on the send budget after checking the lease. A retry of
// unpublished data must reserve fresh credit and pass the same checks.
fn write(t: *Transfer, buf: []const u8, off: u64) !void {
    var pos: usize = 0;
    while (pos < buf.len) {
        const n = rate.admit(buf.len - pos);
        try t.check();
        try t.guard.?.write(buf[pos..][0..n], off + pos);
        pos += n;
    }
}

fn copy(t: *Transfer, buf: []u8, off: u64) !void {
    try t.check();
    const n = @min(chunk, t.length - off);
    const aligned = buf[0..std.mem.alignForward(usize, n, t.dev.lba_bytes)];
    const data = buf[0..n];
    if (t.input) |input| {
        switch (input) {
            .bytes => |b| @memcpy(data, b[off..][0..n]),
            .local => |s| _ = try s.read(buf[0..chunk], off),
        }
        @memset(aligned[n..], 0);
        t.write(aligned, t.offset + off) catch |err| {
            if (err != error.PathLost) return err;
            try t.write(aligned, t.offset + off);
        };
    } else {
        if (t.guard) |guard| try guard.check();
        try rate.readAt(t.dev, aligned, t.offset + off);
        if (t.cache) |out| {
            try t.check();
            try out.file.writePositionalAll(out.io, data, off);
        }
    }
}

const Worker = struct {
    buf: []u8,
    ready: Io.Event = .unset,
    consumed: Io.Event = .unset,
    thread: std.Thread = undefined,

    fn run(w: *Worker, t: *Transfer, start: u64) void {
        var off = start;
        while (off < t.length) : (off += buffer_size) {
            t.copy(w.buf, off) catch |err| {
                t.cancel(err);
                w.ready.set(thread_io);
                return;
            };
            w.ready.set(thread_io);
            w.consumed.waitUncancelable(thread_io);
            w.consumed.reset();
        }
    }
};

/// Stream one file and return the CRC of the unpadded bytes. On errors
/// drain all workers before returning, including partial startup failures.
pub fn run(t: *Transfer, buf: []u8) !u32 {
    var workers: [depth]Worker = undefined;
    var started: usize = 0;
    defer {
        t.cancel(error.Canceled);
        for (workers[0..started]) |*w| w.consumed.set(thread_io);
        for (workers[0..started]) |*w| w.thread.join();
    }
    // Avoid thread startup for small files.
    if (t.length > chunk) {
        while (started < depth and started * chunk < t.length) : (started += 1) {
            const start = started * chunk;
            const w = &workers[started];
            w.* = .{ .buf = buf[start..][0..chunk] };
            w.thread = try std.Thread.spawn(.{}, Worker.run, .{ w, t, start });
        }
    }
    var crc = disk.Crc.init();
    var off: u64 = 0;
    while (off < t.length) : (off += chunk) {
        const w = &workers[off / chunk % depth];
        if (started == 0) {
            try t.copy(buf, off);
        } else {
            w.ready.waitUncancelable(thread_io);
            w.ready.reset();
            try t.check();
        }
        const data = if (started == 0) buf else w.buf;
        const n = @min(chunk, t.length - off);
        crc.update(data[0..n]);
        if (t.sha256) |sha| sha.update(data[0..n]);
        if (t.progress) |p| try p.update(p.ctx, if (t.input != null) .write else .readback, n);
        if (started != 0) w.consumed.set(thread_io);
    }
    return crc.final();
}
