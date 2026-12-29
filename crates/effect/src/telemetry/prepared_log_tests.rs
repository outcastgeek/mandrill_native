//! Prepared logging preserves redaction and reports regional refusal.
#![cfg(test)]
use super::*;
use crate::memory::{Bytes, MemoryError, MemoryPlan, Partition, RegionId};
use std::sync::atomic::{AtomicUsize, Ordering};

fn pool(
    snapshots: usize,
    annotations: usize,
    bytes: usize,
) -> Result<PreparedTracePool, MemoryError> {
    let region = RegionId(0);
    let capacity = Bytes::new(32768);
    let memory = MemoryPlan::new(
        capacity,
        &[Partition {
            id: region,
            capacity,
        }],
    )?
    .metadata(region)?
    .prepare_in(
        PROCESS_ALLOCATOR
            .active_region_allocator()
            .ok_or(MemoryError::MissingRuntimeStorage)?,
    )?;
    PreparedTracePool::prepare(
        &memory,
        region,
        PreparedTraceCapacity {
            snapshots,
            annotations,
            bytes_per_snapshot: Bytes::new(bytes),
        },
    )
}
fn prepared<R, W>(
    minimum: LogLevel,
    diagnostics: Diagnostics,
    pool: PreparedTracePool,
    redact: R,
    write: W,
) -> Result<Logger, MemoryError>
where
    R: Fn(&PreparedTraceContext, &mut PreparedTraceAnnotations<'_>) -> Result<(), Defect>
        + Send
        + Sync
        + 'static,
    W: Fn(&PreparedLogEvent<'_>) -> Result<(), Defect> + Send + Sync + 'static,
{
    let region = RegionId(0);
    let capacity = Bytes::new(8192);
    let memory = MemoryPlan::new(
        capacity,
        &[Partition {
            id: region,
            capacity,
        }],
    )?
    .metadata(region)?
    .prepare_in(
        PROCESS_ALLOCATOR
            .active_region_allocator()
            .ok_or(MemoryError::MissingRuntimeStorage)?,
    )?;
    let frames = memory.frames(region, 1, Logger::prepared_layout(&redact, &write))?;
    Logger::new_prepared(&frames, minimum, diagnostics, pool, redact, write)
}

fn diagnostics() -> Diagnostics {
    Diagnostics::new(
        DiagnosticCapacity::Bounded(NonZeroUsize::MIN),
        DiagnosticOverflow::DiscardOldest,
    )
}
fn copy(
    source: &PreparedTraceContext,
    output: &mut PreparedTraceAnnotations<'_>,
) -> Result<(), Defect> {
    for (key, value) in source.annotations() {
        output
            .push(key, value)
            .map_err(|_| Defect::from(crate::LibraryDefect::ProviderCapacityFull))?;
    }
    Ok(())
}

#[test]
fn inherited_context_and_last_overlay_are_redacted_before_emission()
-> Result<(), Box<dyn std::error::Error>> {
    let emitted = Arc::new(AtomicUsize::new(0));
    let observed = emitted.clone();
    let logger = prepared(
        LogLevel::Info,
        diagnostics(),
        pool(2, 4, 256)?,
        |source, output| {
            for (key, value) in source.annotations() {
                if key != "secret" {
                    output
                        .push(key, value)
                        .map_err(|_| Defect::from(crate::LibraryDefect::ProviderCapacityFull))?;
                }
            }
            Ok(())
        },
        move |event| {
            assert_eq!(event.message, "message");
            assert_eq!(event.context.span(), Some("42"));
            assert_eq!(event.context.get("same"), Some("last"));
            assert_eq!(event.context.get("inherited"), Some("kept"));
            assert_eq!(event.context.get("secret"), None);
            assert_eq!(
                event
                    .context
                    .annotations()
                    .map(|(key, _)| key)
                    .collect::<Vec<_>>(),
                ["inherited", "same"]
            );
            observed.fetch_add(1, Ordering::Relaxed);
            Ok(())
        },
    )?;
    let inherited = TraceContext {
        annotations: SharedAnnotations::new(Annotations::from([
            ("same".into(), "original".into()),
            ("inherited".into(), "kept".into()),
            ("secret".into(), "hidden".into()),
        ])),
        span: Some(SpanId::from_u64(42)),
    };
    logger.emit_prepared(
        LogLevel::Info,
        "message",
        Some(&inherited),
        &[("same", "first"), ("same", "last")],
    )?;
    assert_eq!(emitted.load(Ordering::Relaxed), 1);
    Ok(())
}

#[test]
fn filtering_precedes_storage_admission_and_exhaustion_is_an_error() -> Result<(), MemoryError> {
    let calls = Arc::new(AtomicUsize::new(0));
    let observed = Arc::clone(&calls);
    let logger = prepared(
        LogLevel::Warn,
        diagnostics(),
        pool(1, 2, 64)?,
        copy,
        move |_| {
            observed.fetch_add(1, Ordering::Relaxed);
            Ok(())
        },
    )?;
    logger.emit_prepared(LogLevel::Info, "filtered", None, &[])?;
    assert_eq!(
        logger.emit_prepared(LogLevel::Warn, "refused", None, &[]),
        Err(MemoryError::NoSlot)
    );
    assert_eq!(calls.load(Ordering::Relaxed), 0);
    Ok(())
}

#[test]
fn ignored_redactor_write_refusal_prevents_publication() -> Result<(), MemoryError> {
    let calls = Arc::new(AtomicUsize::new(0));
    let observed = Arc::clone(&calls);
    let logger = prepared(
        LogLevel::Info,
        diagnostics(),
        pool(2, 2, 64)?,
        |_, output| {
            let _ = output.push(
                "key",
                "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx",
            );
            Ok(())
        },
        move |_| {
            observed.fetch_add(1, Ordering::Relaxed);
            Ok(())
        },
    )?;
    assert!(
        logger
            .emit_prepared(LogLevel::Info, "message", None, &[])
            .is_err()
    );
    assert_eq!(calls.load(Ordering::Relaxed), 0);
    Ok(())
}

#[test]
fn ordinary_backend_is_never_a_prepared_fallback() {
    let calls = Arc::new(AtomicUsize::new(0));
    let observed = Arc::clone(&calls);
    let logger = Logger::new(
        LogLevel::Info,
        diagnostics(),
        |annotations| Ok(annotations.clone()),
        move |_| {
            observed.fetch_add(1, Ordering::Relaxed);
            Ok(())
        },
    );
    assert_eq!(
        logger.emit_prepared(LogLevel::Info, "message", None, &[]),
        Err(MemoryError::UnsupportedRunContract)
    );
    assert_eq!(calls.load(Ordering::Relaxed), 0);
}

#[test]
fn simultaneous_events_hold_distinct_regional_backing() -> Result<(), Box<dyn std::error::Error>> {
    let entered = Arc::new((std::sync::Mutex::new(0), std::sync::Condvar::new()));
    let arrived = Arc::clone(&entered);
    let checked = Arc::new(AtomicUsize::new(0));
    let observed = Arc::clone(&checked);
    let logger = prepared(
        LogLevel::Info,
        diagnostics(),
        pool(4, 2, 64)?,
        copy,
        move |event| {
            let value = event.context.get("value");
            let reached = {
                let (arrived, changed) = &*arrived;
                let mut count = arrived
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner);
                *count += 1;
                changed.notify_all();
                changed
                    .wait_timeout_while(count, std::time::Duration::from_secs(5), |current| {
                        *current < 2
                    })
                    .map_or_else(
                        |poison| *poison.into_inner().0 >= 2,
                        |(current, _)| *current >= 2,
                    )
            };
            if !reached {
                return Err(Defect::new(
                    "second prepared log event did not reach the backend",
                ));
            }
            assert_eq!(event.context.get("value"), value);
            observed.fetch_add(1, Ordering::SeqCst);
            Ok(())
        },
    )?;
    let emit = |value| {
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(5);
        loop {
            match logger.emit_prepared(LogLevel::Info, value, None, &[("value", value)]) {
                Err(MemoryError::Busy) if std::time::Instant::now() < deadline => {
                    std::thread::yield_now();
                }
                result => return result,
            }
        }
    };
    std::thread::scope(|scope| {
        let left = scope.spawn(|| emit("left"));
        let right = scope.spawn(|| emit("right"));
        assert_eq!(left.join().ok(), Some(Ok(())));
        assert_eq!(right.join().ok(), Some(Ok(())));
    });
    assert_eq!(checked.load(Ordering::SeqCst), 2);
    Ok(())
}

thread_local! {
    static ALLOCATIONS: std::cell::Cell<Option<usize>> = const { std::cell::Cell::new(None) };
}
struct LocalCounter;
fn allocation() {
    let _ = ALLOCATIONS.try_with(|counter| {
        if let Some(count) = counter.get() {
            counter.set(Some(count.saturating_add(1)));
        }
    });
}
static PROCESS_ALLOCATOR: crate::memory::ProgramAllocator =
    crate::memory::ProgramAllocator::with_process_root(crate::memory::Bytes::new(64 * 1024 * 1024));

// SAFETY: every operation forwards the caller's exact allocator contract to
// the process region. Counting uses const-initialized thread-local storage.
unsafe impl std::alloc::GlobalAlloc for LocalCounter {
    unsafe fn alloc(&self, layout: std::alloc::Layout) -> *mut u8 {
        allocation();
        // SAFETY: forwards the valid incoming layout unchanged.
        unsafe { PROCESS_ALLOCATOR.alloc(layout) }
    }
    unsafe fn alloc_zeroed(&self, layout: std::alloc::Layout) -> *mut u8 {
        allocation();
        // SAFETY: forwards the valid incoming layout unchanged.
        unsafe { PROCESS_ALLOCATOR.alloc_zeroed(layout) }
    }
    unsafe fn realloc(&self, pointer: *mut u8, layout: std::alloc::Layout, size: usize) -> *mut u8 {
        allocation();
        // SAFETY: forwards the live pointer, original layout, and new size.
        unsafe { PROCESS_ALLOCATOR.realloc(pointer, layout, size) }
    }
    unsafe fn dealloc(&self, pointer: *mut u8, layout: std::alloc::Layout) {
        // SAFETY: forwards the live allocation and its exact layout.
        unsafe { PROCESS_ALLOCATOR.dealloc(pointer, layout) }
    }
}
#[global_allocator]
static ALLOCATOR: LocalCounter = LocalCounter;

#[test]
fn prepared_constructor_checked_alias_and_emission_allocate_no_global_storage()
-> Result<(), MemoryError> {
    let region = RegionId(0);
    let capacity = Bytes::new(8192);
    let memory = MemoryPlan::new(
        capacity,
        &[Partition {
            id: region,
            capacity,
        }],
    )?
    .metadata(region)?
    .prepare_in(
        PROCESS_ALLOCATOR
            .active_region_allocator()
            .ok_or(MemoryError::MissingRuntimeStorage)?,
    )?;
    let write = |_: &PreparedLogEvent<'_>| Ok(());
    let frames = memory.frames(region, 1, Logger::prepared_layout(&copy, &write))?;
    let snapshots = pool(2, 2, 128)?;
    let diagnostics = diagnostics();
    let diagnostic_alias = diagnostics.clone();
    let snapshots_alias = snapshots.try_clone()?;
    ALLOCATIONS.with(|counter| counter.set(Some(0)));
    let result = (|| {
        let logger =
            Logger::new_prepared(&frames, LogLevel::Info, diagnostics, snapshots, copy, write)?;
        assert!(matches!(
            Logger::new_prepared(
                &frames,
                LogLevel::Info,
                diagnostic_alias,
                snapshots_alias,
                copy,
                write
            ),
            Err(MemoryError::NoSlot)
        ));
        let alias = logger.try_clone()?;
        drop(logger);
        for _ in 0..32 {
            alias.emit_prepared(LogLevel::Info, "message", None, &[("key", "value")])?;
        }
        drop(alias);
        Ok::<_, MemoryError>(())
    })();
    let count = ALLOCATIONS.with(|counter| counter.replace(None));
    result?;
    assert_eq!(count, Some(0));
    assert_eq!(frames.active(), 0);
    Ok(())
}

// Shared only by crate-local allocation regressions; the one test allocator
// counts const-initialized thread-local integers across all unit-test modules.
pub(super) fn counted_allocations<T>(run: impl FnOnce() -> T) -> (T, usize) {
    ALLOCATIONS.with(|counter| counter.set(Some(0)));
    let result = run();
    let count = ALLOCATIONS.with(|counter| counter.replace(None));
    (result, count.unwrap_or(usize::MAX))
}

#[test]
fn stored_redactors_refuse_before_callbacks_and_lend_regional_annotations()
-> Result<(), MemoryError> {
    use crate::internal::destruction::MetadataLock;

    let region = RegionId(0);
    let capacity = Bytes::new(16 * 1024);
    let memory = MemoryPlan::new(
        capacity,
        &[Partition {
            id: region,
            capacity,
        }],
    )?
    .metadata(region)?
    .prepare_in(
        PROCESS_ALLOCATOR
            .active_region_allocator()
            .ok_or(MemoryError::MissingRuntimeStorage)?,
    )?;
    let layout =
        std::alloc::Layout::from_size_align(1024, 8).map_err(|_| MemoryError::InvalidLayout)?;
    let frames = memory.frames(region, 3, layout)?;
    let _memory = memory.seal();

    let log_calls = Arc::new(AtomicUsize::new(0));
    let span_calls = Arc::new(AtomicUsize::new(0));
    let log_output = Arc::clone(&log_calls);
    let span_output = Arc::clone(&span_calls);
    let log_annotations = MetadataLock::new(Some(Annotations::from([(
        Arc::from("key"),
        Arc::from("log"),
    )])));
    let span_annotations = MetadataLock::new(Some(Annotations::from([(
        Arc::from("key"),
        Arc::from("span"),
    )])));

    let logger = Logger::new_with_storage(
        &frames,
        LogLevel::Info,
        diagnostics(),
        move |_| Ok(log_annotations.lock().take().unwrap_or_default()),
        move |event| {
            assert!(matches!(
                event.context.annotations,
                SharedAnnotations::Regional(_)
            ));
            assert_eq!(
                event.context.annotations.get("key").map(AsRef::as_ref),
                Some("log")
            );
            log_output.fetch_add(1, Ordering::SeqCst);
            Ok(())
        },
    )?;
    let tracer = Tracer::new_with_storage(
        &frames,
        diagnostics(),
        move |_| Ok(span_annotations.lock().take().unwrap_or_default()),
        move |event| {
            assert!(matches!(event.annotations, SharedAnnotations::Regional(_)));
            assert_eq!(
                event.annotations.get("key").map(AsRef::as_ref),
                Some("span")
            );
            span_output.fetch_add(1, Ordering::SeqCst);
            Ok(Some(SpanId::from_u64(7)))
        },
        |_| Ok(()),
    )?;
    let log_event = || LogEvent {
        level: LogLevel::Info,
        message: Arc::from("message"),
        context: TraceContext::default(),
    };
    let span_event = || SpanStart {
        name: Arc::from("span"),
        parent: None,
        annotations: SharedAnnotations::Empty,
        time: Duration::ZERO,
    };

    let occupied = frames.reserve::<Annotations>()?;
    logger.emit(log_event());
    assert!(tracer.begin(span_event()).is_none());
    assert_eq!(log_calls.load(Ordering::SeqCst), 0);
    assert_eq!(span_calls.load(Ordering::SeqCst), 0);
    drop(occupied);

    let log_event = log_event();
    let span_event = span_event();
    let ((), log_allocations) = counted_allocations(|| logger.emit(log_event));
    let (span, span_allocations) = counted_allocations(|| tracer.begin(span_event));
    assert_eq!(span, Some(SpanId::from_u64(7)));
    assert_eq!(log_calls.load(Ordering::SeqCst), 1);
    assert_eq!(span_calls.load(Ordering::SeqCst), 1);
    assert_eq!((log_allocations, span_allocations), (0, 0));
    assert_eq!(frames.active(), 2);
    Ok(())
}

#[test]
fn draining_ordinary_diagnostics_transfers_the_buffer_in_order() {
    use crate::{DefectKind, LibraryDefect};

    let diagnostics = Diagnostics::new(
        DiagnosticCapacity::Bounded(NonZeroUsize::MIN.saturating_add(1)),
        DiagnosticOverflow::DiscardOldest,
    );
    diagnostics.record(LibraryDefect::ProviderClosed.into());
    diagnostics.record(LibraryDefect::ProviderCapacityFull.into());
    diagnostics.record(LibraryDefect::FutureFactoryConsumed.into());

    let (drained, allocations) = counted_allocations(|| diagnostics.drain());
    assert_eq!(allocations, 0);
    assert_eq!(drained.len(), 2);
    assert_eq!(
        drained.first().map(Defect::kind),
        Some(DefectKind::Library(LibraryDefect::ProviderCapacityFull))
    );
    assert_eq!(
        drained.last().map(Defect::kind),
        Some(DefectKind::Library(LibraryDefect::FutureFactoryConsumed))
    );
    assert_eq!(diagnostics.discarded(), 1);
    diagnostics.record(LibraryDefect::ProviderClosed.into());
    assert_eq!(diagnostics.drain().len(), 1);
}
