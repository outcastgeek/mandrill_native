//! Atomic snapshot-and-subscribe state observation.

use crate::internal::runtime;
use crate::pub_sub::{
    PubSub, PubSubError, PubSubOverflow, PubSubShutdown, PublishReport, Subscription,
};
use crate::{Chunk, Effect, Exit, ResourceValue, Scope, Stream, StreamReader};
use crate::{effect_map, effect_scope_acquire, effect_sync};
use std::num::NonZeroUsize;
use std::sync::Mutex;

/// Explicit physical capacities for independently live current-value instances.
#[derive(Clone, Copy, Debug)]
pub struct SubscriptionRefMemoryCapacity {
    /// Maximum independently live observable reference instances.
    pub instances: usize,
    /// Physical hub, payload, and subscriber capacities.
    pub hub: crate::PubSubMemoryCapacity,
    /// Concurrent publication operation storage.
    pub publications: crate::PubSubPublicationCapacity,
    /// Concurrent hub shutdown operation storage.
    pub shutdown: crate::PubSubShutdownCapacity,
}
/// Prepared physical storage for observable values, subscriptions, and operation cleanup.
pub struct SubscriptionRefMemory<A: Send + Sync + 'static> {
    hubs: crate::pub_sub::PubSubConstruction<A>,
    recipes: crate::memory::FramePool<'static>,
    metadata: crate::memory::FramePool<'static>,
    buffers: crate::memory::SlotPool<
        'static,
        crate::memory::FixedVector<'static, crate::PubSubValue<A>>,
    >,
    publications: crate::pub_sub::PubSubPublicationMemory<A>,
    shutdown: crate::pub_sub::PubSubShutdownMemory<A>,
    cleanup: crate::PreparedCleanupConfig<PubSubError>,
}
struct SubscriptionRefOperations<A: Send + Sync + 'static> {
    recipes: crate::memory::FramePool<'static>,
    metadata: crate::memory::FramePool<'static>,
    subscriptions: crate::PubSubSubscriptionStorage<A>,
    publications: crate::PubSubPublicationStorage<A>,
    shutdown: crate::PubSubShutdownStorage<A>,
    cleanup: crate::PreparedCleanupConfig<PubSubError>,
}
impl<A: Send + Sync + 'static> SubscriptionRefOperations<A> {
    fn try_clone(&self) -> Result<Self, crate::memory::MemoryError> {
        Ok(Self {
            recipes: self.recipes.try_clone()?,
            metadata: self.metadata.try_clone()?,
            subscriptions: self.subscriptions.try_clone()?,
            publications: self.publications.try_clone()?,
            shutdown: self.shutdown.try_clone()?,
            cleanup: self.cleanup.try_clone()?,
        })
    }
    fn construction<R>(
        &self,
    ) -> Result<crate::EffectConstruction<R, PubSubError>, crate::memory::MemoryError> {
        crate::effect! {construction;pool: &self.recipes,on_capacity: PubSubError::Memory,}
    }
}
impl<A: Send + Sync + 'static> SubscriptionRefMemory<A> {
    /// Checked regional storage demand for `SubscriptionRefMemory::prepare`, excluding allocator
    /// headers, alignment padding, and caller-supplied recipe/cleanup pools.
    ///
    /// # Errors
    /// Returns a pub-sub error if options are invalid or any hub, subscription, publication, or shutdown pool overflows.
    pub fn storage_bytes(
        capacity: NonZeroUsize,
        overflow: PubSubOverflow,
        limits: SubscriptionRefMemoryCapacity,
    ) -> Result<crate::memory::Bytes, PubSubError> {
        let subscriptions = limits
            .instances
            .checked_mul(limits.hub.subscriptions)
            .ok_or(PubSubError::Memory(
                crate::memory::MemoryError::ArithmeticOverflow,
            ))?;
        let hubs = crate::pub_sub::PubSubConstruction::<A>::storage_bytes(
            crate::PubSubOptions {
                capacity,
                overflow,
                replay: crate::ReplayPolicy::None,
            },
            limits.hub,
            limits.instances,
        )?;
        let rest = (|| -> Result<crate::memory::Bytes, crate::memory::MemoryError> {
            crate::memory::FramePool::storage_bytes(
                subscriptions,
                PubSub::<A>::subscription_layout(),
            )?
            .checked_add(crate::memory::SlotPool::<
                crate::memory::FixedVector<'static, crate::PubSubValue<A>>,
            >::storage_bytes(subscriptions)?)?
            .checked_add(
                crate::memory::FixedVector::<'_, crate::PubSubValue<A>>::storage_bytes(
                    capacity.get(),
                )?
                .checked_mul(subscriptions)?,
            )?
            .checked_add(crate::pub_sub::PubSubPublicationMemory::<A>::storage_bytes(
                limits.publications,
            )?)?
            .checked_add(crate::pub_sub::PubSubShutdownMemory::<A>::storage_bytes(
                limits.shutdown,
            )?)
        })()
        .map_err(PubSubError::Memory)?;
        hubs.checked_add(rest).map_err(PubSubError::Memory)
    }
    /// Prepare every control, delivery, payload and cleanup slot before sealing.
    /// Runtime construction checks out these capabilities without an allocator.
    ///
    /// # Errors
    /// Returns a pub-sub error if preparing the selected hub, publication, snapshot, shutdown or operation storage fails.
    pub fn prepare(
        memory: &crate::memory::PreparedMemory<'static>,
        region: crate::memory::RegionId,
        capacity: NonZeroUsize,
        overflow: PubSubOverflow,
        limits: SubscriptionRefMemoryCapacity,
        recipes: &crate::memory::FramePool<'static>,
        cleanup: &crate::PreparedCleanupConfig<PubSubError>,
    ) -> Result<Self, PubSubError> {
        let subscriptions = limits
            .instances
            .checked_mul(limits.hub.subscriptions)
            .ok_or(PubSubError::Memory(
                crate::memory::MemoryError::ArithmeticOverflow,
            ))?;
        Ok(Self {
            hubs: crate::pub_sub::PubSubConstruction::prepare(
                memory,
                region,
                crate::PubSubOptions {
                    capacity,
                    overflow,
                    replay: crate::ReplayPolicy::None,
                },
                limits.hub,
                limits.instances,
            )?,
            recipes: recipes.try_clone().map_err(PubSubError::Memory)?,
            metadata: memory
                .frames(region, subscriptions, PubSub::<A>::subscription_layout())
                .map_err(PubSubError::Memory)?,
            buffers: memory
                .slots(region, subscriptions, |_| {
                    crate::memory::FixedVector::prepare(memory.allocator(region)?, capacity.get())
                })
                .map_err(PubSubError::Memory)?,
            publications: crate::pub_sub::PubSubPublicationMemory::prepare(
                memory,
                region,
                limits.publications,
            )
            .map_err(PubSubError::Memory)?,
            shutdown: crate::pub_sub::PubSubShutdownMemory::prepare(
                memory,
                region,
                limits.shutdown,
            )
            .map_err(PubSubError::Memory)?,
            cleanup: cleanup.try_clone().map_err(PubSubError::Memory)?,
        })
    }
    ///
    /// # Errors
    /// Returns a memory error if retaining any selected hub, recipe, metadata, buffer, publication, shutdown or cleanup owner fails.
    pub fn try_clone(&self) -> Result<Self, crate::memory::MemoryError> {
        Ok(Self {
            hubs: self.hubs.try_clone()?,
            recipes: self.recipes.try_clone()?,
            metadata: self.metadata.try_clone()?,
            buffers: self.buffers.try_clone()?,
            publications: self.publications.try_clone()?,
            shutdown: self.shutdown.try_clone()?,
            cleanup: self.cleanup.try_clone()?,
        })
    }
}

