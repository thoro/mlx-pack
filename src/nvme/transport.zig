//! One NVMe/TCP connection. Admin commands run synchronously, I/O uses the
//! same state machine with completions dispatched by command ID.
const std = @import("std");
const net = @import("net.zig");
const wire = @import("wire.zig");
const Header = wire.Header;
const get = wire.get;
const put = wire.put;

pub const Path = struct {
    address: []const u8,
    port: u16 = 4420,
    subnqn: []const u8,
};

pub const Options = struct {
    host_id: [16]u8,
    host_nqn: []const u8,
    kato_ms: u32 = 10000,
    timeout_ms: u32 = 5000,
    ana_poll_ms: u32 = 1000,
    nsid: u32 = 1,
    queues: u16 = 4,
    depth: u16 = 32,
    /// Optional per-I/O-connection sizes. Zero leaves the OS default.
    buffers: net.Buffers = .{},
    /// Request CATTR bit 2 only on targets known to support it.
    disable_sqflow: bool = false,
    max_bytes: u32 = 1024 * 1024,

    /// Check host identity before opening any sockets.
    pub fn validHost(self: Options) bool {
        return validNqn(self.host_nqn) and !std.mem.allEqual(u8, &self.host_id, 0);
    }
};

pub const Error = wire.Error || error{ CommandFailed, RestartDiscovery, Unsupported, Inaccessible, InvalidOptions, NoNamespace, ReadOnly, OutOfRange };

pub const Completion = struct {
    value: u64 = 0,
    status: u16 = 0,
    sqhd: ?u16 = null,

    /// Map command status without treating the phase tag or DNR as a status code.
    pub fn check(self: Completion) Error!u64 {
        return switch (self.status) {
            0 => self.value,
            0x20, 0x182 => error.ReadOnly,
            0x80 => error.OutOfRange,
            0x301, 0x302, 0x303 => error.Inaccessible,
            else => error.CommandFailed,
        };
    }
};

/// Only response capsules carry SQHD. A data-only SUCCESS retires the
/// command ID without releasing an entry in a flow-controlled queue.
pub const Flow = struct {
    head: ?u16,
    depth: usize,
    unreported: usize = 0,

    /// Check whether all available SQ credits were consumed.
    pub fn full(self: Flow) bool {
        return self.unreported == self.depth;
    }

    /// Reserve a credit for the next command if SQ flow control is enabled.
    pub fn reserve(self: *Flow) void {
        if (self.head != null) self.unreported += 1;
    }

    /// Release credits covered by a valid head update.
    pub fn update(self: *Flow, sqhd: ?u16) error{Protocol}!void {
        const head = self.head orelse return;
        const next = sqhd orelse return;
        if (next > self.depth) return error.Protocol;
        const size = self.depth + 1;
        const consumed = (size + next - head) % size;
        // Concurrent completions can carry an older head snapshot.
        if (consumed <= self.unreported) {
            self.unreported -= consumed;
            self.head = next;
        }
    }
};

