//! Scoped origin-data caches using the existing core engines.
//!
//! Keys must include each tenant/security/culture/representation partition that
//! affects the value. They are typed application identities, never credentials or
//! arbitrary object stringification. This module owns no replacement cache map.

use crate::{WebError, admission::independent};
use crate::{
    effect_die, effect_finalizer, effect_future, effect_map, effect_map_error, effect_sync,
};
use effect::memory::{Bytes, MemoryError, MetadataLock, PreparedMemory, RegionId};
use effect::{
    AdmissionCapacity, AdmissionError, Cache, CacheAdmission, CacheCapacity, CacheConfig, CacheKey,
    CacheLookup, CacheObservation, CacheOptions, CacheTtl, DependencyCache, DependencyCacheError,
    DependencyCachePolicy, Effect, EffectConstruction, Exit, HasClock, HasTaskSpawner,
    PreparedCacheCapacity, PreparedCacheRefusals, PreparedCacheStorage, PreparedDependencyCache,
    PreparedDependencyPolicy, PreparedDependencyPool, PreparedDependencyStorage,
    PreparedDependencyValue, PreparedDependencyWriter, ProviderAdmission, Scope, SharedValue,
    effect,
};
use std::num::NonZeroUsize;
use std::sync::Arc;
use std::time::Duration;

/// Settled value behavior, separate from the maximum number of active loaders.
#[derive(Clone, Copy)]
#[must_use]
pub enum Retention {
    /// Every lookup calls the loader independently under immediate core admission.
    Disabled,
    /// Equivalent active lookups share one loader; settled values are not retained.
    Coalescing,
    /// Retain at most the positive caller-selected number of settled entries.
    Bounded(
        /// Configured positive cache bound.
        NonZeroUsize,
    ),
}
/// Caller-selected optional retention duration; None means no time expiry.
#[derive(Clone, Copy)]
#[must_use]
pub struct Retain {
    /// Explicit value/active-sharing mode.
    mode: Retention,
    /// Elapsed retention measured with the selected environment clock.
    ttl: Option<Duration>,
}
impl Retain {
    /// Reject zero finite retention rather than treating it as an arbitrary quantum.
    ///
    /// # Errors
    /// Returns a configuration error if a selected retention duration is zero.
    pub fn new(mode: Retention, ttl: Option<Duration>) -> Result<Self, WebError> {
        if ttl.is_some_and(|duration| duration.is_zero()) {
            return Err(WebError::Configuration("cache retention duration".into()));
        }
        Ok(Self { mode, ttl })
    }

    /// Settled entry capacity used when budgeting the selected core index.
    #[must_use]
    pub const fn cache_capacity(self) -> CacheCapacity {
        match self.mode {
            Retention::Bounded(maximum) => CacheCapacity::Bounded(maximum),
            Retention::Coalescing | Retention::Disabled => CacheCapacity::NoRetention,
        }
    }
}
/// Explicit active-loader admission using typed capacity failures.
#[must_use]
pub struct LoadAdmission<E> {
    /// Maximum independent producer count; shared waiters consume no extra slot.
    pub maximum: NonZeroUsize,
    /// Application rejection factory; closed/full/overflow are never loader absence.
    pub on_full: Arc<dyn Fn(AdmissionError) -> E + Send + Sync>,
}
impl<E> LoadAdmission<E> {
    /// Select the active-loader bound and the callback for admission failures.
    pub fn new(
        maximum: NonZeroUsize,
        on_full: impl Fn(AdmissionError) -> E + Send + Sync + 'static,
    ) -> Self {
        Self {
            maximum,
            on_full: Arc::new(on_full),
        }
    }
}
impl<E> Clone for LoadAdmission<E> {
    /// Share only the immutable rejection callback and count bound.
    fn clone(&self) -> Self {
        Self {
            maximum: self.maximum,
            on_full: self.on_full.clone(),
        }
    }
}
/// Actual engine selection: either core cache ownership or core admission only.
enum Origin<
    K: Send + Sync + 'static,
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
> {
    /// Reuse the existing shared-load/retained engine.
    Cached(Cache<K, A, E>),
    /// Core prepared cache paired with its regional recipe construction authority.
    Prepared {
        /// Prepared core cache handle retaining regional index and payload ownership.
        cache: Cache<K, A, E>,
        /// Whether disabled retention runs independent loads without retaining settled values.
        independent: bool,
        /// Regional construction authority for prepared read-through operations.
        storage: EffectConstruction<R, SharedValue<E>>,
    },
    /// No cache state is kept; each call owns its loader and core permit.
    Disabled {
        /// Core producer admission and drain owner.
        owner: ProviderAdmission,
        /// Caller selected loader; R remains the runtime boundary.
        load: Arc<dyn Fn(Arc<K>) -> Effect<A, E, R> + Send + Sync>,
        /// Explicit typed capacity mapping.
        on_full: Arc<dyn Fn(AdmissionError) -> E + Send + Sync>,
    },
}
impl<K: Send + Sync + 'static, A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static>
    Origin<K, A, E, R>
{
    /// Retain the same core cache or admission ownership without heap wrappers.
    fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(match self {
            Self::Cached(cache) => Self::Cached(cache.try_clone()?),
            Self::Prepared {
                cache,
                independent,
                storage,
            } => Self::Prepared {
                cache: cache.try_clone()?,
                independent: *independent,
                storage: storage.try_clone()?,
            },
            Self::Disabled {
                owner,
                load,
                on_full,
            } => Self::Disabled {
                owner: owner.try_clone()?,
                load: load.clone(),
                on_full: on_full.clone(),
            },
        })
    }
}
/// Scoped read-through handle. Payloads are shared by the core cache or freshly
/// owned by independent calls; no blanket K/A/E Clone requirement is added.
#[must_use]
pub struct ReadThrough<
    K: Send + Sync + 'static,
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
> {
    /// One selected owner; fallible handle clones preserve that identity without extra heap indirection.
    origin: Origin<K, A, E, R>,
}
impl<K: Send + Sync + 'static, A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static>
    ReadThrough<K, A, E, R>
{
    /// Share service ownership without duplicating keys, values or errors.
    ///
    /// # Errors
    /// Returns the actual memory refusal if cache, admission, or recipe storage ownership cannot be retained.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            origin: self.origin.try_clone()?,
        })
    }
}
impl<
    K: Send + Sync + 'static,
    A: Send + 'static,
    E: Send + 'static,
    R: HasClock + HasTaskSpawner + Send + Sync + 'static,
