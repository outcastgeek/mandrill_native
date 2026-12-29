//! Cold prepared cancellation must not initialize native gates or event backing.
#![cfg(test)]
use super::*;
use crate::memory::{MemoryPlan, Partition};
use crate::telemetry::counted_test_allocations;
use std::sync::Arc;
use std::sync::atomic::AtomicUsize;
use std::task::{Context, Poll, Wake, Waker};

#[test]
/// Verify that an ordinary weak cancellation link does not extend its ancestor's lifetime.
fn ordinary_weak_links_expire_without_retaining_ancestors() -> Result<(), MemoryError> {
    let root = Cancellation::try_new()?;
    let child = root.try_child()?;
    let weak = |cancellation: &Cancellation| match &cancellation.state {
        Node::Ordinary(state) => state.downgrade(),
        Node::Prepared(_) => Err(MemoryError::Closed),
    };
    let weak_root = weak(&root)?;
    let weak_child = weak(&child)?;

    assert_eq!(root.state.children.lock().ordinary.len(), 1);
    assert!(root.request());
    assert!(child.is_requested());
    assert!(root.try_child()?.is_requested());
    assert!(root.state.children.lock().ordinary.is_empty());
    drop(root);
    assert!(weak_root.is_live());
    drop(child);
    assert!(!weak_child.is_live());
    assert!(!weak_root.is_live());
    Ok(())
}

/// Prepare the bounded region shared by the cancellation fixtures.
fn memory() -> Result<PreparedMemory<'static>, MemoryError> {
    let bytes = Bytes::new(128 * 1024);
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
/// Waker observing delivery count without retaining cancellation state.
struct WakeCount(/** Number of wake notifications delivered to this observer. */ AtomicUsize);
impl Wake for WakeCount {
    /// Count a wake that consumes a waker reference.
    fn wake(self: Arc<Self>) {
        self.wake_by_ref();
    }
    /// Count a wake without transferring the observer.
    fn wake_by_ref(self: &Arc<Self>) {
        self.0.fetch_add(1, Ordering::Relaxed);
    }
}

#[test]
/// Check that direct cancellation links propagate requests and refund storage without allocating.
fn direct_link_cancels_and_refunds_without_allocating() -> Result<(), MemoryError> {
    let memory = memory()?;
    let bank = PreparedCancellationBank::prepare_groups(&memory, RegionId(0), 2, 1, 1, 1)?;
    let roots = PreparedCancellationPool::prepare(&memory, RegionId(0), 2, 0)?;
    let wake = Arc::new(WakeCount(AtomicUsize::new(0)));
    let waker = Waker::from(Arc::clone(&wake));
    for (first, second) in [
        (Cancellation::try_new()?, Cancellation::try_new()?),
        (roots.reserve()?, roots.reserve()?),
    ] {
        let (result, allocations) = counted_test_allocations(|| {
            let child = bank.reserve_linked(&first)?;
            assert!(matches!(
                bank.reserve_linked(&first),
                Err(MemoryError::NoSlot)
            ));
            assert!(matches!(
                bank.reserve_linked(&second),
                Err(MemoryError::NoSlot)
            ));
            drop(child);

            let child = bank.reserve_linked(&second)?;
            let mut wait = child.reserve_prepared_wait_owned()?;
            let mut pending = std::pin::pin!(wait.wait_ref());
            let mut context = Context::from_waker(&waker);
            assert_eq!(pending.as_mut().poll(&mut context), Poll::Pending);
            assert!(second.request());
            assert!(!first.is_requested());
            assert_eq!(pending.as_mut().poll(&mut context), Poll::Ready(()));
            assert!(bank.reserve_linked(&second)?.is_requested());
            Ok::<_, MemoryError>(())
        });
        result?;
        assert_eq!(allocations, 0);
    }
    assert_eq!(wake.0.load(Ordering::Relaxed), 2);
    Ok(())
}

