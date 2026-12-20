//! Metadata views and checksum verification never register pins or renew slots.
const std = @import("std");
const pack = @import("pack");
const lib = pack.lib;
const disk = lib.disk;
const Library = lib.Library;
const lease = Library.lease;
const cli = @import("main.zig");
const Context = cli.Context;
const Table = @import("table.zig").Table;
const Str = []const u8;

/// Find a sealed version in the selected session snapshot.
pub fn visible(library: *const Library, name: Str) ?disk.Pack {
    for (library.table.packs.items) |p| {
        if (p.state == .sealed and cli.eq(p.name, name)) return p;
    }
    return null;
}

/// Keep the matching session open, at its final address, while searching
/// the remaining targets. An unreachable target cannot prove uniqueness.
pub fn resolve(ctx: Context, name: Str, requested: ?Str, selected: *pack.Session) !Str {
    if (requested) |target| _ = try ctx.target(target);
    var matches: std.ArrayList(Str) = .empty;
    errdefer if (matches.items.len != 0) selected.deinit();
    var it = ctx.data.targets.map.iterator();
    while (it.next()) |kv| {
        const target = kv.key_ptr.*;
        if (requested != null and !cli.eq(requested.?, target)) continue;
        var other: pack.Session = undefined;
        const s = if (matches.items.len == 0) selected else &other;
        try s.open(ctx.io, kv.value_ptr.*, ctx.host);
        var retain = false;
        defer if (!retain) s.deinit();
        if (visible(&s.library, name) != null) {
            try matches.append(ctx.a, target);
            retain = s == selected;
        }
    }
    if (matches.items.len == 0) return error.PackNotFound;
    if (matches.items.len > 1) {
        std.debug.print("Pack {s} is ambiguous, specify --target from {s}\n", .{ name, try std.mem.join(ctx.a, ", ", matches.items) });
        return error.AmbiguousPack;
    }
    return matches.items[0];
}

const FileRow = struct {
    path: Str,
    size_bytes: u64,
    crc32c: Str,
    requested: lib.placement.Mode,
    placement: @FieldType(lib.placement.Decision, "resolved"),
    cache: ?lib.Cache.State,
};

const Summary = struct {
    target: Str,
    name: Str,
    generation: u64,
    state: @FieldType(disk.Pack, "state"),
    files: usize,
    size_bytes: u64 = 0,
    pins: []const Str = &.{},
    local_bytes: u64 = 0,
    remote_bytes: u64 = 0,
    prefer_local_bytes: u64 = 0,
    cached: usize = 0,
    missing: usize = 0,
    stale: usize = 0,
};

// list and ls use the same decisions as sync, without creating a cache
// directory or reading cached payloads. Versioned keys also cover old packs.
fn inspect(ctx: Context, library: *const Library, target: Str, p: disk.Pack, rows: ?*std.ArrayList(FileRow)) !Summary {
    var summary: Summary = .{
        .target = target,
        .name = try ctx.a.dupe(u8, p.name),
        .generation = p.ref.generation,
        .state = p.state,
        .files = p.files.len,
    };
    const rules = ctx.data.packs.map.get(p.name);
    const configured = rules != null and cli.eq(rules.?.target, target);
    var cache: ?lib.Cache = null;
    defer if (cache) |c| c.dir.close(ctx.io);
    var absent = false;
    for (p.files) |f| {
        const decision: lib.placement.Decision = if (configured)
            try ctx.data.decide(p.name, f.path, f.length)
        else
            .{ .rule = null, .requested = .remote, .resolved = .remote };
        summary.size_bytes += f.length;
        switch (decision.requested) {
            .local => summary.local_bytes += f.length,
            .remote => summary.remote_bytes += f.length,
            .@"prefer-local" => summary.prefer_local_bytes += f.length,
        }
        var state: ?lib.Cache.State = null;
        if (decision.resolved == .local) {
            if (cache == null and !absent) {
                if (std.Io.Dir.cwd().openDir(ctx.io, rules.?.cache_dir, .{})) |dir| {
                    cache = .{ .dir = dir, .io = ctx.io, .allocator = std.heap.c_allocator };
                } else |err| switch (err) {
                    error.FileNotFound => absent = true,
                    else => return err,
                }
            }
            const file = library.fileHandle(p.ref, f);
            state = if (cache) |c| try c.state(file, f.path, false) else .missing;
            switch (state.?) {
                .cached => summary.cached += 1,
                .missing => summary.missing += 1,
                .stale => summary.stale += 1,
            }
        }
        if (rows) |r| try r.append(ctx.a, .{
            .path = f.path,
            .size_bytes = f.length,
            .crc32c = try std.fmt.allocPrint(ctx.a, "{x:0>8}", .{f.crc32c}),
            .requested = decision.requested,
            .placement = decision.resolved,
            .cache = state,
        });
    }
    return summary;
}

