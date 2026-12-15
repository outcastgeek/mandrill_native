//! Fixed dependency identity storage over the scoped cache engine.

use super::{DependencyCacheError, Equal};
use crate::memory::{
    Bytes, FixedVector, MemoryError, PreparedMemory, RegionId, SharedSlot, SlotId, SlotLease,
    SlotPool,
};
use crate::{
    Cache, CacheConfig, CacheKey, CacheLookup, CacheOptions, Effect, HasClock, HasTaskSpawner,
    PreparedCacheCapacity, PreparedCacheIndex, PreparedCacheRefusals, PreparedCacheStorage, Scope,
    SharedValue, cache, effect, effect_map, effect_map_error, effect_try_sync,
};
use std::alloc::Layout;
use std::mem::MaybeUninit;
use std::num::NonZeroUsize;
use std::sync::Arc;

/// Fixed cell holding the dependency identities for one admitted load or replacement.
type DependencySlot<D> = FixedVector<'static, D>;

/// Prepared payload cells bounded independently of the cache index.
pub struct PreparedDependencyPool<D: Send + Sync + 'static> {
    /// Reusable physical cells that admit dependency writers.
    slots: SlotPool<'static, DependencySlot<D>>,
    /// Whether writer overflow is reported as a logical dependency-width violation.
    logical_width: bool,
}
impl<D: Send + Sync + 'static> PreparedDependencyPool<D> {
    /// Region bytes for the slot metadata and inline dependency identities.
    ///
    /// # Errors
    /// Returns a layout or arithmetic error if the slot metadata and selected
    /// number of dependency identities cannot be represented.
    pub fn storage_bytes(slots: usize, identities: usize) -> Result<Bytes, MemoryError> {
        let items = Layout::array::<D>(identities).map_err(|_| MemoryError::InvalidLayout)?;
        SlotPool::<DependencySlot<D>>::storage_bytes(slots)?
            .checked_add(Bytes::new(items.size()).checked_mul(slots)?)
    }

    /// Prepare fixed cells before any loader or cache invocation.
    ///
    /// # Errors
    /// Returns a layout or regional allocation error if the selected dependency
    /// cells and their fixed identity storage cannot be prepared.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        slots: usize,
        identities: usize,
    ) -> Result<Self, MemoryError> {
        let _ = Self::storage_bytes(slots, identities)?;
        let slots = memory.slots(region, slots, |_| {
            FixedVector::prepare(memory.allocator(region)?, identities)
        })?;
        Ok(Self {
            slots,
            logical_width: false,
        })
    }

    /// Select logical dependency-width errors for a returned writer that overflowed.
    #[must_use]
    pub const fn with_logical_width_errors(mut self) -> Self {
        self.logical_width = true;
        self
    }

    /// Acquire an owned writer for explicit replacement or loader output.
    ///
    /// # Errors
    /// Returns the slot-checkout error if no dependency cell can be admitted.
    pub fn try_writer(&self) -> Result<PreparedDependencyWriter<D>, MemoryError> {
        let slot = self.slots.checkout()?;
        let maximum = slot.capacity();
        Ok(PreparedDependencyWriter {
            slot: Some(slot),
            failure: None,
            maximum,
            observed: 0,
        })
    }

    /// Check that a writer's retained slot belongs to the pool selected by this cache.
    fn accepts(&self, writer: &PreparedDependencyWriter<D>) -> bool {
        writer
            .slot
            .as_ref()
            .is_some_and(|slot| slot.belongs_to(&self.slots))
    }
}

