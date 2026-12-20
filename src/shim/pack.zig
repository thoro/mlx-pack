//! Shared by sync and the preload reader. Keep the session, host and Io
//! alive until all users have released their handles.
const std = @import("std");
pub const lib = @import("lib");
pub const nvme = @import("nvme");
const Library = lib.Library;
const lease = Library.lease;
const a = std.heap.c_allocator;

pub const index_name = ".mlx-pack-index";
pub const Key = struct { dev: u64, ino: u64 };
pub const Entry = struct {
    key: Key,
    target: []const u8,
    uuid: lib.disk.Uuid,
    pack: []const u8,
    ref: lib.disk.PackRef,
    path: []const u8,
};
pub const Index = struct { version: u32, entries: []const Entry };

// Local metadata is available offline. Only a successful pool checkout
// authorizes access to file, populated by the first validated candidate.
pub const Remote = struct {
    session: *Session,
    name: [:0]const u8,
    entry: Entry,
    size: u64,
    file: Library.File = undefined,
};

/// Return the path shared by the sync command and preload reader.
pub fn configPath() ![]const u8 {
    return std.mem.span(std.c.getenv("MLX_PACK_CONFIG") orelse return error.MissingConfig);
}

/// Reserve one host name and slot until close or process exit.
/// Hash the full name since the config permits more bytes than sun_path holds.
pub fn lockSlot(host: lease.Host) !c_int {
    const c = std.c;
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(host.name, &digest, .{});
    var buf: [96]u8 = undefined;
    const key = try std.fmt.bufPrintSentinel(&buf, "mlx-pack.slot.{x}.{d}", .{ &digest, host.slot }, 0);
    if (@import("builtin").os.tag == .macos) {
        // Use the system sticky directory, independent of TMPDIR and UID.
        // Leave the inode in place so waiters always lock the same file.
        const dir = c.open("/private/var/tmp", .{ .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true });
        if (dir < 0) return error.SlotLockFailed;
        defer _ = c.close(dir);
        var st: c.Stat = undefined;
        if (c.fstat(dir, &st) != 0 or st.uid != 0 or st.mode & c.S.ISVTX == 0) return error.SlotLockFailed;
        const flags: c.O = .{ .NOFOLLOW = true, .NONBLOCK = true, .CLOEXEC = true };
        var create = flags;
        create.CREAT = true;
        create.EXCL = true;
        var fd = c.openat(dir, key, create, @as(c_uint, 0o444));
        if (fd < 0) {
            if (c.errno(fd) != .EXIST) return error.SlotLockFailed;
            fd = c.openat(dir, key, flags);
            if (fd < 0) return error.SlotLockFailed;
        } else if (c.fchmod(fd, 0o444) != 0) {
            _ = c.close(fd);
            return error.SlotLockFailed;
        }
        errdefer _ = c.close(fd);
        if (c.fstat(fd, &st) != 0 or !c.S.ISREG(st.mode) or st.nlink != 1) return error.SlotLockFailed;
        if (c.flock(fd, c.LOCK.EX | c.LOCK.NB) != 0)
            return if (c.errno(-1) == .AGAIN) error.HostSlotBusy else error.SlotLockFailed;
        return fd;
    }
    var addr: c.sockaddr.un = .{ .path = undefined };
    const name = try std.fmt.bufPrint(&addr.path, "\x00{s}", .{key});
    const fd = c.socket(c.AF.UNIX, c.SOCK.DGRAM | c.SOCK.CLOEXEC, 0);
    if (fd < 0) return error.SlotLockFailed;
    errdefer _ = c.close(fd);
    if (c.bind(fd, @ptrCast(&addr), @intCast(@offsetOf(c.sockaddr.un, "path") + name.len)) != 0)
        return if (c.errno(-1) == .ADDRINUSE) error.HostSlotBusy else error.SlotLockFailed;
    return fd;
}

