use effect::cluster::{
    AcceptancePolicy, AcceptedRequest, ActivationId, ActivationOutcome, ClaimOptions,
    ClusterActivationStore, ClusterAddress, ClusterEntityId, ClusterEntityType, ClusterExecutor,
    ClusterMessageStore, ClusterOwner, ClusterRequestId, ClusterRunOutcome, ClusterRunner,
    ClusterRunnerError, ClusterShardId, ClusterStoreError, ClusterWorkflowEngine,
    ClusterWorkflowError, HasClusterExecutor, HasClusterMessageStore, MemoryClusterMessageStore,
    MessageAcceptance, PayloadConflictPolicy, PreparedClusterStoreError, ReplyKind, SavedReply,
    StoreCompletion,
};
use effect::workflow::{
    HasWorkflowEngine, MemoryWorkflowEngine, WorkflowCommand, WorkflowDefinitionId, WorkflowEngine,
    WorkflowEngineError, WorkflowHandle, WorkflowRegistration, WorkflowReply, WorkflowRunId,
    WorkflowStatus, WorkflowVersion,
};
use effect::{
    Effect, Exit, HasCpuExecutor, HasTaskSpawner, HasWallClock, KeyDomain, KeyNamespace,
    KeySegment, StableKey, TestWallClock, UtcMillis,
};
use effect::{
    effect, effect_cpu, effect_map_error, effect_provide_some, effect_sync, effect_try_sync,
};
use std::marker::PhantomData;
use std::num::{NonZeroU32, NonZeroUsize};
use std::sync::{
    Arc,
    atomic::{AtomicBool, AtomicUsize, Ordering},
};
use std::time::Duration;
use crate::provider_program::scope_memory;

/// Key domain isolating this fixture's workflow and cluster identities.
struct Domain;

impl KeyDomain for Domain {
    /// Domain tag included in each stable takeover key.
    const TAG: &'static str = "provider-cluster-workflow-takeover";
}

/// Creates a stable single-segment key in the fixture's domain.
fn key(
    namespace: &KeyNamespace<Domain>,
    part: &'static str,
) -> Result<StableKey<Domain>, effect::KeyError> {
    StableKey::new(namespace, [KeySegment::Text(part.into())])
}

/// Combines the consumer's runtime providers with deterministic takeover state.
struct Environment<R> {
    /// Original environment providing the task, CPU, and workflow capabilities.
    base: Arc<R>,
    /// Shared cluster state where the fixture changes the activation owner.
    store: Arc<MemoryClusterMessageStore>,
    /// Executor that performs a takeover before the first successful reply.
    executor: Arc<TakeoverExecutor<R>>,
    /// Fixture-controlled time used for activation and claim expiry.
    clock: TestWallClock,
    /// Prepared frames for typed workflow replies.
    workflow_replies: effect::memory::FramePool<'static>,
}

impl<R> effect::workflow::HasWorkflowReplyStorage for Environment<R> {
    /// Provides the regional storage used to retain workflow replies.
    fn workflow_reply_storage(&self) -> &effect::memory::FramePool<'static> {
        &self.workflow_replies
    }
}

impl<R: HasTaskSpawner> HasTaskSpawner for Environment<R> {
    /// Uses the task provider selected by the consumer.
    type Tasks = R::Tasks;
    /// Delegates task spawning to the original environment.
    fn task_spawner(&self) -> &Self::Tasks {
        self.base.task_spawner()
    }
}

impl<R: HasCpuExecutor> HasCpuExecutor for Environment<R> {
    /// Uses the CPU provider selected by the consumer.
    type Executor = R::Executor;
    /// Delegates CPU scheduling to the original environment.
    fn cpu_executor(&self) -> &Self::Executor {
        self.base.cpu_executor()
    }
}

impl<R> HasWallClock for Environment<R> {
    /// Uses the clock controlled by the takeover fixture.
    type Clock = TestWallClock;
    /// Returns the clock through which the fixture advances lease time.
    fn wall_clock(&self) -> &Self::Clock {
        &self.clock
    }
}

impl<R> HasClusterMessageStore for Environment<R> {
    /// Uses the in-memory store shared with the takeover executor.
    type Store = MemoryClusterMessageStore;
    /// Shares the same message store between the runner and the executor.
    fn cluster_message_store(&self) -> Arc<Self::Store> {
        Arc::clone(&self.store)
    }
}

