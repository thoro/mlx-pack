//! CRC-32/ISCSI. Check the running CPU once per stream, including in generic builds.
const std = @import("std");
const builtin = @import("builtin");
const Standard = std.hash.crc.@"CRC-32/ISCSI";

fn supported() bool {
    switch (builtin.cpu.arch) {
        .aarch64 => {
            if (builtin.os.tag == .linux) {
                const aux = if (builtin.link_libc) std.c.getauxval else std.os.linux.getauxval;
                return aux(std.elf.AT.HWCAP) & std.os.linux.HWCAP.CRC32 != 0;
            }
            if (builtin.cpu.has(.aarch64, .crc)) return true;
            if (builtin.os.tag == .macos) {
                var value: c_int = 0;
                var len: usize = @sizeOf(c_int);
                return std.c.sysctlbyname("hw.optional.armv8_crc32", &value, &len, null, 0) == 0 and value != 0;
            }
            return false;
        },
        .x86_64 => {
            var ecx: u32 = undefined;
            asm volatile ("cpuid"
                : [features] "={ecx}" (ecx),
                : [leaf] "{eax}" (@as(u32, 1)),
                : .{ .eax = true, .ebx = true, .edx = true });
            return ecx & (1 << 20) != 0; // SSE4.2
        },
        else => return false,
    }
}

inline fn step(crc: u32, x: anytype) u32 {
    const wide = @TypeOf(x) == u64;
    switch (builtin.cpu.arch) {
        .aarch64 => {
            const op = if (wide) "crc32cx %[out:w], %[crc:w], %[x]" else "crc32cb %[out:w], %[crc:w], %[x:w]";
            return asm (".arch_extension crc\n" ++ op
                : [out] "=r" (-> u32),
                : [crc] "r" (crc),
                  [x] "r" (x),
            );
        },
        .x86_64 => {
            var result: u64 = crc;
            asm (if (wide) "crc32q %[x], %[crc]" else "crc32b %[x], %[crc:k]"
                : [crc] "+r" (result),
                : [x] "r" (x),
            );
            return @truncate(result);
        },
        else => unreachable,
    }
}

fn hardware(initial: u32, bytes: []const u8) u32 {
    var crc = initial;
    var rest = bytes;
    while (rest.len >= 8) : (rest = rest[8..])
        crc = step(crc, std.mem.readInt(u64, rest[0..8], .little));
    for (rest) |byte| crc = step(crc, byte);
    return crc;
}

pub const Crc = union(enum) {
    cpu: u32,
    fallback: Standard,

    /// Start a CRC at the standard all-ones seed.
    pub fn init() Crc {
        return if (!@inComptime() and supported()) .{ .cpu = 0xffffffff } else .{ .fallback = Standard.init() };
    }

    /// Append any number of bytes, at any alignment.
    pub fn update(self: *Crc, bytes: []const u8) void {
        switch (self.*) {
            .cpu => |*crc| crc.* = hardware(crc.*, bytes),
            .fallback => |*crc| crc.update(bytes),
        }
    }

    /// Return the complemented CRC without consuming the stream.
    pub fn final(self: Crc) u32 {
        return switch (self) {
            .cpu => |crc| ~crc,
            .fallback => |crc| crc.final(),
        };
    }

    /// Checksum one contiguous buffer.
    pub fn hash(bytes: []const u8) u32 {
        var c = init();
        c.update(bytes);
        return c.final();
    }
};

fn check(data: []const u8, split: usize) !void {
    const want = Standard.hash(data);
    try std.testing.expectEqual(want, Crc.hash(data));
    var crc = Crc.init();
    crc.update(data[0..split]);
    crc.update(&.{});
    crc.update(data[split..]);
    try std.testing.expectEqual(want, crc.final());
    var slow = Crc{ .fallback = Standard.init() };
    slow.update(data[0..split]);
    slow.update(data[split..]);
    try std.testing.expectEqual(want, slow.final());
}

test "CRC32C matches the standard at every short length, alignment and random split" {
    var rng = std.Random.DefaultPrng.init(925);
    const rand = rng.random();
    var bytes: [4096 + 15]u8 align(16) = undefined;
    rand.bytes(&bytes);
    for (0..16) |offset| {
        for (0..4097) |n| try check(bytes[offset..][0..n], rand.uintAtMost(usize, n));
    }
    const large = try std.testing.allocator.alloc(u8, (5 << 20) + 35);
    defer std.testing.allocator.free(large);
    rand.bytes(large);
    try check(large[1..], 1048577);
    try check(large[3..], 0);
}

/// Time the original implementation, forced fallback and detected path on one thread.
pub fn main(init: std.process.Init) !void {
    const buf = try init.arena.allocator().alloc(u8, 8 << 20);
    var rng = std.Random.DefaultPrng.init(925);
    rng.random().bytes(buf);
    inline for (.{ "standard", "fallback", "detected" }, 0..) |name, i| {
        var c = switch (i) {
            0 => Standard.init(),
            1 => Crc{ .fallback = Standard.init() },
            2 => Crc.init(),
            else => unreachable,
        };
        const start = std.Io.Timestamp.now(init.io, .awake);
        for (0..128) |_| c.update(buf);
        const ns = start.durationTo(.now(init.io, .awake)).nanoseconds;
        std.debug.print("{s} {d:.3} GiB/s, CRC {x}, CPU support {}\n", .{ name, 1e9 / @as(f64, @floatFromInt(ns)), c.final(), supported() });
    }
}
