//! Gluon — a Zig implementation of spatiotemporal composability.
//! See plan/building-blocks.md for the paper-to-module map.
//!
//! Implements the core library of the Cordis meta-framework (arXiv:2608.25512):
//! revertible effects, reactive coeffects, the unified context paradigm, the
//! component lifecycle calculus, and a declarative loader with HMR.

pub const accumulator = @import("effect/accumulator.zig");
pub const Accumulator = accumulator.Accumulator;
pub const Inverse = accumulator.Inverse;

pub const effect_fn = @import("effect/effect_fn.zig");
pub const Effect = effect_fn.Effect;

pub const effect_iter = @import("effect/effect_iter.zig");
pub const Iterator = effect_iter.Iterator;
pub const Guard = effect_iter.Guard;
pub const execute = effect_iter.execute;

pub const type_id = @import("context/type_id.zig");
pub const TypeId = type_id.TypeId;
pub const typeId = type_id.typeId;

pub const store = @import("coeffect/store.zig");
pub const Store = store.Store;
pub const Key = store.Key;

pub const event_bus = @import("event/bus.zig");
pub const EventBus = event_bus.EventBus;
pub const Handler = event_bus.Handler;
pub const Subscription = event_bus.Subscription;
pub const busWitness = event_bus.busWitness;

pub const typed_key = @import("context/typed_key.zig");
pub const TypedKey = typed_key.TypedKey;

pub const context = @import("context/context.zig");
pub const Context = context.Context;

pub const spec = @import("coeffect/spec.zig");
pub const Spec = spec.Spec;
pub const Classification = spec.Classification;

pub const interception = @import("coeffect/interception.zig");
pub const InterceptTable = interception.InterceptTable;
pub const ProviderTable = interception.ProviderTable;
pub const Provider = interception.Provider;
pub const Resolved = interception.Resolved;
pub const Merge = interception.Merge;

pub const loader = @import("loader/loader.zig");
pub const Loader = loader.Loader;
pub const ConfigEntry = loader.ConfigEntry;

pub const schema = @import("loader/schema.zig");
pub const Schema = schema.Schema;
pub const Constraint = schema.Constraint;
pub const Config = schema.Config;
pub const ValidationError = schema.ValidationError;

pub const key_registry = @import("coeffect/key_registry.zig");
pub const Coeffect = key_registry.Coeffect;
pub const CommutativityWitness = key_registry.CommutativityWitness;
pub const CommutativityKind = key_registry.CommutativityKind;

pub const component = @import("component/component.zig");
pub const Component = component.Component;
pub const Fiber = component.Fiber;
pub const FiberId = component.FiberId;
pub const Phase = component.Phase;
pub const View = component.View;

pub const registry = @import("component/registry.zig");
pub const Registry = registry.Registry;

pub const scheduler = @import("scheduler/scheduler.zig");
pub const Scheduler = scheduler.Scheduler;
pub const Blocking = scheduler.Blocking;
pub const CancelToken = scheduler.CancelToken;

pub const evented = @import("scheduler/evented.zig");
pub const Evented = evented.Evented;

pub const lifecycle = @import("component/lifecycle.zig");
pub const Orchestrator = lifecycle.Orchestrator;

// Dynamic plugin support (C ABI, dlopen/dlclose).
pub const ext = struct {
    pub const gluon_abi = @import("ext/gluon_abi.zig");
    pub const host = @import("ext/host.zig");
    pub const loader = @import("ext/loader.zig");
};
pub const GluonExtMeta = ext.gluon_abi.GluonExtMeta;
pub const GluonExtHandle = ext.gluon_abi.GluonExtHandle;
pub const GluonExtVTable = ext.gluon_abi.GluonExtVTable;
pub const GluonHostApi = ext.gluon_abi.GluonHostApi;
pub const GluonSubToken = ext.gluon_abi.GluonSubToken;
pub const GluonHandlerFn = ext.gluon_abi.GluonHandlerFn;
pub const GluonFreeFn = ext.gluon_abi.GluonFreeFn;
pub const ExtService = ext.gluon_abi.ExtService;
pub const extServiceKey = ext.host.extServiceKey;
pub const ExtLoader = ext.loader.ExtLoader;
pub const ext_bus_key = ext.host.ext_bus_key;
pub const PostSink = ext.host.PostSink;
pub const ext_post_sink_key = ext.host.ext_post_sink_key;
pub const post_sink_component = ext.host.post_sink_component;
pub const emitJson = ext.host.emitJson;

// Test-only helpers (not part of the public API): the well-formedness
// invariant checker and the randomized scheduler property test.
const invariants = @import("testing/invariants.zig");
const randomized = @import("testing/randomized.zig");

test {
    // Pull in referenced modules' tests.
    _ = accumulator;
    _ = effect_fn;
    _ = effect_iter;
    _ = type_id;
    _ = store;
    _ = typed_key;
    _ = event_bus;
    _ = context;
    _ = spec;
    _ = component;
    _ = registry;
    _ = scheduler;
    _ = evented;
    _ = lifecycle;
    _ = interception;
    _ = loader;
    _ = schema;
    _ = key_registry;
    _ = invariants;
    _ = randomized;
    _ = ext.gluon_abi;
    _ = ext.host;
    _ = ext.loader;
}
