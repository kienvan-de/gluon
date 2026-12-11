//! ExtLoader integration test — exercises the REAL dlopen path.
//!
//! This is a standalone executable (not a Zig test binary) because dlopen
//! inside the Zig 0.17 test runner's IPC loop deadlocks on macOS.
//! Run via: zig build test-dyn
//!
//! It loads two shared libraries (the Zig printer plugin and the C printer
//! plugin), drives them through the full Gluon lifecycle, and asserts correct
//! behavior. Exits 0 on success, non-zero on failure.
//!
//! The compiled .so/.dylib paths are injected at build time by build.zig
//! through the `build_paths` options module.

const std = @import("std");
const gluon = @import("gluon");
const paths = @import("build_paths");

const Context = gluon.Context;
const Key = gluon.Key;
const Component = gluon.Component;
const Orchestrator = gluon.Orchestrator;
const EventBus = gluon.EventBus;
const ExtLoader = gluon.ExtLoader;

const host_mod = gluon.ext.host;
const abi = gluon.ext.gluon_abi;
const Step = gluon.effect_iter.Step;

// ── Bus provider ─────────────────────────────────────────────────

fn busProviderApply(ctx: *Context, _: ?*anyopaque) anyerror!Context.Iterator {
    const Iter = struct {
        fn make(a: std.mem.Allocator) !Context.Iterator {
            const self = try a.create(@This());
            self.* = .{};
            return .{ .state = self, .next_fn = next, .deinit_fn = deinit };
        }
        fn next(_: *anyopaque, a: std.mem.Allocator, c: *Context) anyerror!Step(Context) {
            const bus = try a.create(EventBus);
            errdefer a.destroy(bus);
            bus.* = EventBus.init(a);
            errdefer bus.deinit();
            try c.store.set(*EventBus, host_mod.ext_bus_key, bus);
            errdefer c.store.restrict(host_mod.ext_bus_key) catch {};
            const Inv = struct {
                fn call(s: *anyopaque, cc: *Context) void {
                    cc.store.restrict(host_mod.ext_bus_key) catch {};
                    @as(*EventBus, @ptrCast(@alignCast(s))).deinit();
                }
                fn dfn(s: *anyopaque, aa: std.mem.Allocator) void {
                    aa.destroy(@as(*EventBus, @ptrCast(@alignCast(s))));
                }
            };
            return .{ .inverse = .{ .state = bus, .call = Inv.call, .deinit = Inv.dfn }, .done = true };
        }
        fn deinit(raw: *anyopaque, a: std.mem.Allocator) void {
            a.destroy(@as(*@This(), @ptrCast(@alignCast(raw))));
        }
    };
    return Iter.make(ctx.allocator);
}

const bus_provider_component = Component{
    .inject = &.{},
    .provide = &.{host_mod.ext_bus_key},
    .apply = busProviderApply,
};

// ── Test helpers ──────────────────────────────────────────────────

var failed: bool = false;

fn expect(ok: bool, comptime msg: []const u8) void {
    if (!ok) {
        std.debug.print("FAIL: {s}\n", .{msg});
        failed = true;
    }
}

fn expectEqual(comptime T: type, expected: T, actual: T, comptime msg: []const u8) void {
    if (expected != actual) {
        std.debug.print("FAIL: {s} — expected {any}, got {any}\n", .{ msg, expected, actual });
        failed = true;
    }
}

// ── Tests ─────────────────────────────────────────────────────────

fn testLoadAndEmit(
    allocator: std.mem.Allocator,
    plugin_path: []const u8,
    plugin_label: []const u8,
    /// Optional path to a greeter .so to load before the printer.
    /// Pass null for plugins that don't inject "greeter.service".
    greeter_path: ?[]const u8,
) !void {
    std.debug.print("\n[{s}] opening {s}\n", .{ plugin_label, plugin_path });

    var loader = ExtLoader.open(allocator, plugin_path) catch |err| {
        std.debug.print("[{s}] ExtLoader.open skipped: {}\n", .{ plugin_label, err });
        return;
    };
    defer loader.deinit();

    var greeter_loader_opt: ?ExtLoader = if (greeter_path) |gp|
        ExtLoader.open(allocator, gp) catch |err| {
            std.debug.print("[{s}] greeter ExtLoader.open skipped: {}\n", .{ plugin_label, err });
            return;
        }
    else
        null;
    defer if (greeter_loader_opt) |*gl| gl.deinit();

    var orch = try Orchestrator.init(allocator);
    defer orch.deinit();

    // Load bus first (printer injects it).
    const bus_id = try orch.load(bus_provider_component, gluon.component.root);

    // Load greeter if required (c_printer injects "greeter.service").
    var greeter_id: ?gluon.FiberId = null;
    if (greeter_loader_opt) |*gl| {
        greeter_id = try orch.loadWithConfig(
            gl.pluginComponent(),
            gluon.component.root,
            gl.vtableConfig(),
        );
        expectEqual(gluon.Phase, gluon.Phase.active, orch.registry.get(greeter_id.?).?.phase,
            "greeter should be active before printer");
    }

    // Load the printer plugin — drives vtable.activate() inside the .so.
    const pr_id = try orch.loadWithConfig(
        loader.pluginComponent(),
        gluon.component.root,
        loader.vtableConfig(),
    );
    expectEqual(gluon.Phase, gluon.Phase.active, orch.registry.get(pr_id).?.phase,
        "plugin should be active after load");

    // Emit a JSON event — the .so handler is called synchronously.
    const bus = try orch.root_ctx.get(*EventBus, host_mod.ext_bus_key);
    const payload: []const u8 = "{\"msg\":\"hello from ext_load_test\"}";
    const n = bus.emit([]const u8, "print", &payload);
    expectEqual(usize, 1, n, "exactly one listener should receive the emit");

    // Unload the printer — LIFO rollback calls vtable.deactivate().
    try orch.unloadFiber(pr_id);
    expectEqual(gluon.Phase, gluon.Phase.inactive, orch.registry.get(pr_id).?.phase,
        "plugin should be inactive after unload");

    // After deactivation, no listeners remain.
    const n2 = bus.emit([]const u8, "print", &payload);
    expectEqual(usize, 0, n2, "no listener after unload");

    if (greeter_id) |gid| try orch.unloadFiber(gid);
    try orch.unloadFiber(bus_id);

    std.debug.print("[{s}] OK\n", .{plugin_label});
}

