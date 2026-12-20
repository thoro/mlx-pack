//! Immutable inode map. All mutable lease state belongs to a Session. The
//! preload library owns this snapshot until process exit.
const std = @import("std");
// The host owns signal handling. A second 256 KiB static TLS signal stack
// would also exhaust glibc's 512 KiB queue thread stacks in a Zig process.
pub const std_options: std.Options = .{ .signal_stack_size = null, .enable_segfault_handler = false };
const pack = @import("pack");
const platform = @import("platform");
const lib = pack.lib;
const Dir = std.Io.Dir;
const Message = *const fn ([*:0]const u8, [*:0]const u8) callconv(.c) void;
const Remote = pack.Remote;

const Reader = struct {
    files: std.AutoHashMapUnmanaged(pack.Key, Remote) = .empty,
    sessions: []pack.Session,
    index: std.Io.File,
    reservation: c_int,

    config: lib.Config,
    started: std.atomic.Value(bool) = .init(false),
    config_lock: std.Io.Mutex = .init,
    fixed: Fixed,
    observed: Fixed,
    ignored: std.AutoHashMapUnmanaged(u64, void) = .empty,
    failure: ?Failure = null,

    // Only warning suppression uses hashes. Session selection and validation
    // always compare names, paths and identity bytes directly.
    const Fixed = struct {
        host: u64,
        tree_root: u64,
        io_timeout_s: u32,

        fn from(data: *const lib.Config.Data) Fixed {
            var h = std.hash.Wyhash.init(0);
            std.hash.autoHashStrat(&h, data.host, .Deep);
            return .{
                .host = h.final(),
                .tree_root = std.hash.Wyhash.hash(0, data.tree_root orelse ""),
                .io_timeout_s = data.io_timeout_s,
            };
        }
    };
    const Failure = struct { err: anyerror, inode: std.Io.File.INode = 0, mtime: i96 = 0 };

    fn update(self: *Reader, worker: *pack.Session) !void {
        const cfg = &self.config;
        if ((try cfg.dir.statFile(cfg.io, cfg.path, .{})).kind != .file) return error.InvalidConfig;
        if (!try cfg.reload()) return;
        const data = &cfg.parsed.?.value;
        const settings = Fixed.from(data);
        inline for (.{ "host", "tree_root", "io_timeout_s" }) |field| {
            const value = @field(settings, field);
            if (value != @field(self.fixed, field) and value != @field(self.observed, field))
                worker.log("config ignored " ++ field ++ " requires restart", .{});
        }
        self.observed = settings;
        var ignored: @TypeOf(self.ignored) = .empty;
        defer {
            self.ignored.deinit(std.heap.c_allocator);
            self.ignored = ignored;
        }
        for (self.sessions) |*s| {
            if (data.targets.map.get(s.name)) |target| {
                try s.stage(target);
            } else {
                const key = std.hash.Wyhash.hash(0, s.name);
                try ignored.put(std.heap.c_allocator, key, {});
                if (!self.ignored.contains(key)) worker.log("config ignored removed target={s}", .{s.name});
            }
        }
        for (data.targets.map.keys()) |name| {
            for (self.sessions) |*s| {
                if (std.mem.eql(u8, s.name, name)) break;
            } else {
                const key = std.hash.Wyhash.hash(1, name);
                try ignored.put(std.heap.c_allocator, key, {});
                if (!self.ignored.contains(key)) worker.log("config ignored new target={s}", .{name});
            }
        }
    }

    fn reload(ctx: *anyopaque, worker: *pack.Session) bool {
        const self: *Reader = @ptrCast(@alignCast(ctx));
        // A failed worker spawn must be able to tear down all sessions
        // without another worker staging new routes for them.
        if (!self.started.load(.acquire)) return false;
        const cfg = &self.config;
        self.config_lock.lockUncancelable(cfg.io);
        defer self.config_lock.unlock(cfg.io);
        if (self.update(worker)) |_| {
            self.failure = null;
        } else |err| {
            var failure: Failure = .{ .err = err };
            if (cfg.dir.statFile(cfg.io, cfg.path, .{})) |info| {
                failure.inode = info.inode;
                failure.mtime = info.mtime.nanoseconds;
            } else |_| {}
            if (self.failure == null or !std.meta.eql(self.failure.?, failure))
                worker.log("config ignored {s}", .{@errorName(err)});
            self.failure = failure;
        }
        return worker.apply();
    }

    fn load(a: std.mem.Allocator, enter: *const fn () callconv(.c) void, message: Message, candidate: pack.Key, root: bool) !*Reader {
        const io = std.Io.Threaded.global_single_threaded.io();
        const source = try pack.configPath();
        const path = if (std.fs.path.isAbsolute(source)) source else try std.fs.path.join(a, &.{ try std.process.currentPathAlloc(io, a), source });
        if ((try Dir.cwd().statFile(io, path, .{})).kind != .file) return error.InvalidConfig;
        // The startup arena lives forever. Reloadable JSON must use an
        // allocator that can free each replaced parse tree independently.
        var cfg = try lib.Config.open(std.heap.c_allocator, io, .cwd(), path);
        errdefer cfg.deinit();
        const data = try cfg.get();
        var host = (data.host orelse return error.MissingHost).identity(false);
        host.name = try a.dupe(u8, host.name);
        const dir = try Dir.cwd().openDir(io, data.tree_root orelse return error.MissingTreeRoot, .{ .follow_symlinks = false });
        defer dir.close(io);
        if ((try dir.statFile(io, pack.index_name, .{ .follow_symlinks = false })).kind != .file) return error.InvalidIndex;
        const index = try dir.openFile(io, pack.index_name, .{ .follow_symlinks = false });
        errdefer index.close(io);
        if (!try index.tryLock(io, .shared)) return error.RetiredTree;
        const size = try index.length(io);
        if (size < 4 or size > 256 << 20) return error.InvalidIndex;
        const bytes = try a.alloc(u8, size);
        if (try index.readPositionalAll(io, bytes, 0) != size or
            std.mem.readInt(u32, bytes[0..4], .little) != lib.disk.Crc.hash(bytes[4..])) return error.InvalidIndex;
        const map = try std.json.parseFromSliceLeaky(pack.Index, a, bytes[4..], .{});
        if (map.version != 1) return error.InvalidIndex;
        if (root) {
            if (!std.meta.eql(candidate, try platform.directoryKey(dir))) return error.Unrelated;
        } else {
            for (map.entries) |entry| {
                if (std.meta.eql(entry.key, candidate)) break;
            } else return error.Unrelated;
        }
        const reservation = try pack.lockSlot(host);
        errdefer _ = std.c.close(reservation);
        const result = try a.create(Reader);
        const fixed = Fixed.from(data);
        result.* = .{
            .index = index,
            .reservation = reservation,
            .config = cfg,
            .fixed = fixed,
            .observed = fixed,
            .sessions = try a.alloc(pack.Session, data.targets.map.count()),
        };
        var initialized: usize = 0;
        errdefer for (result.sessions[0..initialized]) |*s| s.deinit();
        for (result.sessions, data.targets.map.keys(), data.targets.map.values()) |*s, name, target| {
            try s.init(io, target, host);
            initialized += 1;
            s.name = try a.dupe(u8, name);
        }
        // F_GETPATH needs the full path even when openat used a relative name.
        const root_path = if (@import("builtin").os.tag == .macos) data.tree_root.? else "";
        // Reserve once so session pointers into the map never move.
        try result.files.ensureTotalCapacity(a, @intCast(map.entries.len));
        for (map.entries) |entry| {
            const i = data.targets.map.getIndex(entry.target) orelse return error.UnknownTarget;
            const s = &result.sessions[i];
            if (!lib.disk.validName(entry.pack) or !lib.disk.validPath(entry.path)) return error.InvalidIndex;
            if (s.files.items.len != 0 and !std.mem.eql(u8, &entry.uuid, &s.files.items[0].entry.uuid))
                return error.InvalidIndex;
            const name = try std.fmt.allocPrintSentinel(a, "{s}/{s}/{s}", .{ entry.target, entry.pack, entry.path }, 0);
            const info = try platform.placeholder(dir, name);
            if (!std.meta.eql(info.key, entry.key)) return error.InvalidIndex;
            const slot = result.files.getOrPutAssumeCapacity(info.key);
            if (slot.found_existing) return error.InvalidIndex;
            const display = if (root_path.len == 0) name else try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ root_path, name }, 0);
            slot.value_ptr.* = .{ .session = s, .entry = entry, .name = display, .size = info.size };
            try s.files.append(a, slot.value_ptr);
        }
        var libraries: std.AutoHashMapUnmanaged(lib.disk.Uuid, void) = .empty;
        for (result.sessions) |*s| {
            s.pool.reconnect() catch |err| {
                if (err != error.PathLost) return err;
                if (s.rejected != null and s.rejected.? == error.StaleIndex) return error.StaleIndex;
            };
            // Offline targets with placeholders also reserve their UUID.
            const uuid = if (s.established) s.library.header.uuid else if (s.files.items.len > 0) s.files.items[0].entry.uuid else continue;
            if ((try libraries.getOrPut(a, uuid)).found_existing) return error.DuplicateLibrary;
        }
        // No startup code may borrow data after the first worker starts.
        for (result.sessions) |*s| {
            if (s.files.items.len == 0) continue;
            try s.start(.{ .enter = enter, .message = message, .io_timeout_s = fixed.io_timeout_s, .ctx = result, .reload = reload });
        }
        lib.rate.configure(data.host.?.max_rate_mib_s);
        result.started.store(true, .release);
        return result;
    }
};

