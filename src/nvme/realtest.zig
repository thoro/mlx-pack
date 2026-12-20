//! Destructive interoperability test for a disposable namespace.
//! zig build-exe src/nvme/realtest.zig -lc -target aarch64-linux-musl -O ReleaseSafe
const std = @import("std");
const ctrl = @import("controller.zig");
const discovery = @import("discovery.zig");
const net = @import("net.zig");
const io = @import("queue.zig");
const block = @import("contract.zig");
const Pool = @import("blockdev.zig").Pool(block);
const a = std.heap.c_allocator;
const print = std.debug.print;
const mib = 1024 * 1024;
const gib = 1024 * mib;
const max_request = 8 * mib;
const max_queues = 32;
const max_depth = 1024;
const retained_mib = 256;
const stack: std.Thread.SpawnConfig = .{ .stack_size = 512 * 1024 };
const usage =
    \\Usage: realtest --addr IP --port PORT --subnqn NQN --hostnqn NQN
    \\                [--nsid 1] [--queues 4 --qd 32 | --sweep 1:1,4:32,8:128]
    \\                [--rcvbuf BYTES] [--sndbuf BYTES]
    \\                [--write-gib 2] [--seconds 20] [--json out.json]
    \\Overwrites the first --write-gib GiB of the namespace. Use a disposable target.
    \\Q:D means 1..32 queues and 1..1024 total outstanding reads.
    \\Buffer sizes apply to I/O sockets only, default OS settings, 64 MiB total requests.
    \\Each point runs sequential and random reads for --seconds each, plus drain.
    \\
;

const Point = struct {
    queues: u16,
    qd: u16,

    fn validate(p: Point) !void {
        if (p.queues == 0 or p.queues > max_queues or p.qd == 0 or p.qd > max_depth)
            return error.InvalidOptions;
    }

    fn perQueue(p: Point) u16 {
        return (p.qd + p.queues - 1) / p.queues;
    }
};

const Config = struct {
    path: ctrl.Path = .{ .address = "", .subnqn = "", .port = 0 },
    opt: ctrl.Options = .{ .host_id = undefined, .host_nqn = "", .ana_poll_ms = 0, .max_bytes = max_request },
    bytes: u64 = 2 * gib,
    seconds: u32 = 20,
    json: ?[]const u8 = null,
    seed: u64,

    sweep: []const Point = &.{},

    fn parse(allocator: std.mem.Allocator, args: []const []const u8) !Config {
        var single = false;
        var sweep: ?[]const u8 = null;
        var cfg = Config{ .seed = net.now() };
        if (args.len % 2 != 0) return error.MissingValue;
        var i: usize = 0;
        while (i < args.len) : (i += 2) {
            const flag = args[i];
            const val = args[i + 1];
            if (val.len == 0 or std.mem.startsWith(u8, val, "--")) return error.MissingValue;
            var prev: usize = 0;
            while (prev < i) : (prev += 2) {
                if (std.mem.eql(u8, flag, args[prev])) return error.DuplicateFlag;
            }
            const eq = std.mem.eql;
            if (eq(u8, flag, "--addr")) {
                cfg.path.address = val;
            } else if (eq(u8, flag, "--port")) {
                cfg.path.port = try std.fmt.parseInt(u16, val, 10);
            } else if (eq(u8, flag, "--subnqn")) {
                cfg.path.subnqn = val;
            } else if (eq(u8, flag, "--hostnqn")) {
                cfg.opt.host_nqn = val;
            } else if (eq(u8, flag, "--nsid")) {
                cfg.opt.nsid = try std.fmt.parseInt(u32, val, 10);
            } else if (eq(u8, flag, "--queues")) {
                single = true;
                cfg.opt.queues = try std.fmt.parseInt(u16, val, 10);
            } else if (eq(u8, flag, "--qd")) {
                single = true;
                cfg.opt.depth = try std.fmt.parseInt(u16, val, 10);
            } else if (eq(u8, flag, "--sweep")) {
                sweep = val;
            } else if (eq(u8, flag, "--rcvbuf")) {
                cfg.opt.buffers.rcvbuf = try std.fmt.parseInt(u31, val, 10);
            } else if (eq(u8, flag, "--sndbuf")) {
                cfg.opt.buffers.sndbuf = try std.fmt.parseInt(u31, val, 10);
            } else if (eq(u8, flag, "--write-gib")) {
                cfg.bytes = try std.math.mul(u64, try std.fmt.parseInt(u64, val, 10), gib);
            } else if (eq(u8, flag, "--seconds")) {
                cfg.seconds = try std.fmt.parseInt(u32, val, 10);
            } else if (eq(u8, flag, "--json")) {
                cfg.json = val;
            } else return error.UnknownFlag;
        }
        if (cfg.path.address.len == 0 or cfg.path.port == 0 or cfg.path.subnqn.len == 0 or
            cfg.opt.host_nqn.len == 0 or cfg.path.subnqn.len > 223 or cfg.opt.host_nqn.len > 223 or
            cfg.opt.nsid == 0 or cfg.opt.nsid == 0xffffffff or cfg.bytes == 0 or cfg.seconds == 0)
            return error.InvalidOptions;
        if (sweep) |list| {
            if (single) return error.ConflictingFlags;
            const points = try allocator.alloc(Point, 1 + std.mem.countScalar(u8, list, ','));
            errdefer allocator.free(points);
            var iter = std.mem.splitScalar(u8, list, ',');
            cfg.opt.queues = 0;
            cfg.opt.depth = 0;
            for (points) |*point| {
                const item = iter.next().?;
                const sep = std.mem.findScalar(u8, item, ':') orelse return error.InvalidOptions;
                point.* = .{
                    .queues = std.fmt.parseInt(u16, item[0..sep], 10) catch return error.InvalidOptions,
                    .qd = std.fmt.parseInt(u16, item[sep + 1 ..], 10) catch return error.InvalidOptions,
                };
                try point.validate();
                cfg.opt.queues = @max(cfg.opt.queues, point.queues);
                cfg.opt.depth = @max(cfg.opt.depth, point.perQueue());
            }
            cfg.sweep = points;
        } else try cfg.singlePoint().validate();
        // Budget explicit socket requests across all connections. Linux
        // can report twice the request to account for socket overhead.
        const per_socket = @as(usize, cfg.opt.buffers.rcvbuf) + cfg.opt.buffers.sndbuf;
        if (per_socket * cfg.opt.queues > 64 * mib) {
            allocator.free(cfg.sweep);
            return error.SocketBufferBudget;
        }
        // A consistent 128-bit identity across discovery, admin and I/O connections.
        var hash: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(cfg.opt.host_nqn, &hash, .{});
        cfg.opt.host_id = hash[0..16].*;
        return cfg;
    }

    fn singlePoint(cfg: Config) Point {
        return .{ .queues = cfg.opt.queues, .qd = cfg.opt.depth };
    }

    fn checkWindow(cfg: Config, s: *io.Session) !void {
        if (cfg.sweep.len != 0 and s.queues.len < cfg.opt.queues) return error.InsufficientQueues;
        if (cfg.sweep.len == 0) {
            if (s.queues.len * s.depth < cfg.opt.depth) return error.InsufficientQueueDepth;
        } else for (cfg.sweep) |point| {
            if (point.perQueue() > s.depth) return error.InsufficientQueueDepth;
        }
    }
};

