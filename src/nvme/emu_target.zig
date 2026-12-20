//! Test-only loopback target. Each connection owns its command state and a
//! joinable thread. The namespace and the fault controls are shared.
const std = @import("std");
const c = std.c;
const net = @import("net.zig");
const wire = @import("wire.zig");
const get = wire.get;
const put = wire.put;
const Header = wire.Header;
const discovery = @import("discovery.zig");
const Atomic = std.atomic.Value;
const Counter = Atomic(u32);

pub const Config = struct {
    // Multiple listeners exporting the same bytes must serialize writes.
    shared_memory_lock: ?*c.pthread_rwlock_t = null,
    subnqn: []const u8 = "nqn.2026-01.test:memory",
    admin_cntlid: u16 = 0x1234,
    identify_cntlid: u16 = 0x1234,
    io_cntlid: u16 = 0x1234,
    kas: u16 = 10,
    ioccsz: ?u32 = null,
    iorcsz: u32 = 1,
    lba_shift: u5 = 12,
    nsid: u32 = 1,
    uuid: [16]u8 = @splat(0),
    descriptors: bool = true,
    port: u16 = 0,
    mdts: u8 = 8,
    cpda: u8 = 0,
    digests: u8 = 0,
    max_h2c: u32 = 64 * 1024,
    // Current nvmet TCP bounds every SGL, even when MDTS is zero.
    max_sgl: u32 = 4 * 1024 * 1024,
    c2h_chunk: u32 = 256 * 1024,
    r2t_chunk: u32 = 256 * 1024,
    inline_bytes: u32 = 8192,
    success: bool = true,
    connect_sqhd: ?u16 = null,
    omit_io_head: bool = false,
    omit_admin_head: bool = false,
    queues: u16 = 8,
    mqes: u16 = 127,
    maxcmd: ?u16 = null,
    ana: bool = true,
    all_ana_groups: bool = false,
    records: u16 = 11,
    // Transport tests use the suffix to detect mixed log generations.
    // CLI tests connect to the name returned by discovery.
    discovery_suffix: bool = true,
    ready_after: u32 = 0,
    cap_to: u8 = 0,
    ready_delay_ms: u32 = 0,
    slow_io_connect: bool = false,
    slow_qid: ?u16 = null,
    reverse_pair: bool = false,
};