impl<R> HasWorkflowEngine for Environment<R>
where
    R: HasWorkflowEngine<Engine = MemoryWorkflowEngine>,
{
    /// Uses the consumer's in-memory workflow engine.
    type Engine = MemoryWorkflowEngine;
    /// Shares the workflow engine from the base environment.
    fn workflow_engine(&self) -> Arc<Self::Engine> {
        self.base.workflow_engine()
    }
}

impl<R> HasClusterExecutor for Environment<R>
where
    R: HasTaskSpawner
        + HasCpuExecutor
        + HasWorkflowEngine<Engine = MemoryWorkflowEngine>
        + Send
        + Sync
        + 'static,
{
    /// Uses the executor that can replace the active cluster owner.
    type Executor = TakeoverExecutor<R>;
    /// Shares the executor across delivery attempts.
    fn cluster_executor(&self) -> Arc<Self::Executor> {
        Arc::clone(&self.executor)
    }
}

#[derive(Debug)]
/// Typed errors for the takeover executor's store and workflow steps.
enum ExecutionError {
    /// The workflow command failed.
    Workflow(
        /** Error from the in-memory workflow engine or its cluster adapter. */
        ClusterWorkflowError<WorkflowEngineError>,
    ),
    /// The activation update failed.
    Store(/** Error returned by the cluster message store. */ ClusterStoreError),
    /// The workflow start returned a reply other than a ready snapshot.
    UnexpectedWorkflowReply,
    /// The old owner was already gone or activating its replacement failed.
    UnexpectedActivation,
}

impl std::fmt::Display for ExecutionError {
    /// Labels the provider that failed or describes the violated fixture expectation.
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Workflow(error) => write!(formatter, "workflow: {error:?}"),
            Self::Store(error) => write!(formatter, "cluster store: {error:?}"),
            Self::UnexpectedWorkflowReply => formatter.write_str("unexpected workflow reply"),
            Self::UnexpectedActivation => formatter.write_str("unexpected activation"),
        }
    }
}

/// Cluster executor that attempts a controlled ownership change on its first delivery.
struct TakeoverExecutor<R> {
    /// Store in which the old owner is abandoned and the replacement activated.
    store: Arc<MemoryClusterMessageStore>,
    /// Activation owner that the first delivery displaces.
    old_owner: ClusterOwner,
    /// Identifier of the activation that supersedes the old owner.
    replacement: ActivationId,
    /// Workflow identity dispatched on each delivery.
    handle: WorkflowHandle,
    /// Selects exactly one execution to perform the takeover.
    first: AtomicBool,
    /// Counts the successful reply work executed by the CPU provider.
    executions: Arc<AtomicUsize>,
    /// Associates the executor with its base environment type without retaining one.
    _environment: PhantomData<fn() -> R>,
}

/// Runs the reply through the CPU provider and records that it executed.
fn finish_reply<R>(
    payload: Arc<[u8]>,
    executions: Arc<AtomicUsize>,
) -> Effect<SavedReply, ExecutionError, Environment<R>>
where
    R: HasCpuExecutor + Send + Sync + 'static,
{
    effect_cpu! { once; body: move |_| {
        executions.fetch_add(1, Ordering::AcqRel);
        SavedReply {
            kind: ReplyKind::Success,
            payload,
        }
    }, }
}

/// Abandons the old owner and activates its replacement at the fixture's selected times.
fn change_owner<R>(
    store: &Arc<MemoryClusterMessageStore>,
    old_owner: ClusterOwner,
    address: ClusterAddress,
    replacement: ActivationId,
) -> Effect<(), ExecutionError, Environment<R>>
where
    R: Send + Sync + 'static,
{
    let activating = Arc::clone(store);
    effect! {
    bind;
    program: effect_provide_some! { program: effect_map_error! { program: store
           .abandon(old_owner, UtcMillis::new(2)), map: ExecutionError::Store, }, project: |_: &Environment<R>| (), },
    body: move |abandoned| {
               if !abandoned {
                   return effect_try_sync! { body: { let __dsl_error = || ExecutionError::UnexpectedActivation; move || Err(__dsl_error()) }, on_error: ::core::convert::identity, };
               }
               effect! {
    bind;
    program: effect_provide_some! { program: effect_map_error! { program: activating
                   .activate(
                       address.clone(),
                       replacement.clone(),
                       UtcMillis::new(2),
                       UtcMillis::new(4),
                   ), map: ExecutionError::Store, }, project: |_: &Environment<R>| (), },
    body: |activation| {
                       if matches!(activation, ActivationOutcome::Activated { .. }) {
                           effect_sync! { body: || (), }
                       } else {
                           effect_try_sync! { body: { let __dsl_error = || ExecutionError::UnexpectedActivation; move || Err(__dsl_error()) }, on_error: ::core::convert::identity, }
                       }
                   },
    }
           },
    }
}