// Counter-based SplitMix64. A 4 KiB random read needs no other data to verify it.
fn pattern(seed: u64, off: u64, dst: []u8) void {
    var word = off / 8;
    var pos: usize = 0;
    while (pos < dst.len) : (pos += 8) {
        var x = seed +% (word *% 0x9e3779b97f4a7c15);
        x = (x ^ (x >> 30)) *% 0xbf58476d1ce4e5b9;
        x = (x ^ (x >> 27)) *% 0x94d049bb133111eb;
        std.mem.writeInt(u64, dst[pos..][0..8], x ^ (x >> 31), .little);
        word += 1;
    }
}

fn compare(seed: u64, off: u64, src: []const u8) !void {
    var expected: [4096]u8 = undefined;
    var pos: usize = 0;
    while (pos < src.len) : (pos += expected.len) {
        const chunk = src[pos..][0..expected.len];
        pattern(seed, off + pos, &expected);
        if (!std.mem.eql(u8, &expected, chunk)) {
            for (chunk, expected, 0..) |got, want, i| {
                if (got != want) {
                    print("Mismatch at byte {d}, expected {x}, got {x}\n", .{ off + pos + i, want, got });
                    return error.DataMismatch;
                }
            }
        }
    }
}

fn writePattern(cfg: Config, d: block.BlockDev) !void {
    const data = try a.alloc(u8, max_request);
    defer a.free(data);
    var size: usize = d.lba_bytes;
    var off: usize = 0;
    while (off < cfg.bytes) {
        const buf = data[0..@min(size, cfg.bytes - off)];
        pattern(cfg.seed, off, buf);
        try d.writeAt(buf, off);
        off += buf.len;
        size = if (size == max_request) d.lba_bytes else size * 2;
    }
    try d.flush();
}

fn verify(cfg: Config, d: block.BlockDev) !void {
    const data = try a.alloc(u8, max_request);
    defer a.free(data);
    var off: usize = 0;
    while (off < cfg.bytes) : (off += max_request) {
        const buf = data[0..@min(max_request, cfg.bytes - off)];
        var ranges: [8]block.Range = undefined;
        const batch = ranges[0 .. buf.len / mib];
        for (batch, 0..) |*range, i| {
            range.* = .{ .dst = buf[i * mib ..][0..mib], .off = off + i * mib };
        }
        try d.readBatch(batch);
        for (batch) |r| if (r.status) |err| return err;
        try compare(cfg.seed, off, buf);
    }
}

// Exercise eight callers on the same BlockDev used for write and read-back.
const Reader = struct {
    cfg: *const Config,
    device: block.BlockDev,
    depth: usize,
    index: usize,
    failure: ?anyerror = null,

    fn run(self: *Reader) void {
        self.check() catch |err| {
            self.failure = err;
        };
    }

    fn check(self: *Reader) !void {
        var rng = std.Random.DefaultPrng.init(self.index);
        const ranges = try a.alloc(block.Range, self.depth);
        defer a.free(ranges);
        const data = try a.alloc(u8, 4096 * self.depth);
        defer a.free(data);
        var remaining: usize = 256;
        while (remaining > 0) {
            const batch = ranges[0..@min(self.depth, remaining)];
            for (batch, 0..) |*range, i| range.* = .{
                .off = rng.random().uintLessThan(u64, self.cfg.bytes / 4096) * 4096,
                .dst = data[i * 4096 ..][0..4096],
            };
            try self.device.readBatch(batch);
            for (batch) |r| try compare(self.cfg.seed, r.off, r.dst);
            remaining -= batch.len;
        }
    }
};

fn batches(cfg: *const Config, device: block.BlockDev, depth: usize) !void {
    var readers: [8]Reader = undefined;
    var threads: [7]std.Thread = undefined;
    var started: usize = 0;
    {
        defer for (threads[0..started]) |t| t.join();
        for (&readers, 0..) |*r, i| {
            r.* = .{ .cfg = cfg, .device = device, .depth = @min(depth, 256), .index = i };
            if (i == threads.len) {
                r.run();
            } else {
                threads[i] = try std.Thread.spawn(stack, Reader.run, .{r});
                started += 1;
            }
        }
    }
    for (readers) |r| if (r.failure) |err| return err;
}

