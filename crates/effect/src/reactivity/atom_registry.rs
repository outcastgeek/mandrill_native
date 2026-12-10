//! Scoped atom evaluation, dependency tracking, and disposal.

use super::{InvalidationError, InvalidationKey, InvalidationRegistry};
use crate::{Effect, KeyDomain, PubSubOptions, PubSubShutdown, StableKey};
use crate::{
    effect, effect_map, effect_map_error, effect_sync, effect_try_sync, effect_uninterruptible,
};
use std::collections::{BTreeMap, BTreeSet};
use std::sync::Arc;

/// Ordinary and region-backed collections used by the atom registry.
pub mod collections;
/// Startup-owned graph control and leased ordered metadata for the shared engine.
mod memory;
use crate::internal::destruction::MetadataLock;
use memory::GraphOwner;
pub use memory::{AtomRegistryMemory, AtomRegistryMemoryCapacity};
/// Native atom graph transitions over finite regional working sets.
mod prepared;
use crate::memory::{FixedVector, SlotPool};
use collections::{LeasedSet, Map, Set};
pub use prepared::{
    PreparedAtomEvaluation, PreparedAtomOwner, PreparedAtomRegistry, PreparedAtomRegistryCapacity,
    PreparedAtomRegistryError,
};
use std::num::NonZeroU64;

#[derive(Clone, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
/// Stable identity used by reactivity atom registry operations.
pub struct AtomId(InvalidationKey);

