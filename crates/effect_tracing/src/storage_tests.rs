use super::*;
use effect::memory::{MemoryPlan, Partition};
use effect::{
    DiagnosticCapacity, DiagnosticOverflow, PreparedDiagnosticCapacity, PreparedTraceCapacity,
    SharedAnnotations, SpanOutcome,
};
use std::alloc::{GlobalAlloc, Layout, System};
use std::cell::Cell;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;
use tracing::level_filters::LevelFilter;
use tracing::span::{Attributes, Id, Record};

thread_local! {
    static ALLOCATIONS: Cell<Option<usize>> = const { Cell::new(None) };
}

/// Allocation-counting test allocator used to observe actual tracing storage demand.
struct Counter;

// SAFETY: allocation requests and matching pointers pass unchanged to System.
unsafe impl GlobalAlloc for Counter {
    /// Delegate allocation to the system allocator while incrementing this thread’s allocation counter.
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        let _ = ALLOCATIONS.try_with(|count| count.set(count.get().map(|count| count + 1)));
        // SAFETY: GlobalAlloc supplies a valid layout.
        unsafe { System.alloc(layout) }
    }

    /// Release the allocation through the same system allocator used to obtain it.
    unsafe fn dealloc(&self, pointer: *mut u8, layout: Layout) {
        // SAFETY: the pointer and layout belong to the same System allocation.
        unsafe { System.dealloc(pointer, layout) }
    }
}

#[global_allocator]
/// Test allocator tracking physical allocations made by tracing operations.
static ALLOCATOR: Counter = Counter;

/// Run one operation while counting its allocation activity on the current thread.
fn counted<T>(operation: impl FnOnce() -> T) -> (T, usize) {
    ALLOCATIONS.with(|count| count.set(Some(0)));
    let value = operation();
    (
        value,
        ALLOCATIONS.with(|count| count.replace(None).unwrap_or(usize::MAX)),
    )
}

#[derive(Default)]
/// Atomic subscriber counters tracking native span ownership and scope entry.
struct Counts {
    /// Count of native spans created by the test subscriber.
    created: AtomicU64,
    /// Count of native span aliases retained by the test subscriber.
    cloned: AtomicU64,
    /// Count of native span owner releases observed by the subscriber.
    released: AtomicU64,
    /// Count or state recording entry into native scope or export.
    entered: AtomicU64,
    /// Total native span enter calls observed by the test subscriber.
    enter_calls: AtomicU64,
    /// Total native span exit calls observed by the test subscriber.
    exit_calls: AtomicU64,
}

/// Test subscriber retaining span records or scope-entry counters for assertions.
struct Subscriber(
    #[doc = "Shared subscriber observations retained for integration assertions."] Arc<Counts>,
);

impl tracing::Subscriber for Subscriber {
    /// Enable native metadata so this test observes every emitted span and event.
    fn enabled(&self, _: &tracing::Metadata<'_>) -> bool {
        true
    }
    /// Allocate or return a native test span identifier and record its creation.
    fn new_span(&self, _: &Attributes<'_>) -> Id {
        Id::from_u64(self.0.created.fetch_add(1, Ordering::SeqCst) + 1)
    }
    /// Record native tracing fields or lifecycle failure details in the selected retained storage.
    fn record(&self, _: &Id, _: &Record<'_>) {}
    /// Accept causal-link notifications without adding test-specific relationship state.
    fn record_follows_from(&self, _: &Id, _: &Id) {}
    /// Observe a native tracing event according to this subscriber’s recording policy.
    fn event(&self, _: &tracing::Event<'_>) {}
    /// Enter this adapter’s selected native context and return its restoration guard.
    fn enter(&self, _: &Id) {
        self.0.entered.fetch_add(1, Ordering::SeqCst);
        self.0.enter_calls.fetch_add(1, Ordering::SeqCst);
    }
    /// Observe native span exit and update the test’s scope accounting where configured.
    fn exit(&self, _: &Id) {
        self.0.entered.fetch_sub(1, Ordering::SeqCst);
        self.0.exit_calls.fetch_add(1, Ordering::SeqCst);
    }
    /// Retain the test span identifier while recording clone ownership where needed.
    fn clone_span(&self, id: &Id) -> Id {
        self.0.cloned.fetch_add(1, Ordering::SeqCst);
        id.clone()
    }
    /// Observe native span retirement and report that the test subscriber can close it.
    fn try_close(&self, _: Id) -> bool {
        self.0.released.fetch_add(1, Ordering::SeqCst);
        true
    }
}

/// Exercise ordinary poll-scope entry, zero-allocation polling, and unwind restoration.
fn verify_ordinary_poll_scope_and_unwind(
    backend: &TracingBackend,
    counts: &Counts,
    span_id: &SpanId,
) {
    let trace = effect::TraceContext {
        span: Some(span_id.clone()),
        ..Default::default()
    };
    let hook: &dyn PollInstrumentation = backend;
    let mut polls = 0;
    let (poll_result, poll_allocations) = counted(|| {
        hook.with_scope(&trace, &mut || {
            assert_eq!(counts.entered.load(Ordering::SeqCst), 1);
            polls += 1;
        })
    });
    assert!(poll_result.is_ok());
    assert_eq!(polls, 1);
    assert_eq!(poll_allocations, 0);
    assert_eq!(counts.entered.load(Ordering::SeqCst), 0);
    let unwound = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        hook.with_scope(&trace, &mut || {
            std::panic::resume_unwind(Box::new("poll unwound"))
        })
    }));
    assert!(unwound.is_err());
    assert_eq!(counts.entered.load(Ordering::SeqCst), 0);
}

#[test]
/// Verify that ordinary span owner and index use caller storage.
fn ordinary_span_owner_and_index_use_caller_storage() -> Result<(), Box<dyn std::error::Error>> {
    let (_, positive) = counted(|| std::hint::black_box(Box::new(17)));
    assert!(positive > 0);
    let (region, memory) = test_memory("tracing-storage-allocation")?;
    let controls = memory.frames(region, 4, Layout::from_size_align(4096, 64)?)?;
    let counts = Arc::new(Counts::default());
    let dispatch = tracing::Dispatch::new(Subscriber(Arc::clone(&counts)));
    let diagnostics = Diagnostics::new(
        DiagnosticCapacity::Unbounded,
        DiagnosticOverflow::DiscardOldest,
    );
    let (backend, allocations) = counted(|| {
        let storage = TracingStorage::prepare(
            &controls,
            &memory,
            region,
            NonZeroUsize::MIN.saturating_add(1),
        )?;
        TracingBackend::new(dispatch, &storage, diagnostics, tracing::Level::INFO)
    });
    assert_eq!(allocations, 0, "creating the span owner and fixed index");
    let backend = backend?;
    assert_eq!(controls.active(), 1);
    let (active, allocations) = counted(|| backend.active());
    assert_eq!(active, 0);
    assert_eq!(allocations, 0, "first access to the prepared index");
    let info = SpanStart {
        name: Arc::from("storage-test"),
        parent: None,
        annotations: SharedAnnotations::new(Annotations::new()),
        time: Duration::ZERO,
    };
    let start = || backend.start(&info, &|| Ok(None), &|_, _| Ok(()));
    let finish = |id| {
        backend.finish(
            &SpanFinish {
                id,
                outcome: SpanOutcome::Succeeded,
                cleanup_failed: false,
                time: Duration::ZERO,
            },
            &|_, _| Ok(()),
        )
    };
    // Warm the third-party tracing callsite before measuring backend traffic.
    let warmup = start()
        .map_err(|defect| defect.message().to_owned())?
        .ok_or("missing warmup span id")?;
    finish(warmup).map_err(|defect| defect.message().to_owned())?;
    let (first, first_allocations) = counted(start);
    let (second, growth_allocations) = counted(start);
    assert_eq!(first_allocations, 0, "first live entry");
    assert_eq!(growth_allocations, 0, "second live entry");
    assert_eq!(backend.active(), 2);
    assert!(matches!(
        start(),
        Err(ref defect) if defect.memory_error() == Some(MemoryError::NoSlot)
    ));
    assert_eq!(counts.created.load(Ordering::SeqCst), 3);
    let first = first
        .map_err(|defect| defect.message().to_owned())?
        .ok_or("missing first span id")?;
    verify_ordinary_poll_scope_and_unwind(&backend, &counts, &first);
    let (closed, close_allocations) = counted(|| finish(first));
    closed.map_err(|defect| defect.message().to_owned())?;
    assert_eq!(close_allocations, 0);
    let reused = start()
        .map_err(|defect| defect.message().to_owned())?
        .ok_or("missing reused span id")?;
    let second = second
        .map_err(|defect| defect.message().to_owned())?
        .ok_or("missing second span id")?;
    finish(second).map_err(|defect| defect.message().to_owned())?;
    finish(reused).map_err(|defect| defect.message().to_owned())?;
    assert_eq!(backend.active(), 0);
    let clones = counts.cloned.load(Ordering::SeqCst);
    let created = counts.created.load(Ordering::SeqCst);
    assert_eq!(clones, 0);
    assert_eq!(counts.enter_calls.load(Ordering::SeqCst), 2);
    assert_eq!(counts.exit_calls.load(Ordering::SeqCst), 2);
    assert_eq!(created, 4);
    assert_eq!(counts.released.load(Ordering::SeqCst), created + clones);
    let alias = backend.try_clone()?;
    drop(backend);
    assert_eq!(controls.active(), 1);
    drop(alias);
    assert_eq!(controls.active(), 0);
    Ok(())
}

