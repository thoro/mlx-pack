//! Operator commands. Sync, get and SHA-256 verification renew their pins.
const std = @import("std");
const pack = @import("pack");
const lib = pack.lib;
const c = std.c;
const checksums = @import("checksums.zig");
const views = @import("views.zig");
const storage = @import("storage.zig");
const mutations = @import("mutations.zig");

const version = "0.1.0";
const usage =
    \\Usage (set MLX_PACK_CONFIG to the JSON configuration file)
    \\  mlx-pack discover <addr> [port] [--probe] [--emit-config] [--json]
    \\  mlx-pack format <target> --confirm <subnqn> [--table-mib N] [--replace-library <uuid>]
    \\  mlx-pack hash <dir> [--max-rate MiB/s] [--json]
    \\  mlx-pack upload <target> <name> <dir> [--create-only] [--sha256-list FILE] [--max-rate MiB/s]
    \\  mlx-pack get <pack> <dir> [--target T] [--file PATH]... [--force] [--max-rate MiB/s] [--json]
    \\  mlx-pack list [--target T] [--json]
    \\  mlx-pack ls <pack> [--target T] [--json]
    \\  mlx-pack status <target> [--json]
    \\  mlx-pack verify <pack> [--sha256 [--against FILE]] [--target T] [--max-rate MiB/s] [--json]
    \\  mlx-pack rm <pack> [--target T]
    \\  mlx-pack gc <target> [--dry-run [--json]]
    \\  mlx-pack sync [--max-rate MiB/s]
    \\  mlx-pack version
    \\
;

const Command = enum { discover, format, hash, upload, get, list, ls, status, verify, rm, gc, sync };
const Args = struct {
    command: Command,
    positional: [3][]const u8 = @splat(""),
    target: ?[]const u8 = null,
    confirm: ?[]const u8 = null,
    replace: ?[]const u8 = null,
    table_bytes: ?u32 = null,
    probe: bool = false,
    emit: bool = false,
    json: bool = false,
    dry: bool = false,
    force: bool = false,
    create_only: bool = false,
    sha256: bool = false,
    checksum_list: ?[]const u8 = null,
    max_rate: ?u32 = null,
    files: std.ArrayList([]const u8) = .empty,

    fn parse(a: std.mem.Allocator, argv: []const [*:0]const u8) !Args {
        if (argv.len == 0) return error.Usage;
        const cmd = std.meta.stringToEnum(Command, std.mem.span(argv[0])) orelse return error.Usage;
        var args: Args = .{ .command = cmd };
        var count: usize = 0;
        var i: usize = 1;
        while (i < argv.len) : (i += 1) {
            const arg = std.mem.span(argv[i]);
            if (!std.mem.startsWith(u8, arg, "--")) {
                if (count == args.positional.len) return error.Usage;
                args.positional[count] = arg;
                count += 1;
                continue;
            }
            if (eq(arg, "--json") and !args.json) {
                args.json = true;
            } else if (cmd == .discover and eq(arg, "--probe") and !args.probe) {
                args.probe = true;
            } else if (cmd == .discover and eq(arg, "--emit-config") and !args.emit) {
                args.emit = true;
            } else if (cmd == .verify and eq(arg, "--sha256") and !args.sha256) {
                args.sha256 = true;
            } else if (cmd == .get and eq(arg, "--force") and !args.force) {
                args.force = true;
            } else if (cmd == .upload and eq(arg, "--create-only") and !args.create_only) {
                args.create_only = true;
            } else if (cmd == .gc and eq(arg, "--dry-run") and !args.dry) {
                args.dry = true;
            } else {
                i += 1;
                if (i == argv.len) return error.Usage;
                const value = std.mem.span(argv[i]);
                if (cmd == .get and eq(arg, "--file")) {
                    try args.files.append(a, value);
                    continue;
                }
                if (value.len == 0 or std.mem.startsWith(u8, value, "--")) return error.Usage;
                if (eq(arg, "--max-rate") and args.max_rate == null and
                    (cmd == .get or cmd == .sync or cmd == .verify or cmd == .hash or cmd == .upload))
                {
                    args.max_rate = std.fmt.parseInt(u32, value, 10) catch return error.Usage;
                } else if (args.checksum_list == null and ((cmd == .verify and eq(arg, "--against")) or
                    (cmd == .upload and eq(arg, "--sha256-list"))))
                {
                    args.checksum_list = value;
                } else if (cmd == .format and eq(arg, "--confirm") and args.confirm == null) {
                    args.confirm = value;
                } else if (cmd == .format and eq(arg, "--table-mib") and args.table_bytes == null) {
                    const mib = std.fmt.parseUnsigned(u32, value, 10) catch return error.InvalidTableSize;
                    if (mib == 0) return error.InvalidTableSize;
                    args.table_bytes = std.math.mul(u32, mib, 1 << 20) catch return error.InvalidTableSize;
                } else if (cmd == .format and eq(arg, "--replace-library") and args.replace == null) {
                    args.replace = value;
                } else if (eq(arg, "--target") and args.target == null and
                    (cmd == .get or cmd == .list or cmd == .ls or cmd == .verify or cmd == .rm))
                {
                    args.target = value;
                } else return error.Usage;
            }
        }
        const valid = switch (cmd) {
            .discover => count == 1 or count == 2,
            .format => count == 1 and args.confirm != null,
            .upload => count == 3,
            .verify => count == 1 and (args.sha256 or args.checksum_list == null),
            .get => count == 2,
            .list, .sync => count == 0,
            else => count == 1,
        };
        if (!valid or (args.json and args.needsSlot() and cmd != .get and cmd != .verify)) return error.Usage;
        return args;
    }

    fn needsSlot(args: Args) bool {
        return switch (args.command) {
            .format, .upload, .get, .rm, .sync => true,
            .gc => !args.dry,
            .verify => args.sha256,
            else => false,
        };
    }
};