impl AtomId {
    #[must_use]
    /// Wrap a typed stable key while preserving its identity bytes.
    ///
    /// # Type parameters
    /// - `D`: Identity-domain type. Bounds: `KeyDomain`.
    ///
    /// # Parameters
    /// - `key` (`StableKey<D>`): Stable key used to locate or identify the selected value.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn from_stable<D: KeyDomain>(key: StableKey<D>) -> Self {
        Self(InvalidationKey::from_stable(key))
    }

    #[must_use]
    /// Return the stable key used to publish invalidations for this atom.
    ///
    /// # Returns
    /// Type: `InvalidationKey`.
    pub fn invalidation_key(&self) -> InvalidationKey {
        self.0.clone()
    }

    #[must_use]
    /// Borrow the stable encoded bytes without transferring ownership.
    ///
    /// # Returns
    /// Type: `&[u8]`.
    pub fn as_bytes(&self) -> &[u8] {
        self.0.as_bytes()
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
/// The source or derived role assigned to an atom in a registry.
pub enum AtomKind {
    /// The error originated in the underlying source.
    Source,
    /// This atom computes its value from registered dependencies.
    Derived,
}

#[derive(Clone, Debug, PartialEq, Eq)]
/// An identity conflict or lifecycle failure while registering atoms.
pub enum AtomRegistryError {
    /// Sharing the selected bounded storage owner was refused.
    Memory(/** Refusal from the selected bounded graph storage. */ crate::memory::MemoryError),
    /// The ation failed validation. Carries `InvalidationError`.
    Invalidation(/** Failure from the registry's invalidation publisher. */ InvalidationError),
    /// The removal committed, but publishing its invalidation failed. Retains the `InvalidationError` detail.
    RemovalCommittedWithoutInvalidation(
        /** Publication failure after graph removal was committed. */ InvalidationError,
    ),
    /// The  already exists or occurred twice. Carries `AtomId`.
    Duplicate(/** Identity already occupied by a registration. */ AtomId),
    /// No matching value exists. Carries `AtomId`.
    Missing(/** Identity absent from the registry. */ AtomId),
    /// The referenced atom is not registered as a derived atom.
    NotDerived(/** Identity registered without a derived evaluation. */ AtomId),
    /// The handle belongs to an earlier registration of this ID; it cannot mutate or read dependency metadata of a replacement.
    StaleOwner(/** Identity whose current registration is owned by another handle. */ AtomId),
    /// No further generation can be allocated without exceeding its range. Retains the `AtomId` detail.
    GenerationExhausted(/** Identity whose generation counter cannot advance. */ AtomId),
    /// The requested dependency would create a reactive graph cycle.
    DependencyCycle {
        /// Atom whose dependency cannot be added. Type: `AtomId`.
        atom: AtomId,
        /// Atom that closes the cycle. Type: `AtomId`.
        through: AtomId,
    },
    /// The resource has already been disposed.
    Disposed,
}

/// Graph metadata only: owner fences replacement handles; version detects dependency changes independently of evaluation generation.
struct Node {
    kind: AtomKind,
    dependencies: Set<AtomId>,
    generation: Option<std::num::NonZeroU64>,
    invalidated: bool,
    owner: NonZeroU64,
    version: NonZeroU64,
}

/// Typed graph used by reactivity atom registry.
struct Graph {
    disposed: bool,
    next_generation: Option<std::num::NonZeroU64>,
    nodes: Map<AtomId, Node>,
    dependents: Map<AtomId, Set<AtomId>>,
    sets: Option<SlotPool<'static, FixedVector<'static, AtomId>>>,
    next_stamp: Option<NonZeroU64>,
}

impl Graph {
    fn empty_set(&self) -> Result<Set<AtomId>, crate::memory::MemoryError> {
        match &self.sets {
            Some(pool) => {
                let retained = pool.try_clone()?;
                let values = pool.checkout()?;
                Ok(Set::Regional(LeasedSet {
                    values,
                    pool: retained,
                }))
            }
            None => Ok(Set::Ordinary(BTreeSet::new())),
        }
    }
    fn next_stamp(&self, id: &AtomId) -> Result<NonZeroU64, AtomRegistryError> {
        self.next_stamp
            .ok_or_else(|| AtomRegistryError::GenerationExhausted(id.clone()))
    }
    fn advance_stamp(&mut self, stamp: NonZeroU64) {
        self.next_stamp = stamp.get().checked_add(1).and_then(NonZeroU64::new);
    }
    fn copy_dependencies(
        &self,
        id: &AtomId,
        proposed: &Set<AtomId>,
    ) -> Result<Set<AtomId>, AtomRegistryError> {
        let mut replacement = self.empty_set().map_err(AtomRegistryError::Memory)?;
        for dependency in proposed {
            self.dependents
                .get(dependency)
                .ok_or_else(|| AtomRegistryError::Missing(dependency.clone()))?
                .admit(id)
                .map_err(AtomRegistryError::Memory)?;
            replacement
                .insert(dependency.clone())
                .map_err(AtomRegistryError::Memory)?;
        }
        Ok(replacement)
    }
}

/// Retained graph change keys; regional payloads remain in their leased set
/// until notification normalization or the last checked snapshot owner retires.
pub struct AtomChanges {
    atoms: Option<Set<AtomId>>,
    // A snapshot fences graph-instance reuse as well as retaining its set bytes.
    graph: Option<GraphOwner>,
}
impl AtomChanges {
    const fn empty() -> Self {
        Self {
            atoms: None,
            graph: None,
        }
    }
    const fn retained(atoms: Set<AtomId>, graph: GraphOwner) -> Self {
        Self {
            atoms: Some(atoms),
            graph: Some(graph),
        }
    }
    pub(crate) fn try_clone(&self) -> Result<Self, crate::memory::MemoryError> {
        let graph = self.graph.as_ref().map(GraphOwner::try_clone).transpose()?;
        let atoms = self.atoms.as_ref().map(Set::try_clone).transpose()?;
        Ok(Self { atoms, graph })
    }
}
/// Owning iterator over changed atom keys that retains the graph registration owner.
pub struct AtomChangeIter {
    atoms: Option<collections::SetIntoIter<AtomId>>,
    _graph: Option<GraphOwner>,
}
impl Iterator for AtomChangeIter {
    type Item = InvalidationKey;
    fn next(&mut self) -> Option<Self::Item> {
        self.atoms.as_mut()?.next().map(|id| id.invalidation_key())
    }
}
impl IntoIterator for AtomChanges {
    type Item = InvalidationKey;
    type IntoIter = AtomChangeIter;
    fn into_iter(self) -> Self::IntoIter {
        AtomChangeIter {
            atoms: self.atoms.map(IntoIterator::into_iter),
            _graph: self.graph,
        }
    }
}

/// Ordered dependency snapshot retaining both its actual regional records and
/// the graph registration epoch. It cannot silently copy into the global heap.
pub struct AtomDependencies {
    members: Set<AtomId>,
    graph: GraphOwner,
}
impl AtomDependencies {
    ///
    /// # Errors
    ///
    /// Returns a memory refusal if any retained ownership handle cannot be copied.
    /// The original owner and its stored state remain unchanged.
    pub fn try_clone(&self) -> Result<Self, crate::memory::MemoryError> {
        let graph = self.graph.try_clone()?;
        let members = self.members.try_clone()?;
        Ok(Self { members, graph })
    }
    #[must_use]
    /// Check whether this dependency snapshot contains the selected atom identity.
    pub fn contains(&self, id: &AtomId) -> bool {
        self.members.contains(id)
    }
    #[must_use]
    /// Count atom identities retained in this dependency snapshot.
    pub fn len(&self) -> usize {
        self.members.iter().count()
    }
    #[must_use]
    /// Report whether the dependency snapshot contains no atom identities.
    pub fn is_empty(&self) -> bool {
        self.members.iter().next().is_none()
    }
    /// Borrow dependency atom identities while retaining the graph registration.
    pub fn iter(&self) -> impl Iterator<Item = &AtomId> {
        self.members.iter()
    }
}
impl std::fmt::Debug for AtomDependencies {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.debug_set().entries(self.iter()).finish()
    }
}
impl PartialEq for AtomDependencies {
    fn eq(&self, other: &Self) -> bool {
        self.iter().eq(other.iter())
    }
}
impl Eq for AtomDependencies {}
impl PartialEq<BTreeSet<AtomId>> for AtomDependencies {
    fn eq(&self, other: &BTreeSet<AtomId>) -> bool {
        self.iter().eq(other.iter())
    }
}
/// Owning dependency iterator retaining its graph registration epoch.
pub struct AtomDependencyIter {
    members: collections::SetIntoIter<AtomId>,
    _graph: GraphOwner,
}
impl Iterator for AtomDependencyIter {
    type Item = AtomId;
    fn next(&mut self) -> Option<Self::Item> {
        self.members.next()
    }
}
impl IntoIterator for AtomDependencies {
    type Item = AtomId;
    type IntoIter = AtomDependencyIter;
    fn into_iter(self) -> Self::IntoIter {
        AtomDependencyIter {
            members: self.members.into_iter(),
            _graph: self.graph,
        }
    }
}

