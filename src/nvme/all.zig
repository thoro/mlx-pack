const std = @import("std");
test "numeric addresses" {
    const net = @import("net.zig");
    try std.testing.expectError(error.BadAddress, net.connect("bad", 1, net.until(10)));
}
test {
    _ = @import("wire.zig");
}