#[test]
/// Count allocations while reserving, listening to, requesting, and recycling a detached token.
fn cold_detached_reserve_listen_request_repeat_drop_and_reuse_allocate_nothing()
-> Result<(), MemoryError> {
    let memory = memory()?;
    let pool = PreparedCancellationPool::prepare(&memory, RegionId(0), 1, 1)?;
    let wake = Arc::new(WakeCount(AtomicUsize::new(0)));
    let waker = Waker::from(wake.clone());
    let (result, allocations) = counted_test_allocations(|| {
        let mut address = None;
        for _ in 0..2 {
            let child = pool.reserve()?;
            if let Some(previous) = address {
                assert_eq!(child.state.address(), previous);
            }
            address = Some(child.state.address());
            assert!(!child.is_requested());
            {
                let first = child.reserve_prepared_wait_owned()?;
                assert!(matches!(
                    child.reserve_prepared_wait_owned(),
                    Err(MemoryError::NoSlot)
                ));
                drop(first);
                let mut admitted = child.reserve_prepared_wait_owned()?;
                let mut wait = std::pin::pin!(admitted.wait_ref());
                let mut cx = Context::from_waker(&waker);
                assert_eq!(wait.as_mut().poll(&mut cx), Poll::Pending);
                assert!(child.request());
                assert!(!child.request());
                assert_eq!(wait.as_mut().poll(&mut cx), Poll::Ready(()));
            }
            drop(child);
        }
        Ok::<_, MemoryError>(())
    });
    result?;
    assert_eq!(wake.0.load(Ordering::Relaxed), 2);
    assert_eq!(allocations, 0);
    Ok(())
}

#[test]
/// Check detached reservation and recycling when no observer is registered.
fn cold_detached_without_listeners_requests_and_reuses_without_allocating()
-> Result<(), MemoryError> {
    let memory = memory()?;
    let pool = PreparedCancellationPool::prepare(&memory, RegionId(0), 1, 0)?;
    let (result, allocations) = counted_test_allocations(|| {
        let child = pool.reserve()?;
        assert!(child.request());
        assert!(!child.request());
        drop(child);
        let reused = pool.reserve()?;
        assert!(!reused.is_requested());
        assert!(reused.request());
        drop(reused);
        Ok::<_, MemoryError>(())
    });
    result?;
    assert_eq!(allocations, 0);
    Ok(())
}

#[test]
/// Assert allocation-free linked child registration, propagation, unlinking, and reuse.
fn linked_child_registration_propagation_unlink_and_reuse_allocate_nothing()
-> Result<(), MemoryError> {
    let memory = memory()?;
    let bank = PreparedCancellationBank::prepare(&memory, RegionId(0), 1, 1)?;
    let parent = Cancellation::try_new()?;
    // Binding and child operations must stay strictly inside prepared storage with zero heap allocations.
    let (result, allocations) = counted_test_allocations(|| {
        let loader = bank.bind(&parent)?;
        let child = loader.child()?;
        assert!(!child.is_requested());
        assert!(loader.request());
        assert!(child.is_requested());
        assert!(!child.request());
        drop(child);
        let reused = loader.child()?;
        assert!(reused.is_requested());
        drop(reused);
        Ok::<_, MemoryError>(())
    });
    result?;
    assert_eq!(allocations, 0);
    Ok(())
}

#[test]
/// Verify that retirement and requests on each prepared group stay independent.
fn prepared_groups_keep_parent_requests_and_retirement_independent() -> Result<(), MemoryError> {
    let memory = memory()?;
    let bank = PreparedCancellationBank::prepare_groups(&memory, RegionId(0), 4, 1, 2, 2)?;
    let first_parent = Cancellation::try_new()?;
    let second_parent = Cancellation::try_new()?;
    let bind = |parent: &Cancellation| bank.bind(parent);
    let first = bind(&first_parent)?;
    let second = bind(&second_parent)?;
    let left = first.child()?;
    let right = first.child()?;
    let sibling = second.child()?;
    drop(first);
    assert!(matches!(bind(&second_parent), Err(MemoryError::NoSlot)));
    drop(left);
    assert!(matches!(bind(&second_parent), Err(MemoryError::NoSlot)));
    assert!(first_parent.request());
    assert!(right.is_requested());
    assert!(!sibling.is_requested());

    // Propagation releases the link list even while a cancelled child is retained.
    let reused = bind(&second_parent)?;
    let fresh = reused.child()?;
    assert!(!fresh.is_requested());
    assert!(second_parent.request());
    assert!(fresh.is_requested() && sibling.is_requested());
    drop((fresh, sibling, right, reused, second));
    assert_eq!(bank.usage().active, 0);
    Ok(())
}

