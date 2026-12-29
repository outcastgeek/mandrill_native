//! Inline singleton chunks preserve stream bounds, ordering and scoped retirement.
#[path = "support/stream_memory.rs"]
mod stream_memory;
use effect::memory::{Bytes, MemoryError, MemoryPlan, Partition, RegionId};
use effect::{
    Cancellation, Chunk, DefectKind, Exit, HasCancellation, LibraryDefect,
    PreparedCancellationPool, PreparedScopeLimits, Sink, Stream, effect_future, effect_sync, sink,
    stream,
};
use futures_executor::block_on;
use std::num::NonZeroUsize;
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};

#[path = "support/drive.rs"]
mod drive;

struct Probe {
    pulls: AtomicUsize,
    items: AtomicUsize,
    iterators: AtomicUsize,
}
impl Probe {
    const fn new() -> Self {
        Self {
            pulls: AtomicUsize::new(0),
            items: AtomicUsize::new(0),
            iterators: AtomicUsize::new(0),
        }
    }
    fn reset(&self) {
        self.pulls.store(0, Ordering::SeqCst);
        self.items.store(0, Ordering::SeqCst);
        self.iterators.store(0, Ordering::SeqCst);
    }
}
// Deliberately non-Clone: a One item is moved to its consumer exactly once.
struct Item {
    value: usize,
    probe: &'static Probe,
}
impl Drop for Item {
    fn drop(&mut self) {
        self.probe.items.fetch_add(1, Ordering::SeqCst);
    }
}
struct Items {
    next: usize,
    end: usize,
    probe: &'static Probe,
}
impl Iterator for Items {
    type Item = Item;
    fn next(&mut self) -> Option<Self::Item> {
        self.probe.pulls.fetch_add(1, Ordering::SeqCst);
        if self.next == self.end {
            return None;
        }
        let value = self.next;
        self.next += 1;
        Some(Item {
            value,
            probe: self.probe,
        })
    }
}
impl Drop for Items {
    fn drop(&mut self) {
        self.probe.iterators.fetch_add(1, Ordering::SeqCst);
    }
}
/// Creates a lazy iterable stream of marked values tied to the fixture's release probe.
fn source<R: Send + Sync + 'static>(probe: &'static Probe, count: usize) -> Stream<Item, (), R> {
    stream! { iterable: move || Items {
        next: 1,
        end: count + 1,
        probe,
    }, }
}

#[test]
/// Checks inline collection at zero, one, and overflowing capacity and counts each dropped value.
fn inline_collection_enforces_zero_one_and_overflow_bounds_with_exact_drops()
-> Result<(), &'static str> {
    static PROBE: Probe = Probe::new();
    for (count, limit, succeeds, dropped) in [
        (0, 0, true, 0),
        (1, 0, false, 1),
        (1, 1, true, 1),
        (2, 1, false, 2),
    ] {
        PROBE.reset();
        let stream = source::<()>(&PROBE, count);
        assert_eq!(PROBE.pulls.load(Ordering::SeqCst), 0);
        let memory = stream_memory::StreamMemory::prepare(
            std::num::NonZeroUsize::MIN.saturating_add(count.saturating_sub(1)),
            PreparedScopeLimits {
                finalizers: 1,
                segments: 0,
            },
        )
        .map_err(|_| "stream memory")?;
        let storage = memory
            .construction(|_| ())
            .map_err(|_| "stream construction")?;
        let collected =
            stream.run_collect(&storage, &memory.execution, &memory.output, Some(limit));
        let outcome = block_on(collected.run_with_frames(
            Arc::new(()),
            memory.frames.try_clone().map_err(|_| "stream frames")?,
        ));
        if succeeds {
            let Exit::Success(values) = outcome else {
                return Err("bounded singleton collection failed");
            };
            assert_eq!(values.len(), count);
            assert_eq!(PROBE.items.load(Ordering::SeqCst), 0);
            drop(values);
        } else {
            assert!(
                matches!(outcome, Exit::Die(defect) if defect.kind() == DefectKind::Library(LibraryDefect::StreamCollectionLimitExceeded))
            );
        }
        assert_eq!(PROBE.items.load(Ordering::SeqCst), dropped);
        assert_eq!(PROBE.iterators.load(Ordering::SeqCst), 1);
    }
    Ok(())
}