/// Test hook deliberately refusing native poll entry to exercise failure propagation.
struct RefusingPollHook {
    /// Selected tracing dispatch retained while native telemetry is emitted.
    dispatch: tracing::Dispatch,
    /// Shared subscriber counters used to verify ownership and scope transitions.
    counts: Arc<Counts>,
    /// Bounded identity index or test counter retained for admission bookkeeping.
    entries: Arc<AtomicU64>,
}
/// Guard type returned only if the deliberately refusing test hook were to admit entry.
struct RefusedPollGuard;
impl effect::PollScope for RefusedPollGuard {}
impl RefusingPollHook {
    /// Increment the hook’s refusal accounting and return the configured instrumentation defect.
    fn refuse(&self) -> Result<RefusedPollGuard, Defect> {
        let _dispatch = tracing::dispatcher::set_default(&self.dispatch);
        assert!(tracing::dispatcher::get_default(|dispatch| dispatch
            .downcast_ref::<Subscriber>()
            .is_some_and(|subscriber| Arc::ptr_eq(
                &subscriber.0,
                &self.counts
            ))));
        self.entries.fetch_add(1, Ordering::SeqCst);
        Err(Defect::static_message("configured native entry refusal"))
    }
}
impl PollInstrumentation for RefusingPollHook {
    /// Enter the selected native trace scope for one poll and restore the previous dispatch afterward.
    fn with_scope(&self, _: &effect::TraceContext, poll: &mut dyn FnMut()) -> Result<(), Defect> {
        let _guard = self.refuse()?;
        poll();
        Ok(())
    }
}
impl PreparedPollHook for RefusingPollHook {
    /// Scope guard restoring the previously entered native context when dropped.
    type Guard<'a> = RefusedPollGuard;
    /// Enter this adapter’s selected native context and return its restoration guard.
    fn enter<'a>(&'a self, _: Option<&'a PreparedTraceContext>) -> Result<Self::Guard<'a>, Defect> {
        self.refuse()
    }
}

#[test]
/// Verify that explicit enter refusal reaches ordinary and prepared results and restores dispatch.
fn explicit_enter_refusal_reaches_ordinary_and_prepared_results_and_restores_dispatch()
-> Result<(), Box<dyn std::error::Error>> {
    let counts = Arc::new(Counts::default());
    let dispatch = tracing::Dispatch::new(Subscriber(Arc::clone(&counts)));
    let entries = Arc::new(AtomicU64::new(0));
    let calls = Arc::new(AtomicU64::new(0));
    let hook: Arc<dyn PollInstrumentation> = Arc::new(RefusingPollHook {
        dispatch: dispatch.clone(),
        counts: Arc::clone(&counts),
        entries: Arc::clone(&entries),
    });
    let ordinary_calls = Arc::clone(&calls);
    let ordinary: Effect<(), (), ()> = effect::effect! {
        poll_instrumentation;
        program: effect::effect_sync! { body: move || { ordinary_calls.fetch_add(1, Ordering::SeqCst); }, },
        select: move |(): &()| Arc::clone(&hook),
    };
    let ordinary = futures_executor::block_on(ordinary.run(Arc::new(())));
    assert!(
        matches!(ordinary, effect::Exit::Die(defect) if defect.message() == "configured native entry refusal")
    );
    assert_eq!(calls.load(Ordering::SeqCst), 0);
    assert_eq!(entries.load(Ordering::SeqCst), 1);
    assert!(!tracing::dispatcher::get_default(|dispatch| dispatch
        .downcast_ref::<Subscriber>()
        .is_some_and(|subscriber| Arc::ptr_eq(&subscriber.0, &counts))));

    let region = RegionId::named("explicit-poll-refusal");
    let bytes = Bytes::new(1024 * 1024);
    let memory = MemoryPlan::new(
        bytes,
        &[Partition {
            id: region,
            capacity: bytes,
        }],
    )?
    .metadata(region)?
    .alignment(64)?
    .prepare()?;
    let hook_frames = memory.frames(region, 1, Layout::new::<RefusingPollHook>())?;
    let prepared_hook = effect::PreparedPollInstrumentation::prepare(
        &hook_frames,
        RefusingPollHook {
            dispatch,
            counts: Arc::clone(&counts),
            entries: Arc::clone(&entries),
        },
    )
    .map_err(|(error, _)| error)?;
    let prepared_calls = Arc::clone(&calls);
    let plan = effect::effect_prepare! {
        plan;
        body: move |_: Arc<()>, _: effect::PreparedRunContext<(), ()>, _: effect::PreparedCancellationWait<(), ()>| {
            let calls = Arc::clone(&prepared_calls);
            async move { calls.fetch_add(1, Ordering::SeqCst); effect::Exit::Success(()) }
        },
        reserve: |_: &Arc<()>, context: &effect::PreparedRunContext<(), ()>| context.cancelled(),
        contract: effect::DynamicRunContract::ConcreteFuture { clock_ticks: 0, contexts: 1, listeners: 1, bridges: 0 },
        poll_instrumentation: prepared_hook,
    };
    let demand = plan.demand(1)?;
    let frames = memory.frames(region, demand.frames_per_run, demand.frame_layout)?;
    let run = effect::effect_prepare! { prepare; plan: plan, memory: memory, region: region, capacity: 1, frames: frames, }?;
    let _memory = memory.seal();
    let invocation = effect::effect_prepare! { admit; run: &run, environment: Arc::new(()), }?;
    let output = futures_executor::block_on(invocation.into_driver());
    assert!(matches!(output.with(|exit| matches!(exit, effect::Exit::Die(defect) if defect.message() == "configured native entry refusal")), Ok(true)));
    assert_eq!(calls.load(Ordering::SeqCst), 0);
    assert_eq!(entries.load(Ordering::SeqCst), 2);
    assert!(!tracing::dispatcher::get_default(|dispatch| dispatch
        .downcast_ref::<Subscriber>()
        .is_some_and(|subscriber| Arc::ptr_eq(&subscriber.0, &counts))));
    drop(output);
    Ok(())
}

/// Test subscriber reporting an explicit `max_level_hint` while counting emitted events.
struct LevelHintSubscriber {
    /// Optional subscriber level hint returned by `max_level_hint`.
    max_level: Option<LevelFilter>,
    /// Number of events observed by this subscriber.
    events: Arc<AtomicU64>,
    /// Monotonic native span identifier generator.
    ids: AtomicU64,
}

impl tracing::Subscriber for LevelHintSubscriber {
    /// Filter metadata by the configured maximum level so `Dispatch::enabled` gates early logger work.
    fn enabled(&self, meta: &tracing::Metadata<'_>) -> bool {
        self.max_level.is_none_or(|max| *meta.level() <= max)
    }

    /// Return the configured maximum level hint for early logger filtering.
    fn max_level_hint(&self) -> Option<LevelFilter> {
        self.max_level
    }

    /// Allocate a non-zero native span identifier.
    fn new_span(&self, _: &Attributes<'_>) -> Id {
        Id::from_u64(self.ids.fetch_add(1, Ordering::SeqCst) + 1)
    }

