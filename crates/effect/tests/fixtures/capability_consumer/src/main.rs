use effect::effect_sync;
use effect::projection;
use effect::reactive_source;
use effect::rpc_operation;
use effect::transaction;
extern crate effect as fx;
#[path = "../../shared/cluster_workflow_takeover.rs"]
/// Shared workflow delivery scenario that replaces a cluster activation owner mid-run.
mod cluster_workflow_takeover;
/// Consumer-owned task, CPU, and blocking worker pools.
mod host;
/// Consumer-owned monotonic clock and timer threads.
mod host_clock;
/// Application-defined key-value store used by persistence cases.
mod persistence_provider;
#[path = "../../shared/provider_program.rs"]
/// Shared domain operations driven through selected consumer providers.
mod provider_program;
#[path = "../../shared/reference_update.rs"]
/// Shared schema default and dependency-cache update scenario.
mod reference_update;
#[path = "../../shared/transactional_collections.rs"]
/// Transactional collection scenarios run against the consumer's domain.
mod transactional_collections;

use effect::cluster::{
    AcceptancePolicy, AcceptedRequest, ClusterAddress, ClusterEntityId, ClusterEntityType,
    ClusterMessageStore, ClusterRequestId, ClusterShardId, HasClusterMessageStore,
    MemoryClusterMessageStore, MessageAcceptance, PayloadConflictPolicy,
};
use effect::encoding::FramePolicy;
use effect::eventlog::{
    AggregateId, AppendDecision, AppendReceipt, EventEnvelope, EventGroupId, EventId, EventJournal,
    EventJournalId, EventTag, EventVersion, HasAtomicProjectionStore, HasEventJournal,
    JournalCursor, JournalReadOutcome, JournalStream, MemoryEventJournal, MemoryJournalCapacity,
    MemoryProjectionStore, ProjectionAdvance, ProjectionId, ProjectionKey, ProjectionVersion,
};
use effect::persistence::{
    HasPersistedQueueStore, KeyValueStore, MemoryPersistedQueueStore, QueueStoreCapacity,
    StoreRead, StoredValue,
};
use effect::reactivity::{AtomId, AtomRegistry};
use effect::rpc::{
    OperationId, RpcCallId, RpcEnvelope, RpcEnvelopeKind, RpcEnvelopePolicy, RpcUnaryServer,
    RpcVersion,
};
use effect::transactional::{
    HasTransactionDomain, TransactionDomain, TransactionPolicy, TxSubscriptionRef,
};
use effect::workflow::{
    EncodedWorkflowOutcome, MemoryWorkflowEngine, WorkflowDefinitionId, WorkflowEngine,
    WorkflowHandle, WorkflowOutcomeKind, WorkflowRegistration, WorkflowRunId, WorkflowStatus,
    WorkflowVersion,
};
use effect::{
    Effect, Exit, HasBlockingExecutor, HasCpuExecutor, HasTaskSpawner, JsonValue, KeyDomain,
    KeyNamespace, KeySegment, ParseLimits, PubSubOptions, PubSubOverflow, ReplayPolicy, StableKey,
    UtcMillis, json_i64,
};
use std::collections::BTreeMap;
use std::future::Future;
use std::num::{NonZeroU32, NonZeroUsize};
use std::pin::pin;
use std::sync::Arc;
use std::task::{Context, Poll, Wake, Waker};
use std::thread;
use std::time::Duration;

use host::WorkerPool;
use host_clock::HostClock;
use persistence_provider::{ExternalKeyValueStore, StoreError};

/// Isolates the stable keys used by the independent capability consumer.
struct Domain;

impl KeyDomain for Domain {
    /// Tag included in the stable keys of this fixture.
    const TAG: &'static str = "effect-capability-consumer";
}

/// Wakes a future polled by the standalone current-thread driver.
struct ThreadWake(/** Thread parked by the fixture while its future is pending. */ thread::Thread);

impl Wake for ThreadWake {
    /// Unparks the driver using the owned waker reference.
    fn wake(self: Arc<Self>) {
        self.0.unpark();
    }
    /// Unparks the driver without consuming its shared reference.
    fn wake_by_ref(self: &Arc<Self>) {
        self.0.unpark();
    }
}

/// Pins and polls a future on the current thread, parking until its waker signals progress.
fn drive<F: Future>(future: F) -> F::Output {
    let waker = Waker::from(Arc::new(ThreadWake(thread::current())));
    let mut context = Context::from_waker(&waker);
    let mut future = pin!(future);
    loop {
        match future.as_mut().poll(&mut context) {
            Poll::Ready(value) => return value,
            Poll::Pending => thread::park(),
        }
    }
}

/// Extracts a success or renders the failed exit category for the executable.
fn success<A, E>(exit: Exit<A, E>) -> Result<A, String> {
    match exit {
        Exit::Success(value) => Ok(value),
        Exit::Fail(_) => Err("consumer operation failed".into()),
        Exit::Die(error) => Err(format!("consumer operation defect: {error:?}")),
        Exit::Interrupted => Err("consumer operation interrupted".into()),
        Exit::FinalizationFailed(_) => Err("consumer operation cleanup failed".into()),
    }
}