// Keep the leading eight significant bits of nanosecond samples. The
// reported lower bucket edge is within 1% even on a long benchmark.
const Histogram = struct {
    bins: [64][256]u64 = @splat(@splat(0)),
    count: u64 = 0,

    fn add(self: *Histogram, ns: u64) void {
        const shift: u6 = @intCast(56 -| @clz(ns));
        self.bins[shift][ns >> shift] += 1;
        self.count += 1;
    }

    fn percentileUs(self: *const Histogram, percent: u64) f64 {
        var rank = (self.count * percent + 99) / 100;
        for (&self.bins, 0..) |*row, shift| {
            for (row, 0..) |n, i| {
                if (rank <= n) return @as(f64, @floatFromInt(i << @intCast(shift))) / 1000;
                rank -= n;
            }
        }
        unreachable;
    }
};

const Latency = struct {
    p50_us: f64,
    p99_us: f64,

    fn from(h: *const Histogram) Latency {
        return .{ .p50_us = h.percentileUs(50), .p99_us = h.percentileUs(99) };
    }
};

const RandomLatency = struct {
    submit: Latency,
    credit_wait: Latency,
    send_to_completion: Latency,
    collection: Latency,
    blocked_reads: u64,
};

// Linux TCP_INFO is append-only. Read the prefix through tcpi_total_retrans
// (linux/tcp.h) once per selected socket outside each end of the timer.
const TcpSample = struct {
    rtt_sum_us: u64 = 0,
    retransmits: u32 = 0,

    fn read(s: *io.Session, queues: usize) ?TcpSample {
        if (@import("builtin").os.tag != .linux) return null;
        const c = std.c;
        var sample: TcpSample = .{};
        for (s.queues[0..queues]) |*q| {
            var info: extern struct {
                prefix: [68]u8,
                rtt_us: u32,
                middle: [28]u8,
                total_retrans: u32,
            } = undefined;
            var len: c.socklen_t = @sizeOf(@TypeOf(info));
            if (c.getsockopt(q.conn.fd, c.IPPROTO.TCP, c.TCP.INFO, &info, &len) != 0 or len < @sizeOf(@TypeOf(info)))
                return null;
            sample.rtt_sum_us += info.rtt_us;
            sample.retransmits +%= info.total_retrans;
        }
        return sample;
    }
};

const Metrics = struct {
    reads: u64,
    seconds: f64,
    mib_s: f64,
    iops: f64,
    p50_us: f64,
    p99_us: f64,
    buffer_bytes: usize,
    verified_slots: usize,
    user_seconds: f64,
    system_seconds: f64,
    user_cores: f64,
    system_cores: f64,
    cores: f64,
    gib_per_cpu_second: f64,
    recv_calls_per_io: f64,
    send_calls_per_io: f64,
    random_latency: ?RandomLatency,
    queue_one_buffers: net.Buffers,
    session_socket_limit_bytes: u64,
    mean_tcp_rtt_us: ?f64,
    client_retransmits: ?u32,
};

fn asFloat(n: anytype) f64 {
    return @floatFromInt(n);
}

fn cpuSeconds(start: std.c.timeval, end: std.c.timeval) f64 {
    return asFloat(end.sec - start.sec) + asFloat(end.usec - start.usec) / 1e6;
}

const Samples = struct {
    total: Histogram,
    submit: Histogram,
    credit_wait: Histogram,
    service: Histogram,
    collection: Histogram,
    blocked: u64,

    fn merge(self: *Samples, other: *const Samples) void {
        inline for (.{ "total", "submit", "credit_wait", "service", "collection" }) |field| {
            const dst = &@field(self, field);
            const src = &@field(other, field);
            for (&dst.bins, &src.bins) |*row, *add| {
                for (row, add) |*n, value| n.* += value;
            }
            dst.count += src.count;
        }
        self.blocked += other.blocked;
    }
};

const Slot = struct {
    ticket: io.Ticket = undefined,
    timing: io.Timing = undefined,
    started: u64 = 0,
    off: u64 = 0,
    pos: usize = 0,
    pending: bool = false,
};

// All workers use the same timed interval, starting after allocation and spawn.
const Job = struct {
    session: *io.Session,
    size: usize,
    blocks: u64,
    queues: usize,
    workers: usize,
    sequential: std.atomic.Value(u64) = .init(0),
    lock: net.Mutex = .{},
    ready: net.Condition = .{},
    end: u64 = 0,

    fn start(self: *Job, end: u64) void {
        self.lock.lock();
        self.end = end;
        self.ready.wake();
        self.lock.unlock();
    }
};

// One producer per active queue. A slow completion can delay refills on
// that queue only. When D < Q, each producer rotates over its own subset.
const Worker = struct {
    job: *Job,
    index: usize,
    slots: []Slot,
    samples: *Samples,
    data: []u8,
    retained: usize,
    failure: ?anyerror = null,

    fn run(self: *Worker) void {
        const job = self.job;
        job.lock.lock();
        while (job.end == 0) job.ready.wait(&job.lock);
        job.lock.unlock();
        if (job.end == 1) return; // A sibling failed to spawn.
        self.drive() catch |err| {
            self.failure = err;
        };
    }

    fn drive(self: *Worker) !void {
        const job = self.job;
        const size = job.size;
        const random = size == 4096;
        const samples = self.samples;
        var rng = std.Random.DefaultPrng.init(12345 + self.index);
        var queue = self.index;
        var active = self.slots.len;
        defer for (self.slots) |*slot| {
            if (slot.pending) _ = slot.ticket.wait();
        };
        while (active != 0) {
            for (self.slots, 0..) |*slot, i| {
                if (slot.pending) {
                    const failure = slot.ticket.wait();
                    slot.pending = false;
                    if (failure) |err| return err;
                    if (slot.pos == size) {
                        const now = net.now();
                        samples.total.add(now - slot.started);
                        if (random) {
                            const timing = slot.timing;
                            samples.submit.add(timing.sent - slot.started);
                            samples.credit_wait.add(timing.credit_wait_ns);
                            samples.service.add(timing.completed - timing.sent);
                            samples.collection.add(now - timing.completed);
                            samples.blocked += @intFromBool(timing.credit_wait_ns > 0);
                        }
                        if (now >= job.end) {
                            active -= 1;
                            continue;
                        }
                        slot.pos = 0;
                    }
                } else if (slot.pos == size) continue;
                if (slot.pos == 0) {
                    const index = if (random) rng.random().uintLessThan(u64, job.blocks) else job.sequential.fetchAdd(1, .monotonic) % job.blocks;
                    slot.off = index * size;
                    slot.started = net.now();
                }
                // Excess sequential slots share one discard buffer per queue.
                // Only its single receiver writes it. Nobody reads it, even
                // when the controller interleaves PDUs for different CIDs.
                const n = @min(size - slot.pos, job.session.limit);
                const buf = self.data[@min(i, self.retained) * size + slot.pos ..][0..n];
                job.session.issueOn(queue, &slot.ticket, i, slot.off + slot.pos, buf, &.{}, if (random) &slot.timing else null);
                queue += job.workers;
                if (queue >= job.queues) queue = self.index;
                slot.pos += n;
                slot.pending = true;
            }
        }
    }
};

