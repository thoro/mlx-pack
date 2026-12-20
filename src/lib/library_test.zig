const std = @import("std");
const t = std.testing;
const a = t.allocator;
const io = t.io;
const Lib = @import("library.zig");
const disk = Lib.disk;
const Device = @import("blockdev_file.zig");
const reader: Lib.lease.Host = .{ .slot = 7, .id = 42, .name = "reader", .heartbeat_ms = 100 };

const Time = struct {
    ms: u64 = 10_000,
    fn now(ptr: *anyopaque) u64 {
        const self: *Time = @ptrCast(@alignCast(ptr));
        return self.ms;
    }
    fn sleep(ptr: *anyopaque, n: u64) !void {
        const self: *Time = @ptrCast(@alignCast(ptr));
        self.ms += n;
    }
    fn writer(self: *Time) Lib.Writer {
        return .{
            .host = .{ .slot = 3, .id = 8, .name = "mac", .lease_ms = 10 },
            .clock = .{ .ctx = self, .nowFn = now, .sleepFn = sleep },
        };
    }
};

fn init(d: *Device) !Lib {
    try Lib.format(io, d.dev(), .{ .table_bytes = 4096 });
    return Lib.open(a, d.dev());
}

fn source(path: []const u8, bytes: []const u8) Lib.Source {
    return .{ .path = path, .content = .{ .bytes = bytes } };
}

test "upload many odd sizes on 512 and 4096 byte devices and batch arbitrary ranges" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const bytes = try a.alloc(u8, 131073);
    defer a.free(bytes);
    for (bytes, 0..) |*b, i| b.* = @truncate(i * 19 ^ (i >> 7));
    var names: [97][40]u8 = undefined;
    var sources: [97]Lib.Source = undefined;
    for (&sources, 0..) |*s, i| {
        const n = if (i == 0) 0 else (i * 1931 % 131072) | 1;
        s.* = source(try std.fmt.bufPrint(&names[i], "dir/{d}.bin", .{i}), bytes[0..n]);
    }
    for ([_]u32{ 512, 4096 }) |lba| {
        var d = try Device.create(io, tmp.dir, "ns", 64 << 20, lba);
        defer d.close();
        var time: Time = .{};
        const writer = time.writer();
        try Lib.format(io, d.dev(), .{});
        var lib = try Lib.open(a, d.dev());
        defer lib.deinit();
        const ref = try lib.upload(writer, "model", &sources);
        try lib.refresh();
        const packs = try lib.listPacks(a);
        defer a.free(packs);
        try t.expectEqual(1, packs.len);
        try t.expectEqual(2, ref.generation);
        try t.expectEqual(writer.host.id, packs[0].writer_id);
        try t.expectEqual(sources.len, (try lib.listFiles("model")).len);
        const dst = try a.alloc(u8, bytes.len);
        defer a.free(dst);
        for (sources) |s| {
            const file = try lib.openFile("model", s.path);
            try t.expectEqual(0, file.offset % disk.alignment);
            try t.expectEqual(s.content.bytes.len, try file.readAt(dst, 0));
            try t.expectEqualSlices(u8, s.content.bytes, dst[0..file.size]);
            try t.expectEqual(0, try file.readAt(dst, file.size + 10));
        }
        try lib.verify("model");
        const file = try lib.openFile("model", sources[60].path);
        var ranges: [17]Lib.block.Range = undefined;
        for (&ranges, 0..) |*r, i| r.* = .{ .dst = dst[i * 7500 ..][0..7499], .off = i * 519 + 1 };
        const before = d.batches;
        try file.readBatch(&ranges);
        try t.expectEqual(before + 3, d.batches);
        for (ranges) |r| try t.expectEqualSlices(u8, bytes[r.off..][0..r.dst.len], r.dst);
        d.fault = .{ .op = .read, .off = file.offset };
        ranges[1].off = file.size;
        try t.expectError(error.Io, file.readBatch(&ranges));
        try t.expect(ranges[0].status.? == error.Io);
        try t.expect(ranges[1].status.? == error.OutOfRange);
        try t.expect(ranges[2].status == null);
        try t.expectEqual(5, try file.readAt(dst, file.size - 5));
        try t.expectEqualSlices(u8, bytes[file.size - 5 .. file.size], dst[0..5]);
    }
}

