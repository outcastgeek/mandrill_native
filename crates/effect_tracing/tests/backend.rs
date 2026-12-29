extern crate effect as fx;
use effect::memory::{
    Bytes, FramePool, Memory, MemoryError, MemoryPlan, Partition, RegionId, RunFrames,
};
use effect::*;
use effect_tracing::{
    FilterLogSink, PreparedFilterLogSinkCapacity, SinkEventRecord, SinkFieldValue, SinkSpanRecord,
    SinkTraceContext, TargetFilterError, TracingBackend, TracingStorage,
};
use std::alloc::Layout;
use std::num::NonZeroUsize;
use std::sync::{
    Arc, Mutex,
    atomic::{AtomicU64, Ordering},
};

/// Local prepared scope backing for integration tests without external `unwrap`/`panic` fixtures.
struct ScopeMemory<E: Send + 'static> {
    /// Frame pool storing recipe closures.
    recipes: FramePool<'static>,
    /// Execution and cleanup frames with cancellation support.
    frames: RunFrames,
    /// Prepared scoped execution authority.
    execution: PreparedScopedExecution<E>,
    /// Retained scope pool keeping execution storage live.
    _scopes: PreparedScopePool<E>,
    /// Sealed backing memory keeping all pools valid.
    _memory: Memory<'static>,
}

impl<E: Send + 'static> ScopeMemory<E> {
    /// Provision parallel scope fixtures with explicit finalizer and scope counts.
    fn prepare_parallel(finalizers: usize, scopes: usize) -> Result<Self, MemoryError> {
        let region = RegionId::named("tracing-scope-fixture");
        let bytes = Bytes::new(8 * 1024 * 1024);
        let partitions = [Partition {
            id: region,
            capacity: bytes,
        }];
        let memory = MemoryPlan::new(bytes, &partitions)?
            .metadata(region)?
            .alignment(64)?
            .prepare()?;
        let layout = Layout::from_size_align(16384, 64).map_err(|_| MemoryError::InvalidLayout)?;
        let recipes = memory.frames(region, 32, layout)?;
        let frames = RunFrames::new(
            memory.frames(region, 64, layout)?,
            memory.frames(region, 32, layout)?,
        )?
        .with_cancellation(&memory, region, 16, 16)?
        .with_child_cancellation_groups(
            &memory,
            region,
            16,
            16,
            NonZeroUsize::MIN.saturating_add(3),
            NonZeroUsize::MIN.saturating_add(7),
        )?;
        let cleanup = PreparedCleanupConfig::new(
            PreparedCleanupPool::<E>::prepare(&memory, region, 16, 8)?,
            memory.frames(region, 16, PreparedCleanupPool::<E>::frame_layout())?,
        );
        let panics = PreparedPanicPool::prepare(
            &memory,
            region,
            PreparedPanicConfig {
                slots: 16,
                bytes_per_message: Bytes::new(256),
                overflow: PanicMessageOverflow::Utf8Prefix,
            },
        )?;
        let callbacks = memory.frames(region, 16, layout)?;
        let limits = PreparedScopeLimits {
            finalizers,
            segments: 0,
        };
        let pool = effect_scope! {
            prepare_pool;
            memory: &memory,
            metadata: region,
            scopes: scopes,
            limits: limits,
            callbacks: callbacks,
            cleanup: cleanup,
            panic_diagnostics: panics,
        }?;
        let execution = effect_scope! {
            prepare_execution;
            scopes: &pool,
            frames: &frames,
        }?;
        Ok(Self {
            recipes,
            frames,
            execution,
            _scopes: pool,
            _memory: memory.seal(),
        })
    }

    /// Admit recipe construction against this fixture pool with the selected capacity mapping.
    fn construction<R: Send + Sync + 'static>(
        &self,
        on_capacity: fn(MemoryError) -> E,
    ) -> Result<EffectConstruction<R, E>, MemoryError> {
        effect! {
            construction;
            pool: &self.recipes,
            on_capacity: on_capacity,
        }
    }
}

/// Local thread-backed task spawner used to verify dispatch propagation across threads.
#[derive(Default)]
struct Threads {
    /// Spawned OS worker handles joined explicitly before assertions.
    workers: Mutex<Vec<std::thread::JoinHandle<()>>>,
}

impl TaskSpawner for Threads {
    fn spawn(&self, task: ScheduledTask) -> Result<(), Defect> {
        let worker = std::thread::Builder::new()
            .spawn(move || futures_executor::block_on(task))
            .map_err(|error| Defect::new(error.to_string()))?;
        self.workers
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .push(worker);
        Ok(())
    }
}