/// Include superseded and tombstoned versions until GC reclaims them.
pub fn list(ctx: Context, requested: ?Str) !void {
    if (requested) |target| _ = try ctx.target(target);
    var rows: std.ArrayList(Summary) = .empty;
    var it = ctx.data.targets.map.iterator();
    while (it.next()) |kv| {
        const target = kv.key_ptr.*;
        if (requested != null and !cli.eq(requested.?, target)) continue;
        var s: pack.Session = undefined;
        try s.open(ctx.io, kv.value_ptr.*, ctx.host);
        defer s.deinit();
        const slots = try lease.readAll(std.heap.c_allocator, s.library.dev);
        defer std.heap.c_allocator.free(slots);
        const now = lease.Clock.system(&ctx.io).now();
        for (s.library.table.packs.items) |p| {
            var row = try inspect(ctx, &s.library, target, p, null);
            var pins: std.ArrayList(Str) = .empty;
            for (slots) |*slot| {
                if (slot.protects(p.ref, now)) try pins.append(ctx.a, try ctx.a.dupe(u8, slot.name()));
            }
            row.pins = pins.items;
            try rows.append(ctx.a, row);
        }
    }
    if (ctx.json) return ctx.document(.{ .packs = rows.items });
    var table: Table(&.{ "TARGET", "NAME", "GEN", "STATE", "FILES", "BYTES", "LOCAL", "REMOTE", "PREFER-LOCAL", "CACHED", "MISSING", "STALE", "PINS" }) = .{ .a = ctx.a };
    for (rows.items) |r| try table.add(.{
        r.target,       r.name,               r.generation, r.state,   r.files, r.size_bytes,                                                       r.local_bytes,
        r.remote_bytes, r.prefer_local_bytes, r.cached,     r.missing, r.stale, if (r.pins.len == 0) "-" else try std.mem.join(ctx.a, ",", r.pins),
    });
    try table.print(ctx.out);
}

/// List the current files, placement policy and local cache state.
pub fn ls(ctx: Context, library: *const Library, target: Str, name: Str) !void {
    const p = visible(library, name) orelse return error.PackNotFound;
    var rows: std.ArrayList(FileRow) = .empty;
    _ = try inspect(ctx, library, target, p, &rows);
    if (ctx.json) return ctx.document(.{ .target = target, .name = name, .generation = p.ref.generation, .files = rows.items });
    var table: Table(&.{ "PATH", "BYTES", "CRC32C", "REQUESTED", "PLACEMENT", "CACHE" }) = .{ .a = ctx.a };
    for (rows.items) |r| try table.add(.{ r.path, r.size_bytes, r.crc32c, r.requested, r.placement, r.cache });
    try table.print(ctx.out);
}

