//! Example host loop for `host->post`: a bounded mailbox (the sink) plus the
//! drain that runs on the host's Gluon thread.
//!
//!   any thread ── host->post ──▶ Mailbox.post (lock, copy, enqueue, wake)
//!                                    │
//!   Gluon thread ◀── Mailbox.deliver ┘  pop under lock, UNLOCK, gluon.emitJson
//!
//! Gluon owns no queue and no thread: this file is the HOST'S half of the
//! contract (see `gluon.PostSink`). A real host replaces the queue policy
//! (e.g. Quorum drops the oldest and counts); the rules it must keep are the
//! ones demonstrated here:
//!
//!   1. `post` is thread-safe and copies both strings before returning.
//!   2. `post` never calls into Gluon.
//!   3. A full queue is REFUSED (non-zero), never silently dropped.
//!   4. Delivery pops under the lock and emits AFTER releasing it, so a
//!      listener that calls `post` again cannot deadlock.
//!   5. Per-thread FIFO order is preserved (one FIFO queue, one drainer).

const std = @import("std");
const gluon = @import("gluon");

const Context = gluon.Context;
const EventBus = gluon.EventBus;
const PostSink = gluon.PostSink;
const HostBridge = gluon.ext.host.HostBridge;

/// One queued event. Owns both strings (NUL-terminated copies).
pub const Event = struct {
    event: [:0]u8,
    json: [:0]u8,

    pub fn deinit(self: Event, a: std.mem.Allocator) void {
        a.free(self.event);
        a.free(self.json);
    }
};

pub const PopError = error{
    /// Nothing arrived before the timeout.
    Timeout,
    /// The mailbox is closed and fully drained: the drain loop should stop.
    Closed,
    /// The waiting task was canceled (`std.Io` cancelation).
    Canceled,
};

pub const Mailbox = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    /// Fixed-capacity ring, preallocated: enqueueing never allocates under the
    /// lock, and a full ring is the (bounded) back-pressure signal.
    queue: std.Deque(Event),
    closed: bool = false,
    /// Refused posts (queue full or closed). Guarded by `mutex`.
    rejected: usize = 0,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, capacity: usize) !Mailbox {
        return .{
            .allocator = allocator,
            .io = io,
            .queue = try .initCapacity(allocator, capacity),
        };
    }

    pub fn deinit(self: *Mailbox) void {
        while (self.queue.popFront()) |e| e.deinit(self.allocator);
        self.queue.deinit(self.allocator);
    }

    /// The sink to hand to `gluon.post_sink_component` (`self` must outlive it).
    pub fn sink(self: *Mailbox) PostSink {
        return .{ .ctx = self, .post = postFn };
    }

    /// Thread-safe. Copies, enqueues, wakes the drainer. 0 = accepted,
    /// 1 = refused (full, closed, or out of memory) — never a silent drop.
    fn postFn(raw: ?*anyopaque, event: [*:0]const u8, json: [*:0]const u8) callconv(.c) c_int {
        const self: *Mailbox = @ptrCast(@alignCast(raw.?));
        // Copy OUTSIDE the lock: keeps the critical section short.
        const ev = self.allocator.dupeSentinel(u8, std.mem.span(event), 0) catch return self.refuse();
        const js = self.allocator.dupeSentinel(u8, std.mem.span(json), 0) catch {
            self.allocator.free(ev);
            return self.refuse();
        };
        self.mutex.lockUncancelable(self.io);
        const accepted = !self.closed and blk: {
            self.queue.pushBackBounded(.{ .event = ev, .json = js }) catch break :blk false;
            break :blk true;
        };
        if (accepted) {
            self.cond.signal(self.io);
        } else {
            self.rejected += 1;
        }
        self.mutex.unlock(self.io);
        if (accepted) return 0;
        self.allocator.free(ev);
        self.allocator.free(js);
        return 1;
    }

    fn refuse(self: *Mailbox) c_int {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.rejected += 1;
        return 1;
    }

    /// Non-blocking: take the oldest event, or null. The lock is released on
    /// return, so the caller can run listeners without holding it.
    pub fn tryPop(self: *Mailbox) ?Event {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.queue.popFront();
    }

    /// Blocking: wait up to `timeout` for the oldest event. Returns
    /// `error.Closed` once the mailbox is closed AND empty.
    pub fn pop(self: *Mailbox, timeout: std.Io.Timeout) PopError!Event {
        const deadline = timeout.toDeadline(self.io);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (true) {
            if (self.queue.popFront()) |e| return e;
            if (self.closed) return error.Closed;
            try self.cond.waitTimeout(self.io, &self.mutex, deadline);
        }
    }

    /// Stop accepting events and wake the drainer (it finishes what is queued).
    pub fn close(self: *Mailbox) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.closed = true;
        self.cond.broadcast(self.io);
    }

    pub fn rejectedCount(self: *Mailbox) usize {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.rejected;
    }

    /// Deliver ONE event on the calling (Gluon) thread, waiting up to `timeout`
    /// for it. The queue lock is NOT held while listeners run (rule 4).
    ///
    /// If `emitJson` fails (e.g. the bus is not provided) the popped event is
    /// dropped and the error is returned, so the caller learns of it.
    pub fn deliverWait(self: *Mailbox, ctx: *Context, timeout: std.Io.Timeout) anyerror!void {
        const e = try self.pop(timeout);
        defer e.deinit(self.allocator);
        _ = try gluon.emitJson(ctx, e.event, e.json);
    }

    /// Deliver everything queued right now (non-blocking); returns the count.
    pub fn deliverAll(self: *Mailbox, ctx: *Context) !usize {
        var n: usize = 0;
        while (self.tryPop()) |e| {
            defer e.deinit(self.allocator);
            _ = try gluon.emitJson(ctx, e.event, e.json);
            n += 1;
        }
        return n;
    }

    /// Blocking drain loop for a dedicated Gluon thread: runs until `close()`
    /// and the queue is empty. Returns the number delivered.
    pub fn run(self: *Mailbox, ctx: *Context) !usize {
        var n: usize = 0;
        while (true) {
            self.deliverWait(ctx, .none) catch |err| switch (err) {
                error.Closed => return n,
                else => return err,
            };
            n += 1;
        }
    }
};