impl Threads {
    /// Join all accepted worker threads and assert panic containment.
    fn finish(&self) {
        let workers = std::mem::take(
            &mut *self
                .workers
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner),
        );
        for worker in workers {
            assert!(
                worker.join().is_ok(),
                "fixture worker escaped task panic capture"
            );
        }
    }
}
#[derive(Default)]
/// Thread-safe native span and event records collected by the tracing integration subscriber.
struct Records {
    /// Native span identifier sequence used by the test subscriber.
    ids: AtomicU64,
    /// Retained span storage or admission count controlling live native spans.
    spans: Mutex<Vec<(Option<u64>, String)>>,
    /// Native tracing events captured for integration assertions.
    events: Mutex<Vec<(Option<u64>, String)>>,
    /// Recorded native span field updates used by integration assertions.
    changes: Mutex<Vec<String>>,
    /// Native span reference counts recorded by the test subscriber.
    references: [AtomicU64; 2],
    /// Native span identifiers observed as retired by the test subscriber.
    closed: AtomicU64,
    /// Total native span entries observed by the test subscriber.
    enter_calls: AtomicU64,
    /// Total native span exits observed by the test subscriber.
    exit_calls: AtomicU64,
}
#[derive(Clone)]
/// Test subscriber retaining span records or scope-entry counters for assertions.
struct Subscriber(
    #[doc = "Shared subscriber observations retained for integration assertions."] Arc<Records>,
);
/// Formatting visitor accumulating native tracing field values for assertions.
struct Fields(
    #[doc = "Formatted native tracing fields accumulated for integration assertions."] String,
);
impl tracing::field::Visit for Fields {
    /// Append a native field name and debug-formatted value to the assertion record.
    fn record_debug(&mut self, field: &tracing::field::Field, value: &dyn std::fmt::Debug) {
        use std::fmt::Write;
        let _ = write!(&mut self.0, "{field}={value:?};");
    }
}
impl tracing::Subscriber for Subscriber {
    /// Enable native metadata so this test observes every emitted span and event.
    fn enabled(&self, _: &tracing::Metadata<'_>) -> bool {
        true
    }
    /// Allocate or return a native test span identifier and record its creation.
    fn new_span(&self, attrs: &tracing::span::Attributes<'_>) -> tracing::span::Id {
        let mut fields = Fields(String::new());
        attrs.record(&mut fields);
        self.0
            .spans
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .push((attrs.parent().map(tracing::span::Id::into_u64), fields.0));
        let raw_id = self.0.ids.fetch_add(1, Ordering::SeqCst);
        if let Ok(index) = usize::try_from(raw_id)
            && let Some(slot) = self.0.references.get(index)
        {
            slot.store(1, Ordering::SeqCst);
        }
        tracing::span::Id::from_u64(raw_id + 1)
    }
    /// Record native tracing fields or lifecycle failure details in the selected retained storage.
    fn record(&self, _: &tracing::span::Id, values: &tracing::span::Record<'_>) {
        let mut fields = Fields(String::new());
        values.record(&mut fields);
        self.0
            .changes
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .push(fields.0);
    }
    /// Accept causal-link notifications without adding test-specific relationship state.
    fn record_follows_from(&self, _: &tracing::span::Id, _: &tracing::span::Id) {}
    /// Observe a native tracing event according to this subscriber’s recording policy.
    fn event(&self, event: &tracing::Event<'_>) {
        let mut fields = Fields(String::new());
        event.record(&mut fields);
        self.0
            .events
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .push((event.parent().map(tracing::span::Id::into_u64), fields.0));
    }
    /// Enter this adapter’s selected native context and return its restoration guard.
    fn enter(&self, _: &tracing::span::Id) {
        self.0.enter_calls.fetch_add(1, Ordering::SeqCst);
    }
    /// Observe native span exit and update the test’s scope accounting where configured.
    fn exit(&self, _: &tracing::span::Id) {
        self.0.exit_calls.fetch_add(1, Ordering::SeqCst);
    }
    /// Retain the test span identifier while recording clone ownership where needed.
    fn clone_span(&self, id: &tracing::span::Id) -> tracing::span::Id {
        if let Some(index) = usize::try_from(id.into_u64())
            .ok()
            .and_then(|n| n.checked_sub(1))
            && let Some(slot) = self.0.references.get(index)
        {
            slot.fetch_add(1, Ordering::SeqCst);
        }
        id.clone()
    }
    /// Observe native span retirement and report that the test subscriber can close it.
    fn try_close(&self, id: tracing::span::Id) -> bool {
        let last = usize::try_from(id.into_u64())
            .ok()
            .and_then(|n| n.checked_sub(1))
            .and_then(|index| self.0.references.get(index))
            .is_some_and(|slot| slot.fetch_sub(1, Ordering::SeqCst) == 1);
        if last {
            self.0.closed.fetch_add(1, Ordering::SeqCst);
        }
        last
    }
}
/// Test capability environment sharing the selected task, clock, logger, and tracer providers.
struct Env {
    /// Clock capability selected for this environment’s timing operations.
    clock: TestClock,
    /// Task-spawning capability retained by this environment.
    tasks: Threads,
    /// Logging capability retained by this environment.
    logger: Logger,
    /// Tracing capability retained by this environment.
    tracer: Tracer,
}
impl HasClock for Env {
    /// Clock capability selected by this environment.
    type Clock = TestClock;
    /// Borrow the environment’s selected clock capability.
    fn clock(&self) -> &TestClock {
        &self.clock
    }
}
impl HasTaskSpawner for Env {
    /// Thread-backed task provider used to exercise tracing dispatch across worker boundaries.
    type Tasks = Threads;
    /// Borrow the thread-backed task provider selected by this test environment.
    fn task_spawner(&self) -> &Threads {
        &self.tasks
    }
}
impl HasLogger for Env {
    /// Borrow the configured logging capability for this environment.
    fn logger(&self) -> &Logger {
        &self.logger
    }
}
impl HasTracer for Env {
    /// Borrow the configured tracing capability for this environment.
    fn tracer(&self) -> &Tracer {
        &self.tracer
    }
}
#[test]
/// Verify that configured dispatch survives threads with explicit parent redaction and retirement.
fn configured_dispatch_survives_threads_with_explicit_parent_redaction_and_retirement()
-> Result<(), Box<dyn std::error::Error>> {
    let records = Arc::new(Records::default());
    let diagnostics = Diagnostics::new(
        DiagnosticCapacity::Unbounded,
        DiagnosticOverflow::DiscardOldest,
    );
    let region = RegionId::named("tracing-backend-test");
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
    let controls = memory.frames(region, 16, Layout::from_size_align(4096, 64)?)?;
    let storage = TracingStorage::prepare(
        &controls,
        &memory,
        region,
        NonZeroUsize::MIN.saturating_add(1),
    )?;
    let backend = TracingBackend::new(
        tracing::Dispatch::new(Subscriber(Arc::clone(&records))),
        &storage,
        diagnostics.clone(),
        tracing::Level::INFO,
    )?;
    drop(storage);
    let _sealed = memory.seal();
    let scopes = ScopeMemory::prepare_parallel(1, 1)?;
    let construction = scopes.construction(|_| ())?;
    let redact = |annotations: &Annotations| {
        Ok(annotations
            .iter()
            .filter(|(key, _)| key.as_ref() != "secret")
            .map(|(key, value)| (Arc::clone(key), Arc::clone(value)))
            .collect())
    };
    let env = Arc::new(Env {
        clock: TestClock::default(),
        tasks: Threads::default(),
        logger: backend.logger(LogLevel::Info, redact)?,
        tracer: backend.tracer(redact)?,
    });
    let program: Effect<(), (), Env> = span! { annotations: Annotations::from([(
            Arc::from("secret"),
            Arc::from("private"),
        )]), effect: span! { name: "root", effect: effect_scope! {
    storage: &construction, execution: &scopes.execution, body: |scope| {
            effect! {
     bind;
     program: scope
                .fork(span! { name: "child", effect: Effect::log(LogLevel::Info, "child event"), }),
     body: |fiber| fiber.join(),
     }
        },
    }, }, };
    assert_eq!(
        futures_executor::block_on(
            program.run_with_frames(Arc::clone(&env), scopes.frames.try_clone()?)
        ),
        Exit::Success(())
    );
    env.tasks.finish();
    assert_eq!(backend.active(), 0);
    assert_eq!(records.closed.load(Ordering::SeqCst), 2);
    assert_eq!(diagnostics.drain(), [] as [Defect; 0]);
    let spans = records
        .spans
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .clone();
    assert_eq!(spans.len(), 2);
    assert_eq!(spans.get(1).map(|(parent, _)| *parent), Some(Some(1)));
    assert!(spans.iter().all(|(_, fields)| !fields.contains("private")));
    let events = records
        .events
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .clone();
    assert_eq!(events.len(), 1);
    assert_eq!(events.first().map(|(parent, _)| *parent), Some(Some(2)));
    assert!(
        records
            .changes
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .iter()
            .any(|fields| fields.contains("Succeeded"))
    );
    drop(backend);
    assert!(controls.active() > 0);
    drop(env);
    assert_eq!(controls.active(), 0);
    Ok(())
}