/// One value and a subscription registered at the same publication boundary.
///
/// The first `take` sees only changes committed after this snapshot. A lagged
/// subscription can obtain a fresh snapshot through `read` and resubscribe.
///
/// # Type parameters
/// - `A`: Application value type. Bound or type: `Send + Sync + 'static`.
pub struct SubscriptionSnapshot<A: Send + Sync + 'static> {
    /// The value carried by this record. Type: `crate::PubSubValue<A>`.
    pub value: crate::PubSubValue<A>,
    /// Owned subscription used to observe future changes. Type: `Subscription<A>`.
    pub subscription: Subscription<A>,
}

struct SnapshotCursor<A: Send + Sync + 'static> {
    snapshot: SubscriptionSnapshot<A>,
    first: crate::internal::destruction::MetadataLock<bool>,
}
enum SnapshotNext<A: Send + Sync + 'static, R: Send + Sync + 'static> {
    Ready(Exit<Chunk<crate::PubSubValue<A>>, PubSubError>),
    Pull(Effect<Chunk<crate::PubSubValue<A>>, PubSubError, R>),
}

/// A current shared value with bounded change observation.
///
/// It uses the same
/// atomic gate for `read`/subscription registration and publication, so no
/// change can disappear between obtaining a snapshot and subscribing.
///
/// # Type parameters
/// - `A`: Application value type. Bound or type: `Send + Sync + 'static`.
pub struct SubscriptionRef<A: Send + Sync + 'static> {
    hub: PubSub<A>,
    memory: Option<SubscriptionRefOperations<A>>,
}