/// Unique dependency writer. Dropping an unfinished invocation releases its identities.
pub struct PreparedDependencyWriter<D: Send + Sync + 'static> {
    /// Exclusive dependency cell kept until publication or abandonment.
    slot: Option<SlotLease<'static, DependencySlot<D>>>,
    /// First admission failure recorded even if the writer's caller ignores it.
    failure: Option<MemoryError>,
    /// Physical capacity measured at writer checkout.
    maximum: usize,
    /// Number of attempted identities, including those refused after capacity exhaustion.
    observed: usize,
}
impl<D: Send + Sync + 'static> PreparedDependencyWriter<D> {
    /// Append one identity. An overflow makes publication fail even if ignored by the loader.
    ///
    /// # Errors
    /// Returns the previously recorded failure, `ConstructionUnbound` if the
    /// writer has no cell, or `NoSlot` if its identity capacity is exhausted.
    /// Capacity exhaustion remains recorded so later publication also refuses.
    pub fn push(&mut self, identity: D) -> Result<(), MemoryError> {
        self.observed = self.observed.saturating_add(1);
        if let Some(error) = self.failure {
            return Err(error);
        }
        let slot = self.slot.as_mut().ok_or(MemoryError::ConstructionUnbound)?;
        slot.push(identity).map_err(|_| {
            self.failure = Some(MemoryError::NoSlot);
            MemoryError::NoSlot
        })
    }

    /// Identify the writer's admitted dependency cell, if still retained.
    fn id(&self) -> Option<SlotId> {
        self.slot.as_ref().map(SlotLease::id)
    }

    /// Publish a completed dependency set only if writing succeeded.
    fn finish(mut self) -> Result<PreparedDependencies<D>, MemoryError> {
        if let Some(error) = self.failure {
            return Err(error);
        }
        let slot = self.slot.take().ok_or(MemoryError::ConstructionUnbound)?;
        Ok(PreparedDependencies {
            slot: Some(slot.share()),
        })
    }
}
impl<D: Send + Sync + 'static> Drop for PreparedDependencyWriter<D> {
    /// Clear an unfinished cell before returning its backing.
    fn drop(&mut self) {
        if let Some(slot) = &mut self.slot {
            slot.clear();
        }
    }
}

/// Immutable identities retaining their prepared slot through the last reader.
pub struct PreparedDependencies<D: Send + Sync + 'static> {
    /// Shared dependency cell owned independently of the cache index.
    slot: Option<SharedSlot<'static, DependencySlot<D>>>,
}
impl<D: Send + Sync + 'static> PreparedDependencies<D> {
    /// Read identities without cloning them.
    #[must_use]
    pub fn as_slice(&self) -> &[D] {
        self.slot.as_ref().map_or(&[], |slot| slot.as_slice())
    }

    /// Retain the actual slot independently of cache eviction.
    ///
    /// # Errors
    /// Returns the owner-retention error if the dependency slot cannot be shared.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            slot: self.slot.as_ref().map(SharedSlot::try_clone).transpose()?,
        })
    }
}
impl<D: Send + Sync + 'static> Drop for PreparedDependencies<D> {
    /// Clear identities on final release.
    fn drop(&mut self) {
        if let Some(mut slot) = self.slot.take().and_then(SharedSlot::into_last) {
            slot.clear();
        }
    }
}

/// A cached value and its physically retained dependency identities.
pub struct PreparedDependencyValue<A: Send + 'static, D: Send + Sync + 'static> {
    /// The original shared cache value.
    pub value: SharedValue<A>,
    /// Dependency ownership that may outlive cache membership.
    pub dependencies: PreparedDependencies<D>,
}

/// Selected scoped cache policy for a dependency writer.
pub struct PreparedDependencyPolicy<K, D: Send + Sync + 'static, A: Send + 'static, E> {
    /// Existing equality, retention and failure policy.
    pub config: CacheConfig<K, DependencyCacheError<E>>,
    /// Existing outcome expiry and active producer admission policy.
    pub options: CacheOptions<PreparedDependencyValue<A, D>, DependencyCacheError<E>>,
    /// Application equality used to fence dependency changes.
    pub dependency_equal: Equal<D>,
}

/// Physical indexes for a cache whose loaders write into fixed dependency backing.
pub type PreparedDependencyPayloadIndex<K, D, A, E> =
    PreparedCacheIndex<K, PreparedDependencyValue<A, D>, DependencyCacheError<E>>;
/// Cache whose values retain prepared dependency identities.
type PreparedCache<K, D, A, E> = Cache<K, PreparedDependencyValue<A, D>, DependencyCacheError<E>>;
/// Outcome value paired with its prepared dependency backing.
type RetainedPreparedValue<A, D> = Option<SharedValue<PreparedDependencyValue<A, D>>>;

/// Pool of cells selected for publication of dependency-cache values.
type ValueCells<A> = SlotPool<'static, MaybeUninit<crate::memory::MetadataLock<A>>>;
/// Exclusive cell moved into the cache value once publication succeeds.
type ValueLease<A> = SlotLease<'static, MaybeUninit<crate::memory::MetadataLock<A>>>;

/// Explicit value-publication strategy selected at cache construction time.
enum ValuePublication<A: Send + 'static> {
    /// Ordinary `make` caches share values through `SharedValue::new`.
    Ordinary,
    /// Prepared caches publish exclusively into a pre-reserved regional value cell.
    Prepared(/** Reserved regional value cell. */ ValueLease<A>),
}