impl<R> ClusterExecutor<Environment<R>> for TakeoverExecutor<R>
where
    R: HasTaskSpawner
        + HasCpuExecutor
        + HasWorkflowEngine<Engine = MemoryWorkflowEngine>
        + Send
        + Sync
        + 'static,
{
    /// Reports the underlying workflow and store failures or an unexpected scenario result.
    type Error = ExecutionError;

    /// Starts the workflow, changes ownership on the first delivery, and prepares the echo reply.
    fn execute(
        &self,
        address: ClusterAddress,
        payload: effect::memory::BufferView<'static>,
    ) -> Effect<SavedReply, Self::Error, Environment<R>> {
        let payload: Arc<[u8]> = Arc::from(payload.as_ref());
        let takeover = self.first.swap(false, Ordering::AcqRel);
        let store = Arc::clone(&self.store);
        let old_owner = self.old_owner.clone();
        let replacement = self.replacement.clone();
        let handle = self.handle.clone();
        let executions = Arc::clone(&self.executions);
        effect! {
        bind;
        program: effect_map_error! { program: ClusterWorkflowEngine::dispatch::<Environment<R>>(WorkflowCommand::Start {
                   handle,
                   input: Arc::from(&b"workflow-input"[..]),
               }), map: ExecutionError::Workflow, },
        body: move |started| {
                   if !matches!(started, WorkflowReply::Snapshot(Some(snapshot))
                       if snapshot.status == WorkflowStatus::Ready)
                   {
                       return effect_try_sync! { body: { let __dsl_error = || ExecutionError::UnexpectedWorkflowReply; move || Err(__dsl_error()) }, on_error: ::core::convert::identity, };
                   }
                   if takeover {
                       let payload = Arc::clone(&payload);
                       let executions = Arc::clone(&executions);
                       effect! {
        bind;
        program: change_owner::<R>(
                           &store,
                           old_owner.clone(),
                           address.clone(),
                           replacement.clone(),
                       ),
        body: move |()| finish_reply::<R>(Arc::clone(&payload), Arc::clone(&executions)),
        }
                   } else {
                       finish_reply::<R>(Arc::clone(&payload), Arc::clone(&executions))
                   }
               },
        }
    }
}

/// Combines the prepared store, takeover executor, and infallible clock error channels.
type RunnerError = ClusterRunnerError<
    effect::cluster::PreparedClusterStoreError,
    ExecutionError,
    std::convert::Infallible,
>;

/// Fixture keys, workflow handle, and cluster identity prepared for takeover execution.
struct TakeoverIds {
    /// Workflow run identifier.
    run: WorkflowRunId,
    /// Workflow handle dispatched on delivery.
    handle: WorkflowHandle,
    /// Cluster address owning the workflow activation.
    address: ClusterAddress,
    /// Initial accepted request identifier.
    request: ClusterRequestId,
    /// Initial activation identifier.
    old_key: StableKey<Domain>,
    /// Replacement activation identifier.
    new_key: StableKey<Domain>,
}

/// Builds the stable workflow and cluster identities for the takeover scenario.
fn takeover_ids() -> Option<TakeoverIds> {
    let namespace = KeyNamespace::<Domain>::new("handoff").ok()?;
    let run_key = key(&namespace, "run").ok()?;
    let shard_key = key(&namespace, "shard").ok()?;
    let request_key = key(&namespace, "request").ok()?;
    let old_key = key(&namespace, "old").ok()?;
    let new_key = key(&namespace, "new").ok()?;
    let definition = WorkflowDefinitionId::new("provider-handoff-workflow").ok()?;
    let entity_type = ClusterEntityType::new("provider-workflow").ok()?;
    let run = WorkflowRunId::from_stable(run_key.clone());
    let handle = WorkflowHandle {
        run: run.clone(),
        definition,
        version: WorkflowVersion::new(NonZeroU32::MIN),
    };
    let address = ClusterAddress {
        entity_type,
        entity: ClusterEntityId::from_stable(run_key),
        shard: ClusterShardId::from_stable(shard_key),
    };
    Some(TakeoverIds {
        run,
        handle,
        address,
        request: ClusterRequestId::from_stable(request_key),
        old_key,
        new_key,
    })
}

