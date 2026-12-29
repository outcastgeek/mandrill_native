//! Normal service methods retain startup-provisioned storage after sealing.
use super::*;
use crate::memory::{
    Bytes, FramePool, MemoryError, MemoryPlan, Partition, PreparedMemory, RegionId, RunFrames,
};
use crate::reactivity::{
    InvalidationError, InvalidationKey, InvalidationMemory, InvalidationMemoryCapacity,
    InvalidationRegistry,
};
use crate::telemetry::counted_test_allocations;
use std::alloc::Layout;
use std::future::Future;
use std::task::{Context, Poll, Waker};

#[derive(Debug)]
/// Distinguish runner admission refusal from unexpected terminal effect outcomes.
enum RunError<E: std::fmt::Debug> {
    /// Runner storage could not be retained or admitted.
    Memory(/** Physical refusal reported by the prepared fixture. */ MemoryError),
    /// A service effect settled without a successful value.
    Outcome(/** Complete non-success outcome with its diagnostics. */ Box<Exit<(), E>>),
}
impl<E: std::fmt::Debug> From<MemoryError> for RunError<E> {
    /// Record a physical refusal without classifying it as a service failure.
    fn from(error: MemoryError) -> Self {
        Self::Memory(error)
    }
}
impl<E: std::fmt::Debug> std::fmt::Display for RunError<E> {
    /// Show the actual fixture refusal or typed service outcome.
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        std::fmt::Debug::fmt(self, formatter)
    }
}
impl<E: std::fmt::Debug> std::error::Error for RunError<E> {}
/// Drive one service description with the fixture's prepared run frames and return its unboxed exit.
fn run_exit<A: Send + 'static, E: Send + std::fmt::Debug + 'static, R: Send + Sync + 'static>(
    program: &Effect<A, E, R>,
    frames: &RunFrames,
    environment: &Arc<R>,
) -> Result<Exit<A, E>, MemoryError> {
    let mut future = pin!(program.run_with_frames(environment.clone(), frames.try_clone()?));
    for _ in 0..128 {
        match future
            .as_mut()
            .poll(&mut Context::from_waker(Waker::noop()))
        {
            Poll::Ready(outcome) => return Ok(outcome),
            Poll::Pending => (),
        }
    }
    Err(MemoryError::Busy)
}
/// Drive one service description with the fixture's prepared run frames.
fn run<A: Send + 'static, E: Send + std::fmt::Debug + 'static, R: Send + Sync + 'static>(
    program: &Effect<A, E, R>,
    frames: &RunFrames,
    environment: &Arc<R>,
) -> Result<A, RunError<E>> {
    run_exit(program, frames, environment)?
        .into_failure::<()>()
        .map_err(|exit| RunError::Outcome(Box::new(exit)))
}
/// Prepare the bounded regional backing used by the service tests.
fn backing() -> Result<PreparedMemory<'static>, MemoryError> {
    let bytes = Bytes::new(8 * 1024 * 1024);
    MemoryPlan::new(
        bytes,
        &[Partition {
            id: RegionId(0),
            capacity: bytes,
        }],
    )?
    .metadata(RegionId(0))?
    .alignment(64)?
    .prepare()
}
/// Provision runtime frames for a test service invocation.
fn frames(
    memory: &PreparedMemory<'static>,
) -> Result<(FramePool<'static>, RunFrames), MemoryError> {
    let layout = Layout::from_size_align(8192, 64).map_err(|_| MemoryError::InvalidLayout)?;
    Ok((
        memory.frames(RegionId(0), 64, layout)?,
        RunFrames::new(
            memory.frames(RegionId(0), 128, layout)?,
            memory.frames(RegionId(0), 64, layout)?,
        )?
        .with_cancellation(memory, RegionId(0), 8, 8)?,
    ))
}
/// Provision regional cleanup outcome storage for the selected service error.
fn cleanup<E: Send + 'static>(
    memory: &PreparedMemory<'static>,
) -> Result<crate::PreparedCleanupConfig<E>, MemoryError> {
    Ok(crate::PreparedCleanupConfig::new(
        crate::PreparedCleanupPool::prepare(memory, RegionId(0), 8, 1)?,
        memory.frames(
            RegionId(0),
            16,
            crate::PreparedCleanupPool::<E>::frame_layout(),
        )?,
    ))
}
/// Set fixture bounds for subscription and waiter metadata.
fn hub() -> PubSubMemoryCapacity {
    PubSubMemoryCapacity {
        subscriptions: 1,
        publication_waiters: 1,
        take_waiters_per_subscription: 1,
    }
}
/// Set fixture bounds for publication work and retained values.
fn publications() -> PubSubPublicationCapacity {
    PubSubPublicationCapacity {
        publishers: 1,
        subscribers: 1,
        retained_values: 3,
    }
}
/// Set fixture bounds for shutdown operations and retirement work.
fn shutdown() -> PubSubShutdownCapacity {
    PubSubShutdownCapacity {
        operations: 1,
        subscribers: 1,
        retired_values: 3,
    }
}