/// Consumer-selected providers for the standalone capability campaign.
struct HostEnvironment {
    /// Regional recipe frames used to construct timer effects.
    timer_recipes: effect::memory::FramePool<'static>,
    /// Bounded native pool driving scheduled asynchronous tasks.
    tasks: Arc<WorkerPool>,
    /// Separate native pool for CPU jobs.
    cpu: Arc<WorkerPool>,
    /// Separate native pool for blocking jobs.
    blocking: Arc<WorkerPool>,
    /// Journal shared by the consumer's event and replication cases.
    journal: Arc<MemoryEventJournal>,
    /// Workflow engine shared by registered workflow execution.
    engine: Arc<MemoryWorkflowEngine>,
    /// Consumer-authored store used by persistence effects.
    store: Arc<ExternalKeyValueStore>,
    /// Queue store used by the persisted delivery scenarios.
    queue: Arc<MemoryPersistedQueueStore>,
    /// Transaction domain shared by updates and transactional subscriptions.
    transaction_domain: Arc<TransactionDomain>,
    /// Prepared cluster store holding activation and delivery records.
    cluster_store: Arc<MemoryClusterMessageStore>,
    /// Cluster delivery executor forwarding reply work to the CPU pool.
    cluster_executor: Arc<provider_program::CpuClusterExecutor<HostEnvironment>>,
    /// Fixture-controlled wall time for lease and expiration decisions.
    wall_clock: effect::TestWallClock,
    /// Monotonic clock backed by fixture timer threads.
    monotonic_clock: HostClock,
}

impl effect::HasClock for HostEnvironment {
    /// Uses the application-authored monotonic clock.
    type Clock = HostClock;
    /// Returns the timer capability owned by this environment.
    fn clock(&self) -> &Self::Clock {
        &self.monotonic_clock
    }
}

/// Checked entity activation uses the consumer's existing ownership store.
impl effect::cluster::HasClusterActivationStore for HostEnvironment {
    /// The existing message store supplies checked activation ownership.
    type Store = MemoryClusterMessageStore;
    /// Share the same authority used by this consumer's cluster operations.
    fn cluster_activation_store(&self) -> Arc<Self::Store> {
        Arc::clone(&self.cluster_store)
    }
}

impl HasClusterMessageStore for HostEnvironment {
    /// Uses the prepared in-memory store for cluster messages.
    type Store = MemoryClusterMessageStore;
    /// Shares the store used by acceptance and delivery.
    fn cluster_message_store(&self) -> Arc<Self::Store> {
        Arc::clone(&self.cluster_store)
    }
}

impl effect::cluster::HasClusterExecutor for HostEnvironment {
    /// Uses the executor that dispatches reply work through the CPU provider.
    type Executor = provider_program::CpuClusterExecutor<Self>;
    /// Shares the executor used by cluster delivery.
    fn cluster_executor(&self) -> Arc<Self::Executor> {
        Arc::clone(&self.cluster_executor)
    }
}

impl effect::HasWallClock for HostEnvironment {
    /// Uses a manually controlled wall clock for fixture timestamps.
    type Clock = effect::TestWallClock;
    /// Returns the clock used for cluster and durable time comparisons.
    fn wall_clock(&self) -> &Self::Clock {
        &self.wall_clock
    }
}

impl HasTransactionDomain for HostEnvironment {
    /// Shares the transaction domain with operations built from its collections.
    fn transaction_domain(&self) -> Arc<TransactionDomain> {
        Arc::clone(&self.transaction_domain)
    }
}

impl effect::persistence::HasKeyValueStore for HostEnvironment {
    /// Uses the application-authored key-value store.
    type Store = ExternalKeyValueStore;
    /// Shares the bounded fixture store across lookup and persistence effects.
    fn key_value_store(&self) -> Arc<Self::Store> {
        Arc::clone(&self.store)
    }
}

impl HasPersistedQueueStore for HostEnvironment {
    /// Uses the in-memory persisted queue provider.
    type Store = MemoryPersistedQueueStore;
    /// Shares the queue store across enqueue and delivery operations.
    fn persisted_queue_store(&self) -> Arc<Self::Store> {
        Arc::clone(&self.queue)
    }
}

impl HasEventJournal for HostEnvironment {
    /// Uses the consumer's in-memory event journal.
    type Journal = MemoryEventJournal;
    /// Shares the journal across append and observation operations.
    fn event_journal(&self) -> Arc<Self::Journal> {
        Arc::clone(&self.journal)
    }
}

impl effect::workflow::HasWorkflowEngine for HostEnvironment {
    /// Uses the consumer's in-memory workflow engine.
    type Engine = MemoryWorkflowEngine;
    /// Shares the engine across workflow registration and execution.
    fn workflow_engine(&self) -> Arc<Self::Engine> {
        Arc::clone(&self.engine)
    }
}

