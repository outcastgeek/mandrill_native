//! Runtime and storage wiring for the café stories; these are Effect providers.
//!
//! Tasks and CPU/blocking jobs use independent native threads, supplied by this
//! example application. The core selects no executor. Stores demonstrate logical
//! recording and fencing in one process; they do not survive a process restart.

/// Wire models shared by the two related ticket examples.
pub mod tickets;
/// Finite RPC/socket transport plumbing, independent of the application DSL recipe.
pub mod transport;

use effect::cluster::{
    MemoryClusterMessageStore, PreparedClusterActivationCapacity, PreparedClusterStoreCapacity,
};
use effect::encoding::{BinaryIdentity, BinaryLimits, FramePolicy};
use effect::eventlog::{MemoryEventJournal, MemoryJournalCapacity, MemoryProjectionStore};
use effect::persistence::{
    MemoryKeyValueStore, MemoryPersistedQueueStore, QueueStoreCapacity, StoreCapacity,
};
use effect::rpc::RpcEnvelopePolicy;
use effect::transactional::TransactionDomain;
use effect::workflow::MemoryWorkflowEngine;
use effect::{
    BlockingExecutor, Cancellation, CpuExecutor, Defect, DiagnosticCapacity, DiagnosticOverflow,
    Diagnostics, DuplicateFields, EffectEnvironment, KeyDomain, KeyNamespace, KeySegment,
    ParseLimits, ParsePolicy, RequestScope, ScheduledJob, ScheduledTask, SchemaErrorMode, SpanId,
    StableKey, TaskSpawner, TestClock, TestWallClock, Tracer, UnknownFields, UtcMillis,
};
use std::num::{NonZeroU64, NonZeroUsize};
use std::sync::{
    Arc, Mutex,
    atomic::{AtomicUsize, Ordering},
};
use std::thread::JoinHandle;

