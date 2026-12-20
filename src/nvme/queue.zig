//! A controller and its I/O queues form one failure domain. The pool holds
//! this session alive until every caller has collected all of its tickets.
const std = @import("std");
const net = @import("net.zig");
const tcp = @import("transport.zig");
const wire = @import("wire.zig");
const ctrl = @import("controller.zig");
const Atomic = std.atomic.Value;

pub const Failure = error{ PathLost, Io, OutOfRange, ReadOnly };

/// Optional command timestamps, valid after a successful wait.
pub const Timing = struct {
    credit_wait_ns: u64,
    sent: u64,
    completed: u64,
};

pub const Ticket = struct {
    req: tcp.Request,
    deadline: u64,
    send_by: u64 = std.math.maxInt(u64),
    link: std.DoublyLinkedList.Node = .{},
    timing: ?*Timing = null,
    queue: *Queue,
    range: usize,
    done: bool = false,
    failure: ?Failure = null,

    /// Wait until the receiver has stopped using this ticket and its buffers.
    pub fn wait(t: *Ticket) ?Failure {
        const q = t.queue;
        q.lock.lock();
        defer q.lock.unlock();
        while (!t.done) q.changed.wait(&q.lock);
        return t.failure;
    }
};

const Queue = struct {
    session: *Session,
    conn: tcp.Connection,
    slots: []?*Ticket,
    thread: ?std.Thread = null,
    tx: net.Mutex = .{},
    lock: net.Mutex = .{},
    changed: net.Condition = .{},
    count: usize = 0,
    next: usize = 0,
    flow: tcp.Flow,
    deadlines: std.DoublyLinkedList = .{},
    calls: net.Calls = .{},

    fn oldestDeadline(q: *Queue) u64 {
        const oldest: *Ticket = @fieldParentPtr("link", q.deadlines.first.?);
        return oldest.deadline;
    }

    fn submit(q: *Queue, t: *Ticket) void {
        q.lock.lock();
        if (t.timing) |timing| timing.credit_wait_ns = 0;
        while ((q.count == q.slots.len or q.flow.full()) and !q.session.lost()) {
            const start = if (t.timing != null) net.now() else 0;
            q.changed.wait(&q.lock);
            if (t.timing) |timing| timing.credit_wait_ns += net.now() - start;
        }
        if (q.session.lost()) {
            t.failure = error.PathLost;
            t.done = true;
            q.lock.unlock();
            return;
        }
        while (q.slots[q.next] != null) q.next = (q.next + 1) % q.slots.len;
        const id = q.next;
        q.next = (id + 1) % q.slots.len;
        q.slots[id] = t;
        q.count += 1;
        q.flow.reserve();
        // All tickets use the same timeout, assigned under the slot lock.
        // Submission order is deadline order even with many producers.
        t.deadline = net.until(q.conn.timeout_ms);
        q.deadlines.append(&t.link);
        if (q.count == 1) q.changed.wake();
        q.lock.unlock();

        // Never hold the slot lock during socket I/O. R2T shares this send lock.
        q.tx.lock();
        defer q.tx.unlock();
        const s = net.Stream{ .fd = q.conn.fd, .deadline = @min(t.deadline, t.send_by), .calls = &q.calls };
        if (t.timing) |timing| timing.sent = net.now();
        t.req.send(s, q.conn.cpda, @intCast(id)) catch q.session.fail();
    }

    fn finish(q: *Queue, id: usize, failure: ?Failure) void {
        const t = q.slots[id].?;
        if (t.timing) |timing| timing.completed = net.now();
        q.deadlines.remove(&t.link);
        t.failure = failure;
        t.done = true;
        q.slots[id] = null;
        q.count -= 1;
    }

    fn receiver(q: *Queue) void {
        var rx: wire.Incoming = .{};
        q.dispatch(&rx) catch |err| {
            q.tx.lock();
            rx.report(q.conn.stream(), .h2c_term, err);
            q.tx.unlock();
        };
        q.session.fail();
        // Only this thread can retire a published ticket. In particular,
        // shutdown elsewhere cannot release a destination still in recv().
        q.lock.lock();
        defer q.lock.unlock();
        for (q.slots, 0..) |ticket, id| if (ticket != null) {
            q.finish(id, error.PathLost);
        };
        q.changed.wake();
    }

    fn dispatch(q: *Queue, rx: *wire.Incoming) !void {
        while (true) {
            q.lock.lock();
            while (q.count == 0 and !q.session.lost()) q.changed.wait(&q.lock);
            if (q.session.lost()) {
                q.lock.unlock();
                return;
            }
            const deadline = q.oldestDeadline();
            q.lock.unlock();
            if (net.now() >= deadline) return error.Timeout;
            const s = net.Stream{ .fd = q.conn.fd, .deadline = deadline, .calls = &q.calls };
            const h = try rx.read(s, .host);
            const id = h.cid();
            q.lock.lock();
            const t = if (id < q.slots.len) q.slots[id] else null;
            q.lock.unlock();
            const ticket = t orelse return rx.invalidCid();
            // Keep the receiver's ordered command deadlines. A leased
            // write can have an earlier limit on sending host data.
            var stream = s;
            stream.deadline = @min(stream.deadline, ticket.send_by);
            const completion = try ticket.req.advance(q.conn, stream, h, &q.tx) orelse continue;
            var failure: ?Failure = null;
            _ = completion.check() catch |err| switch (err) {
                error.Inaccessible => return error.Inaccessible,
                error.OutOfRange => {
                    failure = error.OutOfRange;
                },
                error.ReadOnly => {
                    failure = error.ReadOnly;
                },
                else => {
                    failure = error.Io;
                },
            };
            q.lock.lock();
            q.flow.update(completion.sqhd) catch {
                q.lock.unlock();
                return rx.invalid(16);
            };
            q.finish(id, failure);
            const starved = q.count == 0 and q.flow.full();
            q.changed.wake();
            q.lock.unlock();
            // No pending command can supply the missing update.
            if (starved) return;
        }
    }

    fn deinit(q: *Queue, allocator: std.mem.Allocator) void {
        q.conn.stream().close();
        allocator.free(q.slots);
        q.changed.deinit();
        q.lock.deinit();
        q.tx.deinit();
    }
};