/// Show library geometry, controller identifiers and current lease state.
pub fn status(ctx: Context, s: *pack.Session, target: Str) !void {
    const ns = s.pool.ns;
    const library = &s.library;
    const free = try library.availableBytes();
    const Host = struct { name: Str, slot: usize, heartbeat_age_ms: u64, pins: u16 };
    var hosts: std.ArrayList(Host) = .empty;
    var writer: ?struct { name: Str, slot: usize, remaining_ms: u64 } = null;
    const slots = try lease.readAll(ctx.a, library.dev);
    const now = lease.Clock.system(&ctx.io).now();
    for (slots, 0..) |*slot, i| {
        if (slot.state == .held and slot.expires > now)
            writer = .{ .name = slot.name(), .slot = i, .remaining_ms = slot.expires - now };
        if (slot.live(now)) try hosts.append(ctx.a, .{
            .name = slot.name(),
            .slot = i,
            .heartbeat_age_ms = now -| slot.heartbeat,
            .pins = slot.count,
        });
    }
    const identity = .{
        .subnqn = (try ctx.target(target)).subnqn,
        .nsid = ns.nsid,
        .lba_bytes = ns.lba_bytes,
        .uuid = try ctx.hex(&ns.identity.uuid),
        .nguid = try ctx.hex(&ns.identity.nguid),
        .eui64 = try ctx.hex(&ns.identity.eui64),
    };
    const info = .{
        .target = target,
        .uuid = try ctx.hex(&library.header.uuid),
        .generation = library.header.generation,
        .capacity_bytes = ns.capacity_bytes,
        .used_bytes = ns.capacity_bytes - free,
        .free_bytes = free,
        .table_bytes = library.header.table_bytes,
        .table_used_bytes = library.header.used,
        .writer = writer,
        .hosts = hosts.items,
        .namespace = identity,
    };
    if (ctx.json) return ctx.document(info);
    var table: Table(&.{ "TARGET", "LIBRARY UUID", "GEN", "CAPACITY", "USED", "FREE", "TABLE BYTES", "TABLE USED BYTES", "WRITER" }) = .{ .a = ctx.a };
    try table.add(.{
        target,
        info.uuid,
        info.generation,
        info.capacity_bytes,
        info.used_bytes,
        free,
        info.table_bytes,
        info.table_used_bytes,
        if (writer) |w| try std.fmt.allocPrint(ctx.a, "{s} (slot {d}, {d} ms left)", .{ w.name, w.slot, w.remaining_ms }) else "-",
    });
    try table.print(ctx.out);
    var ids: Table(&.{ "SUBNQN", "NSID", "LBA BYTES", "NAMESPACE UUID", "NGUID", "EUI64" }) = .{ .a = ctx.a };
    try ids.add(.{ identity.subnqn, ns.nsid, ns.lba_bytes, identity.uuid, identity.nguid, identity.eui64 });
    try ids.print(ctx.out);
    var live: Table(&.{ "HOST", "SLOT", "HEARTBEAT AGE (ms)", "PINS" }) = .{ .a = ctx.a };
    for (hosts.items) |h| try live.add(.{ h.name, h.slot, h.heartbeat_age_ms, h.pins });
    try live.print(ctx.out);
}

/// A read-only verifier cannot pin. Reject a result if replacement or
/// collection raced the read, even when the bytes happened to match.
pub fn verify(ctx: Context, library: *Library, target: Str, name: Str) !void {
    const p = visible(library, name) orelse return error.PackNotFound;
    var size: u64 = 0;
    for (p.files) |f| size += f.length;
    const start = std.Io.Timestamp.now(ctx.io, .awake);
    try library.verify(name);
    const elapsed = start.durationTo(.now(ctx.io, .awake)).nanoseconds;
    try library.refresh();
    const current = visible(library, name) orelse return error.PackChanged;
    if (!current.ref.eql(p.ref)) return error.PackChanged;
    const speed = cli.rate(size, elapsed);
    if (ctx.json) return ctx.document(.{ .target = target, .name = name, .generation = p.ref.generation, .size_bytes = size, .mib_per_s = speed });
    var table: Table(&.{ "TARGET", "VERIFIED", "GEN", "BYTES", "MiB/s" }) = .{ .a = ctx.a };
    try table.add(.{ target, name, p.ref.generation, size, speed });
    try table.print(ctx.out);
}