#[test]
/// Check allocation-free sealed service construction, publication, reads and reuse.
fn sealed_current_service_constructs_reads_publishes_and_reuses_without_global_calls()
-> Result<(), Box<dyn std::error::Error>> {
    let memory = backing()?;
    let (recipes, frames) = frames(&memory)?;
    let cleanup = cleanup::<PubSubError>(&memory)?;
    let descriptor = crate::SubscriptionRefMemory::prepare(
        &memory,
        RegionId(0),
        NonZeroUsize::MIN,
        PubSubOverflow::DropOldest,
        crate::SubscriptionRefMemoryCapacity {
            instances: 1,
            hub: hub(),
            publications: publications(),
            shutdown: shutdown(),
        },
        &recipes,
        &cleanup,
    )?;
    let construction =
        crate::effect! {construction;pool:&recipes,on_capacity:PubSubError::Memory,}?;
    let environment = Arc::new(());
    let _sealed = memory.seal();
    let (result, allocations) = counted_test_allocations(|| {
        let reference = crate::SubscriptionRef::new_with_memory(10_u8, &descriptor)
            .map_err(|error| RunError::Outcome(Box::new(Exit::Fail(error))))?;
        assert!(matches!(
            crate::SubscriptionRef::new_with_memory(11_u8, &descriptor),
            Err(PubSubError::Memory(_))
        ));
        let snapshot = run(&reference.subscribe(), &frames, &environment)?;
        assert_eq!(*snapshot.value, 10);
        assert_eq!(run(&reference.set(20), &frames, &environment)?.delivered, 1);
        let escaped = run(&reference.read(), &frames, &environment)?;
        assert_eq!(*escaped, 20);
        let chunk = run(
            &snapshot.subscription.pull_chunk_with_storage(&construction),
            &frames,
            &environment,
        )?;
        assert!(matches!(chunk,Chunk::One(value) if *value==20));
        drop(snapshot);
        drop(reference);
        let replacement = crate::SubscriptionRef::new_with_memory(30_u8, &descriptor)
            .map_err(|error| RunError::Outcome(Box::new(Exit::Fail(error))))?;
        assert_eq!(*escaped, 20);
        assert_eq!(*run(&replacement.read(), &frames, &environment)?, 30);
        assert!(run(
            &replacement.shutdown(PubSubShutdown::Discard),
            &frames,
            &environment
        )?);
        drop(escaped);
        drop(replacement);
        Ok::<_, RunError<PubSubError>>(())
    });
    result?;
    assert_eq!(allocations, 0);
    Ok(())
}