fn share(total: usize, count: usize, index: usize) usize {
    return total / count + @as(usize, @intFromBool(index < total % count));
}

fn benchmark(cfg: Config, s: *io.Session, point: Point, size: usize) !Metrics {
    if (point.queues > s.queues.len) return error.InsufficientQueues;
    if (point.perQueue() > s.depth) return error.InsufficientQueueDepth;
    const random = size == 4096;
    const depth: usize = point.qd;
    const count: usize = @min(point.queues, depth);
    const retained = if (random) depth else @min(retained_mib, depth);
    const buffers = retained + if (depth > retained) count else 0;
    const bytes = buffers * size;
    print("  {d} KiB {s}, {d} queues, total QD {d}, {d:.3} MiB of read buffers, verify {d} slots\n", .{
        size / 1024, if (random) "random" else "sequential", point.queues, depth, asFloat(bytes) / mib, retained,
    });
    const data = try a.alloc(u8, bytes);
    defer a.free(data);
    const slots = try a.alloc(Slot, depth);
    defer a.free(slots);
    @memset(slots, .{});
    const samples = try a.alloc(Samples, count);
    defer a.free(samples);
    @memset(std.mem.sliceAsBytes(samples), 0);
    const workers = try a.alloc(Worker, count);
    defer a.free(workers);
    var job: Job = .{ .session = s, .blocks = cfg.bytes / size, .size = size, .queues = point.queues, .workers = count };
    defer job.lock.deinit();
    defer job.ready.deinit();
    var first: usize = 0;
    var byte: usize = 0;
    for (workers, 0..) |*worker, i| {
        const n = share(depth, count, i);
        const keep = share(retained, count, i);
        const len = (keep + @as(usize, @intFromBool(depth > retained))) * size;
        worker.* = .{
            .job = &job,
            .index = i,
            .slots = slots[first..][0..n],
            .data = data[byte..][0..len],
            .retained = keep,
            .samples = &samples[i],
        };
        first += n;
        byte += len;
    }
    const tcp_before = TcpSample.read(s, point.queues);
    const before = s.ioCalls();
    var threads: [max_queues - 1]std.Thread = undefined;
    var started: usize = 0;
    {
        errdefer {
            job.start(1);
            for (threads[0..started]) |t| t.join();
        }
        for (workers[1..], 0..) |*worker, i| {
            threads[i] = try std.Thread.spawn(stack, Worker.run, .{worker});
            started += 1;
        }
    }
    const cpu_start = std.posix.getrusage(std.c.rusage.SELF);
    const start = net.now();
    job.start(start + @as(u64, cfg.seconds) * std.time.ns_per_s);
    workers[0].run();
    for (threads[0..started]) |t| t.join();
    const seconds = asFloat(net.now() - start) / std.time.ns_per_s;
    const cpu_end = std.posix.getrusage(std.c.rusage.SELF);
    const after = s.ioCalls();
    const tcp_after = TcpSample.read(s, point.queues);
    for (workers) |worker| if (worker.failure) |err| return err;
    for (workers) |worker| {
        for (worker.slots[0..worker.retained], 0..) |slot, i| {
            try compare(cfg.seed, slot.off, worker.data[i * size ..][0..size]);
        }
    }
    const all = &samples[0];
    for (samples[1..]) |*sample| all.merge(sample);
    const reads = asFloat(all.total.count);
    const iops = reads / seconds;
    const user = cpuSeconds(cpu_start.utime, cpu_end.utime);
    const system = cpuSeconds(cpu_start.stime, cpu_end.stime);
    // Idle sockets from earlier points can retain large autotuned limits.
    // These are caps, not resident memory. Sample all connected I/O queues.
    var first_buffers: net.Buffers = undefined;
    var socket_bytes: u64 = 0;
    for (s.queues, 0..) |*q, i| {
        const limits = try net.Buffers.read(q.conn.fd);
        if (i == 0) first_buffers = limits;
        socket_bytes += @as(u64, limits.rcvbuf) + limits.sndbuf;
    }
    const metrics = Metrics{
        .reads = all.total.count,
        .seconds = seconds,
        .mib_s = iops * asFloat(size) / mib,
        .iops = iops,
        .p50_us = all.total.percentileUs(50),
        .p99_us = all.total.percentileUs(99),
        .buffer_bytes = bytes,
        .verified_slots = retained,
        .user_seconds = user,
        .system_seconds = system,
        .user_cores = user / seconds,
        .system_cores = system / seconds,
        .cores = (user + system) / seconds,
        .gib_per_cpu_second = if (user + system > 0) reads * asFloat(size) / gib / (user + system) else 0,
        .recv_calls_per_io = asFloat(after.receives - before.receives) / reads,
        .send_calls_per_io = asFloat(after.sends - before.sends) / reads,
        .queue_one_buffers = first_buffers,
        .session_socket_limit_bytes = socket_bytes,
        .mean_tcp_rtt_us = if (tcp_after) |tcp| asFloat(tcp.rtt_sum_us) / asFloat(point.queues) else null,
        .client_retransmits = if (tcp_before != null and tcp_after != null) tcp_after.?.retransmits -% tcp_before.?.retransmits else null,
        .random_latency = if (random) .{
            .submit = .from(&all.submit),
            .credit_wait = .from(&all.credit_wait),
            .send_to_completion = .from(&all.service),
            .collection = .from(&all.collection),
            .blocked_reads = all.blocked,
        } else null,
    };
    print("  {d} reads in {d:.3} s, {d:.1} MiB/s, {d:.0} IOPS, p50 {d:.1} us, p99 {d:.1} us\n", .{
        metrics.reads, seconds, metrics.mib_s, iops, metrics.p50_us, metrics.p99_us,
    });
    print("  {d:.2} cores ({d:.2} user, {d:.2} system), {d:.3} GiB/CPU-s, recv {d:.2} send {d:.2} calls/read\n", .{
        metrics.cores, metrics.user_cores, metrics.system_cores, metrics.gib_per_cpu_second, metrics.recv_calls_per_io, metrics.send_calls_per_io,
    });
    print("  QID 1 SO_RCVBUF {d}, SO_SNDBUF {d}, session socket limits {d:.1} MiB, mean TCP RTT {?d:.1} us, client retransmits {?d}\n", .{
        metrics.queue_one_buffers.rcvbuf, metrics.queue_one_buffers.sndbuf, asFloat(socket_bytes) / mib, metrics.mean_tcp_rtt_us, metrics.client_retransmits,
    });
    if (metrics.random_latency) |l| print("  p50/p99 us submit {d:.2}/{d:.2} (credit wait {d:.2}/{d:.2}, {d} blocked), send to completion {d:.2}/{d:.2}, collection {d:.2}/{d:.2}\n", .{
        l.submit.p50_us, l.submit.p99_us, l.credit_wait.p50_us, l.credit_wait.p99_us, l.blocked_reads, l.send_to_completion.p50_us, l.send_to_completion.p99_us, l.collection.p50_us, l.collection.p99_us,
    });
    return metrics;
}