test "directory upload streams multiple chunks and never publishes corrupt data" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var d = try Device.create(io, tmp.dir, "ns", 8 << 20, 4096);
    defer d.close();
    try tmp.dir.createDirPath(io, "model/nested");
    var dir = try tmp.dir.openDir(io, "model", .{ .iterate = true });
    defer dir.close(io);
    const bytes = try a.alloc(u8, 2 * 1024 * 1024 + 39);
    defer a.free(bytes);
    @memset(bytes, 87);
    bytes[bytes.len - 1] = 9;
    try dir.writeFile(io, .{ .sub_path = "nested/weights", .data = bytes });
    var lib = try init(&d);
    defer lib.deinit();
    var time: Time = .{};
    const w = time.writer();
    d.fault = .{ .op = .read, .off = lib.header.dataOffset(), .corrupt = true };
    try t.expectError(error.ChecksumMismatch, lib.uploadDir(w, "m", io, dir));
    try t.expectError(error.PackNotFound, lib.listFiles("m"));
    _ = try lib.uploadDir(w, "m", io, dir);
    const f = try lib.openFile("m", "nested/weights");
    try t.expectEqual(bytes.len, f.size);
    var tail: [4100]u8 = undefined;
    _ = try f.readAt(&tail, f.size - tail.len);
    try t.expectEqualSlices(u8, bytes[bytes.len - tail.len ..], &tail);
    d.fault = .{ .op = .read, .off = f.offset, .corrupt = true };
    try t.expectError(error.ChecksumMismatch, lib.verify("m"));
}

test "every torn prefix of either superblock keeps the previous generation readable" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var d = try Device.create(io, tmp.dir, "ns", 4 << 20, 4096);
    defer d.close();
    var lib = try init(&d);
    defer lib.deinit();
    var time: Time = .{};
    const w = time.writer();
    _ = try lib.upload(w, "m", &.{source("f", "old")});
    for (0..2) |_| {
        const prev = lib.header.generation;
        const off = @as(u64, lib.header.active ^ 1) * disk.page;
        var prior: disk.Page = undefined;
        try d.dev().readAt(&prior, off);
        _ = try lib.upload(w, "m", &.{source("f", "old")});
        var next: disk.Page = undefined;
        try d.dev().readAt(&next, off);
        for (0..disk.page) |cut| {
            try d.dev().writeAt(&prior, off);
            d.fault = .{ .op = .write, .off = off, .prefix = cut };
            try t.expectError(error.Io, d.dev().writeAt(&next, off));
            var recovered = try Lib.open(std.heap.page_allocator, d.dev());
            defer recovered.deinit();
            try t.expectEqual(prev, recovered.header.generation);
            const f = try recovered.openFile("m", "f");
            try t.expectEqual(prev, f.ref.generation);
            var text: [3]u8 = undefined;
            _ = try f.readAt(&text, 0);
            try t.expectEqualStrings("old", &text);
        }
        try d.dev().writeAt(&next, off);
    }
    d.fault = .{ .op = .read, .off = lib.header.tableOffset() };
    try t.expectError(error.Io, Lib.open(a, d.dev()));
    d.fault = .{ .op = .read, .off = lib.header.tableOffset(), .corrupt = true };
    var fallback = try Lib.open(a, d.dev());
    defer fallback.deinit();
    try t.expectEqual(lib.header.generation - 1, fallback.header.generation);
}

