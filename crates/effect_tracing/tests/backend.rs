extern crate effect as fx;
use effect::memory::{Bytes, MemoryPlan, Partition, RegionId};
use effect::*;
use effect_tracing::{TracingBackend, TracingStorage};
use std::alloc::Layout;
use std::num::NonZeroUsize;
use std::sync::{
    Arc, Mutex,
    atomic::{AtomicU64, Ordering},
};
#[path = "../../effect/tests/support/scope_memory.rs"]
/// Shared prepared scope funding used by the integration-test environment.
pub mod scope_memory;
#[path = "../../effect/tests/support/task_cases.rs"]
/// Shared thread-backed task provider used by integration tests.
pub mod tasks;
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
        let index = self.0.ids.fetch_add(1, Ordering::SeqCst) as usize;
        self.0.references[index].store(1, Ordering::SeqCst);
        tracing::span::Id::from_u64(index as u64 + 1)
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
    fn enter(&self, _: &tracing::span::Id) {}
    /// Observe native span exit and update the test’s scope accounting where configured.
    fn exit(&self, _: &tracing::span::Id) {}
    /// Retain the test span identifier while recording clone ownership where needed.
    fn clone_span(&self, id: &tracing::span::Id) -> tracing::span::Id {
        self.0.references[id.into_u64() as usize - 1].fetch_add(1, Ordering::SeqCst);
        id.clone()
    }
    /// Observe native span retirement and report that the test subscriber can close it.
    fn try_close(&self, id: tracing::span::Id) -> bool {
        let last =
            self.0.references[id.into_u64() as usize - 1].fetch_sub(1, Ordering::SeqCst) == 1;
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
    tasks: tasks::Threads,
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
    type Tasks = tasks::Threads;
    /// Borrow the thread-backed task provider selected by this test environment.
    fn task_spawner(&self) -> &tasks::Threads {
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
    )?;
    drop(storage);
    let _sealed = memory.seal();
    let scopes = scope_memory::ScopeMemory::prepare_parallel(1, 1)?;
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
        tasks: tasks::Threads::default(),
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
    assert!(diagnostics.drain().is_empty());
    let spans = records
        .spans
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner);
    assert_eq!(spans.len(), 2);
    assert_eq!(spans.get(1).map(|(parent, _)| *parent), Some(Some(1)));
    assert!(spans.iter().all(|(_, fields)| !fields.contains("private")));
    let events = records
        .events
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner);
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
