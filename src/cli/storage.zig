//! Discovery never opens a library. Formatting checks both ends of the same
//! retained device before giving the library permission to initialize it.
const std = @import("std");
const pack = @import("pack");
const nvme = pack.nvme;
const lib = pack.lib;
const disk = lib.disk;
const Library = lib.Library;
const Config = lib.Config;
const cli = @import("main.zig");
const Context = cli.Context;
const Table = @import("table.zig").Table;

fn at(bytes: []const u8, offset: usize, magic: []const u8) bool {
    return offset <= bytes.len and std.mem.startsWith(u8, bytes[offset..], magic);
}

// Two 256 KiB labels at each end. Each packed configuration ends in
// a checksum, followed by a ring of uberblocks. Either byte order is valid.
fn zfsMagic(bytes: *const [8]u8, magic: u64) bool {
    return std.mem.readInt(u64, bytes, .little) == magic or std.mem.readInt(u64, bytes, .big) == magic;
}

fn zfs(bytes: []const u8) bool {
    const label = 256 * 1024;
    var off: usize = 0;
    while (off + label <= bytes.len) : (off += label) {
        const ring = off + label / 2;
        if (zfsMagic(bytes[ring - 40 ..][0..8], 0x210da7ab10c7a11)) return true;
        var pos = ring;
        while (pos < off + label) : (pos += 1024) {
            if (zfsMagic(bytes[pos..][0..8], 0x00bab10c)) return true;
        }
    }
    return false;
}

fn foreign(head: []const u8, tail: []const u8, capacity: u64, lba: u32) ?[]const u8 {
    if (at(head, 0, "LUKS\xba\xbe")) return "LUKS";
    var off: usize = 16 * 1024;
    while (off < head.len) : (off *= 2) {
        if (at(head, off, "SKUL\xba\xbe")) return "LUKS";
    }
    if (at(head, 0, "XFSB")) return "XFS";
    // Also recognize GPT headers left by a previous logical block size.
    for ([_]usize{ lba, 512, 4096 }) |sector| {
        if (at(head, sector, "EFI PART") or (tail.len >= sector and at(tail, tail.len - sector, "EFI PART"))) return "GPT";
    }
    if (at(head, 510, "\x55\xaa")) return "MBR";
    for (0..4) |sector| {
        if (at(head, sector * 512, "LABELONE") or at(head, sector * 512 + 24, "LVM2 001")) return "LVM2 PV";
    }
    if (at(head, 1024 + 56, "\x53\xef")) return "ext2/3/4";
    if (at(head, 65536 + 64, "_BHRfS_M")) return "btrfs";
    for ([_]usize{ 4096, 8192, 16384, 32768, 65536 }) |size| {
        if (at(head, size - 10, "SWAPSPACE2") or at(head, size - 10, "SWAP-SPACE")) return "Linux swap";
    }
    const pad = capacity % (256 * 1024);
    if (zfs(head) or (tail.len >= pad + 512 * 1024 and zfs(tail[tail.len - pad - 512 * 1024 ..][0 .. 512 * 1024]))) return "ZFS";
    return null;
}

fn hasSuperblock(head: []const u8) bool {
    return at(head, 0, disk.magic) or at(head, disk.page, disk.magic);
}

/// Check the operator's confirmation and all namespace guards before writing.
pub fn format(ctx: Context, name: []const u8, confirm: []const u8, replace: ?[]const u8, table_bytes: u32) !void {
    const target = try ctx.target(name);
    if (!cli.eq(confirm, target.subnqn)) return error.SubnqnConfirmationMismatch;
    var s: pack.Session = undefined;
    const dev = try s.openNamespace(ctx.io, target, ctx.host);
    defer s.deinit();
    const span = 1 << 20;
    if (dev.capacity_bytes < span or dev.lba_bytes > disk.page) return error.InvalidGeometry;
    const head = try ctx.a.alloc(u8, span);
    const tail = try ctx.a.alloc(u8, span);
    try dev.readAt(head, 0);
    try dev.readAt(tail, dev.capacity_bytes - span);
    if (foreign(head, tail, dev.capacity_bytes, dev.lba_bytes)) |signature| {
        std.debug.print("Refusing to format {s}, found {s} signature\n", .{ name, signature });
        return error.ExistingVolume;
    }
    if (hasSuperblock(head)) {
        var old = Library.open(ctx.a, dev) catch |err| {
            std.debug.print("Refusing to overwrite an unreadable mlx-pack superblock\n", .{});
            return err;
        };
        defer old.deinit();
        const uuid = try ctx.hex(&old.header.uuid);
        if (replace == null or !std.ascii.eqlIgnoreCase(replace.?, uuid)) {
            std.debug.print("Found mlx-pack library {s}, replacement requires --replace-library with its current UUID\n", .{uuid});
            return error.LibraryConfirmationMismatch;
        }
        const slots = try Library.lease.readAll(ctx.a, dev);
        const now = Library.lease.Clock.system(&ctx.io).now();
        for (slots, 0..) |*slot, i| {
            if (slot.live(now) or (slot.state != .idle and slot.expires > now)) {
                std.debug.print("Refusing to replace mlx-pack library, live host {s} in slot {d}\n", .{ slot.name(), i });
                return error.LiveHost;
            }
        }
    } else if (replace != null) return error.NoLibraryToReplace;

    try Library.format(ctx.io, dev, .{ .table_bytes = table_bytes });
    var fresh = try Library.open(ctx.a, dev);
    defer fresh.deinit();
    try ctx.out.print("{s}\n", .{try ctx.hex(&fresh.header.uuid)});
}

