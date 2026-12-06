//! One representative composable-macro scenario shared by independent and mixed providers.

use fx::cluster::*;
use fx::encoding::{BinaryIdentity, BinaryLimits, FrameParts, FramePolicy};
use fx::eventlog::*;
use fx::persistence::*;
use fx::reactivity::*;
use fx::rpc::*;
use fx::transactional::*;
use fx::workflow::*;
use fx::*;
use std::cell::Cell;
use std::collections::{BTreeMap, VecDeque};
use std::num::{NonZeroU32, NonZeroU64, NonZeroUsize};
use std::sync::{
    Arc, Mutex,
    atomic::{AtomicUsize, Ordering},
};
use std::time::Duration;

/// Fixture bounds are explicit inputs, independent of production defaults.
fn nz(value: usize) -> NonZeroUsize {
    assert!(value > 0, "positive composition fixture bound");
    NonZeroUsize::MIN.saturating_add(value - 1)
}
/// Retain explicit parsing bounds, including enough text width for the fixture stable identities.
fn limits() -> ParseLimits {
    ParseLimits {
        bytes: nz(4096),
        depth: nz(16),
        nodes: nz(128),
        collection: nz(128),
        issues: nz(8),
    }
}
/// Binary bounds match the fixture's small typed event and queue records.
fn binary_limits() -> BinaryLimits {
    BinaryLimits {
        bytes: nz(4096),
        depth: nz(16),
        nodes: nz(128),
        collection: nz(16),
        steps: nz(512),
    }
}
/// Explicit RPC framing policy used by unary, streaming and entity registration.
fn rpc_policy() -> RpcEnvelopePolicy {
    RpcEnvelopePolicy {
        frame: FramePolicy {
            maximum_payload: nz(4096),
        },
        json: limits(),
    }
}
/// Pure fixture codec policy retains rejection/first-error semantics.
fn parse_policy() -> ParsePolicy {
    ParsePolicy {
        limits: limits(),
        errors: SchemaErrorMode::First,
        unknown_fields: UnknownFields::Reject,
        duplicate_fields: DuplicateFields::Reject,
    }
}
/// Only successful primary outcomes satisfy these representative execution assertions.
#[track_caller]
fn success<A, E: std::fmt::Debug>(exit: Exit<A, E>) -> Result<A, String> {
    let position = std::panic::Location::caller();
    match exit {
        Exit::Success(value) => Ok(value),
        Exit::Fail(error) => Err(format!("composition fixture failed at {position}: {error:?}")),
        Exit::Die(error) => Err(format!("composition fixture defect at {position}: {error:?}")),
        Exit::Interrupted => Err(format!("composition fixture interrupted at {position}")),
        Exit::FinalizationFailed(error) => Err(format!("composition fixture cleanup failed at {position}: {error:?}")),
    }
}
/// Stable fixture key domain; keys never derive from Rust source positions.
struct Domain;
impl KeyDomain for Domain {
    /// Explicit stable namespace tag, shared by the fixture encoded identities.
    const TAG: &'static str = "macro-composition";
}
/// Names and segments are explicit application vocabulary for the fixture's stored identities.
fn key(name: &str) -> Result<StableKey<Domain>, String> {
    let namespace = KeyNamespace::<Domain>::new("macro-composition")
        .map_err(|error| format!("fixture namespace: {error:?}"))?;
    StableKey::new(&namespace, [KeySegment::Text(name.into())])
        .map_err(|error| format!("fixture stable key: {error:?}"))
}
/// Binary wire identities remain explicit and independent of Rust type names.
fn binary(name: &str) -> Result<BinaryIdentity, String> {
    BinaryIdentity::new(name, NonZeroU64::MIN)
        .map_err(|error| format!("fixture binary identity: {error:?}"))
}
/// Metadata retained from each span creation for parentage/annotation assertions.
#[derive(Clone)]
struct Start {
    /// Name chosen in the traced domain expression.
    name: Arc<str>,
    /// Actual parent identity captured by the existing tracer boundary.
    parent: Option<SpanId>,
    /// Inherited annotations visible before the span starts.
    annotations: Annotations,
}
/// Domain capabilities coexist with whichever async/CPU/blocking providers the consumer supplies.
struct Environment<R> {
    /// Regional slots used for reusable DSL recipes.
    recipes: fx::memory::FramePool<'static>,
    /// Prepared work, cleanup, and cancellation frames for ordinary execution.
    frames: fx::memory::RunFrames,
    /// Selected scope execution storage for stream consumption.
    stream_execution: PreparedScopedExecution<()>,
    /// Prepared result slots used by stream collection.
    stream_output: PreparedChunkPool<i64>,
    /// Frames for suspended stream bodies and their child cleanup.
    stream_bodies: StreamBodyMemory<i64, ()>,
    /// Existing consumer providers, borrowed through capability delegation.
    base: Arc<R>,
    /// Fixture tracer with observable starts/outcomes.
    tracer: Tracer,
    /// Explicit wall-clock authority for activation and stored occurrence times.
    wall: TestWallClock,
    /// Explicit interruption capability used by the transactional loop fixture.
    cancellation: Cancellation,
    /// One transaction journal domain for all attempt reconstruction.
    transactions: Arc<TransactionDomain>,
    /// Existing in-memory activation authority.
    activation: Arc<MemoryClusterMessageStore>,
    /// Existing journal used by handled events and projection decoding.
    journal: Arc<MemoryEventJournal>,
    /// Atomic projection state/checkpoint store.
    projection: Arc<MemoryProjectionStore<i64>>,
    /// Existing queue store retaining worker fences and acknowledgement state.
    queues: Arc<MemoryPersistedQueueStore>,
    /// Existing workflow engine retaining durable deferred results.
    workflow: Arc<MemoryWorkflowEngine>,
}
impl<R: HasTaskSpawner> HasTaskSpawner for Environment<R> {
    /// Reuse the consumer's independent task provider.
    type Tasks = R::Tasks;
    /// Delegate without installing another runtime.
    fn task_spawner(&self) -> &Self::Tasks {
        self.base.task_spawner()
    }
}
impl<R: HasCpuExecutor> HasCpuExecutor for Environment<R> {
    /// Reuse the consumer's CPU provider in the same environment.
    type Executor = R::Executor;
    /// Delegate the existing selected executor.
    fn cpu_executor(&self) -> &Self::Executor {
        self.base.cpu_executor()
    }
}
impl<R: HasBlockingExecutor> HasBlockingExecutor for Environment<R> {
    /// Reuse the consumer's blocking provider.
    type Executor = R::Executor;
    /// Delegate to the selected blocking capability.
    fn blocking_executor(&self) -> &Self::Executor {
        self.base.blocking_executor()
    }
}
impl<R: HasClock> HasClock for Environment<R> {
    /// Monotonic timing stays with the consumer's clock provider.
    type Clock = R::Clock;
    /// Delegate the existing timing capability.
    fn clock(&self) -> &Self::Clock {
        self.base.clock()
    }
}
impl<R> HasWallClock for Environment<R> {
    /// Explicit test wall clock supports reproducible lease checks.
    type Clock = TestWallClock;
    /// Borrow the same authority for all activation operations.
    fn wall_clock(&self) -> &Self::Clock {
        &self.wall
    }
}
impl<R> HasTracer for Environment<R> {
    /// Return the fixture tracer used by every nested domain body.
    fn tracer(&self) -> &Tracer {
        &self.tracer
    }
}
impl<R> HasCancellation for Environment<R> {
    /// Borrow the explicit fixture cancellation authority.
    fn cancellation(&self) -> &Cancellation {
        &self.cancellation
    }
}
impl<R> HasTransactionDomain for Environment<R> {
    /// Share the same journal domain across macro-created transaction attempts.
    fn transaction_domain(&self) -> Arc<TransactionDomain> {
        Arc::clone(&self.transactions)
    }
}
impl<R> HasClusterActivationStore for Environment<R> {
    /// Keep provider failures in the existing concrete activation error channel.
    type Store = MemoryClusterMessageStore;
    /// Share only the existing store handle.
    fn cluster_activation_store(&self) -> Arc<Self::Store> {
        Arc::clone(&self.activation)
    }
}
impl<R> HasEventJournal for Environment<R> {
    /// Use the existing bounded in-memory event journal.
    type Journal = MemoryEventJournal;
    /// Retain one authoritative journal instance.
    fn event_journal(&self) -> Arc<Self::Journal> {
        Arc::clone(&self.journal)
    }
}
impl<R> HasAtomicProjectionStore<i64> for Environment<R> {
    /// Keep state and cursor atomic under the existing store contract.
    type Store = MemoryProjectionStore<i64>;
    /// Retain the shared projection authority.
    fn atomic_projection_store(&self) -> Arc<Self::Store> {
        Arc::clone(&self.projection)
    }
}
impl<R> HasPersistedQueueStore for Environment<R> {
    /// Existing queue provider keeps its original typed settlement errors.
    type Store = MemoryPersistedQueueStore;
    /// Return the configured bounded queue store.
    fn persisted_queue_store(&self) -> Arc<Self::Store> {
        Arc::clone(&self.queues)
    }
}
impl<R> HasWorkflowEngine for Environment<R> {
    /// The workflow engine remains the existing logical recording/replay authority.
    type Engine = MemoryWorkflowEngine;
    /// Return the shared engine selected through this environment.
    fn workflow_engine(&self) -> Arc<Self::Engine> {
        Arc::clone(&self.workflow)
    }
}
/// Storage belongs to the actual fixture environments and is allocated before sealing.
fn composition_storage(backing: &'static fx::memory::RegionAllocator<'static>) -> Result<(fx::memory::PreparedMemory<'static>, fx::memory::FramePool<'static>, fx::memory::RunFrames), String> {
    use fx::memory::{Bytes, MemoryError, MemoryPlan, Partition, RegionId, RunFrames};
    let region = RegionId::named("macro-composition-recipes");
    let capacity = Bytes::new(16 * 1024 * 1024);
    (|| -> Result<_, MemoryError> {
        let memory = MemoryPlan::new(capacity, &[Partition { id: region, capacity }])?.metadata(region)?.alignment(64)?.prepare_in(backing)?;
        let layout = std::alloc::Layout::from_size_align(8192, 64).map_err(|_| MemoryError::InvalidLayout)?;
        let recipes = memory.frames(region, 64, layout)?;
        let frames = RunFrames::new(memory.frames(region, 256, layout)?, memory.frames(region, 64, layout)?)?
            .with_cancellation(&memory, region, 24, 16)?
            .with_child_cancellation_groups(&memory, region, 16, 16, nz(4), nz(4))?;
        Ok((memory, recipes, frames))
    })().map_err(|error| format!("composition storage: {error:?}"))
}

