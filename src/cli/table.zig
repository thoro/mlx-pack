const std = @import("std");

/// A small arena-backed text table with widths computed from all rows.
pub fn Table(comptime headings: []const []const u8) type {
    return struct {
        const Self = @This();
        const Row = [headings.len][]const u8;

        a: std.mem.Allocator,
        rows: std.ArrayList(Row) = .empty,

        fn cell(self: *Self, value: anytype) ![]const u8 {
            return switch (@typeInfo(@TypeOf(value))) {
                .int, .comptime_int => std.fmt.allocPrint(self.a, "{d}", .{value}),
                .float => std.fmt.allocPrint(self.a, "{d:.2}", .{value}),
                .@"enum" => @tagName(value),
                .optional => if (value) |v| self.cell(v) else "-",
                else => value,
            };
        }

        /// Append one row, borrowing string values until print.
        pub fn add(self: *Self, cells: anytype) !void {
            var row: Row = undefined;
            inline for (cells, 0..headings.len) |v, i| row[i] = try self.cell(v);
            try self.rows.append(self.a, row);
        }

        /// Write headings and left-aligned columns separated by two spaces.
        pub fn print(self: Self, out: *std.Io.Writer) !void {
            var widths: [headings.len]usize = undefined;
            for (headings, &widths) |h, *w| w.* = h.len;
            for (self.rows.items) |row| {
                for (row, &widths) |v, *w| w.* = @max(w.*, v.len);
            }
            for (0..self.rows.items.len + 1) |i| {
                const row = if (i == 0) headings else &self.rows.items[i - 1];
                for (row, widths, 0..) |v, w, j| {
                    try out.writeAll(v);
                    if (j + 1 < headings.len) try out.splatByteAll(' ', w - v.len + 2);
                }
                try out.writeByte('\n');
            }
        }
    };
}
