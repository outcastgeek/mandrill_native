//! Observable mutable references for reactive graphs.
/// One source-write transition, selected ordinary or regional resource controls.
mod mutation;

use super::atom_registry::collections::Map;
use super::owner::{SharedOwner, StaticAllocator};
use super::{Atom, AtomError, AtomId, AtomKind, AtomRegistry, AtomRegistryError};
use crate::internal::destruction::MetadataLock;
use crate::memory::{FixedVector, FramePool, MemoryError, RegionAllocator};
use crate::{
    Defect, Effect, Exit, Finalization, PubSubError, PubSubOverflow, PubSubShutdown, PublishReport,
    Semaphore, SemaphoreError, SharedValue, SubscriptionRef,
};
use crate::{
    effect, effect_map_error, effect_resource, effect_sync, effect_try_sync, effect_uninterruptible,
};
use std::collections::BTreeMap;
use std::num::NonZeroUsize;
use std::sync::Arc;

#[derive(Clone, Debug, PartialEq, Eq)]
/// A registry, publication, or admission failure for a mutable atom reference.
pub enum AtomRefError {
    /// The identity or definition registry rejected the operation. Retains the `AtomRegistryError` detail.
    Registry(/** Cause returned by the definition or identity registry. */ AtomRegistryError),
    /// Publishing the committed change failed. Retains the `PubSubError` detail.
    Publication(/** Cause returned by the source's publication channel. */ PubSubError),
    /// The source mutation committed, but dependents may not have received its
    /// invalidation. The caller must reconcile through authoritative state.
    CommittedWithoutInvalidation(
        /** Invalidation failure after the source write committed. */ AtomRegistryError,
    ),
    /// The atom belongs to a different registry.
    ForeignRegistry,
    /// The provider rejected work before accepting ownership. Retains the `SemaphoreError` detail.
    Admission(/** Refusal from the semaphore guarding source mutation. */ SemaphoreError),
    /// No further revision can be allocated without exceeding its range.
    RevisionExhausted,
    /// An owned input was already consumed.
    InputConsumed,
}

/// A failed or unavailable dependency encountered while evaluating a derived atom.
///
/// # Type parameters
/// - `E`: Domain-error type. Bound or type: `Send + 'static`.
pub enum AtomDependencyError<E: Send + 'static> {
    /// Reading the selected source failed. Retains the `AtomError<E>` detail.
    Read(/** Error encountered while observing the dependency. */ AtomError<E>),
    /// The atom belongs to a different registry.
    ForeignRegistry,
    /// The required value or capability is unavailable.
    Unavailable,
    /// The underlying operation failed. Retains the `SharedValue<AtomError<E>>` detail.
    Failed(/** Shared failure retained in the dependency's outcome. */ SharedValue<AtomError<E>>),
    /// An unexpected defect occurred. Carries `Defect`.
    Defect(/** Defect retained in the dependency's outcome. */ Defect),
    /// Execution was interrupted.
    Interrupted,
    /// The finalization operation failed. Retains the `Finalization<SharedValue<AtomError<E>>>` detail.
    FinalizationFailed(
        /** Primary and cleanup outcomes retained by the dependency. */
        Finalization<SharedValue<AtomError<E>>>,
    ),
}

/// Caller-selected controls for fresh source atoms. All descriptors must be
/// prepared before sealing; revision headers use the explicit bounded allocator.
pub struct AtomRefMemory<A: Send + Sync + 'static> {
    /// Backing for the source value and its change publication channel.
    values: crate::SubscriptionRefMemory<A>,
    /// Pool supplying the permit held through a source read or mutation.
    mutation: crate::SemaphoreMemory,
    /// Pool used to admit recipe descriptions before execution.
    recipes: FramePool<'static>,
    /// Selected allocator for revision metadata retained by the source.
    allocator: &'static RegionAllocator<'static>,
    /// Execution backing used for scoped operations and finalization.
    execution: crate::PreparedScopedExecution<AtomRefError>,
}
impl<A: Send + Sync + 'static> AtomRefMemory<A> {
    /// Retain the exact caller-selected capacities without allocating new pools.
    /// # Errors
    /// Returns actual ownership admission refusal while retaining the selected descriptors.
    pub fn new(
        values: &crate::SubscriptionRefMemory<A>,
        mutation: &crate::SemaphoreMemory,
        recipes: &FramePool<'static>,
        allocator: &'static RegionAllocator<'static>,
        execution: &crate::PreparedScopedExecution<AtomRefError>,
    ) -> Result<Self, MemoryError> {
        Ok(Self {
            values: values.try_clone()?,
            mutation: mutation.try_clone()?,
            recipes: recipes.try_clone()?,
            allocator,
            execution: execution.try_clone()?,
        })
    }
    /// Retain this descriptor, refusing exhausted bounded owner capacity.
    ///
    /// # Errors
    ///
    /// Returns a memory refusal if any retained ownership handle cannot be copied.
    /// The original owner and its stored state remain unchanged.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Self::new(
            &self.values,
            &self.mutation,
            &self.recipes,
            self.allocator,
            &self.execution,
        )
    }
}

