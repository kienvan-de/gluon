# Development

Building, testing, and the internals of Gluon.

---

## Build & test

```sh
zig build test        # unit + integration tests (no dlopen)
zig build test-ext    # dynamic-plugin tests: builds .so/.dylib, loads via dlopen (macOS + Linux verified)
zig build test-tsan   # the host->post concurrency tests under ThreadSanitizer (opt-in)
zig build run-hello   # run the hello-greeter example against real stdin/stdout
zig build ext-plugins # build the example plugin shared libraries
```

Add `-Doptimize=ReleaseSafe` for the safe-optimized run. Every error path is
OOM-safe, verified with `std.testing.checkAllAllocationFailures`.

> **Note:** `test-ext` is a separate step (not part of `test`) because it
> compiles shared libraries and runs them as a standalone executable — dlopen
> inside the Zig 0.17 test-runner IPC loop deadlocks on macOS, so the
> integration test runs as a plain `main()` instead of test blocks.

---

## Why Zig

The paper's reference framework (Cordis) is written in a managed environment.
Zig suits a low-level, zero-GC implementation of the Context Paradigm:

- **Zero-overhead abstractions:** `comptime` resolves coeffect requirements and
  generates dependency tables at compile time — no runtime dictionary lookups.
- **Explicit memory management:** the allocator model matches effect-context
  lifetimes exactly, enabling precise allocation tracking and deterministic
  rollback with no garbage collector.
- **Infallible revert paths:** error unions (`!T`) plus `defer`/`errdefer` give
  a natural syntax for the inverse half of every revertible effect.

Three decisions underpin the whole implementation (see `plan/building-blocks.md`):

| # | Constraint | Resolution |
|---|---|---|
| C1 | Zig has no closures | An inverse is a `{state, call, deinit}` triple; the accumulator (`φ`) is an intrusive LIFO stack, not a composed function |
| C2 | Stable Zig had no async | The lifecycle is an explicit state machine driven by a scheduler seam (`.blocking` default, `.evented` over `std.Io`) |
| C3 | `Map(Key, anytype)` is illegal | The store is type-erased: `*anyopaque` + a comptime `TypeId` checked on `get` |

---

## Key concepts

### The unified Context

All components interact with the system through a `Context`, which carries:

- **The environment (coeffects):** upward dependencies and configuration a
  component reads.
- **The side effects (effects):** downward changes and registrations a
  component makes.

### Revertible effects

An effect is a `(do, undo)` pair. When a component binds a port, allocates a
buffer, or spawns a thread, it registers a revertible action. On unload Gluon
runs the registered inverses in LIFO order (`Theorem 16`), returning the
context to its prior state (`Theorem 7`).

### Reactive coeffects

Components declare their requirements as structured keys. If a dependency
becomes unavailable or a config value changes, the runtime deactivates affected
components, propagates the change, and reactivates them when conditions are met
again (`Algorithm 3`, `Algorithm 5`).

---

## A complete component

`apply` returns an effect iterator; each `next` performs one forward effect and
returns its inverse. Gluon tracks the inverse on the fiber's accumulator and
runs it on unload.

```zig
const std = @import("std");
const gluon = @import("gluon");

const Context = gluon.Context;
const Key = gluon.Key;

const db_key = Key.of(u32, "db.port");

fn dbApply(ctx: *Context, _: ?*anyopaque) anyerror!Context.Iterator {
    const Iter = struct {
        fn make(a: std.mem.Allocator) !Context.Iterator {
            const self = try a.create(@This());
            self.* = .{};
            return .{ .state = self, .next_fn = next, .deinit_fn = deinit };
        }
        fn next(_: *anyopaque, a: std.mem.Allocator, c: *Context) anyerror!gluon.effect_iter.Step(Context) {
            try c.store.set(u32, db_key, 5432); // forward effect: provision
            const kb = try a.create(Key);
            kb.* = db_key;
            const Inv = struct { // the inverse Gluon holds and runs on unload
                fn call(s: *anyopaque, cc: *Context) void {
                    cc.store.restrict(@as(*Key, @ptrCast(@alignCast(s))).*) catch {};
                }
                fn dfn(s: *anyopaque, aa: std.mem.Allocator) void {
                    aa.destroy(@as(*Key, @ptrCast(@alignCast(s))));
                }
            };
            return .{ .inverse = .{ .state = kb, .call = Inv.call, .deinit = Inv.dfn }, .done = true };
        }
        fn deinit(s: *anyopaque, a: std.mem.Allocator) void {
            a.destroy(@as(*@This(), @ptrCast(@alignCast(s))));
        }
    };
    return Iter.make(ctx.allocator);
}

const db_component = gluon.Component{
    .inject = &.{},
    .provide = &.{db_key},
    .apply = dbApply,
};
```