/// Stable invalidation identity domain used by the service fixture.
struct Domain;
impl crate::KeyDomain for Domain {
    /// Domain tag separating fixture invalidation keys from other key types.
    const TAG: &'static str = "invalidation-runtime-test";
}
/// Build a canonical fixture invalidation key for the supplied name.
fn key(name: &str) -> Result<InvalidationKey, Box<dyn std::error::Error>> {
    let namespace = crate::KeyNamespace::<Domain>::new("source")?;
    Ok(InvalidationKey::from_stable(crate::StableKey::new(
        &namespace,
        [crate::KeySegment::Text(name.into())],
    )?))
}
fn exercise_sealed_invalidation(
    descriptor: &InvalidationMemory,
    construction: &crate::EffectConstruction<(), PubSubError>,
    frames: &RunFrames,
    environment: &Arc<()>,
    first: &InvalidationKey,
    second: &InvalidationKey,
) -> Result<(), RunError<InvalidationError>> {
    let registry = InvalidationRegistry::new_with_memory(descriptor)
        .map_err(|error| RunError::Outcome(Box::new(Exit::Fail(error))))?;
    let subscriber = run(&registry.subscribe(), frames, environment)?;
    let report = run(
        &registry.invalidate_keys([first.clone(), first.clone()]),
        frames,
        environment,
    )?;
    assert!(matches!(
        report,
        Some(PublishReport {
            delivered: 1,
            dropped: 0
        })
    ));
    let chunk = run(
        &subscriber.pull_chunk_with_storage(construction),
        frames,
        environment,
    )
    .map_err(|error| {
        RunError::Outcome(Box::new(Exit::Fail(InvalidationError::PubSub(
            match error {
                RunError::Memory(error) => PubSubError::Memory(error),
                RunError::Outcome(exit) => match *exit {
                    Exit::Fail(error) => error,
                    Exit::Success(())
                    | Exit::Die(_)
                    | Exit::Interrupted
                    | Exit::FinalizationFailed(_) => {
                        PubSubError::Memory(MemoryError::UnsupportedRunContract)
                    }
                },
            },
        ))))
    })?;
    let Chunk::One(batch) = chunk else {
        return Err(RunError::Memory(MemoryError::UnsupportedRunContract));
    };
    assert_eq!(batch.revision, NonZeroU64::MIN);
    assert_eq!(batch.keys.as_ref(), std::slice::from_ref(first));
    let failure = run_exit(
        &registry.invalidate_keys([second.clone()]),
        frames,
        environment,
    )?;
    assert!(matches!(
        failure,
        Exit::Fail(InvalidationError::PubSub(PubSubError::Memory(MemoryError::NoSlot)))
    ));
    drop(batch);
    let next = run(
        &registry.invalidate_keys([first.clone()]),
        frames,
        environment,
    )?;
    assert!(matches!(
        next,
        Some(PublishReport {
            delivered: 1,
            dropped: 0
        })
    ));
    let event = run(
        &subscriber.take_with_storage(construction),
        frames,
        environment,
    )
    .map_err(|_| RunError::Memory(MemoryError::UnsupportedRunContract))?;
    assert!(matches!(event, SubscriptionEvent::Item(batch) if batch.revision.get() == 2));
    assert!(run(
        &registry.shutdown(PubSubShutdown::Discard),
        frames,
        environment
    )?);
    drop(subscriber);
    drop(registry);
    let replacement = InvalidationRegistry::new_with_memory(descriptor)
        .map_err(|error| RunError::Outcome(Box::new(Exit::Fail(error))))?;
    assert!(
        run(
            &replacement.invalidate_keys([second.clone()]),
            frames,
            environment
        )?
        .is_some()
    );
    drop(replacement);
    Ok(())
}

#[test]
/// Verify that a sealed invalidation index normalizes input and refuses overflow before publication.
fn sealed_invalidation_normalizes_and_refuses_index_overflow_before_publication()
-> Result<(), Box<dyn std::error::Error>> {
    let memory = backing()?;
    let (recipes, frames) = frames(&memory)?;
    let cleanup = cleanup::<InvalidationError>(&memory)?;
    let descriptor = InvalidationMemory::prepare(
        &memory,
        RegionId(0),
        PubSubOptions {
            capacity: NonZeroUsize::MIN,
            overflow: PubSubOverflow::DropOldest,
            replay: ReplayPolicy::None,
        },
        InvalidationMemoryCapacity {
            instances: 1,
            keys: 1,
            keys_per_batch: 2,
            batches: 2,
            pending_writes: 1,
            order_waiters: 1,
            hub: hub(),
            publications: publications(),
            shutdown: shutdown(),
        },
        &recipes,
        &cleanup,
    )
    .map_err(|error| format!("invalidation descriptor: {error:?}"))?;
    let first = key("first")?;
    let second = key("second")?;
    let environment = Arc::new(());
    let construction =
        crate::effect! {construction;pool:&recipes,on_capacity:PubSubError::Memory,}?;
    let _sealed = memory.seal();
    let (result, allocations) = counted_test_allocations(|| {
        exercise_sealed_invalidation(
            &descriptor,
            &construction,
            &frames,
            &environment,
            &first,
            &second,
        )
    });
    result?;
    assert_eq!(allocations, 0);
    Ok(())
}