test "interrupted publication has no visible pack and gc rolls back the reservation" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var d = try Device.create(io, tmp.dir, "ns", 4 << 20, 4096);
    defer d.close();
    var lib = try init(&d);
    defer lib.deinit();
    var time: Time = .{};
    const w = time.writer();
    const available = try lib.availableBytes();
    d.fault = .{ .op = .write, .off = disk.page, .prefix = 4095 };
    try t.expectError(error.Io, lib.upload(w, "lost", &.{source("x", "orphan")}));
    try lib.refresh();
    try t.expectError(error.PackNotFound, lib.listFiles("lost"));
    try t.expectEqual(disk.alignment, (try lib.gc(w, true)).orphan_bytes);
    try t.expectEqual(available - disk.alignment, try lib.availableBytes());
    try t.expectEqual(disk.alignment, (try lib.gc(w, false)).orphan_bytes);
    try t.expectEqual(available, try lib.availableBytes());
    try t.expectEqual(0, (try lib.gc(w, true)).orphan_bytes);
    _ = try lib.upload(w, "replacement", &.{source("x", "ok")});
    try t.expectEqual(lib.header.dataOffset(), (try lib.stat("replacement", "x")).offset);
}

test "replace and remove retain pinned bytes until three heartbeats pass, then first fit reuses a merged hole" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var d = try Device.create(io, tmp.dir, "ns", 4 << 20, 512);
    defer d.close();
    var lib = try init(&d);
    defer lib.deinit();
    var second = try Lib.open(a, d.dev());
    defer second.deinit();
    var time: Time = .{};
    const w = time.writer();
    const ref = try lib.upload(w, "m", &.{source("x", "first")});
    const old = try lib.openFile("m", "x");
    try lib.heartbeat(reader, &.{ref}, w.clock);
    const rep = try second.upload(w, "m", &.{source("x", "other")});
    try t.expectEqual(ref.id, rep.id);
    try t.expect(rep.generation > ref.generation);
    try t.expect(old.offset != (try second.stat("m", "x")).offset);
    try lib.refresh();
    try lib.heartbeat(reader, &.{ ref, rep }, w.clock);
    try lib.rm(w, "m");
    try t.expectError(error.PackNotFound, lib.listFiles("m"));
    try t.expectEqual(2, (try lib.gc(w, false)).pinned_versions);
    try t.expectEqual(0, lib.table.free.items.len);
    var b: [5]u8 = undefined;
    _ = try old.readAt(&b, 0);
    try t.expectEqualStrings("first", &b);
    try lib.revalidate(old);
    const slot = try Lib.lease.readSlot(d.dev(), reader.slot);
    try t.expectEqualStrings("reader", slot.name());
    time.ms = slot.heartbeat + 300;
    try t.expectEqual(0, (try lib.gc(w, true)).versions);
    time.ms += 1;
    try t.expectEqual(2, (try lib.gc(w, true)).versions);
    try t.expectEqual(2 * disk.alignment, (try lib.gc(w, false)).file_bytes);
    try lib.refresh();
    try t.expectError(error.PackChanged, lib.revalidate(old));
    try t.expectEqual(1, lib.table.free.items.len);
    const big: [disk.alignment + 1]u8 = @splat(1);
    _ = try lib.upload(w, "new", &.{source("y", &big)});
    try t.expectEqual(old.offset, (try lib.stat("new", "y")).offset);
    try t.expectError(error.PackChanged, lib.heartbeat(reader, &.{ref}, w.clock));
}

test "create-only reloads under the lease and can reuse a pinned tombstone" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var d = try Device.create(io, tmp.dir, "ns", 4 << 20, 4096);
    defer d.close();
    var lib = try init(&d);
    defer lib.deinit();
    var stale = try Lib.open(a, d.dev());
    defer stale.deinit();
    var time: Time = .{};
    var create = time.writer();
    create.create_only = true;
    const first = try lib.upload(create, "key", &.{source("f", "first")});

    // The second snapshot predates creation. Refuse even before reservation.
    d.fault = .{ .op = .write, .off = disk.journal_offset };
    try t.expectError(error.PackExists, stale.upload(create, "key", &.{source("f", "second")}));
    try t.expect(d.fault != null);
    d.fault = null;
    try stale.refresh();
    try t.expectEqual(first.generation, stale.header.generation);
    try t.expectEqual(.idle, (try Lib.lease.readSlot(d.dev(), create.host.slot)).state);
    const old = try stale.openFile("key", "f");
    try stale.heartbeat(reader, &.{first}, create.clock);
    try lib.rm(time.writer(), "key");

    // Now the stale snapshot still sees a sealed name, but the latest does not.
    const next = try stale.upload(create, "key", &.{source("f", "new")});
    try t.expectEqual(first.id, next.id);
    try t.expect(next.generation > first.generation);
    try t.expect(old.offset != (try stale.stat("key", "f")).offset);
    try t.expectEqual(1, (try stale.gc(time.writer(), false)).pinned_versions);
    var buf: [5]u8 = undefined;
    _ = try old.readAt(&buf, 0);
    try t.expectEqualStrings("first", &buf);
    try stale.verify("key");
}