impl HasTaskSpawner for HostEnvironment {
    /// Uses the standalone worker pool for asynchronous task admission.
    type Tasks = WorkerPool;
    /// Returns the pool dedicated to polling scheduled tasks.
    fn task_spawner(&self) -> &Self::Tasks {
        &self.tasks
    }
}

impl HasCpuExecutor for HostEnvironment {
    /// Uses the standalone worker pool for CPU job admission.
    type Executor = WorkerPool;
    /// Returns the pool dedicated to CPU jobs.
    fn cpu_executor(&self) -> &Self::Executor {
        &self.cpu
    }
}

impl HasBlockingExecutor for HostEnvironment {
    /// Uses the standalone worker pool for blocking job admission.
    type Executor = WorkerPool;
    /// Returns the pool dedicated to blocking jobs.
    fn blocking_executor(&self) -> &Self::Executor {
        &self.blocking
    }
}

/// Provisions the separate worker pools and regional runtime storage, then drives the shared campaign against them.
fn supplied_runtime_capabilities(
    backing: &'static effect::memory::RegionAllocator<'static>,
) -> Result<(), String> {
    // Two workers witness independent progress; the queue can admit both
    // branches before either worker starts polling them.
    let parallel_workers = NonZeroUsize::MIN.saturating_add(1);
    let (timer_memory, timer_recipes, timer_frames) =
        provider_program::timer_storage(backing).map_err(|error| format!("timer storage: {error:?}"))?;
    let environment = Arc::new(HostEnvironment {
        timer_recipes,
        tasks: Arc::new(
            WorkerPool::new(parallel_workers, parallel_workers)
                .map_err(|error| format!("task workers: {error:?}"))?,
        ),
        cpu: Arc::new(
            WorkerPool::new(parallel_workers, parallel_workers)
                .map_err(|error| format!("cpu workers: {error:?}"))?,
        ),
        blocking: Arc::new(
            WorkerPool::new(parallel_workers, parallel_workers)
                .map_err(|error| format!("blocking workers: {error:?}"))?,
        ),
        journal: Arc::new(MemoryEventJournal::new(MemoryJournalCapacity {
            streams: NonZeroUsize::MIN.saturating_add(2),
            entries_per_stream: NonZeroUsize::MIN,
            tombstones_per_stream: NonZeroUsize::MIN,
        })),
        engine: Arc::new(MemoryWorkflowEngine::new()),
        store: Arc::new(ExternalKeyValueStore::new(NonZeroUsize::MIN)),
        queue: Arc::new(MemoryPersistedQueueStore::new(QueueStoreCapacity::Bounded(
            NonZeroUsize::MIN,
        ))),
        transaction_domain: Arc::new(TransactionDomain::new(NonZeroUsize::MIN.saturating_add(11))),
        cluster_store: provider_program::cluster_store(&timer_memory, effect::memory::RegionId::named("provider-timer"))
            .map_err(|error| format!("cluster store preparation: {error:?}"))?,
        cluster_executor: Arc::new(provider_program::CpuClusterExecutor::new()),
        wall_clock: effect::TestWallClock::new(UtcMillis::new(1)),
        monotonic_clock: HostClock::new(),
    });
    let reference_outcome = drive(reference_update::exercise(Arc::clone(&environment), backing));
    assert!(reference_outcome.is_ok(), "{reference_outcome:?}");
    let (program, frames) = provider_program::run::<HostEnvironment>(backing)?;
    assert_eq!(success(drive(program.run_with_frames(Arc::clone(&environment), frames)))?, 42);
    drop(program);
    environment.tasks.wait_idle();
    environment.cpu.wait_idle();
    let claim = success(drive(
        provider_program::cluster_prepare(Arc::clone(&environment.cluster_store)).run(Arc::new(())),
    ))?;
    let (cluster, cluster_frames) = provider_program::cluster_cpu::<HostEnvironment>(claim, backing)?;
    let deliveries = success(drive(cluster.run_with_frames(Arc::clone(&environment), cluster_frames)))?;
    drop(cluster);
    assert!(provider_program::completed_cluster_run(&deliveries));
    drive(provider_program::entity_macro(Arc::clone(&environment), backing))?;
    assert!(drive(cluster_workflow_takeover::run(Arc::clone(&environment), backing)));
    assert!(matches!(
        drive(
            provider_program::monotonic_timer::<HostEnvironment>(&effect::effect! { construction;
                environment: &*environment, select: |env: &HostEnvironment| &env.timer_recipes, on_capacity: std::convert::identity,
            }.map_err(|error| format!("timer construction: {error:?}"))?, Duration::from_millis(1))
                .run_with_frames(Arc::clone(&environment), timer_frames)
        ),
        Exit::Success(_)
    ));
    let cancellation = effect::Cancellation::try_new().map_err(|error| error.to_string())?;
    let timer = effect::Clock::sleep(
        &environment.monotonic_clock,
        Duration::from_secs(1),
        cancellation.clone(),
        Some(&environment.timer_recipes),
    ).map_err(|error| format!("timer admission: {error:?}"))?;
    let mut timer = pin!(timer);
    let waker = Waker::from(Arc::new(ThreadWake(thread::current())));
    let mut context = Context::from_waker(&waker);
    assert!(timer.as_mut().poll(&mut context).is_pending());
    assert!(cancellation.request());
    assert!(matches!(drive(timer), Err(effect::ClockError::Interrupted)));
    environment.tasks.wait_idle();
    environment.cpu.wait_idle();
    let reference = environment
        .transaction_domain
        .reference(41_i64)
        .map_err(|error| format!("transaction fixture reference: {error:?}"))?;
    assert_eq!(
        success(drive(
            provider_program::transaction_cpu::<HostEnvironment>(reference)
                .run(Arc::clone(&environment))
        ))?,
        42
    );
    let source = TxSubscriptionRef::new(&environment.transaction_domain, 41_i64)
        .map_err(|error| format!("transactional reactive fixture source: {error:?}"))?;
    assert!(success(drive(
        provider_program::transactional_reactive::<HostEnvironment>(source)
            .run(Arc::clone(&environment))
    ))?);
    let source = TxSubscriptionRef::new(&environment.transaction_domain, 41_i64)
        .map_err(|error| format!("notification loss fixture source: {error:?}"))?;
    assert!(success(drive(
        provider_program::notification_loss_after_commit::<HostEnvironment>(source)
            .run(Arc::clone(&environment))
    ))?);
    assert!(drive(transactional_collections::run(Arc::clone(
        &environment
    ))));
    environment.cpu.wait_idle();
    assert!(matches!(
        success(drive(
            provider_program::persistence_cpu::<HostEnvironment>().run(Arc::clone(&environment))
        ))?,
        effect::persistence::StoredLookup::Found {
            outcome: effect::StoredOutcome::Success(42),
            ..
        }
    ));
    environment.cpu.wait_idle();
    assert_eq!(
        success(drive(
            provider_program::schema_cpu::<HostEnvironment>().run(Arc::clone(&environment))
        ))?,
        42
    );
    assert!(success(drive(
        provider_program::reactivity_cpu::<HostEnvironment>().run(Arc::clone(&environment))
    ))?);
    environment.cpu.wait_idle();
    let (workflow, workflow_frames) = provider_program::workflow_cpu::<HostEnvironment>(backing)?;
    assert!(matches!(
        success(drive(
            workflow.run_with_frames(Arc::clone(&environment), workflow_frames)
        ))?,
        effect::workflow::WorkflowRunResult::Completed(Ok(42))
    ));
    drop(workflow);
    assert!(drive(provider_program::queue_workflow_race(Arc::clone(
        &environment
    ))));
    environment.cpu.wait_idle();
    environment.blocking.wait_idle();
    let (cancel, frames) = provider_program::cancel_and_join::<HostEnvironment>(backing)?;
    let cancelled = drive(cancel.run_with_frames(Arc::clone(&environment), frames));
    drop(cancel);
    assert!(matches!(cancelled, Exit::Success(true)), "{cancelled:?}");
    environment.tasks.wait_idle();
    let limits = provider_program::rpc_limits();
    let frame = provider_program::rpc_frame();
    let response = success(drive(
        provider_program::rpc_cpu::<HostEnvironment>(limits, frame).run(Arc::clone(&environment)),
    ))?;
    let response_check = provider_program::assert_rpc_response(response, limits, frame);
    assert!(response_check.is_ok(), "{response_check:?}");
    environment.cpu.wait_idle();
    assert!(matches!(
        success(drive(
            provider_program::event_cpu::<HostEnvironment>(provider_program::event_limits())
                .run(Arc::clone(&environment))
        ))?,
        effect::eventlog::EventRunOutcome::Committed { result: Ok(42), .. }
    ));
    drive(provider_program::rpc_event_notification_loss(Arc::clone(&environment), backing))?;
    assert!(drive(provider_program::replica_observer_restart(
        Arc::clone(&environment)
    )));
    environment.cpu.wait_idle();
    environment.tasks.assert_healthy();
    environment.cpu.assert_healthy();
    environment.blocking.assert_healthy();
    Ok(())
}