#[test]
/// Verify `with_span_in` runs with caller-funded recipe storage and a prepared `TracingBackend` poll hook.
fn with_span_in_uses_prepared_storage_and_prepared_poll_hook()
-> Result<(), Box<dyn std::error::Error>> {
    /// Environment exposing prepared tracer, clock, and `TracingBackend` poll hook.
    struct FramedEnv {
        /// Test clock supplying deterministic timestamps.
        clock: TestClock,
        /// Prepared tracer bound to `backend`.
        tracer: Tracer,
        /// Prepared tracing backend retained as a `PreparedPollHook`.
        backend: TracingBackend,
    }
    impl HasClock for FramedEnv {
        type Clock = TestClock;
        fn clock(&self) -> &TestClock {
            &self.clock
        }
    }
    impl HasTracer for FramedEnv {
        fn tracer(&self) -> &Tracer {
            &self.tracer
        }
    }

    let records = Arc::new(Records::default());
    let diagnostics = Diagnostics::new(
        DiagnosticCapacity::Unbounded,
        DiagnosticOverflow::DiscardOldest,
    );
    let region = RegionId::named("tracing-with-span-in-test");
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
    let controls = memory.frames(region, 8, Layout::from_size_align(4096, 64)?)?;
    let capacity = effect_tracing::PreparedTracingCapacity {
        spans: NonZeroUsize::MIN.saturating_add(1),
        name_bytes: Bytes::new(64),
        annotations: 4,
        annotation_bytes: Bytes::new(256),
    };
    let backend = TracingBackend::prepare(
        tracing::Dispatch::new(Subscriber(Arc::clone(&records))),
        &controls,
        &memory,
        region,
        capacity,
        diagnostics.clone(),
        tracing::Level::DEBUG,
    )?;
    let tracer = backend.tracer_prepared(|annotations, output| {
        for (key, value) in annotations {
            output.push(key, value).map_err(Defect::from)?;
        }
        Ok(())
    })?;
    let _sealed = memory.seal();

    let scopes = ScopeMemory::prepare_parallel(1, 1)?;
    let construction = scopes.construction(|_| ())?;
    let env = Arc::new(FramedEnv {
        clock: TestClock::default(),
        tracer,
        backend: backend.try_clone()?,
    });
    let inner: Effect<usize, (), FramedEnv> = effect_sync! {
        body: || 42_usize,
    };
    let program =
        effect_tracing::with_span_in(&construction, "framed-span", inner, |env: &FramedEnv| {
            env.backend.try_clone()
        });
    let exit = futures_executor::block_on(
        program.run_with_frames(Arc::clone(&env), scopes.frames.try_clone()?),
    );
    assert_eq!(exit, Exit::Success(42));
    assert_eq!(backend.active(), 0);
    assert_eq!(records.closed.load(Ordering::SeqCst), 1);
    let entered = records.enter_calls.load(Ordering::SeqCst);
    assert!(entered > 0);
    assert_eq!(entered, records.exit_calls.load(Ordering::SeqCst));
    assert_eq!(diagnostics.drain(), [] as [Defect; 0]);
    let spans = records
        .spans
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .clone();
    assert_eq!(spans.len(), 1);
    assert!(
        spans
            .first()
            .is_some_and(|(_, fields)| fields.contains("framed-span"))
    );
    Ok(())
}