/// Load the local tree on first use. Return a printable startup error to C.
export fn mp_init(enter: *const fn () callconv(.c) void, message: Message, reason: *?[*:0]const u8, dev: u64, ino: u64, root: bool) ?*Reader {
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    return Reader.load(arena.allocator(), enter, message, .{ .dev = dev, .ino = ino }, root) catch |err| {
        arena.deinit();
        reason.* = switch (err) {
            error.Unrelated => null,
            error.HostSlotBusy => "host.slot already in use by a reader, sync or writer",
            else => @errorName(err),
        };
        return null;
    };
}

/// Borrow an immutable entry for a kernel-resolved placeholder.
export fn mp_lookup(reader: *Reader, dev: u64, ino: u64, name: *[*:0]const u8) ?*Remote {
    const remote = reader.files.getPtr(.{ .dev = dev, .ino = ino }) orelse return null;
    name.* = remote.name;
    return remote;
}

/// Hold this version until the last reference is gone.
export fn mp_pin(remote: *Remote) bool {
    remote.session.pin(remote.entry.ref) catch return false;
    return true;
}

/// Release a single open description.
export fn mp_unpin(remote: *Remote) void {
    remote.session.unpin(remote.entry.ref);
}

const Iov = extern struct { base: ?[*]u8, len: usize };