pub const Session = struct {
    allocator: std.mem.Allocator,
    admin: ctrl.Controller,
    ns: ctrl.Namespace,
    info: ctrl.Info,
    queues: []Queue,
    depth: u16,
    limit: u32,
    kato_ms: u32,
    ana_poll_ms: u32,
    connected: Atomic(usize) = .init(0),
    monitor: ?std.Thread = null,
    broken: Atomic(bool) = .init(false),
    refs: Atomic(usize) = .init(1),
    next: Atomic(usize) = .init(0),

    /// Bring up every queue before starting the receivers. Reserve one SQ
    /// entry so a full window cannot wrap the head onto the tail.
    pub fn open(a: std.mem.Allocator, path: tcp.Path, opt: tcp.Options) !*Session {
        const session = try a.create(Session);
        errdefer a.destroy(session);
        var enabled_at: u64 = undefined;
        {
            const admin = try ctrl.Controller.open(path, opt);
            errdefer admin.close();
            enabled_at = net.now();
            const info = try admin.info();
            const ns = try admin.namespace(opt.nsid);
            if (info.ana) try admin.checkAna(ns.group);
            // Linux nvmet TCP caps each SGL at 4 MiB even with MDTS zero.
            // MAXH2CDATA separately limits each PDU within a write.
            const limit = try admin.transferLimit(info.mdts, ns.lba_bytes, @min(opt.max_bytes, 4 * 1024 * 1024));
            const count = try admin.setQueues(opt.queues);
            const depth: u16 = @intCast(@min(opt.depth, admin.cap & 0xffff, if (info.maxcmd == 0) opt.depth else info.maxcmd));
            if (depth == 0) return error.InvalidOptions;
            session.* = .{
                .allocator = a,
                .admin = admin,
                .ns = ns,
                .info = info,
                .depth = depth,
                .limit = limit,
                .kato_ms = opt.kato_ms,
                .ana_poll_ms = if (info.ana) opt.ana_poll_ms else 0,
                .queues = try a.alloc(Queue, count),
            };
        }
        errdefer session.stop();
        // The controller timer is already running. Publish each initialized
        // queue to the monitor before starting the next TCP handshake.
        // Use the default stack size. glibc carves static TLS out of each
        // stack, and host processes with large TLS (GPU runtimes) make
        // pthread_create fail on small fixed stacks.
        const stack: std.Thread.SpawnConfig = .{};
        session.monitor = try std.Thread.spawn(stack, watch, .{ session, enabled_at });
        for (session.queues, 1..) |*q, qid| {
            if (session.lost()) return error.PathLost;
            const slots = try a.alloc(?*Ticket, session.depth);
            errdefer a.free(slots);
            @memset(slots, null);
            const conn = try tcp.Connection.open(path, opt, @intCast(qid), session.depth, session.admin.conn.cntlid);
            q.* = .{ .session = session, .conn = conn, .slots = slots, .flow = .{ .head = conn.initial_head, .depth = slots.len } };
            session.connected.store(qid, .release);
        }
        if (session.lost()) return error.PathLost;
        for (session.queues) |*q| q.thread = try std.Thread.spawn(stack, Queue.receiver, .{q});
        return session;
    }

    /// Check if this session still accepts submissions.
    pub fn lost(self: *Session) bool {
        return self.broken.load(.acquire);
    }

    fn watch(self: *Session, enabled_at: u64) void {
        defer self.fail();
        const never = std.math.maxInt(u64);
        const interval = @as(u64, self.kato_ms) * std.time.ns_per_ms / 2;
        var keep: u64 = if (interval == 0) never else enabled_at + interval;
        var ana: u64 = if (self.ana_poll_ms == 0) never else net.until(self.ana_poll_ms);
        while (!self.lost()) {
            var stream = self.admin.conn.stream();
            stream.deadline = @min(keep, ana);
            // An idle admin socket has no outstanding command. Readability
            // therefore means termination, EOF or an unexpected PDU.
            if (stream.ready(std.c.POLL.IN)) |_| {
                _ = wire.Header.receive(self.admin.conn.stream()) catch return;
                return;
            } else |err| if (err != error.Timeout) return;
            if (net.now() >= keep) {
                keep = net.now() + interval;
                self.admin.keepAlive() catch return;
            }
            if (net.now() >= ana) {
                ana = net.until(self.ana_poll_ms);
                self.admin.checkAna(self.ns.group) catch return;
            }
        }
    }

    /// Stop submissions and interrupt outstanding commands on every queue.
    pub fn fail(self: *Session) void {
        if (self.broken.swap(true, .acq_rel)) return;
        self.admin.conn.stream().shutdown();
        for (self.queues[0..self.connected.load(.acquire)]) |*q| {
            q.conn.stream().shutdown();
            q.lock.lock();
            q.changed.wake();
            q.lock.unlock();
        }
    }

    fn stop(self: *Session) void {
        self.fail();
        if (self.monitor) |thread| thread.join();
        const initialized = self.queues[0..self.connected.load(.acquire)];
        for (initialized) |*q| if (q.thread) |thread| thread.join();
        for (initialized) |*q| q.deinit(self.allocator);
        self.allocator.free(self.queues);
        self.admin.close();
    }

    /// Pin the current set of queues for an entire submission or batch.
    pub fn retain(self: *Session) void {
        _ = self.refs.fetchAdd(1, .monotonic);
    }

    /// The last owner closes the sockets and joins the workers.
    pub fn release(self: *Session) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        self.stop();
        self.allocator.destroy(self);
    }

    /// Queue one already aligned and bounded read, write or flush.
    pub fn issue(self: *Session, t: *Ticket, range: usize, off: u64, dst: []u8, src: []const u8) void {
        const i = self.next.fetchAdd(1, .monotonic) % self.queues.len;
        self.issueOn(i, t, range, off, dst, src, null);
    }

    /// Issue one write or flush under the caller's absolute send deadline.
    pub fn issueWrite(self: *Session, t: *Ticket, off: u64, src: []const u8, until: u64) void {
        const i = self.next.fetchAdd(1, .monotonic) % self.queues.len;
        self.submit(i, t, 0, off, &.{}, src, null, until);
    }

    /// Count I/O socket calls between workloads. Drain every ticket first.
    pub fn ioCalls(self: *Session) net.Calls {
        var total: net.Calls = .{};
        for (self.queues) |*q| {
            total.sends += q.calls.sends;
            total.receives += q.calls.receives;
        }
        return total;
    }

    /// Submit on a specific zero-based queue. Keep timing alive through wait.
    pub fn issueOn(self: *Session, i: usize, t: *Ticket, range: usize, off: u64, dst: []u8, src: []const u8, timing: ?*Timing) void {
        self.submit(i, t, range, off, dst, src, timing, std.math.maxInt(u64));
    }

    fn submit(self: *Session, i: usize, t: *Ticket, range: usize, off: u64, dst: []u8, src: []const u8, timing: ?*Timing, until: u64) void {
        const size = dst.len + src.len;
        const opcode: u8 = if (size == 0) 0 else if (src.len != 0) 1 else 2;
        t.* = .{
            .req = tcp.Request.init(opcode, self.ns.nsid, dst, src, src.len > 0 and src.len <= self.info.inline_bytes),
            .queue = &self.queues[i],
            .range = range,
            .deadline = undefined,
            .timing = timing,
            .send_by = until,
        };
        if (size != 0) {
            const cmd = t.req.header.command();
            wire.put(u64, cmd, 40, off / self.ns.lba_bytes);
            wire.put(u16, cmd, 48, @intCast(size / self.ns.lba_bytes - 1));
        }
        t.queue.submit(t);
    }
};