const Step = enum { discovery, identify, ana, write_flush, read_back, random_batches, sequential_1mib, random_4kib, keep_alive, disconnect };
const Result = struct {
    step: Step,
    pass: bool,
    elapsed_ms: f64,
    failure: ?[]const u8,
    point: ?Point = null,
    metrics: ?Metrics = null,
};

const Report = struct {
    pass: bool = false,
    path: ctrl.Path,
    hostnqn: []const u8,
    nsid: u32,
    queues: u16,
    qd: u16,
    write_bytes: u64,
    seed: u64,
    seconds: u32,
    controller: ?ctrl.Info = null,
    namespace: ?ctrl.Namespace = null,
    nsze: ?u64 = null,
    actual_queues: ?usize = null,
    command_limit: ?u32 = null,
    mqes: ?u16 = null,
    usable_per_queue: ?u16 = null,
    sweep: []const Point,
    requested_buffers: net.Buffers,
    sequential_1mib: ?Metrics = null,
    random_4kib: ?Metrics = null,
    steps: []const Result = &.{},

    fn save(self: *const Report, sys: std.Io, file: std.Io.File) !void {
        const json = try std.json.Stringify.valueAlloc(a, self.*, .{ .whitespace = .indent_2 });
        defer a.free(json);
        try file.writeStreamingAll(sys, json);
        try file.writeStreamingAll(sys, "\n");
    }
};

