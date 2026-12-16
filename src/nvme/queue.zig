//! A controller and its I/O queues form one failure domain. The pool holds
//! this session alive until every caller has collected all of its tickets.
const std = @import("std");
const net = @import("net.zig");
const tcp = @import("transport.zig");
const wire = @import("wire.zig");
const ctrl = @import("controller.zig");
const Atomic = std.atomic.Value;

pub const Failure = error{ PathLost, Io, OutOfRange, ReadOnly };

pub const Ticket = struct {
    req: tcp.Request,
    deadline: u64,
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

    fn submit(q: *Queue, t: *Ticket) void {
        q.lock.lock();
        while (q.count == q.slots.len and !q.session.lost()) q.changed.wait(&q.lock);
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
        t.deadline = net.until(q.conn.timeout_ms);
        q.changed.wake();
        q.lock.unlock();

        // Never hold the slot lock during socket I/O. R2T shares this send lock.
        q.tx.lock();
        defer q.tx.unlock();
        const s = net.Stream{ .fd = q.conn.fd, .deadline = t.deadline };
        t.req.send(s, q.conn.cpda, @intCast(id)) catch q.session.fail();
    }

    fn finish(q: *Queue, id: usize, failure: ?Failure) void {
        const t = q.slots[id].?;
        t.failure = failure;
        t.done = true;
        q.slots[id] = null;
        q.count -= 1;
    }

    fn receiver(q: *Queue) void {
        q.dispatch() catch |err| {
            q.tx.lock();
            wire.terminate(q.conn.stream(), .h2c_term, err);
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

    fn dispatch(q: *Queue) !void {
        while (true) {
            q.lock.lock();
            while (q.count == 0 and !q.session.lost()) q.changed.wait(&q.lock);
            if (q.session.lost()) {
                q.lock.unlock();
                return;
            }
            var deadline: u64 = std.math.maxInt(u64);
            for (q.slots) |slot| if (slot) |t| {
                deadline = @min(deadline, t.deadline);
            };
            q.lock.unlock();
            if (net.now() >= deadline) return error.Timeout;
            const s = net.Stream{ .fd = q.conn.fd, .deadline = deadline };
            const h = try wire.Header.receive(s);
            const id = h.cid();
            q.lock.lock();
            const t = if (id < q.slots.len) q.slots[id] else null;
            q.lock.unlock();
            const ticket = t orelse return error.Sequence;
            const completion = try ticket.req.advance(q.conn, s, &h, &q.tx) orelse continue;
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
            q.finish(id, failure);
            q.changed.wake();
            q.lock.unlock();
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
    connected: usize = 0,
    monitor: ?std.Thread = null,
    broken: Atomic(bool) = .init(false),
    refs: Atomic(usize) = .init(1),
    next: Atomic(usize) = .init(0),

    /// Bring up every queue before starting the receivers. Reserve one SQ
    /// entry so a full window cannot wrap the head onto the tail.
    pub fn open(a: std.mem.Allocator, path: tcp.Path, opt: tcp.Options) !*Session {
        const session = try a.create(Session);
        errdefer a.destroy(session);
        {
            const admin = try ctrl.Controller.open(path, opt);
            errdefer admin.close();
            const info = try admin.info();
            const ns = try admin.namespace(opt.nsid);
            if (info.ana) try admin.checkAna(ns.group);
            const limit = try admin.transferLimit(info.mdts, ns.lba_bytes, opt.max_bytes);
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
        for (session.queues, 1..) |*q, qid| {
            const slots = try a.alloc(?*Ticket, session.depth);
            errdefer a.free(slots);
            @memset(slots, null);
            const conn = try tcp.Connection.open(path, opt, @intCast(qid), session.depth, session.admin.conn.cntlid);
            q.* = .{ .session = session, .conn = conn, .slots = slots };
            session.connected += 1;
        }
        for (session.queues) |*q| q.thread = try std.Thread.spawn(.{}, Queue.receiver, .{q});
        session.monitor = try std.Thread.spawn(.{}, watch, .{session});
        return session;
    }

    /// Check if this session still accepts submissions.
    pub fn lost(self: *Session) bool {
        return self.broken.load(.acquire);
    }

    fn watch(self: *Session) void {
        defer self.fail();
        const never = std.math.maxInt(u64);
        const interval = @as(u64, self.kato_ms) * std.time.ns_per_ms / 2;
        var keep: u64 = if (interval == 0) never else net.now() + interval;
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

    fn fail(self: *Session) void {
        if (self.broken.swap(true, .acq_rel)) return;
        self.admin.conn.stream().shutdown();
        for (self.queues[0..self.connected]) |*q| {
            q.conn.stream().shutdown();
            q.lock.lock();
            q.changed.wake();
            q.lock.unlock();
        }
    }

    fn stop(self: *Session) void {
        self.fail();
        if (self.monitor) |thread| thread.join();
        for (self.queues[0..self.connected]) |*q| if (q.thread) |thread| thread.join();
        for (self.queues[0..self.connected]) |*q| q.deinit(self.allocator);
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
        const size = dst.len + src.len;
        const opcode: u8 = if (size == 0) 0 else if (src.len != 0) 1 else 2;
        t.* = .{
            .req = tcp.Request.init(opcode, self.ns.nsid, dst, src, src.len > 0 and src.len <= self.info.inline_bytes),
            .queue = &self.queues[i],
            .range = range,
            .deadline = undefined,
        };
        if (size != 0) {
            const cmd = t.req.header.command();
            wire.put(u64, cmd, 40, off / self.ns.lba_bytes);
            wire.put(u16, cmd, 48, @intCast(size / self.ns.lba_bytes - 1));
        }
        t.queue.submit(t);
    }
};