pub const Session = struct {
    const Pool = nvme.Pool(lib.block);
    const Ref = lib.disk.PackRef;
    const Pin = struct { ref: Ref, count: usize };
    const Timestamp = std.Io.Clock.Timestamp;
    pub const Reader = struct {
        enter: *const fn () callconv(.c) void,
        message: *const fn ([*:0]const u8, [*:0]const u8) callconv(.c) void,
        io_timeout_s: u32,
        ctx: *anyopaque,
        reload: *const fn (*anyopaque, *Session) bool,
    };

    // A snapshot owns every string that Session.open can borrow. The
    // worker switches routes only between complete connector passes. Keep
    // the accepted snapshot for exact comparisons even after a failed move.
    const Routes = struct {
        arena: std.heap.ArenaAllocator,
        paths: []nvme.Path,
        nsid: u32,
        selected: nvme.Path = undefined,

        fn create(target: lib.Config.Target) !*Routes {
            var arena = std.heap.ArenaAllocator.init(a);
            errdefer arena.deinit();
            const alloc = arena.allocator();
            const result = try alloc.create(Routes);
            const paths = try alloc.alloc(nvme.Path, target.paths.len);
            const subnqn = try alloc.dupe(u8, target.subnqn);
            for (paths, target.paths) |*path, src| {
                path.* = .{ .address = try alloc.dupe(u8, src.traddr), .port = src.trsvcid, .subnqn = subnqn };
            }
            result.* = .{ .arena = arena, .paths = paths, .nsid = target.nsid };
            return result;
        }

        fn destroy(r: *Routes) void {
            var arena = r.arena;
            arena.deinit();
        }

        fn matches(r: *const Routes, target: lib.Config.Target) bool {
            if (r.nsid != target.nsid or !std.mem.eql(u8, r.paths[0].subnqn, target.subnqn) or
                r.paths.len != target.paths.len) return false;
            for (r.paths, target.paths) |path, src| {
                if (path.port != src.trsvcid or !std.mem.eql(u8, path.address, src.traddr)) return false;
            }
            return true;
        }

        fn includes(r: *const Routes, accepted: *const Routes) bool {
            const selected = accepted.selected;
            if (r.nsid != accepted.nsid or !std.mem.eql(u8, r.paths[0].subnqn, selected.subnqn)) return false;
            for (r.paths) |path| {
                if (path.port == selected.port and std.mem.eql(u8, path.address, selected.address)) return true;
            }
            return false;
        }
    };

    name: []const u8 = "",
    routes: *Routes,
    pending: ?*Routes = null,
    connected: ?*Routes = null,
    moving: bool = false,
    nqn: []u8,
    pool: Pool,
    library: Library = undefined,
    established: bool = false,
    writer_base: ?lib.disk.Header = null,
    files: std.ArrayList(*Remote) = .empty,
    host: lease.Host,
    io: std.Io,
    reader: ?Reader = null,
    worker: ?std.Thread = null,
    rejected: ?anyerror = null,

    // Serialize writes to the host slot. A read never takes this mutex.
    mutex: std.Io.Mutex = .init,
    pins: [lease.max_pins]Pin = undefined,
    count: usize = 0,
    valid_until: std.atomic.Value(u64) = .init(0),

    // This lock never spans network I/O, even during validation.
    state: std.Io.Mutex = .init,
    changed: std.Io.Condition = .init,
    stop: bool = false,
    gone: std.ArrayList(Ref) = .empty,

    fn current(ptr: *anyopaque) []const nvme.Path {
        const self: *Session = @ptrCast(@alignCast(ptr));
        return self.routes.paths;
    }

    /// Stage a deep copy under the reader config lock. Other workers can
    /// replace pending while the connector still borrows routes.
    pub fn stage(self: *Session, target: lib.Config.Target) !void {
        if ((self.pending orelse self.routes).matches(target)) return;
        const next = try Routes.create(target);
        if (self.pending) |prev| prev.destroy();
        self.pending = next;
    }

    /// Take the latest staged routes under the config lock, on this
    /// session's own renewal thread, outside any call to the connector.
    pub fn apply(self: *Session) bool {
        const next = self.pending orelse return false;
        self.pending = null;
        if (self.routes != self.connected) self.routes.destroy();
        self.routes = next;
        self.pool.opt.nsid = next.nsid;
        self.rejected = null;
        return true;
    }

    /// Emit one diagnostic through the preload logger. Sync has no logger.
    pub fn log(self: *Session, comptime fmt: []const u8, args: anytype) void {
        const reader = self.reader orelse return;
        var buf: [512]u8 = undefined;
        const line = std.fmt.bufPrintSentinel(&buf, fmt, args, 0) catch return;
        reader.message(line, "");
    }

    fn validate(ptr: *anyopaque, path: nvme.Path, ns: nvme.Namespace, dev: lib.block.BlockDev) !void {
        const self: *Session = @ptrCast(@alignCast(ptr));
        const check = if (self.established) self.revalidate(ns, dev) else self.establish(dev);
        check catch |err| {
            if (self.rejected == null or self.rejected.? != err) {
                if (self.moving) {
                    self.log("move rejected target={s} {s}:{d} {s}", .{ self.name, path.address, path.port, @errorName(err) });
                } else self.log("rejected {s}:{d} {s}", .{ path.address, path.port, @errorName(err) });
            }
            self.rejected = err;
            return err;
        };
        if (self.connected) |old| {
            if (old != self.routes) old.destroy();
        }
        self.routes.selected = path;
        self.connected = self.routes;
    }

    fn establish(self: *Session, dev: lib.block.BlockDev) !void {
        var library = try Library.open(a, dev);
        errdefer library.deinit();
        for (self.files.items) |remote| {
            const entry = remote.entry;
            if (!std.mem.eql(u8, &entry.uuid, &library.header.uuid)) return error.LibraryChanged;
            const file = library.openFile(entry.pack, entry.path) catch return error.StaleIndex;
            if (!file.ref.eql(entry.ref) or file.size != remote.size) return error.StaleIndex;
            remote.file = file;
        }
        // Opens during the outage reserved local references only. Include
        // every still-open version in the first pin transaction before use.
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.library = library;
        if (self.count != 0) try self.repin(dev, false);
        self.established = true;
    }

    fn revalidate(self: *Session, ns: nvme.Namespace, dev: lib.block.BlockDev) !void {
        if (!std.meta.eql(ns.identity, self.pool.ns.identity)) return error.NamespaceChanged;
        if (self.writer_base) |base| {
            // A writer owns the slot. Never run a reader pin transaction
            // there during recovery, or borrow the mutating library.
            var fresh = try Library.open(a, dev);
            defer fresh.deinit();
            if (!std.mem.eql(u8, &base.uuid, &fresh.header.uuid) or base.generation != fresh.header.generation)
                return error.LibraryChanged;
            return;
        }
        self.mutex.lockUncancelable(self.io);
        errdefer self.mutex.unlock(self.io);
        try self.repin(dev, self.moving);
        // During a move, hold the slot through pool publication. Otherwise
        // a racing open or close could write the old path after reassert.
        if (!self.moving) self.mutex.unlock(self.io);
    }

    /// Connect using the configured failover order, two queues of depth 16.
    pub fn open(self: *Session, io: std.Io, target: lib.Config.Target, host: lease.Host) !void {
        try self.init(io, target, host);
        errdefer self.deinit();
        self.pool.reconnect() catch |err| {
            if (self.rejected) |reason| if (reason == error.InvalidTable) return reason;
            return err;
        };
    }

    // A pool may replay readback internally. Only data ranges consume
    // credit. rate.readAt already split the original range to one burst.
    fn readRetry(ctx: *anyopaque, off: u64, len: usize) void {
        const self: *Session = @ptrCast(@alignCast(ctx));
        if (off < self.writer_base.?.dataOffset()) return;
        const admitted = lib.rate.admit(len);
        std.debug.assert(admitted == len);
    }

    /// Use validated failover and a bounded write path for one CLI mutation.
    /// Call before taking the lease, with no outstanding I/O or reader pins.
    pub fn writer(self: *Session) *Library {
        self.writer_base = self.library.header;
        self.pool.write_timeout_ms = lease.write_timeout_ms;
        self.pool.before_read_retry = readRetry;
        self.library.dev = self.pool.device();
        return &self.library;
    }

    /// Open a possibly unformatted namespace for a probe or format. Use the
    /// returned device only until deinit, without starting renewal or reconnect.
    pub fn openNamespace(self: *Session, io: std.Io, target: lib.Config.Target, host: lease.Host) !lib.block.BlockDev {
        try self.init(io, target, host);
        errdefer self.deinit();
        self.pool.validator = null;
        try self.pool.reconnect();
        return Pool.direct(self.pool.current.?);
    }

    /// Use the same host identity on discovery, admin and I/O connections.
    pub fn options(host: lease.Host, nqn: []const u8, nsid: u32) nvme.Options {
        var id: [16]u8 = undefined;
        std.mem.writeInt(u128, &id, host.id, .big);
        return .{ .host_id = id, .host_nqn = nqn, .queues = 2, .depth = 16, .nsid = nsid };
    }

    /// Allocate the initiator NQN for this host and slot.
    pub fn hostNqn(allocator: std.mem.Allocator, host: lease.Host) ![]u8 {
        return std.fmt.allocPrint(allocator, "nqn.2026-01.org.mlx-pack:{s}-{d}", .{ host.name, host.slot });
    }

    /// Prepare a session without touching storage so the reader can load
    /// the inode index before the first candidate is checked.
    pub fn init(self: *Session, io: std.Io, target: lib.Config.Target, host: lease.Host) !void {
        const routes = try Routes.create(target);
        errdefer routes.destroy();
        const nqn = try hostNqn(a, host);
        errdefer a.free(nqn);
        self.* = .{ .routes = routes, .nqn = nqn, .host = host, .io = io, .pool = undefined };
        self.pool = try Pool.init(a, .{ .ctx = self, .current = current }, options(host, nqn, target.nsid), validate);
    }

    /// Start renewal. Only preload readers wait for recovery. Sync retains
    /// its initial session and aborts a failed copy without publishing it.
    pub fn start(self: *Session, reader: ?Reader) !void {
        self.reader = reader;
        self.rejected = null;
        self.worker = try std.Thread.spawn(.{}, renew, .{self});
    }

    /// Stop heartbeat work, release pins and disconnect after the final read.
    pub fn deinit(self: *Session) void {
        self.state.lockUncancelable(self.io);
        self.stop = true;
        self.changed.broadcast(self.io);
        self.state.unlock(self.io);
        if (self.worker) |worker| worker.join();
        if (self.count != 0) {
            self.count = 0;
            self.publish() catch {};
        }
        self.gone.deinit(a);
        if (self.established) self.library.deinit();
        self.pool.deinit();
        if (self.pending) |next| next.destroy();
        if (self.connected) |old| {
            if (old != self.routes) old.destroy();
        }
        self.routes.destroy();
        a.free(self.nqn);
    }

    fn clock(self: *Session) lease.Clock {
        return .system(&self.io);
    }

    fn setDeadline(self: *Session, now: u64) !void {
        const end = now + 3 * @as(u64, self.host.heartbeat_ms);
        if (self.clock().now() > end) return error.PinExpired;
        self.valid_until.store(end, .release);
    }

    fn active(self: *Session, refs: *[lease.max_pins]Ref) []const Ref {
        for (self.pins[0..self.count], 0..) |p, i| refs[i] = p.ref;
        return refs[0..self.count];
    }

    fn publish(self: *Session) !void {
        const s = self.pool.checkout() orelse return error.PathLost;
        defer s.release();
        var view = self.library;
        view.dev = Pool.direct(s);
        var refs: [lease.max_pins]Ref = undefined;
        const now = self.clock().now();
        try view.heartbeat(self.host, self.active(&refs), self.clock());
        try self.setDeadline(now);
    }

    // Called with the slot mutex held. Only record permanent failures after
    // the surviving set is confirmed. A failed candidate changes no handles.
    fn repin(self: *Session, dev: lib.block.BlockDev, require_all: bool) !void {
        var refs: [lease.max_pins]Ref = undefined;
        var intact: [lease.max_pins]bool = undefined;
        const now = self.clock().now();
        try self.library.reassert(dev, self.host, self.active(&refs), self.clock(), intact[0..self.count]);
        if (require_all and std.mem.findScalar(bool, intact[0..self.count], false) != null) return error.PackChanged;
        self.state.lockUncancelable(self.io);
        defer self.state.unlock(self.io);
        try self.gone.ensureUnusedCapacity(a, std.mem.countScalar(bool, intact[0..self.count], false));
        try self.setDeadline(now);
        var keep: usize = 0;
        for (self.pins[0..self.count], 0..) |p, i| {
            if (!intact[i]) {
                self.gone.appendAssumeCapacity(p.ref);
                self.log("pack version gone id={d} generation={d}", .{ p.ref.id, p.ref.generation });
                continue;
            }
            self.pins[keep] = p;
            keep += 1;
        }
        self.count = keep;
    }

    fn pause(self: *Session, ms: u32) bool {
        self.state.lockUncancelable(self.io);
        defer self.state.unlock(self.io);
        const until: Timestamp = .fromNow(self.io, .{ .clock = .awake, .raw = .fromMilliseconds(ms) });
        while (!self.stop) self.changed.waitTimeout(self.io, &self.state, .{ .deadline = until }) catch return !self.stop;
        return false;
    }

    fn healthy(self: *Session) bool {
        const s = self.pool.checkout() orelse return false;
        defer s.release();
        const due = self.valid_until.load(.acquire) -| 2 * @as(u64, self.host.heartbeat_ms);
        if (self.clock().now() < due) return true;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.count > 0) self.publish() catch {
            s.fail();
            return false;
        };
        return true;
    }

    fn move(self: *Session) !void {
        self.moving = true;
        defer self.moving = false;
        try self.pool.move();
        // The successful validator left the slot locked for the swap.
        self.mutex.unlock(self.io);
    }

    fn renew(self: *Session) void {
        const reader = self.reader orelse {
            while (self.pause(100) and self.healthy()) {}
            return;
        };
        reader.enter();
        const Action = enum { ready, move, recover };
        var action: Action = .ready;
        var attempt: u64 = 0;
        var delay: u32 = 1000;
        var retry_at: i96 = 0;
        var poll_at: i96 = 0;
        var jitter = std.Random.DefaultPrng.init(@intCast(std.Io.Timestamp.now(self.io, .awake).nanoseconds));
        while (self.pause(100)) {
            const online = self.healthy();
            const now = std.Io.Timestamp.now(self.io, .awake).nanoseconds;
            // Keep checking health, renewing pins and polling for changes
            // during backoff. Losing the old path cancels a move's delay.
            const poll = now >= poll_at or (!online and action != .recover) or (action != .ready and now >= retry_at);
            const changed = poll and reader.reload(reader.ctx, self);
            if (poll) poll_at = now + std.time.ns_per_s;
            const next: Action = if (!online) .recover else if (self.routes.includes(self.connected.?)) .ready else .move;
            if (changed) self.log("config reloaded target={s} paths={d} move={}", .{ self.name, self.routes.paths.len, next == .move });
            const subnqn = self.routes.paths[0].subnqn;
            if (action != next or changed) {
                if (next == .move) self.log("move started target={s}", .{self.name});
                if (next == .recover and action != .recover) {
                    const reason = if (self.established) "session lost" else "target unavailable at startup";
                    self.log("{s} {s} nsid={d}", .{ reason, subnqn, self.routes.nsid });
                    self.log("reconnecting {s}", .{subnqn});
                }
                action = next;
                attempt = 0;
                delay = 1000;
                retry_at = 0;
            }
            if (action == .ready or now < retry_at) continue;
            attempt += 1;
            const began = std.Io.Timestamp.now(self.io, .awake);
            const result = if (action == .move) self.move() else self.pool.reconnect();
            result catch |err| {
                if (action == .move and self.rejected == null) {
                    self.log("move rejected target={s} {s}", .{ self.name, @errorName(err) });
                    self.rejected = err;
                }
                if (action == .recover and delay == 30_000) self.log("reconnecting {s} attempt={d}", .{ subnqn, attempt });
                const ms = delay - jitter.random().uintLessThan(u32, delay / 4);
                retry_at = std.Io.Timestamp.now(self.io, .awake).nanoseconds + @as(i96, ms) * std.time.ns_per_ms;
                delay = @min(30_000, delay * 2);
                continue;
            };
            const elapsed = began.durationTo(.now(self.io, .awake));
            if (action == .move) {
                self.log("move done target={s} nsid={d} start_us={d} in {d} us", .{ self.name, self.routes.nsid, @divTrunc(began.nanoseconds, std.time.ns_per_us), elapsed.toMicroseconds() });
            } else self.log("validated {s} nsid={d} in {d} us", .{ subnqn, self.routes.nsid, elapsed.toMicroseconds() });
            action = .ready;
            self.rejected = null;
            self.state.lockUncancelable(self.io);
            self.changed.broadcast(self.io);
            self.state.unlock(self.io);
        }
    }

    /// Test the conservative lease deadline before and after each read.
    pub fn live(self: *Session) bool {
        return self.clock().now() <= self.valid_until.load(.acquire);
    }

    /// Calculate a single monotonic deadline for a call including any replay.
    pub fn deadline(self: *Session) Timestamp {
        return .fromNow(self.io, .{ .clock = .awake, .raw = .fromSeconds(self.reader.?.io_timeout_s) });
    }

    // Either state or mutex protects lookups. Adding a lost version takes both.
    fn missing(self: *Session, ref: Ref) bool {
        for (self.gone.items) |lost| if (lost.eql(ref)) return true;
        return false;
    }

    /// Retain a validated session for one file operation. Check the version
    /// before every retry so a reclaimed block can never be submitted.
    pub fn waitFor(self: *Session, ref: Ref, until: Timestamp) !*nvme.Session {
        self.state.lockUncancelable(self.io);
        defer self.state.unlock(self.io);
        while (!self.stop) {
            if (until.untilNow(self.io).raw.nanoseconds >= 0) return error.Timeout;
            if (self.missing(ref)) return error.PackChanged;
            if (self.pool.checkout()) |s| return s;
            try self.changed.waitTimeout(self.io, &self.state, .{ .deadline = until });
        }
        return error.Closed;
    }

    /// Reserve an offline open or register the complete active set online.
    pub fn pin(self: *Session, ref: Ref) !void {
        self.mutex.lockUncancelable(self.io);
        if (self.reader != null and self.established) {
            self.mutex.unlock(self.io);
            (try self.waitFor(ref, self.deadline())).release();
            self.mutex.lockUncancelable(self.io);
        }
        defer self.mutex.unlock(self.io);
        if (self.missing(ref)) return error.PackChanged;
        for (self.pins[0..self.count]) |*p| {
            if (!p.ref.eql(ref)) continue;
            if (self.established and !self.live()) return error.PinExpired;
            p.count += 1;
            return;
        }
        if (self.count == self.pins.len) return error.HostSlotFull;
        const session = if (self.established) self.pool.checkout() orelse return error.PathLost else null;
        self.pins[self.count] = .{ .ref = ref, .count = 1 };
        self.count += 1;
        const s = session orelse return;
        defer s.release();
        self.repin(Pool.direct(s), false) catch |err| {
            self.count -= 1;
            return err;
        };
        if (self.missing(ref)) return error.PackChanged;
    }

    /// Release the pin on the last open description, including in-flight reads.
    pub fn unpin(self: *Session, ref: Ref) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (self.pins[0..self.count]) |*p| {
            if (!p.ref.eql(ref)) continue;
            p.count -= 1;
            if (p.count == 0) {
                self.count -= 1;
                p.* = self.pins[self.count];
                // On failure the previous superset expires on its own.
                if (self.established) self.publish() catch {};
            }
            return;
        }
    }
};