/// Physical activation/message bounds for the finite café stories.
/// These stories use activation fences and do not submit cluster messages.
#[must_use]
pub const fn activation_capacity() -> PreparedClusterStoreCapacity {
    PreparedClusterStoreCapacity {
        activation: PreparedClusterActivationCapacity {
            addresses: NonZeroUsize::MIN.saturating_add(15),
            identity_bytes_per_address: effect::memory::Bytes::new(4096),
        },
        records: NonZeroUsize::MIN.saturating_add(15),
        chunks_per_record: NonZeroUsize::MIN,
        observers_per_record: NonZeroUsize::MIN,
        identity_bytes_per_record: effect::memory::Bytes::new(4096),
        identity_bytes_per_observer: effect::memory::Bytes::new(4096),
        payloads: NonZeroUsize::MIN,
        bytes_per_payload: effect::memory::Bytes::new(4096),
        snapshots: NonZeroUsize::MIN,
        records_per_page: NonZeroUsize::MIN,
    }
}
/// Retain explicit parsing bounds, including enough text width for the example stable identities.
#[must_use]
pub const fn limits() -> ParseLimits {
    ParseLimits {
        bytes: std::num::NonZeroUsize::MIN.saturating_add(4095),
        depth: std::num::NonZeroUsize::MIN.saturating_add(15),
        nodes: std::num::NonZeroUsize::MIN.saturating_add(127),
        collection: std::num::NonZeroUsize::MIN.saturating_add(127),
        issues: std::num::NonZeroUsize::MIN.saturating_add(7),
    }
}
/// Binary bounds match the example's small typed event and queue records.
#[must_use]
pub const fn binary_limits() -> BinaryLimits {
    BinaryLimits {
        bytes: std::num::NonZeroUsize::MIN.saturating_add(4095),
        depth: std::num::NonZeroUsize::MIN.saturating_add(15),
        nodes: std::num::NonZeroUsize::MIN.saturating_add(127),
        collection: std::num::NonZeroUsize::MIN.saturating_add(15),
        steps: std::num::NonZeroUsize::MIN.saturating_add(511),
    }
}
/// Explicit RPC framing policy used by unary, streaming and entity registration.
#[must_use]
pub const fn rpc_policy() -> RpcEnvelopePolicy {
    RpcEnvelopePolicy {
        frame: FramePolicy {
            maximum_payload: std::num::NonZeroUsize::MIN.saturating_add(4095),
        },
        json: limits(),
    }
}
/// Pure example codec policy retains rejection/first-error semantics.
#[must_use]
pub const fn parse_policy() -> ParsePolicy {
    ParsePolicy {
        limits: limits(),
        errors: SchemaErrorMode::First,
        unknown_fields: UnknownFields::Reject,
        duplicate_fields: DuplicateFields::Reject,
    }
}
/// Application storage namespace for café draft, order, and receipt identities.
pub struct CafeKeys;
impl KeyDomain for CafeKeys {
    /// Explicit stable namespace tag, shared by the example encoded identities.
    const TAG: &'static str = "neighborhood-cafe";
}
/// Names and segments are explicit application vocabulary for the example's stored identities.
///
/// # Errors
/// Returns a [`Defect`] if the namespace or stable key cannot be constructed.
pub fn key(name: &str) -> Result<StableKey<CafeKeys>, Defect> {
    let namespace = KeyNamespace::<CafeKeys>::new("neighborhood-cafe")
        .map_err(|error| Defect::new(format!("example namespace: {error:?}")))?;
    StableKey::new(&namespace, [KeySegment::Text(name.into())])
        .map_err(|error| Defect::new(format!("example stable key: {error:?}")))
}
/// Binary wire identities remain explicit and independent of Rust type names.
///
/// # Errors
/// Returns a [`Defect`] if the binary identity cannot be constructed.
pub fn binary(name: &str) -> Result<BinaryIdentity, Defect> {
    BinaryIdentity::new(name, NonZeroU64::MIN)
        .map_err(|error| Defect::new(format!("example binary identity: {error:?}")))
}
/// Café environment: application services beside Effect provider capabilities.
#[derive(EffectEnvironment)]
#[effect_environment(
    task_spawner(provider = Providers, get = base),
    cpu_executor(provider = CoffeeCpu, get = cpu),
    blocking_executor(provider = CoffeeBlocking, get = blocking),
    clock(provider = TestClock, get = &self.base.clock),
    wall_clock(provider = TestWallClock, get = wall),
    tracer = tracer,
    cancellation = cancellation,
    request_scope = requests,
    transaction_domain = Arc::clone(&self.transactions),
    cluster_activation_store(provider = MemoryClusterMessageStore, get = Arc::clone(&self.activation)),
    event_journal(provider = MemoryEventJournal, get = Arc::clone(&self.journal)),
    atomic_projection_store(
        state = Sales,
        provider = MemoryProjectionStore<Sales>,
        get = Arc::clone(&self.projection),
    ),
    persisted_queue_store(provider = MemoryPersistedQueueStore, get = Arc::clone(&self.queues)),
    workflow_engine(provider = MemoryWorkflowEngine, get = Arc::clone(&self.workflow)),
    key_value_store(provider = MemoryKeyValueStore, get = Arc::clone(&self.records)),
    websocket_transport(
        provider = Services,
        get = services,
        requires(Services: effect::websocket::WebSocketTransport),
    ),
)]
pub struct Cafe<Services: Send + Sync + 'static = (), Sales: Send + Sync + 'static = ()> {
    /// Application-defined café services, named in each customer or staff story.
    pub services: Arc<Services>,
    /// Independent workers explicitly selected by the café application.
    pub base: Arc<Providers>,
    /// CPU and blocking jobs intentionally use distinct concrete provider types.
    cpu: CoffeeCpu,
    /// Blocking work is independently selected through its own R capability.
    blocking: CoffeeBlocking,
    /// Example tracer with observable starts/outcomes.
    pub tracer: Tracer,
    /// Explicit wall-clock authority for activation and stored occurrence times.
    pub wall: TestWallClock,
    /// Cancellation authority shared by tasks and atomic stock reservations.
    pub cancellation: Cancellation,
    /// Process-local resolver identity shared by this café's finite request session.
    pub requests: RequestScope,
    /// Journal authority shared by stock reservations in the café.
    pub transactions: Arc<TransactionDomain>,
    /// Existing in-memory activation authority.
    pub activation: Arc<MemoryClusterMessageStore>,
    /// Existing journal used by handled events and projection decoding.
    pub journal: Arc<MemoryEventJournal>,
    /// Atomic projection state/checkpoint store.
    pub projection: Arc<MemoryProjectionStore<Sales>>,
    /// Existing queue store retaining worker fences and acknowledgement state.
    pub queues: Arc<MemoryPersistedQueueStore>,
    /// Existing workflow engine retaining durable deferred results.
    pub workflow: Arc<MemoryWorkflowEngine>,
    /// Bounded logical record store used by saved coffee drafts.
    pub records: Arc<MemoryKeyValueStore>,
}
/// Application-selected worker provider for these finite demonstrations.
pub struct Providers {
    /// Explicit maximum concurrently accepted workers.
    maximum: NonZeroUsize,
    /// Owned workers, joined after the domain scope closes.
    workers: Mutex<Vec<JoinHandle<Result<(), Defect>>>>,
    /// Deterministic monotonic clock; examples using timers advance it explicitly.
    clock: TestClock,
}
impl Providers {
    /// Accept an independent worker, or reject it before transferring the task.
    fn submit(
        &self,
        work: impl FnOnce() -> Result<(), Defect> + Send + 'static,
    ) -> Result<(), Defect> {
        let mut workers = self
            .workers
            .lock()
            .map_err(|error| Defect::new(error.to_string()))?;
        let active = workers
            .iter()
            .filter(|worker| !worker.is_finished())
            .count();
        if active >= self.maximum.get() {
            return Err(Defect::new("example worker capacity"));
        }
        workers.push(
            std::thread::Builder::new()
                .spawn(work)
                .map_err(Defect::from_io)?,
        );
        drop(workers);
        Ok(())
    }
    /// Join every worker after effects have settled their scopes.
    ///
    /// # Errors
    /// Returns the first worker lock, join, or execution [`Defect`].
    pub fn finish(&self) -> Result<(), Defect> {
        let workers = std::mem::take(
            &mut *self
                .workers
                .lock()
                .map_err(|error| Defect::new(error.to_string()))?,
        );
        let mut failure = None;
        for worker in workers {
            if let Err(error) = worker
                .join()
                .map_err(Defect::from_panic)
                .and_then(|result| result)
            {
                failure.get_or_insert(error);
            }
        }
        failure.map_or(Ok(()), Err)
    }
}
impl TaskSpawner for Providers {
    /// Drive accepted tasks with the example's executor on an independent thread.
    fn spawn(&self, task: ScheduledTask) -> Result<(), Defect> {
        self.submit(move || {
            futures_executor::block_on(task);
            Ok(())
        })
    }
}
/// Concrete CPU provider, distinct from the task spawner and blocking provider.
pub struct CoffeeCpu {
    /// Shared worker ownership/admission, without installing a core executor.
    workers: Arc<Providers>,
}
impl CpuExecutor for CoffeeCpu {
    /// Run the CPU job on an application-owned worker.
    fn submit(&self, job: ScheduledJob) -> Result<(), Defect> {
        self.workers.submit(move || job.run())
    }
}
/// Concrete blocking provider selected separately from CPU execution through R.
pub struct CoffeeBlocking {
    /// Application worker ownership shared only for admission and final joining.
    workers: Arc<Providers>,
}
impl BlockingExecutor for CoffeeBlocking {
    /// Run the blocking job on an application-owned worker.
    fn submit(&self, job: ScheduledJob) -> Result<(), Defect> {
        self.workers.submit(move || job.run())
    }
}
impl<Services: Send + Sync + 'static, Sales: Send + Sync + 'static> Cafe<Services, Sales> {
    /// Open this local café with caller-prepared activation storage and explicit worker admission.
    ///
    /// # Errors
    /// Returns [`effect::memory::MemoryError`] if cancellation authority cannot be initialized.
    pub fn open(
        services: Services,
        capacity: NonZeroUsize,
        workers: NonZeroUsize,
        activation: Arc<MemoryClusterMessageStore>,
    ) -> Result<Arc<Self>, effect::memory::MemoryError> {
        let ids = Arc::new(AtomicUsize::new(0));
        let tracer = Tracer::new(
            Diagnostics::new(
                DiagnosticCapacity::Bounded(capacity),
                DiagnosticOverflow::DiscardNewest,
            ),
            |annotations| Ok(annotations.clone()),
            move |start| {
                use std::io::Write;
                writeln!(
                    std::io::stdout().lock(),
                    "[trace] {} parent={:?}",
                    start.name,
                    start.parent
                )
                .map_err(Defect::from_io)?;
                Ok(Some(SpanId::new(format!(
                    "cafe-span-{}",
                    ids.fetch_add(1, Ordering::SeqCst)
                ))))
            },
            |finish| {
                use std::io::Write;
                writeln!(
                    std::io::stdout().lock(),
                    "[trace] finished {:?}",
                    finish.outcome
                )
                .map_err(Defect::from_io)?;
                Ok(())
            },
        );
        let providers = Arc::new(Providers {
            maximum: workers,
            workers: Mutex::new(Vec::new()),
            clock: TestClock::new(std::time::Duration::ZERO),
        });
        Ok(Arc::new(Self {
            services: Arc::new(services),
            cpu: CoffeeCpu {
                workers: providers.clone(),
            },
            blocking: CoffeeBlocking {
                workers: providers.clone(),
            },
            base: providers,
            tracer,
            wall: TestWallClock::new(UtcMillis::new(0)),
            cancellation: Cancellation::try_new()?,
            requests: RequestScope::new(),
            transactions: Arc::new(TransactionDomain::new(capacity)),
            activation,
            journal: Arc::new(MemoryEventJournal::new(MemoryJournalCapacity {
                streams: capacity,
                entries_per_stream: capacity,
                tombstones_per_stream: capacity,
            })),
            projection: Arc::new(MemoryProjectionStore::new(capacity)),
            queues: Arc::new(MemoryPersistedQueueStore::new(QueueStoreCapacity::Bounded(
                capacity,
            ))),
            workflow: Arc::new(MemoryWorkflowEngine::new()),
            records: Arc::new(MemoryKeyValueStore::new(StoreCapacity::Bounded(capacity))),
        }))
    }
}