> ReadThrough<K, A, E, R>
{
    /// Lazily acquire the selected core owner in `scope`. Inline loaders receive an
    /// Arc of the existing key so deferred binds cannot escape a temporary borrow.
    pub fn scoped(
        scope: Scope<SharedValue<E>>,
        keys: impl Fn(&K, &K) -> bool + Send + Sync + 'static,
        retain: Retain,
        admission: LoadAdmission<E>,
        cache_failures: impl Fn(&E) -> bool + Send + Sync + 'static,
        loader: impl Fn(Arc<K>) -> Effect<A, E, R> + Send + Sync + 'static,
    ) -> Effect<Self, SharedValue<E>, R> {
        match retain.mode {
            Retention::Disabled => {
                let loader: Arc<dyn Fn(Arc<K>) -> Effect<A, E, R> + Send + Sync> = Arc::new(loader);
                let maximum = admission.maximum;
                let on_full = admission.on_full;
                effect! {
                    let scope = scope.try_clone();
                    let loader = loader.clone();
                    let on_full = on_full.clone();
                    let scope = crate::admission::retained(scope)?;
                    let owner = effect_sync! {
                        body { ProviderAdmission::new(AdmissionCapacity::Bounded(maximum)) },
                    }?;
                    let release_owner = crate::admission::retained(owner.try_clone())?;
                    effect_finalizer! {
                        scope: scope,
                        program: effect! {
                            bind;
                            program: effect_future! {
                                once;
                                body: move |_| async move {
                                    match release_owner.stop_owned().wait().await {
                                        Ok(()) => Exit::Success(()),
                                        Err(error) => Exit::Die(effect::Defect::from(error)),
                                    }
                                },
                            },
                            body: move |outcome| effect! { from_exit_once; exit: outcome, },
                        },
                    }?;
                    Self {
                        origin: Origin::Disabled {
                            owner, load: loader, on_full,
                        },
                    }
                }
            }
            Retention::Coalescing | Retention::Bounded(_) => {
                let capacity = match retain.mode {
                    Retention::Bounded(maximum) => CacheCapacity::Bounded(maximum),
                    Retention::Coalescing | Retention::Disabled => CacheCapacity::NoRetention,
                };
                let on_full = admission.on_full.clone();
                let cache = effect::cache! {
                    scope: scope,
                    config: CacheConfig {
                        equal: Arc::new(keys),
                        ttl: retain.ttl,
                        capacity,
                        cache_failure: Arc::new(cache_failures),
                    },
                    options: CacheOptions {
                        ttl: CacheTtl::Fixed(retain.ttl),
                        admission: CacheAdmission::Bounded {
                            maximum: admission.maximum,
                            capacity_error: Arc::new(move || on_full(AdmissionError::Full)),
                        },
                    },
                    load_shared: loader,
                };
                effect_map! {
                    program: cache,
                    map: |cache| Self { origin: Origin::Cached(cache) },
                }
            }
        }
    }

    /// Acquire the selected retained, coalescing or independent cache using startup backing
    /// and regional construction storage.
    #[allow(clippy::too_many_arguments)] // Cache policy, callbacks, storage, and construction roles are independent.
    pub fn scoped_prepared(
        storage: &EffectConstruction<R, SharedValue<E>>,
        scope: Scope<SharedValue<E>>,
        keys: impl Fn(&K, &K) -> bool + Send + Sync + 'static,
        retain: Retain,
        admission: LoadAdmission<E>,
        (memory, refusals): (PreparedCacheStorage<K, A, E>, PreparedCacheRefusals<E>),
        cache_failures: impl Fn(&E) -> bool + Send + Sync + 'static,
        loader: impl Fn(CacheKey<K>) -> Effect<A, E, R> + Send + Sync + 'static,
    ) -> Effect<Self, SharedValue<E>, R> {
        let (owner_storage, body_storage) =
            match (|| Ok::<_, MemoryError>((storage.try_clone()?, storage.try_clone()?)))() {
                Ok(owners) => owners,
                Err(error) => return Effect::construction_refused(storage, error),
            };
        let independent = matches!(retain.mode, Retention::Disabled);
        let cache = effect::cache! {
            scope: scope,
            config: CacheConfig {
                equal: Arc::new(keys),
                ttl: retain.ttl,
                capacity: retain.cache_capacity(),
                cache_failure: Arc::new(cache_failures),
            },
            options: CacheOptions {
                ttl: CacheTtl::Fixed(retain.ttl),
                admission: CacheAdmission::Bounded {
                    maximum: admission.maximum,
                    capacity_error: Arc::new(move || (admission.on_full)(AdmissionError::Full)),
                },
            },
            memory: memory,
            refusals: refusals,
            independent: independent,
            load_shared: loader,
        };
        effect! {
            bind;
            storage: storage,
            program: cache,
            body: move |cache| match owner_storage.try_clone() {
                Ok(construction) => effect::effect_from_result! {
                    once;
                    storage: &body_storage,
                    result: Ok(Self {
                        origin: Origin::Prepared {
                            cache,
                            independent,
                            storage: construction,
                        },
                    }),
                },
                Err(error) => Effect::construction_refused(&body_storage, error),
            },
        }
    }
    /// Get/load one key and atomically classify its selected acquisition path.
    pub fn get_observed(&self, key: K) -> Effect<CacheLookup<A>, SharedValue<E>, R> {
        match &self.origin {
            Origin::Cached(cache) | Origin::Prepared { cache, .. } => {
                effect::cache! { cache: cache, get_observed: key, }
            }
            Origin::Disabled {
                owner,
                load,
                on_full,
            } => {
                let key = Arc::new(key);
                let load = load.clone();
                let on_full = on_full.clone();
                effect_map! {
                    program: effect_map_error! {
                    program: independent(
                    owner,
                    move || load(key.clone()),
                    move |error| on_full(error),
                ), map: SharedValue::new, }, map: |value| CacheLookup {
                    value: SharedValue::new(value),
                    observation: CacheObservation::Loaded,
                }, }
            }
        }
    }
    /// Return the shared value without copying its application payload.
    pub fn get(&self, key: K) -> Effect<SharedValue<A>, SharedValue<E>, R> {
        match &self.origin {
            Origin::Cached(cache) | Origin::Prepared { cache, .. } => {
                effect::cache! { cache: cache, get: key, }
            }
            Origin::Disabled { .. } => {
                effect_map! { program: self.get_observed(key), map: |lookup| lookup.value, }
            }
        }
    }
    /// Project a borrowed cache payload while the core shared owner is retained.
    /// References cannot escape the callback; poisoning remains an Effect defect.
    pub fn project<B: Send + 'static>(
        &self,
        key: K,
        inspect: impl Fn(&A) -> B + Send + Sync + 'static,
    ) -> Effect<B, SharedValue<E>, R> {
        if let Origin::Prepared { storage, .. } = &self.origin {
            let (inspect, body_storage) = match (|| {
                Ok::<_, MemoryError>((storage.capture(inspect)?, storage.try_clone()?))
            })() {
                Ok(owners) => owners,
                Err(error) => return Effect::construction_refused(storage, error),
            };
            return effect! {
                bind;
                storage: storage,
                program: self.get(key),
                body: move |value| match value.with(inspect.value()) {
                    Ok(value) => effect::effect_from_result! {
                        once;
                        storage: &body_storage,
                        result: Ok(value),
                    },
                    Err(defect) => effect_die! { storage: &body_storage, defect: defect, },
                },
            };
        }
        effect! {
            bind;
            program: self.get(key),
            body: move |value| match value.with(&inspect) {
                Ok(value) => effect::effect_from_result! { once; result: Ok(value), },
                Err(defect) => effect_die! { defect: defect, },
            },
        }
    }
    /// Read a retained success only. Disabled/coalescing policies have no settled value.
    pub fn try_get(&self, key: K) -> Effect<Option<SharedValue<A>>, SharedValue<E>, R> {
        match &self.origin {
            Origin::Cached(cache)
            | Origin::Prepared {
                cache,
                independent: false,
                ..
            } => effect::cache! { cache: cache, try_get: key, },
            Origin::Prepared {
                independent: true,
                storage,
                ..
            } => effect_sync! { storage: storage, body { None }, },
            Origin::Disabled { .. } => effect_sync! { body { None }, },
        }
    }
    /// Fence and join any earlier core producer for this key. Disabled calls are
    /// independent and have no retained association to invalidate.
    pub fn invalidate(&self, key: K) -> Effect<(), SharedValue<E>, R> {
        match &self.origin {
            Origin::Cached(cache)
            | Origin::Prepared {
                cache,
                independent: false,
                ..
            } => effect::cache! { cache: cache, invalidate: key, },
            Origin::Prepared {
                independent: true,
                storage,
                ..
            } => effect_sync! { storage: storage, body { () }, },
            Origin::Disabled { .. } => effect_sync! { body { () }, },
        }
    }
    /// Replace through the same core owner; disabled mode deliberately retains nothing.
    pub fn set(&self, key: K, value: A) -> Effect<(), SharedValue<E>, R> {
        match &self.origin {
            Origin::Cached(cache)
            | Origin::Prepared {
                cache,
                independent: false,
                ..
            } => effect::cache! { cache: cache, set: key, value: value, },
            Origin::Prepared {
                independent: true,
                storage,
                ..
            } => effect_sync! { once; storage: storage, body: move || { drop(value); }, },
            Origin::Disabled { .. } => {
                effect_map! { program: effect::effect_from_result! { once; result: Ok(value), }, map: |_| (), }
            }
        }
    }
    /// Fence/join all active core cache producers and remove retained entries.
    pub fn clear(&self) -> Effect<(), SharedValue<E>, R> {
        match &self.origin {
            Origin::Cached(cache)
            | Origin::Prepared {
                cache,
                independent: false,
                ..
            } => effect::cache! { cache: cache, clear: (), },
            Origin::Prepared {
                independent: true,
                storage,
                ..
            } => effect_sync! { storage: storage, body { () }, },
            Origin::Disabled { .. } => effect_sync! { body { () }, },
        }
    }
    /// Close and join the selected core owner. No native task is detached on drop.
    pub fn shutdown(&self) -> Effect<(), SharedValue<E>, R> {
        match &self.origin {
            Origin::Cached(cache) => {
                effect_map! { program: effect::cache! { cache: cache, shutdown: (), }, map: |_| (), }
            }
            Origin::Prepared { cache, storage, .. } => {
                effect_map! {
                    storage: storage,
                    program: effect::cache! { cache: cache, shutdown: (), },
                    map: |_| (),
                }
            }
            Origin::Disabled { owner, .. } => {
                let owner = match owner.try_clone() {
                    Ok(owner) => owner,
                    Err(error) => return effect_die! { defect: effect::Defect::from(error), },
                };
                effect_future! {
                    exit_with_context; body: move |_, _| {
                    let drain = owner.stop();
                    async move {
                        match drain {
                            Ok(drain) => match drain.wait().await {
                                Ok(()) => Exit::Success(()),
                                Err(error) => Exit::Die(effect::Defect::from(error)),
                            },
                            Err(error) => Exit::Die(effect::Defect::from(error)),
                        }
                    }
                }, }
            }
        }
    }
}
/// Shared loader description; each invocation retains its key owner and returns
/// owned value/dependency payloads through the caller's original E and R.
type DependencyLoader<K, D, A, E, R> =
    Arc<dyn Fn(Arc<K>) -> Effect<(A, Vec<D>), E, R> + Send + Sync>;