pub const Connection = struct {
    fd: c_int,
    cpda: u8,
    max_h2c: u32,
    timeout_ms: u32,
    cntlid: u16,
    initial_head: ?u16 = null,
    admin_flow: ?*Flow = null,

    /// Start a command with a fresh timeout.
    pub fn stream(self: Connection) net.Stream {
        return .{ .fd = self.fd, .deadline = net.until(self.timeout_ms) };
    }

    /// Negotiate NVMe/TCP, then connect a queue to a dynamic or existing controller.
    pub fn open(path: Path, opt: Options, qid: u16, sqsize: u16, cntlid: u16) Error!Connection {
        if (!opt.validHost() or !validNqn(path.subnqn) or opt.timeout_ms == 0) return error.InvalidOptions;
        const s = try net.connectWithBuffers(path.address, path.port, net.until(opt.timeout_ms), if (qid == 0) .{} else opt.buffers);
        errdefer s.close();
        var req = Header.init(.ic_req);
        try req.send(s, 0, &.{});
        var rx: wire.Incoming = .{};
        const resp = rx.read(s, .ic_resp) catch |err| {
            rx.report(s, .h2c_term, err);
            return err;
        };
        const max = get(u32, &resp.bytes, 12);
        if (get(u16, &resp.bytes, 8) != 0) {
            rx.fei = 8;
        } else if (resp.bytes[10] > 31) {
            rx.fei = 10;
        } else if (resp.bytes[11] != 0) {
            rx.fei = 11;
        } else if (max < 4096 or max % 4 != 0) {
            rx.fei = 12;
        }
        if (rx.fei != 0) {
            rx.report(s, .h2c_term, if (rx.fei == 8) error.Unsupported else error.Protocol);
            return error.Unsupported;
        }
        var conn: Connection = .{ .fd = s.fd, .cpda = resp.bytes[10], .max_h2c = max, .timeout_ms = opt.timeout_ms, .cntlid = cntlid };
        var data: [1024]u8 = @splat(0);
        @memcpy(data[0..16], &opt.host_id);
        put(u16, &data, 16, cntlid);
        @memcpy(data[256..][0..path.subnqn.len], path.subnqn);
        @memcpy(data[512..][0..opt.host_nqn.len], opt.host_nqn);
        var cmd = Request.init(0x7f, 1, &.{}, &data, true);
        put(u16, cmd.header.command(), 42, qid);
        put(u16, cmd.header.command(), 44, sqsize);
        if (opt.disable_sqflow) cmd.header.command()[46] = 4;
        if (qid == 0) put(u32, cmd.header.command(), 48, opt.kato_ms);
        const completion = try conn.runCompletion(&cmd, conn.stream().deadline);
        // Command-specific status 0x182 is Invalid Parameter on Connect.
        if (completion.status != 0) return error.CommandFailed;
        const result = completion.value;
        // A controller can keep flow control enabled even when asked to
        // disable it. The Connect response establishes the initial head.
        const sqhd = completion.sqhd orelse return error.Protocol;
        if (sqhd == 0xffff) {
            if (!opt.disable_sqflow) return error.Protocol;
        } else {
            if (sqhd > sqsize) return error.Protocol;
            conn.initial_head = sqhd;
        }
        if (result & 0x60000 != 0) return error.Unsupported; // Authentication required.
        conn.cntlid = @truncate(result);
        if (conn.cntlid > 0xffef or (qid != 0 and conn.cntlid != cntlid))
            return error.Protocol;
        return conn;
    }

    /// Run one command to completion on an otherwise idle queue.
    pub fn run(self: Connection, req: *Request, deadline: u64) Error!u64 {
        if (self.admin_flow) |flow| {
            if (flow.full()) return error.Sequence;
            flow.reserve();
        }
        const completion = try self.runCompletion(req, deadline);
        if (self.admin_flow) |flow| try flow.update(completion.sqhd);
        const cmd = req.header.command();
        if (cmd[0] == 6 and cmd[40] == 3 and (completion.status == 1 or completion.status == 2))
            return error.Unsupported;
        if (completion.status == 0x190 and cmd[0] == 2 and cmd[40] == 0x70)
            return error.RestartDiscovery;
        return completion.check();
    }

    fn runCompletion(self: Connection, req: *Request, deadline: u64) Error!Completion {
        const s: net.Stream = .{ .fd = self.fd, .deadline = deadline };
        var rx: wire.Incoming = .{};
        return self.execute(s, req, &rx) catch |err| {
            rx.report(s, .h2c_term, err);
            return err;
        };
    }

    fn execute(self: Connection, s: net.Stream, req: *Request, rx: *wire.Incoming) Error!Completion {
        try req.send(s, self.cpda, 0);
        while (true) {
            if (net.now() >= s.deadline) return error.Timeout;
            const h = try rx.read(s, .host);
            if (h.cid() != 0) return rx.invalidCid();
            if (try req.advance(self, s, h, null)) |completion| return completion;
        }
    }
};

fn validNqn(nqn: []const u8) bool {
    return nqn.len != 0 and nqn.len <= 223 and std.mem.findScalar(u8, nqn, 0) == null;
}