const Run = struct {
    cfg: Config,
    report: Report,
    discovery_name: []const u8,
    results: []Result,
    admin: ?ctrl.Controller = null,
    pool: ?Pool = null,
    opened: bool = false,

    fn init(allocator: std.mem.Allocator, cfg: Config) !Run {
        const results = try allocator.alloc(Result, std.enums.values(Step).len + 2 * (cfg.sweep.len -| 1));
        var peak = cfg.opt.depth;
        for (cfg.sweep) |point| peak = @max(peak, point.qd);
        return .{ .cfg = cfg, .results = results, .discovery_name = cfg.path.subnqn, .report = .{
            .path = cfg.path,
            .hostnqn = cfg.opt.host_nqn,
            .nsid = cfg.opt.nsid,
            .queues = cfg.opt.queues,
            .qd = peak,
            .sweep = cfg.sweep,
            .requested_buffers = cfg.opt.buffers,
            .write_bytes = cfg.bytes,
            .seed = cfg.seed,
            .seconds = cfg.seconds,
        } };
    }

    // A real-target acceptance test should expose connection loss, even
    // when the BlockDev would normally recover by reconnecting.
    fn paths(ctx: *anyopaque) []const ctrl.Path {
        const self: *Run = @ptrCast(@alignCast(ctx));
        if (self.opened) return &.{};
        self.opened = true;
        return @as(*const [1]ctrl.Path, &self.cfg.path);
    }

    fn disconnect(self: *Run) !void {
        if (self.admin) |admin| admin.close();
        self.admin = null;
        if (self.pool) |*pool| {
            const lost = if (pool.current) |s| s.lost() else true;
            pool.deinit();
            self.pool = null;
            if (lost) return error.PathLost;
        }
    }

    fn step(self: *Run, result: *Result) !void {
        const cfg = self.cfg;
        const report = &self.report;
        switch (result.step) {
            .discovery => {
                const list = try discovery.discover(a, cfg.path.address, cfg.path.port, cfg.opt);
                defer list.deinit();
                for (list.entries) |entry| {
                    if (entry.trtype == 3 and entry.subtype == 2 and std.mem.eql(u8, entry.subnqn, self.discovery_name)) return;
                }
                return error.SubsystemNotListed;
            },
            .identify => {
                const admin = try ctrl.Controller.open(cfg.path, cfg.opt);
                self.admin = admin;
                const info = try admin.info();
                report.controller = info;
                const ns = try admin.namespace(cfg.opt.nsid);
                report.namespace = ns;
                report.nsze = ns.capacity_bytes / ns.lba_bytes;
                print("  MDTS={d} IOCCSZ={d} NN={d} LBA={d} bytes NSZE={d} KAS={d}\n", .{
                    info.mdts, info.ioccsz, info.nn, ns.lba_bytes, report.nsze.?, info.kas,
                });
                if (ns.capacity_bytes < cfg.bytes) return error.NamespaceTooSmall;
                if (4096 % ns.lba_bytes != 0) return error.UnsupportedLba;
            },
            .ana => {
                if (report.controller.?.ana) {
                    try self.admin.?.checkAna(report.namespace.?.group);
                } else print("  ANA not advertised\n", .{});
                try self.disconnect();
            },
            .write_flush => {
                self.pool = try Pool.open(a, .{ .ctx = self, .current = paths }, cfg.opt);
                const pool = &self.pool.?;
                const s = pool.current.?;
                if (!std.meta.eql(s.ns, report.namespace.?)) return error.NamespaceChanged;
                report.actual_queues = s.queues.len;
                report.command_limit = s.limit;
                report.mqes = @truncate(s.admin.cap);
                report.usable_per_queue = s.depth;
                report.controller = s.info;
                print("  {d}/{d} queues, MQES {d}, MAXCMD {d}, {d} usable per queue, command limit {d}, inline limit {d} bytes\n", .{
                    s.queues.len, cfg.opt.queues, report.mqes.?, s.info.maxcmd, s.depth, s.limit, s.info.inline_bytes,
                });
                if (s.info.inline_bytes < s.ns.lba_bytes or s.info.inline_bytes >= s.limit)
                    return error.CannotExerciseBothWritePaths;
                try cfg.checkWindow(s);
                try writePattern(cfg, pool.device());
            },
            .read_back => try verify(cfg, self.pool.?.device()),
            .random_batches => try batches(&self.cfg, self.pool.?.device(), self.pool.?.current.?.depth),
            .sequential_1mib, .random_4kib => {
                const s = self.pool.?.current.?;
                const point = result.point orelse Point{ .queues = @intCast(s.queues.len), .qd = cfg.opt.depth };
                const random = result.step == .random_4kib;
                const m = try benchmark(cfg, s, point, if (random) 4096 else mib);
                if (result.point != null) {
                    result.metrics = m;
                } else if (random) {
                    report.random_4kib = m;
                } else report.sequential_1mib = m;
            },
            .keep_alive => {
                // Leave only the Session monitor issuing Keep Alive at KATO/2.
                // Probe the same queue set afterwards, with no pool retry.
                const s = self.pool.?.current.?;
                net.sleep(30_000);
                if (s.lost()) return error.PathLost;
                var buf: [4096]u8 = undefined;
                var ticket: io.Ticket = undefined;
                s.issue(&ticket, 0, 0, &buf, &.{});
                if (ticket.wait()) |err| return err;
                try compare(cfg.seed, 0, &buf);
            },
            .disconnect => try self.disconnect(),
        }
    }

    fn timed(self: *Run, which: Step, point: ?Point) bool {
        const start = net.now();
        const n = self.report.steps.len;
        const result = &self.results[n];
        result.* = .{ .step = which, .point = point, .pass = false, .elapsed_ms = 0, .failure = null };
        self.step(result) catch |err| {
            result.failure = @errorName(err);
        };
        result.elapsed_ms = asFloat(net.now() - start) / std.time.ns_per_ms;
        result.pass = result.failure == null;
        self.report.steps = self.results[0 .. n + 1];
        print("{s} {s} ({d:.2} ms) {s}\n", .{ if (result.pass) "PASS" else "FAIL", @tagName(which), result.elapsed_ms, result.failure orelse "" });
        return result.pass;
    }

    fn execute(self: *Run) void {
        defer self.report.pass = self.timed(.disconnect, null) and self.report.pass;
        self.report.pass = self.workloads() and self.timed(.keep_alive, null);
    }

    fn workloads(self: *Run) bool {
        for ([_]Step{ .discovery, .identify, .ana, .write_flush, .read_back, .random_batches }) |which| {
            if (!self.timed(which, null)) return false;
        }
        for (0..@max(1, self.cfg.sweep.len)) |i| {
            const point = if (self.cfg.sweep.len == 0) null else self.cfg.sweep[i];
            if (!self.timed(.sequential_1mib, point) or !self.timed(.random_4kib, point)) return false;
        }
        return true;
    }
};

/// Run destructive read and write checks against a disposable namespace.
pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len == 2 and std.mem.eql(u8, args[1], "--help")) {
        print("{s}", .{usage});
        return 0;
    }
    const cfg = Config.parse(init.arena.allocator(), args[1..]) catch |err| {
        print("{s}\n{s}", .{ @errorName(err), usage });
        return 2;
    };
    const file = if (cfg.json) |path| try std.Io.Dir.cwd().createFile(init.io, path, .{}) else null;
    defer if (file) |f| f.close(init.io);
    print("Testing {s}:{d} {s} NSID {d}, overwriting {d} bytes, seed {d}\n", .{
        cfg.path.address, cfg.path.port, cfg.path.subnqn, cfg.opt.nsid, cfg.bytes, cfg.seed,
    });
    var run = try Run.init(init.arena.allocator(), cfg);
    run.execute();
    if (file) |f| try run.report.save(init.io, f);
    return if (run.report.pass) 0 else 1;
}