/// Redaction predicate used across [`FilterLogSink`] integration tests.
fn redact_sensitive(key: &str) -> bool {
    matches!(key, "password" | "authorization" | "secret")
}

/// Minimal `tracing::Subscriber` forwarding events with attached [`SinkTraceContext`].
struct ContextForwardSubscriber {
    sink: Arc<FilterLogSink>,
    trace_id: &'static str,
    span_id: &'static str,
    parent_span_id: &'static str,
    kind: &'static str,
    span_name: &'static str,
    ids: AtomicU64,
}

impl tracing::Subscriber for ContextForwardSubscriber {
    fn enabled(&self, meta: &tracing::Metadata<'_>) -> bool {
        meta.is_span()
            || meta.target() == "effect::log"
            || self.sink.allows(meta.target(), *meta.level())
    }
    fn new_span(&self, _: &tracing::span::Attributes<'_>) -> tracing::span::Id {
        tracing::span::Id::from_u64(self.ids.fetch_add(1, Ordering::SeqCst) + 1)
    }
    fn record(&self, _: &tracing::span::Id, _: &tracing::span::Record<'_>) {}
    fn record_follows_from(&self, _: &tracing::span::Id, _: &tracing::span::Id) {}
    fn event(&self, event: &tracing::Event<'_>) {
        let ctx = SinkTraceContext {
            trace_id: self.trace_id,
            span_id: self.span_id,
            parent_span_id: self.parent_span_id,
            kind: self.kind,
            span_name: self.span_name,
        };
        self.sink.record_event_with_context(event, &ctx);
    }
    fn enter(&self, _: &tracing::span::Id) {}
    fn exit(&self, _: &tracing::span::Id) {}
}

/// Verify an RFC 3339 UTC microsecond timestamp token (`YYYY-MM-DDTHH:MM:SS.uuuuuuZ`).
fn assert_rfc3339_us_utc(ts: &str) {
    assert_eq!(ts.len(), 27, "expected 27-byte RFC 3339 us timestamp: {ts}");
    assert_eq!(ts.as_bytes().get(4), Some(&b'-'));
    assert_eq!(ts.as_bytes().get(7), Some(&b'-'));
    assert_eq!(ts.as_bytes().get(10), Some(&b'T'));
    assert_eq!(ts.as_bytes().get(13), Some(&b':'));
    assert_eq!(ts.as_bytes().get(16), Some(&b':'));
    assert_eq!(ts.as_bytes().get(19), Some(&b'.'));
    assert_eq!(ts.as_bytes().get(26), Some(&b'Z'));
}

#[test]
/// Verify protected `ERROR`/`WARN` logs survive `DEBUG` bursts and only low-severity evictions
/// increment `evicted_low_severity_count` (in both ordinary and prepared regional modes).
fn filter_log_sink_protected_lane_survives_debug_bursts()
-> Result<(), Box<dyn std::error::Error>> {
    let region = RegionId::named("sink-protected-lane");
    let cap = PreparedFilterLogSinkCapacity {
        max_logs: 3,
        max_protected_logs: 2,
        max_spans: 2,
        line_bytes: Bytes::new(256),
        max_rules: 4,
    };
    let demand = cap.partition_demand()?;
    let memory = MemoryPlan::new(
        demand.partition_bytes.checked_add(Bytes::new(64 * 1024))?,
        &[
            Partition {
                id: RegionId::named("meta"),
                capacity: Bytes::new(64 * 1024),
            },
            Partition {
                id: region,
                capacity: demand.partition_bytes,
            },
        ],
    )?
    .metadata(RegionId::named("meta"))?
    .alignment(64)?
    .prepare()?;
    let prepared_sink = FilterLogSink::prepare_in(&memory, region, cap, redact_sensitive)?;
    let sealed = memory.seal();
    let ordinary_sink = FilterLogSink::new(3, redact_sensitive);

    for sink in [&ordinary_sink, &prepared_sink] {
        sink.set_directives_atomic("trace", false, false)?;
        sink.record_structured_event(&SinkEventRecord {
            level: tracing::Level::ERROR,
            target: "effect_sql::pool",
            event: "db.down",
            message: "fatal-error-1",
            ctx: SinkTraceContext::default(),
            fields: &[],
        });
        sink.record_structured_event(&SinkEventRecord {
            level: tracing::Level::WARN,
            target: "effect_sql::pool",
            event: "db.slow",
            message: "warn-2",
            ctx: SinkTraceContext::default(),
            fields: &[],
        });
        for idx in 0_u64..8 {
            sink.record_structured_event(&SinkEventRecord {
                level: tracing::Level::DEBUG,
                target: "effect_sql::pool",
                event: "burst",
                message: "debug-noise",
                ctx: SinkTraceContext::default(),
                fields: &[("seq", SinkFieldValue::U64(idx))],
            });
        }
        assert_eq!(sink.protected_log_count(), 2);
        assert_eq!(sink.evicted_low_severity_count(), 5);

        let logs = sink.read_recent_logs();
        let lines: Vec<&str> = logs.lines().collect();
        assert_eq!(lines.len(), 5, "2 protected + 3 newest low-severity:\n{logs}");
        assert!(lines.first().is_some_and(|l| l.contains("fatal-error-1")));
        assert!(lines.get(1).is_some_and(|l| l.contains("warn-2")));
        assert!(logs.contains("seq=5"));
        assert!(logs.contains("seq=6"));
        assert!(logs.contains("seq=7"));
        assert!(!logs.contains("seq=0"));
        assert!(!logs.contains("seq=4"));

        sink.clear_logs();
        assert_eq!(sink.protected_log_count(), 0);
        assert_eq!(sink.read_recent_logs(), "");
    }

    drop(prepared_sink);
    sealed.close();
    Ok(())
}

#[test]
/// Verify first-class typed JSON output (string/i64/u64/f64/bool, RFC 3339 UTC `ts`, trace/span
/// correlation, redaction, and duplicate-key protection) for both structured and `tracing::Event` inputs.
fn filter_log_sink_typed_json_sre_envelope_and_redaction()
-> Result<(), Box<dyn std::error::Error>> {
    let sink = Arc::new(FilterLogSink::new(16, redact_sensitive));
    sink.set_directives_atomic("trace", false, true)?;

    let dispatch = tracing::Dispatch::new(ContextForwardSubscriber {
        sink: Arc::clone(&sink),
        trace_id: "0123456789abcdef0123456789abcdef",
        span_id: "0123456789abcdef",
        parent_span_id: "fedcba9876543210",
        kind: "server",
        span_name: "http.request",
        ids: AtomicU64::new(0),
    });
    tracing::dispatcher::with_default(&dispatch, || {
        tracing::event!(
            target: "effect_server::http",
            tracing::Level::INFO,
            effect.event = "request.complete",
            route = "/api/items",
            delta = -7_i64,
            status_code = 200_u64,
            ratio = 1.25_f64,
            ok = true,
            password = "do-not-leak-password",
            level = "shadow-duplicate-key",
            "handled request"
        );
    });

    let logs = sink.read_recent_logs();
    let line = logs.lines().next().ok_or("missing json log line")?;
    assert!(line.starts_with("{\"ts\":\""));
    let ts = line
        .strip_prefix("{\"ts\":\"")
        .and_then(|rest| rest.get(..27))
        .ok_or("missing ts prefix")?;
    assert_rfc3339_us_utc(ts);
    assert!(line.contains("\"level\":\"INFO\""));
    assert!(line.contains("\"target\":\"effect_server::http\""));
    assert!(line.contains("\"trace_id\":\"0123456789abcdef0123456789abcdef\""));
    assert!(line.contains("\"span_id\":\"0123456789abcdef\""));
    assert!(line.contains("\"parent_span_id\":\"fedcba9876543210\""));
    assert!(line.contains("\"kind\":\"server\""));
    assert!(line.contains("\"span\":\"http.request\""));
    assert!(line.contains("\"event\":\"request.complete\""));
    assert!(line.contains("\"message\":\"handled request\""));
    assert!(line.contains("\"route\":\"/api/items\""));
    assert!(line.contains("\"delta\":-7"));
    assert!(line.contains("\"status_code\":200"));
    assert!(line.contains("\"ratio\":1.25"));
    assert!(line.contains("\"ok\":true"));
    assert!(!line.contains("do-not-leak-password"));
    assert!(!line.contains("shadow-duplicate-key"));
    Ok(())
}

#[test]
/// Verify span waterfall lifecycle (`open`/`record`/`event`/`close`), TSV + JSON formatting,
/// span attribute redaction, and `read_recent_spans()` / `clear_spans()`.
fn filter_log_sink_span_waterfall_lifecycle_and_clear()
-> Result<(), Box<dyn std::error::Error>> {
    let sink = FilterLogSink::new(16, redact_sensitive);
    sink.set_directives_atomic("info", false, true)?;

    let ctx = SinkTraceContext {
        trace_id: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        span_id: "1111111111111111",
        parent_span_id: "0000000000000001",
        kind: "server",
        span_name: "GET /health",
    };
    sink.record_span_open(
        tracing::Level::INFO,
        "effect_server::http",
        &ctx,
        &[
            ("http.method", SinkFieldValue::Str("GET")),
            ("authorization", SinkFieldValue::Str("Bearer hidden")),
        ],
    );
    sink.record_span_record(
        tracing::Level::INFO,
        "effect_server::http",
        "1111111111111111",
        &[("http.status", SinkFieldValue::U64(200))],
    );
    sink.record_span_event(
        tracing::Level::INFO,
        "effect_server::http",
        "cache.hit",
        &ctx,
        &[("ttl_s", SinkFieldValue::I64(60)), ("fresh", SinkFieldValue::Bool(true))],
    );
    sink.record_span_close(&SinkSpanRecord {
        level: tracing::Level::INFO,
        target: "effect_server::http",
        name: "GET /health",
        kind: "server",
        trace_id: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        span_id: "1111111111111111",
        parent_span_id: "0000000000000001",
        dur_ms: 12.5,
        status: "ok",
        fields: &[
            ("bytes_out", SinkFieldValue::U64(128)),
            ("secret", SinkFieldValue::Str("never-emit")),
        ],
    });

    assert_eq!(sink.read_recent_logs(), "");
    let spans = sink.read_recent_spans();
    let lines: Vec<&str> = spans.lines().collect();
    assert_eq!(lines.len(), 4, "expected 4 waterfall lifecycle lines:\n{spans}");
    assert!(lines.first().is_some_and(|l| l.contains("\"event\":\"span.open\"") && l.contains("\"http.method\":\"GET\"")));
    assert!(lines.get(1).is_some_and(|l| l.contains("\"event\":\"span.record\"") && l.contains("\"http.status\":200")));
    assert!(lines.get(2).is_some_and(|l| l.contains("\"event\":\"cache.hit\"") && l.contains("\"ttl_s\":60") && l.contains("\"fresh\":true")));
    assert!(lines.get(3).is_some_and(|l| l.contains("\"event\":\"span.close\"") && l.contains("\"dur_ms\":12.5") && l.contains("\"status\":\"ok\"") && l.contains("\"bytes_out\":128")));
    assert!(!spans.contains("Bearer hidden"));
    assert!(!spans.contains("never-emit"));

    // Verify 9-column TSV text format as well.
    sink.clear_spans();
    assert_eq!(sink.read_recent_spans(), "");
    sink.set_directives_atomic("info", false, false)?;
    sink.record_span_close(&SinkSpanRecord {
        level: tracing::Level::INFO,
        target: "effect_server::http",
        name: "GET /health",
        kind: "server",
        trace_id: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        span_id: "1111111111111111",
        parent_span_id: "",
        dur_ms: 3.25,
        status: "ok",
        fields: &[("bytes_out", SinkFieldValue::U64(64))],
    });
    let tsv = sink.read_recent_spans();
    let cols: Vec<&str> = tsv.split('\t').collect();
    assert_eq!(cols.len(), 9, "expected 9-column SRE TSV envelope: {tsv}");
    assert_rfc3339_us_utc(cols.first().copied().unwrap_or(""));
    assert_eq!(cols.get(1), Some(&"INFO"));
    assert_eq!(cols.get(2), Some(&"effect_server::http"));
    assert_eq!(cols.get(3), Some(&"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"));
    assert_eq!(cols.get(4), Some(&"1111111111111111"));
    assert_eq!(cols.get(5), Some(&"-"));
    assert_eq!(cols.get(6), Some(&"server"));
    assert_eq!(cols.get(7), Some(&"span.close"));
    assert!(cols.get(8).is_some_and(|kv| kv.contains("dur_ms=3.25") && kv.contains("status=ok") && kv.contains("bytes_out=64")));
    Ok(())
}

#[test]
/// Verify hot-reload increments `generation()` strictly on valid updates and performs atomic
/// rollback leaving prior rules and `generation()` untouched on invalid directives or rule overflow.
fn filter_log_sink_hot_reload_generation_and_atomic_rollback()
-> Result<(), Box<dyn std::error::Error>> {
    let region = RegionId::named("sink-hot-reload");
    let cap = PreparedFilterLogSinkCapacity {
        max_logs: 4,
        max_protected_logs: 2,
        max_spans: 2,
        line_bytes: Bytes::new(256),
        max_rules: 1,
    };
    let demand = cap.partition_demand()?;
    let memory = MemoryPlan::new(
        demand.partition_bytes.checked_add(Bytes::new(64 * 1024))?,
        &[
            Partition {
                id: RegionId::named("meta"),
                capacity: Bytes::new(64 * 1024),
            },
            Partition {
                id: region,
                capacity: demand.partition_bytes,
            },
        ],
    )?
    .metadata(RegionId::named("meta"))?
    .alignment(64)?
    .prepare()?;
    let sink = FilterLogSink::prepare_in(&memory, region, cap, redact_sensitive)?;
    let sealed = memory.seal();

    assert_eq!(sink.generation(), 0);
    assert!(!sink.allows("effect_sql::pool", tracing::Level::ERROR));

    sink.set_directives_atomic("info,effect_sql=debug", false, false)?;
    assert_eq!(sink.generation(), 1);
    assert!(sink.allows("effect_sql::pool", tracing::Level::DEBUG));
    assert!(!sink.allows("other::mod", tracing::Level::DEBUG));
    assert!(sink.allows("other::mod", tracing::Level::INFO));

    // Invalid syntax and rule-capacity overflow must leave rules and generation untouched.
    assert_eq!(
        sink.set_directives_atomic("info,,debug", false, false),
        Err(TargetFilterError::EmptyDirective)
    );
    assert_eq!(
        sink.set_directives_atomic("bad target=info", false, false),
        Err(TargetFilterError::InvalidTarget)
    );
    assert_eq!(
        sink.set_directives_atomic("effect_sql=bogus", false, false),
        Err(TargetFilterError::InvalidLevel)
    );
    assert_eq!(
        sink.set_directives_atomic("a=info,b=debug", false, false),
        Err(TargetFilterError::CapacityExceeded)
    );
    assert_eq!(sink.generation(), 1);
    assert!(sink.allows("effect_sql::pool", tracing::Level::DEBUG));
    assert!(sink.allows("other::mod", tracing::Level::INFO));

    // Valid tightening reload increments generation and lowers fast-path level.
    sink.set_directives_atomic("warn", false, false)?;
    assert_eq!(sink.generation(), 2);
    assert!(!sink.allows("effect_sql::pool", tracing::Level::INFO));
    assert!(sink.allows("effect_sql::pool", tracing::Level::WARN));

    drop(sink);
    sealed.close();
    Ok(())
}

#[test]
/// Verify injected `effect::Console` mirroring (`with_console` / `set_console`), bounded console
/// capture truncation, and zero-alloc `read_recent_logs_into` / `read_recent_spans_into`.
fn filter_log_sink_injected_console_and_borrowed_reads() -> Result<(), Box<dyn std::error::Error>> {
    struct CaptureConsole {
        lines: Mutex<Vec<(ConsoleChannel, String)>>,
    }

    impl Console for CaptureConsole {
        fn write(&self, channel: ConsoleChannel, message: &str) -> Result<(), Defect> {
            self.lines
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .push((channel, message.to_owned()));
            Ok(())
        }
    }

    let console = Arc::new(CaptureConsole {
        lines: Mutex::new(Vec::new()),
    });
    let sink = Arc::new(
        FilterLogSink::new(8, redact_sensitive)
            .with_console(Arc::clone(&console) as Arc<dyn Console>),
    );
    sink.set_directives_atomic("info", true, false)?;

    let oversized = "é".repeat(3000);
    sink.record_structured_event(&SinkEventRecord {
        level: tracing::Level::INFO,
        target: "app::console",
        event: "console.echo",
        message: &oversized,
        ctx: SinkTraceContext::default(),
        fields: &[],
    });

    let captured = console
        .lines
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .clone();
    assert_eq!(captured.len(), 1);
    assert_eq!(captured.first().map(|(c, _)| *c), Some(ConsoleChannel::Error));
    assert!(captured.first().is_some_and(|(_, line)| line.len() <= 4096));

    sink.set_console(None);
    sink.record_span_close(&SinkSpanRecord {
        level: tracing::Level::INFO,
        target: "app::console",
        name: "work",
        kind: "internal",
        trace_id: "0123456789abcdef0123456789abcdef",
        span_id: "0123456789abcdef",
        parent_span_id: "",
        dur_ms: 1.5,
        status: "ok",
        fields: &[],
    });
    assert_eq!(
        console
            .lines
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .len(),
        1
    );

    let expected_spans = sink.read_recent_spans();
    let mut small = [0_u8; 8];
    assert_eq!(sink.read_recent_spans_into(&mut small), Err(expected_spans.len()));
    let mut exact = vec![0_u8; expected_spans.len()];
    assert_eq!(sink.read_recent_spans_into(&mut exact), Ok(expected_spans.len()));
    assert_eq!(core::str::from_utf8(&exact)?, expected_spans);

    let expected_logs = sink.read_recent_logs();
    let mut log_buf = vec![0_u8; expected_logs.len()];
    assert_eq!(sink.read_recent_logs_into(&mut log_buf), Ok(expected_logs.len()));
    assert_eq!(core::str::from_utf8(&log_buf)?, expected_logs);
    Ok(())
}