pub const Request = struct {
    header: Header,
    dst: []u8,
    src: []const u8,
    progress: u32 = 0,

    /// Build a capsule with either a transport SGL or a zero-offset in-capsule SGL.
    pub fn init(opcode: u8, nsid: u32, dst: []u8, src: []const u8, in_capsule: bool) Request {
        var req = Request{ .header = Header.init(.cmd), .dst = dst, .src = src };
        const cmd = req.header.command();
        cmd[0] = opcode;
        cmd[1] = 0x40; // PSDT = SGL, metadata pointer unused.
        put(u32, cmd, 4, nsid);
        put(u32, cmd, 32, @intCast(dst.len + src.len));
        cmd[39] = if (in_capsule) 0x01 else 0x5a;
        if (in_capsule) req.progress = @intCast(src.len);
        return req;
    }

    /// Submit a command and any in-capsule data as a single serialized PDU.
    pub fn send(req: *Request, s: net.Stream, cpda: u8, cid: u16) Error!void {
        put(u16, req.header.command(), 2, cid);
        try req.header.send(s, cpda, req.src[0..req.progress]);
    }

    /// Consume one response for this CID. Only the receiver advances progress.
    pub fn advance(req: *Request, conn: Connection, s: net.Stream, h: *const Header, tx: ?*net.Mutex) Error!?Completion {
        const off = get(u32, &h.bytes, 12);
        const len = get(u32, &h.bytes, 16);
        switch (h.kind()) {
            .resp => {
                const status = (get(u16, &h.bytes, 22) >> 1) & 0x7ff;
                if (status == 0 and req.progress != req.dst.len + req.src.len) return error.Sequence;
                return .{ .status = status, .value = get(u64, &h.bytes, 8), .sqhd = get(u16, &h.bytes, 16) };
            },
            .c2h => {
                if (req.dst.len == 0 or req.progress == req.dst.len) return error.Sequence;
                if (off > req.dst.len or len > req.dst.len - off) return error.DataRange;
                if (off != req.progress) return error.Sequence;
                const end = off + len;
                if ((h.bytes[1] & wire.last != 0) != (end == req.dst.len)) return error.Sequence;
                try s.receive(req.dst[off..end]);
                req.progress = end;
                if (h.bytes[1] & wire.success != 0) return .{};
            },
            .r2t => {
                if (len == 0 or off > req.src.len or len > req.src.len - off) return error.DataRange;
                if (off != req.progress) return error.Sequence;
                const end = off + len;
                if (tx) |mutex| mutex.lock();
                defer if (tx) |mutex| mutex.unlock();
                while (req.progress < end) {
                    const n = @min(end - req.progress, conn.max_h2c);
                    const next = req.progress + n;
                    var data = Header.transfer(.h2c, h.cid(), get(u16, &h.bytes, 10), req.progress, n, if (next == end) wire.last else 0);
                    try data.send(s, conn.cpda, req.src[req.progress..next]);
                    req.progress = next;
                }
            },
            else => return error.Sequence,
        }
        return null;
    }
};

test "transport SGL and inline Connect capsule have spec wire offsets" {
    const t = std.testing;
    var read = Request.init(2, 0x1234, &.{}, &.{}, false);
    try t.expectEqualSlices(u8, &.{ 4, 0, 72, 0, 72, 0, 0, 0, 2, 64, 0, 0, 52, 18, 0, 0 }, read.header.bytes[0..16]);
    try t.expectEqual(0x5a, read.header.bytes[47]);
    const data: [1024]u8 = @splat(0);
    const connect = Request.init(0x7f, 1, &.{}, &data, true);
    try t.expectEqualSlices(u8, &.{ 0, 4, 0, 0, 0, 0, 0, 1 }, connect.header.bytes[40..48]);
}

test "bad DATAO sends H2CTermReq without touching the read destination" {
    const t = std.testing;
    const c = std.c;
    var pair: [2]c_int = undefined;
    try t.expectEqual(0, c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &pair));
    const host = Connection{ .fd = pair[0], .cpda = 0, .max_h2c = 4096, .timeout_ms = 500, .cntlid = 7 };
    const peer = net.Stream{ .fd = pair[1], .deadline = net.until(500) };
    defer host.stream().close();
    defer peer.close();
    var bad = Header.transfer(.c2h, 0, 0, 0xfffffffc, 4, wire.last | wire.success);
    try bad.send(peer, 0, "evil");
    var dst: [4]u8 = @splat(22);
    var req = Request.init(2, 1, &dst, &.{}, false);
    try t.expectError(error.DataRange, host.run(&req, peer.deadline));
    try t.expect(std.mem.allEqual(u8, &dst, 22));
    _ = c.shutdown(pair[0], c.SHUT.WR);
    try t.expectEqual(wire.Kind.cmd, (try Header.receive(peer)).kind());
    var term: [24]u8 = undefined;
    try peer.receive(&term);
    try t.expectEqualSlices(u8, &.{ 2, 0, 24, 0, 48, 0, 0, 0, 4, 0 }, term[0..10]);
    try peer.receive(&term);
    try t.expectEqualSlices(u8, bad.bytes[0..24], &term);
}

