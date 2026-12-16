//! Controller setup and synchronous admin commands. The admin connection has
//! one owner at a time, including after handoff to the pool monitor.
const std = @import("std");
const net = @import("net.zig");
const wire = @import("wire.zig");
const get = wire.get;
const put = wire.put;
const tcp = @import("transport.zig");
const Request = tcp.Request;
const Error = tcp.Error;
pub const Options = tcp.Options;
pub const Path = tcp.Path;

pub const Info = struct {
    mdts: u8,
    ioccsz: u32,
    kas: u16,
    nn: u32,
    maxcmd: u16,
    ana: bool,
    inline_bytes: u32,
};

pub const Namespace = struct {
    nsid: u32,
    lba_bytes: u32,
    capacity_bytes: u64,
    group: u32,

    /// Interpret FLBAS including the two high index bits from NVMe 2.0.
    pub fn parse(nsid: u32, buf: *const [4096]u8) Error!Namespace {
        const size = get(u64, buf, 0);
        if (size == 0) return error.NoNamespace;
        const fmt = (buf[26] & 15) | ((buf[26] & 0x60) >> 1);
        if (fmt > buf[25]) return error.Protocol;
        const off = 128 + @as(usize, fmt) * 4;
        const ds = buf[off + 2];
        if (get(u16, buf, off) != 0 or ds < 9 or ds > 31) return error.Unsupported;
        const lba = @as(u32, 1) << @intCast(ds);
        if (size > std.math.maxInt(u64) / @as(u64, lba)) return error.Protocol;
        return .{ .nsid = nsid, .lba_bytes = lba, .capacity_bytes = size * lba, .group = get(u32, buf, 92) };
    }
};

