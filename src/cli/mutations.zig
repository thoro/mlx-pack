const std = @import("std");
const lib = @import("pack").lib;
const Library = lib.Library;
const cli = @import("main.zig");
const Context = cli.Context;
const Table = @import("table.zig").Table;

var interrupted: std.atomic.Value(bool) = .init(false);

fn interrupt(_: std.c.SIG) callconv(.c) void {
    interrupted.store(true, .release);
}

// Also allow cancellation during the writer election. The lease's errdefer
// withdraws the intent, just as it does on an error while streaming data.
fn wait(ctx: *anyopaque, ms: u64) !void {
    const io: *const std.Io = @ptrCast(@alignCast(ctx));
    const start = std.Io.Timestamp.now(io.*, .awake);
    while (!interrupted.load(.acquire)) {
        const elapsed = start.durationTo(.now(io.*, .awake)).toMilliseconds();
        if (elapsed >= ms) return;
        try io.sleep(.fromMilliseconds(@min(100, @as(i64, @intCast(ms)) - elapsed)), .awake);
    }
    return error.Interrupted;
}

const Progress = struct {
    io: std.Io,
    total: u64 = 0,
    written: u64 = 0,
    checked: u64 = 0,
    start: std.Io.Timestamp = undefined,
    last: std.Io.Timestamp = undefined,

    fn update(ptr: *anyopaque, phase: Library.Progress.Phase, bytes: u64) !void {
        const self: *Progress = @ptrCast(@alignCast(ptr));
        if (interrupted.load(.acquire)) return error.Interrupted;
        const now = std.Io.Timestamp.now(self.io, .awake);
        switch (phase) {
            .begin => {
                self.total = bytes;
                self.start = now;
                self.last = now;
                std.debug.print("Uploading {d} bytes with readback verification\n", .{bytes});
                return;
            },
            .write => self.written += bytes,
            .readback => self.checked += bytes,
        }
        if (self.last.durationTo(now).toSeconds() < 5) return;
        self.last = now;
        const done = self.written + self.checked;
        const elapsed = self.start.durationTo(now).nanoseconds;
        const remaining = (self.total - self.written) + (self.total - self.checked);
        const eta = @as(f64, @floatFromInt(remaining)) / @as(f64, @floatFromInt(done)) * @as(f64, @floatFromInt(elapsed)) / 1e9;
        std.debug.print("{d} bytes written, {d} bytes verified, {d:.2} MiB/s combined, ETA {d:.0} s\n", .{ self.written, self.checked, cli.rate(done, elapsed), eta });
    }
};

/// Stream through the library's lease and A/B commit. Include verification
/// and publication in the payload rate, excluding the fixed election delay.
pub fn upload(ctx: Context, library: *Library, name: []const u8, path: []const u8, list: ?[]const u8, create_only: bool) !void {
    const action: std.c.Sigaction = .{
        .handler = .{ .handler = interrupt },
        .mask = std.mem.zeroes(std.c.sigset_t),
        .flags = std.c.SA.RESTART,
    };
    std.posix.sigaction(.INT, &action, null);
    std.posix.sigaction(.TERM, &action, null);
    const dir = try std.Io.Dir.cwd().openDir(ctx.io, path, .{ .iterate = true });
    defer dir.close(ctx.io);
    const sources = try Library.Source.walk(ctx.a, ctx.io, dir);
    if (list) |file| try @import("checksums.zig").expect(ctx, sources, file);
    var progress: Progress = .{ .io = ctx.io };
    var writer: Library.Writer = .{
        .host = ctx.host,
        .clock = .system(&ctx.io),
        .create_only = create_only,
        .progress = .{ .ctx = &progress, .update = Progress.update },
    };
    writer.clock.sleepFn = wait;
    const ref = library.upload(writer, name, sources) catch |err| {
        switch (err) {
            error.PackExists => std.debug.print("Pack {s} already has a sealed version\n", .{name}),
            error.PathLost, error.Timeout, error.LeaseLost => std.debug.print(
                "Upload stopped after losing the storage path or writer lease. Check list before retrying.\n",
                .{},
            ),
            else => {},
        }
        return err;
    };
    const elapsed = progress.start.durationTo(.now(ctx.io, .awake)).nanoseconds;
    std.debug.print("Sealed {s} generation {d}, {d} bytes at {d:.2} MiB/s including readback\n", .{ name, ref.generation, progress.total, cli.rate(progress.total, elapsed) });
}

const Report = struct {
    const Row = struct {
        name: []const u8,
        generation: u64,
        allocated_bytes: u64,
        pinned_by: ?[]const u8,
    };
    a: std.mem.Allocator,
    rows: std.ArrayList(Row) = .empty,

    fn visit(ptr: *anyopaque, p: lib.disk.Pack, pin: ?*const Library.lease.Slot) !void {
        const self: *Report = @ptrCast(@alignCast(ptr));
        var size: u64 = 0;
        for (p.files) |f| size += try lib.disk.padded(f.length);
        try self.rows.append(self.a, .{
            .name = try self.a.dupe(u8, p.name),
            .generation = p.ref.generation,
            .allocated_bytes = size,
            .pinned_by = if (pin) |s| try self.a.dupe(u8, s.name()) else null,
        });
    }
};

/// Print the actual collection decisions only after a successful return.
pub fn gc(ctx: Context, library: *Library, dry: bool) !void {
    var report: Report = .{ .a = ctx.a };
    const result = try library.gc(.{
        .host = ctx.host,
        .clock = .system(&ctx.io),
        .collection = .{ .ctx = &report, .visit = Report.visit },
    }, dry);
    if (ctx.json) return ctx.document(.{ .dry_run = dry, .versions = report.rows.items, .file_bytes = result.file_bytes, .orphan_bytes = result.orphan_bytes });
    var table: Table(&.{ "NAME", "GEN", "ALLOCATED", "ACTION", "PINNED BY" }) = .{ .a = ctx.a };
    const action: []const u8 = if (dry) "would free" else "freed";
    for (report.rows.items) |r| try table.add(.{ r.name, r.generation, r.allocated_bytes, if (r.pinned_by != null) "kept" else action, r.pinned_by });
    try table.print(ctx.out);
    try ctx.out.print("{s} {d} file bytes and {d} reserved bytes\n", .{ action, result.file_bytes, result.orphan_bytes });
}