test "format requires room for a complete allocation after both table copies" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var d = try Device.create(io, tmp.dir, "ns", 4 << 20, 4096);
    defer d.close();
    const opts: Lib.FormatOptions = .{ .table_bytes = 1 << 20 };
    try Lib.format(io, d.dev(), opts);
    var lib = try Lib.open(a, d.dev());
    defer lib.deinit();
    var dev = d.dev();
    dev.capacity_bytes = lib.header.dataOffset();
    try t.expectError(error.InvalidGeometry, Lib.format(io, dev, opts));
    dev.capacity_bytes += disk.alignment - disk.page;
    try t.expectError(error.InvalidGeometry, Lib.format(io, dev, opts));
    try lib.refresh();
    dev.capacity_bytes += disk.page;
    try Lib.format(io, dev, opts);
    var exact = try Lib.open(a, dev);
    defer exact.deinit();
    try t.expectEqual(disk.alignment, try exact.availableBytes());
}

test "a failed second table write leaves the previous snapshot readable" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var d = try Device.create(io, tmp.dir, "ns", 64 << 20, 4096);
    defer d.close();
    try Lib.format(io, d.dev(), .{ .table_bytes = 24 << 20 });
    var lib = try Lib.open(a, d.dev());
    defer lib.deinit();
    var time: Time = .{};
    const w = time.writer();
    _ = try lib.upload(w, "old", &.{source("f", "keep")});

    // Maximal on-disk paths cross the 16 MiB boundary with few records.
    var sources: [256]Lib.Source = undefined;
    const paths = try a.alloc([65535]u8, sources.len);
    defer a.free(paths);
    for (paths, &sources, 0..) |*path, *s, i| {
        @memset(path, 'x');
        _ = try std.fmt.bufPrint(path, "{d}", .{i});
        s.* = source(path, "");
    }
    var inactive = lib.header;
    inactive.active ^= 1;
    d.fault = .{ .op = .write, .off = inactive.tableOffset() + disk.default_table_bytes };
    try t.expectError(error.Io, lib.upload(w, "large", &sources));
    try lib.refresh();
    try t.expectEqual(2, lib.header.generation);
    try lib.verify("old");
    _ = try lib.upload(w, "large", &sources);
    try lib.refresh();
    try t.expect(lib.header.used > disk.default_table_bytes);
    try t.expectEqual(sources.len, (try lib.listFiles("large")).len);
}

test "invalid geometry, duplicate paths, full metadata and data are refused before publication" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var d = try Device.create(io, tmp.dir, "ns", 2 << 20, 4096);
    defer d.close();
    try t.expectError(error.InvalidGeometry, Lib.format(io, d.dev(), .{}));
    var lib = try init(&d);
    defer lib.deinit();
    var time: Time = .{};
    const w = time.writer();
    const huge: [4096]u8 = @splat('z');
    try t.expectError(error.InvalidPath, lib.upload(w, "m", &.{source("../x", "")}));
    try t.expectError(error.InvalidName, lib.upload(w, "a/b", &.{}));
    try t.expectError(error.DuplicatePath, lib.upload(w, "m", &.{ source("x", ""), source("x", "") }));
    try t.expectError(error.ConflictingPath, lib.upload(w, "m", &.{ source("x/y", ""), source("x", "") }));
    try t.expectError(error.TableRegionFull, lib.upload(w, "m", &.{source(&huge, "")}));
    try t.expectError(error.NoSpaceLeft, lib.upload(w, "m", &.{.{ .path = "big", .content = .{ .local = .{ .io = io, .dir = tmp.dir, .size = 4 << 20 } } }}));
    try t.expectEqual(1, lib.header.generation);
    try t.expectEqual(0, (try lib.gc(w, true)).orphan_bytes);
}

