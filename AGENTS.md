# AGENTS.md

Guidance for coding agents working on **Gluon** — a Zig implementation of the
paper *A Programming Paradigm for Spatiotemporal Composability*
([arXiv:2608.25512](https://arxiv.org/abs/2608.25512)): a runtime for
components that can be loaded, unloaded and hot-swapped with no stray side
effects. Human-facing docs: `README.md` (overview, install) and
`DEVELOPMENT.md` (build, architecture, dynamic plugins, threading).

## Toolchain

- **Zig 0.17.x** (`minimum_zig_version = "0.17.0"` in `build.zig.zon`; developed on 0.17.1).
  The std API moves between releases. Before using a std function, **check it
  exists in the installed std** (`zig env` → `std_dir`). Known 0.17 facts:
  no `std.Thread.Mutex` (use `std.Io.Mutex`/`Condition` with a `std.Io.Threaded`),
  no `allocator.dupeZ` (use `dupeSentinel`), no `fmt.bufPrintZ` (use
  `bufPrintSentinel`), reflection is `std.meta.fieldNames` rather than
  `@typeInfo(T).@"struct".fields`.
- No dependencies. C plugins need a C99 compiler (Zig's bundled one is used).

## Commands

```sh
zig build test        # all unit + inline integration tests (no dlopen) — run before every commit
zig build test-ext    # builds the example .so/.dylib plugins and loads them via real dlopen
zig build test-tsan   # post() concurrency tests under ThreadSanitizer (opt-in)
zig build ext-plugins # build the example plugin shared libraries only
zig build run-hello   # run the hello-greeter example
```

- `test-ext` is a **standalone executable**, not a Zig test (dlopen inside the
  Zig 0.17 test-runner IPC loop deadlocks on macOS). It prints `FAIL:` lines and
  exits non-zero on failure.
- A change to `src/ext/**`, `include/gluon_abi.h` or `examples/ext/**` needs
  **both** `zig build test` and `zig build test-ext`. Anything touching threads
  also needs `zig build test-tsan`.
- **Never `rm -rf .zig-cache/o`** (partial deletion corrupts the cache). If the
  cache looks broken, remove all of `.zig-cache`.
- `.zig-cache/` and `zig-out/` are git-ignored; don't commit them.

## Repository layout

```
src/gluon.zig       public API: re-exports only (add new public names here)
src/effect/         accumulator (φ), effect functions/iterators, execute (Alg 1)
src/coeffect/       store (Σ), spec, interception, commutativity key registry
src/context/        unified Context, TypeId, typed keys
src/component/      Component, Fiber, registry, lifecycle (Alg 3/5)
src/event/          EventBus (listeners are revertible effects)
src/loader/         declarative reconcile, HMR, schema config
src/scheduler/      scheduler seam: .blocking (default) / .evented (std.Io)
src/ext/            dynamic plugins over a C ABI (gluon_abi.zig, host.zig, loader.zig)
src/testing/        invariant checker + randomized schedule property test
include/gluon_abi.h C header for non-Zig plugin authors (mirror of gluon_abi.zig)
examples/           runnable examples; examples/ext/ = plugins in Zig, C, Rust + host test
```

## Core principles (don't violate these)

1. **The paper is the source of truth.** Features must be faithful to the
   paper's calculus *even if Cordis (the TypeScript reference) has them*: a
   feature that the paper's definitions do not support is excluded (for example
   optional dependencies, which Def 21/22 rule out). When unsure whether something fits, say so rather
   than inventing semantics. Comments cite paper items (`Def 8`, `Thm 70`,
   `§3.4.2`); keep citations accurate and add them for new core behaviour.
2. **Every effect has an inverse; unload runs inverses in LIFO order.** New
   side effects must register a revertible action (`ctx.dispose.track`,
   `ctx.on`, `ctx.set`, …). An effect without an inverse is a leak.
3. **The core is single-threaded by contract.** `EventBus`, `Store`,
   `Registry`, `Accumulator` and the lifecycle have no locks, and the proofs
   assume a sequential schedule. Do **not** add locks to them. The only
   thread-safe entry is `host->post` (see "Threading" below).
4. **Gluon is glue.** It owns no threads, queues or event retention. Anything
   like that belongs to the host.
5. **Explicit ownership, no hidden allocation.** Zig has no closures: an
   inverse is a `{state, call, deinit}` triple, the store is type-erased
   (`*anyopaque` + comptime `TypeId`). Pass allocators explicitly.

## Code conventions

- **Tests are inline** in the module they test (`test "..." { }`), not in
  separate `_test.zig` files. New modules must be referenced from the `test {}`
  block in `src/gluon.zig` or their tests won't run.
- **OOM-safety is a requirement.** Allocating code paths are verified with
  `std.testing.checkAllAllocationFailures`; use `errdefer` for every partial
  allocation and free what you made on failure. (This has found real leaks.)
  Use `std.testing.allocator` so leaks fail the test.
- Test names state behaviour (`"cSubscribe: listener removed, later emits don't fire"`).
  Tests that prove a bug fix carry the finding id (`"C1: …"`, `"H3: …"`).
- Review findings are referenced in comments by id (C1, H3, M9, …), and shorthand
  like `plan C3` / `roadmap #6` points at internal design notes that are not in
  this repository. Keep those references when editing nearby code.
- Doc comments (`///`, `//!`) explain *why* and cite the invariant, not what the
  next line does. Follow the surrounding style; don't reformat unrelated code.
- Prefer small, additive diffs. Don't refactor or "modernise" code outside the
  task.

## Dynamic plugins and the C ABI (`src/ext`, `include/gluon_abi.h`)

- `include/gluon_abi.h` and `src/ext/gluon_abi.zig` **mirror each other** —
  change both in the same commit, plus the Rust mirror in
  `examples/ext/ext_printer.rs` if the host-API struct changes.
- **ABI stability:** new fields go **only at the end** of `GluonHostApi` /
  `GluonExtVTable`; existing offsets never change. A unit test in `host.zig`
  asserts the v1 prefix layout — keep it passing, and extend the check when
  appending a field. `GLUON_ABI_VERSION` is currently 1 and has not been bumped
  for additive fields.
- A plugin only sees `GluonHostApi` function pointers; it never imports Gluon
  internals. `gluon_abi.zig` must stay free of Gluon-internal imports so it
  compiles into a plugin `.so`.
- `HostBridge` is per-fiber, heap-allocated, freed after `deactivate`.
- Example plugins in `examples/ext/` double as compatibility fixtures. Plugins
  built without newer fields (e.g. `ext_printer.*`, `ext_greeter.*`) must keep
  loading unchanged.

## Threading and `post`

Full guide: `DEVELOPMENT.md` → *Threading and `post`*. Essentials:

- One host-owned **Gluon thread** owns the `Orchestrator` and runs every plugin
  callback. Off that thread the **only** allowed host call is `host->post`
  (host side: `PostSink.post`). `emit`, `subscribe`, `ctx.*`, `store.*`,
  `emitJson` from another thread are undefined behaviour.
- `cPost` reads **only** the bridge's immutable `post_sink` field — never
  `bridge.ctx`, the store, the bus, or an allocator. Keep it that way.
- The sink is provided as a coeffect (`ext_post_sink_key`, via
  `post_sink_component`) and handed to a plugin **only if it declares the key
  in `inject`** — that is what guarantees the sink outlives the plugin.
- Host delivery: **pop under the lock, release it, then `emitJson`.** Holding
  the lock across delivery deadlocks when a listener posts.
- `examples/ext/post_mailbox.zig` is the reference host queue and the home of
  the concurrency/re-entrancy tests.

## Commits and documentation

- Conventional-commit style, as in history: `feat(ext): …`, `fix(ext): …`,
  `docs: …`, `test: …`, `chore: release vX.Y.Z`. Scope = the module area.
- Keep `README.md` (user-facing), `DEVELOPMENT.md` (internals) and the header
  comments in step with behaviour changes; ABI changes must update
  `DEVELOPMENT.md`'s plugin section.
- **Don't commit, tag, push or bump the version unless explicitly asked.**
  Releases are `build.zig.zon` version bumps tagged `vX.Y.Z`; the README install
  snippet records the tag's package hash.

## Plans

Design notes and plans are internal and **not in this repository**: `plan/` is
git-ignored, so anything you write there stays local. Don't reference `plan/`
files from code, `README.md` or `DEVELOPMENT.md`, and never `git add -f` them.
For a non-trivial feature, write a short plan locally and get it reviewed
before implementing.

## Before you finish a change

1. `zig build test` passes (and `test-ext` / `test-tsan` where relevant).
2. New or changed behaviour has an inline test, including the error/OOM path.
3. No stray files (`/tmp` scratch, `.zig-cache`), no commented-out code, no
   test-only hacks in `src/`.
4. Docs and the C header/Zig mirror are updated together.
5. In your summary, state what you ran and what you did **not** verify.
