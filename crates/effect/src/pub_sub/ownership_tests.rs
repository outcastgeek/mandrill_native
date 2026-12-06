//! Control ownership and descriptor provisioning also use the selected region.
use super::*;
use crate::memory::{Bytes, MemoryPlan, Partition, RegionId};
use crate::telemetry::counted_test_allocations;

#[test]
/// Check that cold regional hub ownership, publication and close remain allocation-free.
fn cold_hub_control_descriptors_aliases_publish_close_and_drop_allocate_nothing()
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
    let (result, allocations) = counted_test_allocations(|| {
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
        let alias = hub.try_clone()?;
        let delivery = alias.prepare_subscriptions(&memory, region, 1)?;
        let metadata = memory.frames(
            region,
            1,
            std::alloc::Layout::new::<SubscriptionInner<u8>>(),
        )?;
        let subscription = alias.hub.subscribe_now_regional(
            metadata.reserve()?,
            delivery.buffers.try_checkout()?,
            PubSubError::Memory,
        )?;
        let recipes = memory.frames(region, 4, std::alloc::Layout::from_size_align(4096, 8)?)?;
        let construction = crate::effect! {construction;environment: &recipes,select: |frames| frames,on_capacity: PubSubError::Memory,}?;
        drop(subscription.take_with_storage(&construction));
        drop(subscription.pull_chunk_with_storage(&construction));
        drop(subscription.unsubscribe_with_storage(&construction));
        drop(construction);
        drop(recipes);
        let publication = alias.prepare_publications(
            &memory,
            region,
            PubSubPublicationCapacity {
                publishers: 1,
                subscribers: 1,
                retained_values: 1,
            },
        )?;
        let cleanup = alias.prepare_shutdown(
            &memory,
            region,
            PubSubShutdownCapacity {
                operations: 1,
                subscribers: 1,
                retired_values: 1,
            },
        )?;
        drop(hub);
        assert!(matches!(
            alias.try_publish_with_storage(&publication, 4),
            Ok(CallbackPublish::Accepted(_))
        ));
        assert!(cleanup.close(&alias.hub.inner, PubSubShutdown::Discard)?);
        drop(subscription);
        drop(cleanup);
        drop(publication);
        drop(metadata);
        drop(delivery);
        drop(alias);
        Ok::<_, Box<dyn std::error::Error>>(())
    });
    result?;
    assert_eq!(allocations, 0);
    Ok(())
}

#[test]
/// Require a typed provisioning refusal when the region cannot back the hub.
fn hub_provisioning_refuses_insufficient_region_without_global_fallback()
-> Result<(), Box<dyn std::error::Error>> {
    let region = RegionId(0);
    let bytes = Bytes::new(4096);
    let memory = MemoryPlan::new(
        bytes,
        &[Partition {
            id: region,
            capacity: bytes,
        }],
    )?
    .metadata(region)?
    .prepare()?;
    let (result, allocations) = counted_test_allocations(|| {
        PubSub::<u8>::new_with_memory(
            PubSubOptions {
                capacity: NonZeroUsize::MIN,
                overflow: PubSubOverflow::DropNewest,
                replay: ReplayPolicy::None,
            },
            &memory,
            region,
            PubSubMemoryCapacity {
                subscriptions: 1,
                publication_waiters: 1000,
                take_waiters_per_subscription: 0,
            },
        )
    });
    assert!(matches!(result, Err(PubSubError::Memory(_))));
    assert_eq!(allocations, 0);
    Ok(())
}