/// Allocates the prepared cluster store and workflow reply frame pool.
fn prepare_takeover_store(
    backing: &'static effect::memory::RegionAllocator<'static>,
) -> Result<
    (
        Arc<MemoryClusterMessageStore>,
        effect::memory::FramePool<'static>,
    ),
    effect::memory::MemoryError,
> {
    use effect::memory::{Bytes, MemoryPlan, Partition, RegionId};
    let capacity = effect::cluster::PreparedClusterStoreCapacity {
        activation: effect::cluster::PreparedClusterActivationCapacity {
            addresses: NonZeroUsize::MIN,
            identity_bytes_per_address: Bytes::new(1024),
        },
        records: NonZeroUsize::MIN,
        chunks_per_record: NonZeroUsize::MIN,
        observers_per_record: NonZeroUsize::MIN,
        identity_bytes_per_record: Bytes::new(1024),
        identity_bytes_per_observer: Bytes::new(256),
        payloads: NonZeroUsize::MIN.saturating_mul(NonZeroUsize::MIN.saturating_add(7)),
        bytes_per_payload: Bytes::new(4096),
        snapshots: NonZeroUsize::MIN.saturating_add(3),
        records_per_page: NonZeroUsize::MIN,
    };
    let region = RegionId::named("cluster-takeover");
    let bytes = capacity
        .storage_bytes()?
        .checked_add(Bytes::new(64 * 1024))?;
    let memory = MemoryPlan::new(
        bytes,
        &[Partition {
            id: region,
            capacity: bytes,
        }],
    )?
    .metadata(region)?
    .prepare_in(backing)?;
    let workflow_replies = memory.frames(
        region,
        8,
        std::alloc::Layout::new::<effect::workflow::WorkflowSnapshot>(),
    )?;
    effect::cluster! { memory: &memory, region: region, store_capacity: capacity, }
        .map(|store| (Arc::new(store), workflow_replies))
}

/// Accepts the initial request and activates the first owner.
async fn seed_takeover_store(
    store: &MemoryClusterMessageStore,
    ids: &TakeoverIds,
) -> Option<ClusterOwner> {
    let accepted = store
        .accept(AcceptedRequest {
            address: ids.address.clone(),
            id: ids.request.clone(),
            payload: Arc::from(&b"start"[..]),
            idempotency_key: None,
            accepted_at: UtcMillis::new(1),
            policy: AcceptancePolicy {
                dedup_retention: Duration::ZERO,
                reply_retention: Duration::ZERO,
                payload_conflict: PayloadConflictPolicy::Reject,
                maximum_attempts: NonZeroU32::MIN.saturating_add(1),
            },
        })
        .run(Arc::new(()))
        .await;
    if !matches!(accepted, Exit::Success(MessageAcceptance::Accepted { .. })) {
        return None;
    }
    let initial = store
        .activate(
            ids.address.clone(),
            ActivationId::from_stable(ids.old_key.clone()),
            UtcMillis::new(1),
            UtcMillis::new(3),
        )
        .run(Arc::new(()))
        .await;
    match initial {
        Exit::Success(ActivationOutcome::Activated { lease, .. }) => Some(lease.owner),
        Exit::Success(ActivationOutcome::AlreadyActive(_) | ActivationOutcome::Busy(_))
        | Exit::Fail(_)
        | Exit::Die(_)
        | Exit::Interrupted
        | Exit::FinalizationFailed(_) => None,
    }
}