/// A typed source atom. Value snapshots share immutable Arc storage, so
/// consumers never need A: Clone. Every instance belongs to exactly one graph.
///
/// # Type parameters
/// - `A`: Application value type. Bound or type: `Send + Sync + 'static`.
pub struct AtomRef<A: Send + Sync + 'static> {
    /// Graph key of this source within its registry.
    pub(super) id: AtomId,
    /// Registry that validates the owner and records dependency edges.
    pub(super) registry: AtomRegistry,
    /// Registration token checked before operations target this source.
    owner: std::num::NonZeroU64,
    /// Source value and channel for publishing committed updates.
    pub(super) value: SubscriptionRef<A>,
    /// Shared revision counter for clones of this reference.
    pub(super) revision: SharedOwner<MetadataLock<std::num::NonZeroU64>>,
    /// Regional recipe backing when prepared storage is selected.
    recipes: Option<FramePool<'static>>,
    /// Regional scoped execution backing paired with prepared recipes.
    execution: Option<crate::PreparedScopedExecution<AtomRefError>>,
    /// Allocator for the prepared revision state, absent for ordinary references.
    allocator: Option<StaticAllocator>,
    /// Serializes mutation and keeps version and value reads paired.
    pub(super) mutation: Semaphore,
}

impl<A: Send + Sync + 'static> AtomRef<A> {
    ///
    /// # Returns
    /// Type: `Self`.
    ///
    /// # Errors
    ///
    /// Returns a memory refusal if any retained ownership handle cannot be copied.
    /// The original owner and its stored state remain unchanged.
    pub fn try_clone(&self) -> Result<Self, crate::memory::MemoryError> {
        Ok(Self {
            id: self.id.clone(),
            registry: self.registry.try_clone()?,
            owner: self.owner,
            value: self.value.try_clone()?,
            revision: self.revision.try_clone()?,
            recipes: self
                .recipes
                .as_ref()
                .map(FramePool::try_clone)
                .transpose()?,
            execution: self
                .execution
                .as_ref()
                .map(crate::PreparedScopedExecution::try_clone)
                .transpose()?,
            allocator: self.allocator,
            mutation: self.mutation.try_clone()?,
        })
    }
}

