//! Thread-safe BlockDev adapter. The caller supplies the contract module to
//! preserve Zig type identity across the application and standalone test roots.
const std = @import("std");
const ctrl = @import("controller.zig");
const net = @import("net.zig");
const io = @import("queue.zig");
pub const Path = ctrl.Path;
pub const Options = ctrl.Options;
pub const Namespace = ctrl.Namespace;
pub const Session = io.Session;
pub const discovery = @import("discovery.zig");
pub const Controller = ctrl.Controller;

pub const Paths = struct {
    ctx: *anyopaque,
    current: *const fn (*anyopaque) []const Path,
    // Optional unpin hook, e.g. release a config snapshot after a reload.
    release: ?*const fn (*anyopaque, []const Path) void = null,
};

fn fingerprint(p: Path, nsid: u32) u64 {
    var hash = std.hash.Wyhash.init(@as(u64, nsid) << 16 | p.port);
    hash.update(p.address);
    hash.update(&.{0});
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
        validator: ?Validator,
        connecting: net.Mutex = .{},
        lock: net.Mutex = .{},
        current: ?*io.Session = null,
        previous: ?u64 = null,
        // Optional absolute send budget per writeAt, including reconnect,
        // queue credits, MDTS splits and the last byte of every R2T.
        write_timeout_ms: ?u32 = null,
        // Called with paths.ctx before replaying a lost range. The pool
        // lock is free so the caller can wait for bandwidth.
        before_read_retry: ?*const fn (*anyopaque, u64, usize) void = null,

        /// Connect to the first usable path. Keep the path provider, host NQN
        /// and thread-safe allocator alive until deinit. Do not copy a live pool.
        pub fn open(a: std.mem.Allocator, paths: Paths, opt: Options) !Self {
            return openValidated(a, paths, opt, null);
        }

        pub const Validator = *const fn (*anyopaque, Path, Namespace, dev.BlockDev) anyerror!void;

        /// Check each candidate, including the first, before publication. The
        /// hook receives paths.ctx and a borrowed, single-session device. Use
        /// only that device for I/O. Return an error to try the next path.
        pub fn openValidated(a: std.mem.Allocator, paths: Paths, opt: Options, validator: ?Validator) !Self {
            var pool = try init(a, paths, opt, validator);
            pool.current = try pool.connect();
            return pool;
        }

        /// Configure a disconnected pool. Use reconnect for the first pass.
        /// The namespace and device() are available only after it succeeds.
        pub fn init(a: std.mem.Allocator, paths: Paths, opt: Options, validator: ?Validator) !Self {
            if (opt.depth == 0 or opt.queues == 0 or opt.timeout_ms == 0 or opt.max_bytes == 0 or
                opt.nsid == 0 or opt.nsid == 0xffffffff or !opt.validHost()) return error.InvalidOptions;
            return .{ .allocator = a, .paths = paths, .opt = opt, .ns = undefined, .validator = validator };
        }

        /// Join the workers once all BlockDev calls have returned.
        pub fn deinit(self: *Self) void {
            if (self.current) |s| s.release();
            self.lock.deinit();
            self.connecting.deinit();
        }

        /// Borrow a BlockDev for this pool's lifetime.
        pub fn device(self: *Self) dev.BlockDev {
            return Adapter(Self).device(self);
        }

        /// Bind I/O to one retained session, without reconnect or replay.
        pub fn direct(s: *Session) dev.BlockDev {
            return Adapter(Session).device(s);
        }

        fn connect(self: *Self) !*io.Session {
            const paths = self.paths.current(self.paths.ctx);
            defer if (self.paths.release) |release| release(self.paths.ctx, paths);
            // Prefer a different path after failure but allow the same target
            // to recover when it is the only one in the current snapshot.
            for ([_]bool{ false, true }) |same| {
                for (paths) |path| {
                    const key = fingerprint(path, self.opt.nsid);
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
                    if (self.validator) |check| {
                        check(self.paths.ctx, path, s.ns, direct(s)) catch |err| {
                            s.release();
                            if (err == error.OutOfMemory) return err;
                            continue;
                        };
                    }
                    if (self.previous == null) self.ns = s.ns;
                    self.previous = key;
                    return s;
                }
            }
            return error.PathLost;
        }

        /// Retain the current session without waiting for a replacement.
        /// Pair success with release after the last use of direct().
        pub fn checkout(self: *Self) ?*Session {
            self.lock.lock();
            defer self.lock.unlock();
            const s = self.current orelse return null;
            if (s.lost()) return null;
            s.retain();
            return s;
        }

        /// Run one ordered pass through the paths if the session was lost.
        /// Only the connector is serialized across network I/O and validation.
        pub fn reconnect(self: *Self) !void {
            try self.replace(false);
        }

        /// Validate a replacement while checkouts can still use the old
        /// session. Existing borrowers retain their queues through release.
        pub fn move(self: *Self) !void {
            try self.replace(true);
        }

        fn replace(self: *Self, planned: bool) !void {
            self.connecting.lock();
            defer self.connecting.unlock();
            self.lock.lock();
            const old = self.current;
            if (!planned and old != null and !old.?.lost()) {
                self.lock.unlock();
                return;
            }
            if (!planned) self.current = null;
            self.lock.unlock();
            if (!planned) if (old) |s| s.release();
            const next = try self.connect();
            self.lock.lock();
            self.current = next;
            self.lock.unlock();
            if (planned) if (old) |s| s.release();
        }

        fn acquire(self: *Self) dev.Error!*Session {
            if (self.checkout()) |s| return s;
            self.reconnect() catch return error.PathLost;
            return self.checkout() orelse error.PathLost;
        }

        // Both views share the same bounds checks, ticket ring and write path.
        fn Adapter(comptime T: type) type {
            return struct {
                fn device(ctx: *T) dev.BlockDev {
                    return .{ .ctx = ctx, .vtable = &vtable, .lba_bytes = ctx.ns.lba_bytes, .capacity_bytes = ctx.ns.capacity_bytes };
                }

                fn get(ctx: *T) dev.Error!*Session {
                    if (T == Self) return ctx.acquire();
                    ctx.retain();
                    return ctx;
                }

                fn validate(self: *T, off: u64, size: usize) dev.Error!void {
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

                fn pass(self: *T, ranges: []dev.Range, retry: bool) bool {
                    const s = get(self) catch {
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
                            if (T == Self) {
                                if (self.before_read_retry) |before| before(self.paths.ctx, r.off, r.dst.len);
                            }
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
                    const self: *T = @ptrCast(@alignCast(ctx));
                    var work = false;
                    for (ranges) |*r| {
                        r.status = null;
                        validate(self, r.off, r.dst.len) catch |err| {
                            r.status = err;
                            continue;
                        };
                        work = work or r.dst.len != 0;
                    }
                    if (work and pass(self, ranges, false) and T == Self) {
                        for (ranges) |r| if (r.status != null and r.status.? == error.PathLost) {
                            _ = pass(self, ranges, true);
                            break;
                        };
                    }
                    for (ranges) |r| if (r.status != null) return error.Io;
                }

                fn writeAt(ctx: *anyopaque, src: []const u8, off: u64) dev.Error!void {
                    const self: *T = @ptrCast(@alignCast(ctx));
                    try validate(self, off, src.len);
                    if (src.len != 0) try writeOrFlush(self, src, off);
                }

                fn flush(ctx: *anyopaque) dev.Error!void {
                    const self: *T = @ptrCast(@alignCast(ctx));
                    try writeOrFlush(self, &.{}, 0);
                }

                fn writeOrFlush(self: *T, src: []const u8, off: u64) dev.Error!void {
                    const until = if (T == Self and self.write_timeout_ms != null)
                        net.until(self.write_timeout_ms.?)
                    else
                        std.math.maxInt(u64);
                    const s = try get(self);
                    defer s.release();
                    var pos: usize = 0;
                    while (true) {
                        const end = pos + @min(s.limit, src.len - pos);
                        var t: io.Ticket = undefined;
                        if (net.now() >= until) return error.Timeout;
                        s.issueWrite(&t, off + pos, src[pos..end], until);
                        if (t.wait()) |err| {
                            // A lost completion leaves the write outcome unknown.
                            // Reconnect for future calls, never replay the write.
                            if (T == Self and err == error.PathLost) {
                                const next = try get(self);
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
    };
}