type PendingPubSubFuture<A> =
    std::pin::Pin<Box<dyn Future<Output = Exit<A, PubSubError>> + Send>>;

fn poll_until_wait_registered<A: Send + 'static, L>(
    program: &Effect<A, PubSubError>,
    frames: &RunFrames,
    environment: &Arc<()>,
    listen: impl Fn() -> Result<L, MemoryError>,
    label: &str,
) -> Result<PendingPubSubFuture<A>, MemoryError> {
    let mut pending = Box::pin(program.run_with_frames(environment.clone(), frames.try_clone()?));
    let mut registered = false;
    for _ in 0..128 {
        assert!(
            pending
                .as_mut()
                .poll(&mut Context::from_waker(Waker::noop()))
                .is_pending()
        );
        match listen() {
            Err(MemoryError::NoSlot) => {
                registered = true;
                break;
            }
            Ok(listener) => drop(listener),
            Err(error) => return Err(error),
        }
    }
    assert!(registered, "{label}");
    Ok(pending)
}

fn poll_to_ready<A: Send + 'static>(
    pending: &mut PendingPubSubFuture<A>,
    label: &str,
) -> Exit<A, PubSubError> {
    for _ in 0..128 {
        if let Poll::Ready(outcome) = pending
            .as_mut()
            .poll(&mut Context::from_waker(Waker::noop()))
        {
            return outcome;
        }
    }
    assert!(!label.is_empty(), "unreachable");
    Exit::Interrupted
}

#[test]
/// Confirm protected receive and backpressured publication use cancellation-masked waits.
fn protected_receive_and_backpressured_publication_use_masked_waits()
-> Result<(), Box<dyn std::error::Error>> {
    let memory = backing()?;
    let (recipes, frames) = frames(&memory)?;
    let cleanup = cleanup::<PubSubError>(&memory)?;
    let descriptor = crate::SubscriptionRefMemory::prepare(
        &memory,
        RegionId(0),
        NonZeroUsize::MIN,
        PubSubOverflow::Backpressure,
        crate::SubscriptionRefMemoryCapacity {
            instances: 1,
            hub: hub(),
            publications: publications(),
            shutdown: shutdown(),
        },
        &recipes,
        &cleanup,
    )?;
    let construction =
        crate::effect! {construction;pool:&recipes,on_capacity:PubSubError::Memory,}?;
    let environment = Arc::new(());
    let _sealed = memory.seal();
    let reference = crate::SubscriptionRef::new_with_memory(0_u8, &descriptor)?;
    let snapshot = run(&reference.subscribe(), &frames, &environment)?;
    {
        let program = crate::effect_uninterruptible! {program:snapshot.subscription.take_with_storage(&construction),};
        let mut pending = poll_until_wait_registered(
            &program,
            &frames,
            &environment,
            || snapshot.subscription.inner.changed.listen(),
            "protected receive did not register its bounded Event wait",
        )?;
        assert_eq!(run(&reference.set(1), &frames, &environment)?.delivered, 1);
        let outcome = poll_to_ready(
            &mut pending,
            "protected receive did not complete after notification",
        );
        assert!(matches!(outcome, Exit::Success(SubscriptionEvent::Item(value)) if *value == 1));
    }
    assert_eq!(run(&reference.set(2), &frames, &environment)?.delivered, 1);
    {
        let program = crate::effect_uninterruptible! {program:reference.set(3),};
        let mut pending = poll_until_wait_registered(
            &program,
            &frames,
            &environment,
            || snapshot.subscription.inner.hub.space_changed.listen(),
            "protected publisher did not register its bounded Event wait",
        )?;
        assert!(
            matches!(run(&snapshot.subscription.pull_chunk_with_storage(&construction), &frames, &environment)?, Chunk::One(value) if *value == 2)
        );
        let outcome = poll_to_ready(
            &mut pending,
            "protected publisher did not complete after capacity returned",
        );
        assert!(matches!(
            outcome,
            Exit::Success(PublishReport {
                delivered: 1,
                dropped: 0
            })
        ));
    }
    assert!(
        matches!(run(&snapshot.subscription.pull_chunk_with_storage(&construction), &frames, &environment)?, Chunk::One(value) if *value == 3)
    );
    let ordinary = Cancellation::try_new()?;
    let mut unmasked = pin!(snapshot.subscription.inner.take(ordinary, false));
    assert!(matches!(
        unmasked
            .as_mut()
            .poll(&mut Context::from_waker(Waker::noop())),
        Poll::Ready(Exit::Fail(PubSubError::Memory(
            MemoryError::MissingRuntimeStorage
        )))
    ));
    Ok(())
}