#[test]
/// Checks that inline mapping and folding defer work and preserve source order.
fn inline_map_effect_and_fold_are_lazy_and_preserve_order() -> Result<(), String> {
    static PROBE: Probe = Probe::new();
    static ORDER: AtomicUsize = AtomicUsize::new(0);
    let scope_memory = stream_memory::StreamMemory::<usize, ()>::prepare_scopes(
        NonZeroUsize::MIN,
        PreparedScopeLimits {
            finalizers: 1,
            segments: 0,
        },
        2,
    )
    .map_err(|error| format!("stream memory: {error:?}"))?;
    let scope_storage = scope_memory
        .construction::<()>(|error| std::panic::resume_unwind(Box::new(format!("inline stream fixture storage: {error:?}"))))
        .map_err(|error| format!("stream construction: {error:?}"))?;
    let _ = &scope_memory.output;
    let mapped = stream! { map_effect; stream: source::<()>(&PROBE, 3), map_effect: |item: Item| {
        effect_sync! { once; body: move || {
            let value = item.value;
            let _ = ORDER.try_update(Ordering::SeqCst, Ordering::SeqCst, |order| Some(order * 10 + value));
            drop(item);
            value * 2
        }, }
    }, };
    let sink: Sink<usize, usize, (), ()> =
        sink! { fold; initial: || 0, step |state, value| { state * 10 + value }, };
    let program = sink.run(&scope_storage, &scope_memory.execution, mapped);
    assert_eq!(ORDER.load(Ordering::SeqCst), 0);
    assert_eq!(PROBE.pulls.load(Ordering::SeqCst), 0);
    let outcome = block_on(program.run_with_frames(
        Arc::new(()),
        scope_memory
            .frames
            .try_clone()
            .map_err(|error| format!("stream frames: {error:?}"))?,
    ));
    assert!(
        matches!(outcome, Exit::Success(246)),
        "inline stream result: {outcome:?}"
    );
    assert_eq!(ORDER.load(Ordering::SeqCst), 123);
    assert_eq!(PROBE.items.load(Ordering::SeqCst), 3);
    assert_eq!(PROBE.iterators.load(Ordering::SeqCst), 1);
    assert_eq!(scope_memory.scopes.active(), 0);
    Ok(())
}

struct Env {
    cancellation: Cancellation,
}
impl HasCancellation for Env {
    fn cancellation(&self) -> &Cancellation {
        &self.cancellation
    }
}
#[test]
/// Checks that cold abandonment and pending cancellation release only values already owned by the stream.
fn abandoning_cold_stream_and_cancelling_pending_one_release_only_owned_items()
-> Result<(), MemoryError> {
    static PROBE: Probe = Probe::new();
    static ENTERED: AtomicUsize = AtomicUsize::new(0);
    const REGION: RegionId = RegionId(94);
    let prepared = MemoryPlan::new(
        Bytes::new(64 * 1024),
        &[Partition {
            id: REGION,
            capacity: Bytes::new(64 * 1024),
        }],
    )?
    .metadata(REGION)?
    .prepare()?;
    let tokens = PreparedCancellationPool::prepare(&prepared, REGION, 1, 4)?;
    let environment = Arc::new(Env {
        cancellation: tokens.reserve()?,
    });
    let _memory = prepared.seal();
    let cold = source::<Env>(&PROBE, 3);
    let cold_memory = stream_memory::StreamMemory::prepare(
        std::num::NonZeroUsize::MIN.saturating_add(2),
        PreparedScopeLimits {
            finalizers: 1,
            segments: 0,
        },
    )?;
    let cold_storage = cold_memory.construction(|_| ())?;
    let cold_program = cold.run_collect(
        &cold_storage,
        &cold_memory.execution,
        &cold_memory.output,
        None,
    );
    let unpolled = cold_program
        .run_cancellable_with_frames(Arc::clone(&environment), cold_memory.frames.try_clone()?);
    drop(unpolled);
    drop(cold_program);
    drop(cold_storage);
    drop(cold_memory);
    assert_eq!(PROBE.pulls.load(Ordering::SeqCst), 0);
    assert_eq!(PROBE.iterators.load(Ordering::SeqCst), 0);
    let stream = stream! { map_effect; stream: cold, map_effect: |item: Item| {
        effect_future! { once; body: move |cancellation: Cancellation| async move {
            ENTERED.fetch_add(1, Ordering::SeqCst);
            let _ = cancellation.cancelled().await;
            let value = item.value;
            drop(item);
            value
        }, }
    }, };
    let memory = stream_memory::StreamMemory::prepare(
        std::num::NonZeroUsize::MIN.saturating_add(2),
        PreparedScopeLimits {
            finalizers: 1,
            segments: 0,
        },
    )?;
    let storage = memory.construction(|_| ())?;
    let collected = stream.run_collect(&storage, &memory.execution, &memory.output, None);
    let mut running = std::pin::pin!(
        collected.run_cancellable_with_frames(Arc::clone(&environment), memory.frames.try_clone()?)
    );
    drive::until(running.as_mut(), || ENTERED.load(Ordering::SeqCst) == 1);
    assert_eq!(PROBE.items.load(Ordering::SeqCst), 0);
    assert!(environment.cancellation.request());
    assert!(matches!(block_on(running.as_mut()), Exit::Interrupted));
    assert_eq!(PROBE.pulls.load(Ordering::SeqCst), 1);
    assert_eq!(PROBE.items.load(Ordering::SeqCst), 1);
    assert_eq!(PROBE.iterators.load(Ordering::SeqCst), 1);
    Ok(())
}

#[test]
/// Checks that iteration transfers owned, non-cloneable values without building a separate batch.
fn inline_chunk_iterator_moves_non_clone_payload_without_an_intermediate_batch()
-> Result<(), &'static str> {
    static PROBE: Probe = Probe::new();
    let mut values = Chunk::One(Item {
        value: 7,
        probe: &PROBE,
    })
    .into_iter();
    let item = values.next().ok_or("inline item missing")?;
    assert_eq!(item.value, 7);
    assert!(values.next().is_none());
    drop(values);
    assert_eq!(PROBE.items.load(Ordering::SeqCst), 0);
    drop(item);
    assert_eq!(PROBE.items.load(Ordering::SeqCst), 1);
    Ok(())
}