impl<A: Send + Sync + 'static> AtomRef<A> {
    /// Register a fresh source owner and initial shared value with explicit publication capacity; duplicate/disposed registration fails without replacing a live source.
    /// # Errors
    /// Returns registry refusal if this source cannot be registered under the supplied identity.
    pub fn new(
        registry: AtomRegistry,
        id: AtomId,
        initial: A,
        capacity: NonZeroUsize,
        overflow: PubSubOverflow,
    ) -> Result<Self, AtomRegistryError> {
        let owner = registry.register_owned(id.clone(), AtomKind::Source)?;
        Ok(Self {
            id,
            registry,
            owner,
            value: SubscriptionRef::new(initial, capacity, overflow),
            revision: SharedOwner::Ordinary(Arc::new(MetadataLock::new(std::num::NonZeroU64::MIN))),
            recipes: None,
            execution: None,
            allocator: None,
            mutation: Semaphore::full(NonZeroUsize::MIN),
        })
    }

    /// Admit every bounded control before registering the source identity.
    /// A refusal leaves the registry unchanged and releases partial admissions.
    /// # Errors
    /// Returns memory, publication, semaphore or registry refusal before returning the registered source.
    pub fn new_with_memory(
        registry: AtomRegistry,
        id: AtomId,
        initial: A,
        storage: &AtomRefMemory<A>,
    ) -> Result<Self, AtomRefError> {
        let recipes = storage.recipes.try_clone().map_err(atom_ref_memory_error)?;
        let execution = storage
            .execution
            .try_clone()
            .map_err(atom_ref_memory_error)?;
        let value = SubscriptionRef::new_with_memory(initial, &storage.values)
            .map_err(AtomRefError::Publication)?;
        let revision = SharedOwner::try_new_in(
            MetadataLock::new(std::num::NonZeroU64::MIN),
            storage.allocator,
        )
        .map_err(atom_ref_memory_error)?;
        let mutation =
            Semaphore::new_with_memory(1, &storage.mutation).map_err(AtomRefError::Admission)?;
        let owner = registry
            .register_owned(id.clone(), AtomKind::Source)
            .map_err(AtomRefError::Registry)?;
        Ok(Self {
            id,
            registry,
            owner,
            value,
            revision,
            mutation,
            recipes: Some(recipes),
            execution: Some(execution),
            allocator: Some(storage.allocator),
        })
    }

    #[must_use]
    /// Return the stable identity associated with this value.
    ///
    /// # Type parameters
    /// - `A`: Application value type. Bound: `Send + Sync + 'static`.
    ///
    /// # Returns
    /// Type: `&AtomId`.
    pub const fn id(&self) -> &AtomId {
        &self.id
    }

    /// Lazily borrow the current source value through a checked shared owner; this direct read does not register a derived dependency.
    pub fn read<R: Send + Sync + 'static>(&self) -> Effect<crate::PubSubValue<A>, AtomRefError, R> {
        effect_map_error! { program: self.value.read(), map: AtomRefError::Publication, }
    }

    /// Return the revision assigned to the current atom value.
    ///
    /// # Type parameters
    /// - `A`: Application value type. Bound: `Send + Sync + 'static`.
    /// - `R`: Environment type. Bounds: `Send + Sync + 'static`.
    ///
    /// # Returns
    /// Type: `Effect<std::num::NonZeroU64, AtomRefError, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub fn revision<R: Send + Sync + 'static>(
        &self,
    ) -> Effect<std::num::NonZeroU64, AtomRefError, R> {
        let revision = match self.revision.try_clone() {
            Ok(revision) => revision,
            Err(error) => return Effect::capacity_refused(error, atom_ref_memory_error),
        };
        if let Some(recipes) = &self.recipes {
            let storage = match effect! { construction; pool: recipes, on_capacity: atom_ref_memory_error, }
            {
                Ok(storage) => storage,
                Err(error) => return Effect::capacity_refused(error, atom_ref_memory_error),
            };
            return effect_sync! { storage: &storage, body: move || *revision.lock(), };
        }
        effect_sync! { body: move || *revision.lock(), }
    }

    /// Lazily replace one owned source value after acquiring its mutation permit.
    ///
    /// Registration ownership, version change and invalidation metadata are checked in
    /// the publication guard; a stale handle cannot affect a replacement registration.
    /// Notifications and discarded-value cleanup happen outside the graph gate. A
    /// committed notification failure is distinct from a rejected mutation.
    pub fn set<R: Send + Sync + 'static>(&self, next: A) -> Effect<PublishReport, AtomRefError, R> {
        mutation::set(self, next)
    }

    #[must_use]
    /// Return the stream associated with this value.
    ///
    /// # Type parameters
    /// - `R`: Environment type. Bounds: `Send + Sync + 'static`.
    /// - `A`: Success or application-value type.
    ///
    /// # Returns
    /// Type: `crate::Stream<crate::PubSubValue<A>, PubSubError, R>`.
    pub fn stream<R: Send + Sync + 'static>(
        &self,
    ) -> crate::Stream<crate::PubSubValue<A>, PubSubError, R> {
        self.value.stream()
    }

    /// Lazily close this source's publication channel and remove only its owned registration.
    ///
    /// Late disposal preserves a replacement with the same ID. The acquired mutation
    /// permit is released through protected cleanup, including failures.
    pub fn dispose<R: Send + Sync + 'static>(
        &self,
        mode: PubSubShutdown,
    ) -> Effect<(), AtomRefError, R> {
        let source = match (self).try_clone() {
            Ok(owner) => owner,
            Err(error) => {
                return crate::effect_fail! { error: AtomRefError::Publication(
                    PubSubError::Memory(error)
                ), };
            }
        };
        let admission = effect_map_error! {
            program: self.mutation.acquire(NonZeroUsize::MIN),
            map: AtomRefError::Admission,
        };
        effect! {
            let admission = admission.clone();
            let checked_source = (source).try_clone().map_err(|error| AtomRefError::Publication(PubSubError::Memory(error))); let source = crate::effect_from_result! { once; result: checked_source, }?;
            let permit = admission.clone()?;
            let shutdown = effect_map_error! {
                program: source.value.shutdown(mode),
                map: AtomRefError::Publication,
            };
            let mutation = effect! {
                let shutdown = shutdown.clone();
                let checked_source = (source).try_clone().map_err(|error| AtomRefError::Publication(PubSubError::Memory(error))); let source = crate::effect_from_result! { once; result: checked_source, }?;
                shutdown?;
                effect_map_error! {
                    program: source.registry.remove_owned(
                        source.id.clone(), Some(source.owner),
                    ),
                    map: AtomRefError::Registry,
                }?;
            };
            let mutation = effect_uninterruptible! { program: mutation, };
            let cleanup = effect_sync! { once; body: move || drop(permit), };
            effect_resource! {
                acquire: effect_sync! { body: || (), },
                release: move |(), _| cleanup.clone(),
                body: move |_| mutation.clone(),
            }?
        }
    }
}