/// Graph ownership and publication stay within this registry instance.
///
/// Nodes only carry identities and dependencies; typed values live in the
/// corresponding `AtomRef` or derived atom handle, without dyn Any payloads.
pub struct AtomRegistry {
    graph: GraphOwner,
    recipes: Option<crate::memory::FramePool<'static>>,
    invalidations: InvalidationRegistry,
}

impl AtomRegistry {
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
            graph: self.graph.try_clone()?,
            recipes: self
                .recipes
                .as_ref()
                .map(crate::memory::FramePool::try_clone)
                .transpose()?,
            invalidations: self.invalidations.try_clone()?,
        })
    }
}

impl AtomRegistry {
    /// Construct a `AtomRegistry` from its required inputs and explicit policies.
    ///
    /// # Parameters
    /// - `options` (`PubSubOptions`): Caller-selected bounds and behavior for this operation.
    ///
    /// # Returns
    /// Type: `Result<Self, AtomRegistryError>`.
    /// # Errors
    /// Returns invalidation registry construction errors for the selected publication options.
    pub fn new(options: PubSubOptions) -> Result<Self, AtomRegistryError> {
        Ok(Self {
            graph: GraphOwner::Ordinary(Arc::new(MetadataLock::new(Graph {
                disposed: false,
                next_generation: Some(std::num::NonZeroU64::MIN),
                nodes: Map::Ordinary(BTreeMap::new()),
                dependents: Map::Ordinary(BTreeMap::new()),
                sets: None,
                next_stamp: Some(NonZeroU64::MIN),
            }))),
            recipes: None,
            invalidations: InvalidationRegistry::new(options)
                .map_err(AtomRegistryError::Invalidation)?,
        })
    }

    /// Construct a fresh graph from startup-provisioned control. The caller
    /// supplies its already selected invalidation service; no native fallback is
    /// introduced. Registration itself stays lazy until the caller invokes it.
    /// # Errors
    /// Returns actual graph storage or recipe ownership admission refusal.
    pub fn new_with_memory(
        invalidations: InvalidationRegistry,
        storage: &AtomRegistryMemory,
    ) -> Result<Self, AtomRegistryError> {
        let graph = storage.checkout().map_err(AtomRegistryError::Memory)?;
        let recipes = storage
            .recipes
            .try_clone()
            .map_err(AtomRegistryError::Memory)?;
        Ok(Self {
            graph,
            invalidations,
            recipes: Some(recipes),
        })
    }

    /// Borrow the invalidation publisher associated with this registry.
    ///
    /// # Returns
    /// Type: `InvalidationRegistry`.
    /// # Errors
    /// Returns actual invalidation registry ownership admission refusal.
    pub fn invalidations(&self) -> Result<InvalidationRegistry, crate::memory::MemoryError> {
        self.invalidations.try_clone()
    }

    #[must_use]
    /// # Parameters
    /// - `other` (`&Self`): Second value used for comparison or composition.
    ///
    /// # Returns
    /// Type: `bool`.
    /// Returns whether the requested condition holds.
    pub(crate) fn same_instance(&self, other: &Self) -> bool {
        self.graph.same_owner(&other.graph)
    }

    fn collect_dependencies(
        &self,
        dependencies: impl IntoIterator<Item = AtomId>,
    ) -> Result<Set<AtomId>, AtomRegistryError> {
        let mut proposed = self
            .graph
            .lock()
            .empty_set()
            .map_err(AtomRegistryError::Memory)?;
        for dependency in dependencies {
            proposed
                .insert(dependency)
                .map_err(AtomRegistryError::Memory)?;
        }
        Ok(proposed)
    }

