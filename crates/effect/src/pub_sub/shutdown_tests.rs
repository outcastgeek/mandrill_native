//! Cleanup refusal precedes close, and admitted destruction runs after unlocking.
use super::*;
use crate::memory::{Bytes, MemoryError, MemoryPlan, Partition, RegionId};
use crate::telemetry::counted_test_allocations;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};

/// Payload observer that detects whether retirement still holds the hub's state gate.
struct DropCheck {
    /// Counter incremented when this payload is destroyed.
    drops: Arc<AtomicUsize>,
    /// Records whether the hub gate was available during destruction.
    outside_gate: Arc<AtomicBool>,
    /// Retained hub owner used to probe the state gate.
    hub: HubOwner<Self>,
}
impl Drop for DropCheck {
    /// Probe the gate and record payload retirement.
    fn drop(&mut self) {
        self.outside_gate
            .store(self.hub.state.try_lock().is_ok(), Ordering::Relaxed);
        self.drops.fetch_add(1, Ordering::Relaxed);
    }
}

#[test]
/// Check that shutdown refusal precedes closing and admitted destruction runs outside the gate.
fn regional_shutdown_refuses_before_close_then_drops_outside_gate_without_allocating()
-> Result<(), Box<dyn std::error::Error>> {
    let (hub, _subscription, publication, short, admitted, _memory) = prepare_shutdown_fixture()?;
    let drops = Arc::new(AtomicUsize::new(0));
    let outside_gate = Arc::new(AtomicBool::new(false));
    let value = DropCheck {
        drops: drops.clone(),
        outside_gate: outside_gate.clone(),
        hub: hub.hub.inner.try_clone()?,
    };
    let (result, allocations) = counted_test_allocations(|| {
        exercise_shutdown_refusal(&hub, &publication, &short, &admitted, value, &drops, &outside_gate)
    });
    result?;
    assert_eq!(allocations, 0);
    Ok(())
}

type ShutdownFixture = (
    CallbackPubSub<DropCheck>,
    Subscription<DropCheck>,
    PubSubPublicationStorage<DropCheck>,
    PubSubShutdownStorage<DropCheck>,
    PubSubShutdownStorage<DropCheck>,
    crate::memory::PreparedMemory<'static>,
);

fn prepare_shutdown_fixture() -> Result<ShutdownFixture, Box<dyn std::error::Error>> {
    let region = RegionId(0);
    let bytes = Bytes::new(256 * 1024);
    let memory = MemoryPlan::new(
        bytes,
        &[Partition {
            id: region,
            capacity: bytes,
        }],
    )?
    .metadata(region)?
    .prepare()?;
    let hub = CallbackPubSub::new_with_memory(
        CallbackPubSubOptions {
            capacity: NonZeroUsize::MIN,
            overflow: CallbackOverflow::DropNewest,
            replay: ReplayPolicy::None,
            contention: CallbackContention::Reject,
        },
        &memory,
        region,
        PubSubMemoryCapacity {
            subscriptions: 1,
            publication_waiters: 0,
            take_waiters_per_subscription: 0,
        },
    )?;
    let delivery = hub.prepare_subscriptions(&memory, region, 1)?;
    let metadata = memory.frames(
        region,
        1,
        std::alloc::Layout::new::<SubscriptionInner<DropCheck>>(),
    )?;
    let subscription = hub.hub.subscribe_now_regional(
        metadata.reserve()?,
        delivery.buffers.try_checkout()?,
        PubSubError::Memory,
    )?;
    let publication = hub.prepare_publications(
        &memory,
        region,
        PubSubPublicationCapacity {
            publishers: 1,
            subscribers: 1,
            retained_values: 1,
        },
    )?;
    let short = hub.prepare_shutdown(
        &memory,
        region,
        PubSubShutdownCapacity {
            operations: 1,
            subscribers: 1,
            retired_values: 0,
        },
    )?;
    let admitted = hub.prepare_shutdown(
        &memory,
        region,
        PubSubShutdownCapacity {
            operations: 1,
            subscribers: 1,
            retired_values: 1,
        },
    )?;
    Ok((hub, subscription, publication, short, admitted, memory))
}