test "CLI limits, histogram and offset-dependent pattern" {
    const t = std.testing;
    const required = required_args;
    const cfg = try Config.parse(t.allocator, &required);
    try t.expectEqual(2 * gib, cfg.bytes);
    try t.expectEqual(20, cfg.seconds);
    try t.expectEqual(32, cfg.opt.depth);
    try t.expectEqual(4, cfg.opt.queues);
    try t.expectError(error.InvalidOptions, Config.parse(t.allocator, &.{}));
    try t.expectError(error.InvalidOptions, Config.parse(t.allocator, &(required ++ .{ "--qd", "1025" })));
    try t.expectError(error.InvalidOptions, Config.parse(t.allocator, &(required ++ .{ "--queues", "33" })));
    try t.expectError(error.InvalidOptions, Config.parse(t.allocator, &(required ++ .{ "--write-gib", "0" })));
    try t.expectError(error.Overflow, Config.parse(t.allocator, &(required ++ .{ "--write-gib", "17179869184" })));
    try t.expectError(error.DuplicateFlag, Config.parse(t.allocator, &(required ++ .{ "--port", "999" })));
    var hist: Histogram = .{};
    for (1..101) |i| hist.add(i * 1000);
    try t.expectApproxEqAbs(50, hist.percentileUs(50), 0.5);
    try t.expectApproxEqAbs(99, hist.percentileUs(99), 1.0);
    var buf: [8192]u8 = undefined;
    pattern(255, 0, buf[0..512]);
    pattern(255, 512, buf[512..]);
    try compare(255, 0, &buf);
    try t.expect(!std.mem.eql(u8, buf[0..4096], buf[4096..]));
    buf[4097] ^= 1;
    try t.expectError(error.DataMismatch, compare(255, 0, &buf));
}

test "realtest against the emulator, 512 byte LBAs, 256 KiB MDTS, full idle interval" {
    const t = std.testing;
    const Target = @import("emu_target.zig").Target;
    const backing = try a.alloc(u8, 16 * mib);
    defer a.free(backing);
    const target = try Target.start(a, backing, .{ .nsid = 3, .lba_shift = 9, .mdts = 6, .success = false });
    defer target.stop();
    var port: [5]u8 = undefined;
    var cfg = try Config.parse(t.allocator, &.{
        "--addr",   "127.0.0.1",          "--port",    try std.fmt.bufPrint(&port, "{d}", .{target.port}),
        "--subnqn", target.path().subnqn, "--hostnqn", "nqn.test:realtest",
        "--nsid",   "3",                  "--seconds", "1",
        "--qd",     "13",                 "--json",    "out.json",
    });
    // The test target advertises "<subnqn>.<generation>" but only accepts
    // "<subnqn>" on Connect. Preserve exact matching in the real CLI.
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var missing = try Run.init(arena.allocator(), cfg);
    missing.execute();
    try t.expect(!missing.report.pass);
    try t.expectEqualStrings("SubsystemNotListed", missing.report.steps[0].failure.?);
    try t.expectEqual(0, target.writes.load(.acquire));
    var large = try Run.init(arena.allocator(), cfg);
    large.discovery_name = "nqn.2026-01.test:memory.1";
    large.execute();
    try t.expect(!large.report.pass);
    try t.expectEqualStrings("NamespaceTooSmall", large.report.steps[1].failure.?);
    try t.expect(large.admin == null);
    try t.expectEqual(0, target.writes.load(.acquire));

    cfg.bytes = backing.len;
    var run = try Run.init(arena.allocator(), cfg);
    run.discovery_name = large.discovery_name;
    run.execute();
    try t.expect(run.report.pass);
    try t.expect(target.inline_writes.load(.acquire) > 0);
    try t.expect(target.r2ts.load(.acquire) > 0);
    try t.expectEqual(1, target.flushes.load(.acquire));
    try t.expect(target.ana_logs.load(.acquire) > 0);
    try t.expect(target.keepalives.load(.acquire) >= 6);
    try t.expectEqual(256 * 1024, target.largest_read.load(.acquire));
    try t.expectEqual(0xf, target.queues_used.load(.acquire));
    try t.expect(run.report.sequential_1mib.?.seconds >= 1);
    try t.expect(run.report.random_4kib.?.seconds >= 1);
    try compare(cfg.seed, 0, backing);

    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(t.io, cfg.json.?, .{});
    {
        defer file.close(t.io);
        try run.report.save(t.io, file);
    }
    var buf: [8192]u8 = undefined;
    const json = try tmp.dir.readFile(t.io, cfg.json.?, &buf);
    var parsed = try std.json.parseFromSlice(Report, t.allocator, json, .{});
    defer parsed.deinit();
    try t.expect(parsed.value.pass);
    try t.expectEqual(std.enums.values(Step).len, parsed.value.steps.len);
    try t.expectEqual(512, parsed.value.namespace.?.lba_bytes);
}

const required_args = [_][]const u8{ "--addr", "127.0.0.1", "--port", "4420", "--hostnqn", "nqn.test:host", "--subnqn", "nqn.test:ns" };

test "sweep syntax and the largest per-queue window are independent of point order" {
    const t = std.testing;
    const single = try Config.parse(t.allocator, &(required_args ++ .{ "--queues", "32", "--qd", "1024" }));
    try t.expectEqual(Point{ .queues = 32, .qd = 1024 }, single.singlePoint());
    try t.expectError(error.SocketBufferBudget, Config.parse(t.allocator, &(required_args ++ .{ "--sweep", "32:32", "--rcvbuf", "2097152", "--sndbuf", "1" })));
    const cfg = try Config.parse(t.allocator, &(required_args ++ .{ "--sweep", "1:1,3:98,32:1024,1:1" }));
    defer t.allocator.free(cfg.sweep);
    try t.expectEqual(32, cfg.opt.queues);
    try t.expectEqual(33, cfg.opt.depth);
    try t.expectEqual(4, cfg.sweep.len);
    try t.expectEqual(cfg.sweep[0], cfg.sweep[3]);
    for ([_][]const u8{ "1", "2:", ":2", "0:1", "33:1", "1:0", "1:1025", "1:2:", "2:4,", "1:1,,1:1" }) |bad| {
        try t.expectError(error.InvalidOptions, Config.parse(t.allocator, &(required_args ++ .{ "--sweep", bad })));
    }
    for ([_][]const u8{ "--qd", "--queues" }) |flag| {
        try t.expectError(error.ConflictingFlags, Config.parse(t.allocator, &(required_args ++ .{ "--sweep", "1:1", flag, "1" })));
    }
}

