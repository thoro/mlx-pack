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
    subnqn: []const u8 = "nqn.2026-01.test:memory",
    lba_shift: u5 = 12,
    nsid: u32 = 1,
    mdts: u8 = 8,
    cpda: u8 = 0,
    max_h2c: u32 = 64 * 1024,
    c2h_chunk: u32 = 256 * 1024,
    r2t_chunk: u32 = 256 * 1024,
    inline_bytes: u32 = 8192,
    success: bool = true,
    queues: u16 = 8,
    mqes: u16 = 127,
    ana: bool = true,
    records: u16 = 11,
    ready_after: u32 = 0,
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
    slow_ms: Counter = .init(0),
    ana_state: Atomic(u8) = .init(1),
    change_gen: Atomic(bool) = .init(false),
    read_only: Atomic(bool) = .init(false),
    term_next: Atomic(bool) = .init(false),

    admins: Counter = .init(0),
    ios: Counter = .init(0),
    kato: Counter = .init(0),
    keepalives: Counter = .init(0),
    ana_logs: Counter = .init(0),
    log_pages: Counter = .init(0),
    reads: Counter = .init(0),
    writes: Counter = .init(0),
    inline_writes: Counter = .init(0),
    r2ts: Counter = .init(0),
    h2c_pdus: Counter = .init(0),
    flushes: Counter = .init(0),
    queues_used: Counter = .init(0),
    largest_read: Counter = .init(0),

    /// Listen on an ephemeral IPv4 loopback port. The caller owns backing.
    pub fn start(a: std.mem.Allocator, backing: []u8, config: Config) !*Target {
        const fd = c.socket(c.AF.INET, c.SOCK.STREAM, 0);
        if (fd < 0) return error.Listen;
        errdefer _ = c.close(fd);
        var addr = c.sockaddr.in{ .addr = std.mem.nativeToBig(u32, 0x7f000001), .port = 0 };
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
    discovery_ctrl: bool = false,
    enabled: bool = false,
    ready_polls: u32 = 0,
    gen: u64 = 1,
    pending: []?Write = &.{},
    deferred_read: ?Header = null,

    fn run(self: *Client) void {
        defer {
            self.t.allocator.free(self.pending);
            self.lock.lock();
            self.s.close();
            self.closed = true;
            self.lock.unlock();
        }
        self.serve() catch |err| wire.terminate(self.s, .c2h_term, err);
    }

    fn serve(self: *Client) !void {
        const cfg = self.t.config;
        try net.configure(self.s.fd);
        self.s.deadline = net.until(10000);
        const ic = try Header.receive(self.s);
        if (ic.kind() != .ic_req or !std.mem.allEqual(u8, ic.bytes[8..128], 0)) return error.Protocol;
        var resp = Header.init(.ic_resp);
        resp.bytes[10] = cfg.cpda;
        put(u32, &resp.bytes, 12, cfg.max_h2c);
        try resp.send(self.s, 0, &.{});
        try self.connectQueue();
        while (true) {
            self.s.deadline = net.until(60000);
            var h = try Header.receive(self.s);
            if (h.bytes[3] % (4 * (@as(usize, cfg.cpda) + 1)) != 0) return error.Protocol;
            if (h.kind() == .h2c) {
                try self.h2c(&h);
                continue;
            }
            if (h.kind() != .cmd or h.command()[1] != 0x40) return error.Sequence;
            if (self.qid == 0) {
                try self.admin(h.cid(), h.command());
            } else if (cfg.reverse_pair and h.command()[0] == 2) {
                if (self.deferred_read) |*prev| {
                    try self.io(&h);
                    try self.io(prev);
                    self.deferred_read = null;
                } else self.deferred_read = h;
            } else try self.io(&h);
        }
    }

    fn connectQueue(self: *Client) !void {
        var h = try Header.receive(self.s);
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
        self.qid = get(u16, cmd, 42);
        if (self.qid == 0) {
            if (cntlid != 0xffff or sqsize != 31) return error.Protocol;
            t.kato.store(get(u32, cmd, 48), .release);
            _ = t.admins.fetchAdd(1, .monotonic);
        } else {
            if (cntlid != 0x1234 or get(u32, cmd, 48) != 0 or self.qid > t.config.queues or sqsize > t.config.mqes) return error.Protocol;
            self.pending = try t.allocator.alloc(?Write, @as(usize, sqsize) + 1);
            @memset(self.pending, null);
            _ = t.ios.fetchAdd(1, .monotonic);
        }
        try self.complete(h.cid(), 0x1234, 0);
    }

    fn complete(self: *Client, id: u16, result: u64, status: u16) !void {
        var resp = Header.init(.resp);
        put(u64, &resp.bytes, 8, result);
        put(u16, &resp.bytes, 18, self.qid);
        put(u16, &resp.bytes, 20, id);
        put(u16, &resp.bytes, 22, status << 1 | 1);
        try resp.send(self.s, 0, &.{});
    }

    fn sendData(self: *Client, id: u16, bytes: []const u8, drop: bool) !void {
        const cfg = self.t.config;
        var pos: usize = 0;
        while (pos < bytes.len) {
            const end = @min(bytes.len, pos + cfg.c2h_chunk);
            const flags: u8 = if (end != bytes.len) 0 else if (cfg.success) 12 else 4;
            var h = Header.transfer(.c2h, id, 0, @intCast(pos), @intCast(end - pos), flags);
            if (drop) {
                // Break the stream inside the data payload, even for one LBA.
                h.bytes[3] = 24;
                put(u32, &h.bytes, 4, @intCast(24 + end - pos));
                try self.s.send(h.bytes[0..24]);
                try self.s.send(bytes[pos..][0 .. (end - pos) / 2]);
                return error.Disconnected;
            }
            try h.send(self.s, 0, bytes[pos..end]);
            pos = end;
        }
        if (!cfg.success) try self.complete(id, 0, 0);
    }

    fn admin(self: *Client, id: u16, cmd: *const [64]u8) !void {
        const cfg = self.t.config;
        if (cmd[39] != 0x5a) return error.Protocol;
        if (cmd[0] == 0x7f) {
            const reg = get(u32, cmd, 44);
            if (cmd[4] == 0 and reg == 0x14 and get(u64, cmd, 48) == 0x460001) {
                self.enabled = true;
                return self.complete(id, 0, 0);
            }
            if (cmd[4] != 4 or cmd[40] != @intFromBool(reg == 0)) return error.Protocol;
            const result: u64 = switch (reg) {
                0 => @as(u64, cfg.mqes) | (1 << 37),
                8 => 0x10400,
                0x1c => blk: {
                    self.ready_polls += 1;
                    break :blk @intFromBool(self.enabled and self.ready_polls > cfg.ready_after);
                },
                else => return error.Protocol,
            };
            return self.complete(id, result, 0);
        }
        if (!self.enabled or self.ready_polls <= cfg.ready_after) return error.Sequence;
        var buf: [4096]u8 = @splat(0);
        const nsid = get(u32, cmd, 4);
        const size = get(u32, cmd, 32);
        switch (cmd[0]) {
            6 => {
                if (size != 4096 or self.discovery_ctrl) return error.Protocol;
                switch (cmd[40]) {
                    1 => {
                        buf[76] = if (cfg.ana) 8 else 0;
                        buf[77] = cfg.mdts;
                        put(u16, &buf, 78, 0x1234);
                        put(u16, &buf, 320, 10);
                        put(u16, &buf, 514, cfg.mqes);
                        put(u32, &buf, 516, cfg.nsid);
                        put(u32, &buf, 536, 1 | (1 << 20));
                        put(u32, &buf, 1792, 4 + cfg.inline_bytes / 16);
                    },
                    2 => if (nsid < cfg.nsid) {
                        put(u32, &buf, 0, cfg.nsid);
                    },
                    0 => {
                        if (nsid != cfg.nsid) return error.Protocol;
                        put(u64, &buf, 0, self.t.backing.len >> cfg.lba_shift);
                        buf[25] = 1;
                        buf[26] = 1;
                        buf[134] = cfg.lba_shift;
                        put(u32, &buf, 92, 7);
                    },
                    else => return error.Protocol,
                }
                return self.sendData(id, &buf, false);
            },
            9 => {
                if (cmd[40] != 7 or get(u16, cmd, 44) != get(u16, cmd, 46)) return error.Protocol;
                const grant = @min(get(u16, cmd, 44), cfg.queues - 1);
                return self.complete(id, @as(u64, grant) * 0x10001, 0);
            },
            0x18 => {
                _ = self.t.keepalives.fetchAdd(1, .monotonic);
                return self.complete(id, 0, 0);
            },
            2 => {
                if (size > buf.len or nsid != 0xffffffff or size != (get(u32, cmd, 42) + 1) * 4) return error.Protocol;
                if (cmd[40] == 0x0c and cmd[41] == 1 and cfg.ana) {
                    _ = self.t.ana_logs.fetchAdd(1, .monotonic);
                    put(u16, &buf, 8, 2);
                    put(u32, &buf, 16, 2);
                    buf[32] = 3;
                    put(u32, &buf, 48, 7);
                    buf[64] = self.t.ana_state.load(.acquire);
                } else if (cmd[40] == 0x70 and self.discovery_ctrl) {
                    try self.discoveryPage(get(u64, cmd, 48), buf[0..size]);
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
            _ = try std.fmt.bufPrint(r[256..512], "{s}.{d}", .{ t.config.subnqn, self.gen });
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
        if (size != (1 + @as(u64, get(u16, cmd, 48))) << cfg.lba_shift or
            (cfg.mdts != 0 and cfg.mdts < 20 and size > @as(u32, 4096) << @intCast(cfg.mdts))) return error.Protocol;
        if (off > t.backing.len or size > t.backing.len - off) return self.complete(id, 0, 0x80);
        if (cmd[0] == 2) {
            if (cmd[39] != 0x5a or h.payloadLen() != 0) return error.Protocol;
            _ = t.reads.fetchAdd(1, .monotonic);
            _ = t.largest_read.fetchMax(size, .monotonic);
            _ = t.queues_used.fetchOr(@as(u32, 1) << @truncate(self.qid - 1), .monotonic);
            const ms = t.slow_ms.load(.acquire);
            if (ms > 0) net.sleep(ms);
            var drop = t.drop_reads.load(.acquire);
            while (drop != 0) drop = t.drop_reads.cmpxchgStrong(drop, drop - 1, .acq_rel, .acquire) orelse break;
            _ = c.pthread_rwlock_rdlock(&t.memory);
            defer _ = c.pthread_rwlock_unlock(&t.memory);
            return self.sendData(id, t.backing[off..][0..size], drop != 0);
        }
        if (cmd[0] != 1) return error.Protocol;
        _ = t.writes.fetchAdd(1, .monotonic);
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
        _ = c.pthread_rwlock_wrlock(&self.t.memory);
        defer _ = c.pthread_rwlock_unlock(&self.t.memory);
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
        if (w.pos == w.size) {
            self.pending[id] = null;
            return self.complete(id, 0, 0);
        }
        if (w.pos == w.end) try self.r2t(id);
    }
};