    /// Register a currently absent source/derived ID with fresh owner and version identities; duplicate or disposed registration fails.
    /// # Errors
    /// Returns disposed, duplicate, generation or actual graph/set admission errors before registration completes.
    pub fn register(&self, id: AtomId, kind: AtomKind) -> Result<(), AtomRegistryError> {
        self.register_owned(id, kind).map(|_| ())
    }

    pub(crate) fn register_owned(
        &self,
        id: AtomId,
        kind: AtomKind,
    ) -> Result<NonZeroU64, AtomRegistryError> {
        let mut graph = self.graph.lock();
        if graph.disposed {
            return Err(AtomRegistryError::Disposed);
        }
        if graph.nodes.contains_key(&id) {
            return Err(AtomRegistryError::Duplicate(id));
        }
        graph.nodes.admit(&id).map_err(AtomRegistryError::Memory)?;
        graph
            .dependents
            .admit(&id)
            .map_err(AtomRegistryError::Memory)?;
        let dependencies = graph.empty_set().map_err(AtomRegistryError::Memory)?;
        let dependents = graph.empty_set().map_err(AtomRegistryError::Memory)?;
        let owner = graph.next_stamp(&id)?;
        graph
            .nodes
            .insert(
                id.clone(),
                Node {
                    kind,
                    dependencies,
                    generation: None,
                    invalidated: false,
                    owner,
                    version: owner,
                },
            )
            .map_err(AtomRegistryError::Memory)?;
        graph
            .dependents
            .insert(id, dependents)
            .map_err(AtomRegistryError::Memory)?;
        graph.advance_stamp(owner);
        Ok(owner)
    }

    /// Read a dependency version only when the handle still owns this registration, under the same graph gate.
    pub(crate) fn dependency_version(
        &self,
        id: &AtomId,
        owner: NonZeroU64,
    ) -> Result<NonZeroU64, AtomRegistryError> {
        let graph = self.graph.lock();
        if graph.disposed {
            return Err(AtomRegistryError::Disposed);
        }
        let node = graph
            .nodes
            .get(id)
            .ok_or_else(|| AtomRegistryError::Missing(id.clone()))?;
        if node.owner != owner {
            return Err(AtomRegistryError::StaleOwner(id.clone()));
        }
        Ok(node.version)
    }
    /// Replace the current derived ID's dependency set only after existence and cycle checks.
    ///
    /// This registry-authorized operation addresses the current ID. A failed check
    /// leaves prior edges intact; evaluators use generation/version-checked commit
    /// instead to prevent stale builds replacing dependencies.
    /// # Errors
    /// Returns disposed, missing, derived-kind, cycle or actual dependency storage admission errors.
    pub fn replace_dependencies(
        &self,
        id: &AtomId,
        dependencies: impl IntoIterator<Item = AtomId>,
    ) -> Result<(), AtomRegistryError> {
        self.replace_dependencies_checked(id, None, dependencies, None)
            .map(|_| ())
    }
    fn replace_dependencies_checked(
        &self,
        id: &AtomId,
        generation: Option<std::num::NonZeroU64>,
        dependencies: impl IntoIterator<Item = AtomId>,
        observed: Option<&super::atom_ref::AtomObservations>,
    ) -> Result<bool, AtomRegistryError> {
        let proposed = self.collect_dependencies(dependencies)?;
        let mut graph = self.graph.lock();
        if graph.disposed {
            return Err(AtomRegistryError::Disposed);
        }
        let Some(node) = graph.nodes.get(id) else {
            return Err(AtomRegistryError::Missing(id.clone()));
        };
        if node.kind != AtomKind::Derived {
            return Err(AtomRegistryError::NotDerived(id.clone()));
        }
        if generation
            .is_some_and(|generation| node.invalidated || node.generation != Some(generation))
        {
            return Ok(false);
        }
        if observed.is_some_and(|observed| {
            observed.iter().any(|(id, version)| {
                graph
                    .nodes
                    .get(id)
                    .is_none_or(|node| node.version != *version)
            })
        }) {
            return Ok(false);
        }
        for dependency in &proposed {
            if !graph.nodes.contains_key(dependency) {
                return Err(AtomRegistryError::Missing(dependency.clone()));
            }
            if dependency == id || reaches(&graph, dependency, id)? {
                return Err(AtomRegistryError::DependencyCycle {
                    atom: id.clone(),
                    through: dependency.clone(),
                });
            }
        }
        let replacement = graph.copy_dependencies(id, &proposed)?;
        let Some(node) = graph.nodes.get_mut(id) else {
            return Err(AtomRegistryError::Missing(id.clone()));
        };
        let old = std::mem::replace(&mut node.dependencies, replacement);
        for dependency in old.difference(&proposed) {
            if let Some(dependents) = graph.dependents.get_mut(dependency) {
                dependents.remove(id);
            }
        }
        for dependency in proposed.difference(&old) {
            graph
                .dependents
                .get_mut(dependency)
                .ok_or_else(|| AtomRegistryError::Missing(dependency.clone()))?
                .insert(id.clone())
                .map_err(AtomRegistryError::Memory)?;
        }
        Ok(true)
    }

