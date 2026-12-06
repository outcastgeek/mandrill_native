//! Scoped reactive state, sources, and integration bridges.
//!
//! A source provides a snapshot Effect and a stream of later changes. Atoms,
//! committed transactional state, persisted state, and RPC-backed queries can
//! share that consumer-facing contract while using different capabilities in
//! `R`. Invalidation tells consumers to resnapshot; it is not proof of a
//! durable write. A source must establish its own initial snapshot/subscription
//! boundary, and a lagging subscriber must resnapshot rather than infer history
//! from missed notifications.
//! Use [`ReactiveStateSource::read`] for a one-shot snapshot and
//! [`ReactiveStateSource::changes`] for scoped observation. The read and stream
//! retain their own error types. `live_coffee_basket` shows this split.

/// Observable initial, pending, success, and failure states.
mod async_result;
/// Typed reactive atom descriptions and dependencies.
mod atom;
/// Cache-backed atom refresh and invalidation.
mod atom_cache;
/// Acknowledged persistence of reactive values.
mod atom_persistence;
/// Context-carrying tracked programs around the existing Atom evaluator.
mod atom_program;
/// Observable mutable references for reactive graphs.
mod atom_ref;
/// Scoped atom evaluation, dependency tracking, and disposal.
mod atom_registry;
/// RPC query and mutation atoms with typed failures.
mod atom_rpc;
/// Versioned encoded export and import of registry state.
mod hydration;
/// Coalesced invalidation keys and query reruns.
mod invalidation;
/// Stable shared controls with explicit, fallible regional allocation.
mod owner;
/// Regional invalidation publication and revision tracking.
mod prepared_invalidation;
/// Typed reactive query descriptions and refresh behavior.
mod query;
/// Effect and stream sources for reactive values.
mod source;

pub use async_result::{AsyncResult, AsyncResultPhase};
pub use atom::{Atom, AtomError, AtomMemory};
pub use atom_cache::{AtomCache, AtomCacheError};
pub use atom_persistence::{
    PersistedAtom, PersistedAtomError, PersistedAtomLoad, PersistedAtomSave,
};
pub use atom_ref::{AtomDependencyError, AtomReadContext, AtomRef, AtomRefError, AtomRefMemory};
pub use atom_registry::{
    AtomDependencies, AtomDependencyIter, AtomId, AtomKind, AtomRegistry, AtomRegistryError,
    AtomRegistryMemory, AtomRegistryMemoryCapacity, PreparedAtomEvaluation, PreparedAtomOwner,
    PreparedAtomRegistry, PreparedAtomRegistryCapacity, PreparedAtomRegistryError,
};
pub use atom_rpc::{
    RpcMiddlewareMutationAtom, RpcMiddlewareMutationError, RpcMiddlewareMutationMemory,
    RpcMiddlewareQueryAtom, RpcMiddlewareQueryRequest, RpcMutationAtom, RpcMutationError,
    RpcMutationMemory, RpcQueryAtom, RpcQueryMemory,
};
pub use hydration::{
    HydrationConflictPolicy, HydrationError, HydrationImportOutcome, HydrationRecordResult,
    HydrationSchema, HydrationSet, PreparedHydrationBytes, PreparedHydrationCodec,
    PreparedHydrationError, PreparedHydrationImportPage, PreparedHydrationInputPage,
    PreparedHydrationPage, PreparedHydrationRecord, PreparedHydrationRecordResult,
    PreparedHydrationSchema, PreparedHydrationSet, PreparedHydrationSetCapacity,
};
pub use invalidation::{
    InvalidationBatch, InvalidationError, InvalidationKey, InvalidationKeys, InvalidationMemory,
    InvalidationMemoryCapacity, InvalidationRegistry, InvalidationSubscription,
};
pub use prepared_invalidation::{
    PreparedInvalidationBatch, PreparedInvalidationCapacity, PreparedInvalidationError,
    PreparedInvalidationRegistry,
};
pub use query::{
    ReactiveQuery, ReactiveQueryError, ReactiveQueryMemory, ReactiveQueryMemoryCapacity,
};
pub use source::{EffectStreamSource, ReactiveStateSource};

pub use atom_program::AtomProgram;
#[doc(hidden)]
pub use atom_program::{AtomBindable, AtomProgramContext};