test "rejected or interrupted pin registration cannot become a trusted pin on retry" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var d = try Device.create(io, tmp.dir, "ns", 4 << 20, 4096);
    defer d.close();
    var lib = try init(&d);
    defer lib.deinit();
    var time: Time = .{};
    const w = time.writer();
    const ref = try lib.upload(w, "m", &.{source("x", "old")});
    var stale = try Lib.open(a, d.dev());
    defer stale.deinit();
    try lib.rm(w, "m");
    for (0..2) |_| try t.expectError(error.PackChanged, stale.heartbeat(reader, &.{ref}, w.clock));
    try t.expectEqual(0, (try Lib.lease.readSlot(d.dev(), reader.slot)).count);
    d.fault = .{ .op = .flush };
    try t.expectError(error.Io, stale.heartbeat(reader, &.{ref}, w.clock));
    try t.expect(!(try Lib.lease.readSlot(d.dev(), reader.slot)).confirmed);
    try t.expectError(error.PackChanged, stale.heartbeat(reader, &.{ref}, w.clock));
    try t.expectEqual(1, (try lib.gc(w, false)).versions);
}

test "simultaneous uploads allow only the elected host to publish" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var d = try Device.create(io, tmp.dir, "ns", 4 << 20, 4096);
    defer d.close();
    var lib = try init(&d);
    defer lib.deinit();
    var contender = try Lib.open(a, d.dev());
    defer contender.deinit();
    const Race = struct {
        time: Time = .{},
        other: *Lib,
        attempted: bool = false,
        fn now(ptr: *anyopaque) u64 {
            const race: *@This() = @ptrCast(@alignCast(ptr));
            return race.time.ms;
        }
        fn sleep(ptr: *anyopaque, wait: u64) !void {
            const race: *@This() = @ptrCast(@alignCast(ptr));
            var rival = race.time.writer();
            rival.host = .{ .slot = 4, .id = 9, .name = "rival", .lease_ms = @intCast(wait - 1) };
            try t.expectError(error.LeaseBusy, race.other.upload(rival, "rival", &.{source("r", "rival")}));
            race.attempted = true;
        }
    };
    var race: Race = .{ .other = &contender };
    var w = race.time.writer();
    w.clock = .{ .ctx = &race, .nowFn = Race.now, .sleepFn = Race.sleep };
    _ = try lib.upload(w, "winner", &.{source("x", "winner")});
    try t.expect(race.attempted);
    try contender.refresh();
    try t.expectEqual(2, contender.header.generation);
    try t.expectError(error.PackNotFound, contender.listFiles("rival"));
    try contender.verify("winner");
}

test "failed replacement leaves the sealed version intact and withdraws write intent" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var d = try Device.create(io, tmp.dir, "ns", 4 << 20, 4096);
    defer d.close();
    var lib = try init(&d);
    defer lib.deinit();
    var time: Time = .{};
    const w = time.writer();
    const ref = try lib.upload(w, "m", &.{source("f", "sealed")});
    const old = try lib.openFile("m", "f");
    const start = lib.table.high_water;
    var inactive = lib.header;
    inactive.active ^= 1;
    const faults = [_]Device.Fault{
        .{ .op = .write, .off = start, .prefix = 1 },
        .{ .op = .flush, .skip = 3 }, // intent, acquisition, reservation, then file data
        .{ .op = .read, .off = start },
        .{ .op = .write, .off = inactive.tableOffset(), .prefix = 27 },
        .{ .op = .flush, .skip = 4 }, // inactive table
        .{ .op = .write, .off = @as(u64, inactive.active) * disk.page, .prefix = 2024 },
    };
    for (faults) |fault| {
        d.fault = fault;
        try t.expectError(error.Io, lib.upload(w, "m", &.{source("f", "broken")}));
        try t.expect(d.fault == null);
        try lib.refresh();
        try t.expectEqual(ref.generation, lib.header.generation);
        try t.expectEqual(.idle, (try Lib.lease.readSlot(d.dev(), w.host.slot)).state);
        try lib.revalidate(old);
        var b: [6]u8 = undefined;
        _ = try old.readAt(&b, 0);
        try t.expectEqualStrings("sealed", &b);
    }
    try t.expectEqual(disk.alignment, (try lib.gc(w, false)).orphan_bytes);
}