impl<A: Send + 'static> ValuePublication<A> {
    /// Publish the loaded value through its admitted storage mode without heap fallback.
    fn publish(self, value: A) -> SharedValue<A> {
        match self {
            Self::Ordinary => SharedValue::new(value),
            Self::Prepared(reservation) => SharedValue::from_reserved(reservation, value),
        }
    }
}

/// Full cache backing plus independent value slots for values cloned from the dependency result.
pub struct PreparedDependencyStorage<
    K: Send + Sync + 'static,
    D: Send + Sync + 'static,
    A: Send + 'static,
    E: Send + 'static,
> {
    /// Prepared cache index retaining the published entries.
    cache: PreparedCacheStorage<K, PreparedDependencyValue<A, D>, DependencyCacheError<E>>,
    /// Value slots bounded independently of dependency slots.
    values: ValueCells<A>,
}
impl<K: Send + Sync + 'static, D: Send + Sync + 'static, A: Send + 'static, E: Send + 'static>
    PreparedDependencyStorage<K, D, A, E>
{
    /// Checked region demand, plus the separately selected dependency writer pool.
    ///
    /// # Errors
    /// Returns a layout or arithmetic error if the cache storage and independent
    /// value-cell demand cannot be represented.
    pub fn storage_bytes(
        cache: PreparedCacheCapacity,
        values: NonZeroUsize,
    ) -> Result<Bytes, MemoryError> {
        PreparedCacheStorage::<K, PreparedDependencyValue<A, D>, DependencyCacheError<E>>::storage_bytes(cache)?
            .checked_add(ValueCells::<A>::storage_bytes(values.get())?)
    }

    /// Provision both the outer cache result and the independently shareable value.
    ///
    /// # Errors
    /// Returns a layout or regional allocation error if the cache backing
    /// or independently shareable value cells cannot be prepared.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        cache: PreparedCacheCapacity,
        values: NonZeroUsize,
    ) -> Result<Self, MemoryError> {
        Self::storage_bytes(cache, values)?;
        Ok(Self {
            cache: PreparedCacheStorage::prepare(memory, region, cache)?,
            values: memory.slots(region, values.get(), |_| Ok(MaybeUninit::uninit()))?,
        })
    }
}

/// Dependency invalidation over the existing scoped cache and fixed dependency cells.
pub struct PreparedDependencyCache<
    K: Send + Sync + 'static,
    D: Send + Sync + 'static,
    A: Send + 'static,
    E: Send + 'static,
> {
    /// Prepared index used for lookup and invalidation.
    cache: PreparedCache<K, D, A, E>,
    /// Dependency cell pool available to loaders and replacements.
    pool: Arc<PreparedDependencyPool<D>>,
    /// Optional preallocated cells for published values.
    values: Option<ValueCells<A>>,
    /// Capacity-refusal mapper for the selected prepared cache contract.
    refusals: Option<PreparedCacheRefusals<DependencyCacheError<E>>>,
    /// Comparison policy for dependency identities.
    equal: Equal<D>,
}
impl<K: Send + Sync + 'static, D: Send + Sync + 'static, A: Send + 'static, E: Send + 'static>
    PreparedDependencyCache<K, D, A, E>
{
    ///
    /// # Errors
    /// Returns the cache owner-retention error if the underlying cache cannot be shared.
    pub fn try_clone(&self) -> Result<Self, crate::memory::MemoryError> {
        Ok(Self {
            cache: self.cache.try_clone()?,
            pool: self.pool.clone(),
            values: self.values.as_ref().map(SlotPool::try_clone).transpose()?,
            refusals: self.refusals.clone(),
            equal: self.equal.clone(),
        })
    }
}

