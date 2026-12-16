const std = @import("std");
const t = std.testing;
const net = @import("net.zig");
const ctrl = @import("controller.zig");
const discovery = @import("discovery.zig");
const Target = @import("emu_target.zig").Target;
const options: ctrl.Options = .{ .host_id = @splat(1), .host_nqn = "nqn.2026-01.test:host" };

test "numeric addresses" {
    try t.expectError(error.BadAddress, net.connect("bad", 1, net.until(10)));
}

test "admin Connect, readiness polling, identify and queue negotiation" {
    var mem: [16384]u8 = undefined;
    const target = try Target.start(t.allocator, &mem, .{ .nsid = 3, .cpda = 31, .queues = 2, .ready_after = 2, .c2h_chunk = 512, .success = false });
    defer target.stop();
    const c = try ctrl.Controller.open(target.path(), options);
    defer c.close();
    try t.expectEqual(0x1234, c.conn.cntlid);
    try t.expectEqual(0x10400, c.version);
    try t.expectEqual(10000, target.kato.load(.acquire));
    const info = try c.info();
    try t.expectEqual(3, info.nn);
    try t.expectEqual(10, info.kas);
    try t.expectEqual(8, info.mdts);
    try t.expectEqual(516, info.ioccsz);
    try t.expectEqual(8192, info.inline_bytes);
    const ns = try c.namespace(3);
    try t.expectEqual(mem.len, ns.capacity_bytes);
    try t.expectEqual(4096, ns.lba_bytes);
    try t.expectError(error.NoNamespace, c.namespace(2));
    try c.checkAna(ns.group);
    try t.expectEqual(2, try c.setQueues(4));
    try c.keepAlive();
    try t.expectEqual(1, target.keepalives.load(.acquire));
}

test "discovery retries changed generation and parses every page" {
    const target = try Target.start(t.allocator, &.{}, .{});
    defer target.stop();
    target.change_gen.store(true, .release);
    const list = try discovery.discover(t.allocator, "127.0.0.1", target.port, options);
    defer list.deinit();
    try t.expectEqual(2, list.generation);
    try t.expectEqual(11, list.entries.len);
    try t.expectEqual(10, target.log_pages.load(.acquire));
    try t.expectEqual(0, target.kato.load(.acquire));
    for (list.entries, 1..) |entry, i| {
        try t.expectEqual(3, entry.trtype);
        try t.expectEqual(1, entry.adrfam);
        try t.expectEqual(2, entry.subtype);
        try t.expectEqual(i, entry.portid);
        try t.expectEqual(0xffff, entry.cntlid);
        try t.expectEqual(target.port, try std.fmt.parseInt(u16, entry.trsvcid, 10));
        try t.expectEqualStrings("127.0.0.1", entry.traddr);
        try t.expectEqualStrings("nqn.2026-01.test:memory.2", entry.subnqn);
    }
}