/// Prepares fixture scope pools with cleanup capacity for mapped middleware acquisition tails.
fn composition_scopes<E: Send + 'static>(
    memory: &fx::memory::PreparedMemory<'static>,
) -> Result<PreparedScopePool<E>, fx::memory::MemoryError> {
    let region = fx::memory::RegionId::named("macro-composition-recipes");
    let layout = std::alloc::Layout::from_size_align(8192, 64)
        .map_err(|_| fx::memory::MemoryError::InvalidLayout)?;
    // Mapped middleware scopes retain the full acquisition cleanup tail.
    let cleanup = PreparedCleanupConfig::new(
        PreparedCleanupPool::<E>::prepare(memory, region, 16, 16)?,
        memory.frames(region, 16, PreparedCleanupPool::<E>::frame_layout())?,
    );
    effect_scope! {
        prepare_pool; memory: memory, metadata: region, scopes: 2,
        limits: PreparedScopeLimits { finalizers: 4, segments: 4 },
        callbacks: memory.frames(region, 8, layout)?, cleanup: cleanup,
    }
}

/// Combines the fixture scope pool with the selected run frames.
fn composition_execution<E: Send + 'static>(
    memory: &fx::memory::PreparedMemory<'static>,
    frames: &fx::memory::RunFrames,
) -> Result<PreparedScopedExecution<E>, fx::memory::MemoryError> {
    let scopes = composition_scopes(memory)?;
    effect_scope! { prepare_execution; scopes: &scopes, frames: frames, }
}

/// The streaming projection keeps exactly the selected base provider owner.
struct Projected<R> {
    /// Retained provider environment forwarded through the stream projection.
    base: Arc<R>,
    /// Regional recipe pool used by the projected callbacks.
    recipes: fx::memory::FramePool<'static>,
}

/// A value that is neither Clone nor Sync verifies moves through async/CPU/blocking binds.
struct Owned(
    /// Owned interior-mutable payload verifies sendable movement without sharing or cloning.
    Cell<i64>,
);
/// A mapped error payload moves once through primary and cleanup channels.
struct Failure {
    /// Original provider code retained by explicit mapping.
    code: u8,
}
/// Extracted ordinary Effect helper participates in nested domain bodies under the same R.
fn owned<R: Send + Sync + 'static>() -> Effect<Owned, (), R> {
    effect_future! { once; body: |_| async { Owned(Cell::new(4)) }, }
}
/// Extracted tracked helper retains the caller's evaluation context instead of reading directly.
fn tracked<R: Send + Sync + 'static>(storage: &EffectConstruction<R, AtomRefError>, source: AtomRef<i64>) -> AtomProgram<i64, AtomRefError, R> {
    atom! { map; storage: storage, program: AtomProgram::read(storage, source), map: |value: PubSubValue<i64>| *value, }
}
/// Existing stream-session fixture shape, with no runtime or transport engine added.
struct Session {
    /// Preencoded request frames consumed in protocol order.
    input: Arc<Mutex<VecDeque<Vec<u8>>>>,
    /// Responses retained for the existing server's framing assertions.
    output: Arc<Mutex<Vec<FrameParts>>>,
    /// Session closes must precede middleware resource release.
    closed: Arc<AtomicUsize>,
}
impl RpcStreamSession for Session {
    /// Concrete fixture backend error; no application error erasure.
    type Error = ();
    /// Consume one queued frame through the existing Effect transport contract.
    fn receive_frame(&self) -> Effect<Option<Vec<u8>>, Self::Error> {
        {
            let input = Arc::clone(&self.input);
            effect! {
            bind;
            program: effect_sync! { once; body: move || {
                           input
                               .lock()
                               .map(|mut input| input.pop_front())
                               .map_err(|_| Defect::new("session input lock poisoned"))
                       }, },
            body: |result| match result {
                           Ok(frame) => effect_sync! { once; body: move || frame, },
                           Err(defect) => effect_die! { defect: defect, },
                       },
            }
        }
    }
    /// Retain one transferred response frame without cloning its payload.
    fn send(&self, frame: FrameParts) -> Effect<(), Self::Error> {
        let output = Arc::clone(&self.output);
        effect! {
        bind;
        program: effect_sync! { once; body: move || {
                   output
                       .lock()
                       .map(|mut output| output.push(frame))
                       .map_err(|_| Defect::new("session output lock poisoned"))
               }, },
        body: |result| match result {
                   Ok(()) => effect_sync! { body: || (), },
                   Err(defect) => effect_die! { defect: defect, },
               },
        }
    }
    /// Record close during the existing protected server cleanup.
    fn close(&self) -> Effect<(), Self::Error> {
        let closed = Arc::clone(&self.closed);
        effect_sync! { once; body: move || {
            closed.fetch_add(1, Ordering::SeqCst);
        }, }
    }
}
/// Record used by the schema macro to construct and decode an existing native Rust type.
struct FixtureRecord {
    /// Typed decoded fixture value.
    value: i64,
}
/// Typed reusable unary callback alternative to inline lowering.
fn unary<R: Send + Sync + 'static>(request: i64) -> Effect<i64, i64, R> {
    effect_sync! { once; body: move || request + 1, }
}