test "the deadline list follows submission order across reversed completions and CID reuse" {
    const t = std.testing;
    const c = std.c;
    var pair: [2]c_int = undefined;
    try t.expectEqual(0, c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &pair));
    defer _ = c.close(pair[0]);
    defer _ = c.close(pair[1]);
    // Drive the queue without a receiver so the test controls retirement.
    var session: Session = undefined;
    session.broken = .init(false);
    var slots: [3]?*Ticket = @splat(null);
    var q: Queue = .{
        .session = &session,
        .slots = &slots,
        .conn = .{ .fd = pair[0], .timeout_ms = 1000, .cntlid = 1, .max_h2c = 4096, .cpda = 0 },
        .flow = .{ .head = null, .depth = slots.len },
    };
    defer q.changed.deinit();
    defer q.lock.deinit();
    defer q.tx.deinit();
    var tickets: [4]Ticket = @splat(.{
        .queue = &q,
        .req = tcp.Request.init(0, 1, &.{}, &.{}, false),
        .range = 0,
        .deadline = undefined,
    });
    for (tickets[0..3]) |*ticket| q.submit(ticket);
    q.finish(1, null);
    q.submit(&tickets[3]);
    try t.expectEqual(&tickets[3], slots[1].?);
    try t.expectEqual(tickets[0].deadline, q.oldestDeadline());
    q.finish(0, null);
    try t.expectEqual(tickets[2].deadline, q.oldestDeadline());
    q.finish(2, null);
    try t.expectEqual(tickets[3].deadline, q.oldestDeadline());
    q.finish(1, null);
    try t.expect(q.deadlines.first == null);
}
