//! Pending regional notifications use bounded listeners and return them on drop.
use super::*;
use crate::memory::{Bytes, MemoryError, MemoryPlan, Partition, RegionId};
use crate::telemetry::counted_test_allocations;
use std::future::Future;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::task::{Context, Poll, Wake, Waker};

/// Prepare the region used to isolate notification, metadata, and delivery storage.
fn memory() -> Result<crate::memory::PreparedMemory<'static>, MemoryError> {
    let bytes = Bytes::new(256 * 1024);
    MemoryPlan::new(
        bytes,
        &[Partition {
            id: RegionId(0),
            capacity: bytes,
        }],
    )?
    .metadata(RegionId(0))?
    .prepare()
}
/// Select a one-item backpressured hub with no replay history.
fn options() -> PubSubOptions {
    PubSubOptions {
        capacity: NonZeroUsize::MIN,
        overflow: PubSubOverflow::Backpressure,
        replay: ReplayPolicy::None,
    }
}
/// Waker that records how often a waiter is notified.
struct WakeCount(/** Number of delivered wake notifications. */ AtomicUsize);
impl Wake for WakeCount {
    /// Count a wake delivered through an owned waker.
    fn wake(self: Arc<Self>) {
        self.wake_by_ref();
    }
    /// Count a wake without transferring observer ownership.
    fn wake_by_ref(self: &Arc<Self>) {
        self.0.fetch_add(1, Ordering::Relaxed);
    }
}

#[test]
/// Verify that subscription, waiting, cancellation, and recycling need no global allocation.
fn cold_regional_subscribe_wait_cancel_drop_and_reuse_allocate_nothing()
-> Result<(), Box<dyn std::error::Error>> {
    let memory = memory()?;
    let region = RegionId(0);
    let hub = PubSub::<u8>::new_with_memory(
        options(),
        &memory,
        region,
        PubSubMemoryCapacity {
            subscriptions: 1,
            publication_waiters: 1,
            take_waiters_per_subscription: 1,
        },
    )?;
    let delivery = hub.prepare_subscriptions(&memory, region, 1)?;
    let metadata = memory.frames(
        region,
        1,
        std::alloc::Layout::new::<SubscriptionInner<u8>>(),
    )?;
    let cancellations = crate::PreparedCancellationPool::prepare(&memory, region, 1, 1)?;
    let wake = Arc::new(WakeCount(AtomicUsize::new(0)));
    let waker = Waker::from(wake.clone());
    let (result, allocations) = counted_test_allocations(|| {
        for _ in 0..2 {
            let cancellation = cancellations.reserve()?;
            let subscription = hub.subscribe_now_regional(
                metadata.reserve()?,
                delivery.buffers.try_checkout()?,
                PubSubError::Memory,
            )?;
            {
                let mut taking = pin!(subscription.inner.take(cancellation.try_clone()?, false));
                let mut cx = Context::from_waker(&waker);
                assert!(matches!(taking.as_mut().poll(&mut cx), Poll::Pending));
                assert!(matches!(
                    subscription.inner.changed.listen(),
                    Err(MemoryError::NoSlot)
                ));
                assert!(cancellation.request());
                assert!(matches!(
                    taking.as_mut().poll(&mut cx),
                    Poll::Ready(Exit::Interrupted)
                ));
            }
            drop(subscription);
            drop(cancellation);
        }
        Ok::<_, Box<dyn std::error::Error>>(())
    });
    result?;
    assert_eq!(allocations, 0);
    assert_eq!(wake.0.load(Ordering::Relaxed), 2);
    Ok(())
}