/// Exercise the same composition and lifecycle contracts under either consumer's providers.
/// Bounds are supplied exclusively by R; no scenario code creates a task/CPU runtime.
pub async fn exercise<R>(base: Arc<R>, backing: &'static fx::memory::RegionAllocator<'static>) -> Result<(), String>
where
    R: HasTaskSpawner + HasCpuExecutor + HasBlockingExecutor + HasClock + Send + Sync + 'static,
{
    let starts = Arc::new(Mutex::new(Vec::<Start>::new()));
    let finishes = Arc::new(Mutex::new(Vec::<SpanOutcome>::new()));
    let start_log = Arc::clone(&starts);
    let finish_log = Arc::clone(&finishes);
    let tracer = Tracer::new(
        Diagnostics::new(
            DiagnosticCapacity::Bounded(nz(16)),
            DiagnosticOverflow::DiscardNewest,
        ),
        |annotations| Ok(annotations.clone()),
        move |start| {
            let mut log = start_log
                .lock()
                .map_err(|_| Defect::new("span starts lock poisoned"))?;
            let id = SpanId::new(format!("fixture-span-{}", log.len()));
            log.push(Start {
                name: Arc::clone(&start.name),
                parent: start.parent.clone(),
                annotations: start.annotations.as_ref().clone(),
            });
            Ok(Some(id))
        },
        move |finish| {
            finish_log
                .lock()
                .map_err(|_| Defect::new("span finishes lock poisoned"))?
                .push(finish.outcome);
            Ok(())
        },
    );
    let (memory, recipes, frames) = composition_storage(backing)?;
    let (stream_execution, stream_output, stream_bodies, service_scopes) = (|| -> Result<_, fx::memory::MemoryError> {
        let region = fx::memory::RegionId::named("macro-composition-recipes");
        let layout = std::alloc::Layout::from_size_align(8192, 64).map_err(|_| fx::memory::MemoryError::InvalidLayout)?;
        let cleanup = PreparedCleanupConfig::new(PreparedCleanupPool::<()>::prepare(&memory, region, 48, 16)?, memory.frames(region, 48, PreparedCleanupPool::<()>::frame_layout())?);
        let body_cleanup = cleanup.try_clone()?;
        let scopes = effect_scope! { prepare_pool; memory: &memory, metadata: region, scopes: 1,
            limits: PreparedScopeLimits { finalizers: 4, segments: 8 }, callbacks: memory.frames(region, 16, layout)?, cleanup: cleanup, }?;
        let execution = effect_scope! { prepare_execution; scopes: &scopes, frames: &frames, }?;
        let output = PreparedChunkPool::prepare(&memory, region, NonZeroUsize::MIN, nz(4))?;
        let body_panics = PreparedPanicPool::prepare(&memory, region, PreparedPanicConfig {
            slots: 32, bytes_per_message: fx::memory::Bytes::new(256), overflow: PanicMessageOverflow::Utf8Prefix,
        })?;
        let children = effect_scope! { prepare_pool; memory: &memory, metadata: region, scopes: 3,
            limits: PreparedScopeLimits { finalizers: 4, segments: 8 }, callbacks: memory.frames(region, 16, layout)?, cleanup: body_cleanup.try_clone()?, }?;
        let body_layout = std::alloc::Layout::from_size_align(32768, 64).map_err(|_| fx::memory::MemoryError::InvalidLayout)?;
        let bodies = StreamBodyMemory::prepare(&memory, region, nz(3), body_layout, &body_cleanup, &children, &body_panics)?;
        Ok((execution, output, bodies, scopes))
    })().map_err(|error| format!("stream controls: {error:?}"))?;
    let provider_scopes = (|| -> Result<_, fx::memory::MemoryError> {
        let region = fx::memory::RegionId::named("macro-composition-recipes");
        let layout = std::alloc::Layout::from_size_align(4096,64).map_err(|_| fx::memory::MemoryError::InvalidLayout)?;
        let cleanup = PreparedCleanupConfig::new(PreparedCleanupPool::<i64>::prepare(&memory, region, 8, 2)?, memory.frames(region, 8, PreparedCleanupPool::<i64>::frame_layout())?);
        let panics = PreparedPanicPool::prepare(&memory, region, PreparedPanicConfig {
            slots: 8, bytes_per_message: fx::memory::Bytes::new(256), overflow: PanicMessageOverflow::Utf8Prefix,
        })?;
        effect_scope! { prepare_pool; memory: &memory, metadata: region, scopes: 1,
            limits: PreparedScopeLimits { finalizers: 1, segments: 0 }, callbacks: memory.frames(region, 8, layout)?, cleanup: cleanup, panic_diagnostics: panics, }
    })().map_err(|error| format!("provider scope: {error:?}"))?;
    let cache_execution = composition_execution::<SharedValue<()>>(&memory, &frames)
        .map_err(|error| format!("cache scope: {error:?}"))?;
    let dependency_execution = composition_execution::<SharedValue<DependencyCacheError<()>>>(&memory, &frames)
        .map_err(|error| format!("dependency cache scope: {error:?}"))?;
    let transaction_execution = composition_execution::<TransactionError<()>>(&memory, &frames)
        .map_err(|error| format!("transaction scope: {error:?}"))?;
    let entity_execution = composition_execution::<Failure>(&memory, &frames)
        .map_err(|error| format!("entity scope: {error:?}"))?;
    let partial_execution = composition_execution::<u8>(&memory, &frames)
        .map_err(|error| format!("partial entity scope: {error:?}"))?;
    let authorization_execution = composition_execution::<RpcServiceMiddlewareError<(), ()>>(&memory, &frames)
        .map_err(|error| format!("authorization scope: {error:?}"))?;
    let failing_execution = composition_execution::<RpcServiceMiddlewareError<i64, i64>>(&memory, &frames)
        .map_err(|error| format!("failing middleware scope: {error:?}"))?;
    let provider_execution = effect_scope! { prepare_execution; scopes: &provider_scopes, frames: &frames, }
        .map_err(|error| format!("provider execution: {error:?}"))?;
    /// Typed failure from the scalar streaming RPC operation.
    type StreamError = RpcStreamServerError<i64, ()>;
    /// Combines middleware acquisition and streaming RPC failures.
    type MiddlewareError = RpcServiceMiddlewareError<(), StreamError>;
    let rpc_stream_execution = composition_execution::<StreamError>(&memory, &frames)
        .map_err(|error| format!("RPC stream scope: {error:?}"))?;
    let streaming_middleware_execution = composition_execution::<MiddlewareError>(&memory, &frames)
        .map_err(|error| format!("RPC stream middleware scope: {error:?}"))?;
    /// Typed activity error used by workflow scope coordination.
    type CoordinationError = ActivityRunError<<MemoryWorkflowEngine as WorkflowEngine>::Error, ()>;
    let workflow_scopes = composition_scopes::<CoordinationError>(&memory)
        .map_err(|error| format!("workflow scope: {error:?}"))?;
    let empty_request = memory.buffers(
        fx::memory::RegionId::named("macro-composition-recipes"), 1, fx::memory::Bytes::new(1),
    ).and_then(|pool| pool.try_checkout())
        .map(|lease| fx::memory::BufferView::new(lease.share()))
        .map_err(|error| format!("entity request backing: {error:?}"))?;
    let (registry, source_memory, derived_memory, atom_scopes, atom_recipes, atom_frames) =
        (|| -> Result<_, Box<dyn std::error::Error>> {
            use fx::memory::{RegionId, RunFrames};
            let region = RegionId::named("macro-composition-recipes");
            let layout = std::alloc::Layout::from_size_align(16384, 64)?;
            let recipes = memory.frames(region, 128, layout)?;
            // Refresh retains status publication controls while the tracked read runs.
            let frames = RunFrames::new(memory.frames(region, 384, layout)?, memory.frames(region, 128, layout)?)?
                .with_cancellation(&memory, region, 16, 16)?;
            let read_scopes = composition_scopes::<AtomRefError>(&memory)?;
            let write_execution = composition_execution::<AtomRefError>(&memory, &frames)?;
            let refresh_execution = composition_execution::<AtomError<AtomRefError>>(&memory, &frames)?;
            let hub = PubSubMemoryCapacity { subscriptions: 2, publication_waiters: 2, take_waiters_per_subscription: 2 };
            let publications = PubSubPublicationCapacity { publishers: 2, subscribers: 2, retained_values: 16 };
            let shutdown = PubSubShutdownCapacity { operations: 2, subscribers: 2, retired_values: 16 };
            let capacity = SubscriptionRefMemoryCapacity { instances: 1, hub, publications, shutdown };
            let publication_cleanup = PreparedCleanupConfig::new(
                PreparedCleanupPool::<PubSubError>::prepare(&memory, region, 16, 4)?,
                memory.frames(region, 16, PreparedCleanupPool::<PubSubError>::frame_layout())?,
            );
            let values = SubscriptionRefMemory::<i64>::prepare(
                &memory, region, nz(8), PubSubOverflow::Backpressure, capacity,
                &recipes, &publication_cleanup,
            )?;
            let statuses = SubscriptionRefMemory::<AsyncResult<i64, AtomError<AtomRefError>>>::prepare(
                &memory, region, nz(8), PubSubOverflow::Backpressure,
                SubscriptionRefMemoryCapacity { instances: 1, hub, publications, shutdown },
                &recipes, &publication_cleanup,
            )?;
            let mutation = SemaphoreMemory::prepare(&memory, region, NonZeroUsize::MIN, 2, 1, &recipes)?;
            let commit = SemaphoreMemory::prepare(&memory, region, NonZeroUsize::MIN, 2, 1, &recipes)?;
            let source = AtomRefMemory::new(&values, &mutation, &recipes, backing, &write_execution)?;
            let derived = AtomMemory::<i64, AtomRefError, Environment<R>>::new(
                &statuses, &commit, &recipes, &recipes, backing, 2, &refresh_execution,
            )?;
            let invalidation_cleanup = PreparedCleanupConfig::new(
                PreparedCleanupPool::<InvalidationError>::prepare(&memory, region, 8, 4)?,
                memory.frames(region, 8, PreparedCleanupPool::<InvalidationError>::frame_layout())?,
            );
            let invalidation = InvalidationMemory::prepare(
                &memory, region,
                PubSubOptions { capacity: nz(8), overflow: PubSubOverflow::Backpressure, replay: ReplayPolicy::None },
                InvalidationMemoryCapacity {
                    instances: 1, keys: 4, keys_per_batch: 4, batches: 16,
                    pending_writes: 2, order_waiters: 2, hub, publications, shutdown,
                },
                &recipes, &invalidation_cleanup,
            ).map_err(|error| format!("invalidation controls: {error:?}"))?;
            let graph = AtomRegistryMemory::prepare(
                &memory, region,
                AtomRegistryMemoryCapacity { instances: 1, atoms: 2, members_per_set: 2, sets_per_instance: 24 },
                &recipes,
            )?;
            let invalidations = InvalidationRegistry::new_with_memory(&invalidation)
                .map_err(|error| format!("invalidation registry: {error:?}"))?;
            let registry = AtomRegistry::new_with_memory(invalidations, &graph)
                .map_err(|error| format!("atom registry: {error:?}"))?;
            Ok((registry, source, derived, read_scopes, recipes, frames))
        })().map_err(|error| format!("tracked atom memory: {error:?}"))?;
    let environment = Arc::new(Environment {
        recipes, frames, stream_execution, stream_output, stream_bodies,
        base,
        tracer,
        cancellation: Cancellation::try_new().map_err(|error| error.to_string())?,
        wall: TestWallClock::new(UtcMillis::new(0)),
        transactions: Arc::new(TransactionDomain::new(nz(16))),
        activation: Arc::new(cluster! { memory: &memory,
            region: fx::memory::RegionId::named("macro-composition-recipes"),
            store_capacity: fx::cluster::PreparedClusterStoreCapacity {
            activation: fx::cluster::PreparedClusterActivationCapacity {
                addresses: nz(16), identity_bytes_per_address: fx::memory::Bytes::new(1024),
            },
            records: nz(16), chunks_per_record: NonZeroUsize::MIN, observers_per_record: NonZeroUsize::MIN,
            identity_bytes_per_record: fx::memory::Bytes::new(1024), identity_bytes_per_observer: fx::memory::Bytes::new(256),
            payloads: nz(16).saturating_mul(NonZeroUsize::MIN.saturating_add(7)), bytes_per_payload: fx::memory::Bytes::new(4096),
            snapshots: NonZeroUsize::MIN.saturating_add(3), records_per_page: nz(16),
        } }.map_err(|error| format!("cluster store preparation: {error:?}"))?),
        journal: Arc::new(MemoryEventJournal::new(MemoryJournalCapacity {
            streams: nz(8),
            entries_per_stream: nz(8),
            tombstones_per_stream: nz(8),
        })),
        projection: Arc::new(MemoryProjectionStore::new(nz(8))),
        queues: Arc::new(MemoryPersistedQueueStore::new(QueueStoreCapacity::Bounded(
            nz(8),
        ))),
        workflow: Arc::new(MemoryWorkflowEngine::new()),
    });
    let _sealed = memory.seal();

    let service_storage = effect! { construction; pool: &environment.recipes,
        on_capacity: |error| panic!("service construction refused: {error:?}"), }
        .map_err(|error| format!("service construction: {error:?}"))?;
    let provider_storage = effect! { construction; pool: &environment.recipes, on_capacity: |_| -100_i64, }
        .map_err(|error| format!("provider construction: {error:?}"))?;
    let selected = service! {storage: &service_storage, scopes: &service_scopes, select:|_:&Environment<R>|3i64,run |selected| {
        let offset=*selected;
        let value=owned()?;
        let value=effect_cpu! { once; body: move|_|value, }?;
        let value=effect_blocking! { once; body: move|_|value, }?;
        span! {name:"inner",effect:effect_sync! { once; body: move||value.0.get()+offset, }}?
    }};
    let program: Effect<i64, (), Environment<R>> = span! {
        name:"outer",annotations:BTreeMap::from([(Arc::from("component"),Arc::from("composition"))]),
        effect: selected,
    };
    assert!(
        starts
            .lock()
            .map_err(|_| "starts lock poisoned")?
            .is_empty()
    );
    assert_eq!(success(program.run_with_frames(Arc::clone(&environment), environment.frames.try_clone().map_err(|error| format!("run frames: {error:?}"))?).await)?, 7);
    {
        let log = starts.lock().map_err(|_| "starts lock poisoned")?;
        assert_eq!(log.len(), 2);
        let outer = log.first().ok_or("outer span start")?;
        let inner = log.get(1).ok_or("inner span start")?;
        assert_eq!(&*outer.name, "outer");
        assert!(outer.parent.is_none());
        assert_eq!(
            inner.parent.as_ref().map(SpanId::as_str),
            Some("fixture-span-0")
        );
        assert_eq!(
            inner.annotations.get("component").map(AsRef::as_ref),
            Some("composition")
        );
    }
    assert!(
        finishes
            .lock()
            .map_err(|_| "finishes lock poisoned")?
            .iter()
            .all(|outcome| *outcome == SpanOutcome::Succeeded)
    );
    let restored: Effect<TraceContext, (), Environment<R>> = Effect::trace_context();
    assert!(
        success(restored.run_with_frames(Arc::clone(&environment), environment.frames.try_clone().map_err(|error| format!("run frames: {error:?}"))?).await)?
            .span
            .is_none()
    );
    let mapped: Effect<i64, i64, Environment<R>> = service! {storage: &provider_storage, scopes: &provider_scopes, select:|_:&Environment<R>|5i64,on_error:|error:u8|i64::from(error),run |selected| {
        let ordinary=effect_sync! { body: ||2i64, }?;
        let provider=service! { operation: |receiver:&i64|{ let __dsl_program: Effect < i64 , u8 , Environment < R > > = effect_sync! { once; body: {let value=*receiver;move||value}, }; __dsl_program }, }?;
        assert_eq!(*selected,5);ordinary+provider
    }};
    assert_eq!(success(mapped.run_with_frames(Arc::clone(&environment), environment.frames.try_clone().map_err(|error| format!("run frames: {error:?}"))?).await)?, 7);
    let provider_maps = Arc::new(AtomicUsize::new(0));
    let mappings = Arc::clone(&provider_maps);
    let mapped_failure: Effect<(), i64, Environment<R>> = service! {storage: &provider_storage, scopes: &provider_scopes, select:|_:&Environment<R>|5i64,on_error:move|error:u8|{mappings.fetch_add(1,Ordering::SeqCst);i64::from(error)},run |_selected| {
        service! { operation: |_:&i64|{ let __dsl_program: Effect < () , u8 , Environment < R > > = effect_try_sync! { body: { let __dsl_error = 7; move || Err(__dsl_error) }, on_error: ::core::convert::identity, }; __dsl_program }, }?;
    }};
    assert!(matches!(
        mapped_failure.run_with_frames(Arc::clone(&environment), environment.frames.try_clone().map_err(|error| format!("run frames: {error:?}"))?).await,
        Exit::Fail(7)
    ));
    assert_eq!(provider_maps.load(Ordering::SeqCst), 1);
    let mappings = Arc::clone(&provider_maps);
    let disposals = Arc::new(AtomicUsize::new(0));
    let released = Arc::clone(&disposals);
    let selected_resource: Effect<(), i64, Environment<R>> = service! {storage: &provider_storage, scopes: &provider_scopes, handle:5i64,on_error:move|error:u8|{mappings.fetch_add(1,Ordering::SeqCst);i64::from(error)},run |_selected| {
           let disposals=Arc::clone(&released);
           let _resource=service! { acquire: |value:&i64|{let value=*value;{ let __dsl_program: Effect < i64 , u8 , Environment < R > > = effect_sync! { once; body: move||value, }; __dsl_program }}, release: move|_:i64|{let disposals=Arc::clone(&disposals);effect! {
    bind;
    program: effect_sync! { once; body: move||{disposals.fetch_add(1,Ordering::SeqCst);}, },
    body: |()|effect_try_sync! { body: { let __dsl_error = 9u8; move || Err(__dsl_error) }, on_error: ::core::convert::identity, },
    }}, }?;
           { let __dsl_program: Effect < () , i64 , Environment < R > > = effect_try_sync! { body: { let __dsl_error = 11; move || Err(__dsl_error) }, on_error: ::core::convert::identity, }; __dsl_program }?;
       }};
    assert!(matches!(
        selected_resource.run_with_frames(Arc::clone(&environment), environment.frames.try_clone().map_err(|error| format!("run frames: {error:?}"))?).await,
        Exit::FinalizationFailed(Finalization {
            primary: PrimaryOutcome::Failed(11),
            first: CleanupFailure::ReleaseFailure(9),
            ..
        })
    ));
    assert_eq!(provider_maps.load(Ordering::SeqCst), 2);
    assert_eq!(disposals.load(Ordering::SeqCst), 1);
    let failed_span: Effect<(), (), Environment<R>> = span! {name:"failed-span",effect:effect_try_sync! { body: move || Err(()), on_error: ::core::convert::identity, }};
    assert!(matches!(
        failed_span.run_with_frames(Arc::clone(&environment), environment.frames.try_clone().map_err(|error| format!("run frames: {error:?}"))?).await,
        Exit::Fail(())
    ));
    let defect_span: Effect<(), (), Environment<R>> =
        span! {name:"defect-span",effect:effect_die! { defect: Defect::new("fixture defect"), }};
    assert!(matches!(
        defect_span.run_with_frames(Arc::clone(&environment), environment.frames.try_clone().map_err(|error| format!("run frames: {error:?}"))?).await,
        Exit::Die(_)
    ));
    assert!(
        finishes
            .lock()
            .map_err(|_| "span outcomes lock poisoned")?
            .contains(&SpanOutcome::Failed)
    );
    assert!(
        finishes
            .lock()
            .map_err(|_| "span outcomes lock poisoned")?
            .contains(&SpanOutcome::Defected)
    );
    let projected: Effect<i64, (), Environment<R>> = service! {project:|_:&Environment<R>|9i64,effect:{ let __dsl_program: Effect < i64 , () , i64 > = service! { env: |value|*value, }; __dsl_program }};
    assert_eq!(success(projected.run_with_frames(Arc::clone(&environment), environment.frames.try_clone().map_err(|error| format!("run frames: {error:?}"))?).await)?, 9);

    let released = Arc::new(AtomicUsize::new(0));
    let release_log = Arc::clone(&released);
    let record_storage = effect! { construction; environment: &*environment, select: |env| &env.recipes, on_capacity: |error| panic!("record stream storage refused: {error:?}"), }
        .map_err(|error| format!("stream construction: {error:?}"))?;
    let nested_storage = record_storage.try_clone().map_err(|error| format!("nested construction: {error:?}"))?;
    let record_construction = effect! { retain_construction; storage: &record_storage, };
    let nested_body_memory = environment.stream_bodies.try_clone().map_err(|error| format!("nested body memory: {error:?}"))?;
    let flat_map_memory = environment.stream_bodies.try_clone().map_err(|error| format!("flat-map body memory: {error:?}"))?;
    let records: Stream<i64, (), Environment<R>> = stream! {
        body; storage: &record_storage, memory: &environment.stream_bodies, body: {
        let record_construction = record_construction.clone();
        let nested_storage = nested_storage.try_clone();
        let nested_body_memory = nested_body_memory.try_clone();
        let flat_map_memory = flat_map_memory.try_clone();
        let released=Arc::clone(&release_log);
        let storage = record_construction?;
        let nested_storage = effect_from_result! { once; result: nested_storage.map_err(|_| ()), }?;
        let nested_body_memory = effect_from_result! { once; result: nested_body_memory.map_err(|_| ()), }?;
        let flat_map_memory = effect_from_result! { once; result: flat_map_memory.map_err(|_| ()), }?;
        let resource=effect_resource! { binding; acquire: effect_sync! { body: ||String::from("owned"), }, release: move|_,_|{let released=Arc::clone(&released);effect_resource! { release_sync; body: move||{released.fetch_add(1,Ordering::SeqCst);}, }}, }?;
        yield resource.access(&storage, |value|value.len() as i64)?;
        for value in 0..2 {match value {value if value==0=>{yield effect_sync! { once; body: move||value, }?;},_=>{yield value;}}}
        yield_from!(stream! { iterable: ||[3i64].into_iter(), }.flat_map(&storage, &flat_map_memory, move |value|stream!{body; storage: &nested_storage, memory: &nested_body_memory, body: { yield value+1; },}));
        },
    };
    assert_eq!(released.load(Ordering::SeqCst), 0);
    assert_eq!(
        success(
            records
                .run_collect(&record_storage, &environment.stream_execution, &environment.stream_output, Some(4))
                .run_with_frames(Arc::clone(&environment), environment.frames.try_clone().map_err(|error| format!("run frames: {error:?}"))?)
                .await
        )?.as_slice(),
        &[5, 0, 1, 4]
    );
    assert_eq!(released.load(Ordering::SeqCst), 1);
    assert!(matches!(
        effect_stream_for_each! { stream: records, storage: &record_storage, execution: &environment.stream_execution, body: |_| effect_try_sync! { body: move || Err(()), on_error: ::core::convert::identity, }, }
            .run_with_frames(Arc::clone(&environment), environment.frames.try_clone().map_err(|error| format!("run frames: {error:?}"))?)
            .await,
        Exit::Fail(())
    ));
    assert_eq!(released.load(Ordering::SeqCst), 2);

    let source_id = AtomId::from_stable(key("source")?);
    let source=reactive_source! {registry:registry.try_clone().map_err(|error|format!("registry owner: {error:?}"))?,id:source_id,initial:4i64,memory:&source_memory}.map_err(|error|format!("source: {error:?}"))?;
    let captured = source.try_clone().map_err(|error|format!("source owner: {error:?}"))?;
    let view_id = AtomId::from_stable(key("view")?);
    let atom_storage = effect! { construction; pool: &atom_recipes,
        on_capacity: |error| AtomRefError::Publication(PubSubError::Memory(error)),
    }.map_err(|error| format!("atom construction: {error:?}"))?;
    let atom_construction = effect! { retain_construction; storage: &atom_storage, };
    let derived=reactive_derived! {registry:registry.try_clone().map_err(|error|format!("registry owner: {error:?}"))?,id:view_id,memory:&derived_memory,program:atom! {
        storage: &atom_storage; scopes: &atom_scopes;
        let retained=captured.try_clone();
        let atom_construction = atom_construction.clone();
        let storage = atom_construction?;
        let captured=effect_from_result! {once;result:retained.map_err(|error| AtomRefError::Publication(PubSubError::Memory(error))),}?;
        let value=if true {tracked::<Environment<R>>(&storage, captured)?}else{0};
        { let __dsl_program: Effect < i64 , AtomRefError , Environment < R > > = effect_sync! { once; body: move||value+1, }; __dsl_program }?
    }}.map_err(|error|format!("derived: {error:?}"))?;
    let refresh = derived.refresh().run_with_frames(
        Arc::clone(&environment),
        atom_frames.try_clone().map_err(|error| format!("atom run frames: {error:?}"))?,
    ).await;
    success(refresh).map_err(|error| format!("{error}; atom frame usage: {:?}", atom_frames.usage()))?;
    assert!(
        registry
            .dependencies_of(derived.id())
            .map_err(|error| format!("tracked dependencies: {error:?}"))?
            .contains(source.id())
    );
    let hydration_schema = HydrationSchema::new(
        source.id().clone(),
        RecordVersion::new("composition-v1")
            .map_err(|error| format!("hydration version: {error:?}"))?,
        json_i64(),
        limits(),
    );
    let order = Arc::new(Mutex::new(Vec::new()));
    let set:HydrationSet<Environment<R>>=hydration! {
        bindings:[{order.lock().map_err(|_|"order lock poisoned")?.push("source");source.try_clone().map_err(|error|format!("source owner: {error:?}"))?}=>hydration_schema.clone()],
        registry:{order.lock().map_err(|_|"order lock poisoned")?.push("registry");registry.try_clone().map_err(|error|format!("registry owner: {error:?}"))?},limits:limits(),
    }.map_err(|error|format!("hydration: {error:?}"))?;
    assert_eq!(
        *order.lock().map_err(|_| "order lock poisoned")?,
        vec!["source", "registry"]
    );
    let duplicate: Result<HydrationSet<Environment<R>>, HydrationError> = hydration! {registry:registry.try_clone().map_err(|error|format!("registry owner: {error:?}"))?,limits:limits(),bindings:[source.try_clone().map_err(|error|format!("source owner: {error:?}"))?=>hydration_schema.clone(),source.try_clone().map_err(|error|format!("source owner: {error:?}"))?=>hydration_schema]};
    assert!(matches!(duplicate, Err(HydrationError::DuplicateAtom)));
    let snapshot = success(set.export_all().run_with_frames(Arc::clone(&environment), atom_frames.try_clone().map_err(|error| format!("atom run frames: {error:?}"))?).await)?;
    assert_eq!(snapshot.len(), 1);
    success(
        source
            .set::<Environment<R>>(8)
            .run_with_frames(Arc::clone(&environment), atom_frames.try_clone().map_err(|error| format!("atom run frames: {error:?}"))?)
            .await,
    )?;
    success(
        set.import_all(snapshot, HydrationConflictPolicy::ForceMonotonic)
            .run_with_frames(Arc::clone(&environment), atom_frames.try_clone().map_err(|error| format!("atom run frames: {error:?}"))?)
            .await,
    )?;
    success(
        derived
            .dispose(PubSubShutdown::Discard)
            .run_with_frames(Arc::clone(&environment), atom_frames.try_clone().map_err(|error| format!("atom run frames: {error:?}"))?)
            .await,
    )?;

    let cache_storage = effect! { construction; pool: &environment.recipes,
        on_capacity: |error| panic!("cache scope storage refused: {error:?}"), }
        .map_err(|error| format!("cache construction: {error:?}"))?;
    let cache_program: Effect<i64, SharedValue<()>, Environment<R>> = effect_scope! {
    storage: &cache_storage, execution: &cache_execution,
    body: |scope| {
            effect! {
                let cached=cache! {scope:scope.clone(),config:CacheConfig{equal:Arc::new(|left:&i64,right|left==right),ttl:None,capacity:CacheCapacity::Bounded(nz(2)),cache_failure:Arc::new(|_:&()|false)},options:CacheOptions{ttl:CacheTtl::Fixed(None),admission:CacheAdmission::Bounded{maximum:nz(2),capacity_error:Arc::new(||())}},load_shared: |key: Arc<i64>| { let value = *key; span! { name: "cache-load", effect: effect_cpu! { once; body: move |_| value + 1, }, } }}?;
                let value=cached.get(3)?;match value.with(|value|*value){Ok(value)=>value,Err(error)=>effect_die! { defect: Defect::new(format!("cache borrow: {error:?}")), }?}
            }
        },
    };
    assert_eq!(
        success(cache_program.run_with_frames(Arc::clone(&environment), environment.frames.try_clone().map_err(|error| format!("run frames: {error:?}"))?).await)?,
        4
    );
    let dependency_storage = effect! { construction; pool: &environment.recipes,
        on_capacity: |error| panic!("dependency cache scope storage refused: {error:?}"), }
        .map_err(|error| format!("dependency cache construction: {error:?}"))?;
    let dependency: Effect<(), SharedValue<DependencyCacheError<()>>, Environment<R>> = effect_scope! {
    storage: &dependency_storage, execution: &dependency_execution,
    body: |scope| {
                effect! {
                    let cached=dependency_cache!{scope:scope.clone(),policy:DependencyCachePolicy{retention:nz(2),maximum_active:nz(2),maximum_dependencies:nz(2),key_equal:Arc::new(|left:&i64,right|left==right),dependency_equal:Arc::new(|left:&i64,right|left==right),cache_failure:Arc::new(|_:&()|false),ttl:CacheTtl::Fixed(None)},load_shared: |key: Arc<i64>| effect_sync! { once; body: move || (*key, vec![1]), }}?;
                    let _=cached.get(3)?;cached.invalidate_dependency(1)?;
                }
            },
    };
    success(dependency.run_with_frames(Arc::clone(&environment), environment.frames.try_clone().map_err(|error| format!("run frames: {error:?}"))?).await)?;

    let callback_calls = Arc::new(AtomicUsize::new(0));
    let call_log = Arc::clone(&callback_calls);
    let callback_prefixes = Arc::new(AtomicUsize::new(0));
    let prefix_log = Arc::clone(&callback_prefixes);
    let captured_id =
        OperationId::new("captured-helper").map_err(|error| format!("operation: {error:?}"))?;
    let captured_body = move |request: i64| -> Effect<i64, i64, Environment<R>> {
        let calls = Arc::clone(&call_log);
        let prefix = Arc::clone(&prefix_log);
        effect! {
            let calls = Arc::clone(&calls);
            let _fresh = {
                prefix.fetch_add(1, Ordering::SeqCst);
                String::from("fresh-callback-local")
            };
            effect_cpu! { once; body: move |_| { calls.fetch_add(1, Ordering::SeqCst); request + 1 }, }?
        }
    };
    let captured_handler = rpc_operation! {
        id: captured_id, version: RpcVersion::new(NonZeroU32::MIN), request: json_i64(),
        success: json_i64(), error: json_i64(), limits: limits(), handler: captured_body,
    };
    let first = captured_handler.call(1);
    assert_eq!(callback_calls.load(Ordering::SeqCst), 0);
    assert_eq!(callback_prefixes.load(Ordering::SeqCst), 0);
    assert_eq!(success(first.run_with_frames(Arc::clone(&environment), environment.frames.try_clone().map_err(|error| format!("run frames: {error:?}"))?).await)?, 2);
    assert_eq!(
        success(captured_handler.call(2).run_with_frames(Arc::clone(&environment), environment.frames.try_clone().map_err(|error| format!("run frames: {error:?}"))?).await)?,
        3
    );
    assert_eq!(callback_calls.load(Ordering::SeqCst), 2);
    assert_eq!(callback_prefixes.load(Ordering::SeqCst), 2);
    let lookup_id = OperationId::new("lookup").map_err(|error| format!("operation: {error:?}"))?;
    let lookup_body = |request: i64| -> Effect<i64, i64, Environment<R>> {
        effect_cpu! { once; body: move |_| request + 1, }
    };
    let handler = rpc_operation! {
        id: lookup_id, version: RpcVersion::new(NonZeroU32::MIN), request: json_i64(),
        success: json_i64(), error: json_i64(), limits: limits(), handler: lookup_body,
    };
    assert_eq!(
        success(handler.call(3).run_with_frames(Arc::clone(&environment), environment.frames.try_clone().map_err(|error| format!("run frames: {error:?}"))?).await)?,
        4
    );
    let callback_id =
        OperationId::new("callback").map_err(|error| format!("operation: {error:?}"))?;
    let callback = rpc_operation! {id:callback_id,version:RpcVersion::new(NonZeroU32::MIN),request:json_i64(),success:json_i64(),error:json_i64(),limits:limits(),handler:unary::<Environment<R>>};
    assert_eq!(
        success(callback.call(4).run_with_frames(Arc::clone(&environment), environment.frames.try_clone().map_err(|error| format!("run frames: {error:?}"))?).await)?,
        5
    );
    let stream_id = OperationId::new("stream").map_err(|error| format!("operation: {error:?}"))?;
    let stream_body = |request: i64, context: RpcStreamContext| -> Effect<_, i64, Environment<R>> {
        effect_sync! { once; body: move || {
            assert!(context.metadata.is_empty());
            RpcStreamProducer::new(move || effect_sync! { once; body: move || RpcProduced::Terminal(request + 1), })
        }, }
    };
    let stream_handler = rpc_stream_operation! {
        id: stream_id.clone(), version: RpcVersion::new(NonZeroU32::MIN), request: json_i64(),
        chunk: json_i64(), terminal: json_i64(), error: json_i64(), limits: limits(), handler: stream_body,
    };
    /// Groups unary and streaming protocols over the same fixture environment.
    type ProtocolGroup<R> = RpcProtocolGroup<
        RpcProtocol<i64, Environment<R>>,
        RpcStreamProtocol<i64, (), Environment<R>, Session>,
    >;
    let protocol_storage = effect! { construction; environment: &*environment, select: |env| &env.recipes, on_capacity: RpcStreamServerError::Memory, }
        .map_err(|error| format!("protocol construction: {error:?}"))?;
    let _group: ProtocolGroup<R> =
        rpc_protocol! {storage: &protocol_storage, execution: &rpc_stream_execution,
            policy:rpc_policy(),unary:[handler],streaming:[stream_handler.clone()]}
            .map_err(|error| format!("grouped protocols: {error:?}"))?;
    let middleware_released = Arc::new(AtomicUsize::new(0));
    let acquisition_releases = Arc::clone(&middleware_released);
    let authorization: RpcServiceMiddleware<ResourceValue<i64>, (), Environment<R>> = rpc_middleware! {acquire {
        let releases=Arc::clone(&acquisition_releases);
        effect_resource! { binding; acquire: effect_sync! { body: ||7i64, }, release: move|_,_|{let releases=Arc::clone(&releases);effect_resource! { release_sync; body: move||{releases.fetch_add(1,Ordering::SeqCst);}, }}, }?
    }};
    let authorization_storage = effect! { construction; pool: &environment.recipes,
        on_capacity: |error| panic!("authorization scope storage refused: {error:?}"), }
        .map_err(|error| format!("authorization construction: {error:?}"))?;
    let result = authorization.apply(
        &RpcServiceMiddlewareExecution {
            storage: &authorization_storage,
            execution: &authorization_execution,
            acquisition_storage: &service_storage,
            acquisition_execution: &environment.stream_execution,
        },
        |service, _: &Environment<R>| service,
        |input: i64| {
            effect! {
 bind;
 program: { let __dsl_program: Effect < _ , () , Arc < ResourceValue < i64 > > > = service! { environment: Arc::<ResourceValue<i64>>, env: move |service| {
                service.with(|value| *value + input)
            }, }; __dsl_program },
 body: |result| match result {
                Ok(value) => effect_sync! { once; body: move || value, },
                Err(error) => {
                    effect_die! { defect: Defect::new(format!("live middleware resource: {error:?}")), }
                }
            },
 }
        },
        1,
    );
    assert_eq!(middleware_released.load(Ordering::SeqCst), 0);
    assert_eq!(success(result.run_with_frames(Arc::clone(&environment), environment.frames.try_clone().map_err(|error| format!("run frames: {error:?}"))?).await)?, 8);
    assert_eq!(middleware_released.load(Ordering::SeqCst), 1);
    let failure_releases = Arc::new(AtomicUsize::new(0));
    let failure_log = Arc::clone(&failure_releases);
    let failing: RpcServiceMiddleware<ResourceValue<i64>, i64, Environment<R>> = rpc_middleware! {acquire {
        let log=Arc::clone(&failure_log);
        effect_resource! { binding; acquire: effect_sync! { body: ||1i64, }, release: move|_,_|{let log=Arc::clone(&log);effect_resource! { release_try_sync; body: move||{log.fetch_add(1,Ordering::SeqCst);Err(17)}, }}, }?
    }};
    let failing_storage = effect! { construction; pool: &environment.recipes,
        on_capacity: |error| panic!("failing middleware scope storage refused: {error:?}"), }
        .map_err(|error| format!("failing middleware construction: {error:?}"))?;
    let failed = failing.apply(
        &RpcServiceMiddlewareExecution {
            storage: &failing_storage,
            execution: &failing_execution,
            acquisition_storage: &provider_storage,
            acquisition_execution: &provider_execution,
        },
        |service, _: &Environment<R>| service,
        |_: ()| { let __dsl_program: Effect < () , i64 , Arc < ResourceValue < i64 > > > = effect_try_sync! { body: { let __dsl_error = 23; move || Err(__dsl_error) }, on_error: ::core::convert::identity, }; __dsl_program },
        (),
    );
    assert!(matches!(
        failed.run_with_frames(Arc::clone(&environment), environment.frames.try_clone().map_err(|error| format!("run frames: {error:?}"))?).await,
        Exit::FinalizationFailed(Finalization {
            primary: PrimaryOutcome::Failed(RpcServiceMiddlewareError::Handler(23)),
            first: CleanupFailure::ReleaseFailure(RpcServiceMiddlewareError::Acquire(17)),
            ..
        })
    ));
    assert_eq!(failure_releases.load(Ordering::SeqCst), 1);

    let attempts = Arc::new(AtomicUsize::new(0));
    let counts = Arc::clone(&attempts);
    let reference = environment
        .transactions
        .reference(0i64)
        .map_err(|error| format!("transaction reference: {error:?}"))?;
    let read = reference.clone();
    let transaction: Transaction<String, ()> = transaction! {
        let owned=String::from("attempt-local");counts.fetch_add(1,Ordering::SeqCst);
        let value=read.read()?;
        match *value {value if value==0=>Transaction::<(),()>::retry()?,_=>()};
        let mut index=0;while index<3 {Transaction::<(),()>::succeed_with(||())?;index+=1;}
        owned
    };
    assert_eq!(attempts.load(Ordering::SeqCst), 0);
    let writer_counts = Arc::clone(&attempts);
    let write = reference.clone();
    let transaction_storage = effect! { construction; pool: &environment.recipes,
        on_capacity: |error| panic!("transaction scope storage refused: {error:?}"), }
        .map_err(|error| format!("transaction construction: {error:?}"))?;
    let retried: Effect<String, TransactionError<()>, Environment<R>> = effect_scope! {
    storage: &transaction_storage, execution: &transaction_execution,
    body: move |scope| {
                let write = write.clone();
                let writer_counts = Arc::clone(&writer_counts);
                let transaction = transaction.clone();
                effect! {
                    let transaction=transaction.clone();let write=write.clone();let counts=Arc::clone(&writer_counts);
                    let writer=scope.fork(effect! {
     bind;
     program: effect_cpu! { once; body: move|_|{while counts.load(Ordering::SeqCst)==0 {std::thread::yield_now();}}, },
     body: move|()|write.write::<()>(Arc::new(1)).atomically(TransactionPolicy{max_conflicts:nz(8)}),
     })?;
                    let result=transaction.clone().atomically(TransactionPolicy{max_conflicts:nz(8)})?;
                    writer.join()?;result
                }
            },
    };
    assert_eq!(
        success(retried.run_with_frames(Arc::clone(&environment), environment.frames.try_clone().map_err(|error| format!("run frames: {error:?}"))?).await)?,
        "attempt-local"
    );
    assert!(attempts.load(Ordering::SeqCst) >= 2);
    let loop_iterations = Arc::new(AtomicUsize::new(0));
    let iterations = Arc::clone(&loop_iterations);
    let cancelled: Transaction<(), ()> = transaction! {loop {iterations.fetch_add(1,Ordering::SeqCst);Transaction::succeed_with(||())?;}};
    let token = environment.cancellation.clone();
    let observed = Arc::clone(&loop_iterations);
    let interruption: Effect<(), TransactionError<()>, Environment<R>> = effect_scope! {
    storage: &transaction_storage, execution: &transaction_execution,
    body: move |scope| {
                let cancelled = cancelled.clone();
                let token = token.clone();
                let observed = Arc::clone(&observed);
                effect! {
                    let cancelled=cancelled.clone();let token=token.clone();let observed=Arc::clone(&observed);
                    let running=scope.fork(cancelled.atomically(TransactionPolicy{max_conflicts:nz(8)}))?;
                    effect_cpu! { once; body: move|_|{while observed.load(Ordering::SeqCst)==0 {std::thread::yield_now();}assert!(token.request());}, }?;
                    running.join()?;
                }
            },
    };
    assert!(matches!(
        interruption.run_cancellable_with_frames(Arc::clone(&environment), environment.frames.try_clone().map_err(|error| format!("run frames: {error:?}"))?).await,
        Exit::Interrupted
    ));
    assert!(loop_iterations.load(Ordering::SeqCst) > 0);

    let resource_releases = Arc::new(AtomicUsize::new(0));
    let resource_log = Arc::clone(&resource_releases);
    let address = ClusterAddress {
        entity_type: ClusterEntityType::new("composition-entity")
            .map_err(|error| format!("entity type: {error:?}"))?,
        entity: ClusterEntityId::from_stable(key("entity")?),
        shard: ClusterShardId::from_stable(key("shard")?),
    };
    let activation = ActivationId::from_stable(key("activation")?);
    let activation = success(
        environment
            .activation
            .activate(
                address.clone(),
                activation,
                UtcMillis::new(0),
                UtcMillis::new(100),
            )
            .run(Arc::new(()))
            .await,
    )?;
    let ActivationOutcome::Activated { lease, .. } = activation else {
        return Err("fixture activation was not acquired".into());
    };
    let owner = lease.owner;
    let partial_releases = Arc::new(AtomicUsize::new(0));
    let partial_log = Arc::clone(&partial_releases);
    let partial: EntityResourcePlan<(), u8, Environment<R>> = entity_resource! {
        let log=Arc::clone(&partial_log);
        let _resource=effect_resource! { binding; acquire: effect_sync! { body: ||String::from("partial"), }, release: move|_,_|{let log=Arc::clone(&log);effect_resource! { release_try_sync; body: move||{log.fetch_add(1,Ordering::SeqCst);Err(9u8)}, }}, }?;
        { let __dsl_program: Effect < () , u8 , Environment < R > > = effect_try_sync! { body: { let __dsl_error = 7; move || Err(__dsl_error) }, on_error: ::core::convert::identity, }; __dsl_program }?;
    };
    let partial_storage = effect! { construction; pool: &environment.recipes, on_capacity: |_| u8::MAX, }
        .map_err(|error| format!("partial entity construction: {error:?}"))?;
    let entity_scope_storage = effect! { construction; pool: &environment.recipes,
        on_capacity: |error| panic!("entity scope storage refused: {error:?}"), }
        .map_err(|error| format!("entity scope construction: {error:?}"))?;
    let mapped = partial.map_error(&partial_storage, &entity_scope_storage, &partial_execution, |code| Failure { code });
    let partial_owner = owner.clone();
    let partial: Effect<(), Failure, Environment<R>> = effect_scope! {
    storage: &entity_scope_storage, execution: &entity_execution,
    body: move |scope| mapped.acquire(scope, partial_owner.clone()),
    };
    assert!(matches!(
        partial.run_with_frames(Arc::clone(&environment), environment.frames.try_clone().map_err(|error| format!("run frames: {error:?}"))?).await,
        Exit::FinalizationFailed(Finalization {
            primary: PrimaryOutcome::Failed(Failure { code: 7 }),
            first: CleanupFailure::ReleaseFailure(Failure { code: 9 }),
            ..
        })
    ));
    assert_eq!(partial_releases.load(Ordering::SeqCst), 1);
    let resources: EntityResourcePlan<ResourceValue<String>, (), Environment<R>> = entity_resource! {
        let releases=Arc::clone(&resource_log);
        effect_resource! { binding; acquire: effect_sync! { body: ||String::from("state"), }, release: move|_,_|{let releases=Arc::clone(&releases);effect_resource! { release_sync; body: move||{releases.fetch_add(1,Ordering::SeqCst);}, }}, }?
    };
    let length_id =
        OperationId::new("entity-length").map_err(|error| format!("operation: {error:?}"))?;
    let entity_storage = effect! { construction; environment: &*environment, select: |env| &env.recipes, on_capacity: |_| i64::MIN, }
        .map_err(|error| format!("entity construction: {error:?}"))?;
    let entity_construction = effect! { retain_construction; storage: &entity_storage, };
    let length_handler = move |state: Arc<ResourceValue<String>>, request: i64| -> Effect<i64, i64, Environment<R>> {
        let construction = entity_construction.clone();
        effect! {
            let construction = construction.clone();
            let state = Arc::clone(&state);
            let storage = construction?;
            let size = state.access(&storage, |value| value.len() as i64)?;
            size + request
        }
    };
    let definition = entity! {entity_type:address.entity_type.clone(),resources:resources,
        handlers:[rpc_operation! {id:length_id,version:RpcVersion::new(NonZeroU32::MIN),
            request:json_i64(),success:json_i64(),error:json_i64(),limits:limits()} => length_handler]};
    let catalog: ClusterDefinition<(), Environment<R>> =
        cluster! {policy:rpc_policy(),entities:[definition]}
            .map_err(|error| format!("catalog: {error:?}"))?;
    assert_eq!(resource_releases.load(Ordering::SeqCst), 0);
    let wall = environment.wall.clone();
    let dispatch_address = address.clone();
    let release_check = Arc::clone(&resource_releases);
    let acquired: Effect<(), (), Environment<R>> = effect_scope! {
    storage: &service_storage, execution: &environment.stream_execution,
    body: move |scope| {
            let releases = Arc::clone(&resource_releases);
            let wall = wall.clone();
            let address = dispatch_address.clone();
            let request = empty_request.try_clone().unwrap();
            effect! {
     bind;
     program: effect_map_error! { program: catalog
                .activate(scope, owner.clone()), map: |_| (), },
     body: move |live| {
                    let releases = Arc::clone(&releases);
                    let wall = wall.clone();
                    let address = address.clone();
                    let request = request.try_clone().unwrap();
                    effect_map! { program: effect! {
     bind;
     program: effect_sync! { once; body: move || {
                        assert_eq!(releases.load(Ordering::SeqCst), 0);
                        wall.set(UtcMillis::new(100));
                        live
                    }, },
     body: move |live| {
                        effect_map_error! { program: live.execute(address.clone(), request.try_clone().unwrap())
                            .materialize_exit(), map: |never| match never {}, }
                    },
     }, map: |exit| {
                        assert!(matches!(
                            exit,
                            Exit::Fail(EntityActivationError::StaleOwnership)
                        ))
                    }, }
                },
     }
        },
    };
    success(acquired.run_with_frames(Arc::clone(&environment), environment.frames.try_clone().map_err(|error| format!("run frames: {error:?}"))?).await)?;
    assert_eq!(release_check.load(Ordering::SeqCst), 1);
    environment.wall.set(UtcMillis::new(0));
    let singleton_address = ClusterAddress {
        entity_type: ClusterEntityType::new("composition-singleton")
            .map_err(|error| format!("entity type: {error:?}"))?,
        entity: ClusterEntityId::from_stable(key("singleton")?),
        shard: ClusterShardId::from_stable(key("shard")?),
    };
    let singleton_activation = ActivationId::from_stable(key("singleton-activation")?);
    let singleton_body = |owner: ClusterOwner| -> Effect<i64, (), Environment<R>> {
        effect_cpu! { once; body: move |_| {
            assert_eq!(owner.address.entity_type.as_str(), "composition-singleton");
            9
        }, }
    };
    let single = singleton! {
        singleton: singleton! { address: singleton_address, }, activation: singleton_activation,
        lease_until: UtcMillis::new(100), run: singleton_body,
    };
    assert!(matches!(
        success(single.run_with_frames(Arc::clone(&environment), environment.frames.try_clone().map_err(|error| format!("run frames: {error:?}"))?).await)?,
        SingletonOutcome::Ran(9)
    ));
    let schedule_id = ClusterScheduleId::from_stable(key("schedule")?);
    let cron =
        Cron::parse("* * * * * *", DayMatch::Both).map_err(|error| format!("cron: {error:?}"))?;
    let schedule = cluster_schedule! {id:schedule_id.clone(),cron:cron,transitions:CalendarTransitionPolicy{gap:GapPolicy::Skip,overlap:OverlapPolicy::Earlier},catch_up:MissedOccurrencePolicy::Latest,concurrent:ConcurrentOccurrencePolicy::Skip,deadline_after:Duration::from_secs(10)};
    assert_eq!(schedule.id(), &schedule_id);

    let event_group =
        EventGroupId::new("composition-events").map_err(|error| format!("group: {error:?}"))?;
    let event_tag = EventTag::new("incremented").map_err(|error| format!("tag: {error:?}"))?;
    let aggregate_id = AggregateId::from_stable(key("aggregate")?);
    let event_aggregate = aggregate_id.clone();
    let payload_identity = binary("composition-payload")?;
    let success_identity = binary("composition-success")?;
    let error_identity = binary("composition-error")?;
    let event_definition = event! {group:event_group.clone(),tag:event_tag.clone(),version:EventVersion::new(NonZeroU32::MIN),payload:json_i64(),success:json_i64(),error:json_i64(),payload_identity:payload_identity,success_identity:success_identity,error_identity:error_identity,limits:binary_limits(),aggregate:move|_:&i64|event_aggregate.clone()};
    let event_body = |context: EventHandlerContext, payload: Arc<i64>| -> Effect<Result<i64, i64>, (), Environment<R>> {
        span! { name: "handled-event", effect: effect_cpu! { once; body: move |_| {
            assert_eq!(context.expected, JournalCursor::new(0));
            Ok(*payload + 1)
        }, }, }
    };
    let handled = handled_event! {
        definition: event_definition, commit: EventCommitPolicy::SuccessOnly,
        handler: move |context: EventHandlerContext, payload: Arc<i64>| event_body(context, payload),
    };
    let grouped = event_group! {group:event_group,events:[&handled]}
        .map_err(|error| format!("handled grouping: {error:?}"))?;
    assert!(grouped.contains(&event_tag, EventVersion::new(NonZeroU32::MIN)));
    assert!(matches!(
        success(
            handled
                .execute(
                    EventJournalId::from_stable(key("journal")?),
                    EventId::from_stable(key("event")?),
                    JournalCursor::new(0),
                    UtcMillis::new(0),
                    Arc::new(4)
                )
                .run_with_frames(Arc::clone(&environment), environment.frames.try_clone().map_err(|error| format!("run frames: {error:?}"))?)
                .await
        )?,
        EventRunOutcome::Committed { result: Ok(5), .. }
    ));
    let journal_stream = JournalStream {
        journal: EventJournalId::from_stable(key("journal")?),
        aggregate: aggregate_id,
    };
    let projection_key = ProjectionKey {
        id: ProjectionId::from_stable(key("projection")?),
        stream: journal_stream.clone(),
    };
    let projection=projection! {key:projection_key,version:ProjectionVersion::new(NonZeroU32::MIN),initial:||0i64,cases:[handled.definition()=>|state:&i64,payload:i64,outcome:Result<i64,i64>|{assert!(outcome.is_ok(),"successful domain result");outcome.map(|value|*state+payload+value).map_err(|_|())}]}.map_err(|error|format!("typed projection: {error:?}"))?;
    assert!(
        matches!(success(projection.advance(nz(8)).run_with_frames(Arc::clone(&environment), environment.frames.try_clone().map_err(|error| format!("run frames: {error:?}"))?).await)?,ProjectionAdvance::Advanced{snapshot,..} if *snapshot.state==9)
    );

    let failing_key = ProjectionKey {
        id: ProjectionId::from_stable(key("projection-failure")?),
        stream: journal_stream,
    };
    let failing_projection=projection! {key:failing_key,version:ProjectionVersion::new(NonZeroU32::MIN),initial:||0i64,cases:[handled.definition()=>|_:&i64,_:i64,_:Result<i64,i64>|Err::<i64,u8>(31)]}.map_err(|error|format!("failing typed projection: {error:?}"))?;
    assert!(matches!(
        failing_projection
            .advance(nz(8))
            .run_with_frames(Arc::clone(&environment), environment.frames.try_clone().map_err(|error| format!("run frames: {error:?}"))?)
            .await,
        Exit::Fail(ProjectionAdvanceError::Fold(ProjectionCaseError::Fold(31)))
    ));
    assert!(
        success(
            environment
                .projection
                .load(failing_projection.key.clone())
                .run(Arc::new(()))
                .await
        )?
        .is_none()
    );

    let coordination_runs = Arc::new(AtomicUsize::new(0));
    let coordination_log = Arc::clone(&coordination_runs);
    let durable_run = WorkflowRunId::from_stable(key("durable-composition-run")?);
    let activity_run = durable_run.clone();
    let activity_id = WorkflowActivityId::from_stable(key("durable-composition-activity")?);
    let activity_body = |value: Arc<i64>| -> Effect<Result<i64, i64>, (), Environment<R>> {
        let value = *value;
        span! { name: "recorded-activity", effect: effect_cpu! { once; body: move |_| Ok(value + 1), }, }
    };
    let work = activity! {
        name: activity_id, input: json_i64(), success: json_i64(), error: json_i64(),
        limits: limits(), body: activity_body,
    };
    let workflow_id = WorkflowDefinitionId::new("durable-composition")
        .map_err(|error| format!("definition: {error:?}"))?;
    let workflow_storage = effect! { construction; pool: &environment.recipes,
        on_capacity: |error| panic!("workflow storage refused: {error:?}"), }
        .map_err(|error| format!("workflow construction: {error:?}"))?;
    let coordination: TypedWorkflowDefinition<i64, i64, i64, CoordinationError, Environment<R>> = workflow! {name:workflow_id,version:WorkflowVersion::new(NonZeroU32::MIN),payload:json_i64(),success:json_i64(),error:json_i64(),compatibility:Arc::from(&b"composition-v1"[..]),limits:limits(),storage: workflow_storage, scopes: workflow_scopes, run |value: i64| {
        let work=work.clone();let run=activity_run.clone();let log=Arc::clone(&coordination_log);
        let attempt_local={log.fetch_add(1,Ordering::SeqCst);String::from("fresh-durable-local")};
        let value=work.call(run,NonZeroU32::MIN,value)?;
        assert_eq!(attempt_local,"fresh-durable-local");
        match value {Ok(value) if value>0=>Ok::<i64,i64>(value),other=>other}
    }};
    let execution = coordination.run(durable_run, 4);
    assert_eq!(coordination_runs.load(Ordering::SeqCst), 0);
    assert!(matches!(
        success(execution.run_with_frames(Arc::clone(&environment), environment.frames.try_clone().map_err(|error| format!("run frames: {error:?}"))?).await)?,
        WorkflowRunResult::Completed(Ok(5))
    ));
    assert!(matches!(
        success(execution.run_with_frames(Arc::clone(&environment), environment.frames.try_clone().map_err(|error| format!("run frames: {error:?}"))?).await)?,
        WorkflowRunResult::Completed(Ok(5))
    ));
    assert_eq!(coordination_runs.load(Ordering::SeqCst), 1);

    let run = WorkflowRunId::from_stable(key("queue-run")?);
    let version = WorkflowVersion::new(NonZeroU32::MIN);
    let definition = WorkflowDefinitionId::new("composition-queue-workflow")
        .map_err(|error| format!("workflow identity: {error:?}"))?;
    success(
        environment
            .workflow
            .register(WorkflowRegistration {
                id: definition.clone(),
                version,
                compatibility: Arc::from(&b"composition-v1"[..]),
            })
            .run(Arc::new(()))
            .await,
    )?;
    success(
        environment
            .workflow
            .start(
                WorkflowHandle {
                    run: run.clone(),
                    definition,
                    version,
                },
                Arc::from(&b"input"[..]),
            )
            .run(Arc::new(()))
            .await,
    )?;
    let deferred = DurableDeferred {
        run: run.clone(),
        signal: WorkflowSignalId::from_stable(key("queue-result")?),
        version,
        codec: json_i64(),
        limits: limits(),
    };
    let queue_name = PersistedQueueName::new("composition-jobs")
        .map_err(|error| format!("queue name: {error:?}"))?;
    let job_identity = binary("composition-job")?;
    let queue: PersistedQueue<i64, Domain> = persisted_queue! {name:queue_name,payload:json_i64(),identity:job_identity,limits:binary_limits(),policy:QueueMessagePolicy{maximum_attempts:NonZeroU32::MIN,acknowledged_retention:Duration::from_secs(10)}};
    let queue = durable_queue! {queue:queue};
    success(
        queue
            .enqueue(
                key("queue-run")?,
                || 4,
                &deferred,
                UtcMillis::new(0),
                UtcMillis::new(0),
            )
            .run_with_frames(Arc::clone(&environment), environment.frames.try_clone().map_err(|error| format!("run frames: {error:?}"))?)
            .await,
    )?;
    let mut claims = success(
        queue
            .claim(
                QueueClaimOptions::new(
                    QueueOwner::new("composition-worker")
                        .map_err(|error| format!("worker: {error:?}"))?,
                    UtcMillis::new(0),
                    UtcMillis::new(100),
                    NonZeroUsize::MIN,
                )
                .map_err(|error| format!("claim policy: {error:?}"))?,
            )
            .run_with_frames(Arc::clone(&environment), environment.frames.try_clone().map_err(|error| format!("run frames: {error:?}"))?)
            .await,
    )?;
    let delivery = queue
        .decode_claim(claims.pop().ok_or("one queued job")?)
        .map_err(|error| format!("decoded job: {error:?}"))?;
    let queue_body = |payload: i64| -> Effect<i64, (), Environment<R>> {
        span! { name: "queue-worker", effect: effect_cpu! { once; body: move |_| payload + 1, }, }
    };
    let worker = durable_queue! {
        queue: durable_queue! { queue: queue.queue().clone(), }, delivery: delivery,
        deferred: deferred.clone(), acknowledged_at: UtcMillis::new(1), handler: queue_body,
    };
    assert!(matches!(
        success(worker.run_with_frames(Arc::clone(&environment), environment.frames.try_clone().map_err(|error| format!("run frames: {error:?}"))?).await)?,
        QueueSettlement::Applied
    ));
    assert!(matches!(
        success(deferred.wait().run_with_frames(Arc::clone(&environment), environment.frames.try_clone().map_err(|error| format!("run frames: {error:?}"))?).await)?,
        DurableSignalWait::Ready(5)
    ));
    assert!(
        matches!(success(queue.inspect(key("queue-run")?).run_with_frames(Arc::clone(&environment), environment.frames.try_clone().map_err(|error| format!("run frames: {error:?}"))?).await)?,Some(record) if matches!(record.state,QueueRecordState::Acknowledged{..}))
    );

    // Session ownership and middleware lifetime are observed in the same representative RPC case.
    let closed = Arc::new(AtomicUsize::new(0));
    let output = Arc::new(Mutex::new(Vec::new()));
    let request = RpcEnvelope {
        operation: stream_handler.operation().spec().id.clone(),
        version: stream_handler.operation().spec().version,
        call: RpcCallId::new("composition-stream-call")
            .map_err(|error| format!("call: {error:?}"))?,
        kind: RpcEnvelopeKind::Request,
        sequence: None,
        payload: JsonValue::from(4),
        metadata: BTreeMap::new(),
    }
    .encode(rpc_policy())
    .map_err(|error| format!("request frame: {error:?}"))?
    .into_bytes()
    .map_err(|error| format!("request bytes: {error:?}"))?;
    let session = Arc::new(Session {
        input: Arc::new(Mutex::new(VecDeque::from([request]))),
        output: Arc::clone(&output),
        closed: Arc::clone(&closed),
    });
    let acquisition: RpcServiceMiddleware<(), (), Environment<R>> =
        rpc_middleware! {acquire {effect_sync! { body: ||(), }?}};
    let projected = Arc::new(Projected { base: Arc::clone(&environment.base), recipes: environment.recipes.try_clone().map_err(|error| format!("projected recipes: {error:?}"))? });
    assert!(Arc::ptr_eq(&projected.base, &environment.base));
    let projected_storage = effect! { construction; environment: &projected, select: |env: &Arc<Projected<R>>| &env.recipes, on_capacity: RpcStreamServerError::Memory, }
        .map_err(|error| format!("projected construction: {error:?}"))?;
    let middleware_storage = effect! { construction; pool: &environment.recipes,
        on_capacity: |error| MiddlewareError::Handler(StreamError::Memory(error)), }
        .map_err(|error| format!("stream middleware construction: {error:?}"))?;
    let projected_body = |request: i64, _: RpcStreamContext| -> Effect<_, i64, Arc<Projected<R>>> {
        effect_sync! { once; body: move || {
            RpcStreamProducer::new(move || effect_sync! { once; body: move || RpcProduced::Terminal(request + 1), })
        }, }
    };
    let projected_handler = rpc_stream_operation! {
        id: stream_id, version: RpcVersion::new(NonZeroU32::MIN), request: json_i64(),
        chunk: json_i64(), terminal: json_i64(), error: json_i64(), limits: limits(), handler: projected_body,
    };
    let serve = rpc_stream_middleware! {
        middleware_storage: &middleware_storage, middleware_execution: &streaming_middleware_execution,
        acquisition_storage: &service_storage,
            acquisition_execution: &environment.stream_execution,
        storage: &projected_storage, execution: &rpc_stream_execution, middleware: acquisition,
        connect: move |_: Arc<()>, _: &Environment<R>| Arc::clone(&projected),
        handler: projected_handler, policy: rpc_policy(), accepted: session,
    };
    success(serve.run_with_frames(Arc::clone(&environment), environment.frames.try_clone().map_err(|error| format!("run frames: {error:?}"))?).await)?;
    assert_eq!(closed.load(Ordering::SeqCst), 1);
    assert!(
        !output
            .lock()
            .map_err(|_| "stream responses lock poisoned")?
            .is_empty()
    );
    let codec = schema! {struct FixtureRecord{value:json_i64()}policy:parse_policy()}
        .map_err(|error| format!("record schema: {error:?}"))?;
    assert_eq!(
        codec
            .decode_ref(&JsonValue::Object(
                [("value".to_owned(), JsonValue::from(3))]
                    .into_iter()
                    .collect()
            ))
            .map_err(|error| format!("decoded record: {error:?}"))?
            .value,
        3
    );
    Ok(())
}