test "a changed namespace fails revalidation and cannot be mutated from a stale snapshot" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var d = try Device.create(io, tmp.dir, "ns", 4 << 20, 4096);
    defer d.close();
    var lib = try init(&d);
    defer lib.deinit();
    var time: Time = .{};
    const w = time.writer();
    _ = try lib.upload(w, "m", &.{source("x", "original")});
    const f = try lib.openFile("m", "x");
    var other = try init(&d);
    defer other.deinit();
    _ = try other.upload(w, "m", &.{source("x", "original")});
    try t.expectError(error.PackChanged, other.revalidate(f));
    try t.expectError(error.LibraryChanged, lib.refresh());
    const last = (try Lib.lease.readSlot(d.dev(), w.host.slot)).heartbeat;
    try t.expectError(error.LibraryChanged, lib.rm(w, "m"));
    try t.expectEqual(last, (try Lib.lease.readSlot(d.dev(), w.host.slot)).heartbeat);
    try t.expectError(error.LibraryChanged, lib.heartbeat(reader, &.{f.ref}, w.clock));
    try t.expectEqual(0, (try Lib.lease.readSlot(d.dev(), reader.slot)).id);
    try other.verify("m");
}

test "load a configured pack into local cache while keeping another file remote" {
    const Config = @import("config.zig");
    const Cache = @import("cache.zig");
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var d = try Device.create(io, tmp.dir, "ns", 4 << 20, 4096);
    defer d.close();
    try tmp.dir.writeFile(io, .{ .sub_path = "config", .data =
        \\{"targets":{"lib":{"subnqn":"nqn.test","paths":[{"traddr":"10.0.0.1","trsvcid":4420}]}},
        \\ "packs":{"m":{"target":"lib","cache_dir":"ssd","placement":[{"glob":"experts/**","mode":"remote"}]}}}
    });
    var cfg = try Config.open(a, io, tmp.dir, "config");
    defer cfg.deinit();
    const settings = try cfg.get();
    const dir = try tmp.dir.createDirPathOpen(io, settings.packs.map.get("m").?.cache_dir, .{});
    defer dir.close(io);
    const cache: Cache = .{ .io = io, .dir = dir, .allocator = a };
    var lib = try init(&d);
    defer lib.deinit();
    var time: Time = .{};
    const w = time.writer();
    const ref = try lib.upload(w, "m", &.{ source("config.json", "{}"), source("experts/q", "data") });
    try lib.heartbeat(reader, &.{ref}, w.clock);
    for (try lib.listFiles("m")) |entry| {
        const f = try lib.openFile("m", entry.path);
        const decision = try settings.decide("m", entry.path, f.size);
        switch (decision.resolved) {
            .local => {
                const path = try cache.ensure(f, entry.path);
                defer a.free(path);
                var buf: [16]u8 = undefined;
                try t.expectEqualStrings("{}", try dir.readFile(io, path, &buf));
            },
            .remote => {
                var buf: [2]u8 = undefined;
                _ = try f.readAt(&buf, 1);
                try t.expectEqualStrings("at", &buf);
                try t.expectEqual(.missing, try cache.state(f, entry.path, false));
            },
        }
    }
    try lib.heartbeat(reader, &.{}, w.clock);
    try t.expectEqual(0, (try Lib.lease.readSlot(d.dev(), reader.slot)).count);
}