#[test]
/// Require refusal with no waiters while keeping an already buffered publication available.
fn zero_waiter_bounds_refuse_without_consuming_buffered_publication()
-> Result<(), Box<dyn std::error::Error>> {
    let memory = memory()?;
    let region = RegionId(0);
    let hub = PubSub::<u8>::new_with_memory(
        options(),
        &memory,
        region,
        PubSubMemoryCapacity {
            subscriptions: 1,
            publication_waiters: 0,
            take_waiters_per_subscription: 0,
        },
    )?;
    let subscription = hub.subscribe_now()?;
    let publication = hub.prepare_publications(
        &memory,
        region,
        PubSubPublicationCapacity {
            publishers: 1,
            subscribers: 1,
            retained_values: 2,
        },
    )?;
    let cancellations = crate::PreparedCancellationPool::prepare(&memory, region, 1, 1)?;
    let cancellation = cancellations.reserve()?;
    let waker = Waker::noop();
    let mut cx = Context::from_waker(waker);
    {
        let mut taking = pin!(subscription.inner.take(cancellation.try_clone()?, false));
        assert!(matches!(
            taking.as_mut().poll(&mut cx),
            Poll::Ready(Exit::Fail(PubSubError::Memory(MemoryError::NoSlot)))
        ));
    }
    for (value, accepted) in [(1, true), (2, false)] {
        let buffers = publication.reserve(&hub.inner)?;
        let mut publishing = pin!(hub.inner.publish(
            PubSubValue::ordinary(value),
            cancellation.try_clone()?,
            None,
            Some(buffers),
            false
        ));
        if accepted {
            assert!(matches!(
                publishing.as_mut().poll(&mut cx),
                Poll::Ready(Exit::Success(PublishReport {
                    delivered: 1,
                    dropped: 0
                }))
            ));
        } else {
            assert!(matches!(
                publishing.as_mut().poll(&mut cx),
                Poll::Ready(Exit::Fail(PubSubError::Memory(MemoryError::NoSlot)))
            ));
        }
    }
    {
        let state = hub
            .inner
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let subscriber = state
            .subscribers
            .values()
            .next()
            .ok_or(MemoryError::NoSlot)?;
        let len = subscriber.buffered.len();
        let first = subscriber.buffered.iter().next().map(|value| **value);
        drop(state);
        assert_eq!(len, 1);
        assert_eq!(first, Some(1));
    }
    // A ready item requires no pending-listener slot, even at a zero bound.
    let mut taking = pin!(subscription.inner.take(cancellation, false));
    assert!(
        matches!(taking.as_mut().poll(&mut cx), Poll::Ready(Exit::Success(SubscriptionEvent::Item(value))) if *value == 1)
    );
    Ok(())
}

#[test]
/// Check that prepared notification wakes a blocked consumer from another thread.
fn prepared_notification_wakes_consumer_from_another_thread()
-> Result<(), Box<dyn std::error::Error>> {
    let memory = memory()?;
    let region = RegionId(0);
    let hub = PubSub::<u8>::new_with_memory(
        options(),
        &memory,
        region,
        PubSubMemoryCapacity {
            subscriptions: 1,
            publication_waiters: 1,
            take_waiters_per_subscription: 1,
        },
    )?;
    let subscription = hub.subscribe_now()?;
    let publication = hub.prepare_publications(
        &memory,
        region,
        PubSubPublicationCapacity {
            publishers: 1,
            subscribers: 1,
            retained_values: 2,
        },
    )?;
    let cancellations = crate::PreparedCancellationPool::prepare(&memory, region, 1, 1)?;
    let cancellation = cancellations.reserve()?;
    let wake = Arc::new(WakeCount(AtomicUsize::new(0)));
    let waker = Waker::from(wake.clone());
    let mut cx = Context::from_waker(&waker);
    let mut taking = pin!(subscription.inner.take(cancellation, false));
    assert!(matches!(taking.as_mut().poll(&mut cx), Poll::Pending));
    std::thread::scope(|scope| {
        scope
            .spawn(|| {
                let buffers = publication.reserve(&hub.inner)?;
                let attempt = {
                    let mut state = hub
                        .inner
                        .state
                        .lock()
                        .unwrap_or_else(std::sync::PoisonError::into_inner);
                    hub.inner.publish_locked(
                        &mut state,
                        &PubSubValue::ordinary(7),
                        None,
                        Some(buffers),
                    )
                };
                match attempt {
                    PublishAttempt::Complete(_, discarded, notifications) => {
                        for notification in notifications {
                            notification.notify_all();
                        }
                        drop(discarded);
                        Ok(())
                    }
                    PublishAttempt::Wait(_) | PublishAttempt::Failed(_) => {
                        Err(PubSubError::Contended)
                    }
                }
            })
            .join()
            .map_err(|_| PubSubError::Contended)?
    })?;
    assert!(wake.0.load(Ordering::Relaxed) > 0);
    assert!(
        matches!(taking.as_mut().poll(&mut cx), Poll::Ready(Exit::Success(SubscriptionEvent::Item(value))) if *value == 7)
    );
    Ok(())
}