#[test]
/// Check strict admission rejects ordinary tokens and refuses a full observer pool.
fn strict_wait_admission_refuses_ordinary_tokens_and_full_listener_pools() -> Result<(), MemoryError>
{
    let ordinary = Cancellation::try_new()?;
    let (result, allocations) = counted_test_allocations(|| ordinary.reserve_prepared_wait_owned());
    assert!(matches!(result, Err(MemoryError::MissingRuntimeStorage)));
    assert_eq!(allocations, 0);
    let memory = memory()?;
    let pool = PreparedCancellationPool::prepare(&memory, RegionId(0), 1, 1)?;
    let child = pool.reserve()?;
    let first = child.reserve_prepared_wait_owned()?;
    assert!(matches!(
        child.reserve_prepared_wait_owned(),
        Err(MemoryError::NoSlot)
    ));
    drop(first);
    let _recovered = child.reserve_prepared_wait_owned()?;
    Ok(())
}

#[test]
/// Race unlink against request and check that recycled generations retain coherent metadata.
fn concurrent_unlink_and_request_keep_metadata_and_recycled_generations_consistent()
-> Result<(), MemoryError> {
    /// Number of fresh unlink/request races to exercise.
    const ATTEMPTS: usize = 32;
    for _ in 0..ATTEMPTS {
        let memory = memory()?;
        let bank = PreparedCancellationBank::prepare(&memory, RegionId(0), 1, 0)?;
        let parent = Cancellation::try_new()?;
        let loader = bank.bind(&parent)?;
        let child = loader.child()?;
        let barrier = std::sync::Barrier::new(2);
        std::thread::scope(|scope| {
            let unlink = scope.spawn(|| {
                barrier.wait();
                counted_test_allocations(|| child.unlink()).1
            });
            barrier.wait();
            let (_, requested_allocations) = counted_test_allocations(|| loader.request());
            assert_eq!(requested_allocations, 0);
            assert_eq!(unlink.join().ok(), Some(0));
        });
        drop(child);
        let reused = loader.child()?;
        assert!(reused.is_requested());
    }
    Ok(())
}

#[test]
/// Prepared tokens refuse `cancelled()` without falling back to global-heap event listeners when exhausted.
fn prepared_cancelled_refuses_without_heap_fallback_and_races_cleanly_when_admitted()
-> Result<(), MemoryError> {
    /// Number of registration/request interleavings attempted with an admitted prepared observer.
    const ATTEMPTS: usize = 64;
    let memory = memory()?;
    let zero_pool = PreparedCancellationPool::prepare(&memory, RegionId(0), 1, 0)?;
    let exhausted = zero_pool.reserve()?;
    let wake = Arc::new(WakeCount(AtomicUsize::new(0)));
    let waker = Waker::from(wake);
    let (poll_result, allocations) = counted_test_allocations(|| {
        let mut wait = std::pin::pin!(exhausted.cancelled());
        let mut cx = Context::from_waker(&waker);
        wait.as_mut().poll(&mut cx)
    });
    assert_eq!(poll_result, Poll::Ready(Err(MemoryError::NoSlot)));
    assert_eq!(allocations, 0);

    for _ in 0..ATTEMPTS {
        let pool = PreparedCancellationPool::prepare(&memory, RegionId(0), 1, 1)?;
        let child = pool.reserve()?;
        let wake = Arc::new(WakeCount(AtomicUsize::new(0)));
        let waker = Waker::from(wake.clone());
        let start = std::sync::Barrier::new(2);
        let requested = std::sync::Barrier::new(2);
        std::thread::scope(|scope| {
            let waiter = scope.spawn(|| {
                start.wait();
                let mut wait = std::pin::pin!(child.cancelled());
                let mut cx = Context::from_waker(&waker);
                let first = wait.as_mut().poll(&mut cx);
                requested.wait();
                if first.is_pending() {
                    assert_eq!(wake.0.load(Ordering::Relaxed), 1);
                    assert_eq!(wait.as_mut().poll(&mut cx), Poll::Ready(Ok(())));
                } else {
                    assert_eq!(first, Poll::Ready(Ok(())));
                }
            });
            start.wait();
            assert!(child.request());
            requested.wait();
            assert!(waiter.join().is_ok());
        });
    }
    Ok(())
}