test "malformed C2HTermReq length closes without a reciprocal TermReq" {
    const t = std.testing;
    const c = std.c;
    for ([_]u32{ 23, 153 }) |plen| {
        var pair: [2]c_int = undefined;
        try t.expectEqual(0, c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &pair));
        const host = Connection{ .fd = pair[0], .cpda = 0, .max_h2c = 4096, .timeout_ms = 500, .cntlid = 7 };
        const peer = net.Stream{ .fd = pair[1], .deadline = net.until(500) };
        defer host.stream().close();
        defer peer.close();
        var term = Header.init(.c2h_term);
        put(u32, &term.bytes, 4, plen);
        try peer.send(term.bytes[0..24]);
        var req = Request.init(0, 1, &.{}, &.{}, false);
        try t.expectError(error.Terminated, host.run(&req, peer.deadline));
        _ = c.shutdown(pair[0], c.SHUT.WR);
        try t.expectEqual(wire.Kind.cmd, (try Header.receive(peer)).kind());
        try t.expectError(error.Disconnected, Header.receive(peer));
    }
}

test "H2CTermReq identifies the bad header field and carries only header bytes" {
    const t = std.testing;
    const c = std.c;
    for ([_]u8{ 0, 1, 2, 3, 4, 8, 16, 20 }) |field| {
        var pair: [2]c_int = undefined;
        try t.expectEqual(0, c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &pair));
        const host = Connection{ .fd = pair[0], .cpda = 0, .max_h2c = 4096, .timeout_ms = 500, .cntlid = 7 };
        const peer = net.Stream{ .fd = pair[1], .deadline = net.until(500) };
        defer host.stream().close();
        defer peer.close();
        var bad = if (field == 20) Header.init(.resp) else Header.transfer(.c2h, 0, 0, 0, 4, wire.last);
        if (field != 20) {
            bad.bytes[3] = 24;
            bad.bytes[4] = 28;
        }
        bad.bytes[field] = switch (field) {
            0 => 6, // H2CData received by the host.
            2, 3 => 23,
            4 => 20,
            else => 1,
        };
        try peer.send(bad.bytes[0..24]);
        var dst: [4]u8 = undefined;
        var req = Request.init(2, 1, &dst, &.{}, false);
        try t.expectError(error.Protocol, host.run(&req, peer.deadline));
        _ = c.shutdown(pair[0], c.SHUT.WR);
        try t.expectEqual(wire.Kind.cmd, (try Header.receive(peer)).kind());
        var term: [24]u8 = undefined;
        try peer.receive(&term);
        try t.expectEqual(1, get(u16, &term, 8));
        try t.expectEqual(field, get(u32, &term, 10));
        const n = get(u32, &term, 4) - 24;
        try t.expect(n == 8 or n == 24);
        try peer.receive(term[0..n]);
        try t.expectEqualSlices(u8, bad.bytes[0..n], term[0..n]);
    }
}

test "in-range gaps in a data sequence are sequence errors" {
    const t = std.testing;
    const conn = Connection{ .fd = -1, .cpda = 0, .max_h2c = 4096, .timeout_ms = 500, .cntlid = 7 };
    var buf: [8]u8 = undefined;
    var read = Request.init(2, 1, &buf, &.{}, false);
    var write = Request.init(1, 1, &.{}, &buf, false);
    const data = Header.transfer(.c2h, 0, 0, 4, 4, wire.last);
    const r2t = Header.transfer(.r2t, 0, 7, 4, 4, 0);
    try t.expectError(error.Sequence, read.advance(conn, conn.stream(), &data, null));
    try t.expectError(error.Sequence, write.advance(conn, conn.stream(), &r2t, null));
}

test "unexpected C2HData on a write or after LAST is a sequence error" {
    const conn = Connection{ .fd = -1, .cpda = 0, .max_h2c = 4096, .timeout_ms = 500, .cntlid = 7 };
    var buf: [4]u8 = undefined;
    var read = Request.init(2, 1, &buf, &.{}, false);
    read.progress = buf.len;
    var write = Request.init(1, 1, &.{}, &buf, false);
    const data = Header.transfer(.c2h, 0, 0, 0, 4, wire.last);
    try std.testing.expectError(error.Sequence, write.advance(conn, conn.stream(), &data, null));
    try std.testing.expectError(error.Sequence, read.advance(conn, conn.stream(), &data, null));
}
