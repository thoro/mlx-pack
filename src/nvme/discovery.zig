//! Discovery log format 0. Entry strings borrow from the owned record pages.
const std = @import("std");
const ctrl = @import("controller.zig");
const get = @import("wire.zig").get;
pub const nqn = ctrl.discovery_nqn;

pub const Entry = struct {
    trtype: u8,
    adrfam: u8,
    subtype: u8,
    portid: u16,
    cntlid: u16,
    trsvcid: []const u8,
    subnqn: []const u8,
    traddr: []const u8,

    fn field(bytes: []const u8) []const u8 {
        return std.mem.trimEnd(u8, std.mem.sliceTo(bytes, 0), " ");
    }

    fn parse(record: *const [1024]u8) Entry {
        return .{
            .trtype = record[0],
            .adrfam = record[1],
            .subtype = record[2],
            .portid = get(u16, record, 4),
            .cntlid = get(u16, record, 6),
            .trsvcid = field(record[32..64]),
            .subnqn = field(record[256..512]),
            .traddr = field(record[512..768]),
        };
    }
};

pub const List = struct {
    allocator: std.mem.Allocator,
    generation: u64,
    records: []u8,
    entries: []Entry,

    /// Free all entries and their backing strings.
    pub fn deinit(self: List) void {
        self.allocator.free(self.entries);
        self.allocator.free(self.records);
    }
};

/// Connect only to the discovery controller. Discard mixed generations and
/// bound retries and allocation even if the remote log never settles.
pub fn discover(allocator: std.mem.Allocator, address: []const u8, port: u16, options: ctrl.Options) !List {
    var opt = options;
    opt.kato_ms = 0;
    const c = try ctrl.Controller.open(.{ .address = address, .port = port, .subnqn = nqn }, opt);
    defer c.close();
    for (0..4) |_| {
        return readGeneration(allocator, c) catch |err| switch (err) {
            error.RestartDiscovery => continue,
            else => return err,
        };
    }
    return error.UnstableLog;
}

fn readGeneration(allocator: std.mem.Allocator, c: ctrl.Controller) !List {
    var header: [1024]u8 = undefined;
    try c.log(0x70, 0, 0, &header);
    const gen = get(u64, &header, 0);
    const count = get(u64, &header, 8);
    if (get(u16, &header, 16) != 0 or count > 65536) return error.Unsupported;
    const records = try allocator.alloc(u8, count * 1024);
    errdefer allocator.free(records);
    var pos: usize = 0;
    while (pos < records.len) {
        const end = @min(pos + 4096, records.len);
        try c.log(0x70, 0, 1024 + pos, records[pos..end]);
        pos = end;
    }
    try c.log(0x70, 0, 0, &header);
    if (get(u64, &header, 0) != gen or get(u64, &header, 8) != count) {
        return error.RestartDiscovery;
    }
    const entries = try allocator.alloc(Entry, count);
    for (entries, 0..) |*entry, i| entry.* = Entry.parse(records[i * 1024 ..][0..1024]);
    return .{ .allocator = allocator, .generation = gen, .records = records, .entries = entries };
}