// ─────────────────────────────── Tests ───────────────────────────

const testing = std.testing;
const host_mod = gluon.ext.host;

/// Fixture: threaded Io, bus in a root context, a mailbox, and a bridge whose
/// `post` is the real C-ABI `cPost` (so tests go through `host->post`).
const Fixture = struct {
    threaded: std.Io.Threaded,
    bus: EventBus,
    ctx: *Context,
    mb: Mailbox,
    bridge: HostBridge,

    fn init(f: *Fixture, capacity: usize) !void {
        f.threaded = .init(testing.allocator, .{});
        errdefer f.threaded.deinit();
        f.bus = EventBus.init(testing.allocator);
        errdefer f.bus.deinit();
        f.ctx = try Context.init(testing.allocator);
        errdefer f.ctx.deinit();
        try f.ctx.set(*EventBus, host_mod.ext_bus_key, &f.bus);
        f.mb = try Mailbox.init(testing.allocator, f.threaded.io(), capacity);
        errdefer f.mb.deinit();
        f.bridge = .{ .ctx = f.ctx, .allocator = testing.allocator, .post_sink = f.mb.sink() };
    }

    fn deinit(f: *Fixture) void {
        f.ctx.dispose.recover(f.ctx);
        f.mb.deinit();
        f.ctx.deinit();
        f.bus.deinit();
        f.threaded.deinit();
    }

    fn api(f: *Fixture) gluon.GluonHostApi {
        return f.bridge.hostApi();
    }
};

test "mailbox: post then deliver reaches a native subscriber, FIFO" {
    var f: Fixture = undefined;
    try f.init(8);
    defer f.deinit();

    const Rec = struct {
        var seen: [4][16]u8 = undefined;
        var lens: [4]usize = undefined;
        var n: usize = 0;
        fn call(_: *anyopaque, payload: *const anyopaque) void {
            const m: *const []const u8 = @ptrCast(@alignCast(payload));
            @memcpy(seen[n][0..m.len], m.*);
            lens[n] = m.len;
            n += 1;
        }
    };
    Rec.n = 0;
    var dummy: u8 = 0;
    _ = try f.ctx.on([]const u8, host_mod.ext_bus_key, "ev", .{ .state = &dummy, .call = Rec.call });

    const api = f.api();
    try testing.expectEqual(gluon.ext.gluon_abi.GLUON_POST_OK, api.post(api.ctx, "ev", "one"));
    try testing.expectEqual(gluon.ext.gluon_abi.GLUON_POST_OK, api.post(api.ctx, "ev", "two"));
    try testing.expectEqual(@as(usize, 0), Rec.n); // post alone delivers nothing

    try testing.expectEqual(@as(usize, 2), try f.mb.deliverAll(f.ctx));
    try testing.expectEqualStrings("one", Rec.seen[0][0..Rec.lens[0]]);
    try testing.expectEqualStrings("two", Rec.seen[1][0..Rec.lens[1]]);
}

test "mailbox: full queue is REJECTED and counted, never silently dropped" {
    var f: Fixture = undefined;
    try f.init(2);
    defer f.deinit();
    const api = f.api();
    const abi = gluon.ext.gluon_abi;

    try testing.expectEqual(abi.GLUON_POST_OK, api.post(api.ctx, "e", "1"));
    try testing.expectEqual(abi.GLUON_POST_OK, api.post(api.ctx, "e", "2"));
    try testing.expectEqual(abi.GLUON_POST_REJECTED, api.post(api.ctx, "e", "3"));
    try testing.expectEqual(@as(usize, 1), f.mb.rejectedCount());

    // Draining frees space; posting works again.
    try testing.expectEqual(@as(usize, 2), try f.mb.deliverAll(f.ctx));
    try testing.expectEqual(abi.GLUON_POST_OK, api.post(api.ctx, "e", "4"));
}