    pub(crate) fn owns_evaluation(&self, id: &AtomId, generation: std::num::NonZeroU64) -> bool {
        let graph = self.graph.lock();
        !graph.disposed
            && graph
                .nodes
                .get(id)
                .is_some_and(|node| node.generation == Some(generation))
    }
    // Called by a trusted publication guard after the PubSub capacity decision.
    // No application callback or await occurs while the graph gate is held.
    /// Atomically compare generation and observed dependency versions, then install
    /// observed edges and commit or mark the build invalidated. Returns notification
    /// keys for publication outside the graph gate; no application callbacks run here.
    pub(crate) fn commit_evaluation(
        &self,
        id: &AtomId,
        generation: std::num::NonZeroU64,
        observed: Option<&super::atom_ref::AtomObservations>,
    ) -> Result<(bool, AtomChanges), AtomRegistryError> {
        let snapshot_owner = self.graph.try_clone().map_err(AtomRegistryError::Memory)?;
        let mut graph = self.graph.lock();
        if graph.disposed {
            return Err(AtomRegistryError::Disposed);
        }
        let node = graph
            .nodes
            .get(id)
            .ok_or_else(|| AtomRegistryError::Missing(id.clone()))?;
        if node.generation != Some(generation) || node.invalidated {
            return Ok((false, AtomChanges::empty()));
        }
        let current = observed.is_none_or(|observed| {
            observed.iter().all(|(id, version)| {
                graph
                    .nodes
                    .get(id)
                    .is_some_and(|node| *version == node.version)
            })
        });
        // Retain the complete downstream change set before any edge mutation.
        // Snapshot aliases may consume pool slots concurrently with this graph
        // gate, so a later second checkout would not be a valid preflight.
        let change = if current {
            Some(prepare_change(
                &graph,
                id,
                snapshot_owner
                    .try_clone()
                    .map_err(AtomRegistryError::Memory)?,
            )?)
        } else {
            None
        };
        if let Some(observed) = observed {
            let mut proposed = graph.empty_set().map_err(AtomRegistryError::Memory)?;
            for dependency in observed.keys() {
                proposed
                    .insert(dependency.clone())
                    .map_err(AtomRegistryError::Memory)?;
            }
            for dependency in &proposed {
                if !graph.nodes.contains_key(dependency) {
                    return Err(AtomRegistryError::Missing(dependency.clone()));
                }
                if dependency == id || reaches(&graph, dependency, id)? {
                    return Err(AtomRegistryError::DependencyCycle {
                        atom: id.clone(),
                        through: dependency.clone(),
                    });
                }
            }
            let replacement = graph.copy_dependencies(id, &proposed)?;
            let node = graph
                .nodes
                .get_mut(id)
                .ok_or_else(|| AtomRegistryError::Missing(id.clone()))?;
            let old = std::mem::replace(&mut node.dependencies, replacement);
            for dependency in old.difference(&proposed) {
                if let Some(dependents) = graph.dependents.get_mut(dependency) {
                    dependents.remove(id);
                }
            }
            for dependency in proposed.difference(&old) {
                graph
                    .dependents
                    .get_mut(dependency)
                    .ok_or_else(|| AtomRegistryError::Missing(dependency.clone()))?
                    .insert(id.clone())
                    .map_err(AtomRegistryError::Memory)?;
            }
            if !current {
                if let Some(node) = graph.nodes.get_mut(id) {
                    node.invalidated = true;
                }
                return Ok((false, AtomChanges::retained(proposed, snapshot_owner)));
            }
        }
        match change {
            Some(change) => Ok((true, apply_change(&mut graph, id, change)?)),
            None => Ok((false, AtomChanges::empty())),
        }
    }
    /// Check source owner identity and advance its version/invalidation metadata atomically before guarded value publication.
    pub(crate) fn commit_source(
        &self,
        id: &AtomId,
        owner: NonZeroU64,
    ) -> Result<AtomChanges, AtomRegistryError> {
        let mut graph = self.graph.lock();
        if graph.disposed {
            return Err(AtomRegistryError::Disposed);
        }
        let node = graph
            .nodes
            .get(id)
            .ok_or_else(|| AtomRegistryError::Missing(id.clone()))?;
        if node.owner != owner {
            return Err(AtomRegistryError::StaleOwner(id.clone()));
        }
        commit_change(
            &mut graph,
            id,
            self.graph.try_clone().map_err(AtomRegistryError::Memory)?,
        )
    }
    pub(crate) fn notify<R: Send + Sync + 'static>(
        &self,
        keys: AtomChanges,
    ) -> Effect<(), AtomRegistryError, R> {
        effect_map! { program: effect_map_error! { program: self.invalidations
        .invalidate_keys(keys), map: AtomRegistryError::Invalidation, }, map: |_| (), }
    }
    /// Fund notification composition through the caller's exact error and
    /// cleanup authority, retaining the selected invalidation operation bound.
    pub(crate) fn notify_with_storage<E: Send + 'static, R: Send + Sync + 'static>(
        &self,
        keys: AtomChanges,
        storage: &crate::EffectConstruction<R, E>,
        cleanup: &crate::PreparedCleanupConfig<E>,
        map: fn(AtomRegistryError) -> E,
    ) -> Effect<(), E, R> {
        effect_map! { storage: storage, program: effect_map_error! {
            storage: storage, cleanup: cleanup,
            program: self.invalidations.invalidate_keys(keys),
            map: move |error| map(AtomRegistryError::Invalidation(error)),
        }, map: |_| (), }
    }
    /// Allocate a globally fresh evaluation generation for a registered derived ID.
    ///
    /// This registry-authorized operation addresses the current registration by ID.
    /// Derived handles additionally check their owner identity. Missing, disposed,
    /// non-derived or exhausted registrations fail; completion must compare the token
    /// before publishing state or dependency changes.
    /// # Errors
    /// Returns disposed, missing, derived-kind or generation exhaustion errors before starting the evaluation.
    pub fn begin_evaluation(&self, id: &AtomId) -> Result<std::num::NonZeroU64, AtomRegistryError> {
        self.begin_evaluation_for(id, None)
    }
    pub(crate) fn begin_evaluation_owned(
        &self,
        id: &AtomId,
        owner: NonZeroU64,
    ) -> Result<std::num::NonZeroU64, AtomRegistryError> {
        self.begin_evaluation_for(id, Some(&owner))
    }
    fn begin_evaluation_for(
        &self,
        id: &AtomId,
        owner: Option<&NonZeroU64>,
    ) -> Result<std::num::NonZeroU64, AtomRegistryError> {
        let mut graph = self.graph.lock();
        if graph.disposed {
            return Err(AtomRegistryError::Disposed);
        }
        let node = graph
            .nodes
            .get(id)
            .ok_or_else(|| AtomRegistryError::Missing(id.clone()))?;
        if owner.is_some_and(|owner| node.owner != *owner) {
            return Err(AtomRegistryError::StaleOwner(id.clone()));
        }
        if node.kind != AtomKind::Derived {
            return Err(AtomRegistryError::NotDerived(id.clone()));
        }
        let generation = graph
            .next_generation
            .ok_or_else(|| AtomRegistryError::GenerationExhausted(id.clone()))?;
        graph.next_generation = generation
            .get()
            .checked_add(1)
            .and_then(std::num::NonZeroU64::new);
        let node = graph
            .nodes
            .get_mut(id)
            .ok_or_else(|| AtomRegistryError::Missing(id.clone()))?;
        node.generation = Some(generation);
        node.invalidated = false;
        Ok(generation)
    }

    /// Read the registered dependencies of one derived atom.
    ///
    /// # Parameters
    /// - `id` (`&AtomId`): Stable identity of the selected record or operation.
    ///
    /// # Returns
    /// Type: `Result<BTreeSet<AtomId>, AtomRegistryError>`.
    /// # Errors
    /// Returns disposed, missing or actual graph/dependency ownership admission errors.
    pub fn dependencies_of(&self, id: &AtomId) -> Result<AtomDependencies, AtomRegistryError> {
        let owner = self.graph.try_clone().map_err(AtomRegistryError::Memory)?;
        let graph = self.graph.lock();
        if graph.disposed {
            return Err(AtomRegistryError::Disposed);
        }
        let node = graph
            .nodes
            .get(id)
            .ok_or_else(|| AtomRegistryError::Missing(id.clone()))?;
        let members = node
            .dependencies
            .try_clone()
            .map_err(AtomRegistryError::Memory)?;
        Ok(AtomDependencies {
            members,
            graph: owner,
        })
    }

    #[must_use]
    /// Check whether the recorded revision is still current.
    ///
    /// # Parameters
    /// - `id` (`&AtomId`): Stable identity of the selected record or operation.
    /// - `generation` (`std::num::NonZeroU64`): The generation supplied to this operation.
    ///
    /// # Returns
    /// Type: `bool`.
    /// Returns whether the requested condition holds.
    pub fn is_current(&self, id: &AtomId, generation: std::num::NonZeroU64) -> bool {
        let graph = self.graph.lock();
        !graph.disposed
            && graph
                .nodes
                .get(id)
                .is_some_and(|node| !node.invalidated && node.generation == Some(generation))
    }

    /// Lazily advance an ID's version and invalidate its transitive dependents.
    ///
    /// This registry-authorized ID operation addresses the current registration.
    /// Graph changes commit under the gate; subscriber notification occurs afterward
    /// and may fail separately from the committed metadata update.
    pub fn changed<R: Send + Sync + 'static>(
        &self,
        id: AtomId,
    ) -> Effect<(), AtomRegistryError, R> {
        let registry = match (self).try_clone() {
            Ok(owner) => owner,
            Err(error) => return crate::effect_fail! { error: (AtomRegistryError::Memory)(error), },
        };
        effect_uninterruptible! { program: { let __dsl_program = effect_try_sync! { body: move || {
            let mut graph = registry
                .graph
                .lock();
            if graph.disposed {
                return Err(AtomRegistryError::Disposed);
            }
            commit_change(&mut graph, &id, registry.graph.try_clone().map_err(AtomRegistryError::Memory)?)
        }, on_error: std::convert::identity, }; let invalidations = match (self.invalidations).try_clone() { Ok(owner) => owner, Err(error) => return crate::effect_fail! { error: (AtomRegistryError::Memory)(error), }, }; effect! { let __dsl_program = __dsl_program.clone(); let checked_invalidations = (invalidations).try_clone().map_err(AtomRegistryError::Memory); let invalidations = crate::effect_from_result! { once; result: checked_invalidations, }?; let keys = __dsl_program?; {
            effect_map! { program: effect_map_error! { program: invalidations
                .invalidate_keys(keys), map: AtomRegistryError::Invalidation, }, map: |_| (), }
        }? } }, }
    }

    /// Lazily remove the current registration by ID and invalidate its dependents.
    ///
    /// Handles use separate owner-checked removal so an old disposer cannot remove a
    /// replacement. Removal may commit before invalidation publication fails; that
    /// case is reported as `RemovalCommittedWithoutInvalidation`.
    pub fn remove<R: Send + Sync + 'static>(
        &self,
        id: AtomId,
    ) -> Effect<bool, AtomRegistryError, R> {
        self.remove_owned(id, None)
    }
    pub(crate) fn remove_owned<R: Send + Sync + 'static>(
        &self,
        id: AtomId,
        owner: Option<NonZeroU64>,
    ) -> Effect<bool, AtomRegistryError, R> {
        let registry = match (self).try_clone() {
            Ok(owner) => owner,
            Err(error) => return crate::effect_fail! { error: (AtomRegistryError::Memory)(error), },
        };
        effect_uninterruptible! { program: { let __dsl_program = effect_try_sync! { body: move || {
            let mut graph = registry
                .graph
                .lock();
            if graph.disposed {
                return Err(AtomRegistryError::Disposed);
            }
            if owner.as_ref().is_some_and(|owner| {
                graph
                    .nodes
                    .get(&id)
                    .is_none_or(|node| *owner != node.owner)
            }) {
                return Ok(None);
            }
            if !graph.nodes.contains_key(&id) { return Ok(None); }
            let snapshot_owner = registry.graph.try_clone().map_err(AtomRegistryError::Memory)?;
            let affected = affected_atoms(&graph, &id)?;
            let Some(node) = graph.nodes.remove(&id) else { return Err(AtomRegistryError::Missing(id.clone())); };
            for dependent in affected.iter().filter(|candidate| *candidate != &id) {
                if let Some(node) = graph.nodes.get_mut(dependent) {
                    node.invalidated = true;
                }
            }
            for dependency in node.dependencies {
                if let Some(dependents) = graph.dependents.get_mut(&dependency) {
                    dependents.remove(&id);
                }
            }
            if let Some(dependents) = graph.dependents.remove(&id) {
                for dependent in dependents {
                    if let Some(node) = graph.nodes.get_mut(&dependent) {
                        node.dependencies.remove(&id);
                    }
                }
            }
            Ok(Some(AtomChanges::retained(affected, snapshot_owner)))
        }, on_error: std::convert::identity, }; let invalidations = match (self.invalidations).try_clone() { Ok(owner) => owner, Err(error) => return crate::effect_fail! { error: (AtomRegistryError::Memory)(error), }, }; effect! { let __dsl_program = __dsl_program.clone(); let checked_invalidations = (invalidations).try_clone().map_err(AtomRegistryError::Memory); let invalidations = crate::effect_from_result! { once; result: checked_invalidations, }?; let affected = __dsl_program?; affected.map_or_else(
            || effect_sync! { body: || false, },
            |keys| effect_map! { program: effect_map_error! { program: invalidations
                .invalidate_keys(keys), map: AtomRegistryError::RemovalCommittedWithoutInvalidation, }, map: |_| true, },
        )? } }, }
    }

    /// Release owned native state and await its disposal where required.
    ///
    /// # Type parameters
    /// - `R`: Environment type. Bounds: `Send + Sync + 'static`.
    ///
    /// # Parameters
    /// - `mode` (`PubSubShutdown`): Selected behavior for this operation.
    ///
    /// # Returns
    /// Type: `Effect<bool, AtomRegistryError, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub fn dispose<R: Send + Sync + 'static>(
        &self,
        mode: PubSubShutdown,
    ) -> Effect<bool, AtomRegistryError, R> {
        let registry = match (self).try_clone() {
            Ok(owner) => owner,
            Err(error) => return crate::effect_fail! { error: (AtomRegistryError::Memory)(error), },
        };
        {
            let __dsl_program = effect_sync! { body: {
                let registry = match (registry).try_clone() { Ok(owner) => owner, Err(error) => return crate::effect_fail! { error: (AtomRegistryError::Memory)(error), }, };
                move || {
                    let mut graph = registry
                        .graph
                        .lock();
                    if graph.disposed {
                        return false;
                    }
                    graph.disposed = true;
                    graph.nodes.clear();
                    graph.dependents.clear();
                    true
                }
            }, };
            effect! { let __dsl_program = __dsl_program.clone(); let checked_registry = (registry).try_clone().map_err(AtomRegistryError::Memory); let registry = crate::effect_from_result! { once; result: checked_registry, }?; let first = __dsl_program?; {
                if first {
                    effect_map! { program: effect_map_error! { program: registry
                        .invalidations
                        .shutdown(mode), map: AtomRegistryError::Invalidation, }, map: |_| true, }
                } else {
                    effect_sync! { body: || false, }
                }
            }? }
        }
    }
}