impl<K: Send + Sync + 'static, D: Send + Sync + 'static, A: Send + 'static, E: Send + 'static>
    PreparedDependencyCache<K, D, A, E>
{
    /// Configure a loader that receives an actual dependency writer before invocation.
    /// The returned writer must be the same owned slot. Caller pointees retain their own policy.
    pub fn make<R: HasClock + HasTaskSpawner + Send + Sync + 'static>(
        scope: Scope<SharedValue<DependencyCacheError<E>>>,
        policy: PreparedDependencyPolicy<K, D, A, E>,
        index: PreparedDependencyPayloadIndex<K, D, A, E>,
        pool: Arc<PreparedDependencyPool<D>>,
        load: impl Fn(
            Arc<K>,
            PreparedDependencyWriter<D>,
        ) -> Effect<(A, PreparedDependencyWriter<D>), E, R>
        + Send
        + Sync
        + 'static,
    ) -> Effect<Self, SharedValue<DependencyCacheError<E>>, R> {
        let PreparedDependencyPolicy {
            config,
            options,
            dependency_equal,
        } = policy;
        let load = Self::wrap_loader(pool.clone(), None, |key| Ok(Arc::clone(key)), load);
        let cache = cache! {
            scope: scope,
            config: config,
            options: options,
            prepared_index: index,
            on_capacity: DependencyCacheError::Memory,
            load_shared: load,
        };
        effect_map! {
            program: cache,
            map: move |cache| Self { cache, pool: pool.clone(), values: None, refusals: None, equal: dependency_equal.clone() },
        }
    }

    /// Reserve the cache key and outcome cells. Each loader receives its own
    /// dependency writer after the separate value slot is reserved.
    pub fn make_prepared<R: HasClock + HasTaskSpawner + Send + Sync + 'static>(
        scope: Scope<SharedValue<DependencyCacheError<E>>>,
        policy: PreparedDependencyPolicy<K, D, A, E>,
        storage: PreparedDependencyStorage<K, D, A, E>,
        pool: Arc<PreparedDependencyPool<D>>,
        load: impl Fn(
            CacheKey<K>,
            PreparedDependencyWriter<D>,
        ) -> Effect<(A, PreparedDependencyWriter<D>), E, R>
        + Send
        + Sync
        + 'static,
    ) -> Effect<Self, SharedValue<DependencyCacheError<E>>, R> {
        Self::make_configured(scope, policy, storage, pool, None, false, load)
    }

    /// Use startup-provisioned shared errors for independent admission refusals.
    pub fn make_prepared_with_refusals<R: HasClock + HasTaskSpawner + Send + Sync + 'static>(
        scope: Scope<SharedValue<DependencyCacheError<E>>>,
        policy: PreparedDependencyPolicy<K, D, A, E>,
        storage: PreparedDependencyStorage<K, D, A, E>,
        pool: Arc<PreparedDependencyPool<D>>,
        refusals: PreparedCacheRefusals<DependencyCacheError<E>>,
        load: impl Fn(
            CacheKey<K>,
            PreparedDependencyWriter<D>,
        ) -> Effect<(A, PreparedDependencyWriter<D>), E, R>
        + Send
        + Sync
        + 'static,
    ) -> Effect<Self, SharedValue<DependencyCacheError<E>>, R> {
        Self::make_configured(scope, policy, storage, pool, Some(refusals), false, load)
    }

    /// Prepare independent dependency loads with a drain-only close.
    pub fn make_prepared_independent<R: HasClock + HasTaskSpawner + Send + Sync + 'static>(
        scope: Scope<SharedValue<DependencyCacheError<E>>>,
        policy: PreparedDependencyPolicy<K, D, A, E>,
        storage: PreparedDependencyStorage<K, D, A, E>,
        pool: Arc<PreparedDependencyPool<D>>,
        refusals: PreparedCacheRefusals<DependencyCacheError<E>>,
        load: impl Fn(
            CacheKey<K>,
            PreparedDependencyWriter<D>,
        ) -> Effect<(A, PreparedDependencyWriter<D>), E, R>
        + Send
        + Sync
        + 'static,
    ) -> Effect<Self, SharedValue<DependencyCacheError<E>>, R> {
        Self::make_configured(scope, policy, storage, pool, Some(refusals), true, load)
    }

    /// Construct the cache from explicit index, payload, and refusal policies.
    fn make_configured<R: HasClock + HasTaskSpawner + Send + Sync + 'static>(
        scope: Scope<SharedValue<DependencyCacheError<E>>>,
        policy: PreparedDependencyPolicy<K, D, A, E>,
        storage: PreparedDependencyStorage<K, D, A, E>,
        pool: Arc<PreparedDependencyPool<D>>,
        refusals: Option<PreparedCacheRefusals<DependencyCacheError<E>>>,
        independent: bool,
        load: impl Fn(
            CacheKey<K>,
            PreparedDependencyWriter<D>,
        ) -> Effect<(A, PreparedDependencyWriter<D>), E, R>
        + Send
        + Sync
        + 'static,
    ) -> Effect<Self, SharedValue<DependencyCacheError<E>>, R> {
        let PreparedDependencyPolicy {
            config,
            options,
            dependency_equal,
        } = policy;
        let values = storage.values;
        let loader_values = match values.try_clone() {
            Ok(values) => values,
            Err(error) => {
                return crate::effect_die! { defect: crate::Defect::from(error), };
            }
        };
        let load = Self::wrap_loader(pool.clone(), Some(loader_values), CacheKey::try_clone, load);
        let cache = if let Some(refusals) = refusals.clone() {
            cache! {
                scope: scope, config: config, options: options,
                memory: storage.cache, refusals: refusals, independent: independent, load_shared: load,
            }
        } else {
            cache! {
                scope: scope, config: config, options: options,
                memory: storage.cache, on_capacity: DependencyCacheError::Memory, load_shared: load,
            }
        };
        effect! {
            bind;
            program: cache,
            body: move |cache| match values.try_clone() {
                Ok(values) => {
                    let pool = pool.clone();
                    let refusals = refusals.clone();
                    let equal = dependency_equal.clone();
                    crate::effect_sync! {
                        once;
                        body: move || Self {
                            cache,
                            pool,
                            values: Some(values),
                            refusals,
                            equal,
                        },
                    }
                }
                Err(error) => match refusals.as_ref().map_or_else(
                    || cache.share_expected_error(DependencyCacheError::Memory(error)),
                    |refusals| Ok(refusals.memory(error)),
                ) {
                    Ok(shared) => effect_try_sync! { once; body: move || Err(shared), },
                    Err(memory_error) => {
                        crate::effect_die! { defect: crate::Defect::from(memory_error), }
                    }
                },
            },
        }
    }

    /// Run the loader with prepared dependency storage and require a complete writer before publication.
    fn wrap_loader<Key: Send + Sync + 'static, R: Send + Sync + 'static>(
        pool: Arc<PreparedDependencyPool<D>>,
        values: Option<ValueCells<A>>,
        retain_key: fn(&Key) -> Result<Key, MemoryError>,
        load: impl Fn(
            Key,
            PreparedDependencyWriter<D>,
        ) -> Effect<(A, PreparedDependencyWriter<D>), E, R>
        + Send
        + Sync
        + 'static,
    ) -> impl Fn(Key) -> Effect<PreparedDependencyValue<A, D>, DependencyCacheError<E>, R> {
        let load = Arc::new(load);
        move |key: Key| {
            let load = load.clone();
            let pool = pool.clone();
            let values = values.as_ref().map(SlotPool::try_clone).transpose();
            effect! {
                let pool = pool.clone();
                let selected = pool.clone();
                let load = load.clone();
                let values = values
                    .as_ref()
                    .map(|values| values.as_ref().map(SlotPool::try_clone).transpose())
                    .map_err(|error| *error)
                    .and_then(|value| value);
                let retained = retain_key(&key);
                let (request, writer, reservation) = effect_try_sync! {
                    once; body: move || {
                        let request = retained?;
                        let values = values?;
                        let writer = selected.try_writer()?;
                        let reservation = Self::reserve_value(values.as_ref())?;
                        Ok((request, writer, reservation))
                    },
                    on_error: DependencyCacheError::Memory,
                }?;
                let expected = writer.id();
                let (value, writer) = effect_map_error! {
                    program: load(request, writer),
                    map: DependencyCacheError::Load,
                }?;
                let result = if writer.id() == expected && pool.accepts(&writer) {
                    if pool.logical_width && writer.observed > writer.maximum {
                        Err(DependencyCacheError::DependencyCapacity {
                            maximum: writer.maximum, observed: writer.observed,
                        })
                    } else {
                        writer.finish().map(|dependencies| PreparedDependencyValue {
                            value: reservation.publish(value), dependencies,
                        }).map_err(DependencyCacheError::Memory)
                    }
                } else {
                    Err(DependencyCacheError::Memory(MemoryError::UnsupportedRunContract))
                };
                crate::effect_from_result! { once; result: result, }?
            }
        }
    }

    /// Admit a value publication cell from the optional prepared pool.
    fn reserve_value(values: Option<&ValueCells<A>>) -> Result<ValuePublication<A>, MemoryError> {
        values.map_or_else(
            || Ok(ValuePublication::Ordinary),
            |values| values.checkout().map(ValuePublication::Prepared),
        )
    }

    /// Observe the shared value and its exact retained dependency identities.
    pub fn get<R: Send + Sync + 'static>(
        &self,
        key: K,
    ) -> Effect<SharedValue<PreparedDependencyValue<A, D>>, SharedValue<DependencyCacheError<E>>, R>
    {
        self.cache.get(key)
    }

    /// Observe whether a value was retained, joined or started by this invocation.
    pub fn get_observed<R: Send + Sync + 'static>(
        &self,
        key: K,
    ) -> Effect<CacheLookup<PreparedDependencyValue<A, D>>, SharedValue<DependencyCacheError<E>>, R>
    {
        self.cache.get_observed(key)
    }

    /// Inspect a retained success and its dependency ownership without loading.
    pub fn try_get<R: Send + Sync + 'static>(
        &self,
        key: K,
    ) -> Effect<RetainedPreparedValue<A, D>, SharedValue<DependencyCacheError<E>>, R> {
        self.cache.try_get(key)
    }

    /// Conservatively invalidate pending/failed entries and successes with equal identities.
    pub fn invalidate_dependency<R: Send + Sync + 'static>(
        &self,
        dependency: D,
    ) -> Effect<(), SharedValue<DependencyCacheError<E>>, R> {
        let equal = self.equal.clone();
        self.cache.invalidate_matching(move |_, value, pending| {
            if pending {
                return true;
            }
            let dependencies = value.and_then(|value| {
                value
                    .with(|value| value.dependencies.try_clone())
                    .ok()?
                    .ok()
            });
            dependencies.is_none_or(|dependencies| {
                dependencies
                    .as_slice()
                    .iter()
                    .any(|candidate| equal(candidate, &dependency))
            })
        })
    }

    /// Check out a writer for replacing an entry without moving through a Vec.
    ///
    /// # Errors
    /// Returns the dependency pool's slot-checkout error if no writer cell
    /// can be admitted.
    pub fn try_writer(&self) -> Result<PreparedDependencyWriter<D>, MemoryError> {
        self.pool.try_writer()
    }

    /// Share an exact logical width failure through a prepared error slot.
    /// Exhausted error storage returns the configured refusal or propagates `MemoryError`
    /// without falling back to global-heap `Arc`.
    ///
    /// # Errors
    /// Returns the memory refusal when neither the cache error pool nor a configured
    /// refusal table can share the error.
    pub fn dependency_capacity_error(
        &self,
        maximum: usize,
        observed: usize,
    ) -> Result<SharedValue<DependencyCacheError<E>>, MemoryError> {
        match self
            .cache
            .share_expected_error(DependencyCacheError::DependencyCapacity { maximum, observed })
        {
            Ok(error) => Ok(error),
            Err(error) => self
                .refusals
                .as_ref()
                .map(|refusals| refusals.memory(error))
                .ok_or(error),
        }
    }

    /// Replace one value with its explicitly filled dependency slot.
    pub fn set<R: Send + Sync + 'static>(
        &self,
        key: K,
        value: A,
        writer: PreparedDependencyWriter<D>,
    ) -> Effect<(), SharedValue<DependencyCacheError<E>>, R> {
        let publication = if self.pool.accepts(&writer) {
            Self::reserve_value(self.values.as_ref()).and_then(|reservation| {
                writer.finish().map(|dependencies| PreparedDependencyValue {
                    value: reservation.publish(value),
                    dependencies,
                })
            })
        } else {
            Err(MemoryError::UnsupportedRunContract)
        };
        match publication {
            Ok(publication) => self.cache.set(key, publication),
            Err(error) => match self.refusals.as_ref().map_or_else(
                || {
                    self.cache
                        .share_expected_error(DependencyCacheError::Memory(error))
                },
                |refusals| Ok(refusals.memory(error)),
            ) {
                Ok(error) => effect_try_sync! { once; body: move || Err(error), },
                Err(memory_error) => {
                    crate::effect_die! { defect: crate::Defect::from(memory_error), }
                }
            },
        }
    }

    /// Fence one key and join the old producer.
    pub fn invalidate<R: Send + Sync + 'static>(
        &self,
        key: K,
    ) -> Effect<(), SharedValue<DependencyCacheError<E>>, R> {
        self.cache.invalidate(key)
    }

    /// Clear retained entries and join earlier producers through the same owner.
    pub fn clear<R: Send + Sync + 'static>(
        &self,
    ) -> Effect<(), SharedValue<DependencyCacheError<E>>, R> {
        self.cache.clear()
    }

    /// Stop admission and join scoped producer cleanup.
    pub fn shutdown<R: Send + Sync + 'static>(
        &self,
    ) -> Effect<crate::PoolEndStatus, SharedValue<DependencyCacheError<E>>, R> {
        self.cache.shutdown()
    }
}