/// Builds a one-segment application key in the supplied namespace.
fn key(namespace: &KeyNamespace<Domain>, value: &'static str) -> Result<StableKey<Domain>, String> {
    StableKey::new(namespace, [KeySegment::Text(Arc::from(value))])
        .map_err(|error| format!("consumer key: {error:?}"))
}

/// Checks scalar schema encoding and store revision, expiration, and capacity behavior.
fn schema_and_persistence() -> Result<(), String> {
    let codec = json_i64();
    let encoded = codec
        .encode_ref(&42)
        .map_err(|error| format!("encode value: {error:?}"))?;
    assert_eq!(
        codec
            .decode_ref(&encoded)
            .map_err(|error| format!("decode value: {error:?}"))?,
        42
    );

    let store = ExternalKeyValueStore::new(NonZeroUsize::MIN);
    let value = StoredValue {
        bytes: Arc::from(&b"encoded-value"[..]),
        expires_at: None,
    };
    let identity: Arc<[u8]> = Arc::from(&b"record"[..]);
    let revision = success(drive(
        store.put(Arc::clone(&identity), value).run(Arc::new(())),
    ))?;
    assert_eq!(revision.value(), 1);
    assert!(matches!(
        success(drive(store.get(Arc::clone(&identity), UtcMillis::new(0))
            .run(Arc::new(()))))?,
        StoreRead::Found(record) if record.revision == revision
    ));
    let other: Arc<[u8]> = Arc::from(&b"other"[..]);
    let batch = success(drive(
        store
            .get_many(
                vec![Arc::clone(&identity), Arc::clone(&other)],
                UtcMillis::new(0),
            )
            .run(Arc::new(())),
    ))?;
    assert!(matches!(
        batch.first().ok_or("first batch result")?.result,
        Ok(StoreRead::Found(_))
    ));
    assert!(matches!(
        batch.get(1).ok_or("second batch result")?.result,
        Ok(StoreRead::Missing)
    ));
    assert!(matches!(
        drive(
            store
                .put(
                    Arc::clone(&other),
                    StoredValue {
                        bytes: Arc::from(&b"full"[..]),
                        expires_at: None,
                    }
                )
                .run(Arc::new(()))
        ),
        Exit::Fail(StoreError::Capacity)
    ));
    assert!(success(drive(store.remove(identity).run(Arc::new(()))))?.is_some());
    success(drive(
        store
            .put(
                other,
                StoredValue {
                    bytes: Arc::from(&b"expiring"[..]),
                    expires_at: Some(UtcMillis::new(1)),
                },
            )
            .run(Arc::new(())),
    ))?;
    assert_eq!(
        success(drive(
            store.cleanup_expired(UtcMillis::new(1)).run(Arc::new(()))
        ))?,
        1
    );
    Ok(())
}

