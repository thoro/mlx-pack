//! NVMe/TCP common headers. Payloads never pass through the header buffer.
const std = @import("std");
const net = @import("net.zig");

pub const Kind = enum(u8) {
    ic_req = 0,
    ic_resp = 1,
    h2c_term = 2,
    c2h_term = 3,
    cmd = 4,
    resp = 5,
    h2c = 6,
    c2h = 7,
    r2t = 9,
    _,

    fn length(k: Kind) u8 {
        return switch (k) {
            .ic_req, .ic_resp => 128,
            .cmd => 72,
            .resp, .h2c_term, .c2h_term, .h2c, .c2h, .r2t => 24,
            else => 0,
        };
    }
};

pub const last = 4;
pub const success = 8;
pub const Error = net.Error || error{ Protocol, Terminated, DataRange, Sequence };

/// Read an unaligned little-endian wire field.
pub inline fn get(comptime T: type, buf: []const u8, off: usize) T {
    return std.mem.readInt(T, buf[off..][0..@sizeOf(T)], .little);
}

/// Write an unaligned little-endian wire field.
pub inline fn put(comptime T: type, buf: []u8, off: usize, n: T) void {
    std.mem.writeInt(T, buf[off..][0..@sizeOf(T)], n, .little);
}

pub const Header = struct {
    bytes: [256]u8 = @splat(0),

    /// Build a header with zeroed reserved fields and no negotiated digests.
    pub fn init(k: Kind) Header {
        var h: Header = .{};
        h.bytes[0] = @backingInt(k);
        h.bytes[2] = k.length();
        put(u32, &h.bytes, 4, k.length());
        return h;
    }

    /// Return the transport PDU type.
    pub fn kind(h: *const Header) Kind {
        return @fromBackingInt(h.bytes[0]);
    }

    /// Get the command identifier from a capsule, data PDU or R2T.
    pub fn cid(h: *const Header) u16 {
        return get(u16, &h.bytes, switch (h.kind()) {
            .cmd => 10,
            .resp => 20,
            else => 8,
        });
    }

    /// Access the 64-byte NVMe submission queue entry.
    pub fn command(h: *Header) *[64]u8 {
        return h.bytes[8..72];
    }

    /// Data bytes on the wire, excluding padding and headers.
    pub fn payloadLen(h: *const Header) u32 {
        return get(u32, &h.bytes, 4) - @max(h.bytes[2], h.bytes[3]);
    }

    /// Fill the shared data and ready-to-transfer fields.
    pub fn transfer(k: Kind, id: u16, tag: u16, off: u32, length: u32, flags: u8) Header {
        var h = init(k);
        h.bytes[1] = flags;
        put(u16, &h.bytes, 8, id);
        put(u16, &h.bytes, 10, tag);
        put(u32, &h.bytes, 12, off);
        put(u32, &h.bytes, 16, length);
        return h;
    }

    /// Send a header, negotiated dword padding and an optional borrowed payload.
    pub fn send(h: *Header, s: net.Stream, pda: u8, payload: []const u8) Error!void {
        var size = h.bytes[2];
        if (payload.len > 0) {
            if (pda > 31) return error.Protocol;
            size = std.mem.alignForwardAnyAlign(u8, size, 4 * (pda + 1));
            h.bytes[3] = size;
            if (payload.len > @as(u32, std.math.maxInt(u32)) - size) return error.DataRange;
            put(u32, &h.bytes, 4, @intCast(size + payload.len));
        }
        try s.send(h.bytes[0..size]);
        try s.send(payload);
    }

    /// Validate framing and consume padding, leaving only data in the stream.
    pub fn receive(s: net.Stream) Error!Header {
        var h: Header = .{};
        try s.receive(h.bytes[0..8]);
        const k = h.kind();
        const flags = h.bytes[1];
        const hlen = h.bytes[2];
        const pdo = h.bytes[3];
        const plen = get(u32, &h.bytes, 4);
        if (hlen == 0 or hlen != k.length() or plen < hlen) return error.Protocol;
        const allowed: u8 = switch (k) {
            .c2h => last | success,
            .h2c => last,
            else => 0,
        };
        if (flags & ~allowed != 0 or (flags & success != 0 and flags & last == 0))
            return error.Protocol;
        try s.receive(h.bytes[8..hlen]);
        switch (k) {
            .c2h_term, .h2c_term => {
                if (pdo != 0 or plen > 152) return error.Protocol;
                try s.receive(h.bytes[hlen..plen]);
                return error.Terminated;
            },
            .cmd, .c2h, .h2c => {
                if (pdo == 0) {
                    if (k != .cmd or plen != hlen) return error.Protocol;
                } else {
                    if (pdo < hlen or pdo % 4 != 0 or pdo >= plen) return error.Protocol;
                    if (k != .cmd and get(u32, &h.bytes, 16) != plen - pdo) return error.Protocol;
                    try s.receive(h.bytes[hlen..pdo]);
                }
            },
            else => if (pdo != 0 or plen != hlen) return error.Protocol,
        }
        return h;
    }
};

