//! Dynamic poster plugin — a plugin that owns a WORKER THREAD and publishes
//! events from it with `host->post`.
//!
//!   inject  = ["gluon.dyn.bus", "gluon.dyn.post_sink"]
//!   provide = ["poster.stats"]   (opaque: counters the host test reads)
//!
//! `activate` spawns a worker that posts `post_total` events named
//! "poster.tick" with payload `{"seq":N}`. If the host refuses one (queue full,
//! GLUON_POST_REJECTED) the worker retries it, so nothing is lost; that is the
//! back-pressure contract a plugin is expected to implement.
//!
//! The plugin follows the two rules of `host->post`:
//!   1. only `post` is called from the worker thread (never emit/subscribe);
//!   2. the worker is stopped AND JOINED before `deactivate` returns, because
//!      afterwards `host` is freed.
//!
//! Build via `zig build ext-plugins` (see build.zig).

const std = @import("std");
const abi = @import("gluon_abi");

const post_total: u32 = 5000;

/// Mirrored by the host test (extern, fixed layout). Written by the worker,
/// read by the test through `get_opaque`.
pub const Stats = extern struct {
    /// How many events the worker will post in total.
    total: u32 = post_total,
    posted: std.atomic.Value(u32) = .init(0),
    /// Number of times the host refused a post (back-pressure retries).
    refused: std.atomic.Value(u32) = .init(0),
    /// 1 once the worker thread has exited.
    finished: std.atomic.Value(u32) = .init(0),
};

var stats: Stats = .{};

const inject_list = [_:null]?[*:0]const u8{ "gluon.dyn.bus", "gluon.dyn.post_sink", null };
const provide_list = [_:null]?[*:0]const u8{ "poster.stats", null };

const META = abi.GluonExtMeta{
    .name = "zig_ext_poster",
    .inject = &inject_list,
    .provide = &provide_list,
};

const Handle = struct {
    host: *const abi.GluonHostApi,
    stop: std.atomic.Value(bool) = .init(false),
    thread: std.Thread,
};

fn worker(h: *Handle) void {
    var buf: [48]u8 = undefined;
    var seq: u32 = 0;
    while (seq < post_total) {
        const json = std.fmt.bufPrintSentinel(&buf, "{{\"seq\":{d}}}", .{seq}, 0) catch break;
        while (true) {
            if (h.stop.load(.acquire)) {
                stats.finished.store(1, .release);
                return;
            }
            const rc = h.host.post(h.host.ctx, "poster.tick", json.ptr);
            if (rc == abi.GLUON_POST_OK) break;
            if (rc != abi.GLUON_POST_REJECTED) { // NO_SINK / INVALID: not retryable
                stats.finished.store(1, .release);
                return;
            }
            _ = stats.refused.fetchAdd(1, .monotonic);
            std.Thread.yield() catch {};
        }
        _ = stats.posted.fetchAdd(1, .release);
        seq += 1;
    }
    stats.finished.store(1, .release);
}

fn vtMeta() callconv(.c) *const abi.GluonExtMeta {
    return &META;
}

fn vtActivate(host: *const abi.GluonHostApi) callconv(.c) ?*abi.GluonExtHandle {
    stats = .{};
    const h = std.heap.c_allocator.create(Handle) catch return null;
    h.* = .{ .host = host, .thread = undefined };
    if (host.provide_opaque(host.ctx, "poster.stats", &stats, null) != 0) {
        std.heap.c_allocator.destroy(h);
        return null;
    }
    h.thread = std.Thread.spawn(.{}, worker, .{h}) catch {
        host.withdraw_opaque(host.ctx, "poster.stats");
        std.heap.c_allocator.destroy(h);
        return null;
    };
    return @ptrCast(h);
}

fn vtDeactivate(raw: *abi.GluonExtHandle) callconv(.c) void {
    const h: *Handle = @ptrCast(@alignCast(raw));
    // Rule 2: stop and join BEFORE returning — `host` dies right after.
    h.stop.store(true, .release);
    h.thread.join();
    std.heap.c_allocator.destroy(h);
}

const VTABLE = abi.GluonExtVTable{
    .meta = vtMeta,
    .activate = vtActivate,
    .deactivate = vtDeactivate,
};

export fn gluon_plugin_vtable() callconv(.c) *const abi.GluonExtVTable {
    return &VTABLE;
}