const Entry = struct {
    subnqn: []const u8,
    traddr: []const u8,
    trsvcid: []const u8,
    portid: u16,
    trtype: u8,
    subtype: u8,
    nsid: ?u32 = null,
    kind: ?enum { library, empty, other } = null,
    uuid: ?[]const u8 = null,
    signature: ?[]const u8 = null,

    fn path(e: Entry) !Config.Path {
        const port = try std.fmt.parseInt(u16, e.trsvcid, 10);
        if (port == 0 or e.traddr.len == 0 or e.subnqn.len == 0) return error.InvalidDiscoveryEntry;
        return .{ .traddr = e.traddr, .trsvcid = port };
    }

    fn probe(e: *Entry, ctx: Context) !void {
        var s: pack.Session = undefined;
        const dev = try s.openNamespace(ctx.io, .{
            .subnqn = e.subnqn,
            .nsid = e.nsid.?,
            .paths = &.{try e.path()},
        }, ctx.host);
        defer s.deinit();
        var page: disk.Page = undefined;
        try dev.readAt(&page, 0);
        if (std.mem.allEqual(u8, &page, 0)) {
            e.kind = .empty;
        } else if (disk.Header.decode(&page, 0)) |h| {
            try h.validate(dev);
            e.kind = .library;
            e.uuid = try ctx.hex(&h.uuid);
        } else |_| {
            e.kind = .other;
            e.signature = if (hasSuperblock(&page)) "mlx-pack superblock" else foreign(&page, &.{}, dev.capacity_bytes, dev.lba_bytes);
        }
    }

    fn describe(e: Entry, ctx: Context) ![]const u8 {
        if (e.uuid) |id| return std.fmt.allocPrint(ctx.a, "mlx-pack library {s}", .{id});
        if (e.signature) |sig| return std.fmt.allocPrint(ctx.a, "other ({s})", .{sig});
        return if (e.kind) |kind| @tagName(kind) else "-";
    }
};

fn emitConfig(ctx: Context, entries: []const Entry, probe: bool) !void {
    const Group = struct { subnqn: []const u8, nsid: u32, paths: std.ArrayList(Config.Path) = .empty };
    var groups: std.array_hash_map.String(Group) = .empty;
    for (entries) |e| {
        if (e.trtype != 3 or e.subtype != 2 or (probe and e.kind != .library and e.kind != .empty)) continue;
        const nsid = e.nsid orelse 1;
        const key = try std.fmt.allocPrint(ctx.a, "{s}/{d}", .{ e.subnqn, nsid });
        const slot = try groups.getOrPut(ctx.a, key);
        if (!slot.found_existing) slot.value_ptr.* = .{ .subnqn = e.subnqn, .nsid = nsid };
        const paths = &slot.value_ptr.paths;
        const path = try e.path();
        for (paths.items) |p| {
            if (cli.eq(p.traddr, path.traddr) and p.trsvcid == path.trsvcid) break;
        } else try paths.append(ctx.a, path);
    }
    var targets: std.json.ArrayHashMap(Config.Target) = .{};
    for (groups.values(), 1..) |group, i| {
        const name = try std.fmt.allocPrint(ctx.a, "lib{d}", .{i});
        try targets.map.put(ctx.a, name, .{ .subnqn = group.subnqn, .nsid = group.nsid, .paths = group.paths.items });
    }
    try ctx.document(.{ .targets = targets });
}

/// List the discovery log. Only a requested probe opens I/O queues.
pub fn discover(ctx: Context, addr: []const u8, service: []const u8, probe: bool, emit: bool) !void {
    const port = if (service.len == 0) 4420 else try std.fmt.parseInt(u16, service, 10);
    if (port == 0) return error.InvalidPort;
    const opt = pack.Session.options(ctx.host, try pack.Session.hostNqn(ctx.a, ctx.host), 1);
    const log = try nvme.discovery.discover(ctx.a, addr, port, opt);
    defer log.deinit();
    var entries: std.ArrayList(Entry) = .empty;
    for (log.entries) |record| {
        const e: Entry = .{
            .subnqn = record.subnqn,
            .traddr = record.traddr,
            .trsvcid = record.trsvcid,
            .trtype = record.trtype,
            .subtype = record.subtype,
            .portid = record.portid,
        };
        if (!probe or e.trtype != 3 or e.subtype != 2) {
            try entries.append(ctx.a, e);
            continue;
        }
        const path = try e.path();
        const controller = try nvme.Controller.open(.{ .address = path.traddr, .port = path.trsvcid, .subnqn = e.subnqn }, opt);
        defer controller.close();
        var after: u32 = 0;
        var ids: [1024]u32 = undefined;
        while (true) {
            const active = try controller.active(after, &ids);
            if (active.len == 0 and after == 0) try entries.append(ctx.a, e);
            for (active) |id| {
                var item = e;
                item.nsid = id;
                try item.probe(ctx);
                try entries.append(ctx.a, item);
                after = id;
            }
            if (active.len < ids.len or after == 0xfffffffe) break;
        }
    }
    if (emit) return emitConfig(ctx, entries.items, probe);
    if (ctx.json) return ctx.document(.{ .entries = entries.items });
    var table: Table(&.{ "SUBNQN", "ADDRESS", "SERVICE", "PORT", "TRTYPE", "SUBTYPE", "NSID", "PROBE" }) = .{ .a = ctx.a };
    for (entries.items) |e| try table.add(.{ e.subnqn, e.traddr, e.trsvcid, e.portid, e.trtype, e.subtype, e.nsid, try e.describe(ctx) });
    try table.print(ctx.out);
}