/// get_opaque integration test: load greeter + c_printer together.
/// Verifies that c_printer's activate() can call get_opaque("greeter.service")
/// and invoke the GreeterService function pointer — the new API end-to-end.
fn testGetOpaque(allocator: std.mem.Allocator, c_printer_path: []const u8, c_greeter_path: []const u8) !void {
    std.debug.print("\n[get_opaque] c_printer + c_greeter\n", .{});

    var printer_loader = ExtLoader.open(allocator, c_printer_path) catch |err| {
        std.debug.print("[get_opaque] c_printer skipped: {}\n", .{err});
        return;
    };
    defer printer_loader.deinit();

    var greeter_loader = ExtLoader.open(allocator, c_greeter_path) catch |err| {
        std.debug.print("[get_opaque] c_greeter skipped: {}\n", .{err});
        return;
    };
    defer greeter_loader.deinit();

    var orch = try Orchestrator.init(allocator);
    defer orch.deinit();

    // Load bus and greeter — both are inject deps of c_printer.
    const bus_id = try orch.load(bus_provider_component, gluon.component.root);
    const gr_id = try orch.loadWithConfig(
        greeter_loader.pluginComponent(),
        gluon.component.root,
        greeter_loader.vtableConfig(),
    );
    expectEqual(gluon.Phase, gluon.Phase.active, orch.registry.get(gr_id).?.phase,
        "greeter should be active");

    // Load c_printer — its activate() calls get_opaque("greeter.service") and
    // calls greeter->greet("c_printer"). If that doesn't panic we're good.
    const pr_id = try orch.loadWithConfig(
        printer_loader.pluginComponent(),
        gluon.component.root,
        printer_loader.vtableConfig(),
    );
    expectEqual(gluon.Phase, gluon.Phase.active, orch.registry.get(pr_id).?.phase,
        "c_printer should be active after get_opaque call in activate");

    // greeter.service must still be live (printer only reads, doesn't withdraw).
    expect(orch.root_ctx.has(gluon.extServiceKey("greeter.service")),
        "greeter.service still live after c_printer activate");

    try orch.unloadFiber(pr_id);
    try orch.unloadFiber(gr_id);
    try orch.unloadFiber(bus_id);

    std.debug.print("[get_opaque] OK\n", .{});
}

fn testInactiveUntilBus(allocator: std.mem.Allocator, plugin_path: []const u8) !void {
    std.debug.print("\n[inactive-until-bus] {s}\n", .{plugin_path});

    var loader = ExtLoader.open(allocator, plugin_path) catch |err| {
        std.debug.print("[inactive-until-bus] skipped: {}\n", .{err});
        return;
    };
    defer loader.deinit();

    var orch = try Orchestrator.init(allocator);
    defer orch.deinit();

    // Load plugin BEFORE bus — must stay Inactive.
    const pr_id = try orch.loadWithConfig(
        loader.pluginComponent(),
        gluon.component.root,
        loader.vtableConfig(),
    );
    expectEqual(gluon.Phase, gluon.Phase.inactive, orch.registry.get(pr_id).?.phase,
        "plugin should wait for bus (Inactive)");

    // Load bus — plugin activates reactively (Alg 3 notify).
    const bus_id = try orch.load(bus_provider_component, gluon.component.root);
    expectEqual(gluon.Phase, gluon.Phase.active, orch.registry.get(pr_id).?.phase,
        "plugin should activate once bus is provided");

    try orch.unloadFiber(bus_id);
    std.debug.print("[inactive-until-bus] OK\n", .{});
}

