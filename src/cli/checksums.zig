//! sha256sum manifests use exact relative paths, including spaces. Never
//! use paths supplied by a manifest to open a local or remote file.
const std = @import("std");
const pack = @import("pack");
const lib = pack.lib;
const cli = @import("main.zig");
const Source = lib.Library.Source;
const Digest = lib.Sha256.Digest;
const Str = []const u8;
const List = std.StringHashMap(Digest);

// GNU sum tools prefix the line with a backslash for escaped filenames.
fn writeLine(out: *std.Io.Writer, path: Str, digest: Digest) !void {
    const escaped = std.mem.findAny(u8, path, "\\\n\r") != null;
    if (escaped) try out.writeByte('\\');
    try out.print("{x}  ", .{&digest});
    if (escaped) {
        for (path) |ch| switch (ch) {
            '\\' => try out.writeAll("\\\\"),
            '\n' => try out.writeAll("\\n"),
            '\r' => try out.writeAll("\\r"),
            else => try out.writeByte(ch),
        };
    } else try out.writeAll(path);
    try out.writeByte('\n');
}

fn unescape(path: []u8) !Str {
    var end: usize = 0;
    var i: usize = 0;
    while (i < path.len) : (i += 1) {
        var ch = path[i];
        if (ch == '\\') {
            i += 1;
            if (i == path.len) return error.InvalidSha256List;
            ch = switch (path[i]) {
                '\\' => '\\',
                'n' => '\n',
                'r' => '\r',
                else => return error.InvalidSha256List,
            };
        }
        path[end] = ch;
        end += 1;
    }
    return path[0..end];
}

fn readList(ctx: cli.Context, path: Str) !List {
    const file = try std.Io.Dir.cwd().openFile(ctx.io, path, .{});
    defer file.close(ctx.io);
    // Allow escaping every byte of the longest on-disk path.
    const buf = try ctx.a.alloc(u8, 2 * std.math.maxInt(u16) + 70);
    var reader = file.reader(ctx.io, buf);
    var list = List.init(ctx.a);
    var number: usize = 0;
    while (try reader.interface.takeDelimiter('\n')) |raw| {
        number += 1;
        errdefer std.debug.print("Invalid SHA-256 entry on line {d}\n", .{number});
        var line = raw;
        if (std.mem.endsWith(u8, line, "\r")) line = line[0 .. line.len - 1];
        if (std.mem.trim(u8, line, " \t").len == 0) continue;
        const escaped = line[0] == '\\';
        if (escaped) line = line[1..];
        if (line.len < 67 or line[64] != ' ' or (line[65] != ' ' and line[65] != '*'))
            return error.InvalidSha256List;
        var digest: Digest = undefined;
        _ = std.fmt.hexToBytes(&digest, line[0..64]) catch return error.InvalidSha256List;
        var name: Str = if (escaped) try unescape(line[66..]) else line[66..];
        if (std.mem.startsWith(u8, name, "./")) name = name[2..];
        if (!lib.disk.validPath(name)) return error.InvalidSha256List;
        const entry = try list.getOrPut(try ctx.a.dupe(u8, name));
        if (entry.found_existing) return error.DuplicatePath;
        entry.value_ptr.* = digest;
    }
    return list;
}

/// Require exactly the walked files and attach the expected hashes to the
/// upload stream so even a late mismatch aborts before publication.
pub fn expect(ctx: cli.Context, sources: []Source, path: Str) !void {
    const list = try readList(ctx, path);
    if (list.count() != sources.len) return error.Sha256PathMismatch;
    for (sources) |*source| {
        source.expected_sha256 = list.get(source.path) orelse return error.Sha256PathMismatch;
    }
}