    /// Ignore span field updates in this test subscriber.
    fn record(&self, _: &Id, _: &Record<'_>) {}

    /// Ignore causal links in this test subscriber.
    fn record_follows_from(&self, _: &Id, _: &Id) {}

    /// Count every event reaching the subscriber.
    fn event(&self, _: &tracing::Event<'_>) {
        self.events.fetch_add(1, Ordering::SeqCst);
    }

    /// Ignore span entry in this test subscriber.
    fn enter(&self, _: &Id) {}

    /// Ignore span exit in this test subscriber.
    fn exit(&self, _: &Id) {}
}

/// Helper to build a prepared 1 MiB single-region memory plan for storage tests.
fn test_memory(name: &'static str) -> Result<(RegionId, PreparedMemory<'static>), MemoryError> {
    let region = RegionId::named(name);
    let bytes = Bytes::new(1024 * 1024);
    let memory = MemoryPlan::new(
        bytes,
        &[Partition {
            id: region,
            capacity: bytes,
        }],
    )?
    .metadata(region)?
    .alignment(64)?
    .prepare()?;
    Ok((region, memory))
}

/// Minimal capability environment exposing a test clock and prepared tracer.
struct PreparedEnv {
    /// Deterministic clock used by `span!`.
    clock: effect::TestClock,
    /// Prepared tracer under test.
    tracer: Tracer,
}

impl HasClock for PreparedEnv {
    /// Clock capability selected by this test environment.
    type Clock = effect::TestClock;
    /// Borrow the test clock.
    fn clock(&self) -> &Self::Clock {
        &self.clock
    }
}

impl HasTracer for PreparedEnv {
    /// Borrow the prepared tracer.
    fn tracer(&self) -> &Tracer {
        &self.tracer
    }
}

#[test]
/// Verify open-addressed span index handles 100% fill, backward-shift deletion, and exact accounting.
fn open_addressed_span_index_handles_full_load_collisions_and_backward_shift()
-> Result<(), Box<dyn std::error::Error>> {
    for raw_capacity in [1_usize, 3, 7] {
        let capacity = NonZeroUsize::new(raw_capacity).ok_or("zero capacity")?;
        let (region, memory) = test_memory("tracing-hash-index")?;
        let controls = memory.frames(region, 4, Layout::from_size_align(4096, 64)?)?;
        let expected_storage = PreparedTracingCapacity {
            spans: capacity,
            name_bytes: Bytes::new(0),
            annotations: 0,
            annotation_bytes: Bytes::new(0),
        }
        .storage_bytes()?;
        let before = memory.usage(region)?.active_payload;
        let storage = TracingStorage::prepare(&controls, &memory, region, capacity)?;
        let after = memory.usage(region)?.active_payload;
        assert_eq!(after.get() - before.get(), expected_storage.get());
        let counts = Arc::new(Counts::default());
        let backend = TracingBackend::new(
            tracing::Dispatch::new(Subscriber(Arc::clone(&counts))),
            &storage,
            Diagnostics::new(
                DiagnosticCapacity::Unbounded,
                DiagnosticOverflow::DiscardOldest,
            ),
            tracing::Level::INFO,
        )?;
        let info = SpanStart {
            name: Arc::from("hash-test"),
            parent: None,
            annotations: SharedAnnotations::new(Annotations::new()),
            time: Duration::ZERO,
        };
        let mut live = Vec::new();
        for _ in 0..raw_capacity {
            let id = backend
                .start(&info, &|| Ok(None), &|_, _| Ok(()))
                .map_err(|defect| defect.message().to_owned())?
                .ok_or("missing span id")?;
            live.push(id);
        }
        assert_eq!(backend.active(), raw_capacity);
        assert!(backend.start(&info, &|| Ok(None), &|_, _| Ok(())).is_err());

        for invalid in ["", "0", "01", "+1", "abc", "99999999999999999999999"] {
            assert!(backend.with_native_text(invalid, |_| ())?.is_none());
        }
        for id in &live {
            assert!(backend.with_native(id, |_| ())?.is_some());
        }

        // Remove elements from the front at 100% fill and verify every remaining
        // span stays reachable after wrap-around backward-shift deletion.
        while !live.is_empty() {
            let removed = live.remove(0);
            backend
                .finish(
                    &SpanFinish {
                        id: removed.clone(),
                        outcome: SpanOutcome::Succeeded,
                        cleanup_failed: false,
                        time: Duration::ZERO,
                    },
                    &|_, _| Ok(()),
                )
                .map_err(|defect| defect.message().to_owned())?;
            assert_eq!(backend.active(), live.len());
            assert!(backend.with_native(&removed, |_| ())?.is_none());
            for remaining in &live {
                assert!(backend.with_native(remaining, |_| ())?.is_some());
            }
        }

        // Refill back to 100% after deletions to ensure zero tombstones leaked capacity.
        for _ in 0..raw_capacity {
            let id = backend
                .start(&info, &|| Ok(None), &|_, _| Ok(()))
                .map_err(|defect| defect.message().to_owned())?
                .ok_or("missing refilled span id")?;
            live.push(id);
        }
        assert_eq!(backend.active(), raw_capacity);
        for id in live {
            backend
                .finish_without_hook(&SpanFinish {
                    id,
                    outcome: SpanOutcome::Succeeded,
                    cleanup_failed: false,
                    time: Duration::ZERO,
                })
                .map_err(|defect| defect.message().to_owned())?;
        }
        assert_eq!(backend.active(), 0);
    }
    Ok(())
}

/// Verify `PreparedSpanStart` caches `annotation_count` for `Debug` formatting.
fn verify_prepared_span_debug_count(
    backend: &TracingBackend,
) -> Result<(), Box<dyn std::error::Error>> {
    let info = SpanStart {
        name: Arc::from("debug-count"),
        parent: None,
        annotations: SharedAnnotations::new(Annotations::from([
            (Arc::from("a"), Arc::from("1")),
            (Arc::from("b"), Arc::from("2")),
        ])),
        time: Duration::ZERO,
    };
    let mut observed = String::new();
    let id = backend
        .start_prepared(
            &info,
            |source, output| {
                for (key, value) in source {
                    output.push(key, value).map_err(capacity_defect)?;
                }
                Ok(())
            },
            |prepared, ()| {
                observed = format!("{prepared:?}");
                assert_eq!(prepared.annotations().count(), 2);
                Ok(StartData {
                    value: (),
                    retirement: None,
                })
            },
            |_, _, ()| Ok(()),
        )
        .map_err(|defect| defect.message().to_owned())?;
    assert!(observed.contains("annotations: 2"));
    let id = id.ok_or("missing prepared span id")?;
    backend
        .finish_without_hook(&SpanFinish {
            id,
            outcome: SpanOutcome::Succeeded,
            cleanup_failed: false,
            time: Duration::ZERO,
        })
        .map_err(|defect| defect.message().to_owned())?;
    assert_eq!(backend.active(), 0);
    Ok(())
}

#[test]
/// Verify prepared tracer skips `SpanStart` staging frames and caches `annotation_count`.
fn prepared_tracer_skips_staging_frame_and_caches_annotation_count()
-> Result<(), Box<dyn std::error::Error>> {
    let (region, memory) = test_memory("prepared-tracer-staging")?;
    // Exactly 2 control frames: 1 for `Spans` and 1 for `Tracer` closures.
    // Zero spare frames exist for redundant per-span `SpanStart` staging.
    let controls = memory.frames(region, 2, Layout::from_size_align(4096, 64)?)?;
    let counts = Arc::new(Counts::default());
    let diagnostics = Diagnostics::new(
        DiagnosticCapacity::Unbounded,
        DiagnosticOverflow::DiscardOldest,
    );
    let capacity = PreparedTracingCapacity {
        spans: NonZeroUsize::MIN,
        name_bytes: Bytes::new(64),
        annotations: 4,
        annotation_bytes: Bytes::new(256),
    };
    let expected_storage = capacity.storage_bytes()?;
    let before = memory.usage(region)?.active_payload;
    let backend = TracingBackend::prepare(
        tracing::Dispatch::new(Subscriber(Arc::clone(&counts))),
        &controls,
        &memory,
        region,
        capacity,
        diagnostics.clone(),
        tracing::Level::INFO,
    )?;
    let after = memory.usage(region)?.active_payload;
    assert_eq!(after.get() - before.get(), expected_storage.get());
    assert!(matches!(
        backend.tracer(|annotations| Ok(annotations.clone())),
        Err(MemoryError::UnsupportedRunContract)
    ));
    assert!(matches!(
        backend.tracer_with_hooks(
            |annotations| Ok(annotations.clone()),
            |_, _| Ok(()),
            |_, _| Ok(()),
        ),
        Err(MemoryError::UnsupportedRunContract)
    ));
    let tracer = backend.tracer_prepared(|annotations, output| {
        for (key, value) in annotations {
            output.push(key, value).map_err(Defect::from)?;
        }
        Ok(())
    })?;
    assert_eq!(controls.active(), 2);

    let env = Arc::new(PreparedEnv {
        clock: effect::TestClock::default(),
        tracer,
    });
    let annotations = Annotations::from([
        (Arc::from("k1"), Arc::from("v1")),
        (Arc::from("k2"), Arc::from("v2")),
    ]);
    let program: Effect<(), (), PreparedEnv> = effect::span! {
        annotations: annotations,
        effect: effect::span! {
            name: "prepared-no-staging",
            effect: effect::effect_sync! { body: || {}, },
        },
    };
    let exit = futures_executor::block_on(program.run(env));
    assert_eq!(exit, effect::Exit::Success(()));
    assert_eq!(diagnostics.drain(), [] as [Defect; 0]);
    assert_eq!(backend.active(), 0);
    assert_eq!(counts.created.load(Ordering::SeqCst), 1);

    verify_prepared_span_debug_count(&backend)
}

#[test]
/// Verify logger checks `max_level_hint()` before looking up spans or emitting events.
fn logger_respects_subscriber_max_level_hint() -> Result<(), Box<dyn std::error::Error>> {
    for (hint, expected_events) in [
        (Some(LevelFilter::OFF), 0_u64),
        (Some(LevelFilter::ERROR), 1_u64),
        (Some(LevelFilter::WARN), 2_u64),
        (Some(LevelFilter::INFO), 3_u64),
        (Some(LevelFilter::DEBUG), 4_u64),
        (None, 4_u64),
    ] {
        let (region, memory) = test_memory("logger-max-level-hint")?;
        let controls = memory.frames(region, 8, Layout::from_size_align(4096, 64)?)?;
        let storage = TracingStorage::prepare(&controls, &memory, region, NonZeroUsize::MIN)?;
        let events = Arc::new(AtomicU64::new(0));
        let dispatch = tracing::Dispatch::new(LevelHintSubscriber {
            max_level: hint,
            events: Arc::clone(&events),
            ids: AtomicU64::new(0),
        });
        let diagnostics = Diagnostics::new(
            DiagnosticCapacity::Unbounded,
            DiagnosticOverflow::DiscardOldest,
        );
        let backend = TracingBackend::new(
            dispatch,
            &storage,
            diagnostics.clone(),
            tracing::Level::INFO,
        )?;
        let logger = backend.logger(LogLevel::Debug, |annotations| Ok(annotations.clone()))?;
        for level in [
            LogLevel::Debug,
            LogLevel::Info,
            LogLevel::Warn,
            LogLevel::Error,
        ] {
            logger.emit(effect::LogEvent {
                level,
                message: Arc::from("hint-check"),
                context: effect::TraceContext::default(),
            });
        }
        assert_eq!(events.load(Ordering::SeqCst), expected_events);
        assert_eq!(diagnostics.drain(), [] as [Defect; 0]);
    }
    Ok(())
}

/// Prepare a two-partition `PreparedMemory` with explicit control and span partition budgets.
fn two_partition_memory(
    controls_region: RegionId,
    spans_region: RegionId,
    controls_cap: Bytes,
    spans_cap: Bytes,
) -> Result<PreparedMemory<'static>, MemoryError> {
    let total = controls_cap.checked_add(spans_cap)?;
    MemoryPlan::new(
        total,
        &[
            Partition {
                id: controls_region,
                capacity: controls_cap,
            },
            Partition {
                id: spans_region,
                capacity: spans_cap,
            },
        ],
    )?
    .metadata(controls_region)?
    .alignment(64)?
    .prepare()
}