/// Selected region backing for a dependency read-through and its finite writers.
pub struct PreparedDependentReadThroughStorage<
    K: Send + Sync + 'static,
    D: Send + Sync + 'static,
    A: Send + 'static,
    E: Send + 'static,
> {
    /// Existing core prepared dependency cache or its physical storage description.
    cache: PreparedDependencyStorage<K, D, A, E>,
    /// Prepared dependency-identity writer slots admitted before selection without heap wrappers.
    writers: PreparedDependencyPool<D>,
    /// Explicit maximum membership identities allowed for one loaded entry.
    maximum_dependencies: NonZeroUsize,
}

impl<K: Send + Sync + 'static, D: Send + Sync + 'static, A: Send + 'static, E: Send + 'static>
    PreparedDependentReadThroughStorage<K, D, A, E>
{
    /// Region bytes for cache records, values, and retained dependency identities.
    ///
    /// # Errors
    /// Returns the actual layout or arithmetic refusal for cache, dependency values, or writer backing.
    pub fn storage_bytes(
        cache: PreparedCacheCapacity,
        values: NonZeroUsize,
        writers: NonZeroUsize,
        maximum_dependencies: NonZeroUsize,
    ) -> Result<Bytes, MemoryError> {
        PreparedDependencyStorage::<K, D, A, E>::storage_bytes(cache, values)?.checked_add(
            PreparedDependencyPool::<D>::storage_bytes(writers.get(), maximum_dependencies.get())?,
        )
    }

    /// Reserve storage before Web startup begins accepting requests.
    ///
    /// # Errors
    /// Returns the actual layout, arithmetic, or regional allocation refusal while provisioning the cache.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        cache: PreparedCacheCapacity,
        values: NonZeroUsize,
        writers: NonZeroUsize,
        maximum_dependencies: NonZeroUsize,
    ) -> Result<Self, MemoryError> {
        let _ = Self::storage_bytes(cache, values, writers, maximum_dependencies)?;
        Ok(Self {
            cache: PreparedDependencyStorage::prepare(memory, region, cache, values)?,
            writers: PreparedDependencyPool::prepare(
                memory,
                region,
                writers.get(),
                maximum_dependencies.get(),
            )?
            .with_logical_width_errors(),
            maximum_dependencies,
        })
    }
}

