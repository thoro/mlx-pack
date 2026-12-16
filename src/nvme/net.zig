//! POSIX transport shared by the host and the loopback target.
const std = @import("std");
const c = std.c;
const darwin = @import("builtin").os.tag.isDarwin();

pub const Error = error{ Timeout, Disconnected, BadAddress };

/// Monotonic nanoseconds, also used to time the benchmark.
pub fn now() u64 {
    var ts: c.timespec = undefined;
    if (c.clock_gettime(.MONOTONIC, &ts) != 0) unreachable;
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

/// Absolute deadline, shared across all parts of one command.
pub fn until(ms: u32) u64 {
    return now() + @as(u64, ms) * std.time.ns_per_ms;
}

/// Sleep for a short interval, resuming after interrupted system calls.
pub fn sleep(ms: u32) void {
    var t: c.timespec = .{ .sec = ms / 1000, .nsec = (ms % 1000) * std.time.ns_per_ms };
    while (c.errno(c.nanosleep(&t, &t)) == .INTR) {}
}

pub const Mutex = struct {
    raw: c.pthread_mutex_t = .{},

    /// Acquire exclusive access.
    pub fn lock(self: *Mutex) void {
        if (c.pthread_mutex_lock(&self.raw) != .SUCCESS) unreachable;
    }

    /// Relinquish ownership.
    pub fn unlock(self: *Mutex) void {
        if (c.pthread_mutex_unlock(&self.raw) != .SUCCESS) unreachable;
    }

    /// Release any platform resources after the last user has left.
    pub fn deinit(self: *Mutex) void {
        _ = c.pthread_mutex_destroy(&self.raw);
    }
};

pub const Condition = struct {
    raw: c.pthread_cond_t = .{},

    /// Drop and reacquire the mutex while waiting for a change.
    pub fn wait(self: *Condition, mutex: *Mutex) void {
        if (c.pthread_cond_wait(&self.raw, &mutex.raw) != .SUCCESS) unreachable;
    }

    /// Wake all waiters to check their predicates.
    pub fn wake(self: *Condition) void {
        _ = c.pthread_cond_broadcast(&self.raw);
    }

    /// Release any platform resources after the last waiter has left.
    pub fn deinit(self: *Condition) void {
        _ = c.pthread_cond_destroy(&self.raw);
    }
};

/// Configure a TCP socket for deadline-based I/O and avoid process-wide SIGPIPE.
pub fn configure(fd: c_int) Error!void {
    const one: c_int = 1;
    const flags = c.fcntl(fd, c.F.GETFL);
    const nonblock: c_int = @bitCast(c.O{ .NONBLOCK = true });
    if (flags == -1 or c.fcntl(fd, c.F.SETFL, flags | nonblock) == -1 or
        c.fcntl(fd, c.F.SETFD, one) == -1 or
        c.setsockopt(fd, c.IPPROTO.TCP, c.TCP.NODELAY, &one, @sizeOf(c_int)) != 0 or
        (darwin and c.setsockopt(fd, c.SOL.SOCKET, c.SO.NOSIGPIPE, &one, @sizeOf(c_int)) != 0))
        return error.Disconnected;
}

/// Connect to a numeric transport address without depending on a DNS resolver.
pub fn connect(address: []const u8, port: u16, deadline: u64) Error!Stream {
    const ip = std.Io.net.IpAddress.parse(address, port) catch return error.BadAddress;
    switch (ip) {
        .ip4 => |v| return dial(c.sockaddr.in{ .addr = @bitCast(v.bytes), .port = std.mem.nativeToBig(u16, port) }, deadline),
        .ip6 => |v| return dial(c.sockaddr.in6{ .addr = v.bytes, .port = std.mem.nativeToBig(u16, port), .scope_id = 0, .flowinfo = 0 }, deadline),
    }
}

fn dial(addr: anytype, deadline: u64) Error!Stream {
    const fd = c.socket(addr.family, c.SOCK.STREAM, 0);
    if (fd < 0) return error.Disconnected;
    const s = Stream{ .fd = fd, .deadline = deadline };
    errdefer s.close();
    try configure(fd);
    switch (c.errno(c.connect(fd, @ptrCast(&addr), @sizeOf(@TypeOf(addr))))) {
        .SUCCESS => {},
        .INPROGRESS, .INTR => {
            try s.ready(c.POLL.OUT);
            var result: c_int = undefined;
            var len: c.socklen_t = @sizeOf(c_int);
            if (c.getsockopt(fd, c.SOL.SOCKET, c.SO.ERROR, &result, &len) != 0 or result != 0)
                return error.Disconnected;
        },
        else => return error.Disconnected,
    }
    return s;
}

pub const Stream = struct {
    fd: c_int,
    deadline: u64,

    /// Interrupt concurrent socket I/O while keeping the descriptor allocated.
    pub fn shutdown(s: Stream) void {
        _ = c.shutdown(s.fd, c.SHUT.RDWR);
    }

    /// Release the socket after all users have stopped.
    pub fn close(s: Stream) void {
        _ = c.close(s.fd);
    }

    /// Wait for readiness up to this stream's absolute deadline.
    pub fn ready(s: Stream, events: i16) Error!void {
        var fds = [_]c.pollfd{.{ .fd = s.fd, .events = events, .revents = 0 }};
        while (true) {
            const remaining = s.deadline -| now();
            if (remaining == 0) return error.Timeout;
            const ms = (remaining - 1) / std.time.ns_per_ms + 1;
            const n = c.poll(&fds, 1, @intCast(@min(ms, std.math.maxInt(c_int))));
            if (n > 0) {
                if (fds[0].revents & events != 0) return;
                return error.Disconnected;
            }
            if (n == 0) return error.Timeout;
            if (c.errno(n) != .INTR) return error.Disconnected;
        }
    }

    /// Send an entire slice or fail the connection.
    pub fn send(s: Stream, bytes: []const u8) Error!void {
        var pos: usize = 0;
        while (pos < bytes.len) {
            const n = c.send(s.fd, bytes[pos..].ptr, bytes.len - pos, if (darwin) 0 else c.MSG.NOSIGNAL);
            if (n > 0) {
                pos += @intCast(n);
                continue;
            }
            switch (c.errno(n)) {
                .INTR => continue,
                .AGAIN => try s.ready(c.POLL.OUT),
                else => return error.Disconnected,
            }
        }
    }

    /// Receive the requested bytes directly into the destination.
    pub fn receive(s: Stream, bytes: []u8) Error!void {
        var pos: usize = 0;
        while (pos < bytes.len) {
            const n = c.recv(s.fd, bytes[pos..].ptr, bytes.len - pos, 0);
            if (n > 0) {
                pos += @intCast(n);
                continue;
            }
            switch (c.errno(n)) {
                .INTR => continue,
                .AGAIN => try s.ready(c.POLL.IN),
                else => return error.Disconnected,
            }
        }
    }
};
