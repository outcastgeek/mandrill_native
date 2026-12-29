//! Escaped payload views retain caller-funded cells without a process allocation.
use super::*;
use crate::memory::{Bytes, MemoryError, MemoryPlan, Partition, RegionId};
use crate::telemetry::counted_test_allocations;
use std::cell::Cell;

#[test]
/// Check allocation-free regional payload retention and refusal when slots are full.
fn regional_payload_retention_and_capacity_refusal_allocate_nothing()
-> Result<(), Box<dyn std::error::Error>> {
    let (hub, _subscription, publication, _memory) = prepare_payload_fixture()?;
    let factory_calls = Cell::new(0);
    let (result, allocations) = counted_test_allocations(|| {
        exercise_payload_retention(&hub, &publication, &factory_calls)
    });
    result?;
    assert_eq!(allocations, 0);
    Ok(())
}

type PayloadFixture = (
    CallbackPubSub<u8>,
    Subscription<u8>,
    PubSubPublicationStorage<u8>,
    crate::memory::PreparedMemory<'static>,
);

fn prepare_payload_fixture() -> Result<PayloadFixture, Box<dyn std::error::Error>> {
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
        std::alloc::Layout::new::<SubscriptionInner<u8>>(),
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
    Ok((hub, subscription, publication, memory))
}

fn exercise_payload_retention(
    hub: &CallbackPubSub<u8>,
    publication: &PubSubPublicationStorage<u8>,
    factory_calls: &Cell<usize>,
) -> Result<(), Box<dyn std::error::Error>> {
    assert!(matches!(
        hub.try_publish_with_storage(publication, 1),
        Ok(CallbackPublish::Accepted(PublishReport {
            delivered: 1,
            dropped: 0
        }))
    ));
    let escaped = {
        let mut state = hub
            .hub
            .inner
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        state
            .subscribers
            .values_mut()
            .next()
            .and_then(|subscriber| subscriber.buffered.pop_front())
            .ok_or(MemoryError::NoSlot)?
    };
    assert!(matches!(escaped.storage, PubSubValueStorage::Regional(_)));
    assert_eq!(*escaped, 1);
    let retained = escaped.try_clone()?;
    drop(escaped);
    let refused = publication.candidate(&hub.hub.inner, || {
        factory_calls.set(factory_calls.get() + 1);
        Ok(2)
    });
    assert!(matches!(
        refused,
        Err(PubSubError::Memory(MemoryError::NoSlot))
    ));
    assert_eq!(factory_calls.get(), 0);
    assert!(matches!(
        hub.try_publish_with_storage(publication, 2),
        Err(PubSubError::Memory(MemoryError::NoSlot))
    ));
    drop(retained);
    assert!(matches!(
        hub.try_publish_with_storage(publication, 3),
        Ok(CallbackPublish::Accepted(PublishReport {
            delivered: 1,
            dropped: 0
        }))
    ));
    let last = {
        let mut state = hub
            .hub
            .inner
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        state
            .subscribers
            .values_mut()
            .next()
            .and_then(|subscriber| subscriber.buffered.pop_front())
            .ok_or(MemoryError::NoSlot)?
    };
    assert_eq!(*last, 3);
    drop(last);
    let candidate = publication.candidate(&hub.hub.inner, || {
        factory_calls.set(factory_calls.get() + 1);
        Ok(4)
    })?;
    assert_eq!(factory_calls.get(), 1);
    drop(candidate);
    drop(publication.payloads.reserve::<u8>()?);
    Ok(())
}
