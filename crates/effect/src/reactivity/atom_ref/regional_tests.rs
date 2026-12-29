#![cfg(test)]

//! Real regional source writes: physical admission, late cancellation and cleanup.
use super::*;
use crate::memory::{
    Bytes, Memory, MemoryPlan, MemoryPolicy, Partition, ProgramAllocator, RegionId, RunFrames,
};
use crate::reactivity::{
    AtomRegistryMemory, AtomRegistryMemoryCapacity, InvalidationMemory, InvalidationMemoryCapacity,
};
use crate::telemetry::counted_test_allocations;
use crate::{
    Cancellation, HasCancellation, KeyDomain, KeyNamespace, KeySegment, PreparedCleanupConfig,
    PreparedCleanupPool, PreparedScopeLimits, PreparedScopePool, PubSubMemoryCapacity,
    PubSubOptions, PubSubPublicationCapacity, PubSubShutdownCapacity, ReplayPolicy, StableKey,
    SubscriptionRefMemory, SubscriptionRefMemoryCapacity,
};
use std::alloc::Layout;
use std::future::Future;
use std::mem::MaybeUninit;
use std::pin::pin;
use std::sync::atomic::{AtomicBool, Ordering};
use std::task::{Context, Poll, Wake, Waker};

const REGION: RegionId = RegionId(0);
const BACKING_BYTES: usize = 8 * 1024 * 1024 - std::mem::size_of::<ProgramAllocator>();
static ALLOCATOR: ProgramAllocator = ProgramAllocator::new();
static mut BACKING: [MaybeUninit<u8>; BACKING_BYTES] = [MaybeUninit::uninit(); BACKING_BYTES];
struct Domain;
impl KeyDomain for Domain {
    const TAG: &'static str = "regional-source-write";
}
struct Environment {
    _memory: Memory<'static>,
    source: AtomRefMemory<u64>,
    cancellation: Cancellation,
}
impl HasCancellation for Environment {
    fn cancellation(&self) -> &Cancellation {
        &self.cancellation
    }
}
struct Fixture {
    source: AtomRef<u64>,
    invalidations: crate::reactivity::InvalidationRegistry,
    scopes: PreparedScopePool<AtomRefError>,
    frames: RunFrames,
    environment: Arc<Environment>,
}
fn cleanup<E: Send + 'static>(
    memory: &crate::memory::PreparedMemory<'static>,
) -> Result<PreparedCleanupConfig<E>, MemoryError> {
    Ok(PreparedCleanupConfig::new(
        PreparedCleanupPool::prepare(memory, REGION, 8, 4)?,
        memory.frames(REGION, 8, PreparedCleanupPool::<E>::frame_layout())?,
    ))
}
fn pub_sub_capacities() -> (
    PubSubMemoryCapacity,
    PubSubPublicationCapacity,
    PubSubShutdownCapacity,
) {
    let hub = PubSubMemoryCapacity {
        subscriptions: 2,
        publication_waiters: 2,
        take_waiters_per_subscription: 2,
    };
    let publications = PubSubPublicationCapacity {
        publishers: 2,
        subscribers: 2,
        retained_values: 8,
    };
    let shutdown = PubSubShutdownCapacity {
        operations: 2,
        subscribers: 2,
        retired_values: 8,
    };
    (hub, publications, shutdown)
}

fn prepare_fixture_invalidation_memory(
    memory: &crate::memory::PreparedMemory<'static>,
    recipes: &crate::memory::FramePool<'static>,
    hub: PubSubMemoryCapacity,
    publications: PubSubPublicationCapacity,
    shutdown: PubSubShutdownCapacity,
) -> Result<InvalidationMemory, Box<dyn std::error::Error>> {
    let invalidation_cleanup = cleanup::<crate::reactivity::InvalidationError>(memory)?;
    InvalidationMemory::prepare(
        memory,
        REGION,
        PubSubOptions {
            capacity: NonZeroUsize::MIN,
            overflow: PubSubOverflow::Backpressure,
            replay: ReplayPolicy::None,
        },
        InvalidationMemoryCapacity {
            instances: 1,
            keys: 2,
            keys_per_batch: 2,
            batches: 8,
            pending_writes: 2,
            order_waiters: 2,
            hub,
            publications,
            shutdown,
        },
        recipes,
        &invalidation_cleanup,
    )
    .map_err(|error| format!("invalidation setup: {error:?}").into())
}