/// Verify one capacity case funds exact partition backing and refuses one word smaller.
fn assert_exact_partition_case(
    capacity: PreparedTracingCapacity,
    prepared: bool,
) -> Result<(), Box<dyn std::error::Error>> {
    let controls_region = RegionId::named("controls");
    let spans_region = RegionId::named("spans");
    let demand = if prepared {
        capacity.partition_demand()?
    } else {
        let storage_demand = TracingStorage::partition_demand(capacity.spans)?;
        assert_eq!(storage_demand, capacity.partition_demand()?);
        assert_eq!(
            TracingStorage::partition_bytes(capacity.spans)?,
            storage_demand.partition_bytes
        );
        assert_eq!(
            TracingStorage::storage_bytes(capacity.spans)?,
            storage_demand.storage_bytes
        );
        assert_eq!(storage_demand.allocations, 2);
        storage_demand
    };
    if prepared {
        assert_eq!(demand.allocations, 2 + capacity.spans.get());
    }
    assert_eq!(demand.partition_bytes, capacity.partition_bytes()?);
    assert_eq!(demand.storage_bytes, capacity.storage_bytes()?);
    assert_eq!(
        demand.control_frame_layout,
        TracingStorage::control_frame_layout()
    );

    let controls_cap = Bytes::new(64 * 1024);
    let memory = two_partition_memory(
        controls_region,
        spans_region,
        controls_cap,
        demand.partition_bytes,
    )?;
    let controls = memory.frames(controls_region, 1, demand.control_frame_layout)?;
    let diagnostics = Diagnostics::new(
        DiagnosticCapacity::Unbounded,
        DiagnosticOverflow::DiscardOldest,
    );
    let counts = Arc::new(Counts::default());
    let dispatch = tracing::Dispatch::new(Subscriber(Arc::clone(&counts)));
    let _backend = if prepared {
        TracingBackend::prepare(
            dispatch,
            &controls,
            &memory,
            spans_region,
            capacity,
            diagnostics,
            tracing::Level::INFO,
        )?
    } else {
        let storage = TracingStorage::prepare(&controls, &memory, spans_region, capacity.spans)?;
        TracingBackend::new(dispatch, &storage, diagnostics, tracing::Level::INFO)?
    };
    let usage = memory.usage(spans_region)?;
    assert_eq!(usage.active_payload, demand.storage_bytes);
    assert_eq!(usage.active_backing, demand.partition_bytes);
    assert_eq!(usage.active_allocations, demand.allocations);

    let tight_spans = Bytes::new(
        demand
            .partition_bytes
            .get()
            .saturating_sub(std::mem::align_of::<usize>()),
    );
    let tight_memory =
        two_partition_memory(controls_region, spans_region, controls_cap, tight_spans)?;
    let tight_controls = tight_memory.frames(controls_region, 1, demand.control_frame_layout)?;
    let tight_result = if prepared {
        TracingBackend::prepare(
            tracing::Dispatch::none(),
            &tight_controls,
            &tight_memory,
            spans_region,
            capacity,
            Diagnostics::new(
                DiagnosticCapacity::Unbounded,
                DiagnosticOverflow::DiscardOldest,
            ),
            tracing::Level::INFO,
        )
        .map(|_| ())
    } else {
        TracingStorage::prepare(&tight_controls, &tight_memory, spans_region, capacity.spans)
            .map(|_| ())
    };
    assert!(tight_result.is_err());
    Ok(())
}

#[test]
/// Verify exact `partition_demand` / `partition_bytes` fund `TracingStorage` and `TracingBackend` with zero slack.
fn exact_partition_demand_funds_storage_and_prepared_backend_without_slack()
-> Result<(), Box<dyn std::error::Error>> {
    let cases = [
        (
            PreparedTracingCapacity {
                spans: NonZeroUsize::MIN,
                name_bytes: Bytes::new(0),
                annotations: 0,
                annotation_bytes: Bytes::new(0),
            },
            false,
        ),
        (
            PreparedTracingCapacity {
                spans: NonZeroUsize::MIN.saturating_add(3),
                name_bytes: Bytes::new(0),
                annotations: 0,
                annotation_bytes: Bytes::new(0),
            },
            false,
        ),
        (
            PreparedTracingCapacity {
                spans: NonZeroUsize::MIN,
                name_bytes: Bytes::new(32),
                annotations: 2,
                annotation_bytes: Bytes::new(96),
            },
            true,
        ),
        (
            PreparedTracingCapacity {
                spans: NonZeroUsize::MIN.saturating_add(4),
                name_bytes: Bytes::new(64),
                annotations: 4,
                annotation_bytes: Bytes::new(256),
            },
            true,
        ),
    ];
    for (capacity, prepared) in cases {
        assert_exact_partition_case(capacity, prepared)?;
    }
    Ok(())
}