struct ScopedCleanupContext<'a> {
    hub: &'a PubSub<u8>,
    scope: &'a crate::Scope<PubSubError>,
    construction: &'a crate::EffectConstruction<(), PubSubError>,
    cleanup: &'a crate::PreparedCleanupConfig<PubSubError>,
    subscriptions: &'a PubSubSubscriptionStorage<u8>,
    replay: &'a Arc<u8>,
    frames: &'a RunFrames,
    environment: &'a Arc<()>,
}

fn exercise_scoped_subscription_cleanup(
    ctx: &ScopedCleanupContext<'_>,
    held: Vec<crate::CleanupFailures<PubSubError>>,
) -> Result<(), RunError<PubSubError>> {
    let refused = run_exit(
        &ctx.hub
            .subscribe_scoped(ctx.scope, ctx.construction, ctx.cleanup, ctx.subscriptions),
        ctx.frames,
        ctx.environment,
    )?;
    assert!(matches!(
        refused,
        Exit::Fail(PubSubError::Memory(MemoryError::NoSlot))
    ));
    {
        let state = ctx
            .hub
            .inner
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        assert_eq!(state.next_id, Some(0));
        assert_eq!(state.subscribers.len(), 0);
    }
    assert_eq!(Arc::strong_count(ctx.replay), 2);
    drop(held);
    let resource = run(
        &ctx.hub
            .subscribe_scoped(ctx.scope, ctx.construction, ctx.cleanup, ctx.subscriptions),
        ctx.frames,
        ctx.environment,
    )?;
    let alias = resource.try_clone()?;
    assert_eq!(Arc::strong_count(ctx.replay), 3);
    assert_eq!(
        ctx.hub
            .inner
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .subscribers
            .len(),
        1
    );
    let take =
        match resource.with(|subscription| subscription.take_with_storage(ctx.construction)) {
            Ok(take) => take,
            Err(defect) => return Err(RunError::Outcome(Box::new(Exit::Die(defect)))),
        };
    let event = run(&take, ctx.frames, ctx.environment)?;
    assert!(matches!(&event, SubscriptionEvent::Item(value) if **value == 7));
    drop(event);
    assert_eq!(Arc::strong_count(ctx.replay), 2);
    assert!(matches!(
        run(&ctx.scope.close(), ctx.frames, ctx.environment)?,
        crate::ScopeCloseStatus::Clean
    ));
    assert!(resource.with(|_| ()).is_err());
    assert!(alias.with(|_| ()).is_err());
    assert_eq!(
        ctx.hub
            .inner
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .subscribers
            .len(),
        0
    );
    assert_eq!(Arc::strong_count(ctx.replay), 2);
    assert!(matches!(
        run(&ctx.scope.close(), ctx.frames, ctx.environment)?,
        crate::ScopeCloseStatus::Clean
    ));
    assert_eq!(Arc::strong_count(ctx.replay), 2);
    drop((resource, alias));
    Ok(())
}

