extern crate effect as fx;
use effect::memory::{
    Bytes, FramePool, Memory, MemoryError, MemoryPlan, Partition, RegionId, RunFrames,
};
use effect::*;
use effect_tracing::{TracingBackend, TracingStorage};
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