/// Sends a framed unary increment request and checks the decoded success payload.
fn rpc() -> Result<(), String> {
    let operation = rpc_operation! { id: OperationId::new("increment").map_err(|error| format!("operation id: {error:?}"))?, version: RpcVersion::new(NonZeroU32::MIN), request: json_i64(), success: json_i64(), error: json_i64(), limits: ParseLimits {
        bytes: NonZeroUsize::MAX,
        depth: NonZeroUsize::MAX,
        nodes: NonZeroUsize::MAX,
        collection: NonZeroUsize::MAX,
        issues: NonZeroUsize::MAX,
    },  };
    let policy = RpcEnvelopePolicy {
        frame: FramePolicy {
            maximum_payload: NonZeroUsize::MAX,
        },
        json: operation.limits(),
    };
    let handler = rpc_operation! { operation: operation.clone(), handler: |request| {
        { let __dsl_program: Effect < i64 , i64 , () > = effect_sync! { once; body: move || request + 1, }; __dsl_program }
    }, };
    let server = RpcUnaryServer::new(handler, policy);
    let envelope = RpcEnvelope {
        operation: operation.spec().id.clone(),
        version: operation.spec().version,
        call: RpcCallId::new("call").map_err(|error| format!("call id: {error:?}"))?,
        kind: RpcEnvelopeKind::Request,
        sequence: None,
        payload: JsonValue::from(41),
        metadata: Default::default(),
    };
    let request = envelope
        .encode(policy)
        .map_err(|error| format!("frame request: {error:?}"))?
        .into_bytes()
        .map_err(|error| format!("request bytes: {error:?}"))?;
    let response = success(drive(server.handle(request).run(Arc::new(()))))?;
    let mut decoder = effect::encoding::FrameDecoder::new(policy.frame);
    let frames = decoder
        .push(
            &response
                .into_bytes()
                .map_err(|error| format!("response bytes: {error:?}"))?,
        )
        .map_err(|error| format!("decode response frame: {error:?}"))?;
    decoder
        .finish()
        .map_err(|error| format!("complete response frame: {error:?}"))?;
    let response = RpcEnvelope::decode(frames.first().ok_or("response frame")?, policy)
        .map_err(|error| format!("response envelope: {error:?}"))?;
    assert_eq!(response.kind, RpcEnvelopeKind::Success);
    assert_eq!(response.payload, JsonValue::from(42));
    Ok(())
}

