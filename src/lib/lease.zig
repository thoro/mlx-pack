//! One preassigned slot per host. Callers serialize operations for the same
//! slot. Hosts must agree on time and bound write latency below the lease.
const std = @import("std");
const disk = @import("format.zig");
const BlockDev = @import("blockdev.zig").BlockDev;
const Allocator = std.mem.Allocator;

pub const Host = struct {
    slot: u8,
    id: u64,
    name: []const u8,
    heartbeat_ms: u32 = 30_000,
    lease_ms: u32 = 5_000,
};

pub const Clock = struct {
    ctx: *anyopaque,
    nowFn: *const fn (*anyopaque) u64,
    sleepFn: *const fn (*anyopaque, u64) anyerror!void,

    /// Use the process I/O clock. The supplied I/O value must outlive the clock.
    pub fn system(io: *const std.Io) Clock {
        return .{ .ctx = @ptrCast(@constCast(io)), .nowFn = realNow, .sleepFn = realSleep };
    }

    fn realNow(ctx: *anyopaque) u64 {
        const io: *const std.Io = @ptrCast(@alignCast(ctx));
        return @intCast(std.Io.Timestamp.now(io.*, .real).toMilliseconds());
    }

    fn realSleep(ctx: *anyopaque, ms: u64) !void {
        const io: *const std.Io = @ptrCast(@alignCast(ctx));
        try io.sleep(.fromMilliseconds(@intCast(ms)), .awake);
    }

    /// Unix time in milliseconds, shared across hosts.
    pub fn now(c: Clock) u64 {
        return c.nowFn(c.ctx);
    }
};

const max_name = 127;
pub const max_pins = 244;
pub const Slot = struct {
    id: u64 = 0,
    heartbeat: u64 = 0,
    interval: u32 = 0,
    state: enum(u8) { idle, intent, held } = .idle,
    started: u64 = 0,
    expires: u64 = 0,
    lease_ms: u32 = 0,
    name_len: u8 = 0,
    name_buf: [max_name]u8 = undefined,
    confirmed: bool = false,
    count: u16 = 0,
    refs: [max_pins]disk.PackRef = undefined,

    /// Borrow the recorded host name.
    pub fn name(s: *const Slot) []const u8 {
        return s.name_buf[0..s.name_len];
    }

    /// Borrow the list of pack versions in use.
    pub fn pins(s: *const Slot) []const disk.PackRef {
        return s.refs[0..s.count];
    }

    /// Three missed heartbeat intervals are tolerated, including the boundary.
    pub fn live(s: *const Slot, now: u64) bool {
        return s.id != 0 and now -| s.heartbeat <= 3 * @as(u64, s.interval);
    }

    /// Check whether this version is protected from reclamation.
    pub fn protects(s: *const Slot, ref: disk.PackRef, now: u64) bool {
        if (!s.live(now)) return false;
        for (s.pins()) |p| if (p.eql(ref)) return true;
        return false;
    }

    fn encode(s: *const Slot) disk.Page {
        var buf: disk.Page = @splat(0);
        var w = std.Io.Writer.fixed(&buf);
        w.writeInt(u64, s.id, .little) catch unreachable;
        w.writeInt(u64, s.heartbeat, .little) catch unreachable;
        w.writeInt(u32, s.interval, .little) catch unreachable;
        w.writeByte(@backingInt(s.state)) catch unreachable;
        w.writeInt(u64, s.started, .little) catch unreachable;
        w.writeInt(u64, s.expires, .little) catch unreachable;
        w.writeInt(u32, s.lease_ms, .little) catch unreachable;
        w.writeByte(s.name_len) catch unreachable;
        w.writeAll(s.name()) catch unreachable;
        w.writeByte(@intFromBool(s.confirmed)) catch unreachable;
        w.writeInt(u16, s.count, .little) catch unreachable;
        for (s.pins()) |p| {
            w.writeInt(u64, p.id, .little) catch unreachable;
            w.writeInt(u64, p.generation, .little) catch unreachable;
        }
        std.mem.writeInt(u32, buf[disk.page - 4 ..], disk.Crc.hash(buf[0 .. disk.page - 4]), .little);
        return buf;
    }

    fn decode(buf: *const disk.Page) !Slot {
        if (std.mem.allEqual(u8, buf, 0)) return .{};
        if (disk.Crc.hash(buf[0 .. disk.page - 4]) != std.mem.readInt(u32, buf[disk.page - 4 ..], .little))
            return error.CorruptHostSlot;
        var r = std.Io.Reader.fixed(buf);
        var s: Slot = .{
            .id = try r.takeInt(u64, .little),
            .heartbeat = try r.takeInt(u64, .little),
            .interval = try r.takeInt(u32, .little),
            .state = std.enums.fromInt(@FieldType(Slot, "state"), try r.takeByte()) orelse return error.CorruptHostSlot,
            .started = try r.takeInt(u64, .little),
            .expires = try r.takeInt(u64, .little),
            .lease_ms = try r.takeInt(u32, .little),
            .name_len = try r.takeByte(),
        };
        if (s.name_len > max_name or s.id == 0 or s.interval == 0) return error.CorruptHostSlot;
        @memcpy(s.name_buf[0..s.name_len], try r.take(s.name_len));
        s.confirmed = try r.takeByte() == 1;
        s.count = try r.takeInt(u16, .little);
        if (s.count > max_pins) return error.CorruptHostSlot;
        for (s.refs[0..s.count]) |*p| {
            p.* = .{ .id = try r.takeInt(u64, .little), .generation = try r.takeInt(u64, .little) };
        }
        return s;
    }

    fn write(s: *const Slot, dev: BlockDev, index: u8) !void {
        try dev.writeAt(&s.encode(), address(index));
        try dev.flush();
    }
};

