pub const block = @import("blockdev.zig");
pub const disk = @import("format.zig");

test {
    _ = @import("blockdev_file.zig");
    _ = disk;
}
