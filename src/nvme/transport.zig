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
    max_bytes: u32 = 1024 * 1024,
};

pub const Error = wire.Error || error{ CommandFailed, Unsupported, Inaccessible, InvalidOptions, NoNamespace, ReadOnly, OutOfRange };

pub const Completion = struct {
    value: u64 = 0,
    status: u16 = 0,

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

pub const Connection = struct {
    fd: c_int,
    cpda: u8,
    max_h2c: u32,
    timeout_ms: u32,
    cntlid: u16,

    /// Start a command with a fresh timeout.
    pub fn stream(self: Connection) net.Stream {
        return .{ .fd = self.fd, .deadline = net.until(self.timeout_ms) };
    }

    /// Negotiate NVMe/TCP, then connect a queue to a dynamic or existing controller.
    pub fn open(path: Path, opt: Options, qid: u16, sqsize: u16, cntlid: u16) Error!Connection {
        if (!validNqn(opt.host_nqn) or !validNqn(path.subnqn) or opt.timeout_ms == 0) return error.InvalidOptions;
        const s = try net.connect(path.address, path.port, net.until(opt.timeout_ms));
        errdefer s.close();
        var req = Header.init(.ic_req);
        try req.send(s, 0, &.{});
        const resp = try Header.receive(s);
        const max = get(u32, &resp.bytes, 12);
        if (resp.kind() != .ic_resp or get(u16, &resp.bytes, 8) != 0 or resp.bytes[10] > 31 or
            resp.bytes[11] != 0 or max < 4096 or max % 4 != 0)
            return error.Unsupported;
        var conn: Connection = .{ .fd = s.fd, .cpda = resp.bytes[10], .max_h2c = max, .timeout_ms = opt.timeout_ms, .cntlid = cntlid };
        var data: [1024]u8 = @splat(0);
        @memcpy(data[0..16], &opt.host_id);
        put(u16, &data, 16, cntlid);
        @memcpy(data[256..][0..path.subnqn.len], path.subnqn);
        @memcpy(data[512..][0..opt.host_nqn.len], opt.host_nqn);
        var cmd = Request.init(0x7f, 1, &.{}, &data, true);
        put(u16, cmd.header.command(), 42, qid);
        put(u16, cmd.header.command(), 44, sqsize);
        if (qid == 0) put(u32, cmd.header.command(), 48, opt.kato_ms);
        const result = try conn.run(&cmd, conn.stream().deadline);
        if (result & 0x60000 != 0) return error.Unsupported; // Authentication required.
        if (qid == 0) {
            conn.cntlid = @truncate(result);
            if (conn.cntlid > 0xffef) return error.Protocol;
        }
        return conn;
    }

    /// Run one command to completion on an otherwise idle queue.
    pub fn run(self: Connection, req: *Request, deadline: u64) Error!u64 {
        const s: net.Stream = .{ .fd = self.fd, .deadline = deadline };
        return self.execute(s, req) catch |err| {
            wire.terminate(s, .h2c_term, err);
            return err;
        };
    }

    fn execute(self: Connection, s: net.Stream, req: *Request) Error!u64 {
        try req.send(s, self.cpda, 0);
        while (true) {
            if (net.now() >= s.deadline) return error.Timeout;
            const h = try Header.receive(s);
            if (h.cid() != 0) return error.Sequence;
            if (try req.advance(self, s, &h, null)) |completion| return completion.check();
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
                return .{ .status = status, .value = get(u64, &h.bytes, 8) };
            },
            .c2h => {
                if (off != req.progress or off > req.dst.len or len > req.dst.len - off) return error.DataRange;
                const end = off + len;
                if ((h.bytes[1] & wire.last != 0) != (end == req.dst.len)) return error.Sequence;
                try s.receive(req.dst[off..end]);
                req.progress = end;
                if (h.bytes[1] & wire.success != 0) return .{};
            },
            .r2t => {
                if (off != req.progress or len == 0 or off > req.src.len or len > req.src.len - off) return error.DataRange;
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
    try t.expectEqualSlices(u8, &.{ 2, 0, 24, 0, 24, 0, 0, 0, 4, 0 }, term[0..10]);
}