fn address(index: u8) u64 {
    return disk.host_offset + @as(u64, index) * disk.page;
}

/// Return a single slot. A torn pin is never treated as an empty slot.
pub fn readSlot(dev: BlockDev, index: u8) !Slot {
    var buf: disk.Page = undefined;
    try dev.readAt(&buf, address(index));
    return Slot.decode(&buf);
}

/// Read all slots in one device request. Free the result with the supplied allocator.
pub fn readAll(a: Allocator, dev: BlockDev) ![]Slot {
    const pages = try a.alloc(disk.Page, disk.host_count);
    defer a.free(pages);
    try dev.readAt(std.mem.sliceAsBytes(pages), disk.host_offset);
    const slots = try a.alloc(Slot, disk.host_count);
    errdefer a.free(slots);
    for (slots, pages) |*s, *buf| s.* = try Slot.decode(buf);
    return slots;
}

fn owned(dev: BlockDev, h: Host, now: u64) !Slot {
    if (h.id == 0 or h.heartbeat_ms == 0 or h.lease_ms < 2 or h.name.len > max_name) return error.InvalidHost;
    var s = try readSlot(dev, h.slot);
    if (s.id != 0 and h.id != s.id) return error.HostSlotInUse;
    if (s.expires > now and s.state != .idle) return error.LeaseBusy;
    if (!s.live(now)) s.count = 0;
    s.id = h.id;
    s.interval = h.heartbeat_ms;
    s.heartbeat = now;
    s.state = .idle;
    s.name_len = @intCast(h.name.len);
    @memcpy(s.name_buf[0..h.name.len], h.name);
    return s;
}

/// Low-level slot update. Unconfirmed pins block collection but cannot
/// establish continuity across heartbeats until the table has been checked.
pub fn writePins(dev: BlockDev, host: Host, refs: []const disk.PackRef, now: u64, confirmed: bool) !void {
    if (refs.len > max_pins) return error.HostSlotFull;
    var s = try owned(dev, host, now);
    s.confirmed = confirmed;
    s.count = @intCast(refs.len);
    @memcpy(s.refs[0..refs.len], refs);
    try s.write(dev, host.slot);
}