/// Per-evaluation dependency observations; clones share the first version recorded for each actually executed read.
pub struct AtomReadContext {
    /// Shared tracking state used by every clone in this evaluation.
    state: SharedOwner<AtomReadState>,
}
/// Dependency bookkeeping retained for one evaluation.
struct AtomReadState {
    /// Registry used to validate each dependency read.
    registry: AtomRegistry,
    /// First recorded revision for each dependency visited during evaluation.
    dependencies: MetadataLock<Map<AtomId, std::num::NonZeroU64>>,
    /// Pre-admitted publication snapshot, taken once when observations are collected.
    snapshot: MetadataLock<Option<AtomObservations>>,
}
/// One preadmitted observation snapshot; the retained registry fences graph reuse.
pub struct AtomObservations {
    /// Retains the registry until the publication snapshot is released.
    _registry: AtomRegistry,
    /// Dependency identities and their first observed revisions.
    values: Map<AtomId, std::num::NonZeroU64>,
}
impl AtomObservations {
    /// Borrows each dependency and the revision observed during evaluation.
    pub(crate) fn iter(&self) -> impl Iterator<Item = (&AtomId, &std::num::NonZeroU64)> {
        self.values.iter()
    }
    /// Borrows dependency identities without exposing stored revisions.
    pub(crate) fn keys(&self) -> impl Iterator<Item = &AtomId> {
        self.values.keys()
    }
}