///
/// # Parameters
/// - `graph` (`&Graph`): The graph supplied to this operation.
/// - `from` (`&AtomId`): The from supplied to this operation.
/// - `target` (`&AtomId`): The target supplied to this operation.
///
/// # Returns
/// Type: `bool`.
/// Returns whether the requested condition holds.
fn reaches(graph: &Graph, from: &AtomId, target: &AtomId) -> Result<bool, AtomRegistryError> {
    let mut pending = graph.empty_set().map_err(AtomRegistryError::Memory)?;
    let mut visited = graph.empty_set().map_err(AtomRegistryError::Memory)?;
    pending
        .insert(from.clone())
        .map_err(AtomRegistryError::Memory)?;
    while let Some(current) = pending.pop_last() {
        if &current == target {
            return Ok(true);
        }
        if visited
            .insert(current.clone())
            .map_err(AtomRegistryError::Memory)?
            && let Some(node) = graph.nodes.get(&current)
        {
            for dependency in &node.dependencies {
                if !visited.contains(dependency) {
                    pending
                        .insert(dependency.clone())
                        .map_err(AtomRegistryError::Memory)?;
                }
            }
        }
    }
    Ok(false)
}

fn affected_atoms(graph: &Graph, id: &AtomId) -> Result<Set<AtomId>, AtomRegistryError> {
    let mut pending = graph.empty_set().map_err(AtomRegistryError::Memory)?;
    let mut affected = graph.empty_set().map_err(AtomRegistryError::Memory)?;
    pending
        .insert(id.clone())
        .map_err(AtomRegistryError::Memory)?;
    while let Some(current) = pending.pop_last() {
        if affected
            .insert(current.clone())
            .map_err(AtomRegistryError::Memory)?
            && let Some(dependents) = graph.dependents.get(&current)
        {
            for dependent in dependents {
                if !affected.contains(dependent) {
                    pending
                        .insert(dependent.clone())
                        .map_err(AtomRegistryError::Memory)?;
                }
            }
        }
    }
    Ok(affected)
}