test "mailbox: re-entrancy — a listener that posts does not deadlock; delivered after" {
    var f: Fixture = undefined;
    try f.init(8);
    defer f.deinit();

    const S = struct {
        var api: gluon.GluonHostApi = undefined;
        var log: [8][8]u8 = undefined;
        var n: usize = 0;
        var in_handler: bool = false;
        var overlapped: bool = false;
        fn push(tag: []const u8) void {
            @memcpy(log[n][0..tag.len], tag);
            log[n][tag.len] = 0;
            n += 1;
        }
        fn first(_: *anyopaque, _: *const anyopaque) void {
            in_handler = true;
            push("f+");
            // Posts from INSIDE a listener, on the drain thread.
            _ = api.post(api.ctx, "second", "{}");
            push("f-");
            in_handler = false;
        }
        fn second(_: *anyopaque, _: *const anyopaque) void {
            if (in_handler) overlapped = true;
            push("s");
        }
    };
    S.n = 0;
    S.in_handler = false;
    S.overlapped = false;
    S.api = f.api();
    var dummy: u8 = 0;
    _ = try f.ctx.on([]const u8, host_mod.ext_bus_key, "first", .{ .state = &dummy, .call = S.first });
    _ = try f.ctx.on([]const u8, host_mod.ext_bus_key, "second", .{ .state = &dummy, .call = S.second });

    _ = S.api.post(S.api.ctx, "first", "{}");
    try testing.expectEqual(@as(usize, 2), try f.mb.deliverAll(f.ctx));

    try testing.expect(!S.overlapped); // second ran after first finished
    try testing.expectEqual(@as(usize, 3), S.n);
    try testing.expectEqualStrings("f+", std.mem.sliceTo(&S.log[0], 0));
    try testing.expectEqualStrings("f-", std.mem.sliceTo(&S.log[1], 0));
    try testing.expectEqualStrings("s", std.mem.sliceTo(&S.log[2], 0));
}

test "mailbox: N threads x M posts, one drain thread — exactly once, per-thread order" {
    const n_threads = 4;
    const per_thread = 500;
    var f: Fixture = undefined;
    try f.init(n_threads * per_thread); // big enough: no refusals in this test
    defer f.deinit();

    const Rec = struct {
        var next_seq: [n_threads]usize = @splat(0);
        var total: usize = 0;
        var bad_order: usize = 0;
        var wrong_thread: usize = 0;
        var drain_tid: std.Thread.Id = undefined;
        fn call(_: *anyopaque, payload: *const anyopaque) void {
            const m: *const []const u8 = @ptrCast(@alignCast(payload));
            if (std.Thread.getCurrentId() != drain_tid) wrong_thread += 1;
            const colon = std.mem.indexOfScalar(u8, m.*, ':').?;
            const t = std.fmt.parseInt(usize, m.*[0..colon], 10) catch unreachable;
            const i = std.fmt.parseInt(usize, m.*[colon + 1 ..], 10) catch unreachable;
            if (i != next_seq[t]) bad_order += 1; // per-thread FIFO violated
            next_seq[t] = i + 1;
            total += 1;
        }
    };
    var dummy: u8 = 0;
    _ = try f.ctx.on([]const u8, host_mod.ext_bus_key, "load", .{ .state = &dummy, .call = Rec.call });

    const Drain = struct {
        fn run(mb: *Mailbox, ctx: *Context, out: *usize) void {
            Rec.drain_tid = std.Thread.getCurrentId();
            out.* = mb.run(ctx) catch 0;
        }
    };
    const Poster = struct {
        fn run(api: gluon.GluonHostApi, t: usize, refused: *std.atomic.Value(usize)) void {
            var buf: [32]u8 = undefined;
            for (0..per_thread) |i| {
                const s = std.fmt.bufPrintSentinel(&buf, "{d}:{d}", .{ t, i }, 0) catch unreachable;
                if (api.post(api.ctx, "load", s.ptr) != gluon.ext.gluon_abi.GLUON_POST_OK)
                    _ = refused.fetchAdd(1, .monotonic);
            }
        }
    };

    var delivered: usize = 0;
    var refused = std.atomic.Value(usize).init(0);
    const drain = try std.Thread.spawn(.{}, Drain.run, .{ &f.mb, f.ctx, &delivered });
    var posters: [n_threads]std.Thread = undefined;
    for (&posters, 0..) |*p, t| p.* = try std.Thread.spawn(.{}, Poster.run, .{ f.api(), t, &refused });
    for (posters) |p| p.join();
    f.mb.close(); // drainer finishes what is queued, then exits
    drain.join();

    try testing.expectEqual(@as(usize, 0), refused.load(.monotonic));
    try testing.expectEqual(@as(usize, n_threads * per_thread), delivered);
    try testing.expectEqual(@as(usize, n_threads * per_thread), Rec.total); // exactly once
    try testing.expectEqual(@as(usize, 0), Rec.bad_order); // per-thread FIFO
    try testing.expectEqual(@as(usize, 0), Rec.wrong_thread); // all on the drain thread
    for (Rec.next_seq) |s| try testing.expectEqual(@as(usize, per_thread), s);
}