/// Helper to test that a control-frame layout fits with zero slack and refuses 1-byte smaller frames.
fn assert_exact_control_layout<T>(
    exact: Layout,
    build: impl Fn(&FramePool<'static>) -> Result<T, MemoryError>,
) -> Result<(), Box<dyn std::error::Error>> {
    let (region, memory) = test_memory("exact-control-layout")?;
    let exact_pool = memory.frames(region, 1, exact)?;
    let _built = build(&exact_pool)?;
    assert_eq!(exact_pool.active(), 1);
    if exact.size() > 0 {
        let smaller = Layout::from_size_align(exact.size() - 1, exact.align())?;
        let small_pool = memory.frames(region, 1, smaller)?;
        assert!(matches!(
            build(&small_pool),
            Err(MemoryError::ValueTooLarge { .. })
        ));
    }
    Ok(())
}

/// Build a `TracingBackend` bound to the supplied `storage` and override `controls` frame pool.
fn backend_with_controls(
    storage: &TracingStorage,
    controls: &FramePool<'static>,
    diagnostics: &Diagnostics,
) -> Result<TracingBackend, MemoryError> {
    Ok(TracingBackend {
        spans: storage.spans.try_clone()?,
        controls: controls.try_clone()?,
        dispatch: tracing::Dispatch::none(),
        capacity: storage.capacity,
        span_level: tracing::Level::INFO,
        diagnostics: diagnostics.clone(),
        prepared_diagnostics: None,
    })
}

#[test]
/// Verify ordinary control-frame layout queries match `FramePool` reservations with zero slack.
fn exact_control_frame_layouts_match_ordinary_constructors()
-> Result<(), Box<dyn std::error::Error>> {
    let (region, memory) = test_memory("ordinary-control-layouts")?;
    let diagnostics = Diagnostics::new(
        DiagnosticCapacity::Unbounded,
        DiagnosticOverflow::DiscardOldest,
    );
    assert_exact_control_layout(TracingStorage::control_frame_layout(), |pool| {
        TracingStorage::prepare(pool, &memory, region, NonZeroUsize::MIN)
    })?;
    let storage_pool = memory.frames(region, 1, TracingStorage::control_frame_layout())?;
    let storage = TracingStorage::prepare(&storage_pool, &memory, region, NonZeroUsize::MIN)?;

    let redact = |annotations: &Annotations| Ok(annotations.clone());
    assert_exact_control_layout(
        TracingBackend::logger_control_frame_layout(&redact),
        |pool| backend_with_controls(&storage, pool, &diagnostics)?.logger(LogLevel::Info, redact),
    )?;
    assert_exact_control_layout(
        TracingBackend::tracer_control_frame_layout(&redact),
        |pool| backend_with_controls(&storage, pool, &diagnostics)?.tracer(redact),
    )?;
    let start_hook = |_: &tracing::Span, _: &SpanStart| Ok(());
    let finish_hook = |_: &tracing::Span, _: &SpanFinish| Ok(());
    assert_exact_control_layout(
        TracingBackend::tracer_with_hooks_control_frame_layout(&redact, &start_hook, &finish_hook),
        |pool| {
            backend_with_controls(&storage, pool, &diagnostics)?.tracer_with_hooks(
                redact,
                start_hook,
                finish_hook,
            )
        },
    )?;
    let admit = || -> Result<SpanAdmission, Defect> {
        Err(Defect::from(MemoryError::UnsupportedRunContract))
    };
    assert_exact_control_layout(
        TracingBackend::tracer_with_retained_hooks_control_frame_layout(
            &redact,
            &admit,
            &start_hook,
            &finish_hook,
        ),
        |pool| {
            backend_with_controls(&storage, pool, &diagnostics)?.tracer_with_retained_hooks(
                redact,
                admit,
                start_hook,
                finish_hook,
            )
        },
    )?;

    // Ordinary backend rejects prepared tracer constructors up front.
    let ordinary = backend_with_controls(&storage, &storage_pool, &diagnostics)?;
    assert!(matches!(
        ordinary.tracer_prepared(|_, _| Ok(())),
        Err(MemoryError::UnsupportedRunContract)
    ));
    assert!(matches!(
        ordinary.tracer_with_prepared_hooks(
            |_, _| Ok(()),
            |_| Ok(()),
            |_, _, ()| Ok(()),
            finish_hook
        ),
        Err(MemoryError::UnsupportedRunContract)
    ));
    assert!(matches!(
        ordinary.tracer_with_prepared_retained_hooks(
            |_, _| Ok(()),
            |_| Err::<(SpanAdmission, ()), _>(Defect::from(MemoryError::UnsupportedRunContract)),
            |_, _, ()| Ok(()),
            finish_hook,
        ),
        Err(MemoryError::UnsupportedRunContract)
    ));
    Ok(())
}

#[test]
/// Verify prepared control-frame layout queries match `FramePool` reservations with zero slack.
fn exact_control_frame_layouts_match_prepared_constructors()
-> Result<(), Box<dyn std::error::Error>> {
    let (region, memory) = test_memory("prepared-control-layouts")?;
    let diagnostics = Diagnostics::new(
        DiagnosticCapacity::Unbounded,
        DiagnosticOverflow::DiscardOldest,
    );
    let capacity = PreparedTracingCapacity {
        spans: NonZeroUsize::MIN,
        name_bytes: Bytes::new(32),
        annotations: 2,
        annotation_bytes: Bytes::new(64),
    };
    let trace_pool_cap = PreparedTraceCapacity {
        snapshots: 2,
        annotations: 2,
        bytes_per_snapshot: Bytes::new(64),
    };
    let storage_pool = memory.frames(region, 1, TracingStorage::control_frame_layout())?;
    let storage = TracingStorage::prepare_inner(&storage_pool, &memory, region, capacity, true)?;

    let log_redact = |source: &PreparedTraceContext,
                      output: &mut PreparedTraceAnnotations<'_>|
     -> Result<(), Defect> {
        for (k, v) in source.annotations() {
            output.push(k, v).map_err(Defect::from)?;
        }
        Ok(())
    };
    assert_exact_control_layout(
        TracingBackend::logger_prepared_control_frame_layout(&log_redact),
        |pool| {
            let trace_pool = PreparedTracePool::prepare(&memory, region, trace_pool_cap)?;
            backend_with_controls(&storage, pool, &diagnostics)?.logger_prepared(
                LogLevel::Info,
                trace_pool,
                log_redact,
            )
        },
    )?;

    let span_redact = |annotations: &Annotations,
                       output: &mut PreparedSpanAnnotations<'_>|
     -> Result<(), Defect> {
        for (k, v) in annotations {
            output.push(k, v).map_err(Defect::from)?;
        }
        Ok(())
    };
    assert_exact_control_layout(
        TracingBackend::tracer_prepared_control_frame_layout(&span_redact),
        |pool| backend_with_controls(&storage, pool, &diagnostics)?.tracer_prepared(span_redact),
    )?;

    let before = |_: &PreparedSpanStart<'_>| Ok(7_usize);
    let start_hook = |_: &tracing::Span, _: &PreparedSpanStart<'_>, _: usize| Ok(());
    let finish_hook = |_: &tracing::Span, _: &SpanFinish| Ok(());
    assert_exact_control_layout(
        TracingBackend::tracer_with_prepared_hooks_control_frame_layout(
            &span_redact,
            &before,
            &start_hook,
            &finish_hook,
        ),
        |pool| {
            backend_with_controls(&storage, pool, &diagnostics)?.tracer_with_prepared_hooks(
                span_redact,
                before,
                start_hook,
                finish_hook,
            )
        },
    )?;

    let retained_before = |_: &PreparedSpanStart<'_>| -> Result<(SpanAdmission, usize), Defect> {
        Err(Defect::from(MemoryError::UnsupportedRunContract))
    };
    assert_exact_control_layout(
        TracingBackend::tracer_with_prepared_retained_hooks_control_frame_layout(
            &span_redact,
            &retained_before,
            &start_hook,
            &finish_hook,
        ),
        |pool| {
            backend_with_controls(&storage, pool, &diagnostics)?
                .tracer_with_prepared_retained_hooks(
                    span_redact,
                    retained_before,
                    start_hook,
                    finish_hook,
                )
        },
    )?;
    Ok(())
}

/// Subscriber recording the observed `tracing::Level` of each created span and parent-linked event.
struct LevelRecordingSubscriber {
    /// Observed native span levels in creation order.
    span_levels: Arc<std::sync::Mutex<Vec<tracing::Level>>>,
    /// Count of events linked to a live native parent span.
    parented_events: Arc<AtomicU64>,
    /// Monotonic native span identifier generator.
    ids: AtomicU64,
}