struct PreparedChange {
    owner: GraphOwner,
    version: NonZeroU64,
    affected: Set<AtomId>,
}
fn prepare_change(
    graph: &Graph,
    id: &AtomId,
    owner: GraphOwner,
) -> Result<PreparedChange, AtomRegistryError> {
    let version = graph.next_stamp(id)?;
    if !graph.nodes.contains_key(id) {
        return Err(AtomRegistryError::Missing(id.clone()));
    }
    Ok(PreparedChange {
        owner,
        version,
        affected: affected_atoms(graph, id)?,
    })
}
fn apply_change(
    graph: &mut Graph,
    id: &AtomId,
    change: PreparedChange,
) -> Result<AtomChanges, AtomRegistryError> {
    let node = graph
        .nodes
        .get_mut(id)
        .ok_or_else(|| AtomRegistryError::Missing(id.clone()))?;
    node.version = change.version;
    graph.advance_stamp(change.version);
    for dependent in change.affected.iter().filter(|candidate| *candidate != id) {
        if let Some(node) = graph.nodes.get_mut(dependent) {
            node.invalidated = true;
        }
    }
    Ok(AtomChanges::retained(change.affected, change.owner))
}
fn commit_change(
    graph: &mut Graph,
    id: &AtomId,
    owner: GraphOwner,
) -> Result<AtomChanges, AtomRegistryError> {
    let change = prepare_change(graph, id, owner)?;
    apply_change(graph, id, change)
}
