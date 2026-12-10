use super::*;
use effect::memory::{MemoryPlan, Partition};
use effect::{DiagnosticCapacity, DiagnosticOverflow, SpanOutcome};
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
        ALLOCATIONS.with(|count| count.replace(None).unwrap()),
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

#[test]
/// Verify that ordinary span owner and index use caller storage.
fn ordinary_span_owner_and_index_use_caller_storage() {
    let (_, positive) = counted(|| std::hint::black_box(Box::new(17)));
    assert!(positive > 0);
    let region = RegionId::named("tracing-storage-allocation");
    let bytes = Bytes::new(1024 * 1024);
    let memory = MemoryPlan::new(
        bytes,
        &[Partition {
            id: region,
            capacity: bytes,
        }],
    )
    .unwrap()
    .metadata(region)
    .unwrap()
    .alignment(64)
    .unwrap()
    .prepare()
    .unwrap();
    let controls = memory
        .frames(region, 4, Layout::from_size_align(4096, 64).unwrap())
        .unwrap();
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
        TracingBackend::new(dispatch, &storage, diagnostics)
    });
    assert_eq!(allocations, 0, "creating the span owner and fixed index");
    let backend = backend.unwrap();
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
    finish(start().unwrap().unwrap()).unwrap();
    let (first, first_allocations) = counted(start);
    let (second, growth_allocations) = counted(start);
    assert_eq!(first_allocations, 0, "first live entry");
    assert_eq!(growth_allocations, 0, "second live entry");
    assert_eq!(backend.active(), 2);
    assert!(start().is_err());
    assert_eq!(counts.created.load(Ordering::SeqCst), 3);
    let first = first.unwrap().unwrap();
    let trace = effect::TraceContext {
        span: Some(first.clone()),
        ..Default::default()
    };
    let hook: &dyn PollInstrumentation = &backend;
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
        hook.with_scope(&trace, &mut || panic!("poll unwound"))
    }));
    assert!(unwound.is_err());
    assert_eq!(counts.entered.load(Ordering::SeqCst), 0);
    let (closed, close_allocations) = counted(|| finish(first));
    closed.unwrap();
    assert_eq!(close_allocations, 0);
    let reused = start().unwrap().unwrap();
    finish(second.unwrap().unwrap()).unwrap();
    finish(reused).unwrap();
    assert_eq!(backend.active(), 0);
    let clones = counts.cloned.load(Ordering::SeqCst);
    let created = counts.created.load(Ordering::SeqCst);
    assert_eq!(clones, 0);
    assert_eq!(counts.enter_calls.load(Ordering::SeqCst), 2);
    assert_eq!(counts.exit_calls.load(Ordering::SeqCst), 2);
    assert_eq!(created, 4);
    assert_eq!(counts.released.load(Ordering::SeqCst), created + clones);
    let alias = backend.try_clone().unwrap();
    drop(backend);
    assert_eq!(controls.active(), 1);
    drop(alias);
    assert_eq!(controls.active(), 0);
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
        select: move |_: &()| Arc::clone(&hook),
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
            backend.finish_without_hook(&SpanFinish {
                id,
                outcome: SpanOutcome::Succeeded,
                cleanup_failed: false,
                time: Duration::ZERO,
            });
        }
        assert_eq!(backend.active(), 0);
    }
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
    )?;
    let after = memory.usage(region)?.active_payload;
    assert_eq!(after.get() - before.get(), expected_storage.get());
    let tracer = backend.tracer(|annotations| Ok(annotations.clone()))?;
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
    assert!(diagnostics.drain().is_empty());
    assert_eq!(backend.active(), 0);
    assert_eq!(counts.created.load(Ordering::SeqCst), 1);

    // Also verify cached `Debug` formatting on `PreparedSpanStart`.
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
    backend.finish_without_hook(&SpanFinish {
        id,
        outcome: SpanOutcome::Succeeded,
        cleanup_failed: false,
        time: Duration::ZERO,
    });
    assert_eq!(backend.active(), 0);
    Ok(())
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
        let backend = TracingBackend::new(dispatch, &storage, diagnostics.clone())?;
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
        assert!(diagnostics.drain().is_empty());
    }
    Ok(())
}