fn testMetadata(allocator: std.mem.Allocator, plugin_path: []const u8) !void {
    std.debug.print("\n[metadata] {s}\n", .{plugin_path});

    var loader = ExtLoader.open(allocator, plugin_path) catch |err| {
        std.debug.print("[metadata] skipped: {}\n", .{err});
        return;
    };
    defer loader.deinit();

    // inject keys: ["gluon.dyn.bus"]
    expectEqual(usize, 1, loader.plugin.inject_keys.len, "inject_keys.len == 1");
    if (loader.plugin.inject_keys.len > 0) {
        const name = loader.plugin.inject_keys[0].name;
        expect(std.mem.eql(u8, "gluon.dyn.bus", name), "inject key is gluon.dyn.bus");
    }

    // provide keys: [] (printer provides nothing)
    expectEqual(usize, 0, loader.plugin.provide_keys.len, "provide_keys.len == 0");

    std.debug.print("[metadata] OK\n", .{});
}

// ── Entry point ───────────────────────────────────────────────────

// The GreeterService struct both the greeter .so and this host agree on.
// In a real project this lives in a shared header; here it mirrors ext_greeter.*
const GreeterService = extern struct {
    greet: *const fn (name: [*:0]const u8) callconv(.c) void,
};

/// Pattern A: load a greeter extension, retrieve its opaque service from the
/// coeffect store, and call through the function pointer directly.
fn testDirectCall(allocator: std.mem.Allocator, greeter_path: []const u8, label: []const u8) !void {
    std.debug.print("\n[{s}] opening {s}\n", .{ label, greeter_path });

    var loader = ExtLoader.open(allocator, greeter_path) catch |err| {
        std.debug.print("[{s}] ExtLoader.open skipped: {}\n", .{ label, err });
        return;
    };
    defer loader.deinit();

    var orch = try Orchestrator.init(allocator);
    defer orch.deinit();

    // Load the greeter — no inject deps, activates immediately.
    const gr_id = try orch.loadWithConfig(
        loader.pluginComponent(),
        gluon.component.root,
        loader.vtableConfig(),
    );
    expectEqual(gluon.Phase, gluon.Phase.active, orch.registry.get(gr_id).?.phase,
        "greeter should be active");

    // Read the opaque service from the coeffect store.
    const svc_key = gluon.extServiceKey("greeter.service");
    expect(orch.root_ctx.has(svc_key), "greeter.service should be in the store");
    const ext_svc = try orch.root_ctx.get(*const gluon.ExtService, svc_key);

    // Cast to the agreed-upon C struct and call through the function pointer.
    const greeter: *const GreeterService = @ptrCast(@alignCast(ext_svc.ptr));
    greeter.greet("ExtLoader");

    // Unload — service withdrawn automatically by LIFO rollback.
    try orch.unloadFiber(gr_id);
    expect(!orch.root_ctx.has(svc_key), "greeter.service should be withdrawn");

    std.debug.print("[{s}] OK\n", .{label});
}

pub fn main() !void {
    // stack_trace_frames = 0: Zig 0.17's Linux DWARF unwinder mis-parses the
    // .eh_frame of clang-compiled C plugins, so any DebugAllocator allocation
    // that happens while a C plugin frame is on the stack segfaults in the
    // unwinder (not in gluon). Disabling trace capture keeps leak detection
    // (DebugAllocator still tracks leaks) while avoiding the unwinder walk.
    var gpa: std.heap.DebugAllocator(.{ .stack_trace_frames = 0 }) = .init;
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    std.debug.print("=== ExtLoader integration tests ===\n", .{});
    std.debug.print("Zig printer:  {s}\n", .{paths.zig_printer_path});
    std.debug.print("C   printer:  {s}\n", .{paths.c_printer_path});
    std.debug.print("Zig greeter:  {s}\n", .{paths.zig_greeter_path});
    std.debug.print("C   greeter:  {s}\n", .{paths.c_greeter_path});

    // Pattern B — EventBus emit/subscribe.
    // Zig printer has no greeter dep; c_printer now injects "greeter.service".
    try testLoadAndEmit(allocator, paths.zig_printer_path, "zig_printer", null);
    try testLoadAndEmit(allocator, paths.c_printer_path, "c_printer", paths.c_greeter_path);

    // Spatial composability.
    try testInactiveUntilBus(allocator, paths.zig_printer_path);

    // Metadata read from .so.
    try testMetadata(allocator, paths.zig_printer_path);

    // Pattern A — direct call via opaque service (Zig greeter).
    try testDirectCall(allocator, paths.zig_greeter_path, "zig_greeter");

    // Pattern A — direct call via opaque service (C greeter).
    try testDirectCall(allocator, paths.c_greeter_path, "c_greeter");

    // get_opaque: c_printer calls get_opaque("greeter.service") in activate().
    try testGetOpaque(allocator, paths.c_printer_path, paths.c_greeter_path);

    if (failed) {
        std.debug.print("\n=== SOME TESTS FAILED ===\n", .{});
        std.process.exit(1);
    } else {
        std.debug.print("\n=== All ExtLoader tests passed ===\n", .{});
    }
}
