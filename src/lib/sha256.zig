//! SHA-256 with runtime dispatch for generic arm64 Linux executables.
//! Keep the standard streaming state, partial blocks, padding and fallback.
const std = @import("std");
const builtin = @import("builtin");
const Standard = std.crypto.hash.sha2.Sha256;
const Sha256 = @This();
pub const Digest = [Standard.digest_length]u8;

state: Standard = .init(.{}),
accelerated: bool,

fn supported() bool {
    if (builtin.cpu.arch != .aarch64) return false;
    if (builtin.os.tag == .linux) {
        const aux = if (builtin.link_libc) std.c.getauxval else std.os.linux.getauxval;
        return aux(std.elf.AT.HWCAP) & std.os.linux.HWCAP.SHA2 != 0;
    }
    return builtin.cpu.has(.aarch64, .sha2);
}

/// Choose the compression path once per file.
pub fn init() Sha256 {
    return .{ .accelerated = supported() };
}

/// Append bytes at any alignment. The standard library already uses the
/// instructions when the deployment target guarantees them (arm64 macOS).
pub fn update(self: *Sha256, input: []const u8) void {
    if (builtin.cpu.arch != .aarch64 or builtin.cpu.has(.aarch64, .sha2) or !self.accelerated)
        return self.state.update(input);
    var bytes = input;
    if (self.state.buf_len != 0) {
        const n = @min(bytes.len, Standard.block_length - self.state.buf_len);
        self.state.update(bytes[0..n]);
        bytes = bytes[n..];
    }
    const full = std.mem.alignBackward(usize, bytes.len, Standard.block_length);
    blocks(&self.state.s, bytes[0..full]);
    self.state.total_len += full;
    self.state.update(bytes[full..]);
}

/// Finish the stream and return the 32 digest bytes in wire order.
pub fn final(self: *Sha256) Digest {
    return self.state.finalResult();
}

const V = @Vector(4, u32);
// FIPS 180-4, section 4.2.2, four rounds per instruction.
const constants = [16]V{
    .{ 0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5 },
    .{ 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5 },
    .{ 0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3 },
    .{ 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174 },
    .{ 0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc },
    .{ 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da },
    .{ 0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7 },
    .{ 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967 },
    .{ 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13 },
    .{ 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85 },
    .{ 0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3 },
    .{ 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070 },
    .{ 0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5 },
    .{ 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3 },
    .{ 0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208 },
    .{ 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2 },
};

fn blocks(state: *[8]u32, data: []const u8) void {
    var lo: V = state[0..4].*;
    var hi: V = state[4..8].*;
    var rest = data;
    while (rest.len != 0) : (rest = rest[64..]) {
        var a = lo;
        var e = hi;
        var words: [16]V = undefined;
        inline for (constants, 0..) |k, i| {
            if (i < 4) {
                words[i] = @byteSwap(@as(V, @bitCast(rest[i * 16 ..][0..16].*)));
            } else {
                words[i] = asm (
                    \\.arch_extension sha2
                    \\sha256su0.4s %[w], %[b]
                    \\sha256su1.4s %[w], %[c], %[d]
                    : [w] "=&w" (-> V),
                    : [_] "0" (words[i - 4]),
                      [b] "w" (words[i - 3]),
                      [c] "w" (words[i - 2]),
                      [d] "w" (words[i - 1]),
                );
            }
            const prev = a;
            const wk = words[i] +% k;
            a = asm (".arch_extension sha2\nsha256h.4s %[a], %[e], %[wk]"
                : [a] "=w" (-> V),
                : [_] "0" (prev),
                  [e] "w" (e),
                  [wk] "w" (wk),
            );
            e = asm (".arch_extension sha2\nsha256h2.4s %[e], %[a], %[wk]"
                : [e] "=w" (-> V),
                : [_] "0" (e),
                  [a] "w" (prev),
                  [wk] "w" (wk),
            );
        }
        lo +%= a;
        hi +%= e;
    }
    state[0..4].* = lo;
    state[4..8].* = hi;
}

test "SHA-256 matches std for every short length, unaligned and split updates" {
    var rng = std.Random.DefaultPrng.init(12);
    const rand = rng.random();
    var bytes: [4096 + 15]u8 = undefined;
    rand.bytes(&bytes);
    for (0..4097) |n| {
        const data = bytes[n % 16 ..][0..n];
        var want: Digest = undefined;
        Standard.hash(data, &want, .{});
        var whole = init();
        whole.update(data);
        try std.testing.expectEqual(want, whole.final());
        const i = rand.uintAtMost(usize, n);
        const j = rand.intRangeAtMost(usize, i, n);
        for ([_]bool{ supported(), false }) |use_cpu| {
            var split: Sha256 = .{ .accelerated = use_cpu };
            split.update(data[0..i]);
            split.update(&.{});
            split.update(data[i..j]);
            split.update(data[j..]);
            try std.testing.expectEqual(want, split.final());
        }
    }
}

/// Compare one GiB on a single thread with and without runtime acceleration.
pub fn main(process: std.process.Init) !void {
    const data = try process.arena.allocator().alloc(u8, 8 << 20);
    var rng = std.Random.DefaultPrng.init(12);
    rng.random().bytes(data);
    inline for (.{ "standard", "detected" }, 0..) |name, i| {
        var stream = if (i == 0) Standard.init(.{}) else init();
        const start = std.Io.Timestamp.now(process.io, .awake);
        for (0..128) |_| stream.update(data);
        const result = if (i == 0) stream.finalResult() else stream.final();
        const ns = start.durationTo(.now(process.io, .awake)).nanoseconds;
        std.debug.print("{s} {d:.3} GiB/s {x}, SHA2 {}\n", .{ name, 1e9 / @as(f64, @floatFromInt(ns)), &result, supported() });
    }
}