impl AtomReadContext {
    /// Retain the same observations before invoking an evaluator or read callback.
    ///
    /// # Errors
    ///
    /// Returns a memory refusal if any retained ownership handle cannot be copied.
    /// The original owner and its stored state remain unchanged.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            state: self.state.try_clone()?,
        })
    }
    /// # Parameters
    /// - `registry` (`AtomRegistry`): Registry that owns definitions and rejects identity conflicts.
    ///
    /// # Returns
    /// Type: `Self`.
    pub(crate) fn new(registry: AtomRegistry) -> Result<Self, MemoryError> {
        let snapshot = AtomObservations {
            _registry: registry.try_clone()?,
            values: Map::Ordinary(BTreeMap::new()),
        };
        Ok(Self {
            state: SharedOwner::Ordinary(Arc::new(AtomReadState {
                registry,
                dependencies: MetadataLock::new(Map::Ordinary(BTreeMap::new())),
                snapshot: MetadataLock::new(Some(snapshot)),
            })),
        })
    }
    /// Admit the context owner and both observation/snapshot buffers before an
    /// evaluator starts. The supplied permanent allocator must permit bounded
    /// execution allocation; no global allocator is consulted or selected here.
    /// # Errors
    /// Returns actual registry retention, regional allocation or state ownership admission refusal.
    pub fn new_with_memory(
        registry: AtomRegistry,
        allocator: StaticAllocator,
        dependencies: usize,
    ) -> Result<Self, MemoryError> {
        let snapshot_registry = registry.try_clone()?;
        let values = FixedVector::prepare(allocator.try_clone()?, dependencies)?;
        let snapshot = FixedVector::prepare(allocator.try_clone()?, dependencies)?;
        let state = AtomReadState {
            registry,
            dependencies: MetadataLock::new(Map::Regional(values)),
            snapshot: MetadataLock::new(Some(AtomObservations {
                _registry: snapshot_registry,
                values: Map::Regional(snapshot),
            })),
        };
        SharedOwner::try_new_in(state, allocator).map(|state| Self { state })
    }
    /// Inserts an observation only if this evaluation has not already read the dependency.
    fn remember(&self, id: AtomId, version: std::num::NonZeroU64) -> Result<(), MemoryError> {
        let mut values = self.state.dependencies.lock();
        if !values.contains_key(&id) {
            values.insert(id, version)?;
        }
        Ok(())
    }

    /// Lazily read a source and record its first observed version for this evaluation.
    ///
    /// Holds the source mutation permit across version and value acquisition. Foreign
    /// registries and stale source owners fail before returning a dependency value;
    /// final publication rechecks the version under the graph gate.
    pub fn read<A: Send + Sync + 'static, R: Send + Sync + 'static>(
        &self,
        source: &AtomRef<A>,
    ) -> Effect<crate::PubSubValue<A>, AtomRefError, R> {
        if !self.state.registry.same_instance(&source.registry) {
            return crate::effect_from_result! { once; result: Err(AtomRefError::ForeignRegistry), };
        }
        let dependencies = match self.try_clone() {
            Ok(dependencies) => dependencies,
            Err(error) => return Effect::capacity_refused(error, atom_ref_memory_error),
        };
        let source = match source.try_clone() {
            Ok(source) => source,
            Err(error) => return Effect::capacity_refused(error, atom_ref_memory_error),
        };
        let acquisition = effect_map_error! {
            program: source.mutation.acquire(NonZeroUsize::MIN), map: AtomRefError::Admission,
        };
        effect! { bind; program: acquisition, body: move |permit| {
            let dependencies = match dependencies.try_clone() {
                Ok(dependencies) => dependencies,
                Err(error) => return Effect::capacity_refused(error, atom_ref_memory_error),
            };
            let version_source = match source.try_clone() {
                Ok(source) => source,
                Err(error) => return Effect::capacity_refused(error, atom_ref_memory_error),
            };
            let id = source.id.clone();
            let values = source.read();
            let version = effect_try_sync! {
                body: move || version_source.registry.dependency_version(&version_source.id, version_source.owner).map_err(AtomRefError::Registry),
                on_error: std::convert::identity,
            };
            let read = effect! { bind; program: version, body: move |version| {
                let dependencies = match dependencies.try_clone() {
                    Ok(dependencies) => dependencies,
                    Err(error) => return Effect::capacity_refused(error, atom_ref_memory_error),
                };
                let id = id.clone();
                effect! { bind; program: values.clone(), body: move |value| {
                    let recorded = dependencies.remember(id.clone(), version).map(|()| value).map_err(atom_ref_memory_error);
                    crate::effect_from_result! { once; result: recorded, }
                }, }
            }, };
            let cleanup = effect_sync! { once; body: move || drop(permit), };
            effect_resource! { acquire: effect_sync! { body: || (), }, release: move |(), _| cleanup.clone(), body: move |_| read.clone(), }
        }, }
    }

    /// # Returns
    /// Type: `BTreeSet<AtomId>`.
    pub(crate) fn collected(&self) -> Result<AtomObservations, MemoryError> {
        let values = self.state.dependencies.lock();
        let mut snapshot = self
            .state
            .snapshot
            .lock()
            .take()
            .ok_or(MemoryError::NoSlot)?;
        // Both regional buffers were admitted together before evaluation. The
        // immutable copy cannot allocate or exhaust at settlement.
        for (id, version) in values.iter() {
            snapshot.values.insert(id.clone(), *version)?;
        }
        Ok(snapshot)
    }

    /// Lazily read a derived dependency from the same registry and record its version.
    ///
    /// Rejects a replaced owner as Unavailable. Version is captured before status
    /// inspection so a concurrent change conservatively rejects the consuming build
    /// at commit, rather than accepting stale state as a current dependency.
    pub fn read_derived<A, E, R>(
        &self,
        derived: &Atom<A, E, R>,
    ) -> Effect<SharedValue<A>, AtomDependencyError<E>, R>
    where
        A: Send + 'static,
        E: Send + 'static,
        R: Send + Sync + 'static,
    {
        if !self.state.registry.same_instance(derived.registry()) {
            return crate::effect_from_result! { once; result: Err(AtomDependencyError::ForeignRegistry), };
        }
        let dependencies = match self.try_clone() {
            Ok(dependencies) => dependencies,
            Err(error) => {
                return Effect::capacity_refused(error, |error| {
                    AtomDependencyError::Read(AtomError::Memory(error))
                });
            }
        };
        let id = derived.id().clone();
        let owner = derived.registration_owner();
        let derived = match (derived).try_clone() {
            Ok(owner) => owner,
            Err(error) => {
                return crate::effect_fail! { error: AtomDependencyError::Read(
                    AtomError::Memory(error)
                ), };
            }
        };
        let registry = match (self.state.registry).try_clone() {
            Ok(owner) => owner,
            Err(error) => {
                return crate::effect_fail! { error: AtomDependencyError::Read(
                    AtomError::Memory(error)
                ), };
            }
        };
        let version = effect_try_sync! {
        body: move || {
            registry
                .dependency_version(&id, owner)
                .map(|version| (id.clone(), version))
                .map_err(|_| ())
        }, on_error: |()| AtomDependencyError::Unavailable, };
        effect! { bind; program: version, body: move |(id, version)| {
            let dependencies = match dependencies.try_clone() {
                Ok(dependencies) => dependencies,
                Err(error) => return Effect::capacity_refused(error, |error| AtomDependencyError::Read(AtomError::Memory(error))),
            };
            let derived = match derived.try_clone() {
                Ok(derived) => derived,
                Err(error) => return Effect::capacity_refused(error, |error| AtomDependencyError::Read(AtomError::Memory(error))),
            };
            let observed = dependencies.remember(id, version).map_err(|error| AtomDependencyError::Read(AtomError::Memory(error)));
            let observed = crate::effect_from_result! { once; result: observed, };
            effect! { bind; program: observed, body: move |()| {
                let status = effect_map_error! { program: derived.read(), map: AtomDependencyError::Read, };
                effect! { bind; program: status, body: move |status| {
                    let result = status.outcome().map(|outcome| crate::cache::clone_observed(outcome, false, &mut None)).transpose();
                    let result = match result {
                        Ok(Some(Exit::Success(value))) => Ok(value),
                        Ok(Some(Exit::Fail(error))) => Err(AtomDependencyError::Failed(error)),
                        Ok(Some(Exit::Die(defect))) => Err(AtomDependencyError::Defect(defect)),
                        Ok(Some(Exit::Interrupted)) => Err(AtomDependencyError::Interrupted),
                        Ok(Some(Exit::FinalizationFailed(details))) => Err(AtomDependencyError::FinalizationFailed(details)),
                        Ok(None) => Err(AtomDependencyError::Unavailable),
                        Err(error) => Err(AtomDependencyError::Read(AtomError::Memory(error))),
                    };
                    crate::effect_from_result! { once; result: result, }
                }, }
            }, }
        }, }
    }
}

/// Keeps the memory refusal in the source's publication error channel.
const fn atom_ref_memory_error(error: MemoryError) -> AtomRefError {
    AtomRefError::Publication(PubSubError::Memory(error))
}

#[cfg(test)]
/// Coverage for mutation and publication under bounded regional storage.
mod regional_tests;