/// Writes and reads a reactive atom registered under a stable key.
fn reactivity(namespace: &KeyNamespace<Domain>) -> Result<(), String> {
    let registry = AtomRegistry::new(PubSubOptions {
        capacity: NonZeroUsize::MIN,
        overflow: PubSubOverflow::Backpressure,
        replay: ReplayPolicy::None,
    })
    .map_err(|error| format!("registry: {error:?}"))?;
    let atom = reactive_source! { registry: registry, id: AtomId::from_stable(key(namespace, "atom")?), initial: 41_i64, capacity: NonZeroUsize::MIN, overflow: PubSubOverflow::Backpressure,  }
    .map_err(|error| format!("atom: {error:?}"))?;
    success(drive(atom.set::<()>(42).run(Arc::new(()))))?;
    assert_eq!(*success(drive(atom.read::<()>().run(Arc::new(()))))?, 42);
    Ok(())
}

/// Checks that a prepared cluster store accepts a request once and observes duplicate delivery.
fn cluster(
    namespace: &KeyNamespace<Domain>,
    backing: &'static effect::memory::RegionAllocator<'static>,
) -> Result<(), String> {
    let store = (|| -> Result<_, effect::memory::MemoryError> {
        use effect::memory::{Bytes, MemoryPlan, Partition, RegionId};
        let records = NonZeroUsize::MIN;
        let capacity = effect::cluster::PreparedClusterStoreCapacity {
            activation: effect::cluster::PreparedClusterActivationCapacity {
                addresses: records, identity_bytes_per_address: Bytes::new(1024),
            },
            records, chunks_per_record: NonZeroUsize::MIN, observers_per_record: NonZeroUsize::MIN,
            identity_bytes_per_record: Bytes::new(1024), identity_bytes_per_observer: Bytes::new(256),
            payloads: records.saturating_mul(NonZeroUsize::MIN.saturating_add(7)), bytes_per_payload: Bytes::new(4096),
            snapshots: NonZeroUsize::MIN.saturating_add(3), records_per_page: records,
        };
        let region = RegionId::named("cluster-store");
        let bytes = capacity.storage_bytes()?.checked_add(Bytes::new(64 * 1024))?;
        let memory = MemoryPlan::new(bytes, &[Partition { id: region, capacity: bytes }])?
            .metadata(region)?
            .prepare_in(backing)?;
        effect::cluster! { memory: &memory, region: region, store_capacity: capacity, }
    })().map_err(|error| format!("cluster store preparation: {error:?}"))?;
    let address = ClusterAddress {
        entity_type: ClusterEntityType::new("counter")
            .map_err(|error| format!("entity type: {error:?}"))?,
        entity: ClusterEntityId::from_stable(key(namespace, "entity")?),
        shard: ClusterShardId::from_stable(key(namespace, "shard")?),
    };
    let request = AcceptedRequest {
        address: address.clone(),
        id: ClusterRequestId::from_stable(key(namespace, "request")?),
        payload: Arc::from(&b"increment"[..]),
        idempotency_key: None,
        accepted_at: UtcMillis::new(0),
        policy: AcceptancePolicy {
            dedup_retention: Duration::ZERO,
            reply_retention: Duration::ZERO,
            payload_conflict: PayloadConflictPolicy::Reject,
            maximum_attempts: NonZeroU32::MIN,
        },
    };
    assert!(matches!(
        success(drive(store.accept(request.clone()).run(Arc::new(()))))?,
        MessageAcceptance::Accepted { .. }
    ));
    assert!(matches!(
        success(drive(store.accept(request).run(Arc::new(()))))?,
        MessageAcceptance::Duplicate { .. }
    ));
    Ok(())
}

/// Registers a workflow and checks its ready, running, and completed transitions.
fn workflow(namespace: &KeyNamespace<Domain>) -> Result<(), String> {
    let engine = MemoryWorkflowEngine::new();
    let run = WorkflowRunId::from_stable(key(namespace, "workflow-run")?);
    let definition =
        WorkflowDefinitionId::new("workflow").map_err(|error| format!("definition: {error:?}"))?;
    let version = WorkflowVersion::new(NonZeroU32::MIN);
    success(drive(
        engine
            .register(WorkflowRegistration {
                id: definition.clone(),
                version,
                compatibility: Arc::from(&b"v1"[..]),
            })
            .run(Arc::new(())),
    ))?;
    let handle = WorkflowHandle {
        run: run.clone(),
        definition,
        version,
    };
    let started = success(drive(
        engine
            .start(handle, Arc::from(&b"input"[..]))
            .run(Arc::new(())),
    ))?;
    assert_eq!(started.status, WorkflowStatus::Ready);
    success(drive(
        engine
            .transition(
                run.clone(),
                success(drive(engine.inspect(run.clone()).run(Arc::new(()))))?
                    .ok_or("run")?
                    .checkpoint(),
                WorkflowStatus::Running,
            )
            .run(Arc::new(())),
    ))?;
    let outcome = EncodedWorkflowOutcome {
        kind: WorkflowOutcomeKind::Succeeded,
        payload: Arc::from(&b"result"[..]),
    };
    let completed = success(drive(
        engine.complete(run, outcome.clone()).run(Arc::new(())),
    ))?;
    assert_eq!(completed.status, WorkflowStatus::Completed(outcome));
    Ok(())
}