/// A current-value owner using ordinary hub storage without regional operation bindings.
/// Shares the same atomic publication and subscription boundary as `SubscriptionRef`.
pub struct OrdinarySubscriptionRef<A: Send + Sync + 'static> {
    hub: PubSub<A>,
}

impl<A: Send + Sync + 'static> OrdinarySubscriptionRef<A> {
    /// Construct an ordinary current-value hub with the supplied capacity and overflow policy.
    #[must_use]
    pub fn new(initial: A, capacity: NonZeroUsize, overflow: PubSubOverflow) -> Self {
        Self {
            hub: PubSub::with_current(capacity, overflow, initial),
        }
    }

    /// Retain the existing hub owner without copying its current value.
    ///
    /// # Errors
    /// Returns the actual refusal if the hub owner cannot be retained.
    pub fn try_clone(&self) -> Result<Self, crate::memory::MemoryError> {
        Ok(Self {
            hub: self.hub.try_clone()?,
        })
    }

    /// Transfer this owner into the full publication and shutdown capability.
    #[must_use]
    pub fn into_subscription_ref(self) -> SubscriptionRef<A> {
        SubscriptionRef {
            hub: self.hub,
            memory: None,
        }
    }

    /// Read the current publication through the existing hub owner.
    pub fn read<R: Send + Sync + 'static>(&self) -> Effect<crate::PubSubValue<A>, PubSubError, R> {
        ordinary_read(&self.hub)
    }

    /// Register a subscription atomically with its initial current publication.
    pub fn subscribe<R: Send + Sync + 'static>(
        &self,
    ) -> Effect<SubscriptionSnapshot<A>, PubSubError, R> {
        ordinary_subscribe(&self.hub)
    }
}

fn ordinary_read<A: Send + Sync + 'static, R: Send + Sync + 'static>(
    hub: &PubSub<A>,
) -> Effect<crate::PubSubValue<A>, PubSubError, R> {
    let hub = match hub.try_clone() {
        Ok(hub) => hub,
        Err(error) => return crate::effect_fail! {error: PubSubError::Memory(error),},
    };
    Effect::ready(move |_, _| match hub.current() {
        Ok(value) => Exit::Success(value),
        Err(error) => Exit::Fail(error),
    })
}