### Orchestrating

```zig
var orch = try gluon.Orchestrator.init(gpa.allocator());
defer orch.deinit();

const db_id = try orch.load(db_component, gluon.component.root);
std.debug.assert(orch.isProvided(db_key));

try orch.unloadFiber(db_id); // dependents deactivate first, then this reverts
std.debug.assert(!orch.isProvided(db_key));
```

### Declarative loading & HMR

The `Loader` reconciles a declarative config against the running system,
emitting the minimal set of load/unload/reload steps. The quiescent state always
equals a from-scratch load of the final config (`Theorem 80`, confluence).

```zig
var loader = try gluon.Loader.init(allocator);
defer loader.deinit();

try loader.reconcile(&.{ .{ .name = "db", .component = db_component } });
// Re-reconciling the same config is a no-op (reload only on material change).
// Changing a component's code or config value triggers an HMR fiber swap.
// Removing an entry retires and removes it.
```

---

## Architecture

```
                 ┌────────────────────────────────┐
                 │          Gluon Runtime          │
                 └──────┬──────────────────┬───────┘
                        ▼                  ▼
             ┌──────────────────┐  ┌──────────────────┐
             │  Spatial Engine  │  │  Temporal Engine  │
             │   (Coeffects)    │  │     (Effects)     │
             └──────────┬───────┘  └────────┬──────────┘
                        ▼                   ▼
             ┌──────────────────┐  ┌──────────────────┐
             │ Dependency DAG / │  │   LIFO Rollback   │
             │  Reconciliation  │  │     Registry      │
             └──────────────────┘  └──────────────────┘
```

- **Temporal engine:** tracks effect lifespans. As components act through the
  context, Gluon builds an implicit graph of revert actions.
- **Spatial engine:** a DAG of the dependency/config topology. When a coeffect
  changes, it computes the minimal set of components to deactivate/reactivate.

### Source layout

```
src/
├── gluon.zig              public API re-exports
├── effect/               accumulator (φ), effect iterator, execute (Alg 1)
├── coeffect/             store (Σ), spec, interception, key registry
├── context/              the unified Context, TypeId, typed keys
├── component/            Component, Fiber, lifecycle (Alg 3/5), registry
├── event/                EventBus (listeners as revertible effects)
├── loader/               declarative reconcile + HMR + schema config
├── scheduler/            scheduler seam (.blocking / .evented over std.Io)
├── ext/                  dynamic plugins (C ABI, dlopen)
│   ├── gluon_abi.zig       shared ABI types (Zig; no Gluon internals)
│   ├── host.zig            GluonHostApi bridge (C fn ptrs → Context), PostSink, emitJson
│   └── loader.zig          ExtLoader: dlopen wrapper, vtable → Component
└── testing/              invariant checker + randomized schedule property test

include/
└── gluon_abi.h           C header for non-Zig plugin authors

examples/
├── readme_quickstart.zig, hello_greeter.zig
├── pattern_a_service.zig, pattern_b_eventbus.zig
└── ext/                  the same dynamic plugin in Zig, C, and Rust
```

---

## Dynamic plugins (the `ext` subsystem)

A plugin is a shared library exporting one symbol:

```c
const GluonExtVTable* gluon_plugin_vtable(void);
```

The vtable has three functions:

- `meta()` → declares the plugin's `inject`/`provide` keys
- `activate(host)` → the plugin subscribes to events / provides services
- `deactivate(handle)` → the plugin cleans up

Gluon passes a `GluonHostApi` to `activate` that bridges into the runtime:

| Host API call | Routes to | Pattern |
|---|---|---|
| `subscribe` / `unsubscribe` / `emit` | EventBus (JSON `[]const u8` payload) | pub/sub |
| `provide_opaque` / `withdraw_opaque` | coeffect store (`ExtService` wrapper) | shared service |
| `post` | the host's `PostSink` (any thread) | cross-thread publish |

The plugin never imports any Gluon source — only the ABI contract:

- **Zig plugins:** `@import("gluon_abi")` → `src/ext/gluon_abi.zig`
- **C/C++/Rust/Go plugins:** `#include "gluon_abi.h"` → `include/gluon_abi.h`

Once loaded, a plugin is an ordinary Gluon `Component` — it gets dependency
gating, LIFO rollback, Theorem 70 ordering, and hot-swap exactly like a native
Zig component. `ExtLoader.open(path)` does the `dlopen`, reads the vtable, and
returns the Component.

### Threading and `post`