/// Supplies journal and atomic count projection storage to the event log fixture.
struct EventEnvironment {
    /// Journal committed before the projection consumes the event.
    journal: Arc<MemoryEventJournal>,
    /// Projection store containing the aggregate count and checkpoint.
    projections: Arc<MemoryProjectionStore<usize>>,
}

impl HasEventJournal for EventEnvironment {
    /// Uses the in-memory journal for the fixture's append and read operations.
    type Journal = MemoryEventJournal;
    /// Shares the same journal with the event projection.
    fn event_journal(&self) -> Arc<Self::Journal> {
        Arc::clone(&self.journal)
    }
}

impl HasAtomicProjectionStore<usize> for EventEnvironment {
    /// Uses the in-memory atomic store for the count projection.
    type Store = MemoryProjectionStore<usize>;
    /// Shares the store used to publish the projection snapshot.
    fn atomic_projection_store(&self) -> Arc<Self::Store> {
        Arc::clone(&self.projections)
    }
}

/// Appends one event, reads its journal page, and advances its count projection.
fn eventlog(namespace: &KeyNamespace<Domain>) -> Result<(), String> {
    let journal = Arc::new(MemoryEventJournal::new(MemoryJournalCapacity {
        streams: NonZeroUsize::MIN,
        entries_per_stream: NonZeroUsize::MIN,
        tombstones_per_stream: NonZeroUsize::MIN,
    }));
    let environment = Arc::new(EventEnvironment {
        journal: Arc::clone(&journal),
        projections: Arc::new(MemoryProjectionStore::new(NonZeroUsize::MIN)),
    });
    let stream = JournalStream {
        journal: EventJournalId::from_stable(key(namespace, "journal")?),
        aggregate: AggregateId::from_stable(key(namespace, "aggregate")?),
    };
    let group = EventGroupId::new("orders").map_err(|error| format!("event group: {error:?}"))?;
    let tag = EventTag::new("placed").map_err(|error| format!("event tag: {error:?}"))?;
    let version = EventVersion::new(NonZeroU32::MIN);
    let event = EventEnvelope {
        journal: stream.journal.clone(),
        aggregate: stream.aggregate.clone(),
        id: EventId::from_stable(key(namespace, "event")?),
        group: group.clone(),
        tag: tag.clone(),
        version,
        payload: Arc::from(&b"placed"[..]),
        outcome: None,
        occurred_at: UtcMillis::new(0),
    };
    assert!(matches!(
        success(drive(
            journal
                .append(event, JournalCursor::new(0))
                .run(Arc::new(()))
        ))?,
        AppendReceipt::Decided(AppendDecision::Committed(_))
    ));
    let read = success(drive(
        journal
            .read(stream.clone(), JournalCursor::new(0), NonZeroUsize::MIN)
            .run(Arc::new(())),
    ))?;
    assert!(matches!(read, JournalReadOutcome::Complete(page) if page.entries.len() == 1));
    let projection = projection! { key: ProjectionKey {
        id: ProjectionId::from_stable(key(namespace, "projection")?),
        stream,
    }, version: ProjectionVersion::new(NonZeroU32::MIN), accepted: BTreeMap::from([((group, tag), version)]), initial: || 0_usize, fold: |count, _| Ok::<usize, ()>(count + 1),  };
    assert!(matches!(
        success(drive(projection.advance(NonZeroUsize::MIN).run(environment)))?,
        ProjectionAdvance::Advanced { snapshot, .. } if *snapshot.state == 1
    ));
    Ok(())
}

/// Environment exposing the domain used by the transaction cases.
struct TransactionEnvironment(/** Shared domain retained for atomic execution. */ Arc<TransactionDomain>);

impl HasTransactionDomain for TransactionEnvironment {
    /// Shares the domain used to construct the fixture references.
    fn transaction_domain(&self) -> Arc<TransactionDomain> {
        Arc::clone(&self.0)
    }
}

/// Atomically modifies a reference and reads back the committed value.
fn transactional() -> Result<(), String> {
    let domain = Arc::new(TransactionDomain::new(NonZeroUsize::MIN));
    let reference = domain
        .reference(41_i64)
        .map_err(|error| format!("transaction reference: {error:?}"))?;
    let environment = Arc::new(TransactionEnvironment(domain));
    let policy = TransactionPolicy {
        max_conflicts: NonZeroUsize::MIN,
    };
    success(drive(
        {
            let transaction: effect::transactional::Transaction<(), &'static str> = transaction! {
                modify; reference: reference, modify: |value| Ok((value + 1, ())),
            };
            transaction
        }
        .atomically(policy)
        .run(Arc::clone(&environment)),
    ))?;
    let value = success(drive(
        reference
            .read::<&'static str>()
            .atomically(policy)
            .run(environment),
    ))?;
    assert_eq!(*value, 42);
    Ok(())
}