test "insufficient grants or too few credits on a subset fail before writing" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const backing = try alloc.alloc(u8, mib);
    const target = try @import("emu_target.zig").Target.start(a, backing, .{ .queues = 2, .mqes = 3 });
    defer target.stop();
    for ([_][]const u8{ "1:1,3:3", "2:4,1:4" }, [_][]const u8{ "InsufficientQueues", "InsufficientQueueDepth" }) |list, expected| {
        var cfg = try Config.parse(alloc, &(required_args ++ .{ "--sweep", list }));
        cfg.path = target.path();
        cfg.bytes = backing.len;
        var run = try Run.init(alloc, cfg);
        run.discovery_name = "nqn.2026-01.test:memory.1";
        run.execute();
        try t.expect(!run.report.pass);
        try t.expectEqualStrings(expected, run.report.steps[3].failure.?);
        try t.expectEqual(2, run.report.actual_queues.?);
        try t.expectEqual(0, target.writes.load(.acquire));
        try t.expect(run.pool == null);
    }
}

test "one session sweeps through 32 queues and 1024 logical reads with bounded buffers and ordered JSON" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const backing = try alloc.alloc(u8, 8 * mib);
    const target = try @import("emu_target.zig").Target.start(a, backing, .{ .queues = 32, .mqes = 32, .mdts = 0 });
    defer target.stop();
    var cfg = try Config.parse(alloc, &(required_args ++ .{ "--sweep", "1:1,32:1024", "--seconds", "1" }));
    cfg.path = target.path();
    cfg.bytes = backing.len;
    var run = try Run.init(alloc, cfg);
    run.discovery_name = "nqn.2026-01.test:memory.1";
    defer run.disconnect() catch {};
    try t.expect(run.workloads());
    try t.expectEqual(32, target.ios.load(.acquire));
    try t.expectEqual(1, target.flushes.load(.acquire));
    try t.expectEqual(0xffffffff, target.queues_used.load(.acquire));
    const data = try std.json.Stringify.valueAlloc(alloc, run.report, .{});
    const parsed = try std.json.parseFromSlice(Report, alloc, data, .{});
    defer parsed.deinit();
    const report = parsed.value;
    try t.expectEqual(32, report.usable_per_queue.?);
    try t.expectEqual(1024, report.qd);
    try t.expectEqual(10, report.steps.len);
    for (report.steps[6..], 0..) |step, i| {
        const point = cfg.sweep[i / 2];
        const random = i % 2 == 1;
        try t.expectEqual(point, step.point.?);
        try t.expectEqual(if (random) Step.random_4kib else Step.sequential_1mib, step.step);
        try t.expect(step.pass);
        const m = step.metrics.?;
        try t.expect(m.seconds >= 1);
        try t.expect(m.reads >= point.qd);
        try t.expect(m.user_seconds >= 0 and m.system_seconds > 0);
        try t.expectApproxEqAbs(m.user_cores + m.system_cores, m.cores, 1e-6);
        try t.expectApproxEqAbs(m.mib_s / 1024 / m.cores, m.gib_per_cpu_second, 1e-6);
        try t.expect(m.recv_calls_per_io >= 3);
        try t.expect(m.send_calls_per_io >= 1);
        try t.expect(m.buffer_bytes < 512 * mib);
        if (random) {
            try t.expectEqual(@as(usize, point.qd) * 4096, m.buffer_bytes);
            const l = m.random_latency.?;
            try t.expect(l.send_to_completion.p50_us > 0);
            try t.expect(l.submit.p99_us <= m.p99_us);
            try t.expect(l.collection.p99_us <= m.p99_us);
            try t.expectEqual(0, l.blocked_reads);
            try t.expectEqual(0, l.credit_wait.p99_us);
        } else {
            try t.expect(m.random_latency == null);
            try t.expectEqual(@min(point.qd, retained_mib), m.verified_slots);
        }
    }
    try t.expectEqual(288 * mib, report.steps[8].metrics.?.buffer_bytes);
}

test "workloads use just the selected queues and a slow queue cannot stall the others" {
    const t = std.testing;
    const backing = try a.alloc(u8, mib);
    defer a.free(backing);
    var cfg = try Config.parse(t.allocator, &(required_args ++ .{ "--seconds", "1", "--rcvbuf", "32768", "--sndbuf", "16384" }));
    cfg.bytes = backing.len;
    pattern(cfg.seed, 0, backing);
    const target = try @import("emu_target.zig").Target.start(a, backing, .{ .slow_qid = 1 });
    defer target.stop();
    const s = try io.Session.open(a, target.path(), cfg.opt);
    defer s.release();
    // A global issue-order loop can do at most about 100 reads here.
    target.slow_ms.store(20, .release);
    const m = try benchmark(cfg, s, .{ .queues = 2, .qd = 2 }, 4096);
    try t.expect(m.reads > 200);
    if (@import("builtin").os.tag == .linux) {
        try t.expect(m.mean_tcp_rtt_us.? > 0);
        try t.expect(m.client_retransmits != null);
        try t.expectEqual(65536, m.queue_one_buffers.rcvbuf);
        try t.expectEqual(32768, m.queue_one_buffers.sndbuf);
        try t.expectEqual(s.queues.len * (65536 + 32768), m.session_socket_limit_bytes);
        for (s.queues) |*q| try t.expectEqual(m.queue_one_buffers, try net.Buffers.read(q.conn.fd));
    }
    try t.expectEqual(3, target.queues_used.load(.acquire));
    target.queues_used.store(0, .release);
    target.slow_ms.store(0, .release);
    _ = try benchmark(cfg, s, .{ .queues = 3, .qd = 1 }, 4096);
    try t.expectEqual(7, target.queues_used.load(.acquire));
}