#[test]
/// Exact partition demand for detached and grouped banks funds preparation with zero slack.
fn exact_partition_bytes_fund_prepared_cancellation_bank_without_slack() -> Result<(), MemoryError>
{
    let region = RegionId::named("cancel-exact");
    let control = MemoryPlan::new(
        Bytes::new(0),
        &[Partition {
            id: region,
            capacity: Bytes::new(0),
        }],
    )?
    .control_layout_in::<std::alloc::System>()?;
    let alignment = std::mem::align_of::<usize>().max(control.align());
    let header_bytes = Layout::from_size_align(control.size(), alignment)
        .map_err(|_| MemoryError::InvalidLayout)?
        .pad_to_align()
        .size();
    let detached_bytes = PreparedCancellationBank::detached_partition_bytes(3, 2)?;
    let grouped_bytes = PreparedCancellationBank::group_partition_bytes(4, 2, 2, 3)?;
    let total = Bytes::new(header_bytes)
        .checked_add(detached_bytes)?
        .checked_add(grouped_bytes)?;
    let memory = MemoryPlan::new(
        total,
        &[Partition {
            id: region,
            capacity: total,
        }],
    )?
    .metadata(region)?
    .alignment(alignment)?
    .prepare()?;
    let _detached = PreparedCancellationBank::prepare_detached(&memory, region, 3, 2)?;
    let _grouped = PreparedCancellationBank::prepare_groups(&memory, region, 4, 2, 2, 3)?;
    Ok(())
}

#[test]
/// Keep the admitted observer reserved until the canceled wait owner is dropped.
fn cancelled_wait_future_retains_the_admitted_observer_until_owner_drop() -> Result<(), MemoryError>
{
    let memory = memory()?;
    let pool = PreparedCancellationPool::prepare(&memory, RegionId(0), 1, 1)?;
    let child = pool.reserve()?;
    let wake = Arc::new(WakeCount(AtomicUsize::new(0)));
    let waker = Waker::from(wake.clone());
    let mut admitted = child.reserve_prepared_wait_owned()?;
    {
        let mut wait = std::pin::pin!(admitted.wait_ref());
        assert_eq!(
            wait.as_mut().poll(&mut Context::from_waker(&waker)),
            Poll::Pending
        );
    }
    assert!(matches!(
        child.reserve_prepared_wait_owned(),
        Err(MemoryError::NoSlot)
    ));
    assert!(child.request());
    assert_eq!(wake.0.load(Ordering::Relaxed), 1);
    {
        let mut wait = std::pin::pin!(admitted.wait_ref());
        assert_eq!(
            wait.as_mut().poll(&mut Context::from_waker(&waker)),
            Poll::Ready(())
        );
    }
    {
        let mut wait = std::pin::pin!(admitted.wait_ref());
        assert_eq!(
            wait.as_mut().poll(&mut Context::from_waker(&waker)),
            Poll::Ready(())
        );
    }
    Ok(())
}