**The rule: Gluon belongs to one thread.** `EventBus`, the coeffect store and
the accumulator have no locks, and `emit` runs listeners inline on the caller's
thread. Pick one thread — the host's *Gluon thread* — that owns the
`Orchestrator`, loads and unloads plugins, and runs every plugin callback
(`activate`, `deactivate`, event handlers). All Gluon APIs are called from that
thread only. Any other thread that wants to publish an event uses **`post`**.

| Who / where | May call | Must not call |
|---|---|---|
| Gluon thread (host + plugin callbacks) | everything: `emit`, `subscribe`, `provide_opaque`, `get_opaque`, `ctx.*`, `emitJson`, `post` | — |
| Any other thread (UI, file watcher, worker, plugin-created thread) | **`post` only** (a plugin: `host->post`; the host: the sink's `post`) | `emit`, `subscribe`, `unsubscribe`, `provide_opaque`, `withdraw_opaque`, `get_opaque`, `ctx.*`, `store.*`, `emitJson` — undefined behaviour |

`post(event, json)` never touches Gluon. It copies the strings to a host-owned
queue and returns. The host's Gluon thread later pops them and calls
`gluon.emitJson`, exactly as if `emit` had been called there. Listeners cannot
tell the two apart, and they always run on the Gluon thread — so a plugin's
handlers and its `deactivate` never race.

```
any thread ── post(event, json) ──▶ PostSink (host: lock, copy, enqueue, wake)
                                         │ drained by the host
Gluon thread ───────────────────▶ emitJson(root_ctx, event, json) ──▶ listeners
```

Gluon owns no queue and no thread: the queue is the host's
(`examples/ext/post_mailbox.zig` is a complete, tested one to copy from).

#### Host setup

```zig
// Once, on the Gluon thread, before loading plugins:
var mailbox = try Mailbox.init(allocator, io, 1024);   // the host's queue
var sink = mailbox.sink();                             // gluon.PostSink { ctx, post }
_ = try orch.load(bus_provider_component, gluon.component.root);
_ = try orch.loadWithConfig(gluon.post_sink_component, gluon.component.root, &sink);
// ... load plugins ...

// The Gluon thread's loop: block, pop, release the lock, emitJson.
_ = try mailbox.run(orch.root_ctx);                    // returns after mailbox.close()
```

The sink is provisioned like the bus — as a coeffect — and read once when a
plugin is activated. `sink.ctx` must stay valid until every plugin that can post
has been unloaded.

#### Example: the UI thread changes a value

Say the UI runs on the main thread and Gluon on its own thread. The UI never
writes Gluon state; it sends a message, and a listener on the Gluon thread
applies it:

```zig
// UI thread — returns immediately, never blocks on Gluon:
fn onThemeChanged(sink: gluon.PostSink, theme: []const u8) void {
    var buf: [128]u8 = undefined;
    const json = std.fmt.bufPrintSentinel(&buf, "{{\"theme\":\"{s}\"}}", .{theme}, 0) catch return;
    if (sink.post(sink.ctx, "settings.changed", json.ptr) != 0) {
        // refused (queue full / shutting down) — coalesce or retry next tick
    }
}
// Gluon thread — an extension subscribed to "settings.changed" in activate();
// its handler runs on the Gluon thread and updates its state / the store.
```

- **Write by message, not by access.** Carry the new value in the payload. Do not
  call `ctx.set` / `store.set` from the UI thread.
- **Reading back.** The UI cannot read the store either. Have the Gluon thread
  publish a snapshot the UI can read safely (an atomic, or a mutex-protected
  copy), or send the result to the UI.
- **Gluon → UI.** Gluon does not provide this direction. A listener on the Gluon
  thread hands the result to the UI with the toolkit's own mechanism
  (`dispatch_async(main_queue)`, a Qt queued signal, `PostMessage`, …).
- **High-rate input** (sliders, typing): the UI must not block on a full queue.
  Keep only the latest value per key and post that, rather than every step.

#### Example: a plugin with its own thread

```c
// activate(): spawn the worker. Worker calls ONLY post():
int rc = host->post(host->ctx, "file.changed", "{\"path\":\"a.txt\"}");
if (rc == GLUON_POST_REJECTED) { /* back-pressure: count it or retry */ }

// deactivate(): stop AND join the worker before returning.
```

See `examples/ext/ext_poster.zig` (a worker thread that retries on `REJECTED`)
and `examples/ext/ext_collector.c` (a plain C listener on the Gluon thread).

#### Return codes

| Code | Value | Meaning |
|---|---|---|
| `GLUON_POST_OK` | 0 | accepted; the host will deliver it |
| `GLUON_POST_NO_SINK` | 1 | no sink for this plugin (see below); event dropped |
| `GLUON_POST_REJECTED` | 2 | the sink refused it (full, too large, shutting down); dropped |
| `GLUON_POST_INVALID` | 3 | NULL `event` or `json`; dropped |

Anything but OK means the event was **dropped**: count it, retry, or coalesce.

#### Rules for plugin authors

1. **Declare the sink.** A plugin that uses `post` must list
   `"gluon.dyn.post_sink"` in `inject`. Gluon then activates it only once a sink
   exists and deactivates it before the sink goes away, so it can never post
   into a dead sink. Without the declaration `post` returns `NO_SINK`, even if
   the host provided a sink.
2. **Off the Gluon thread, call only `post`.** Anything else is undefined
   behaviour.
3. **Stop and join your threads before `deactivate` returns.** Afterwards `host`
   is freed; a late `post` is a use-after-free.
4. **Don't wait for delivery.** `post` is fire-and-forget: no listener result, and
   the handler may run long after `post` returns (or never, if refused).
5. `event` and `json` are copied before `post` returns; free or reuse them
   immediately.
6. `post` is an appended field of `GluonHostApi`: a plugin that calls it on a host
   built without `post` support reads past the end of the struct.

#### Rules for hosts (the `PostSink`)

1. `post` must be **thread-safe**, **copy** `event` and `json` before returning,
   not block on Gluon, and never call into Gluon (no `emit`, no `post`).
2. Return `0` to accept and non-zero to refuse (full, too large, shutting down).
   **Never drop silently** — `host->post` reports a refusal as `REJECTED`.
3. Keep per-thread FIFO order and **deliver on one Gluon thread**.
4. **Pop under the lock, release it, then call `emitJson`.** A listener may call
   `post` again; holding the queue lock across delivery deadlocks.
5. `emitJson` can fail (for example the bus is not provided). The event is then
   gone; surface the error rather than ignoring it.
6. Keep `sink.ctx` alive until every plugin that can post is unloaded. Provide the
   sink with `post_sink_component`; plugins that `inject` it are deactivated
   first.
7. Optionally hold events posted during startup until all plugins are active so
   late listeners still receive them — Gluon itself retains nothing, and an emit
   with no listener is simply lost.
8. Never call `emitJson`/`emit` or any other Gluon API concurrently with the Gluon
   thread's own work (loading, unloading, other emits). With the `.evented`
   scheduler, activations may run on `std.Io` workers; the sink itself is
   unaffected (thread-safe by definition), but "the Gluon thread" for delivery
   stays the host's choice and must still be a single one.

#### Common mistakes

| Mistake | Result | Do instead |
|---|---|---|
| Calling `host->emit` from a worker / UI thread | data race on the bus and store; handlers run on the wrong thread | `post` |
| `ctx.set(...)` from the UI thread to "update a value" | data race on the store | post an event; apply it in a listener |
| Holding the queue lock while calling `emitJson` | deadlock when a listener posts | pop, unlock, then emit |
| Forgetting to join a plugin thread in `deactivate` | use-after-free in `post` | stop + join first |
| Not listing `gluon.dyn.post_sink` in `inject` | `NO_SINK` | declare it |
| Ignoring `REJECTED` | silent event loss | count, retry, or coalesce |
| Waiting on a listener's result after `post` | deadlock or nothing | post a request event and handle the reply event |

Native Zig components need no `post`: they run on the Gluon thread and call
`ctx.emit` directly; a native host drains its own queue with `emitJson`. Tests:
`examples/ext/post_mailbox.zig` (concurrency, re-entrancy, back-pressure — also
under `zig build test-tsan`) and `zig build test-ext` (real `.so` plugins with a
worker thread).

---

## Theorem coverage (executable)

The paper's metatheory is encoded as tests:

| Theorem / definition | Property asserted |
|---|---|
| Thm 7 | `recover` returns the context to its initial state |
| Thm 16 | inverses run in LIFO order |
| Def 53 / Thm 70 | a provider never withdraws while an installed dependent resolves it |
| Cor 69 | a deactivated provider leaves the store clean |
| Def 52 | retiring a parent cascades to instantiated children (transitive) |
| Thm 80 | reconcile endpoint equals a from-scratch load (confluence) |
| Def 46 / Thm 47 | commutativity witness enforced at load |
| §4.4 Failure | a failed activation installs nothing and withholds re-entry |
| §5.2.2 HMR | a code/config change swaps the fiber, preserving entry identity |

---

## References

```bibtex
@article{shi2026spatiotemporal,
  title={A Programming Paradigm for Spatiotemporal Composability},
  author={Shi, Yifan and Zhang, Wei and Cui, Tianyi},
  journal={arXiv preprint arXiv:2608.25512},
  year={2026}
}
```