/// Core dependency owner or deliberately independent disabled origin loads.
enum DependentOrigin<
    K: Send + Sync + 'static,
    D: Send + Sync + 'static,
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
> {
    /// Existing cache/dependency index owns all coalescing/retained associations.
    Core(DependencyCache<K, D, A, E>),
    Prepared {
        /// Existing core prepared dependency cache or its physical storage description.
        cache: PreparedDependencyCache<K, D, A, E>,
        /// Whether loader execution uses independently selected admission.
        independent: bool,
        /// Explicit maximum membership identities allowed for one loaded entry.
        maximum_dependencies: NonZeroUsize,
        /// Prepared shared dependency-cache failure values for admission refusal.
        refusals: PreparedCacheRefusals<DependencyCacheError<E>>,
        /// Regional recipe construction authority for prepared dependency-cache operations.
        storage: EffectConstruction<R, SharedValue<DependencyCacheError<E>>>,
    },
    /// Independent producers retain no dependency metadata or settled values.
    Disabled {
        /// Core active-loader reservation/drain capability.
        owner: ProviderAdmission,
        /// Original selected loader; each invocation owns its returned identities.
        load: DependencyLoader<K, D, A, E, R>,
        /// Explicit typed admission failure callback.
        on_full: Arc<dyn Fn(AdmissionError) -> E + Send + Sync>,
        /// Positive dependency width checked even when associations are not retained.
        maximum_dependencies: NonZeroUsize,
    },
}
impl<
    K: Send + Sync + 'static,
    D: Send + Sync + 'static,
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
> DependentOrigin<K, D, A, E, R>
{
    /// Retain the same dependency cache or admission ownership without heap wrappers.
    fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(match self {
            Self::Core(cache) => Self::Core(cache.try_clone()?),
            Self::Prepared {
                cache,
                independent,
                maximum_dependencies,
                refusals,
                storage,
            } => Self::Prepared {
                cache: cache.try_clone()?,
                independent: *independent,
                maximum_dependencies: *maximum_dependencies,
                refusals: refusals.clone(),
                storage: storage.try_clone()?,
            },
            Self::Disabled {
                owner,
                load,
                on_full,
                maximum_dependencies,
            } => Self::Disabled {
                owner: owner.try_clone()?,
                load: load.clone(),
                on_full: on_full.clone(),
                maximum_dependencies: *maximum_dependencies,
            },
        })
    }
}
/// Dependency read-through delegates active-load fencing and retained metadata to
/// the core owner. Disabled mode is independent core admission, never a fake index.
#[must_use]
pub struct DependentReadThrough<
    K: Send + Sync + 'static,
    D: Send + Sync + 'static,
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
> {
    /// Selected owner retained directly without an extra heap wrapper.
    origin: DependentOrigin<K, D, A, E, R>,
    /// Selected caller injection for core active-capacity decisions, never backend failures.
    admission_error: Arc<dyn Fn(AdmissionError) -> E + Send + Sync>,
}
impl<
    K: Send + Sync + 'static,
    D: Send + Sync + 'static,
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
> DependentReadThrough<K, D, A, E, R>
{
    /// Share existing service ownership without acquiring new producer work.
    ///
    /// # Errors
    /// Returns the actual memory refusal if cache, admission, or recipe storage ownership cannot be retained.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            origin: self.origin.try_clone()?,
            admission_error: self.admission_error.clone(),
        })
    }
}
impl<
    K: Send + Sync + 'static,
    D: Send + Sync + 'static,
    A: Send + 'static,
    E: Send + 'static,
    R: HasClock + HasTaskSpawner + Send + Sync + 'static,