test "reassert compares every file, confirms only survivors and respects lease continuity" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var d = try Device.create(io, tmp.dir, "ns", 4 << 20, 4096);
    defer d.close();
    var lib = try init(&d);
    defer lib.deinit();
    var time: Time = .{};
    const w = time.writer();
    const refs = [_]disk.PackRef{
        try lib.upload(w, "m", &.{ source("x", "old"), source("y", "more") }),
        try lib.upload(w, "n", &.{source("z", "keep")}),
    };
    try lib.heartbeat(reader, &refs, w.clock);
    var writer = try Lib.open(a, d.dev());
    defer writer.deinit();
    try writer.rm(w, "m");
    var intact: [2]bool = undefined;
    try lib.reassert(d.dev(), reader, &refs, w.clock, &intact);
    try t.expectEqualSlices(bool, &.{ true, true }, &intact);
    time.ms += 301;
    try lib.reassert(d.dev(), reader, &refs, w.clock, &intact);
    try t.expectEqualSlices(bool, &.{ false, true }, &intact);
    const slot = try Lib.lease.readSlot(d.dev(), reader.slot);
    try t.expect(slot.confirmed and slot.count == 1 and slot.refs[0].eql(refs[1]));
    try t.expectEqual(1, (try writer.gc(w, false)).versions);

    // Keep the ref and change just one field in the expected metadata.
    const expected = &lib.table.packs.items[1].files[0];
    inline for (.{ "crc32c", "offset", "length" }) |field| {
        @field(expected, field) ^= 1;
        try lib.reassert(d.dev(), reader, &refs, w.clock, &intact);
        try t.expectEqualSlices(bool, &.{ false, false }, &intact);
        try t.expectEqual(0, (try Lib.lease.readSlot(d.dev(), reader.slot)).count);
        @field(expected, field) ^= 1;
        try lib.reassert(d.dev(), reader, &refs, w.clock, &intact);
        try t.expectEqualSlices(bool, &.{ false, true }, &intact);
    }
    d.fault = .{ .op = .read, .off = writer.header.tableOffset(), .corrupt = true };
    try t.expectError(error.LibraryChanged, lib.reassert(d.dev(), reader, &refs, w.clock, &intact));
}

test "parallel transfer failures drain outstanding work before release or cache publication" {
    const Cache = @import("cache.zig");
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var d = try Device.create(io, tmp.dir, "ns", 32 << 20, 4096);
    defer d.close();
    var lib = try init(&d);
    defer lib.deinit();
    var time: Time = .{};
    var w = time.writer();
    const data = try a.alloc(u8, (9 << 20) + 77);
    defer a.free(data);
    var rng = std.Random.DefaultPrng.init(11);
    rng.random().bytes(data);
    const input = [_]Lib.Source{source("f", data)};
    const start = lib.table.high_water;
    d.fault = .{ .op = .write, .off = start + (5 << 20), .prefix = 100 };
    try t.expectError(error.Io, lib.upload(w, "m", &input));
    try t.expectEqual(.idle, (try Lib.lease.readSlot(d.dev(), w.host.slot)).state);

    const Stop = struct {
        fn update(_: *anyopaque, phase: Lib.Progress.Phase, _: u64) !void {
            if (phase == .readback) return error.Interrupted;
        }
    };
    w.progress = .{ .ctx = &time, .update = Stop.update };
    try t.expectError(error.Interrupted, lib.upload(w, "m", &input));
    w.progress = null;
    try tmp.dir.writeFile(io, .{ .sub_path = "short", .data = data[0 .. 5 << 20] });
    const short = Lib.Source{ .path = "short", .content = .{ .local = .{ .io = io, .dir = tmp.dir, .size = data.len } } };
    try t.expectError(error.SourceChanged, lib.upload(w, "m", &.{short}));
    try lib.refresh();
    try t.expectEqual(1, lib.header.generation);
    try t.expectEqual(.idle, (try Lib.lease.readSlot(d.dev(), w.host.slot)).state);

    _ = try lib.upload(w, "m", &input);
    const file = try lib.openFile("m", "f");
    try t.expectEqual(disk.Crc.hash(data), file.crc32c);
    const cache: Cache = .{ .dir = tmp.dir, .io = io, .allocator = a };
    d.fault = .{ .op = .read, .off = file.offset + (6 << 20) };
    try t.expectError(error.Io, cache.ensure(file, "f"));
    try t.expectEqual(.missing, try cache.state(file, "f", false));
    const path = try cache.ensure(file, "f");
    defer a.free(path);
    try t.expectEqual(.cached, try cache.state(file, "f", true));
}
