use super::*;
use effect::memory::{MemoryPlan, Partition};
use effect::{DiagnosticCapacity, DiagnosticOverflow, SpanOutcome};
use std::alloc::{GlobalAlloc, Layout, System};
use std::cell::Cell;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;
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
}

/// Test subscriber retaining span records or scope-entry counters for assertions.
struct Subscriber(#[doc = "Shared subscriber observations retained for integration assertions."] Arc<Counts>);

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
    }
    /// Observe native span exit and update the test’s scope accounting where configured.
    fn exit(&self, _: &Id) {
        self.0.entered.fetch_sub(1, Ordering::SeqCst);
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
    assert_eq!(clones, 2);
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