pub const Controller = struct {
    conn: tcp.Connection,
    cap: u64 = 0,
    version: u32 = 0,

    /// Connect the admin queue, enable the controller and wait for CSTS.RDY.
    pub fn open(path: Path, opt: Options) Error!Controller {
        var ctrl: Controller = .{ .conn = try tcp.Connection.open(path, opt, 0, 31, 0xffff) };
        errdefer ctrl.close();
        ctrl.cap = try ctrl.property(0, null, ctrl.conn.stream().deadline);
        ctrl.version = @truncate(try ctrl.property(8, null, ctrl.conn.stream().deadline));
        const mpsmin = (ctrl.cap >> 48) & 15;
        const cc = 1 | (mpsmin << 7) | (6 << 16) | (4 << 20);
        _ = try ctrl.property(0x14, cc, ctrl.conn.stream().deadline);
        const limit = net.until(@intCast((((ctrl.cap >> 24) & 255) + 1) * 500));
        while (net.now() < limit) {
            const csts = try ctrl.property(0x1c, null, @min(limit, ctrl.conn.stream().deadline));
            if (csts & 2 != 0) return error.CommandFailed;
            if (csts & 1 != 0) return ctrl;
            net.sleep(1);
        }
        return error.Timeout;
    }

    /// Close the admin queue.
    pub fn close(self: Controller) void {
        self.conn.stream().close();
    }

    fn property(self: Controller, offset: u32, value: ?u64, deadline: u64) Error!u64 {
        var req = Request.init(0x7f, if (value == null) 4 else 0, &.{}, &.{}, false);
        const cmd = req.header.command();
        cmd[40] = @intFromBool(offset == 0); // CAP is the only 64-bit property here.
        put(u32, cmd, 44, offset);
        if (value) |v| put(u64, cmd, 48, v);
        return self.conn.run(&req, deadline);
    }

    fn identify(self: Controller, cns: u8, nsid: u32, buf: *[4096]u8) Error!void {
        var req = Request.init(6, nsid, buf, &.{}, false);
        req.header.command()[40] = cns;
        _ = try self.conn.run(&req, self.conn.stream().deadline);
    }

    /// Read transfer limits, namespace count and optional ANA support.
    pub fn info(self: Controller) Error!Info {
        var buf: [4096]u8 = undefined;
        try self.identify(1, 0, &buf);
        const ioccsz = get(u32, &buf, 1792);
        // TCP uses a zero SGL offset. Fall back to R2T on other layouts.
        const usable = get(u16, &buf, 1800) == 0 and get(u32, &buf, 536) & (1 << 20) != 0;
        return .{
            .mdts = buf[77],
            .ioccsz = ioccsz,
            .kas = get(u16, &buf, 320),
            .nn = get(u32, &buf, 516),
            .maxcmd = get(u16, &buf, 514),
            .ana = buf[76] & 8 != 0,
            .inline_bytes = if (usable) (ioccsz -| 4) *| 16 else 0,
        };
    }

    /// Read up to 1024 active namespace IDs strictly greater than 'after'.
    pub fn active(self: Controller, after: u32, ids: *[1024]u32) Error![]u32 {
        var buf: [4096]u8 = undefined;
        try self.identify(2, after, &buf);
        var prev = after;
        for (ids, 0..) |*entry, i| {
            const id = get(u32, &buf, i * 4);
            if (id == 0) return ids[0..i];
            if (id <= prev or id == 0xffffffff) return error.Protocol;
            entry.* = id;
            prev = id;
        }
        return ids;
    }

    /// Check the requested namespace against the active list before identifying it.
    pub fn namespace(self: Controller, nsid: u32) Error!Namespace {
        if (nsid == 0 or nsid == 0xffffffff) return error.NoNamespace;
        var ids: [1024]u32 = undefined;
        const list = try self.active(nsid - 1, &ids);
        if (list.len == 0 or list[0] != nsid) return error.NoNamespace;
        var buf: [4096]u8 = undefined;
        try self.identify(0, nsid, &buf);
        return Namespace.parse(nsid, &buf);
    }

    /// Bound a command by the controller's page size, MDTS, NLB and caller cap.
    pub fn transferLimit(self: Controller, mdts: u8, lba: u32, cap: u32) Error!u32 {
        var limit = @min(cap, @as(u64, lba) * 65536);
        const exponent = 12 + ((self.cap >> 48) & 15) + mdts;
        if (mdts != 0 and exponent < 32) limit = @min(limit, @as(u32, 1) << @intCast(exponent));
        if (limit < lba) return error.InvalidOptions;
        return @intCast(limit - limit % lba);
    }

    /// Negotiate matching completion and submission queues, both zero-based.
    pub fn setQueues(self: Controller, count: u16) Error!u16 {
        if (count == 0) return error.InvalidOptions;
        var req = Request.init(9, 0, &.{}, &.{}, false);
        req.header.command()[40] = 7;
        put(u32, req.header.command(), 44, @as(u32, count - 1) * 0x10001);
        const result = try self.conn.run(&req, self.conn.stream().deadline);
        return @intCast(1 + @min(count - 1, result & 0xffff, (result >> 16) & 0xffff));
    }

    /// Refresh the controller keep-alive timer.
    pub fn keepAlive(self: Controller) Error!void {
        var req = Request.init(0x18, 0, &.{}, &.{}, false);
        _ = try self.conn.run(&req, self.conn.stream().deadline);
    }

    /// Get a dword-aligned portion of a controller-wide log.
    pub fn log(self: Controller, lid: u8, lsp: u8, offset: u64, buf: []u8) Error!void {
        if (buf.len == 0 or buf.len % 4 != 0 or buf.len > std.math.maxInt(u32) or offset % 4 != 0)
            return error.InvalidOptions;
        var req = Request.init(2, 0xffffffff, buf, &.{}, false);
        const cmd = req.header.command();
        cmd[40] = lid;
        cmd[41] = lsp;
        put(u32, cmd, 42, @intCast(buf.len / 4 - 1));
        put(u64, cmd, 48, offset);
        _ = try self.conn.run(&req, self.conn.stream().deadline);
    }

    /// Request group descriptors only (RGO), matching the namespace's ANAGRPID.
    pub fn checkAna(self: Controller, group: u32) Error!void {
        var page: [4096]u8 = undefined;
        try self.log(0x0c, 1, 0, &page);
        const count = get(u16, &page, 8);
        const size = 16 + @as(usize, count) * 32;
        var bytes: []u8 = &page;
        if (size > page.len) {
            bytes = std.heap.c_allocator.alloc(u8, size) catch return error.CommandFailed;
            errdefer std.heap.c_allocator.free(bytes);
            try self.log(0x0c, 1, 0, bytes);
            if (get(u16, bytes, 8) != count) return error.Inaccessible;
        }
        defer if (size > page.len) std.heap.c_allocator.free(bytes);
        for (0..count) |i| {
            const off = 16 + i * 32;
            if (get(u32, bytes, off) != group) continue;
            return switch (bytes[off + 16] & 15) {
                1, 2 => {},
                3, 4, 15 => error.Inaccessible,
                else => error.Protocol,
            };
        }
        return error.Inaccessible;
    }
};

test "LBA formats, metadata rejection and command limits" {
    const t = std.testing;
    var page: [4096]u8 = @splat(0);
    put(u64, &page, 0, 1234);
    page[25] = 18;
    page[26] = 0x22;
    page[202] = 9;
    const ns = try Namespace.parse(2, &page);
    try t.expectEqual(1234 * 512, ns.capacity_bytes);
    page[200] = 8;
    try t.expectError(error.Unsupported, Namespace.parse(2, &page));
    const ctrl = Controller{ .conn = undefined, .cap = 1 << 48 };
    try t.expectEqual(16384, try ctrl.transferLimit(1, 512, 100000));
    try t.expectEqual(65536 * 512, try ctrl.transferLimit(0, 512, 100000000));
    try t.expectEqual(8192, try ctrl.transferLimit(255, 4096, 9000));
    try t.expectError(error.InvalidOptions, ctrl.transferLimit(1, 4096, 4000));
}