fn fixture() -> Result<Fixture, Box<dyn std::error::Error>> {
    // SAFETY: this file has one test and initializes its static root exactly once.
    // The permanent adapter retains the borrowed backing through all late frees.
    let backing = unsafe {
        std::slice::from_raw_parts_mut(
            std::ptr::addr_of_mut!(BACKING).cast::<MaybeUninit<u8>>(),
            BACKING_BYTES,
        )
    };
    let memory = MemoryPlan::new(
        Bytes::new(BACKING_BYTES),
        &[Partition {
            id: REGION,
            capacity: Bytes::new(BACKING_BYTES),
        }],
    )?
    .metadata(REGION)?
    .alignment(64)?
    .policy(MemoryPolicy::BoundedAllocation)
    .prepare_borrowed(backing)?;
    let layout = Layout::from_size_align(16384, 64)?;
    let recipes = memory.frames(REGION, 128, layout)?;
    let frames = RunFrames::new(
        memory.frames(REGION, 256, layout)?,
        memory.frames(REGION, 64, layout)?,
    )?
    .with_cancellation(&memory, REGION, 8, 16)?;
    let cancellation =
        crate::PreparedCancellationPool::prepare(&memory, REGION, 1, 16)?.reserve()?;
    let source_cleanup = cleanup::<PubSubError>(&memory)?;
    let (hub, publications, shutdown) = pub_sub_capacities();
    let values = SubscriptionRefMemory::prepare(
        &memory,
        REGION,
        NonZeroUsize::MIN,
        PubSubOverflow::Backpressure,
        SubscriptionRefMemoryCapacity {
            instances: 1,
            hub,
            publications,
            shutdown,
        },
        &recipes,
        &source_cleanup,
    )?;
    let mutation =
        crate::SemaphoreMemory::prepare(&memory, REGION, NonZeroUsize::MIN, 2, 1, &recipes)?;
    let scopes = crate::effect_scope! {prepare_pool;
        memory: memory, metadata: REGION, scopes: 1,
        limits: PreparedScopeLimits {finalizers:2,segments:0},
        callbacks: memory.frames(REGION,8,layout)?, cleanup: cleanup::<AtomRefError>(&memory)?,
    }?;
    let execution = crate::effect_scope! {prepare_execution;scopes:&scopes,frames:&frames,}?;
    let invalidation_memory =
        prepare_fixture_invalidation_memory(&memory, &recipes, hub, publications, shutdown)?;
    let graph = AtomRegistryMemory::prepare(
        &memory,
        REGION,
        AtomRegistryMemoryCapacity {
            instances: 1,
            atoms: 1,
            members_per_set: 1,
            sets_per_instance: 16,
        },
        &recipes,
    )?;
    let memory = memory.seal();
    ALLOCATOR.activate(&memory, REGION)?;
    let allocator = ALLOCATOR
        .active_region_allocator()
        .ok_or(MemoryError::MissingRuntimeStorage)?;
    let source_memory = AtomRefMemory::new(&values, &mutation, &recipes, allocator, &execution)?;
    let environment = Arc::new(Environment {
        _memory: memory,
        source: source_memory,
        cancellation,
    });
    let invalidations =
        crate::reactivity::InvalidationRegistry::new_with_memory(&invalidation_memory)
            .map_err(|error| format!("invalidation checkout: {error:?}"))?;
    let registry = AtomRegistry::new_with_memory(invalidations.try_clone()?, &graph)
        .map_err(|error| format!("graph checkout: {error:?}"))?;
    let namespace = KeyNamespace::<Domain>::new("source")?;
    let id = AtomId::from_stable(StableKey::new(
        &namespace,
        [KeySegment::Text("value".into())],
    )?);
    let source =
        crate::reactive_source! {registry:registry,id:id,initial:0u64,memory:&environment.source,}
            .map_err(|error| format!("source checkout: {error:?}"))?;
    Ok(Fixture {
        source,
        invalidations,
        scopes,
        frames,
        environment,
    })
}
fn drive<A: Send + 'static, E: Send + 'static>(
    program: &Effect<A, E, Environment>,
    fixture: &Fixture,
) -> Result<Exit<A, E>, MemoryError> {
    let future = program.run_with_frames(
        Arc::clone(&fixture.environment),
        fixture.frames.try_clone()?,
    );
    let mut future = pin!(future);
    for _ in 0..4096 {
        if let Poll::Ready(exit) = future
            .as_mut()
            .poll(&mut Context::from_waker(Waker::noop()))
        {
            return Ok(exit);
        }
    }
    Err(MemoryError::Busy)
}
#[track_caller]
fn success<A, E: std::fmt::Debug>(exit: Exit<A, E>) -> Result<A, Box<dyn std::error::Error>> {
    match exit.into_failure::<()>() {
        Ok(value) => Ok(value),
        Err(failure) => Err(format!(
            "fixture {} failure {failure:?}",
            std::panic::Location::caller()
        )
        .into()),
    }
}
struct CancelOnWake {
    armed: AtomicBool,
    cancellation: Cancellation,
}
impl Wake for CancelOnWake {
    fn wake(self: Arc<Self>) {
        self.wake_by_ref();
    }
    fn wake_by_ref(self: &Arc<Self>) {
        if self.armed.load(Ordering::Acquire) {
            let _ = self.cancellation.request();
        }
    }
}
fn verify_initial_write_admission(fixture: &Fixture) -> Result<(), Box<dyn std::error::Error>> {
    let write = fixture.source.set::<Environment>(1);
    let occupied = fixture.scopes.checkout()?;
    let (refused, allocations) = counted_test_allocations(|| drive(&write, fixture));
    assert_eq!(
        allocations, 0,
        "cold physical scope refusal allocated globally"
    );
    let refused = refused?;
    assert!(
        matches!(
            &refused,
            Exit::Fail(AtomRefError::Publication(PubSubError::Memory(
                MemoryError::NoSlot
            )))
        ),
        "unexpected scope admission outcome: {refused:?}"
    );
    assert_eq!(
        success(drive(&fixture.source.mutation.available(), fixture)?)?,
        1
    );
    assert_eq!(*success(drive(&fixture.source.read(), fixture)?)?, 0);
    drop(occupied);
    let (written, allocations) = counted_test_allocations(|| drive(&write, fixture));
    assert_eq!(
        allocations, 0,
        "cold successful regional write allocated globally"
    );
    success(written?)?;
    assert_eq!(*success(drive(&fixture.source.read(), fixture)?)?, 1);
    assert_eq!(
        success(drive(&fixture.source.revision(), fixture)?)?.get(),
        2
    );
    Ok(())
}