/// Return the awake-clock deadline for both offset and session waits.
export fn mp_deadline(remote: *Remote) u64 {
    return @intCast(remote.session.deadline().raw.nanoseconds);
}

/// Read consecutive vectors at a file-relative position, stopping at EOF.
export fn mp_read(remote: *Remote, vectors: [*]const Iov, count: usize, offset: u64, end: u64) isize {
    const session = remote.session;
    const until: std.Io.Clock.Timestamp = .{ .clock = .awake, .raw = .{ .nanoseconds = end } };
    for (0..2) |_| {
        const s = session.waitFor(remote.entry.ref, until) catch return -1;
        defer s.release();
        if (!session.live()) return -1;
        var file = remote.file;
        file.dev = pack.nvme.Pool(lib.block).direct(s);
        const got = readVectors(file, vectors[0..count], offset);
        if (s.lost()) continue;
        return if (session.live()) got else -1;
    }
    return -1;
}

fn readVectors(file: lib.Library.File, vectors: []const Iov, offset: u64) isize {
    var at = offset;
    var ranges: [8]lib.block.Range = undefined;
    var n: usize = 0;
    for (vectors) |v| {
        if (at >= file.size) break;
        if (v.len == 0) continue;
        const len = @min(v.len, file.size - at);
        ranges[n] = .{ .dst = (v.base orelse return -1)[0..len], .off = at };
        at += len;
        n += 1;
        if (n == ranges.len) {
            file.readBatch(&ranges) catch return -1;
            n = 0;
        }
    }
    if (n == 1) {
        _ = file.readAt(ranges[0].dst, ranges[0].off) catch return -1;
    } else if (n > 1) file.readBatch(ranges[0..n]) catch return -1;
    return @intCast(at - offset);
}

/// Snapshot live pools across fork. The child closes its socket references
/// without shutdown, session teardown or touching any inherited worker locks.
export fn mp_fork(reader: *Reader, phase: c_int) void {
    if (phase == 2) {
        _ = std.c.close(reader.reservation);
        _ = std.c.close(reader.index.handle);
    }
    for (reader.sessions) |*s| {
        if (phase == 0) {
            s.pool.connecting.lock();
            s.pool.lock.lock();
        } else if (phase == 1) {
            s.pool.lock.unlock();
            s.pool.connecting.unlock();
        } else if (s.pool.current) |session| {
            _ = std.c.close(session.admin.conn.fd);
            for (session.queues) |q| _ = std.c.close(q.conn.fd);
        }
    }
}