> DependentReadThrough<K, D, A, E, R>
{
    /// Acquire the actual core retained/coalescing owner or explicit independent
    /// disabled mode. Loaders must include empty collection membership identities.
    /// `callbacks` contains key equality, dependency equality and failure retention,
    /// in that order; each callback retains its original type and ownership.
    pub fn scoped(
        scope: Scope<SharedValue<DependencyCacheError<E>>>,
        retain: Retain,
        admission: LoadAdmission<E>,
        maximum_dependencies: NonZeroUsize,
        callbacks: (
            impl Fn(&K, &K) -> bool + Send + Sync + 'static,
            impl Fn(&D, &D) -> bool + Send + Sync + 'static,
            impl Fn(&E) -> bool + Send + Sync + 'static,
        ),
        loader: impl Fn(Arc<K>) -> Effect<(A, Vec<D>), E, R> + Send + Sync + 'static,
    ) -> Effect<Self, SharedValue<DependencyCacheError<E>>, R> {
        let (keys, dependencies, cache_failures) = callbacks;
        let admission_error = admission.on_full.clone();
        match retain.mode {
            Retention::Bounded(retention) => effect_map! {
                program: effect::dependency_cache! {
                    scope: scope,
                    policy: DependencyCachePolicy {
                        retention,
                        maximum_active: admission.maximum,
                        maximum_dependencies,
                        key_equal: Arc::new(keys),
                        dependency_equal: Arc::new(dependencies),
                        cache_failure: Arc::new(cache_failures),
                        ttl: CacheTtl::Fixed(retain.ttl),
                    },
                    load_shared: loader,
                },
                map: move |cache| Self {
                    origin: DependentOrigin::Core(cache),
                    admission_error: admission_error.clone(),
                },
            },
            Retention::Coalescing => effect_map! {
                program: effect::dependency_cache! {
                    scope: scope,
                    coalescing: effect::DependencyCacheCoalescingPolicy {
                        maximum_active: admission.maximum,
                        maximum_dependencies,
                        key_equal: Arc::new(keys),
                        dependency_equal: Arc::new(dependencies),
                    },
                    load_shared: loader,
                },
                map: move |cache| Self {
                    origin: DependentOrigin::Core(cache),
                    admission_error: admission_error.clone(),
                },
            },
            Retention::Disabled => {
                let loader: DependencyLoader<K, D, A, E, R> = Arc::new(loader);
                let maximum = admission.maximum;
                let on_full = admission.on_full;
                effect! {
                    let scope = scope.try_clone();
                    let loader = loader.clone();
                    let on_full = on_full.clone();
                    let admission_error = admission_error.clone();
                    let scope = crate::admission::retained(scope)?;
                    let owner = effect_sync! {
                        body { ProviderAdmission::new(AdmissionCapacity::Bounded(maximum)) },
                    }?;
                    let release_owner = crate::admission::retained(owner.try_clone())?;
                    effect_finalizer! {
                        scope: scope,
                        program: effect! {
                            bind;
                            program: effect_future! {
                                once;
                                body: move |_| async move {
                                    match release_owner.stop_owned().wait().await {
                                        Ok(()) => Exit::Success(()),
                                        Err(error) => Exit::Die(effect::Defect::from(error)),
                                    }
                                },
                            },
                            body: move |outcome| effect! { from_exit_once; exit: outcome, },
                        },
                    }?;
                    Self {
                        origin: DependentOrigin::Disabled {
                            owner, load: loader, on_full, maximum_dependencies,
                        },
                        admission_error,
                    }
                }
            }
        }
    }
    /// Select dependency membership from a loaded value while borrowing the original
    /// key/value owners. Empty result collections still require an explicit membership
    /// identity from the callback. This composes over the same core loader/index.
    /// `callbacks` contains key equality, dependency equality and failure retention,
    /// in the same order as [`Self::scoped`].
    pub fn scoped_by(
        scope: Scope<SharedValue<DependencyCacheError<E>>>,
        retain: Retain,
        admission: LoadAdmission<E>,
        maximum_dependencies: NonZeroUsize,
        callbacks: (
            impl Fn(&K, &K) -> bool + Send + Sync + 'static,
            impl Fn(&D, &D) -> bool + Send + Sync + 'static,
            impl Fn(&E) -> bool + Send + Sync + 'static,
        ),
        loader: impl Fn(Arc<K>) -> Effect<A, E, R> + Send + Sync + 'static,
        select_dependencies: impl Fn(&K, &A) -> Vec<D> + Send + Sync + 'static,
    ) -> Effect<Self, SharedValue<DependencyCacheError<E>>, R> {
        let select = Arc::new(select_dependencies);
        Self::scoped(
            scope,
            retain,
            admission,
            maximum_dependencies,
            callbacks,
            move |key| {
                let selection_key = key.clone();
                let select = select.clone();
                effect_map! {
                    program: loader(key),
                    map: move |value| {
                        let dependencies = select(&selection_key, &value);
                        (value, dependencies)
                    },
                }
            },
        )
    }

    /// Acquire the selected cache and pass its reserved dependency writer to each loader.
    /// The writer must be returned with the value so the exact written identities can be retained.
    #[allow(clippy::too_many_arguments)] // Policy, callbacks, storage, and construction roles are independent.
    pub fn scoped_prepared(
        storage: &EffectConstruction<R, SharedValue<DependencyCacheError<E>>>,
        scope: Scope<SharedValue<DependencyCacheError<E>>>,
        retain: Retain,
        admission: LoadAdmission<E>,
        maximum_dependencies: NonZeroUsize,
        callbacks: (
            impl Fn(&K, &K) -> bool + Send + Sync + 'static,
            impl Fn(&D, &D) -> bool + Send + Sync + 'static,
            impl Fn(&E) -> bool + Send + Sync + 'static,
        ),
        (memory, refusals): (
            PreparedDependentReadThroughStorage<K, D, A, E>,
            PreparedCacheRefusals<DependencyCacheError<E>>,
        ),
        loader: impl Fn(
            CacheKey<K>,
            PreparedDependencyWriter<D>,
        ) -> Effect<(A, PreparedDependencyWriter<D>), E, R>
        + Send
        + Sync
        + 'static,
    ) -> Effect<Self, SharedValue<DependencyCacheError<E>>, R> {
        let independent = matches!(retain.mode, Retention::Disabled);
        if memory.maximum_dependencies != maximum_dependencies {
            return effect::effect_from_result! {
                once;
                storage: storage,
                result: Err(refusals.memory(MemoryError::UnsupportedRunContract)),
            };
        }
        let (owner_storage, body_storage) =
            match (|| Ok::<_, MemoryError>((storage.try_clone()?, storage.try_clone()?)))() {
                Ok(owners) => owners,
                Err(error) => return Effect::construction_refused(storage, error),
            };
        let admission_error = admission.on_full.clone();
        let policy = prepared_dependency_policy(retain, admission, callbacks);
        // Core `effect::PreparedDependencyCache` currently requires `Arc<PreparedDependencyPool<D>>`.
        let writers = Arc::new(memory.writers);
        let cache = if independent {
            PreparedDependencyCache::make_prepared_independent(
                scope,
                policy,
                memory.cache,
                writers,
                refusals.clone(),
                loader,
            )
        } else {
            PreparedDependencyCache::make_prepared_with_refusals(
                scope,
                policy,
                memory.cache,
                writers,
                refusals.clone(),
                loader,
            )
        };
        effect! {
            bind;
            storage: storage,
            program: cache,
            body: move |cache| match owner_storage.try_clone() {
                Ok(construction) => effect::effect_from_result! {
                    once;
                    storage: &body_storage,
                    result: Ok(Self {
                        origin: DependentOrigin::Prepared {
                            cache,
                            independent,
                            maximum_dependencies,
                            refusals: refusals.clone(),
                            storage: construction,
                        },
                        admission_error: admission_error.clone(),
                    }),
                },
                Err(error) => Effect::construction_refused(&body_storage, error),
            },
        }
    }

    /// Select dependencies from a borrowed successful value while retaining the
    /// resulting identities in the reserved writer. Selector-owned Vec backing
    /// remains with the callback until the identities move into the writer.
    #[allow(clippy::too_many_arguments, clippy::type_complexity)] // Policy, callbacks, storage, and construction roles are independent.
    pub fn scoped_prepared_by(
        (storage, loader_storage): (
            &EffectConstruction<R, SharedValue<DependencyCacheError<E>>>,
            &EffectConstruction<R, E>,
        ),
        scope: Scope<SharedValue<DependencyCacheError<E>>>,
        retain: Retain,
        admission: LoadAdmission<E>,
        maximum_dependencies: NonZeroUsize,
        callbacks: (
            impl Fn(&K, &K) -> bool + Send + Sync + 'static,
            impl Fn(&D, &D) -> bool + Send + Sync + 'static,
            impl Fn(&E) -> bool + Send + Sync + 'static,
        ),
        prepared: (
            PreparedDependentReadThroughStorage<K, D, A, E>,
            PreparedCacheRefusals<DependencyCacheError<E>>,
        ),
        (loader, select): (
            impl Fn(CacheKey<K>) -> Effect<A, E, R> + Send + Sync + 'static,
            impl Fn(&K, &A) -> Vec<D> + Send + Sync + 'static,
        ),
    ) -> Effect<Self, SharedValue<DependencyCacheError<E>>, R> {
        let (select, retained_loader_storage) = match (|| {
            Ok::<_, MemoryError>((loader_storage.capture(select)?, loader_storage.try_clone()?))
        })() {
            Ok(owners) => owners,
            Err(error) => return Effect::construction_refused(storage, error),
        };
        Self::scoped_prepared(
            storage,
            scope,
            retain,
            admission,
            maximum_dependencies,
            callbacks,
            prepared,
            move |key, writer| {
                let (bind_storage, body_storage, select) = match (|| {
                    Ok::<_, MemoryError>((
                        retained_loader_storage.try_clone()?,
                        retained_loader_storage.try_clone()?,
                        select.try_clone()?,
                    ))
                })() {
                    Ok(owners) => owners,
                    Err(error) => {
                        return Effect::construction_refused(&retained_loader_storage, error);
                    }
                };
                let load_key = match key.try_clone() {
                    Ok(key) => key,
                    Err(error) => {
                        return effect_die! {
                            storage: &bind_storage,
                            defect: effect::Defect::from(error),
                        };
                    }
                };
                let state = MetadataLock::new(Some((writer, key)));
                effect! {
                    bind;
                    storage: &bind_storage,
                    program: loader(load_key),
                    body: move |value| {
                        let Some((mut writer, key)) = state.with(Option::take) else {
                            return effect_die! {
                                storage: &body_storage,
                                defect: effect::Defect::from(effect::LibraryDefect::SyncCallbackConsumed),
                            };
                        };
                        let select = match select.try_clone() {
                            Ok(select) => select,
                            Err(error) => return Effect::construction_refused(&body_storage, error),
                        };
                        effect_sync! {
                            once;
                            storage: &body_storage,
                            body: move || {
                                for dependency in (select.value())(&key, &value) {
                                    let _ = writer.push(dependency);
                                }
                                (value, writer)
                            },
                        }
                    },
                }
            },
        )
    }
    /// Acquire a value and its atomic core Loaded/Shared/Retained classification.
    pub fn get_observed(
        &self,
        key: K,
    ) -> Effect<CacheLookup<A>, SharedValue<DependencyCacheError<E>>, R> {
        match &self.origin {
            DependentOrigin::Core(cache) => {
                let injection = self.admission_error.clone();
                effect_map_error! {
                    program: effect::cache! { cache: cache, get_observed: key, }, map: move |error| {
                    if error
                        .with(|error| matches!(error, DependencyCacheError::ActiveCapacity { .. }))
                        .is_ok_and(|capacity| capacity)
                    {
                        SharedValue::new(DependencyCacheError::Load(injection(
                            AdmissionError::Full,
                        )))
                    } else {
                        error
                    }
                }, }
            }
            DependentOrigin::Prepared { cache, storage, .. } => {
                let body_storage = match storage.try_clone() {
                    Ok(storage) => storage,
                    Err(error) => return Effect::construction_refused(storage, error),
                };
                effect! {
                    bind;
                    storage: storage,
                    program: effect::cache! { cache: cache, get_observed: key, },
                    body: move |lookup: CacheLookup<PreparedDependencyValue<A, D>>| {
                        match lookup
                            .value
                            .with(|value| value.value.try_clone())
                            .and_then(|value| value.map_err(effect::Defect::from))
                        {
                            Ok(value) => effect_sync! {
                                once;
                                storage: &body_storage,
                                body: move || CacheLookup { value, observation: lookup.observation },
                            },
                            Err(defect) => effect_die! { storage: &body_storage, defect: defect, },
                        }
                    },
                }
            }
            DependentOrigin::Disabled {
                owner,
                load,
                on_full,
                maximum_dependencies,
            } => {
                let key = Arc::new(key);
                let load = load.clone();
                let on_full = on_full.clone();
                let maximum = *maximum_dependencies;
                effect_map_error! {
                    program: effect! {
                        bind;
                        program: effect_map_error! {
                            program: independent(
                                owner,
                                move || load(key.clone()),
                                move |error| on_full(error),
                            ),
                            map: DependencyCacheError::Load,
                        },
                        body: move |(value, dependencies)| {
                            if dependencies.len() > maximum.get() {
                                effect::effect_from_result! {
                                    once;
                                    result: Err(DependencyCacheError::DependencyCapacity {
                                        maximum: maximum.get(),
                                        observed: dependencies.len(),
                                    }),
                                }
                            } else {
                                effect::effect_from_result! {
                                    once;
                                    result: Ok(CacheLookup {
                                        value: SharedValue::new(value),
                                        observation: CacheObservation::Loaded,
                                    }),
                                }
                            }
                        },
                    },
                    map: SharedValue::new,
                }
            }
        }
    }
    /// Get/load payload ownership without copying A.
    pub fn get(&self, key: K) -> Effect<SharedValue<A>, SharedValue<DependencyCacheError<E>>, R> {
        if let DependentOrigin::Prepared { storage, .. } = &self.origin {
            return effect_map! {
                storage: storage,
                program: self.get_observed(key),
                map: |lookup| lookup.value,
            };
        }
        effect_map! { program: self.get_observed(key), map: |lookup| lookup.value, }
    }
    /// Project a borrowed dependency-cache payload without copying A or retaining
    /// a temporary reference. The same typed core acquisition failures are preserved.
    pub fn project<B: Send + 'static>(
        &self,
        key: K,
        inspect: impl Fn(&A) -> B + Send + Sync + 'static,
    ) -> Effect<B, SharedValue<DependencyCacheError<E>>, R> {
        if let DependentOrigin::Prepared { storage, .. } = &self.origin {
            let (inspect, body_storage) = match (|| {
                Ok::<_, MemoryError>((storage.capture(inspect)?, storage.try_clone()?))
            })() {
                Ok(owners) => owners,
                Err(error) => return Effect::construction_refused(storage, error),
            };
            return effect! {
                bind;
                storage: storage,
                program: self.get(key),
                body: move |value| match value.with(inspect.value()) {
                    Ok(value) => effect::effect_from_result! {
                        once;
                        storage: &body_storage,
                        result: Ok(value),
                    },
                    Err(defect) => effect_die! { storage: &body_storage, defect: defect, },
                },
            };
        }
        effect! {
            bind;
            program: self.get(key),
            body: move |value| match value.with(&inspect) {
                Ok(value) => effect::effect_from_result! { once; result: Ok(value), },
                Err(defect) => effect_die! { defect: defect, },
            },
        }
    }
    /// Read only a settled retained success; disabled mode has none by contract.
    pub fn try_get(
        &self,
        key: K,
    ) -> Effect<Option<SharedValue<A>>, SharedValue<DependencyCacheError<E>>, R> {
        match &self.origin {
            DependentOrigin::Core(cache) => effect::cache! { cache: cache, try_get: key, },
            DependentOrigin::Prepared {
                cache,
                independent: false,
                storage,
                ..
            } => {
                let body_storage = match storage.try_clone() {
                    Ok(storage) => storage,
                    Err(error) => return Effect::construction_refused(storage, error),
                };
                effect! {
                    bind;
                    storage: storage,
                    program: effect::cache! { cache: cache, try_get: key, },
                    body: move |result: Option<SharedValue<PreparedDependencyValue<A, D>>>| {
                        match result
                            .map(|value| {
                                value
                                    .with(|value| value.value.try_clone())
                                    .and_then(|value| value.map_err(effect::Defect::from))
                            })
                            .transpose()
                        {
                            Ok(value) => effect_sync! {
                                once;
                                storage: &body_storage,
                                body: move || value,
                            },
                            Err(defect) => effect_die! { storage: &body_storage, defect: defect, },
                        }
                    },
                }
            }
            DependentOrigin::Prepared {
                independent: true,
                storage,
                ..
            } => effect_sync! { storage: storage, body { None }, },
            DependentOrigin::Disabled { .. } => effect_sync! { body { None }, },
        }
    }
    /// Fence and join earlier associated core loads before owned replacement.
    pub fn set(
        &self,
        key: K,
        value: A,
        dependencies: Vec<D>,
    ) -> Effect<(), SharedValue<DependencyCacheError<E>>, R> {
        match &self.origin {
            DependentOrigin::Core(cache) => {
                effect::cache! { cache: cache, set: key, value: value, dependencies: dependencies, }
            }
            DependentOrigin::Prepared {
                cache,
                independent,
                maximum_dependencies,
                refusals,
                storage,
            } => set_prepared(
                storage,
                cache,
                *independent,
                maximum_dependencies.get(),
                refusals,
                (key, value, dependencies),
            ),
            DependentOrigin::Disabled {
                maximum_dependencies,
                ..
            } => {
                let maximum = maximum_dependencies.get();
                effect! {
                    bind;
                    program: effect::effect_from_result! { once; result: Ok((value, dependencies)), },
                    body: move |(_, dependencies)| {
                        if dependencies.len() > maximum {
                            effect::effect_from_result! {
                                once;
                                result: Err(SharedValue::new(
                                    DependencyCacheError::DependencyCapacity {
                                        maximum,
                                        observed: dependencies.len(),
                                    },
                                )),
                            }
                        } else {
                            effect_sync! { body { () }, }
                        }
                    },
                }
            }
        }
    }
    /// Invalidate one associated key through the actual core engine.
    pub fn invalidate(&self, key: K) -> Effect<(), SharedValue<DependencyCacheError<E>>, R> {
        match &self.origin {
            DependentOrigin::Core(cache) => effect::cache! { cache: cache, invalidate: key, },
            DependentOrigin::Prepared {
                cache,
                independent: false,
                ..
            } => effect::cache! { cache: cache, invalidate: key, },
            DependentOrigin::Prepared {
                independent: true,
                storage,
                ..
            } => effect_sync! { storage: storage, body { () }, },
            DependentOrigin::Disabled { .. } => effect_sync! { body { () }, },
        }
    }
    /// Core dependency invalidation conservatively fences/cancels/joins earlier
    /// active loads with unknown identities. Disabled mode has no associations.
    pub fn invalidate_dependency(
        &self,
        dependency: D,
    ) -> Effect<(), SharedValue<DependencyCacheError<E>>, R> {
        match &self.origin {
            DependentOrigin::Core(cache) => {
                effect::cache! { cache: cache, invalidate_dependency: dependency, }
            }
            DependentOrigin::Prepared {
                cache,
                independent: false,
                ..
            } => effect::cache! { cache: cache, invalidate_dependency: dependency, },
            DependentOrigin::Prepared {
                independent: true,
                storage,
                ..
            } => effect_sync! { storage: storage, body { () }, },
            DependentOrigin::Disabled { .. } => effect_sync! { body { () }, },
        }
    }
    /// Remove retained associations and fence/join earlier active core producers.
    pub fn clear(&self) -> Effect<(), SharedValue<DependencyCacheError<E>>, R> {
        match &self.origin {
            DependentOrigin::Core(cache) => effect::cache! { cache: cache, clear: (), },
            DependentOrigin::Prepared {
                cache,
                independent: false,
                ..
            } => effect::cache! { cache: cache, clear: (), },
            DependentOrigin::Prepared {
                independent: true,
                storage,
                ..
            } => effect_sync! { storage: storage, body { () }, },
            DependentOrigin::Disabled { .. } => effect_sync! { body { () }, },
        }
    }
    /// Close selected admission and join producer cleanup through the original owner.
    pub fn shutdown(&self) -> Effect<(), SharedValue<DependencyCacheError<E>>, R> {
        match &self.origin {
            DependentOrigin::Core(cache) => {
                effect_map! { program: effect::cache! { cache: cache, shutdown: (), }, map: |_| (), }
            }
            DependentOrigin::Prepared { cache, storage, .. } => {
                effect_map! {
                    storage: storage,
                    program: effect::cache! { cache: cache, shutdown: (), },
                    map: |_| (),
                }
            }
            DependentOrigin::Disabled { owner, .. } => {
                let owner = match owner.try_clone() {
                    Ok(owner) => owner,
                    Err(error) => return effect_die! { defect: effect::Defect::from(error), },
                };
                effect_future! {
                    exit_with_context; body: move |_, _| {
                    let drain = owner.stop();
                    async move {
                        match drain {
                            Ok(drain) => match drain.wait().await {
                                Ok(()) => Exit::Success(()),
                                Err(error) => Exit::Die(effect::Defect::from(error)),
                            },
                            Err(error) => Exit::Die(effect::Defect::from(error)),
                        }
                    }
                }, }
            }
        }
    }
}

