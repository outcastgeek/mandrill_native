//! Prepared STM payload refusal preserves the committed value and skips updates.

use effect::memory::{MemoryError, RegionId, RunFrames};
use effect::transactional::{
    HasTransactionDomain, PreparedTransactionCapacity, PreparedTxValuePool, TransactionDomain,
    TransactionError, TransactionPolicy,
};
use effect::{Exit, memory, transaction};
use futures_executor::block_on;
use std::alloc::Layout;
use std::num::NonZeroUsize;
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};

const WORK: RegionId = RegionId::named("work");
const ONE: NonZeroUsize = NonZeroUsize::MIN;
const TWO: NonZeroUsize = ONE.saturating_add(1);
const WORK_FRAMES: usize = 16;

struct Environment(Arc<TransactionDomain>);

impl HasTransactionDomain for Environment {
    fn transaction_domain(&self) -> Arc<TransactionDomain> {
        Arc::clone(&self.0)
    }
}

#[test]
/// Checks that an outstanding owner blocks frame reuse before the transaction runs its update callback.
fn retained_value_refuses_old_frame_reuse_before_the_update_callback() -> Result<(), String> {
    let prepared = (memory! {
        total: 256 KiB, mode: prepared, metadata: work, partition work: 256 KiB,
    })
    .and_then(effect::memory::MemoryConfiguration::prepare)
    .map_err(|error| format!("{error:?}"))?;
    let domain = (transaction! {
        prepare_domain;
        memory: &prepared, region: WORK,
        capacity: PreparedTransactionCapacity {
            cells: ONE, reads: ONE, writes: ONE, journals: ONE, retry_waiters: ONE,
        },
    })
    .map_err(|error| format!("{error:?}"))?;
    let values = PreparedTxValuePool::<u32>::prepare(&prepared, WORK, TWO)
        .map_err(|error| format!("{error:?}"))?;
    let reference = domain
        .reference_prepared(0, values)
        .map_err(|error| format!("{error:?}"))?;
    let environment = Arc::new(Environment(Arc::new(domain)));
    let count = Arc::new(AtomicUsize::new(0));
    let calls = Arc::clone(&count);
    let policy = TransactionPolicy { max_conflicts: ONE };
    let read = reference.read::<()>().atomically(policy);
    let update = reference
        .update(move |value| {
            calls.fetch_add(1, Ordering::Relaxed);
            Ok::<_, ()>((*value + 1, ()))
        })
        .map_err(|error| format!("{error:?}"))?
        .atomically(policy);
    let layout = Layout::from_size_align(4096, 8).map_err(|error| error.to_string())?;
    let work = prepared
        .frames(WORK, WORK_FRAMES, layout)
        .map_err(|error| format!("{error:?}"))?;
    let cleanup = prepared
        .frames(WORK, 2, layout)
        .map_err(|error| format!("{error:?}"))?;
    let frames = RunFrames::new(
        work.try_clone().map_err(|error| format!("{error:?}"))?,
        cleanup,
    )
    .and_then(|frames| frames.with_cancellation(&prepared, WORK, 2, 2))
    .map_err(|error| format!("{error:?}"))?;
    let _sealed = prepared.seal();

    // Admit the root origin/two terminal frames plus the ordinary operation's
    // entry and two restore frames, but no transaction suspension.
    let held = (6..WORK_FRAMES)
        .map(|_| work.reserve::<()>())
        .collect::<Result<Vec<_>, _>>()
        .map_err(|error| format!("{error:?}"))?;
    let selected = || frames.try_clone().map_err(|error| format!("{error:?}"));
    assert!(matches!(
        block_on(update.run_with_frames(Arc::clone(&environment), selected()?)),
        Exit::Fail(TransactionError::Memory(MemoryError::NoSlot))
    ));
    assert_eq!(count.load(Ordering::Relaxed), 0);
    assert_eq!(work.active(), held.len());
    drop(held);

    let Exit::Success(retained) =
        block_on(read.run_with_frames(Arc::clone(&environment), selected()?))
    else {
        return Err("initial selected read failed".into());
    };
    assert!(matches!(
        block_on(update.run_with_frames(Arc::clone(&environment), selected()?)),
        Exit::Success(())
    ));
    assert!(matches!(
        block_on(update.run_with_frames(Arc::clone(&environment), selected()?)),
        Exit::Fail(TransactionError::Memory(MemoryError::NoSlot))
    ));
    assert_eq!(*retained, 0);
    assert_eq!(count.load(Ordering::Relaxed), 1);
    let Exit::Success(current) =
        block_on(read.run_with_frames(Arc::clone(&environment), selected()?))
    else {
        return Err("selected read after refusal failed".into());
    };
    assert_eq!(*current, 1);
    drop(retained);
    assert!(matches!(
        block_on(update.run_with_frames(environment, frames)),
        Exit::Success(())
    ));
    assert_eq!(*current, 1);
    assert_eq!(count.load(Ordering::Relaxed), 2);
    assert_eq!(work.active(), 0);
    Ok(())
}