#[test]
/// Require scoped cleanup admission before assigning a subscription identity or retaining replay.
fn scoped_subscription_cleanup_refusal_precedes_id_and_replay_retention()
-> Result<(), Box<dyn std::error::Error>> {
    let memory = backing()?;
    let (recipes, frames) = frames(&memory)?;
    let cleanup = cleanup::<PubSubError>(&memory)?;
    let construction =
        crate::effect! {construction;pool:&recipes,on_capacity:PubSubError::Memory,}?;
    let callbacks = memory.frames(RegionId(0), 32, Layout::from_size_align(8192, 64)?)?;
    let owner = crate::effect_scope! {prepare;memory:&memory,metadata:RegionId(0),limits:crate::PreparedScopeLimits {
        finalizers: 1,
        segments: 0,
    },callbacks:callbacks,cleanup:cleanup.try_clone()?,}?;
    let scope = crate::effect_scope! {from_prepared;scope:owner.handle()?,storage:&construction,}?;
    let hub = PubSub::<u8>::new_with_memory(
        PubSubOptions {
            capacity: NonZeroUsize::MIN,
            overflow: PubSubOverflow::DropOldest,
            replay: ReplayPolicy::Last(NonZeroUsize::MIN),
        },
        &memory,
        RegionId(0),
        hub(),
    )?;
    let subscriptions = hub.prepare_subscriptions(&memory, RegionId(0), 1)?;
    let replay = Arc::new(7_u8);
    hub.inner
        .state
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .history
        .push_back(Arc::clone(&replay).into());
    let held = (0..8)
        .map(|_| cleanup.reserve_failures())
        .collect::<Result<Vec<_>, _>>()?;
    let environment = Arc::new(());
    let _sealed = memory.seal();
    let (result, allocations) = counted_test_allocations(|| {
        let ctx = ScopedCleanupContext {
            hub: &hub,
            scope: &scope,
            construction: &construction,
            cleanup: &cleanup,
            subscriptions: &subscriptions,
            replay: &replay,
            frames: &frames,
            environment: &environment,
        };
        exercise_scoped_subscription_cleanup(&ctx, held)
    });
    result?;
    assert_eq!(allocations, 0);
    Ok(())
}

/// Fixture environment exposing scope-owned cancellation.
struct ScopedCancellationEnvironment {
    /// Selected token observed by work started under the owning scope.
    cancellation: Cancellation,
}
impl crate::HasCancellation for ScopedCancellationEnvironment {
    /// Borrow the cancellation capability used by the invocation.
    fn cancellation(&self) -> &Cancellation {
        &self.cancellation
    }
}
fn build_scoped_cancel_program(
    storage: &crate::EffectConstruction<ScopedCancellationEnvironment, PubSubError>,
    captured_hub: PubSub<u8>,
    subscriptions: PubSubSubscriptionStorage<u8>,
    cleanup: crate::PreparedCleanupConfig<PubSubError>,
    execution: crate::PreparedScopedExecution<PubSubError>,
    captured_escaped: crate::memory::SharedFrameValue<
        crate::internal::destruction::MetadataLock<Option<ResourceValue<Subscription<u8>>>>,
    >,
) -> Result<Effect<(), PubSubError, ScopedCancellationEnvironment>, MemoryError> {
    let selected = storage.try_clone()?;
    Ok(crate::effect_future! {exit_with_context;storage:storage,
        body:move |environment,native:crate::NativeContext| {
            let admitted=(||Ok::<_,MemoryError>((captured_hub.try_clone()?,selected.try_clone()?,subscriptions.try_clone()?,cleanup.try_clone()?,execution.try_clone()?,captured_escaped.try_clone()?)))();
            async move {
                let (hub,storage,subscriptions,cleanup,execution,escaped)=match admitted {
                    Ok(admitted)=>admitted,Err(error)=>return Exit::Fail(PubSubError::Memory(error)),
                };
                native.run_scoped(&execution,PubSubError::Memory,move |prepared,child|async move {
                    let scope=match crate::effect_scope! {from_prepared;scope:prepared,storage:&storage,} {
                        Ok(scope)=>scope,Err(error)=>return Exit::Fail(PubSubError::Memory(error)),
                    };
                    let resource=match child.run(hub.subscribe_scoped(&scope,&storage,&cleanup,&subscriptions),environment).await.into_failure() {
                        Ok(resource)=>resource,Err(failure)=>return failure,
                    };
                    let alias=match resource.try_clone() {
                        Ok(alias)=>alias,Err(error)=>return Exit::Fail(PubSubError::Memory(error)),
                    };
                    drop(escaped.value().lock().replace(alias));
                    let cancelled=match child.try_cancelled() {
                        Ok(cancelled)=>cancelled,Err(error)=>return Exit::Fail(PubSubError::Memory(error)),
                    };
                    cancelled.await;
                    drop(resource);
                    Exit::<(),PubSubError>::Interrupted
                }).await
            }
        },
    })
}