/// Issue a best-effort termination only for local protocol errors.
pub fn terminate(s: net.Stream, k: Kind, err: anyerror) void {
    const status: u16 = switch (err) {
        error.Protocol => 1,
        error.Sequence => 2,
        error.DataRange => 4,
        else => return,
    };
    var h = Header.init(k);
    put(u16, &h.bytes, 8, status);
    h.send(s, 0, &.{}) catch {};
}

test "all transport PDUs and CPDA padding over a stream" {
    const c = std.c;
    var pair: [2]c_int = undefined;
    try std.testing.expectEqual(0, c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &pair));
    const a = net.Stream{ .fd = pair[0], .deadline = net.until(500) };
    const b = net.Stream{ .fd = pair[1], .deadline = a.deadline };
    defer a.close();
    defer b.close();
    for ([_]Kind{ .ic_req, .ic_resp, .cmd, .resp, .h2c, .c2h, .r2t, .h2c_term, .c2h_term }) |k| {
        if (k == .h2c_term or k == .c2h_term) {
            terminate(a, k, error.Protocol);
            try std.testing.expectError(error.Terminated, Header.receive(b));
            continue;
        }
        var original = switch (k) {
            .c2h, .h2c, .r2t => Header.transfer(k, 0x1234, 33, 4096, 4, if (k == .c2h) last | success else 0),
            else => Header.init(k),
        };
        const data = k == .cmd or k == .c2h or k == .h2c;
        try original.send(a, 16, if (data) "abcd" else "");
        const h = try Header.receive(b);
        try std.testing.expectEqualSlices(u8, &original.bytes, &h.bytes);
        if (data) {
            try std.testing.expectEqual(@as(u8, if (k == .cmd) 136 else 68), h.bytes[3]);
            var payload: [4]u8 = undefined;
            try b.receive(&payload);
            try std.testing.expectEqualStrings("abcd", &payload);
        }
    }
}

test "bad PDU types, digest flags, success without last and conflicting lengths are rejected" {
    const c = std.c;
    for ([_][2]u8{ .{ 0, 8 }, .{ 1, 1 }, .{ 1, success }, .{ 2, 25 }, .{ 3, 20 }, .{ 4, 23 }, .{ 16, 8 } }) |change| {
        var pair: [2]c_int = undefined;
        try std.testing.expectEqual(0, c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &pair));
        const a = net.Stream{ .fd = pair[0], .deadline = net.until(500) };
        const b = net.Stream{ .fd = pair[1], .deadline = a.deadline };
        defer a.close();
        defer b.close();
        var h = Header.transfer(.c2h, 1, 0, 0, 4, last);
        h.bytes[3] = 24;
        h.bytes[4] = 28;
        h.bytes[change[0]] = change[1];
        try a.send(h.bytes[0..28]);
        try std.testing.expectError(error.Protocol, Header.receive(b));
    }
}
