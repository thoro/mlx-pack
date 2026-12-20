const std = @import("std");
const Target = @import("emu").Target;

fn reply(comptime fmt: []const u8, args: anytype) !void {
    var buf: [128]u8 = undefined;
    const line = try std.fmt.bufPrint(&buf, fmt ++ "\n", args);
    if (std.c.write(1, line.ptr, line.len) != line.len) return error.NoDriver;
}

/// Run either or both loopback exports over one memory namespace and lock.
pub fn main(init: std.process.Init) !void {
    const a = std.heap.c_allocator;
    const backing = try a.alloc(u8, 64 << 20);
    defer a.free(backing);
    @memset(backing, 0);
    var memory: std.c.pthread_rwlock_t = .{};
    defer _ = std.c.pthread_rwlock_destroy(&memory);
    var active: ?*Target = try Target.start(a, backing, .{ .uuid = @splat(1), .shared_memory_lock = &memory });
    var snapshot: ?[]u8 = null;
    defer if (snapshot) |bytes| a.free(bytes);
    var second: ?*Target = null;
    defer if (second) |t| t.stop();
    defer if (active) |t| t.stop();
    const port = active.?.port;
    const spare = try Target.start(a, &.{}, .{});
    const alternate = spare.port;
    spare.stop();
    try reply("{d}", .{port});
    var cmd: u8 = undefined;
    while (std.c.read(0, @ptrCast(&cmd), 1) == 1) {
        switch (cmd) {
            'q' => break,
            'B' => {
                const before = active.?.read_bytes.load(.acquire);
                const start = std.Io.Timestamp.now(init.io, .awake);
                try reply("ok", .{});
                try init.io.sleep(.fromSeconds(10), .awake);
                const bytes = active.?.read_bytes.load(.acquire) - before;
                const ns = start.durationTo(.now(init.io, .awake)).nanoseconds;
                try reply("{d} {d}", .{ bytes, ns });
            },
            'p' => try reply("{d}", .{alternate}),
            'b', 'u', 'm', 'c' => {
                if (second != null) return error.AlreadyRunning;
                // A divergent copy can keep both UUIDs while losing a pack.
                if (cmd == 'c') {
                    _ = std.c.pthread_rwlock_rdlock(&memory);
                    defer _ = std.c.pthread_rwlock_unlock(&memory);
                    snapshot = try a.dupe(u8, backing);
                }
                second = try Target.start(a, snapshot orelse backing, .{
                    .shared_memory_lock = &memory,
                    .port = alternate,
                    .uuid = @splat(if (cmd == 'u') 2 else 1),
                    .nsid = if (cmd == 'm') 7 else 1,
                    .subnqn = if (cmd == 'm') "nqn.2026-01.test:moved" else "nqn.2026-01.test:memory",
                });
                try reply("ok", .{});
            },
            'z' => {
                second.?.stop();
                second = null;
                if (snapshot) |bytes| a.free(bytes);
                snapshot = null;
                try reply("ok", .{});
            },
            't', 'v' => {
                const t = if (cmd == 't') active.? else second.?;
                try reply("{d} {d} {d} {d}", .{
                    t.admins.load(.acquire), t.reads.load(.acquire),
                    t.writes.load(.acquire), t.flushes.load(.acquire),
                });
            },
            'd' => active.?.drop_reads.store(1, .release),
            'h' => {
                active.?.hold_drop.store(true, .release);
                active.?.drop_reads.store(1, .release);
                try reply("ok", .{});
            },
            's', 'w' => {
                const t = active.?;
                if (cmd == 'w') {
                    for (0..5000) |_| {
                        if (t.partial_reads.load(.acquire) > 0) break;
                        try init.io.sleep(.fromMilliseconds(1), .awake);
                    } else return error.NoRead;
                }
                t.stop();
                active = null;
                try reply("ok", .{});
            },
            'r', 'a', 'x', 'n', 'e' => {
                if (active != null) return error.AlreadyRunning;
                active = try Target.start(a, backing, .{
                    .shared_memory_lock = &memory,
                    .port = if (cmd == 'a' or cmd == 'x') alternate else port,
                    .uuid = @splat(if (cmd == 'n' or cmd == 'x') 2 else if (cmd == 'e') 0 else 1),
                });
                try reply("ok", .{});
            },
            else => return error.BadCommand,
        }
    }
}