fn ordinary_subscribe<A: Send + Sync + 'static, R: Send + Sync + 'static>(
    hub: &PubSub<A>,
) -> Effect<SubscriptionSnapshot<A>, PubSubError, R> {
    let hub = match hub.try_clone() {
        Ok(hub) => hub,
        Err(error) => return crate::effect_fail! {error: PubSubError::Memory(error),},
    };
    Effect::ready(move |_, _| match hub.subscribe_current_now() {
        Ok((value, subscription)) => Exit::Success(SubscriptionSnapshot {
            value,
            subscription,
        }),
        Err(error) => Exit::Fail(error),
    })
}

impl<A: Send + Sync + 'static> SubscriptionRef<A> {
    ///
    /// # Errors
    /// Returns a memory error if retaining the hub or its selected operation storage fails.
    pub fn try_clone(&self) -> Result<Self, crate::memory::MemoryError> {
        Ok(Self {
            hub: self.hub.try_clone()?,
            memory: self
                .memory
                .as_ref()
                .map(SubscriptionRefOperations::try_clone)
                .transpose()?,
        })
    }
}

impl<A: Send + Sync + 'static> SubscriptionRef<A> {
    #[must_use]
    /// Construct a `SubscriptionRef` from its required inputs and explicit policies.
    ///
    /// # Type parameters
    /// - `A`: Success or application-value type.
    ///
    /// # Parameters
    /// - `initial` (`A`): Initial value used before any state transition.
    /// - `capacity` (`NonZeroUsize`): The caller-supplied capacity bound.
    /// - `overflow` (`PubSubOverflow`): Behavior when the configured buffer capacity is full.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn new(initial: A, capacity: NonZeroUsize, overflow: PubSubOverflow) -> Self {
        Self {
            hub: PubSub::with_current(capacity, overflow, initial),
            memory: None,
        }
    }

    /// Construct one fresh current value using a startup-provisioned descriptor.
    ///
    /// # Errors
    /// Returns a pub-sub error if the selected storage cannot admit the initial value, hub, subscription/publication bindings or required retained owners.
    pub fn new_with_memory(
        initial: A,
        storage: &SubscriptionRefMemory<A>,
    ) -> Result<Self, PubSubError> {
        let recipes = storage.recipes.try_clone().map_err(PubSubError::Memory)?;
        let metadata = storage.metadata.try_clone().map_err(PubSubError::Memory)?;
        let cleanup = storage.cleanup.try_clone().map_err(PubSubError::Memory)?;
        let current = storage
            .publications
            .value(initial)
            .map_err(PubSubError::Memory)?;
        let hub = storage.hubs.create(Some(current), true)?;
        let operations = SubscriptionRefOperations {
            recipes,
            metadata,
            cleanup,
            subscriptions: hub
                .bind_subscriptions(&storage.buffers)
                .map_err(PubSubError::Memory)?,
            publications: storage
                .publications
                .bind(&hub)
                .map_err(PubSubError::Memory)?,
            shutdown: storage.shutdown.bind(&hub).map_err(PubSubError::Memory)?,
        };
        Ok(Self {
            hub,
            memory: Some(operations),
        })
    }

    /// Create a `SubscriptionRef` using the supplied factory and capability environment.
    ///
    /// # Type parameters
    /// - `R`: Environment type. Bounds: `Send + Sync + 'static`.
    /// - `A`: Success or application-value type.
    ///
    /// # Parameters
    /// - `initial` (`impl Fn() -> A + Send + Sync + 'static`): Initial value used before any state transition.
    /// - `capacity` (`NonZeroUsize`): The caller-supplied capacity bound.
    /// - `overflow` (`PubSubOverflow`): Behavior when the configured buffer capacity is full.
    ///
    /// # Returns
    /// Type: `Effect<Self, PubSubError, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub fn make_with<R: Send + Sync + 'static>(
        initial: impl Fn() -> A + Send + Sync + 'static,
        capacity: NonZeroUsize,
        overflow: PubSubOverflow,
    ) -> Effect<Self, PubSubError, R> {
        effect_sync! { body: move || Self::new(initial(), capacity, overflow), }
    }

    /// Clones only the shared handle. The stored payload is never cloned.
    ///
    /// # Type parameters
    /// - `R`: Environment type. Bounds: `Send + Sync + 'static`.
    /// - `A`: Success or application-value type.
    ///
    /// # Returns
    /// Type: `Effect<crate::PubSubValue<A>, PubSubError, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub fn read<R: Send + Sync + 'static>(&self) -> Effect<crate::PubSubValue<A>, PubSubError, R> {
        if let Some(memory) = &self.memory {
            let storage = match memory.construction() {
                Ok(storage) => storage,
                Err(error) => return Effect::capacity_refused(error, PubSubError::Memory),
            };
            let hub = match self.hub.try_clone() {
                Ok(hub) => hub,
                Err(error) => return Effect::construction_refused(&storage, error),
            };
            return crate::effect_try_sync! {storage: &storage,body: move || hub.current(),on_error: ::core::convert::identity,};
        }
        ordinary_read(&self.hub)
    }

    /// Replace the current value through the declared state capability.
    ///
    /// # Type parameters
    /// - `R`: Environment type. Bounds: `Send + Sync + 'static`.
    /// - `A`: Success or application-value type.
    ///
    /// # Parameters
    /// - `value` (`A`): Value read, transformed, encoded, or stored by this operation.
    ///
    /// # Returns
    /// Type: `Effect<PublishReport, PubSubError, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub fn set<R: Send + Sync + 'static>(&self, value: A) -> Effect<PublishReport, PubSubError, R> {
        if let Some(memory) = &self.memory {
            let storage = match memory.construction() {
                Ok(storage) => storage,
                Err(error) => return Effect::capacity_refused(error, PubSubError::Memory),
            };
            return self
                .hub
                .publish_with_storage(&storage, &memory.publications, value);
        }
        self.hub.publish(value)
    }

    /// # Type parameters
    /// - `R`: Environment type. Bounds: `Send + Sync + 'static`.
    /// - `A`: Success or application-value type.
    ///
    /// # Parameters
    /// - `value` (`A`): Value read, transformed, encoded, or stored by this operation.
    /// - `commit` (`impl Fn(&A) + Send + Sync + 'static`): The commit supplied to this operation.
    ///
    /// # Returns
    /// Type: `Effect<PublishReport, PubSubError, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub(crate) fn set_with_commit<R: Send + Sync + 'static>(
        &self,
        value: A,
        commit: impl Fn(&A) + Send + Sync + 'static,
    ) -> Effect<PublishReport, PubSubError, R> {
        if let Some(memory) = &self.memory {
            let storage = match memory.construction() {
                Ok(storage) => storage,
                Err(error) => return Effect::capacity_refused(error, PubSubError::Memory),
            };
            return self.hub.publish_with_commit_storage(
                &storage,
                &memory.publications,
                value,
                commit,
            );
        }
        self.hub.publish_with_commit(value, commit)
    }

    pub(crate) fn set_with_guard<R: Send + Sync + 'static>(
        &self,
        value: A,
        guard: impl Fn(&A) -> bool + Send + Sync + 'static,
    ) -> Effect<PublishReport, PubSubError, R> {
        if let Some(memory) = &self.memory {
            let storage = match memory.construction() {
                Ok(storage) => storage,
                Err(error) => return Effect::capacity_refused(error, PubSubError::Memory),
            };
            return self.hub.publish_with_guard_storage(
                &storage,
                &memory.publications,
                value,
                guard,
            );
        }
        self.hub.publish_with_guard(value, guard)
    }
    /// Compute and publish a replacement value for this subscription reference.
    ///
    /// # Type parameters
    /// - `R`: Environment type. Bounds: `Send + Sync + 'static`.
    /// - `A`: Success or application-value type.
    ///
    /// # Parameters
    /// - `factory` (`impl Fn() -> A + Send + Sync + 'static`): Factory invoked to create fresh data for an execution.
    ///
    /// # Returns
    /// Type: `Effect<PublishReport, PubSubError, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub fn set_with<R: Send + Sync + 'static>(
        &self,
        factory: impl Fn() -> A + Send + Sync + 'static,
    ) -> Effect<PublishReport, PubSubError, R> {
        if let Some(memory) = &self.memory {
            let storage = match memory.construction() {
                Ok(storage) => storage,
                Err(error) => return Effect::capacity_refused(error, PubSubError::Memory),
            };
            return self
                .hub
                .publish_factory_with_storage(&storage, &memory.publications, factory);
        }
        self.hub.publish_with(factory)
    }

    /// Reading the current value and registering the change subscription is
    /// one atomic operation relative to every successful `set` commit.
    ///
    /// # Type parameters
    /// - `R`: Environment type. Bounds: `Send + Sync + 'static`.
    /// - `A`: Success or application-value type.
    ///
    /// # Returns
    /// Type: `Effect<SubscriptionSnapshot<A>, PubSubError, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub fn subscribe<R: Send + Sync + 'static>(
        &self,
    ) -> Effect<SubscriptionSnapshot<A>, PubSubError, R> {
        if let Some(memory) = &self.memory {
            let storage = match memory.construction() {
                Ok(storage) => storage,
                Err(error) => return Effect::capacity_refused(error, PubSubError::Memory),
            };
            return crate::effect_map! {storage: &storage,program: self.hub.subscribe_current_with_storage(&storage,&memory.metadata,&memory.subscriptions),map: |(value,subscription)| SubscriptionSnapshot { value,subscription },};
        }
        ordinary_subscribe(&self.hub)
    }

    /// Register a subscriber owned by the supplied scope.
    ///
    /// # Type parameters
    /// - `R`: Environment type. Bounds: `Send + Sync + 'static`.
    /// - `A`: Success or application-value type.
    ///
    /// # Parameters
    /// - `scope` (`&Scope<PubSubError>`): Owner that joins child work and releases resources at close.
    ///
    /// # Returns
    /// Type: `Effect<ResourceValue<SubscriptionSnapshot<A>>, PubSubError, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub fn subscribe_scoped<R: Send + Sync + 'static>(
        &self,
        scope: &Scope<PubSubError>,
    ) -> Effect<ResourceValue<SubscriptionSnapshot<A>>, PubSubError, R> {
        if let Some(memory) = &self.memory {
            let storage = match memory.construction() {
                Ok(storage) => storage,
                Err(error) => return Effect::capacity_refused(error, PubSubError::Memory),
            };
            return crate::effect_scope_acquire! {future;storage: &storage,cleanup: &memory.cleanup,scope: scope,acquire: self.subscribe(),release: |snapshot,_,_,_| {
                snapshot.subscription.close_now();
                drop(snapshot);
                std::future::ready(Exit::Success(()))
            },};
        }
        effect_scope_acquire! {
        scope: scope, acquire: self.subscribe(), release: |snapshot| {
                    crate::Release::sync(move || {
                        snapshot.subscription.close_now();
                        drop(snapshot);
                    })
                },
        }
    }

    /// The first stream element is the atomic subscription snapshot. Later
    /// elements are committed changes; a bounded-buffer loss is a typed error.
    #[must_use]
    /// # Type parameters
    /// - `R`: Environment type. Bounds: `Send + Sync + 'static`.
    /// - `A`: Success or application-value type.
    ///
    /// # Returns
    /// Type: `Stream<crate::PubSubValue<A>, PubSubError, R>`.
    /// Returns a scoped stream with the declared item, error, and environment types.
    pub fn stream<R: Send + Sync + 'static>(
        &self,
    ) -> Stream<crate::PubSubValue<A>, PubSubError, R> {
        if let Some(memory) = &self.memory {
            let storage = match memory.construction() {
                Ok(storage) => storage,
                Err(error) => {
                    let refused = Effect::capacity_refused(error, PubSubError::Memory);
                    return Stream::new(move |_| refused.clone());
                }
            };
            let reads = match storage.try_clone() {
                Ok(reads) => reads,
                Err(error) => {
                    let refused = Effect::construction_refused(&storage, error);
                    return Stream::new(move |_| refused.clone());
                }
            };
            let acquire = crate::effect_map! {storage: &storage,program: self.subscribe(),map: |snapshot| SnapshotCursor { snapshot,first: crate::internal::destruction::MetadataLock::new(true) },};
            return crate::stream! {pull_future;storage: &storage,cleanup: &memory.cleanup,pull: acquire,
                read: move |resource| {
                    let selected = match reads.try_clone() { Ok(selected) => selected, Err(error) => return Effect::construction_refused(&reads,error) };
                    crate::effect_future! {exit_with_context;storage: &reads,body: move |environment,native| {
                        let next = resource.with(|cursor| {
                            let mut first = cursor.first.lock();
                            if *first {
                                match cursor.snapshot.value.try_clone() {
                                    Ok(value) => { *first = false; SnapshotNext::Ready(Exit::Success(Chunk::One(value))) }
                                    Err(error) => SnapshotNext::Ready(Exit::Fail(PubSubError::Memory(error))),
                                }
                            } else {
                                SnapshotNext::Pull(cursor.snapshot.subscription.pull_chunk_with_storage(&selected))
                            }
                        });
                        async move {match next {
                            Ok(SnapshotNext::Ready(outcome)) => outcome,
                            Ok(SnapshotNext::Pull(next)) => native.run(next,environment).await,
                            Err(defect) => Exit::Die(defect),
                        }}
                    },}
                },
                release: |cursor,_,_,_| {
                    cursor.snapshot.subscription.close_now();
                    drop(cursor);
                    std::future::ready(Exit::Success(()))
                },
            };
        }
        let reference = match self.try_clone() {
            Ok(reference) => reference,
            Err(error) => {
                return Stream::new(
                    move |_| crate::effect_fail! {error: PubSubError::Memory(error),},
                );
            }
        };
        Stream::new(move |scope| {
            effect_map! { program: reference.subscribe_scoped(&scope), map: |resource| {
                let initial =
                    Mutex::new(Some(resource.with(|snapshot| snapshot.value.try_clone())));
                StreamReader::new(Effect::new(move |env, context, finish| {
                    if context.cancelled() {
                        return runtime::finish(finish, Exit::Interrupted);
                    }
                    let first = initial
                        .lock()
                        .unwrap_or_else(std::sync::PoisonError::into_inner)
                        .take();
                    if let Some(first) = first {
                        return runtime::finish(
                            finish,
                            match first {
                                Ok(Ok(value)) => Exit::Success(Chunk::One(value)),
                                Ok(Err(error)) => Exit::Fail(PubSubError::Memory(error)),
                                Err(defect) => Exit::Die(defect),
                            },
                        );
                    }
                    match resource.with(|snapshot| snapshot.subscription.pull_chunk::<R>()) {
                        Ok(next) => next.execute(env, context, finish),
                        Err(defect) => runtime::finish(finish, Exit::Die(defect)),
                    }
                }))
            }, }
        })
    }

    /// Stop accepting new work and describe the settlement of owned work.
    ///
    /// # Type parameters
    /// - `A`: Application value type. Bound: `Send + Sync + 'static`.
    /// - `R`: Environment type. Bounds: `Send + Sync + 'static`.
    ///
    /// # Parameters
    /// - `mode` (`PubSubShutdown`): Selected behavior for this operation.
    ///
    /// # Returns
    /// Type: `Effect<bool, PubSubError, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub fn shutdown<R: Send + Sync + 'static>(
        &self,
        mode: PubSubShutdown,
    ) -> Effect<bool, PubSubError, R> {
        if let Some(memory) = &self.memory {
            let storage = match memory.construction() {
                Ok(storage) => storage,
                Err(error) => return Effect::capacity_refused(error, PubSubError::Memory),
            };
            return self
                .hub
                .shutdown_with_storage(&storage, &memory.shutdown, mode);
        }
        self.hub.shutdown(mode)
    }
}