/// Runs one cluster runner claim/execute cycle against the takeover environment.
async fn run_takeover_once<R>(
    storage: &effect::EffectConstruction<Environment<R>, RunnerError>,
    execution: &effect::PreparedScopedExecution<RunnerError>,
    environment: &Arc<Environment<R>>,
    frames: effect::memory::RunFrames,
    owner: ClusterOwner,
    now_millis: i64,
) -> Exit<Vec<Result<ClusterRunOutcome, RunnerError>>, RunnerError>
where
    R: HasTaskSpawner
        + HasCpuExecutor
        + HasWorkflowEngine<Engine = MemoryWorkflowEngine>
        + Send
        + Sync
        + 'static,
{
    ClusterRunner::run_once::<
        Environment<R>,
        PreparedClusterStoreError,
        ExecutionError,
        std::convert::Infallible,
    >(
        storage,
        execution,
        ClaimOptions {
            owner,
            now: UtcMillis::new(now_millis),
            lease_until: UtcMillis::new(now_millis + 1),
            limit: NonZeroUsize::MIN,
        },
        NonZeroUsize::MIN,
    )
    .run_with_frames(Arc::clone(environment), frames)
    .await
}

/// Exercise workflow takeover through the supplied cluster and runtime capabilities.
pub async fn run<R>(
    base: Arc<R>,
    backing: &'static effect::memory::RegionAllocator<'static>,
) -> bool
where
    R: HasTaskSpawner
        + HasCpuExecutor
        + HasWorkflowEngine<Engine = MemoryWorkflowEngine>
        + Send
        + Sync
        + 'static,
{
    let Some(ids) = takeover_ids() else {
        return false;
    };
    let registration = WorkflowRegistration {
        id: ids.handle.definition.clone(),
        version: ids.handle.version,
        compatibility: Arc::from(&b"provider-v1"[..]),
    };
    if !matches!(
        base.workflow_engine()
            .register(registration)
            .run(Arc::new(()))
            .await,
        Exit::Success(())
    ) {
        return false;
    }
    let Ok((store, workflow_replies)) = prepare_takeover_store(backing) else {
        return false;
    };
    let Some(initial_owner) = seed_takeover_store(&store, &ids).await else {
        return false;
    };
    let executor = Arc::new(TakeoverExecutor {
        store: Arc::clone(&store),
        old_owner: initial_owner.clone(),
        replacement: ActivationId::from_stable(ids.new_key.clone()),
        handle: ids.handle,
        first: AtomicBool::new(true),
        executions: Arc::new(AtomicUsize::new(0)),
        _environment: PhantomData,
    });
    let environment = Arc::new(Environment {
        base,
        store: Arc::clone(&store),
        executor: Arc::clone(&executor),
        clock: TestWallClock::new(UtcMillis::new(1)),
        workflow_replies,
    });
    let Ok(memory) = scope_memory::ScopeMemory::<RunnerError>::prepare_in(8, 4, true, backing)
    else {
        return false;
    };
    let Ok(storage) = memory.construction(ClusterRunnerError::Memory) else {
        return false;
    };
    let Ok(first_frames) = memory.frames.try_clone() else {
        return false;
    };
    let first = run_takeover_once(
        &storage,
        &memory.execution,
        &environment,
        first_frames,
        initial_owner,
        1,
    )
    .await;
    if !matches!(first, Exit::Success(outcomes) if matches!(outcomes.as_slice(),
    [Err(RunnerError::UncertainCompletion {
        source: effect::cluster::PreparedClusterStoreError::Store(ClusterStoreError::WrongOwner), ..
    })])) {
        return false;
    }
    let committed = environment
        .workflow_engine()
        .inspect(ids.run)
        .run(Arc::new(()))
        .await;
    if !matches!(committed, Exit::Success(Some(snapshot))
        if snapshot.status == WorkflowStatus::Ready)
    {
        return false;
    }
    let replacement = store
        .inspect_activation(ids.address)
        .run(Arc::new(()))
        .await;
    let Exit::Success(Some(status)) = replacement else {
        return false;
    };
    environment.clock.set(UtcMillis::new(2));
    let second = run_takeover_once(
        &storage,
        &memory.execution,
        &environment,
        memory.frames,
        status.lease.owner,
        2,
    )
    .await;
    matches!(second, Exit::Success(outcomes) if matches!(outcomes.as_slice(),
    [Ok(ClusterRunOutcome {
        completion: StoreCompletion::Completed, ..
    })]))
        && executor.executions.load(Ordering::Acquire) == 2
}