/// Hash the same regular files as upload in bytewise relative path order.
pub fn hash(a: std.mem.Allocator, io: std.Io, path: Str, out: *std.Io.Writer, json: bool) !void {
    const dir = try std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
    defer dir.close(io);
    const sources = try Source.walk(a, io, dir);
    const buf = try a.alignedAlloc(u8, Source.buffer_alignment, 1 << 20);
    const Row = struct { path: Str, size_bytes: u64, sha256: Str };
    var files: std.ArrayList(Row) = .empty;
    var total: u64 = 0;
    for (sources) |source| {
        errdefer std.debug.print("Hashing {f}\n", .{std.zig.fmtString(source.path)});
        const digest = try source.hash(buf);
        if (json) {
            try files.append(a, .{
                .path = source.path,
                .size_bytes = source.size(),
                .sha256 = try std.fmt.allocPrint(a, "{x}", .{&digest}),
            });
            total += source.size();
        } else try writeLine(out, source.path, digest);
    }
    if (json) {
        try std.json.Stringify.value(.{ .files = files.items, .total_files = files.items.len, .total_bytes = total }, .{}, out);
        try out.writeByte('\n');
    }
}

const Status = enum { ok, failed, missing, extra };
const Result = struct {
    path: Str,
    size_bytes: u64,
    sha256: ?Str,
    status: Status,

    fn before(_: void, a: Result, b: Result) bool {
        return std.mem.lessThan(u8, a.path, b.path);
    }
};

/// Pin the resolved snapshot, read each file once and report the entire
/// comparison, including discrepancies, before returning a failing status.
pub fn verify(ctx: cli.Context, s: *pack.Session, target: Str, name: Str, against: ?Str) !void {
    const p = @import("views.zig").visible(&s.library, name) orelse return error.PackNotFound;
    var list = if (against) |path| try readList(ctx, path) else null;
    try s.start(null);
    try s.pin(p.ref);
    defer s.unpin(p.ref);

    const File = lib.Library.File;
    const buf = try ctx.a.alloc(u8, File.buffer_size);
    var files: std.ArrayList(Result) = .empty;
    var ok: usize = 0;
    var failed: usize = 0;
    var extra: usize = 0;
    var bytes_ok: u64 = 0;
    var total: u64 = 0;
    for (p.files) |f| {
        if (!s.live()) return error.PinExpired;
        const actual = try s.library.fileHandle(p.ref, f).checksums(buf);
        var status: Status = if (actual.crc_ok) .ok else .failed;
        if (list) |*expected| {
            if (expected.fetchRemove(f.path)) |entry| {
                if (!std.mem.eql(u8, &entry.value, &actual.sha256)) status = .failed;
            } else status = .extra;
        }
        total += f.length;
        switch (status) {
            .ok => {
                bytes_ok += f.length;
                ok += 1;
            },
            .failed => failed += 1,
            .extra => extra += 1,
            .missing => unreachable,
        }
        try files.append(ctx.a, .{ .path = f.path, .size_bytes = f.length, .sha256 = try ctx.hex(&actual.sha256), .status = status });
    }
    if (!s.live()) return error.PinExpired;
    const missing = if (list) |*l| l.count() else 0;
    if (list) |*l| {
        var it = l.keyIterator();
        while (it.next()) |path| try files.append(ctx.a, .{ .path = path.*, .size_bytes = 0, .sha256 = null, .status = .missing });
    }
    std.mem.sort(Result, files.items, {}, Result.before);
    if (ctx.json) {
        try ctx.document(.{
            .target = target,
            .name = name,
            .generation = p.ref.generation,
            .files = files.items,
            .ok = ok,
            .failed = failed,
            .missing = missing,
            .extra = extra,
            .bytes_ok = bytes_ok,
        });
    } else {
        for (files.items) |row| try ctx.out.print("{s}  {s}  {d}  {f}\n", .{
            @tagName(row.status), row.sha256 orelse "-", row.size_bytes, std.zig.fmtString(row.path),
        });
        try ctx.out.print("{s}/{s} generation {d}, {d} ok, {d} failed, {d} missing, {d} extra, {d} of {d} bytes ok\n", .{
            target, name, p.ref.generation, ok, failed, missing, extra, bytes_ok, total,
        });
    }
    if (failed + extra + missing != 0) {
        try ctx.out.flush();
        return error.VerificationFailed;
    }
}