fn verify_physical_listener_slots(
    fixture: &Fixture,
    subscription: &crate::Subscription<u64>,
    receive_storage: &crate::EffectConstruction<Environment, PubSubError>,
) -> Result<(), Box<dyn std::error::Error>> {
    let second = subscription
        .take_with_storage::<Environment>(receive_storage)
        .run_with_frames(
            Arc::clone(&fixture.environment),
            fixture.frames.try_clone()?,
        );
    let mut second = pin!(second);
    for _ in 0..128 {
        assert!(
            second
                .as_mut()
                .poll(&mut Context::from_waker(Waker::noop()))
                .is_pending()
        );
    }
    let third = subscription
        .take_with_storage::<Environment>(receive_storage)
        .run_with_frames(
            Arc::clone(&fixture.environment),
            fixture.frames.try_clone()?,
        );
    let mut third = pin!(third);
    let mut refused_listener = false;
    for _ in 0..128 {
        if let Poll::Ready(exit) = third.as_mut().poll(&mut Context::from_waker(Waker::noop())) {
            match exit.into_failure::<()>() {
                Err(failure) => assert!(
                    matches!(
                        &failure,
                        Exit::Fail(PubSubError::Memory(MemoryError::NoSlot))
                    ),
                    "unexpected physical listener admission: {failure:?}"
                ),
                Ok(_) => return Err("physical listener probe unexpectedly delivered a value".into()),
            }
            refused_listener = true;
            break;
        }
    }
    assert!(
        refused_listener,
        "receive futures did not occupy their two physical listener slots"
    );
    Ok(())
}

