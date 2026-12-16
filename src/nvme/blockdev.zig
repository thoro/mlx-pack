//! Thread-safe BlockDev adapter. The caller supplies the contract module to
//! preserve Zig type identity across the application and standalone test roots.
const std = @import("std");
const ctrl = @import("controller.zig");
const net = @import("net.zig");
const io = @import("queue.zig");
pub const Path = ctrl.Path;
pub const Options = ctrl.Options;

pub const Paths = struct {
    ctx: *anyopaque,
    current: *const fn (*anyopaque) []const Path,
    // Optional unpin hook, e.g. release a config snapshot after a reload.
    release: ?*const fn (*anyopaque, []const Path) void = null,
};

fn fingerprint(p: Path) u64 {
    var hash = std.hash.Wyhash.init(p.port);
    hash.update(p.address);
    hash.update(p.subnqn);
    return hash.final();
}

/// Bind the adapter to the caller's @import("blockdev.zig") contract.
pub fn Pool(comptime dev: type) type {
    return struct {
        const Self = @This();
        allocator: std.mem.Allocator,
        paths: Paths,
        opt: Options,
        ns: ctrl.Namespace,
        lock: net.Mutex = .{},
        current: ?*io.Session = null,
        previous: ?u64 = null,

        /// Connect to the first usable path. Keep the path provider, host NQN
        /// and thread-safe allocator alive until deinit. Do not copy a live pool.
        pub fn open(a: std.mem.Allocator, paths: Paths, opt: Options) !Self {
            if (opt.depth == 0 or opt.queues == 0 or opt.timeout_ms == 0 or opt.max_bytes == 0 or
                opt.nsid == 0 or opt.nsid == 0xffffffff) return error.InvalidOptions;
            var pool = Self{ .allocator = a, .paths = paths, .opt = opt, .ns = undefined };
            const first = try pool.connect();
            pool.ns = first.ns;
            pool.current = first;
            return pool;
        }

        /// Join the workers once all BlockDev calls have returned.
        pub fn deinit(self: *Self) void {
            if (self.current) |s| s.release();
            self.lock.deinit();
        }

        /// Borrow a BlockDev for this pool's lifetime.
        pub fn device(self: *Self) dev.BlockDev {
            return .{ .ctx = self, .vtable = &vtable, .lba_bytes = self.ns.lba_bytes, .capacity_bytes = self.ns.capacity_bytes };
        }

        fn connect(self: *Self) !*io.Session {
            const paths = self.paths.current(self.paths.ctx);
            defer if (self.paths.release) |release| release(self.paths.ctx, paths);
            // Prefer a different path after failure but allow the same target
            // to recover when it is the only one in the current snapshot.
            for ([_]bool{ false, true }) |same| {
                for (paths) |path| {
                    const key = fingerprint(path);
                    if ((self.previous == key) != same) continue;
                    const s = io.Session.open(self.allocator, path, self.opt) catch |err| switch (err) {
                        error.OutOfMemory => return err,
                        else => continue,
                    };
                    if (self.previous != null and (s.ns.capacity_bytes != self.ns.capacity_bytes or
                        s.ns.lba_bytes != self.ns.lba_bytes))
                    {
                        s.release();
                        continue;
                    }
                    self.previous = key;
                    return s;
                }
            }
            return error.PathLost;
        }

        // Serialize replacement, but never hold the pool lock during data I/O.
        fn acquire(self: *Self) dev.Error!*io.Session {
            self.lock.lock();
            defer self.lock.unlock();
            if (self.current) |s| {
                if (s.lost()) {
                    self.current = null;
                    s.release();
                }
            }
            if (self.current == null) self.current = self.connect() catch return error.PathLost;
            self.current.?.retain();
            return self.current.?;
        }

        fn validate(self: *Self, off: u64, size: usize) dev.Error!void {
            const ns = self.ns;
            if (off % ns.lba_bytes != 0 or size % ns.lba_bytes != 0) return error.Unaligned;
            if (off > ns.capacity_bytes or size > ns.capacity_bytes - off) return error.OutOfRange;
        }

        fn readAt(ctx: *anyopaque, dst: []u8, off: u64) dev.Error!void {
            var ranges = [_]dev.Range{.{ .off = off, .dst = dst }};
            readBatch(ctx, &ranges) catch return ranges[0].status orelse error.Io;
        }

        fn collect(t: *io.Ticket, ranges: []dev.Range) void {
            if (t.wait()) |err| {
                const r = &ranges[t.range];
                if (r.status == null or r.status.? == error.PathLost) r.status = err;
            }
        }

        fn pass(self: *Self, ranges: []dev.Range, retry: bool) bool {
            const s = self.acquire() catch {
                if (retry) return false;
                for (ranges) |*r| {
                    if (r.status == null and r.dst.len > 0) r.status = error.PathLost;
                }
                return false;
            };
            defer s.release();
            // The ring bounds scratch memory independently of batch size.
            // A single range uses a stack ticket and no heap allocation.
            var one: [1]io.Ticket = undefined;
            const n = @min(ranges.len, s.queues.len * s.depth);
            const tickets: []io.Ticket = if (n <= 1) &one else self.allocator.alloc(io.Ticket, n) catch &one;
            defer if (tickets.len > 1) self.allocator.free(tickets);
            var count: usize = 0;
            for (ranges, 0..) |*r, i| {
                if (retry) {
                    if (r.status == null or r.status.? != error.PathLost) continue;
                    r.status = null;
                }
                if (r.status != null) continue;
                var pos: usize = 0;
                while (pos < r.dst.len) {
                    const ticket = &tickets[count % tickets.len];
                    if (count >= tickets.len) collect(ticket, ranges);
                    const end = pos + @min(s.limit, r.dst.len - pos);
                    s.issue(ticket, i, r.off + pos, r.dst[pos..end], &.{});
                    count += 1;
                    pos = end;
                }
            }
            for (tickets[0..@min(count, tickets.len)]) |*ticket| collect(ticket, ranges);
            return true;
        }

        fn readBatch(ctx: *anyopaque, ranges: []dev.Range) dev.Error!void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            var work = false;
            for (ranges) |*r| {
                r.status = null;
                self.validate(r.off, r.dst.len) catch |err| {
                    r.status = err;
                    continue;
                };
                work = work or r.dst.len != 0;
            }
            if (work and self.pass(ranges, false)) {
                for (ranges) |r| if (r.status != null and r.status.? == error.PathLost) {
                    _ = self.pass(ranges, true);
                    break;
                };
            }
            for (ranges) |r| if (r.status != null) return error.Io;
        }

        fn writeAt(ctx: *anyopaque, src: []const u8, off: u64) dev.Error!void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            try self.validate(off, src.len);
            if (src.len != 0) try self.writeOrFlush(src, off);
        }

        fn flush(ctx: *anyopaque) dev.Error!void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            try self.writeOrFlush(&.{}, 0);
        }

        fn writeOrFlush(self: *Self, src: []const u8, off: u64) dev.Error!void {
            const s = try self.acquire();
            defer s.release();
            var pos: usize = 0;
            while (true) {
                const end = pos + @min(s.limit, src.len - pos);
                var t: io.Ticket = undefined;
                s.issue(&t, 0, off + pos, &.{}, src[pos..end]);
                if (t.wait()) |err| {
                    // A lost completion leaves the write outcome unknown.
                    // Reconnect for future calls, never replay the write.
                    if (err == error.PathLost) {
                        const next = try self.acquire();
                        next.release();
                    }
                    return err;
                }
                if (end == src.len) return;
                pos = end;
            }
        }

        const vtable: dev.BlockDev.VTable = .{
            .readAt = readAt,
            .writeAt = writeAt,
            .readBatch = readBatch,
            .flush = flush,
        };
    };
}