impl tracing::Subscriber for LevelRecordingSubscriber {
    fn enabled(&self, _: &tracing::Metadata<'_>) -> bool {
        true
    }
    fn new_span(&self, attrs: &Attributes<'_>) -> Id {
        self.span_levels
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .push(*attrs.metadata().level());
        Id::from_u64(self.ids.fetch_add(1, Ordering::SeqCst) + 1)
    }
    fn record(&self, _: &Id, _: &Record<'_>) {}
    fn record_follows_from(&self, _: &Id, _: &Id) {}
    fn event(&self, event: &tracing::Event<'_>) {
        if event.parent().is_some() {
            self.parented_events.fetch_add(1, Ordering::SeqCst);
        }
    }
    fn enter(&self, _: &Id) {}
    fn exit(&self, _: &Id) {}
}

#[test]
/// Verify explicit span levels work across all 5 `tracing::Level` values via `prepare` and `with_span_level`.
fn span_level_is_configurable_across_all_tracing_levels() -> Result<(), Box<dyn std::error::Error>>
{
    let (region, memory) = test_memory("span-levels")?;
    let controls = memory.frames(region, 4, Layout::from_size_align(4096, 64)?)?;
    let span_levels = Arc::new(std::sync::Mutex::new(Vec::new()));
    let parented_events = Arc::new(AtomicU64::new(0));
    let dispatch = tracing::Dispatch::new(LevelRecordingSubscriber {
        span_levels: Arc::clone(&span_levels),
        parented_events,
        ids: AtomicU64::new(0),
    });
    let capacity = PreparedTracingCapacity {
        spans: NonZeroUsize::MIN,
        name_bytes: Bytes::new(32),
        annotations: 2,
        annotation_bytes: Bytes::new(64),
    };
    let diagnostics = Diagnostics::new(
        DiagnosticCapacity::Unbounded,
        DiagnosticOverflow::DiscardOldest,
    );
    let levels = [
        tracing::Level::TRACE,
        tracing::Level::DEBUG,
        tracing::Level::INFO,
        tracing::Level::WARN,
        tracing::Level::ERROR,
    ];
    let base = TracingBackend::prepare(
        dispatch,
        &controls,
        &memory,
        region,
        capacity,
        diagnostics,
        tracing::Level::TRACE,
    )?;
    assert_eq!(base.span_level(), tracing::Level::TRACE);

    for level in levels {
        let leveled = base.try_clone()?.with_span_level(level);
        assert_eq!(leveled.span_level(), level);
        let id = leveled
            .start_prepared_span("level-span", None, Duration::ZERO, |_| Ok(()))
            .map_err(|defect| defect.message().to_owned())?
            .ok_or("missing span id")?;
        leveled
            .finish_span(&SpanFinish {
                id,
                outcome: SpanOutcome::Succeeded,
                cleanup_failed: false,
                time: Duration::ZERO,
            })
            .map_err(|defect| defect.message().to_owned())?;
    }

    let observed = span_levels
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .clone();
    assert_eq!(observed, levels);
    Ok(())
}

#[test]
/// Verify distinct `MemoryError` variants are preserved through `capacity_defect` without erasure.
fn capacity_defect_preserves_distinct_memory_error_causes() -> Result<(), Box<dyn std::error::Error>>
{
    let (region, memory) = test_memory("memory-error-preservation")?;
    let controls = memory.frames(region, 8, Layout::from_size_align(4096, 64)?)?;
    let counts = Arc::new(Counts::default());
    let dispatch = tracing::Dispatch::new(Subscriber(Arc::clone(&counts)));
    let diagnostics = Diagnostics::new(
        DiagnosticCapacity::Unbounded,
        DiagnosticOverflow::DiscardOldest,
    );

    // 1. UnsupportedRunContract on ordinary backend calling start_prepared_span.
    let ordinary_storage = TracingStorage::prepare(&controls, &memory, region, NonZeroUsize::MIN)?;
    let ordinary = TracingBackend::new(
        dispatch.clone(),
        &ordinary_storage,
        diagnostics.clone(),
        tracing::Level::INFO,
    )?;
    let unsupported = ordinary.start_prepared_span("x", None, Duration::ZERO, |_| Ok(()));
    assert!(matches!(
        unsupported,
        Err(ref defect) if defect.memory_error() == Some(MemoryError::UnsupportedRunContract)
    ));

    // 2. Prepared backend preserves ValueTooLarge, CollectionReservationFailed, and NoSlot.
    let capacity = PreparedTracingCapacity {
        spans: NonZeroUsize::MIN,
        name_bytes: Bytes::new(4),
        annotations: 1,
        annotation_bytes: Bytes::new(24),
    };
    let prepared = TracingBackend::prepare(
        dispatch,
        &controls,
        &memory,
        region,
        capacity,
        diagnostics,
        tracing::Level::INFO,
    )?;

    let name_too_long =
        prepared.start_prepared_span("too-long-name", None, Duration::ZERO, |_| Ok(()));
    assert!(matches!(
        name_too_long,
        Err(ref defect)
            if matches!(
                defect.memory_error(),
                Some(MemoryError::ValueTooLarge {
                    requested,
                    capacity: cap,
                }) if requested == Bytes::new(13) && cap == Bytes::new(4)
            )
    ));

    let too_many_annotations = prepared.start_prepared_span("ok", None, Duration::ZERO, |output| {
        let _ = output.push("a", "1");
        let _ = output.push("b", "2");
        Ok(())
    });
    assert!(matches!(
        too_many_annotations,
        Err(ref defect) if defect.memory_error() == Some(MemoryError::CollectionReservationFailed)
    ));

    let value_too_large = prepared.start_prepared_span("ok", None, Duration::ZERO, |output| {
        let _ = output.push("key", "value-exceeding-24-bytes");
        Ok(())
    });
    assert!(matches!(
        value_too_large,
        Err(ref defect) if matches!(defect.memory_error(), Some(MemoryError::ValueTooLarge { .. }))
    ));

    let live = prepared
        .start_prepared_span("ok", None, Duration::ZERO, |output| {
            output.push("k", "v").map_err(Defect::from)
        })
        .map_err(|defect| defect.message().to_owned())?
        .ok_or("missing live span id")?;
    let no_slot = prepared.start_prepared_span("ok", None, Duration::ZERO, |_| Ok(()));
    assert!(matches!(
        no_slot,
        Err(ref defect) if defect.memory_error() == Some(MemoryError::NoSlot)
    ));
    prepared
        .finish_span(&SpanFinish {
            id: live,
            outcome: SpanOutcome::Succeeded,
            cleanup_failed: false,
            time: Duration::ZERO,
        })
        .map_err(|defect| defect.message().to_owned())?;
    Ok(())
}

/// Execute one prepared span + parent-linked prepared log + finish cycle.
fn run_prepared_span_and_log(
    backend: &TracingBackend,
    logger: &Logger,
    span_name: &str,
    message: &str,
) -> Result<(), Box<dyn std::error::Error>> {
    let span_id = backend
        .start_prepared_span(span_name, None, Duration::from_millis(5), |output| {
            output.push("request", "ok").map_err(Defect::from)
        })
        .map_err(|defect| defect.message().to_owned())?
        .ok_or("missing prepared span")?;
    let ctx = effect::TraceContext {
        span: Some(span_id.clone()),
        annotations: SharedAnnotations::Empty,
    };
    logger.emit_prepared(
        LogLevel::Info,
        message,
        Some(&ctx),
        &[("k", "v"), ("secret", "redacted")],
    )?;
    backend
        .finish_span(&SpanFinish {
            id: span_id,
            outcome: SpanOutcome::Succeeded,
            cleanup_failed: false,
            time: Duration::from_millis(10),
        })
        .map_err(|defect| defect.message().to_owned())?;
    Ok(())
}

#[test]
/// Verify `logger_prepared`, `PreparedDiagnostics::try_clone`, and `start_prepared_span` run with zero heap allocations.
fn prepared_logger_and_span_hot_path_allocate_zero_heap_bytes()
-> Result<(), Box<dyn std::error::Error>> {
    let (region, memory) = test_memory("prepared-logger-zero-alloc")?;
    let prep_log_redact = |source: &PreparedTraceContext,
                           output: &mut PreparedTraceAnnotations<'_>|
     -> Result<(), Defect> {
        for (key, value) in source.annotations() {
            if key != "secret" {
                output.push(key, value).map_err(Defect::from)?;
            }
        }
        Ok(())
    };
    let storage_layout = TracingStorage::control_frame_layout();
    let logger_layout = TracingBackend::logger_prepared_control_frame_layout(&prep_log_redact);
    let frame_layout = Layout::from_size_align(
        storage_layout.size().max(logger_layout.size()),
        storage_layout.align().max(logger_layout.align()),
    )?
    .pad_to_align();
    let controls = memory.frames(region, 2, frame_layout)?;
    let prepared_diagnostics = PreparedDiagnostics::prepare(
        &memory,
        region,
        PreparedDiagnosticCapacity {
            entries: NonZeroUsize::MIN.saturating_add(3),
            messages: NonZeroUsize::MIN.saturating_add(3),
            bytes_per_message: Bytes::new(128),
            snapshots: NonZeroUsize::MIN,
        },
        DiagnosticOverflow::DiscardOldest,
    )?;
    let trace_pool = PreparedTracePool::prepare(
        &memory,
        region,
        PreparedTraceCapacity {
            snapshots: 4,
            annotations: 4,
            bytes_per_snapshot: Bytes::new(128),
        },
    )?;
    let counts = Arc::new(Counts::default());
    let backend = TracingBackend::prepare(
        tracing::Dispatch::new(Subscriber(Arc::clone(&counts))),
        &controls,
        &memory,
        region,
        PreparedTracingCapacity {
            spans: NonZeroUsize::MIN.saturating_add(1),
            name_bytes: Bytes::new(32),
            annotations: 4,
            annotation_bytes: Bytes::new(128),
        },
        Diagnostics::new(
            DiagnosticCapacity::Bounded(NonZeroUsize::MIN),
            DiagnosticOverflow::DiscardOldest,
        ),
        tracing::Level::DEBUG,
    )?
    .with_prepared_diagnostics(prepared_diagnostics.try_clone()?);
    let cloned_backend = backend.try_clone()?;
    let logger = cloned_backend.logger_prepared(LogLevel::Info, trace_pool, prep_log_redact)?;
    let _sealed = memory.seal();

    // Warm static tracing callsites before measuring hot-path allocations.
    run_prepared_span_and_log(&backend, &logger, "warm", "warm-msg")?;

    let (hot_result, hot_allocations) =
        counted(|| run_prepared_span_and_log(&backend, &logger, "hot-span", "hot-event"));
    hot_result?;
    assert_eq!(
        hot_allocations, 0,
        "prepared span + prepared logger hot path must allocate zero heap bytes"
    );
    assert_eq!(backend.active(), 0);
    assert_eq!(prepared_diagnostics.try_drain()?.entries().len(), 0);
    Ok(())
}

#[test]
/// Verify `logger_prepared` links events to live spans and routes redactor defects into `PreparedDiagnostics`.
fn prepared_logger_links_parent_span_and_routes_defects_to_prepared_diagnostics()
-> Result<(), Box<dyn std::error::Error>> {
    let (region, memory) = test_memory("prepared-logger-parent-diag")?;
    let controls = memory.frames(region, 4, Layout::from_size_align(4096, 64)?)?;
    let prepared_diagnostics = PreparedDiagnostics::prepare(
        &memory,
        region,
        PreparedDiagnosticCapacity {
            entries: NonZeroUsize::MIN.saturating_add(3),
            messages: NonZeroUsize::MIN.saturating_add(3),
            bytes_per_message: Bytes::new(128),
            snapshots: NonZeroUsize::MIN,
        },
        DiagnosticOverflow::DiscardOldest,
    )?;
    let trace_pool = PreparedTracePool::prepare(
        &memory,
        region,
        PreparedTraceCapacity {
            snapshots: 4,
            annotations: 4,
            bytes_per_snapshot: Bytes::new(128),
        },
    )?;
    let span_levels = Arc::new(std::sync::Mutex::new(Vec::new()));
    let parented_events = Arc::new(AtomicU64::new(0));
    let dispatch = tracing::Dispatch::new(LevelRecordingSubscriber {
        span_levels,
        parented_events: Arc::clone(&parented_events),
        ids: AtomicU64::new(0),
    });
    let backend = TracingBackend::prepare(
        dispatch,
        &controls,
        &memory,
        region,
        PreparedTracingCapacity {
            spans: NonZeroUsize::MIN,
            name_bytes: Bytes::new(32),
            annotations: 2,
            annotation_bytes: Bytes::new(64),
        },
        Diagnostics::new(
            DiagnosticCapacity::Bounded(NonZeroUsize::MIN),
            DiagnosticOverflow::DiscardOldest,
        ),
        tracing::Level::INFO,
    )?
    .with_prepared_diagnostics(prepared_diagnostics.try_clone()?);
    let logger = backend.logger_prepared(LogLevel::Info, trace_pool, |source, output| {
        for (key, value) in source.annotations() {
            if key == "boom" {
                return Err(Defect::from(MemoryError::UnsupportedRunContract));
            }
            output.push(key, value).map_err(Defect::from)?;
        }
        Ok(())
    })?;
    let _sealed = memory.seal();

    let span_id = backend
        .start_prepared_span("parent", None, Duration::ZERO, |_| Ok(()))
        .map_err(|defect| defect.message().to_owned())?
        .ok_or("missing parent span")?;
    let ctx = effect::TraceContext {
        span: Some(span_id.clone()),
        annotations: SharedAnnotations::Empty,
    };
    logger.emit_prepared(LogLevel::Info, "linked", Some(&ctx), &[("ok", "1")])?;
    assert_eq!(parented_events.load(Ordering::SeqCst), 1);
    assert_eq!(prepared_diagnostics.try_drain()?.entries().len(), 0);

    // Trigger a redactor defect and verify isolation into PreparedDiagnostics.
    logger.emit_prepared(LogLevel::Info, "refused", Some(&ctx), &[("boom", "1")])?;
    assert_eq!(parented_events.load(Ordering::SeqCst), 1);
    assert_eq!(prepared_diagnostics.try_drain()?.entries().len(), 1);

    backend
        .finish_span(&SpanFinish {
            id: span_id,
            outcome: SpanOutcome::Succeeded,
            cleanup_failed: false,
            time: Duration::ZERO,
        })
        .map_err(|defect| defect.message().to_owned())?;
    Ok(())
}

/// Minimal `tracing::Subscriber` forwarding every event directly to a shared [`FilterLogSink`].
struct SinkForwardSubscriber {
    sink: Arc<FilterLogSink>,
    ids: AtomicU64,
}

impl tracing::Subscriber for SinkForwardSubscriber {
    fn enabled(&self, meta: &tracing::Metadata<'_>) -> bool {
        meta.is_span()
            || meta.target() == "effect::log"
            || self.sink.allows(meta.target(), *meta.level())
    }
    fn new_span(&self, _: &Attributes<'_>) -> Id {
        Id::from_u64(self.ids.fetch_add(1, Ordering::SeqCst) + 1)
    }
    fn record(&self, _: &Id, _: &Record<'_>) {}
    fn record_follows_from(&self, _: &Id, _: &Id) {}
    fn event(&self, event: &tracing::Event<'_>) {
        self.sink.record_event(event);
    }
    fn enter(&self, _: &Id) {}
    fn exit(&self, _: &Id) {}
}

fn test_is_redacted(key: &str) -> bool {
    matches!(key, "secret" | "password" | "authorization")
}

/// Exercise prepared text/JSON emission and borrowed `read_recent_*_into` reads with 0 heap allocs.
fn assert_prepared_sink_zero_alloc_hot_path(
    sink: &FilterLogSink,
) -> Result<(), Box<dyn std::error::Error>> {
    let (reload_res, reload_allocs) =
        counted(|| sink.set_directives_atomic("info,effect_sql=debug", false, false));
    reload_res?;
    assert_eq!(
        reload_allocs, 0,
        "prepared hot-reload must allocate zero heap bytes"
    );
    assert_eq!(sink.generation(), 1);

    let rec = SinkEventRecord {
        level: tracing::Level::INFO,
        target: "effect_sql::pool",
        event: "pool.ready",
        message: "connected",
        ctx: SinkTraceContext::default(),
        fields: &[("conns", SinkFieldValue::U64(4))],
    };
    let ((), emit_allocs) = counted(|| sink.record_structured_event(&rec));
    assert_eq!(
        emit_allocs, 0,
        "prepared text log emit must allocate zero heap bytes"
    );

    let (json_reload, json_reload_allocs) =
        counted(|| sink.set_directives_atomic("info,effect_sql=debug", false, true));
    json_reload?;
    assert_eq!(
        json_reload_allocs, 0,
        "prepared JSON hot-reload must allocate zero heap bytes"
    );
    let ((), json_emit_allocs) = counted(|| sink.record_structured_event(&rec));
    assert_eq!(
        json_emit_allocs, 0,
        "prepared JSON log emit must allocate zero heap bytes"
    );

    let mut read_buf = [0_u8; 1024];
    let (read_res, read_allocs) = counted(|| sink.read_recent_logs_into(&mut read_buf));
    assert_eq!(
        read_allocs, 0,
        "read_recent_logs_into must allocate zero heap bytes"
    );
    let written = read_res.map_err(|req| format!("read buffer too small: need {req}"))?;
    let text = core::str::from_utf8(read_buf.get(..written).unwrap_or(&[]))?;
    assert!(text.contains("\"event\":\"pool.ready\""));
    assert!(text.contains("\"conns\":4"));

    let mut tiny = [0_u8; 4];
    let (tiny_res, tiny_allocs) = counted(|| sink.read_recent_logs_into(&mut tiny));
    assert_eq!(tiny_allocs, 0);
    assert_eq!(tiny_res, Err(written));

    let (span_res, span_allocs) = counted(|| sink.read_recent_spans_into(&mut read_buf));
    assert_eq!(span_allocs, 0);
    assert_eq!(span_res, Ok(0));
    Ok(())
}

#[test]
/// Verify exact `PreparedFilterLogSinkCapacity::partition_demand`, zero-heap-alloc hot path,
/// and zero-leak teardown across `PreparedMemory::seal().close()`.
fn prepared_filter_log_sink_exact_demand_zero_alloc_and_clean_seal_close()
-> Result<(), Box<dyn std::error::Error>> {
    let cases = [
        PreparedFilterLogSinkCapacity {
            max_logs: 0,
            max_protected_logs: 0,
            max_spans: 0,
            line_bytes: Bytes::new(0),
            max_rules: 0,
        },
        PreparedFilterLogSinkCapacity {
            max_logs: 4,
            max_protected_logs: 2,
            max_spans: 4,
            line_bytes: Bytes::new(256),
            max_rules: 4,
        },
        PreparedFilterLogSinkCapacity {
            max_logs: 8,
            max_protected_logs: 4,
            max_spans: 6,
            line_bytes: Bytes::new(512),
            max_rules: 8,
        },
    ];
    let controls_region = RegionId::named("controls");
    let sink_region = RegionId::named("filter-sink");
    let controls_cap = Bytes::new(64 * 1024);

    for cap in cases {
        let demand = cap.partition_demand()?;
        assert_eq!(demand.storage_bytes, cap.storage_bytes()?);
        assert_eq!(demand.partition_bytes, cap.partition_bytes()?);

        let memory = two_partition_memory(
            controls_region,
            sink_region,
            controls_cap,
            demand.partition_bytes,
        )?;
        let (sink_res, prep_allocs) =
            counted(|| FilterLogSink::prepare_in(&memory, sink_region, cap, test_is_redacted));
        assert_eq!(prep_allocs, 0, "prepare_in must allocate zero global heap bytes");
        let sink = sink_res?;

        let usage = memory.usage(sink_region)?;
        assert_eq!(usage.active_payload, demand.storage_bytes);
        assert_eq!(usage.active_backing, demand.partition_bytes);
        assert_eq!(usage.active_allocations, demand.allocations);

        let sealed = memory.seal();
        if cap.max_rules > 0 && cap.max_logs > 0 {
            assert_prepared_sink_zero_alloc_hot_path(&sink)?;
        }
        drop(sink);
        let after_drop = sealed.usage(sink_region)?;
        assert_eq!(after_drop.active_allocations, 0);
        assert_eq!(after_drop.active_backing, Bytes::new(0));
        assert_eq!(after_drop.active_payload, Bytes::new(0));
        sealed.close();

        if demand.partition_bytes.get() >= std::mem::align_of::<usize>() {
            let tight = Bytes::new(demand.partition_bytes.get() - std::mem::align_of::<usize>());
            let tight_mem =
                two_partition_memory(controls_region, sink_region, controls_cap, tight)?;
            assert!(
                FilterLogSink::prepare_in(&tight_mem, sink_region, cap, test_is_redacted).is_err()
            );
        }
    }
    Ok(())
}

#[test]
/// Verify lock-free `AtomicU8` fast-path rejection and two-stage `"effect::log"` `TargetPeekVisitor`
/// reject disallowed events with zero heap allocations.
fn filter_log_sink_fast_path_and_two_stage_peek_zero_alloc()
-> Result<(), Box<dyn std::error::Error>> {
    let (region, memory) = test_memory("filter-fast-path")?;
    let cap = PreparedFilterLogSinkCapacity {
        max_logs: 8,
        max_protected_logs: 4,
        max_spans: 4,
        line_bytes: Bytes::new(512),
        max_rules: 4,
    };
    let sink = Arc::new(FilterLogSink::prepare_in(&memory, region, cap, test_is_redacted)?);
    let sealed = memory.seal();

    let dispatch = tracing::Dispatch::new(SinkForwardSubscriber {
        sink: Arc::clone(&sink),
        ids: AtomicU64::new(0),
    });

    // Warm static tracing callsites once before measuring allocations.
    tracing::dispatcher::with_default(&dispatch, || {
        tracing::event!(target: "other::mod", tracing::Level::DEBUG, "warm-debug");
        tracing::event!(
            target: "effect::log",
            tracing::Level::INFO,
            effect.target = "blocked::sub",
            "warm-effect-log"
        );
    });

    // 1. Default OFF: lock-free AtomicU8 fast-path rejects without touching lock or visitor.
    let ((), off_allocs) = counted(|| {
        tracing::dispatcher::with_default(&dispatch, || {
            tracing::event!(target: "other::mod", tracing::Level::ERROR, "off-reject");
        });
    });
    assert_eq!(off_allocs, 0);
    assert_eq!(sink.read_recent_logs(), "");

    // 2. Enable only `effect_sql=info`: DEBUG fast-rejects via AtomicU8; `effect::log` with
    //    `effect.target = "blocked::sub"` fast-rejects in TargetPeekVisitor with 0 allocs.
    sink.set_directives_atomic("off,effect_sql=info", false, false)?;
    let ((), debug_reject_allocs) = counted(|| {
        tracing::dispatcher::with_default(&dispatch, || {
            tracing::event!(target: "effect_sql::pool", tracing::Level::DEBUG, "too-verbose");
        });
    });
    assert_eq!(debug_reject_allocs, 0);

    let ((), peek_reject_allocs) = counted(|| {
        tracing::dispatcher::with_default(&dispatch, || {
            tracing::event!(
                target: "effect::log",
                tracing::Level::INFO,
                effect.target = "blocked::sub",
                "peek-rejected"
            );
        });
    });
    assert_eq!(peek_reject_allocs, 0);
    assert_eq!(sink.read_recent_logs(), "");

    // 3. Allowed `effect::log` passes two-stage peek and records with 0 heap allocations.
    let ((), allowed_allocs) = counted(|| {
        tracing::dispatcher::with_default(&dispatch, || {
            tracing::event!(
                target: "effect::log",
                tracing::Level::INFO,
                effect.target = "effect_sql::pool",
                rows = 9_u64,
                "peek-accepted"
            );
        });
    });
    assert_eq!(allowed_allocs, 0);
    let logs = sink.read_recent_logs();
    assert!(logs.contains("effect_sql::pool"));
    assert!(logs.contains("peek-accepted"));
    assert!(logs.contains("rows=9"));

    drop(dispatch);
    drop(sink);
    sealed.close();
    Ok(())
}

#[test]
/// Verify `TracingBackend::logger_prepared` projects `effect.target` and typed annotations cleanly
/// into `FilterLogSink` without emitting raw `PreparedTraceContext` debug dumps.
fn prepared_logger_projects_effect_target_and_typed_annotations()
-> Result<(), Box<dyn std::error::Error>> {
    let (region, memory) = test_memory("prepared-logger-projection")?;
    let controls = memory.frames(region, 4, Layout::from_size_align(4096, 64)?)?;
    let trace_pool = PreparedTracePool::prepare(
        &memory,
        region,
        PreparedTraceCapacity {
            snapshots: 4,
            annotations: 8,
            bytes_per_snapshot: Bytes::new(256),
        },
    )?;
    let sink_cap = PreparedFilterLogSinkCapacity {
        max_logs: 8,
        max_protected_logs: 4,
        max_spans: 4,
        line_bytes: Bytes::new(512),
        max_rules: 4,
    };
    let sink = Arc::new(FilterLogSink::prepare_in(
        &memory,
        region,
        sink_cap,
        test_is_redacted,
    )?);
    sink.set_directives_atomic("off,effect_sql=info", false, true)?;

    let dispatch = tracing::Dispatch::new(SinkForwardSubscriber {
        sink: Arc::clone(&sink),
        ids: AtomicU64::new(0),
    });
    let backend = TracingBackend::prepare(
        dispatch,
        &controls,
        &memory,
        region,
        PreparedTracingCapacity {
            spans: NonZeroUsize::MIN,
            name_bytes: Bytes::new(32),
            annotations: 4,
            annotation_bytes: Bytes::new(128),
        },
        Diagnostics::new(
            DiagnosticCapacity::Unbounded,
            DiagnosticOverflow::DiscardOldest,
        ),
        tracing::Level::INFO,
    )?;
    let logger = backend.logger_prepared(LogLevel::Info, trace_pool, |source, output| {
        for (key, value) in source.annotations() {
            if key != "secret" {
                output.push(key, value).map_err(Defect::from)?;
            }
        }
        Ok(())
    })?;
    let sealed = memory.seal();

    logger.emit_prepared(
        LogLevel::Info,
        "dropped target",
        None,
        &[("effect.target", "unselected::mod"), ("rows", "1")],
    )?;
    logger.emit_prepared(
        LogLevel::Info,
        "query ok",
        None,
        &[
            ("effect.target", "effect_sql::pool"),
            ("effect.trace_id", "112233445566778899aabbccddeeff00"),
            ("rows", "42"),
            ("cached", "true"),
            ("latency_ms", "1.25"),
            ("label", "primary db"),
            ("secret", "top-secret"),
        ],
    )?;

    let logs = sink.read_recent_logs();
    assert!(!logs.contains("dropped target"));
    assert!(!logs.contains("PreparedTraceContext"));
    assert!(!logs.contains("top-secret"));
    assert!(logs.contains("\"target\":\"effect_sql::pool\""));
    assert!(logs.contains("\"trace_id\":\"112233445566778899aabbccddeeff00\""));
    assert!(logs.contains("\"message\":\"query ok\""));
    assert!(logs.contains("\"rows\":42"));
    assert!(logs.contains("\"cached\":true"));
    assert!(logs.contains("\"latency_ms\":1.25"));
    assert!(logs.contains("\"label\":\"primary db\""));

    drop(logger);
    drop(backend);
    drop(sink);
    sealed.close();
    Ok(())
}

#[test]
/// Verify `FilterLogSink::record_span_record` enforces `level` on both the fast gate and
/// target-rule envelope gate (never bypassing `WARN` filters with `DEBUG`/`INFO`) and stamps
/// the caller's actual `level`.
fn record_span_record_respects_level_filter_and_stamps_level()
-> Result<(), Box<dyn std::error::Error>> {
    let (region, memory) = test_memory("record-span-record-level-filter")?;
    let sink_cap = PreparedFilterLogSinkCapacity {
        max_logs: 4,
        max_protected_logs: 2,
        max_spans: 8,
        line_bytes: Bytes::new(512),
        max_rules: 4,
    };
    let sink = FilterLogSink::prepare_in(&memory, region, sink_cap, test_is_redacted)?;
    let sealed = memory.seal();

    // 1. Global WARN filter: fast-level gate rejects DEBUG and INFO; WARN and ERROR pass with
    // their actual level stamped.
    sink.set_directives_atomic("warn", false, true)?;
    sink.record_span_record(
        tracing::Level::DEBUG,
        "app::db",
        "1111111111111111",
        &[("phase", SinkFieldValue::Str("debug-drop"))],
    );
    sink.record_span_record(
        tracing::Level::INFO,
        "app::db",
        "1111111111111111",
        &[("phase", SinkFieldValue::Str("info-drop"))],
    );
    assert_eq!(sink.read_recent_spans(), "");

    sink.record_span_record(
        tracing::Level::WARN,
        "app::db",
        "1111111111111111",
        &[("phase", SinkFieldValue::Str("warn-keep"))],
    );
    sink.record_span_record(
        tracing::Level::ERROR,
        "app::db",
        "2222222222222222",
        &[("phase", SinkFieldValue::Str("error-keep"))],
    );
    let spans = sink.read_recent_spans();
    let lines: Vec<&str> = spans.lines().collect();
    assert_eq!(lines.len(), 2, "expected 2 span.record lines:\n{spans}");
    assert!(lines.first().is_some_and(|line| {
        line.contains("\"level\":\"WARN\"")
            && line.contains("\"event\":\"span.record\"")
            && line.contains("\"phase\":\"warn-keep\"")
    }));
    assert!(lines.get(1).is_some_and(|line| {
        line.contains("\"level\":\"ERROR\"")
            && line.contains("\"event\":\"span.record\"")
            && line.contains("\"phase\":\"error-keep\"")
    }));
    assert!(!spans.contains("debug-drop"));
    assert!(!spans.contains("info-drop"));

    // 2. Mixed target rules (`warn,app::verbose=debug`): max_enabled_level is DEBUG so the fast
    // gate passes, proving `emit_envelope` uses `level` (not `Level::ERROR`) against target rules.
    sink.clear_spans();
    sink.set_directives_atomic("warn,app::verbose=debug", false, true)?;
    sink.record_span_record(
        tracing::Level::DEBUG,
        "app::db",
        "3333333333333333",
        &[("phase", SinkFieldValue::Str("db-debug-drop"))],
    );
    sink.record_span_record(
        tracing::Level::INFO,
        "app::db",
        "3333333333333333",
        &[("phase", SinkFieldValue::Str("db-info-drop"))],
    );
    sink.record_span_record(
        tracing::Level::DEBUG,
        "app::verbose",
        "4444444444444444",
        &[("phase", SinkFieldValue::Str("verbose-debug-keep"))],
    );
    let mixed = sink.read_recent_spans();
    let mixed_lines: Vec<&str> = mixed.lines().collect();
    assert_eq!(
        mixed_lines.len(),
        1,
        "expected only app::verbose DEBUG line:\n{mixed}"
    );
    assert!(mixed_lines.first().is_some_and(|line| {
        line.contains("\"level\":\"DEBUG\"")
            && line.contains("\"target\":\"app::verbose\"")
            && line.contains("\"phase\":\"verbose-debug-keep\"")
    }));
    assert!(!mixed.contains("db-debug-drop"));
    assert!(!mixed.contains("db-info-drop"));

    drop(sink);
    sealed.close();
    Ok(())
}