fn exercise_shutdown_refusal(
    hub: &CallbackPubSub<DropCheck>,
    publication: &PubSubPublicationStorage<DropCheck>,
    short: &PubSubShutdownStorage<DropCheck>,
    admitted: &PubSubShutdownStorage<DropCheck>,
    value: DropCheck,
    drops: &AtomicUsize,
    outside_gate: &AtomicBool,
) -> Result<(), Box<dyn std::error::Error>> {
    assert!(matches!(
        hub.try_publish_with_storage(publication, value),
        Ok(CallbackPublish::Accepted(_))
    ));
    assert!(matches!(
        hub.hub.inner.shutdown_now(
            PubSubShutdown::Discard,
            Some(short.reserve(&hub.hub.inner)?)
        ),
        Err(PubSubError::Memory(MemoryError::NoSlot))
    ));
    assert!(matches!(
        hub.hub.inner.shutdown_now(PubSubShutdown::Discard, None),
        Err(PubSubError::Memory(MemoryError::MissingRuntimeStorage))
    ));
    {
        let state = hub
            .hub
            .inner
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        assert!(!state.closed);
        assert_eq!(
            state
                .subscribers
                .values()
                .next()
                .map(|subscriber| subscriber.buffered.len()),
            Some(1)
        );
    }
    assert_eq!(drops.load(Ordering::Relaxed), 0);
    assert!(hub.hub.inner.shutdown_now(
        PubSubShutdown::Discard,
        Some(admitted.reserve(&hub.hub.inner)?)
    )?);
    assert_eq!(drops.load(Ordering::Relaxed), 1);
    assert!(outside_gate.load(Ordering::Relaxed));
    let held_cleanup = admitted.reserve(&hub.hub.inner)?;
    assert!(!admitted.close(&hub.hub.inner, PubSubShutdown::Discard)?);
    drop(held_cleanup);
    assert!(!hub.hub.inner.shutdown_now(
        PubSubShutdown::Discard,
        Some(admitted.reserve(&hub.hub.inner)?)
    )?);
    drop(publication.payloads.reserve::<DropCheck>()?);
    Ok(())
}

#[test]
/// Verify that regional draining retires history while retaining buffered deliveries.
fn regional_drain_retires_history_and_preserves_buffered_values()
-> Result<(), Box<dyn std::error::Error>> {
    let region = RegionId(0);
    let bytes = Bytes::new(256 * 1024);
    let memory = MemoryPlan::new(
        bytes,
        &[Partition {
            id: region,
            capacity: bytes,
        }],
    )?
    .metadata(region)?
    .prepare()?;
    let hub = CallbackPubSub::<u8>::new_with_memory(
        CallbackPubSubOptions {
            capacity: NonZeroUsize::MIN,
            overflow: CallbackOverflow::DropNewest,
            replay: ReplayPolicy::Last(NonZeroUsize::MIN),
            contention: CallbackContention::Reject,
        },
        &memory,
        region,
        PubSubMemoryCapacity {
            subscriptions: 1,
            publication_waiters: 0,
            take_waiters_per_subscription: 0,
        },
    )?;
    let delivery = hub.prepare_subscriptions(&memory, region, 1)?;
    let metadata = memory.frames(
        region,
        1,
        std::alloc::Layout::new::<SubscriptionInner<u8>>(),
    )?;
    let _subscription = hub.hub.subscribe_now_regional(
        metadata.reserve()?,
        delivery.buffers.try_checkout()?,
        PubSubError::Memory,
    )?;
    let publication = hub.prepare_publications(
        &memory,
        region,
        PubSubPublicationCapacity {
            publishers: 1,
            subscribers: 1,
            retained_values: 1,
        },
    )?;
    let cleanup = hub.prepare_shutdown(
        &memory,
        region,
        PubSubShutdownCapacity {
            operations: 1,
            subscribers: 1,
            retired_values: 1,
        },
    )?;
    let (result, allocations) = counted_test_allocations(|| {
        assert!(matches!(
            hub.try_publish_with_storage(&publication, 5),
            Ok(CallbackPublish::Accepted(_))
        ));
        assert!(cleanup.close(&hub.hub.inner, PubSubShutdown::Drain)?);
        let buffered = {
            let mut state = hub
                .hub
                .inner
                .state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            assert!(state.closed);
            assert_eq!(state.history.len(), 0);
            state
                .subscribers
                .values_mut()
                .next()
                .and_then(|subscriber| subscriber.buffered.pop_front())
                .ok_or(MemoryError::NoSlot)?
        };
        assert_eq!(*buffered, 5);
        assert!(matches!(
            publication.payloads.reserve::<u8>(),
            Err(MemoryError::NoSlot)
        ));
        drop(buffered);
        drop(publication.payloads.reserve::<u8>()?);
        Ok::<_, Box<dyn std::error::Error>>(())
    });
    result?;
    assert_eq!(allocations, 0);
    Ok(())
}