/// Build the core prepared dependency policy from validated retention, admission, and callbacks.
fn prepared_dependency_policy<
    K: Send + Sync + 'static,
    D: Send + Sync + 'static,
    A: Send + 'static,
    E: Send + 'static,
>(
    retain: Retain,
    admission: LoadAdmission<E>,
    callbacks: (
        impl Fn(&K, &K) -> bool + Send + Sync + 'static,
        impl Fn(&D, &D) -> bool + Send + Sync + 'static,
        impl Fn(&E) -> bool + Send + Sync + 'static,
    ),
) -> PreparedDependencyPolicy<K, D, A, E> {
    let (keys, dependencies, cache_failures) = callbacks;
    PreparedDependencyPolicy {
        config: CacheConfig {
            equal: Arc::new(keys),
            ttl: retain.ttl,
            capacity: retain.cache_capacity(),
            cache_failure: Arc::new(move |error| match error {
                DependencyCacheError::Load(error) => cache_failures(error),
                DependencyCacheError::DependencyCapacity { .. }
                | DependencyCacheError::ActiveCapacity { .. }
                | DependencyCacheError::Memory(_) => false,
            }),
        },
        options: CacheOptions {
            ttl: CacheTtl::Fixed(retain.ttl),
            admission: CacheAdmission::Bounded {
                maximum: admission.maximum,
                capacity_error: Arc::new(move || {
                    DependencyCacheError::Load((admission.on_full)(AdmissionError::Full))
                }),
            },
        },
        dependency_equal: Arc::new(dependencies),
    }
}