fn verify_late_cancel_and_notification_failure(
    fixture: &Fixture,
) -> Result<(), Box<dyn std::error::Error>> {
    let snapshot = success(drive(&fixture.source.value.subscribe(), fixture)?)?;
    let receive_storage = crate::effect! {construction;
        pool:fixture.source.recipes.as_ref().ok_or(MemoryError::MissingRuntimeStorage)?,
        on_capacity:PubSubError::Memory,
    }?;
    let take = snapshot
        .subscription
        .take_with_storage::<Environment>(&receive_storage);
    let take = take.run_with_frames(
        Arc::clone(&fixture.environment),
        fixture.frames.try_clone()?,
    );
    let mut take = pin!(take);
    let wake = Arc::new(CancelOnWake {
        armed: AtomicBool::new(false),
        cancellation: fixture.environment.cancellation.try_clone()?,
    });
    let waker = Waker::from(Arc::clone(&wake));
    for _ in 0..128 {
        assert!(
            take.as_mut()
                .poll(&mut Context::from_waker(&waker))
                .is_pending()
        );
    }
    verify_physical_listener_slots(fixture, &snapshot.subscription, &receive_storage)?;
    wake.armed.store(true, Ordering::Release);
    let write = fixture.source.set::<Environment>(2);
    let write = write.run_cancellable_with_frames(
        Arc::clone(&fixture.environment),
        fixture.frames.try_clone()?,
    );
    let mut write = pin!(write);
    let (outcome, allocations) = counted_test_allocations(|| {
        for _ in 0..4096 {
            if let Poll::Ready(exit) = write.as_mut().poll(&mut Context::from_waker(Waker::noop()))
            {
                return Some(exit);
            }
        }
        None
    });
    assert_eq!(allocations, 0, "late-cancel settlement allocated globally");
    assert!(
        matches!(&outcome, Some(Exit::Interrupted)),
        "unexpected late-cancellation outcome: {outcome:?}"
    );
    assert!(fixture.environment.cancellation.is_requested());
    assert_eq!(*success(drive(&fixture.source.read(), fixture)?)?, 2);
    assert_eq!(
        success(drive(&fixture.source.mutation.available(), fixture)?)?,
        1
    );
    snapshot.subscription.close_now();
    Ok(())
}

#[test]
fn normal_regional_write_admission_late_cancel_and_notification_failure()
-> Result<(), Box<dyn std::error::Error>> {
    let fixture = fixture()?;
    verify_initial_write_admission(&fixture)?;
    verify_late_cancel_and_notification_failure(&fixture)?;

    success(drive(
        &fixture.invalidations.shutdown(PubSubShutdown::Discard),
        &fixture,
    )?)?;
    let (outcome, allocations) =
        counted_test_allocations(|| drive(&fixture.source.set::<Environment>(3), &fixture));
    assert_eq!(allocations, 0, "notification failure allocated globally");
    match outcome? {
        Exit::FinalizationFailed(details) => {
            assert!(matches!(details.primary, crate::PrimaryOutcome::Succeeded));
            assert!(matches!(
                details.first,
                crate::CleanupFailure::ReleaseFailure(AtomRefError::CommittedWithoutInvalidation(
                    _
                ))
            ));
            assert_eq!(details.rest.len(), 0);
        }
        other @ (Exit::Success(_) | Exit::Fail(_) | Exit::Die(_) | Exit::Interrupted) => {
            return Err(format!("committed write lost notification failure: {other:?}").into());
        }
    }
    assert_eq!(*success(drive(&fixture.source.read(), &fixture)?)?, 3);
    assert_eq!(
        success(drive(&fixture.source.mutation.available(), &fixture)?)?,
        1
    );
    assert_eq!(
        success(drive(&fixture.source.revision(), &fixture)?)?.get(),
        4
    );

    *fixture.source.revision.lock() = std::num::NonZeroU64::MAX;
    let (outcome, allocations) =
        counted_test_allocations(|| drive(&fixture.source.set::<Environment>(4), &fixture));
    assert_eq!(allocations, 0, "revision refusal allocated globally");
    assert!(matches!(
        outcome?,
        Exit::Fail(AtomRefError::RevisionExhausted)
    ));
    assert_eq!(*success(drive(&fixture.source.read(), &fixture)?)?, 3);
    assert_eq!(
        success(drive(&fixture.source.mutation.available(), &fixture)?)?,
        1
    );
    Ok(())
}