pub const Lease = struct {
    dev: BlockDev,
    index: u8,
    clock: Clock,
    slot: Slot,

    fn begin(dev: BlockDev, h: Host, clock: Clock) !Lease {
        const now = clock.now();
        var s = try owned(dev, h, now);
        s.state = .intent;
        s.started = now;
        s.lease_ms = h.lease_ms;
        // An intent must remain observable beyond its own waiting interval.
        s.expires = now + 2 * @as(u64, h.lease_ms);
        try s.write(dev, h.slot);
        return .{ .dev = dev, .index = h.slot, .clock = clock, .slot = s };
    }

    fn finish(l: *Lease, a: Allocator) !void {
        const scan_start = l.clock.now();
        const slots = try readAll(a, l.dev);
        defer a.free(slots);
        const now = l.clock.now();
        const own = &slots[l.index];
        if (now <= l.slot.started + l.slot.lease_ms or now >= l.slot.expires or
            own.id != l.slot.id or own.started != l.slot.started or own.state != .intent) return error.LeaseLost;
        for (slots, 0..) |*s, i| {
            if (i == l.index or s.state == .idle or s.expires <= scan_start) continue;
            // A live holder always wins. Simultaneous intents use the slot as tie breaker.
            if (s.state == .held or s.started > l.slot.started or
                (s.started == l.slot.started and i < l.index)) return error.LeaseBusy;
        }
        l.slot.state = .held;
        try l.extend(now);
    }

    /// Announce, wait strictly longer than the lease, then elect one writer.
    pub fn acquire(a: Allocator, dev: BlockDev, host: Host, clock: Clock) !Lease {
        var l = try begin(dev, host, clock);
        errdefer l.release() catch {};
        try clock.sleepFn(clock.ctx, @as(u64, host.lease_ms) + 1);
        try l.finish(a);
        return l;
    }

    fn extend(l: *Lease, now: u64) !void {
        l.slot.heartbeat = now;
        l.slot.expires = now + l.slot.lease_ms;
        try l.slot.write(l.dev, l.index);
        if (l.clock.now() >= l.slot.expires) return error.LeaseLost;
    }

    /// Called between bounded I/Os. An expired writer must restart from a fresh snapshot.
    pub fn renew(l: *Lease) !void {
        const now = l.clock.now();
        if (l.slot.state != .held or now < l.slot.heartbeat or now >= l.slot.expires) return error.LeaseLost;
        if (now - l.slot.heartbeat >= @min(l.slot.interval, l.slot.lease_ms / 2)) try l.extend(now);
    }

    /// Withdraw this intent, retaining the host's read pins.
    pub fn release(l: *Lease) !void {
        const now = l.clock.now();
        if (now >= l.slot.expires) return;
        l.slot.state = .idle;
        l.slot.expires = 0;
        l.slot.heartbeat = now;
        try l.slot.write(l.dev, l.index);
    }
};

test "racing intents elect one holder, renewal excludes a newcomer and expiry permits takeover" {
    const t = std.testing;
    const Fake = struct {
        fn now(ptr: *anyopaque) u64 {
            return @as(*u64, @ptrCast(@alignCast(ptr))).*;
        }
        fn sleep(ptr: *anyopaque, n: u64) !void {
            @as(*u64, @ptrCast(@alignCast(ptr))).* += n;
        }
    };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var d = try @import("blockdev_file.zig").create(t.io, tmp.dir, "ns", 2 << 20, 4096);
    defer d.close();
    var ms: u64 = 0;
    const c: Clock = .{ .ctx = &ms, .nowFn = Fake.now, .sleepFn = Fake.sleep };
    const a: Host = .{ .slot = 0, .id = 1, .name = "a", .lease_ms = 20 };
    const b: Host = .{ .slot = 255, .id = 2, .name = "b", .lease_ms = 20 };
    var first = try Lease.begin(d.dev(), a, c);
    ms += 1;
    var second = try Lease.begin(d.dev(), b, c);
    ms += 21;
    try t.expectError(error.LeaseBusy, first.finish(t.allocator));
    try first.release();
    try second.finish(t.allocator);
    first = try Lease.begin(d.dev(), a, c);
    for (0..2) |_| {
        ms += 11;
        try second.renew();
    }
    try t.expectError(error.LeaseBusy, first.finish(t.allocator));
    try first.release();
    ms += 21;
    try t.expectError(error.LeaseLost, second.renew());
    first = try Lease.acquire(t.allocator, d.dev(), a, c);
    try first.release();
    try t.expectEqual(.idle, (try readSlot(d.dev(), 0)).state);
    try t.expectError(error.HostSlotInUse, writePins(d.dev(), .{ .slot = 0, .id = 3, .name = "c" }, &.{}, ms, true));
    d.fault = .{ .op = .write, .prefix = 16 };
    try t.expectError(error.Io, writePins(d.dev(), b, &.{}, ms, true));
    try t.expectError(error.CorruptHostSlot, readSlot(d.dev(), b.slot));
    try t.expect(Clock.system(&t.io).now() > 0);
}