pub const Target = struct {
    allocator: std.mem.Allocator,
    config: Config,
    backing: []u8,
    listener: c_int,
    port: u16,
    thread: std.Thread = undefined,
    clients: ?*Client = null,
    stopped: Atomic(bool) = .init(false),
    memory: c.pthread_rwlock_t = .{},

    drop_reads: Counter = .init(0),
    drop_writes: Counter = .init(0),
    partial_writes: Counter = .init(0),
    hold_drop: Atomic(bool) = .init(false),
    partial_reads: Counter = .init(0),
    slow_ms: Counter = .init(0),
    ana_state: Atomic(u8) = .init(1),
    change_gen: Atomic(bool) = .init(false),
    discovery_restarts: Counter = .init(0),
    read_only: Atomic(bool) = .init(false),
    term_next: Atomic(bool) = .init(false),

    admins: Counter = .init(0),
    ios: Counter = .init(0),
    kato: Counter = .init(0),
    keepalives: Counter = .init(0),
    host_term: Counter = .init(0),
    data_successes: Counter = .init(0),
    ana_logs: Counter = .init(0),
    ana_notices: Counter = .init(0),
    log_pages: Counter = .init(0),
    reads: Counter = .init(0),
    writes: Counter = .init(0),
    inline_writes: Counter = .init(0),
    r2ts: Counter = .init(0),
    h2c_pdus: Counter = .init(0),
    flushes: Counter = .init(0),
    queues_used: Counter = .init(0),
    read_bytes: Atomic(u64) = .init(0),
    write_bytes: Atomic(u64) = .init(0),
    largest_read: Counter = .init(0),

    /// Listen on IPv4 loopback, choosing a free port by default. The caller owns backing.
    pub fn start(a: std.mem.Allocator, backing: []u8, config: Config) !*Target {
        const fd = c.socket(c.AF.INET, c.SOCK.STREAM, 0);
        if (fd < 0) return error.Listen;
        errdefer _ = c.close(fd);
        const reuse: c_int = 1;
        if (c.setsockopt(fd, c.SOL.SOCKET, c.SO.REUSEADDR, &reuse, @sizeOf(c_int)) != 0) return error.Listen;
        var addr = c.sockaddr.in{ .addr = std.mem.nativeToBig(u32, 0x7f000001), .port = std.mem.nativeToBig(u16, config.port) };
        var len: c.socklen_t = @sizeOf(c.sockaddr.in);
        if (c.bind(fd, @ptrCast(&addr), len) != 0 or c.listen(fd, 128) != 0 or
            c.getsockname(fd, @ptrCast(&addr), &len) != 0) return error.Listen;
        const t = try a.create(Target);
        errdefer a.destroy(t);
        t.* = .{ .allocator = a, .config = config, .backing = backing, .listener = fd, .port = std.mem.bigToNative(u16, addr.port) };
        t.thread = try std.Thread.spawn(.{}, acceptLoop, .{t});
        return t;
    }

    /// Build a path valid until the target is stopped.
    pub fn path(t: *const Target) @import("transport.zig").Path {
        return .{ .address = "127.0.0.1", .port = t.port, .subnqn = t.config.subnqn };
    }

    fn acceptLoop(t: *Target) void {
        const listener: net.Stream = .{ .fd = t.listener, .deadline = 0 };
        while (!t.stopped.load(.acquire)) {
            var wait = listener;
            wait.deadline = net.until(25);
            wait.ready(c.POLL.IN) catch continue;
            const fd = c.accept(t.listener, null, null);
            if (fd < 0) continue;
            const client = t.allocator.create(Client) catch {
                _ = c.close(fd);
                break;
            };
            client.* = .{ .t = t, .s = .{ .fd = fd, .deadline = 0 }, .next = t.clients };
            client.thread = std.Thread.spawn(.{}, Client.run, .{client}) catch {
                _ = c.close(fd);
                t.allocator.destroy(client);
                break;
            };
            t.clients = client;
        }
    }

    /// Interrupt sockets and join every thread before releasing the target.
    pub fn stop(t: *Target) void {
        t.stopped.store(true, .release);
        _ = c.shutdown(t.listener, c.SHUT.RDWR);
        t.thread.join();
        _ = c.close(t.listener);
        while (t.clients) |client| {
            t.clients = client.next;
            client.lock.lock();
            if (!client.closed) client.s.shutdown();
            client.lock.unlock();
            client.thread.join();
            client.lock.deinit();
            t.allocator.destroy(client);
        }
        _ = c.pthread_rwlock_destroy(&t.memory);
        t.allocator.destroy(t);
    }
};

const Write = struct {
    off: usize,
    size: u32,
    pos: u32 = 0,
    end: u32 = 0,
};