#[test]
/// Verify that abandoned and canceled backpressure return listener storage without allocating.
fn backpressure_listener_returns_after_abandonment_and_cancellation_without_allocating()
-> Result<(), Box<dyn std::error::Error>> {
    let memory = memory()?;
    let region = RegionId(0);
    let hub = PubSub::<u8>::new_with_memory(
        options(),
        &memory,
        region,
        PubSubMemoryCapacity {
            subscriptions: 1,
            publication_waiters: 1,
            take_waiters_per_subscription: 0,
        },
    )?;
    let _subscription = hub.subscribe_now()?;
    let publication = hub.prepare_publications(
        &memory,
        region,
        PubSubPublicationCapacity {
            publishers: 1,
            subscribers: 1,
            retained_values: 2,
        },
    )?;
    let cancellations = crate::PreparedCancellationPool::prepare(&memory, region, 1, 1)?;
    let value = Arc::new(2);
    let initial = {
        let mut state = hub
            .inner
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        hub.inner.publish_locked(
            &mut state,
            &PubSubValue::ordinary(1),
            None,
            Some(publication.reserve(&hub.inner)?),
        )
    };
    assert!(matches!(initial, PublishAttempt::Complete(_, _, _)));
    drop(initial);
    let wake = Arc::new(WakeCount(AtomicUsize::new(0)));
    let waker = Waker::from(wake.clone());
    let (result, allocations) = counted_test_allocations(|| {
        let cancellation = cancellations.reserve()?;
        let mut cx = Context::from_waker(&waker);
        {
            let mut publishing = pin!(hub.inner.publish(
                PubSubValue::from(Arc::clone(&value)),
                cancellation.try_clone()?,
                None,
                Some(publication.reserve(&hub.inner)?),
                false,
            ));
            assert!(matches!(publishing.as_mut().poll(&mut cx), Poll::Pending));
            assert!(matches!(
                hub.inner.space_changed.listen(),
                Err(MemoryError::NoSlot)
            ));
        }
        // Abandonment releases both the publisher and cancellation listeners.
        drop(hub.inner.space_changed.listen()?);
        {
            let mut publishing = pin!(hub.inner.publish(
                PubSubValue::from(Arc::clone(&value)),
                cancellation.try_clone()?,
                None,
                Some(publication.reserve(&hub.inner)?),
                false,
            ));
            assert!(matches!(publishing.as_mut().poll(&mut cx), Poll::Pending));
            assert!(cancellation.request());
            assert!(matches!(
                publishing.as_mut().poll(&mut cx),
                Poll::Ready(Exit::Interrupted)
            ));
        }
        drop(hub.inner.space_changed.listen()?);
        Ok::<_, Box<dyn std::error::Error>>(())
    });
    result?;
    assert_eq!(allocations, 0);
    assert_eq!(wake.0.load(Ordering::Relaxed), 1);
    Ok(())
}

#[test]
/// Reject callback gate contention immediately without committing the attempted publication.
fn regional_callback_gate_refuses_contention_without_waiting_or_committing()
-> Result<(), Box<dyn std::error::Error>> {
    let memory = memory()?;
    let region = RegionId(0);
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
    let publication = hub.prepare_publications(
        &memory,
        region,
        PubSubPublicationCapacity {
            publishers: 1,
            subscribers: 1,
            retained_values: 2,
        },
    )?;
    {
        let guard = hub
            .hub
            .inner
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        assert!(matches!(
            hub.try_publish_with_storage(&publication, 9),
            Err(PubSubError::Contended)
        ));
        assert!(!guard.closed);
        assert_eq!(guard.next_id, Some(0));
        assert_eq!(guard.history.len(), 0);
    }
    assert!(matches!(
        hub.try_publish_with_storage(&publication, 10),
        Ok(CallbackPublish::Accepted(_))
    ));
    Ok(())
}