fn assert_scoped_cancel_retires(
    program: &Effect<(), PubSubError, ScopedCancellationEnvironment>,
    environment: &Arc<ScopedCancellationEnvironment>,
    frames: &RunFrames,
    hub: &PubSub<u8>,
    escaped: &crate::memory::SharedFrameValue<
        crate::internal::destruction::MetadataLock<Option<ResourceValue<Subscription<u8>>>>,
    >,
) -> Result<(), MemoryError> {
    {
        let mut pending =
            pin!(program.run_cancellable_with_frames(Arc::clone(environment), frames.try_clone()?));
        let mut acquired = false;
        for _ in 0..256 {
            assert!(
                pending
                    .as_mut()
                    .poll(&mut Context::from_waker(Waker::noop()))
                    .is_pending()
            );
            if escaped.value().lock().is_some() {
                acquired = true;
                break;
            }
        }
        assert!(
            acquired,
            "owning scoped acquisition never published its checked alias"
        );
        assert_eq!(
            hub.inner
                .state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .subscribers
                .len(),
            1
        );
        assert!(environment.cancellation.request());
        let mut interrupted = false;
        for _ in 0..256 {
            if let Poll::Ready(outcome) = pending
                .as_mut()
                .poll(&mut Context::from_waker(Waker::noop()))
            {
                assert!(matches!(outcome, Exit::Interrupted));
                interrupted = true;
                break;
            }
        }
        assert!(
            interrupted,
            "cancelled owner did not finish protected subscription cleanup"
        );
    }
    assert_eq!(
        hub.inner
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .subscribers
            .len(),
        0
    );
    let alias = escaped.value().lock().take().ok_or(MemoryError::Busy)?;
    assert!(alias.with(|_| ()).is_err());
    drop(alias);
    Ok(())
}

#[test]
/// Verify that closing the owning scope retires the subscription and invalidates escaped aliases.
fn owning_scope_cancellation_unsubscribes_and_invalidates_escaped_alias_without_allocating()
-> Result<(), Box<dyn std::error::Error>> {
    let memory = backing()?;
    let (recipes, frames) = frames(&memory)?;
    let cleanup = cleanup::<PubSubError>(&memory)?;
    let storage = crate::effect! {construction;pool:&recipes,on_capacity:PubSubError::Memory,}?;
    let scopes = crate::effect_scope! {prepare_pool;memory:memory,metadata:RegionId(0),scopes:1,
    limits:crate::PreparedScopeLimits {finalizers:1,segments:0},
    callbacks:memory.frames(RegionId(0),32,Layout::from_size_align(8192,64)?)?,cleanup:cleanup.try_clone()?,}?;
    let execution = crate::effect_scope! {prepare_execution;scopes:&scopes,frames:&frames,}?;
    let hub = PubSub::<u8>::new_with_memory(
        PubSubOptions {
            capacity: NonZeroUsize::MIN,
            overflow: PubSubOverflow::DropOldest,
            replay: ReplayPolicy::None,
        },
        &memory,
        RegionId(0),
        hub(),
    )?;
    let subscriptions = hub.prepare_subscriptions(&memory, RegionId(0), 1)?;
    let escaped=recipes.reserve::<crate::internal::destruction::MetadataLock<Option<ResourceValue<Subscription<u8>>>>>()?
        .initialize_shared(crate::internal::destruction::MetadataLock::new(None));
    let cancellations = crate::PreparedCancellationPool::prepare(&memory, RegionId(0), 1, 8)?;
    let environment = Arc::new(ScopedCancellationEnvironment {
        cancellation: cancellations.reserve()?,
    });
    drop(environment.cancellation.reserve_prepared_wait_owned()?);
    let program = build_scoped_cancel_program(
        &storage,
        hub.try_clone()?,
        subscriptions,
        cleanup,
        execution,
        escaped.try_clone()?,
    )?;
    let _sealed = memory.seal();
    let (result, allocations) = counted_test_allocations(|| {
        assert_scoped_cancel_retires(&program, &environment, &frames, &hub, &escaped)?;
        assert_eq!(scopes.active(), 0);
        Ok::<_, MemoryError>(())
    });
    result?;
    assert_eq!(allocations, 0);
    Ok(())
}