/// Compare argument, target and pack names byte for byte.
pub fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

pub const Context = struct {
    io: std.Io,
    a: std.mem.Allocator,
    data: *const lib.Config.Data,
    host: lib.Library.lease.Host,
    out: *std.Io.Writer,
    json: bool,

    /// Look up a configured target by its exact name.
    pub fn target(ctx: Context, name: []const u8) !lib.Config.Target {
        return ctx.data.targets.map.get(name) orelse error.UnknownTarget;
    }

    /// Write one complete JSON document to stdout.
    pub fn document(ctx: Context, value: anytype) !void {
        try std.json.Stringify.value(value, .{}, ctx.out);
        try ctx.out.writeByte('\n');
    }

    /// Format a byte identifier as lowercase hexadecimal.
    pub fn hex(ctx: Context, id: []const u8) ![]const u8 {
        return std.fmt.allocPrint(ctx.a, "{x}", .{id});
    }
};

fn run(init: std.process.Init, out: *std.Io.Writer) !void {
    const argv = init.minimal.args.vector[1..];
    if (argv.len == 1 and (eq(std.mem.span(argv[0]), "--help") or eq(std.mem.span(argv[0]), "-h")))
        return out.writeAll(usage);
    if (argv.len == 1 and (eq(std.mem.span(argv[0]), "version") or eq(std.mem.span(argv[0]), "--version")))
        return out.writeAll("mlx-pack " ++ version ++ "\n");
    const a = init.arena.allocator();
    const args = try Args.parse(a, argv);
    const p = args.positional;
    // A standalone hash needs no target, slots or config. If configured,
    // use the same host rate as upload unless the operator overrides it.
    var config = if (args.command == .hash and c.getenv("MLX_PACK_CONFIG") == null)
        null
    else
        try lib.Config.open(a, init.io, .cwd(), try pack.configPath());
    defer if (config) |*cfg| cfg.deinit();
    const settings = if (config) |*cfg| try cfg.get() else null;
    const host_config = if (settings) |d| d.host else null;
    lib.rate.configure(args.max_rate orelse if (host_config) |h| h.max_rate_mib_s else 0);
    if (args.command == .hash) return checksums.hash(a, init.io, p[0], out, args.json);
    const data = settings.?;
    const host = (host_config orelse return error.MissingHost).identity(true);
    const fd = if (args.needsSlot()) pack.lockSlot(host) catch |err| {
        if (err == error.HostSlotBusy)
            std.debug.print("Another command or reader is using host.sync_slot {d} for {s}\n", .{ host.slot, host.name });
        return err;
    } else null;
    defer if (fd) |lock| {
        _ = c.close(lock);
    };
    const ctx: Context = .{ .io = init.io, .a = a, .data = data, .host = host, .json = args.json, .out = out };
    switch (args.command) {
        .hash => unreachable,
        .sync => try @import("sync.zig").sync(init.io, a, data),
        .discover => try storage.discover(ctx, p[0], p[1], args.probe, args.emit),
        .format => try storage.format(ctx, p[0], args.confirm.?, args.replace, args.table_bytes orelse lib.disk.default_table_bytes),
        .list => try views.list(ctx, args.target),
        .get, .ls, .verify, .rm => {
            var s: pack.Session = undefined;
            const target = try views.resolve(ctx, p[0], args.target, &s);
            defer s.deinit();
            switch (args.command) {
                .get => try @import("get.zig").get(ctx, &s, target, p[0], p[1], args.files.items, args.force),
                .ls => try views.ls(ctx, &s.library, target, p[0]),
                .verify => if (args.sha256)
                    try checksums.verify(ctx, &s, target, p[0], args.checksum_list)
                else
                    try views.verify(ctx, &s.library, target, p[0]),
                .rm => try s.writer().rm(.{ .host = host, .clock = .system(&ctx.io) }, p[0]),
                else => unreachable,
            }
        },
        .status, .upload, .gc => {
            var s: pack.Session = undefined;
            try s.open(init.io, try ctx.target(p[0]), host);
            defer s.deinit();
            switch (args.command) {
                .status => try views.status(ctx, &s, p[0]),
                .upload => try mutations.upload(ctx, s.writer(), p[1], p[2], args.checksum_list, args.create_only),
                .gc => try mutations.gc(ctx, if (args.dry) &s.library else s.writer(), args.dry),
                else => unreachable,
            }
        },
    }
}

/// Run one command, keeping diagnostics and progress off stdout.
pub fn main(init: std.process.Init) u8 {
    var buf: [8192]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buf);
    run(init, &stdout.interface) catch |err| {
        if (err == error.Usage) std.debug.print("{s}", .{usage}) else std.debug.print("mlx-pack: {s}\n", .{@errorName(err)});
        return 1;
    };
    stdout.interface.flush() catch {
        std.debug.print("mlx-pack: stdout write failed\n", .{});
        return 1;
    };
    return 0;
}

/// Compute payload throughput using monotonic elapsed nanoseconds.
pub fn rate(bytes: u64, ns: i96) f64 {
    return @as(f64, @floatFromInt(bytes)) * 1e9 / @as(f64, @floatFromInt(@max(ns, 1))) / 1048576;
}