/// Replace an entry on a prepared dependency cache under regional construction storage.
fn set_prepared<
    K: Send + Sync + 'static,
    D: Send + Sync + 'static,
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
>(
    storage: &EffectConstruction<R, SharedValue<DependencyCacheError<E>>>,
    cache: &PreparedDependencyCache<K, D, A, E>,
    independent: bool,
    maximum: usize,
    refusals: &PreparedCacheRefusals<DependencyCacheError<E>>,
    (key, value, dependencies): (K, A, Vec<D>),
) -> Effect<(), SharedValue<DependencyCacheError<E>>, R> {
    let (cache, body_storage) =
        match (|| Ok::<_, MemoryError>((cache.try_clone()?, storage.try_clone()?)))() {
            Ok(owners) => owners,
            Err(error) => return Effect::construction_refused(storage, error),
        };
    let refusals = refusals.clone();
    effect! {
        bind;
        storage: storage,
        program: effect_sync! {
            once;
            storage: storage,
            body: move || (key, value, dependencies),
        },
        body: move |(key, value, dependencies): (K, A, Vec<D>)| {
            let writer = if dependencies.len() > maximum {
                let error = match cache.dependency_capacity_error(maximum, dependencies.len()) {
                    Ok(error) => error,
                    Err(error) => refusals.memory(error),
                };
                Err(error)
            } else if independent {
                return effect_sync! { storage: &body_storage, body { () }, };
            } else {
                cache
                    .try_writer()
                    .and_then(|mut writer| {
                        for dependency in dependencies {
                            writer.push(dependency)?;
                        }
                        Ok(writer)
                    })
                    .map_err(|error| refusals.memory(error))
            };
            match writer {
                Ok(writer) => effect::cache! {
                    cache: cache,
                    set: key,
                    value: value,
                    dependencies: writer,
                },
                Err(error) => effect::effect_from_result! {
                    once;
                    storage: &body_storage,
                    result: Err(error),
                },
            }
        },
    }
}