/// Subscribes to a transactional source and observes the committed update after the initial state.
fn transaction_reactivity_bridge() -> Result<(), String> {
    let domain = Arc::new(TransactionDomain::new(NonZeroUsize::MIN));
    let source = TxSubscriptionRef::new(&domain, 41_i64)
        .map_err(|error| format!("transactional source: {error:?}"))?;
    let environment = Arc::new(TransactionEnvironment(domain));
    let (initial, subscription) = success(drive(source.subscribe().run(Arc::clone(&environment))))?;
    assert_eq!(*initial, 41);
    let policy = TransactionPolicy {
        max_conflicts: NonZeroUsize::MIN,
    };
    success(drive(
        source
            .set::<&'static str>(Arc::new(42))
            .atomically(policy)
            .run(Arc::clone(&environment)),
    ))?;
    let change = success(drive(subscription.next().run(environment)))?;
    assert_eq!(*change, 42);
    assert!(subscription.dispose());
    Ok(())
}

/// Checks process-root accounting, capacity refusal, and shared child backing lifetime.
fn verify_child_backing(
    root: &effect::memory::Memory<'static>,
    backing: &'static effect::memory::RegionAllocator<'static>,
) -> Result<(), effect::memory::MemoryError> {
    use effect::memory::{Bytes, MemoryError, MemoryPlan, Partition, RegionId};
    let process = RegionId::named("program.process");
    let region = RegionId::named("fixture-child");
    let before = root.usage(process)?;
    let bytes = Bytes::new(64 * 1024);
    let child = MemoryPlan::new(bytes, &[Partition { id: region, capacity: bytes }])?
        .metadata(region)?
        .prepare_in(backing)?;
    let occupied = root.usage(process)?;
    assert!(occupied.active_backing > before.active_backing);
    assert_eq!(occupied.active_allocations, before.active_allocations + 1);
    let too_large = before.committed;
    assert!(matches!(
        MemoryPlan::new(too_large, &[Partition { id: region, capacity: too_large }])?
            .metadata(region)?
            .prepare_in(backing),
        Err(MemoryError::BackingAllocationFailed)
    ));
    let child_owner = child.allocator(region)?;
    drop(child);
    assert_eq!(root.usage(process)?.active_backing, occupied.active_backing);
    drop(child_owner);
    assert_eq!(root.usage(process)?.active_backing, before.active_backing);
    Ok(())
}

/// Activates process memory, runs the capability scenarios, and writes the requested campaign report.
fn main() -> Result<(), String> {
    let root = PROCESS_ALLOCATOR
        .activate_process_root(PROGRAM_MEMORY_BYTES)
        .map_err(|error| format!("process memory: {error}"))?;
    let backing = PROCESS_ALLOCATOR
        .active_region_allocator()
        .ok_or("process memory was not activated")?;
    verify_child_backing(&root, backing)
        .map_err(|error| format!("process child backing: {error}"))?;
    let mut arguments = std::env::args_os().skip(1);
    if let Some(flag) = arguments.next() {
        assert_eq!(flag, "--campaign-config", "unknown consumer argument");
        let path = arguments.next().ok_or("campaign configuration path")?;
        assert!(arguments.next().is_none(), "unexpected consumer argument");
        std::fs::read(path).map_err(|error| format!("campaign configuration: {error}"))?;
    }
    let namespace =
        KeyNamespace::<Domain>::new("campaign").map_err(|error| format!("namespace: {error:?}"))?;
    schema_and_persistence()?;
    rpc()?;
    reactivity(&namespace)?;
    cluster(&namespace, backing)?;
    workflow(&namespace)?;
    eventlog(&namespace)?;
    transactional()?;
    transaction_reactivity_bridge()?;
    supplied_runtime_capabilities(backing)?;
    if let Some(path) = std::env::var_os("EFFECT_CAMPAIGN_REPORT") {
        std::fs::write(
            path,
            r#"{"campaign":"consumer_independent","families":{"schema":1,"persistence":1,"rpc":1,"reactivity":1,"cluster":1,"workflow":1,"eventlog":1,"transaction":1},"bridges":{"INT01":1,"INT02":1,"INT03":1,"INT04":1,"INT05":1}}"#,
        )
        .map_err(|error| format!("consumer coverage report: {error}"))?;
    }
    Ok(())
}

/// Explicit memory budget activated for the capability campaign.
const PROGRAM_MEMORY_BYTES: effect::memory::Bytes = effect::memory::Bytes::new(64 * 1024 * 1024);
/// Fixed preactivation storage for the process allocator.
static BOOTSTRAP: effect::memory::StaticBootstrap<{ 256 * 1024 }> =
    effect::memory::StaticBootstrap::new();

#[global_allocator]
/// Installs the process allocator that activates the campaign's selected root memory.
static PROCESS_ALLOCATOR: effect::memory::ProgramAllocator =
    effect::memory::ProgramAllocator::with_bootstrap(&BOOTSTRAP);