const Client = struct {
    t: *Target,
    s: net.Stream,
    next: ?*Client,
    thread: std.Thread = undefined,
    lock: net.Mutex = .{},
    closed: bool = false,

    qid: u16 = 0,
    sqhd: u16 = 0,
    sqsize: u16 = 0,
    disable_sqflow: bool = false,
    discovery_ctrl: bool = false,
    keep_alive_enabled: bool = false,
    enabled: bool = false,
    ready_polls: u32 = 0,
    gen: u64 = 1,
    last_ana_state: u8 = 1,
    ana_masked: bool = false,
    pending: []?Write = &.{},
    deferred_read: ?Header = null,
    rx: wire.Incoming = .{},

    fn run(self: *Client) void {
        defer {
            self.t.allocator.free(self.pending);
            self.lock.lock();
            self.s.close();
            self.closed = true;
            self.lock.unlock();
        }
        self.serve() catch |err| {
            if (err == error.Terminated and self.rx.received == 24)
                self.t.host_term.store(get(u32, &self.rx.header.bytes, 8), .release);
            self.rx.report(self.s, .c2h_term, err);
        };
    }

    fn serve(self: *Client) !void {
        const cfg = self.t.config;
        try net.configure(self.s.fd);
        self.s.deadline = net.until(10000);
        const ic = try self.rx.read(self.s, .ic_req);
        if (ic.kind() != .ic_req or !std.mem.allEqual(u8, ic.bytes[8..128], 0)) return error.Protocol;
        var resp = Header.init(.ic_resp);
        resp.bytes[10] = cfg.cpda;
        resp.bytes[11] = cfg.digests;
        put(u32, &resp.bytes, 12, cfg.max_h2c);
        try resp.send(self.s, 0, &.{});
        try self.connectQueue();
        while (true) {
            self.s.deadline = net.until(60000);
            const h = try self.rx.read(self.s, .target);
            if (h.bytes[3] % (4 * (@as(usize, cfg.cpda) + 1)) != 0) return error.Protocol;
            if (h.kind() == .h2c) {
                try self.h2c(h);
                continue;
            }
            if (h.kind() != .cmd or h.command()[1] != 0x40) return error.Sequence;
            if (self.qid == 0) {
                try self.admin(h.cid(), h.command());
            } else if (cfg.reverse_pair and h.command()[0] == 2) {
                if (self.deferred_read) |*prev| {
                    try self.io(h);
                    try self.io(prev);
                    self.deferred_read = null;
                } else self.deferred_read = h.*;
            } else try self.io(h);
        }
    }

    fn connectQueue(self: *Client) !void {
        const h = try self.rx.read(self.s, .target);
        const cmd = h.command();
        const t = self.t;
        if (h.kind() != .cmd or cmd[0] != 0x7f or cmd[1] != 0x40 or cmd[4] != 1 or cmd[39] != 1 or
            get(u32, cmd, 32) != 1024 or h.payloadLen() != 1024 or
            h.bytes[3] % (4 * (@as(usize, t.config.cpda) + 1)) != 0) return error.Protocol;
        var data: [1024]u8 = undefined;
        try self.s.receive(&data);
        const sub = std.mem.sliceTo(data[256..512], 0);
        self.discovery_ctrl = std.mem.eql(u8, sub, discovery.nqn);
        if ((!self.discovery_ctrl and !std.mem.eql(u8, sub, t.config.subnqn)) or data[512] == 0 or
            std.mem.allEqual(u8, data[0..16], 0)) return error.Protocol;
        const cntlid = get(u16, &data, 16);
        const sqsize = get(u16, cmd, 44);
        if (get(u16, cmd, 40) != 0 or sqsize == 0 or cmd[46] & ~@as(u8, 4) != 0) return error.Protocol;
        self.sqsize = sqsize;
        self.disable_sqflow = cmd[46] & 4 != 0;
        self.qid = get(u16, cmd, 42);
        if (self.qid == 0) {
            if (cntlid != 0xffff) return self.complete(h.cid(), 0, 0x182);
            t.kato.store(get(u32, cmd, 48), .release);
            self.keep_alive_enabled = self.discovery_ctrl or get(u32, cmd, 48) != 0;
            _ = t.admins.fetchAdd(1, .monotonic);
        } else {
            if (cntlid != t.config.admin_cntlid or get(u32, cmd, 48) != 0 or self.qid > t.config.queues or sqsize > t.config.mqes) return error.Protocol;
            // Hold the first I/O Connect while the admin timer is running.
            if (t.config.slow_io_connect and self.qid == 1) {
                const deadline = net.until(t.kato.load(.acquire));
                while (t.keepalives.load(.acquire) == 0) {
                    if (net.now() >= deadline) return error.Disconnected;
                    net.sleep(1);
                }
            }
            self.pending = try t.allocator.alloc(?Write, @as(usize, sqsize) + 1);
            @memset(self.pending, null);
            _ = t.ios.fetchAdd(1, .monotonic);
        }
        self.sqhd = t.config.connect_sqhd orelse if (self.disable_sqflow) @as(u16, 0xffff) else 1;
        try self.sendCompletion(h.cid(), if (self.qid == 0) t.config.admin_cntlid else t.config.io_cntlid, 0);
        if (self.disable_sqflow) self.sqhd = 0;
    }

    fn complete(self: *Client, id: u16, result: u64, status: u16) !void {
        if (!self.disable_sqflow) self.sqhd = if (self.sqhd >= self.sqsize) 0 else self.sqhd + 1;
        try self.sendCompletion(id, result, status);
    }

    fn sendCompletion(self: *Client, id: u16, result: u64, status: u16) !void {
        var resp = Header.init(.resp);
        put(u64, &resp.bytes, 8, result);
        put(u16, &resp.bytes, 16, self.sqhd);
        put(u16, &resp.bytes, 18, self.qid);
        put(u16, &resp.bytes, 20, id);
        put(u16, &resp.bytes, 22, status << 1 | 1);
        try resp.send(self.s, 0, &.{});
    }

    fn sendData(self: *Client, id: u16, bytes: []const u8, drop: bool) !void {
        const cfg = self.t.config;
        const success = (self.disable_sqflow and cfg.success) or
            (if (self.qid == 0) cfg.omit_admin_head else cfg.omit_io_head);
        var pos: usize = 0;
        while (pos < bytes.len) {
            const end = @min(bytes.len, pos + cfg.c2h_chunk);
            const flags: u8 = if (end != bytes.len) 0 else if (success) 12 else 4;
            if (flags & wire.success != 0) _ = self.t.data_successes.fetchAdd(1, .monotonic);
            var h = Header.transfer(.c2h, id, 0, @intCast(pos), @intCast(end - pos), flags);
            if (drop) {
                // Break the stream inside the data payload, even for one LBA.
                h.bytes[3] = 24;
                put(u32, &h.bytes, 4, @intCast(24 + end - pos));
                try self.s.send(h.bytes[0..24]);
                try self.s.send(bytes[pos..][0 .. (end - pos) / 2]);
                _ = self.t.partial_reads.fetchAdd(1, .release);
                while (self.t.hold_drop.load(.acquire) and !self.t.stopped.load(.acquire)) net.sleep(1);
                return error.Disconnected;
            }
            try h.send(self.s, 0, bytes[pos..end]);
            pos = end;
        }
        if (!success) try self.complete(id, 0, 0);
    }

    fn admin(self: *Client, id: u16, cmd: *const [64]u8) !void {
        const cfg = self.t.config;
        if (cmd[39] != 0x5a) return error.Protocol;
        if (cmd[0] == 0x7f) {
            const reg = get(u32, cmd, 44);
            if (cmd[4] == 0 and reg == 0x14) {
                const cc: u64 = if (self.discovery_ctrl) 1 else 0x460001;
                if (get(u64, cmd, 48) != cc) return self.complete(id, 0, 2);
                self.enabled = true;
                return self.complete(id, 0, 0);
            }
            if (cmd[4] != 4 or cmd[40] != @intFromBool(reg == 0)) return error.Protocol;
            const result: u64 = switch (reg) {
                0 => @as(u64, cfg.mqes) | (@as(u64, cfg.cap_to) << 24) | (1 << 37),
                8 => 0x10400,
                0x1c => blk: {
                    if (self.ready_polls == 0 and cfg.ready_delay_ms != 0) net.sleep(cfg.ready_delay_ms);
                    self.ready_polls += 1;
                    break :blk @intFromBool(self.enabled and self.ready_polls > cfg.ready_after);
                },
                else => return error.Protocol,
            };
            return self.complete(id, result, 0);
        }
        if (!self.enabled or self.ready_polls <= cfg.ready_after) return error.Sequence;
        var buf: [16 + 128 * 32]u8 = @splat(0);
        const nsid = get(u32, cmd, 4);
        const size = get(u32, cmd, 32);
        switch (cmd[0]) {
            6 => {
                if (size != 4096 or self.discovery_ctrl) return error.Protocol;
                switch (cmd[40]) {
                    1 => {
                        buf[76] = if (cfg.ana) 8 else 0;
                        buf[77] = cfg.mdts;
                        put(u16, &buf, 78, cfg.identify_cntlid);
                        put(u16, &buf, 320, cfg.kas);
                        put(u16, &buf, 514, cfg.maxcmd orelse (cfg.mqes +| 1));
                        put(u32, &buf, 516, cfg.nsid);
                        put(u32, &buf, 536, 1 | (1 << 20));
                        put(u32, &buf, 1792, cfg.ioccsz orelse (4 + cfg.inline_bytes / 16));
                        put(u32, &buf, 1796, cfg.iorcsz);
                    },
                    2 => {
                        if (nsid >= 0xfffffffe) return self.complete(id, 0, 0x0b);
                        if (nsid < cfg.nsid) put(u32, &buf, 0, cfg.nsid);
                    },
                    3 => {
                        if (nsid != cfg.nsid) return error.Protocol;
                        if (!cfg.descriptors) return self.complete(id, 0, 2);
                        if (!std.mem.allEqual(u8, &cfg.uuid, 0)) {
                            buf[0] = 3;
                            buf[1] = 16;
                            @memcpy(buf[4..20], &cfg.uuid);
                        }
                    },
                    0 => {
                        if (nsid != cfg.nsid) return error.Protocol;
                        put(u64, &buf, 0, self.t.backing.len >> cfg.lba_shift);
                        buf[25] = 1;
                        buf[26] = 1;
                        buf[134] = cfg.lba_shift;
                        put(u32, &buf, 92, if (cfg.all_ana_groups) 128 else 7);
                    },
                    else => return error.Protocol,
                }
                return self.sendData(id, buf[0..4096], false);
            },
            9 => {
                if (cmd[40] != 7 or get(u16, cmd, 44) != get(u16, cmd, 46)) return error.Protocol;
                const grant = cfg.queues - 1;
                return self.complete(id, @as(u64, grant) * 0x10001, 0);
            },
            0x18 => {
                if (!self.keep_alive_enabled) return self.complete(id, 0, 0x1a);
                _ = self.t.keepalives.fetchAdd(1, .monotonic);
                return self.complete(id, 0, 0);
            },
            2 => {
                if (size > buf.len or nsid != 0xffffffff or size != (get(u32, cmd, 42) + 1) * 4) return error.Protocol;
                if (cmd[40] == 0x0c and cmd[41] & 0x7f == 1 and cfg.ana) {
                    _ = self.t.ana_logs.fetchAdd(1, .monotonic);
                    // Sample changes at poll time. nvmet queues at most one
                    // notice until Get Log Page clears its mask (RAE = 0).
                    const state = self.t.ana_state.load(.acquire);
                    if (state != self.last_ana_state and !self.ana_masked) {
                        _ = self.t.ana_notices.fetchAdd(1, .monotonic);
                        self.ana_masked = true;
                    }
                    self.last_ana_state = state;
                    if (cmd[41] & 0x80 == 0) self.ana_masked = false;
                    const count: u16 = if (cfg.all_ana_groups) 128 else 2;
                    put(u16, &buf, 8, count);
                    for (0..count) |i| {
                        const base = 16 + 32 * i;
                        if (base + 32 > size) break;
                        const group: u32 = if (cfg.all_ana_groups) @intCast(i + 1) else if (i == 0) 2 else 7;
                        put(u32, &buf, base, group);
                        buf[base + 16] = if (i + 1 == count) state else 3;
                    }
                } else if (cmd[40] == 0x70 and self.discovery_ctrl) {
                    const off = get(u64, cmd, 48);
                    if (off > 1024 and self.t.discovery_restarts.load(.acquire) != 0) {
                        _ = self.t.discovery_restarts.fetchSub(1, .acq_rel);
                        self.gen += 1;
                        return self.complete(id, 0, 0x190);
                    }
                    try self.discoveryPage(off, buf[0..size]);
                } else return error.Protocol;
                return self.sendData(id, buf[0..size], false);
            },
            else => return error.Protocol,
        }
    }

    fn discoveryPage(self: *Client, off: u64, buf: []u8) !void {
        const t = self.t;
        _ = t.log_pages.fetchAdd(1, .monotonic);
        if (off == 0) {
            put(u64, buf, 0, self.gen);
            put(u64, buf, 8, t.config.records);
            return;
        }
        if (off % 1024 != 0 or buf.len % 1024 != 0 or off + buf.len > (1 + @as(u64, t.config.records)) * 1024) return error.Protocol;
        for (0..buf.len / 1024) |i| {
            const r = buf[i * 1024 ..][0..1024];
            r[0] = 3;
            r[1] = 1;
            r[2] = 2;
            put(u16, r, 4, @intCast(off / 1024 + i));
            put(u16, r, 6, 0xffff);
            @memset(r[32..64], ' ');
            _ = try std.fmt.bufPrint(r[32..64], "{d}", .{t.port});
            if (t.config.discovery_suffix) {
                _ = try std.fmt.bufPrint(r[256..512], "{s}.{d}", .{ t.config.subnqn, self.gen });
            } else {
                _ = try std.fmt.bufPrint(r[256..512], "{s}", .{t.config.subnqn});
            }
            @memcpy(r[512..521], "127.0.0.1");
        }
        if (t.change_gen.swap(false, .acq_rel)) self.gen += 1;
    }

    fn io(self: *Client, h: *Header) !void {
        const t = self.t;
        const cfg = t.config;
        const cmd = h.command();
        const id = h.cid();
        if (id >= self.pending.len or self.pending[id] != null or get(u32, cmd, 4) != cfg.nsid) return error.Protocol;
        if (t.term_next.swap(false, .acq_rel)) return error.Protocol;
        switch (t.ana_state.load(.acquire)) {
            3 => return self.complete(id, 0, 0x302),
            4 => return self.complete(id, 0, 0x301),
            15 => return self.complete(id, 0, 0x303),
            else => {},
        }
        if (cmd[0] == 0) {
            _ = t.flushes.fetchAdd(1, .monotonic);
            return self.complete(id, 0, 0);
        }
        const off = get(u64, cmd, 40) << cfg.lba_shift;
        const size = get(u32, cmd, 32);
        if (size > cfg.max_sgl) return self.complete(id, 0, 0x0f);
        if (size != (1 + @as(u64, get(u16, cmd, 48))) << cfg.lba_shift or
            (cfg.mdts != 0 and cfg.mdts < 20 and size > @as(u32, 4096) << @intCast(cfg.mdts))) return error.Protocol;
        if (off > t.backing.len or size > t.backing.len - off) return self.complete(id, 0, 0x80);
        if (cmd[0] == 2) {
            if (cmd[39] != 0x5a or h.payloadLen() != 0) return error.Protocol;
            _ = t.reads.fetchAdd(1, .monotonic);
            _ = t.read_bytes.fetchAdd(size, .monotonic);
            _ = t.largest_read.fetchMax(size, .monotonic);
            _ = t.queues_used.fetchOr(@as(u32, 1) << @truncate(self.qid - 1), .monotonic);
            const ms = t.slow_ms.load(.acquire);
            if (ms > 0 and (cfg.slow_qid == null or cfg.slow_qid == self.qid)) net.sleep(ms);
            var drop = t.drop_reads.load(.acquire);
            while (drop != 0) drop = t.drop_reads.cmpxchgStrong(drop, drop - 1, .acq_rel, .acquire) orelse break;
            const lock = cfg.shared_memory_lock orelse &t.memory;
            _ = c.pthread_rwlock_rdlock(lock);
            defer _ = c.pthread_rwlock_unlock(lock);
            return self.sendData(id, t.backing[off..][0..size], drop != 0);
        }
        if (cmd[0] != 1) return error.Protocol;
        _ = t.writes.fetchAdd(1, .monotonic);
        _ = t.write_bytes.fetchAdd(size, .monotonic);
        if (cmd[39] == 1) {
            if (size > cfg.inline_bytes or size != h.payloadLen() or get(u64, cmd, 24) != 0) return error.Protocol;
            _ = t.inline_writes.fetchAdd(1, .monotonic);
            if (t.read_only.load(.acquire)) {
                const tmp = try t.allocator.alloc(u8, size);
                defer t.allocator.free(tmp);
                try self.s.receive(tmp);
                return self.complete(id, 0, 0x20);
            }
            try self.store(off, size);
            return self.complete(id, 0, 0);
        }
        if (cmd[39] != 0x5a or h.payloadLen() != 0) return error.Protocol;
        if (t.read_only.load(.acquire)) return self.complete(id, 0, 0x20);
        self.pending[id] = .{ .off = off, .size = size };
        try self.r2t(id);
    }

    fn store(self: *Client, off: usize, n: usize) !void {
        const lock = self.t.config.shared_memory_lock orelse &self.t.memory;
        _ = c.pthread_rwlock_wrlock(lock);
        defer _ = c.pthread_rwlock_unlock(lock);
        try self.s.receive(self.t.backing[off..][0..n]);
    }

    fn r2t(self: *Client, id: u16) !void {
        const w = &self.pending[id].?;
        w.end = w.pos + @min(self.t.config.r2t_chunk, w.size - w.pos);
        _ = self.t.r2ts.fetchAdd(1, .monotonic);
        var h = Header.transfer(.r2t, id, id ^ 0x5a5a, w.pos, w.end - w.pos, 0);
        try h.send(self.s, 0, &.{});
    }

    fn h2c(self: *Client, h: *const Header) !void {
        const id = h.cid();
        if (id >= self.pending.len or self.pending[id] == null or get(u16, &h.bytes, 10) != id ^ 0x5a5a) return error.Protocol;
        const w = &self.pending[id].?;
        const n = h.payloadLen();
        if (get(u32, &h.bytes, 12) != w.pos or n > self.t.config.max_h2c or n > w.end - w.pos or
            (h.bytes[1] & 4 != 0) != (n == w.end - w.pos)) return error.DataRange;
        _ = self.t.h2c_pdus.fetchAdd(1, .monotonic);
        try self.store(w.off + w.pos, n);
        w.pos += n;
        if (w.pos < w.size) {
            var drop = self.t.drop_writes.load(.acquire);
            while (drop != 0) {
                drop = self.t.drop_writes.cmpxchgStrong(drop, drop - 1, .acq_rel, .acquire) orelse {
                    _ = self.t.partial_writes.fetchAdd(1, .release);
                    return error.Disconnected;
                };
            }
        }
        if (w.pos == w.size) {
            self.pending[id] = null;
            return self.complete(id, 0, 0);
        }
        if (w.pos == w.end) try self.r2t(id);
    }
};
