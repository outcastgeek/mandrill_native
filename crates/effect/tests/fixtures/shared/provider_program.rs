#[path = "../../support/rpc_memory.rs"]
/// Prepares the request, reply, and transport storage used by RPC fixtures.
mod rpc_memory;
#[path = "../../support/scope_memory.rs"]
#[allow(
    dead_code,
    reason = "the provider fixture selects only scope preparation and execution"
)]
/// Prepares reusable caller-owned memory for scope scenarios.
pub(crate) mod scope_memory;

use effect::StoredOutcome;
use effect::cluster::{
    AcceptancePolicy, AcceptedRequest, ActivationId, ActivationOutcome, ClaimOptions,
    ClusterActivationStore, ClusterAddress, ClusterDefinition, ClusterEntityId, ClusterEntityType,
    ClusterExecutor, ClusterMessageStore, ClusterRequestId, ClusterRunOutcome, ClusterRunner,
    ClusterRunnerError, ClusterShardId, HasClusterActivationStore, HasClusterExecutor,
    HasClusterMessageStore, MemoryClusterMessageStore, PayloadConflictPolicy,
    PreparedClusterStoreError, ReplyKind, SavedReply, StoreCompletion,
};
use effect::encoding::{BinaryIdentity, BinaryLimits, FrameDecoder, FrameParts, FramePolicy};
use effect::eventlog::{
    AggregateId, AtomicProjectionStore, EventCommitPolicy, EventEnvelope, EventGroupId, EventId,
    EventInvocation, EventJournal, EventJournalId, EventLog, EventObservation,
    EventObservationError, EventReplicator, EventRunError, EventRunOutcome, EventTag, EventVersion,
    HasAtomicProjectionStore, HasEventJournal, HasReplicaCursorStore, JournalCursor, JournalStream,
    MemoryEventJournal, MemoryJournalCapacity, MemoryProjectionStore, MemoryReplicaCursorStore,
    ProjectionAdvance, ProjectionId, ProjectionKey, ProjectionVersion, ReplicaCursorKey,
    ReplicaCursorStore, ReplicaExport, ReplicaId, ReplicaSync,
};
use effect::persistence::{
    HasKeyValueStore, HasPersistedQueueStore, KeyValueStore, MemoryPersistedQueueStore,
    PersistedQueueName, PersistenceError, QueueClaimOptions, QueueMessagePolicy, QueueOwner,
    QueueRecordState, QueueSettlement, RecordPolicy, RecordVersion, StoredLookup,
};
use effect::reactivity::{
    AtomError, AtomId, AtomRegistry, InvalidationError, InvalidationKey, InvalidationRegistry,
    RpcMutationAtom, RpcMutationError,
};
use effect::rpc::{
    InProcessRpcChannel, OperationId, RpcCallId, RpcClient, RpcEnvelope, RpcEnvelopeKind,
    RpcEnvelopePolicy, RpcServerError, RpcUnaryServer, RpcVersion,
};
use effect::transactional::{
    HasTransactionDomain, Transaction, TransactionError, TransactionPolicy, TxRef,
    TxSubscriptionError, TxSubscriptionRef,
};
use effect::workflow::{
    ActivityRunError, DurableDeferred, DurableQueueError, DurableQueueWorkerError,
    DurableSignalWait, HasWorkflowEngine, MemoryWorkflowEngine, WorkflowActivityId,
    WorkflowDefinitionId, WorkflowEngine, WorkflowHandle, WorkflowRegistration, WorkflowRunError,
    WorkflowRunId, WorkflowRunResult, WorkflowSignalId, WorkflowVersion,
};
use effect::{
    Cancellation, Codec, Defect, DuplicateFields, Effect, HasBlockingExecutor, HasCpuExecutor,
    HasTaskSpawner, JsonValue, OutcomeStatus, ParseLimits, ParsePolicy, PubSubOptions,
    PubSubOverflow, PubSubShutdown, ReplayPolicy, SchemaErrorMode, SchemaIssue, Scope,
    SubscriptionEvent, UnknownFields, json_i64,
};
use effect::{HasClock, HasWallClock, TestWallClock, WallClock};
use effect::{KeyDomain, KeyNamespace, KeySegment, StableKey, UtcMillis};
use effect::{
    activity, cluster, codec, durable_queue, effect, effect_all_concurrent, effect_blocking,
    effect_cpu, effect_die, effect_future, effect_map, effect_map_error, effect_scope, effect_sync,
    effect_try_sync, entity, entity_resource, event, persistable, persisted_queue, projection,
    reactive_derived, rpc_operation, rpc_protocol, schema, transaction, workflow,
};
use std::collections::BTreeMap;
use std::marker::PhantomData;
use std::num::NonZeroU32;
use std::num::NonZeroU64;
use std::num::NonZeroUsize;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Barrier};
use std::time::Duration;

/// The same provider-neutral program runs on both consumer and Tokio/Rayon environments.
///
/// The barrier requires the task and CPU callbacks to make independent progress.
///
/// # Errors
///
/// Returns an error if scope memory or construction preparation fails.
///
/// # Panics
///
/// Unwinds if the fixture capacity handler is unexpectedly invoked.
pub fn run<R>(
    backing: &'static effect::memory::RegionAllocator<'static>,
) -> Result<(Effect<usize, (), R>, effect::memory::RunFrames), String>
where
    R: HasTaskSpawner + HasCpuExecutor + HasBlockingExecutor + Send + Sync + 'static,
{
    let memory = scope_memory::ScopeMemory::<()>::prepare_in(4, 2, true, backing)
        .map_err(|error| format!("provider overlap scope: {error:?}"))?;
    let storage = memory
        .construction(|error| {
            std::panic::resume_unwind(Box::new(format!(
                "provider overlap storage refused: {error:?}"
            )))
        })
        .map_err(|error| format!("provider overlap construction: {error:?}"))?;
    let overlap = Arc::new(Barrier::new(2));
    let task_overlap = Arc::clone(&overlap);
    let task = {
        let __dsl_program: Effect<usize, (), R> = effect_sync! { once; body: move || {
            task_overlap.wait();
            20
        }, };
        __dsl_program
    };
    let cpu = {
        let __dsl_program: Effect<usize, (), R> = effect_cpu! { once; body: move |_| {
            overlap.wait();
            21
        }, };
        __dsl_program
    };
    let program = effect! {
    bind;
    program: effect_all_concurrent! { storage: &storage, execution: &memory.execution,
        concurrency: NonZeroUsize::MIN.saturating_add(1), items: vec![task, cpu], },
    body: |values| {
               { let __dsl_program: Effect < usize , () , R > = effect_blocking! { once; body: move |_| values.into_iter().sum::<usize>() + 1, }; __dsl_program }
           },
    };
    Ok((program, memory.frames))
}

/// Construct a scoped provider scenario that cancels its child and awaits retirement.
///
/// # Errors
///
/// Returns an error if scope memory or construction preparation fails.
///
/// # Panics
///
/// Unwinds if the fixture capacity handler is unexpectedly invoked.
pub fn cancel_and_join<R>(
    backing: &'static effect::memory::RegionAllocator<'static>,
) -> Result<(Effect<bool, (), R>, effect::memory::RunFrames), String>
where
    R: HasTaskSpawner + Send + Sync + 'static,
{
    let memory = scope_memory::ScopeMemory::<()>::prepare_in(4, 2, true, backing)
        .map_err(|error| format!("provider cancellation scope: {error:?}"))?;
    let storage = memory
        .construction(|error| {
            std::panic::resume_unwind(Box::new(format!(
                "provider cancellation storage refused: {error:?}"
            )))
        })
        .map_err(|error| format!("provider cancellation construction: {error:?}"))?;
    let program = effect_scope! {
    storage: &storage, execution: &memory.execution,
    body: |scope| {
            let entered = match Cancellation::try_new() {
                Ok(entered) => entered,
                Err(error) => return effect_die! { defect: Defect::from(error), },
            };
            let witness = match entered.try_clone() {
                Ok(witness) => witness,
                Err(error) => return effect_die! { defect: Defect::from(error), },
            };
            let child = { let __dsl_program: Effect < () , () , R > = effect_future! { exit_with_context; body: move |_: Arc<R>, native: effect::NativeContext| {
                let witness = witness.try_clone();
                async move {
                    let witness = match witness {
                        Ok(witness) => witness,
                        Err(error) => return effect::Exit::Die(Defect::from(error)),
                    };
                    let token = match native.cancellation() {
                        Ok(token) => token,
                        Err(error) => return effect::Exit::Die(Defect::from(error)),
                    };
                    let _ = witness.request();
                    if let Err(error) = token.cancelled().await {
                        return effect::Exit::Die(Defect::from(error));
                    }
                    effect::Exit::Success(())
                }
            }, }; __dsl_program };
            effect! {
     bind;
     program: scope.fork(child),
     body: move |fiber| {
                let entered = match entered.try_clone() {
                    Ok(entered) => entered,
                    Err(error) => return effect_die! { defect: Defect::from(error), },
                };
                effect! {
     bind;
     program: { let __dsl_program: Effect < () , () , R > = effect_future! { exit_with_context; body: move |_: Arc<R>, _| {
                    let entered = entered.try_clone();
                    async move {
                        let entered = match entered {
                            Ok(entered) => entered,
                            Err(error) => return effect::Exit::Die(Defect::from(error)),
                        };
                        if let Err(error) = entered.cancelled().await {
                            return effect::Exit::Die(Defect::from(error));
                        }
                        effect::Exit::Success(())
                    }
                }, }; __dsl_program },
     body: move |()| {
                    effect_map! { program: fiber
                        .interrupt_shared(), map: |exit| exit.status() == OutcomeStatus::Interrupted, }
                },
     }
            },
     }
        },
    };
    Ok((program, memory.frames))
}

/// Construct a typed RPC scenario dispatching its handler through the selected CPU provider.
pub fn rpc_cpu<R>(
    limits: ParseLimits,
    frame: FramePolicy,
) -> Effect<FrameParts, RpcServerError<i64>, R>
where
    R: HasCpuExecutor + Send + Sync + 'static,
{
    let program = (|| -> Result<_, String> {
        let operation_id = OperationId::new("provider-rpc-increment")
            .map_err(|error| format!("operation: {error:?}"))?;
        let operation = rpc_operation! {
            id: operation_id,
            version: RpcVersion::new(NonZeroU32::MIN),
            request: json_i64(), success: json_i64(), error: json_i64(), limits: limits,
        };
        let policy = RpcEnvelopePolicy {
            frame,
            json: limits,
        };
        let handler = rpc_operation! { operation: operation.clone(), handler: |request| {
            { let __dsl_program: Effect < i64 , i64 , R > = effect_cpu! { once; body: move |_| request + 1, }; __dsl_program }
        }, };
        let envelope = RpcEnvelope {
            operation: operation.spec().id.clone(),
            version: operation.spec().version,
            call: RpcCallId::new("provider-rpc-call")
                .map_err(|error| format!("call: {error:?}"))?,
            kind: RpcEnvelopeKind::Request,
            sequence: None,
            payload: JsonValue::from(41),
            metadata: BTreeMap::default(),
        };
        let request = envelope
            .encode(policy)
            .map_err(|error| format!("envelope: {error:?}"))?
            .into_bytes()
            .map_err(|error| format!("frame: {error:?}"))?;
        Ok(RpcUnaryServer::new(handler, policy).handle(request))
    })();
    match program {
        Ok(program) => program,
        Err(error) => effect_die! { defect: Defect::new(error), },
    }
}

/// Construct a schema codec scenario using the selected CPU provider.
pub fn schema_cpu<R>() -> Effect<i64, SchemaIssue, R>
where
    R: HasCpuExecutor + Send + Sync + 'static,
{
    let program = (|| -> Result<_, String> {
        /// Schema fixture record produced by CPU decoding.
        struct Record {
            /// Decoded integer field used as the program's output.
            value: i64,
        }
        let policy = ParsePolicy {
            limits: rpc_limits(),
            errors: SchemaErrorMode::First,
            unknown_fields: UnknownFields::Reject,
            duplicate_fields: DuplicateFields::Reject,
        };
        let record = schema! {
            struct Record { value: json_i64() } policy: policy
        }
        .map_err(|error| format!("schema definition: {error:?}"))?;
        let encoded = record
            .encode_ref(&Record { value: 42 })
            .map_err(|error| format!("schema encoding: {error:?}"))?;
        let decoded = record
            .decode_ref(&encoded)
            .map_err(|error| format!("schema decoding: {error:?}"))?;
        if decoded.value != 42 {
            return Err(format!(
                "schema decoding expected 42, got {}",
                decoded.value
            ));
        }
        let codec = {
            let __dsl_program: Codec<i64, JsonValue, R, R> = codec! { decode: |encoded| {
                           effect! {
            bind;
            program: { let __dsl_program: Effect < Result < i64 , SchemaIssue > , SchemaIssue , R > = effect_cpu! { once; body: move |_| {
                               json_i64().decode_ref(&encoded)
                           }, }; __dsl_program },
            body: |value| effect_try_sync! { once; body: move || value, on_error: ::core::convert::identity, },
            }
                       }, encode: |value| {
                           effect! {
            bind;
            program: { let __dsl_program: Effect < Result < JsonValue , SchemaIssue > , SchemaIssue , R > = effect_cpu! { once; body: move |_| {
                               json_i64().encode_ref(&value)
                           }, }; __dsl_program },
            body: |value| effect_try_sync! { once; body: move || value, on_error: ::core::convert::identity, },
            }
                       }, };
            __dsl_program
        };
        Ok(codec.as_effect_schema().decode_once(JsonValue::from(42)))
    })();
    match program {
        Ok(program) => program,
        Err(error) => effect_die! { defect: Defect::new(error), },
    }
}

#[must_use]
/// Return the explicit representation limits used by the provider RPC fixture.
pub const fn rpc_limits() -> ParseLimits {
    ParseLimits {
        bytes: NonZeroUsize::MAX,
        depth: NonZeroUsize::MAX,
        nodes: NonZeroUsize::MAX,
        collection: NonZeroUsize::MAX,
        issues: NonZeroUsize::MAX,
    }
}

#[must_use]
/// Return the explicit framing policy used by the provider RPC fixture.
pub const fn rpc_frame() -> FramePolicy {
    FramePolicy {
        maximum_payload: NonZeroUsize::MAX,
    }
}

/// Decode the framed RPC response and verify the expected fixture result.
///
/// # Errors
///
/// Returns an error if framing, decoding, frame count, response kind, or payload mismatches.
pub fn assert_rpc_response(
    response: FrameParts,
    limits: ParseLimits,
    frame: FramePolicy,
) -> Result<(), String> {
    let policy = RpcEnvelopePolicy {
        frame,
        json: limits,
    };
    let bytes = response
        .into_bytes()
        .map_err(|error| format!("response bytes: {error:?}"))?;
    let mut decoder = FrameDecoder::new(frame);
    let frames = decoder
        .push(&bytes)
        .map_err(|error| format!("response frame: {error:?}"))?;
    decoder
        .finish()
        .map_err(|error| format!("response completion: {error:?}"))?;
    if frames.len() != 1 {
        return Err(format!("expected 1 response frame, got {}", frames.len()));
    }
    let frame = frames.first().ok_or("missing response frame")?;
    let envelope = RpcEnvelope::decode(frame, policy)
        .map_err(|error| format!("response envelope: {error:?}"))?;
    if envelope.kind != RpcEnvelopeKind::Success {
        return Err(format!("unexpected response kind: {:?}", envelope.kind));
    }
    if envelope.payload != 42 {
        return Err(format!(
            "unexpected response payload: {:?}",
            envelope.payload
        ));
    }
    Ok(())
}

/// Key domain isolating provider exercise identities from other fixtures.
struct ProviderDomain;

impl KeyDomain for ProviderDomain {
    /// Domain tag attached to the provider fixture's stable keys.
    const TAG: &'static str = "provider-exercise";
}

/// Constructs a single-segment event key and names its value on failure.
fn event_key(
    namespace: &KeyNamespace<ProviderDomain>,
    value: &'static str,
) -> Result<StableKey<ProviderDomain>, String> {
    StableKey::new(namespace, [KeySegment::Text(value.into())])
        .map_err(|error| format!("{value} key: {error:?}"))
}

/// Combines the selected event journal's error with the fixture handler error.
type EventCpuError<R> = EventRunError<<<R as HasEventJournal>::Journal as EventJournal>::Error, ()>;

/// Construct an event-handling scenario that runs work on the selected CPU provider.
pub fn event_cpu<R>(limits: BinaryLimits) -> Effect<EventRunOutcome<i64, i64>, EventCpuError<R>, R>
where
    R: HasEventJournal + HasCpuExecutor + Send + Sync + 'static,
{
    let program = (|| -> Result<_, String> {
        let namespace = KeyNamespace::<ProviderDomain>::new("events")
            .map_err(|error| format!("event namespace: {error:?}"))?;
        let identity = |name| {
            BinaryIdentity::new(name, NonZeroU64::MIN)
                .map_err(|error| format!("binary identity: {error:?}"))
        };
        let group =
            EventGroupId::new("provider-events").map_err(|error| format!("group: {error:?}"))?;
        let tag = EventTag::new("incremented").map_err(|error| format!("tag: {error:?}"))?;
        let payload_identity = identity("provider-payload")?;
        let success_identity = identity("provider-success")?;
        let error_identity = identity("provider-error")?;
        let definition = event! {
            group: group,
            tag: tag,
            version: EventVersion::new(NonZeroU32::MIN),
            payload: json_i64(), success: json_i64(), error: json_i64(),
            payload_identity: payload_identity,
            success_identity: success_identity,
            error_identity: error_identity, limits: limits,
        };
        Ok(
            EventLog::new(definition, EventCommitPolicy::SuccessOnly).execute(
                EventInvocation {
                    journal: EventJournalId::from_stable(event_key(&namespace, "journal")?),
                    aggregate: AggregateId::from_stable(event_key(&namespace, "aggregate")?),
                    event: EventId::from_stable(event_key(&namespace, "event")?),
                    expected: JournalCursor::new(0),
                    occurred_at: UtcMillis::new(0),
                    payload: Arc::new(41),
                },
                |payload| {
                    let __dsl_program: Effect<Result<i64, i64>, (), R> =
                        effect_cpu! { once; body: move |_| Ok(*payload + 1), };
                    __dsl_program
                },
            ),
        )
    })();
    match program {
        Ok(program) => program,
        Err(error) => effect_die! { defect: Defect::new(error), },
    }
}

#[must_use]
/// Return the explicit event representation limits used by this fixture.
pub const fn event_limits() -> BinaryLimits {
    BinaryLimits {
        bytes: NonZeroUsize::MAX,
        depth: NonZeroUsize::MAX,
        nodes: NonZeroUsize::MAX,
        collection: NonZeroUsize::MAX,
        steps: NonZeroUsize::MAX,
    }
}

/// Fixture retaining event-backed RPC mutation state and memory handles.
struct RpcEventFixture<R: Send + Sync + 'static> {
    /// Journal stream targeted by the mutation.
    stream: JournalStream,
    /// Execution counter observed across handler invocations.
    executions: Arc<AtomicUsize>,
    /// Prepared RPC fixture memory.
    memory: rpc_memory::RpcMemory<R>,
    /// Mutation atom tying the RPC call to invalidation.
    mutation: RpcMutationAtom<i64, i64, i64, RpcServerError<i64>>,
    /// Client channel supplied as the RPC environment.
    channel: Arc<InProcessRpcChannel<i64, i64, i64, R>>,
    /// Call identifier for the mutation request.
    call: RpcCallId,
}

/// Target journal identity passed into the RPC event handler builder.
struct RpcEventHandlerTarget {
    journal_id: EventJournalId,
    aggregate: AggregateId,
    event_id: EventId,
}

/// Builds the event-backed RPC handler used by the notification loss fixture.
fn build_rpc_event_handler<R>(
    operation: effect::rpc::RpcOperation<i64, i64, i64>,
    log: EventLog<i64, i64, i64>,
    executions: Arc<AtomicUsize>,
    target: RpcEventHandlerTarget,
    handler_storage: effect::EffectConstruction<R, i64>,
    handler_frames: effect::memory::RunFrames,
) -> effect::rpc::RpcHandler<i64, i64, i64, R>
where
    R: HasEventJournal<Journal = MemoryEventJournal> + HasCpuExecutor + Send + Sync + 'static,
{
    let RpcEventHandlerTarget {
        journal_id,
        aggregate,
        event_id,
    } = target;
    rpc_operation! { operation: operation, handler: move |request| {
        let log = log.clone();
        let executions = Arc::clone(&executions);
        let journal = journal_id.clone();
        let aggregate = aggregate.clone();
        let event = event_id.clone();
        let frames = handler_frames.try_clone();
        let cpu_storage = handler_storage.try_clone();
        effect::effect_try_future! { with_env; storage: &handler_storage, body: move |environment, _| {
            let frames = frames.as_ref().map_err(|_| -100).and_then(|frames| frames.try_clone().map_err(|_| -100));
            let cpu_storage = cpu_storage.as_ref().map_err(|_| -100).and_then(|storage| storage.try_clone().map_err(|_| -100));
            let invocation = EventInvocation {
                journal: journal.clone(),
                aggregate: aggregate.clone(),
                event: event.clone(),
                expected: JournalCursor::new(0),
                occurred_at: UtcMillis::new(0),
                payload: Arc::new(request),
            };
            let log = log.clone();
            let executions = Arc::clone(&executions);
            async move {
                let cpu_storage = cpu_storage?;
                let event = log.execute(invocation, move |_| {
                    let executions = Arc::clone(&executions);
                    let work: Effect<Result<i64, i64>, i64, R> = effect::effect_try_cpu! {
                        once; storage: &cpu_storage, body: move |_| {
                            executions.fetch_add(1, Ordering::AcqRel);
                            Ok(Ok(request + 1))
                        },
                    };
                    work
                });
                match event.run_with_frames(environment, frames?).await {
                    effect::Exit::Success(
                        EventRunOutcome::Committed { result: Ok(value), .. }
                        | EventRunOutcome::Duplicate { result: Ok(value), .. },
                    ) => Ok(value),
                    effect::Exit::Success(_) => Err(-3),
                    effect::Exit::Fail(_) => Err(-2),
                    effect::Exit::Die(_) => Err(-4),
                    effect::Exit::Interrupted => Err(-5),
                    effect::Exit::FinalizationFailed(_) => Err(-6),
                }
            }
        }, }
    }, }
}

/// Sets up the in-process RPC channel, event log, and invalidation registry for notification loss.
fn setup_rpc_event_fixture<R>(
    environment: &Arc<R>,
    backing: &'static effect::memory::RegionAllocator<'static>,
) -> Result<RpcEventFixture<R>, Box<dyn std::error::Error>>
where
    R: HasEventJournal<Journal = MemoryEventJournal> + HasCpuExecutor + Send + Sync + 'static,
{
    let namespace = KeyNamespace::<ProviderDomain>::new("rpc-event-notification")
        .map_err(|error| format!("RPC event namespace: {error:?}"))?;
    let journal_id = EventJournalId::from_stable(event_key(&namespace, "journal")?);
    let aggregate = AggregateId::from_stable(event_key(&namespace, "aggregate")?);
    let event_id = EventId::from_stable(event_key(&namespace, "event")?);
    let stream = JournalStream {
        journal: journal_id.clone(),
        aggregate: aggregate.clone(),
    };
    let identity = |name| {
        BinaryIdentity::new(name, NonZeroU64::MIN).map_err(|error| format!("identity: {error:?}"))
    };
    let definition = event! { group: EventGroupId::new("provider-rpc-events")
    .map_err(|error| format!("group: {error:?}"))?, tag: EventTag::new("mutated").map_err(|error| format!("tag: {error:?}"))?, version: EventVersion::new(NonZeroU32::MIN), payload: json_i64(), success: json_i64(), error: json_i64(), payload_identity: identity("rpc-event-payload")?, success_identity: identity("rpc-event-success")?, error_identity: identity("rpc-event-error")?, limits: event_limits(), };
    let log = EventLog::new(definition, EventCommitPolicy::SuccessOnly);
    let executions = Arc::new(AtomicUsize::new(0));
    let handler_executions = Arc::clone(&executions);
    let operation = rpc_operation! { id: OperationId::new("provider-event-mutation")
    .map_err(|error| format!("operation: {error:?}"))?, version: RpcVersion::new(NonZeroU32::MIN), request: json_i64(), success: json_i64(), error: json_i64(), limits: rpc_limits(),  };
    let memory = rpc_memory::RpcMemory::<R>::prepare_with(|plan| plan.prepare_in(backing))?;
    let handler_storage = memory.handler.try_clone()?;
    let handler_frames = memory.frames.try_clone()?;
    let handler = build_rpc_event_handler(
        operation.clone(),
        log,
        Arc::clone(&handler_executions),
        RpcEventHandlerTarget {
            journal_id,
            aggregate,
            event_id,
        },
        handler_storage,
        handler_frames,
    );
    let policy = RpcEnvelopePolicy {
        frame: rpc_frame(),
        json: rpc_limits(),
    };
    let server = RpcUnaryServer::new(handler, policy);
    let channel = Arc::new(InProcessRpcChannel::new_with_storage(
        server,
        environment.clone(),
        &memory.channel,
        &memory.server,
        &memory.server_cleanup,
    )?);
    let client = RpcClient::<i64, i64, i64, RpcServerError<i64>>::new(
        operation,
        policy,
        NonZeroUsize::MIN,
        &memory.admission,
    )
    .map_err(|error| format!("RPC client: {error:?}"))?;
    let key = InvalidationKey::from_stable(event_key(&namespace, "query")?);
    let mutation = RpcMutationAtom::new(
        client,
        memory.registry.try_clone()?,
        [key],
        memory.keys.try_checkout()?,
    )?;
    let call =
        RpcCallId::new("provider-event-call").map_err(|error| format!("call: {error:?}"))?;
    Ok(RpcEventFixture {
        stream,
        executions,
        memory,
        mutation,
        channel,
        call,
    })
}

/// An RPC response acknowledges an event append before local invalidation.
///
/// Closing the registry injects notification failure without changing the
/// journal's authoritative cursor or asking the client to repeat the call.
///
/// # Errors
///
/// Returns an error if fixture setup, registry shutdown, mutation execution, or
/// cursor verification fails.
pub async fn rpc_event_notification_loss<R>(
    environment: Arc<R>,
    backing: &'static effect::memory::RegionAllocator<'static>,
) -> Result<(), String>
where
    R: HasEventJournal<Journal = MemoryEventJournal> + HasCpuExecutor + Send + Sync + 'static,
{
    let fixture = setup_rpc_event_fixture(&environment, backing)
        .map_err(|error| format!("RPC event setup: {error}"))?;
    let shutdown_frames = fixture
        .memory
        .frames
        .try_clone()
        .map_err(|error| format!("RPC shutdown frames: {error:?}"))?;
    let client_environment = Arc::new(Arc::clone(&fixture.channel));
    let shutdown = fixture
        .memory
        .registry
        .shutdown(PubSubShutdown::Discard)
        .run_with_frames(Arc::clone(&client_environment), shutdown_frames)
        .await;
    if !matches!(shutdown, effect::Exit::Success(true)) {
        return Err(format!("RPC event notification shutdown: {shutdown:?}"));
    }
    let mutation_frames = fixture
        .memory
        .frames
        .try_clone()
        .map_err(|error| format!("RPC mutation frames: {error:?}"))?;
    let result = fixture
        .mutation
        .execute(
            &fixture.memory.mutation,
            41,
            fixture.call,
            BTreeMap::default(),
        )
        .run_with_frames(client_environment, mutation_frames)
        .await;
    let cursor = environment
        .event_journal()
        .cursor(fixture.stream)
        .run(Arc::new(()))
        .await;
    let count = fixture.executions.load(Ordering::Acquire);
    if matches!(
        result,
        effect::Exit::Fail(RpcMutationError::CommittedWithoutInvalidation(
            InvalidationError::PubSub(effect::PubSubError::Shutdown)
        ))
    ) && matches!(cursor, effect::Exit::Success(value) if value.value() == 1)
        && count == 1
    {
        Ok(())
    } else {
        Err(format!(
            "RPC event mutation: {result:?}, journal cursor: {cursor:?}, executions: {count}"
        ))
    }
}

/// Replica environment with its own journal, durable cursor, and projection.
struct ReplicaTarget {
    /// Destination to which the replica imports source events.
    journal: Arc<MemoryEventJournal>,
    /// Replica cursor store retained independently of observers.
    cursors: Arc<MemoryReplicaCursorStore>,
    /// Projection destination used to assert atomic visibility of imported events.
    projections: Arc<MemoryProjectionStore<usize>>,
}

impl HasEventJournal for ReplicaTarget {
    /// Uses the in-memory journal as the replica's event destination.
    type Journal = MemoryEventJournal;
    /// Shares the destination journal with replica operations.
    fn event_journal(&self) -> Arc<Self::Journal> {
        Arc::clone(&self.journal)
    }
}

impl HasReplicaCursorStore for ReplicaTarget {
    /// Uses the in-memory replica checkpoint store.
    type Store = MemoryReplicaCursorStore;
    /// Shares the cursor store with the import and restart paths.
    fn replica_cursor_store(&self) -> Arc<Self::Store> {
        Arc::clone(&self.cursors)
    }
}

impl HasAtomicProjectionStore<usize> for ReplicaTarget {
    /// Uses an in-memory store for atomic updates of the count projection.
    type Store = MemoryProjectionStore<usize>;
    /// Shares the projection store used by the import visibility assertions.
    fn atomic_projection_store(&self) -> Arc<Self::Store> {
        Arc::clone(&self.projections)
    }
}

/// Stable keys and identities used by the replica observer restart scenario.
struct ReplicaFixture {
    /// Source journal stream being replicated.
    stream: JournalStream,
    /// Event group identifier.
    group: EventGroupId,
    /// Event tag identifier.
    tag: EventTag,
    /// Appended event identifier.
    event_id: EventId,
    /// Replica source identifier.
    source: ReplicaId,
    /// Projection identifier advanced on the replica.
    projection_id: ProjectionId,
    /// Invalidation key emitted on reconciliation.
    key: InvalidationKey,
}

/// Builds the replica fixture identities in the provider domain.
fn replica_fixture() -> Result<ReplicaFixture, String> {
    let namespace = KeyNamespace::<ProviderDomain>::new("replica-observation")
        .map_err(|error| format!("replica namespace: {error:?}"))?;
    let stream = JournalStream {
        journal: EventJournalId::from_stable(event_key(&namespace, "journal")?),
        aggregate: AggregateId::from_stable(event_key(&namespace, "aggregate")?),
    };
    let group = EventGroupId::new("provider-replica-events")
        .map_err(|error| format!("group: {error:?}"))?;
    let tag = EventTag::new("changed").map_err(|error| format!("tag: {error:?}"))?;
    let event_id = EventId::from_stable(event_key(&namespace, "event")?);
    let source = ReplicaId::from_stable(event_key(&namespace, "source")?);
    let projection_id = ProjectionId::from_stable(event_key(&namespace, "projection")?);
    let key = InvalidationKey::from_stable(event_key(&namespace, "query")?);
    Ok(ReplicaFixture {
        stream,
        group,
        tag,
        event_id,
        source,
        projection_id,
        key,
    })
}

/// Creates a fresh single-stream in-memory replica target.
fn new_replica_target() -> Arc<ReplicaTarget> {
    Arc::new(ReplicaTarget {
        journal: Arc::new(MemoryEventJournal::new(MemoryJournalCapacity {
            streams: NonZeroUsize::MIN,
            entries_per_stream: NonZeroUsize::MIN,
            tombstones_per_stream: NonZeroUsize::MIN,
        })),
        cursors: Arc::new(MemoryReplicaCursorStore::new(NonZeroUsize::MIN)),
        projections: Arc::new(MemoryProjectionStore::new(NonZeroUsize::MIN)),
    })
}

/// Verifies that importing a batch against an ahead cursor rejects without advancing the journal.
async fn verify_out_of_order_rejection(
    source: &ReplicaId,
    stream: &JournalStream,
    batch: &effect::eventlog::ReplicaBatch,
) -> bool {
    let out_of_order = new_replica_target();
    let Some(first) = batch.entries().first() else {
        return false;
    };
    let Some(ahead) = first.sequence.get().checked_add(1) else {
        return false;
    };
    let ahead = JournalCursor::new(ahead);
    let cursor_key = ReplicaCursorKey {
        source: source.clone(),
        stream: stream.clone(),
    };
    let seeded = out_of_order
        .cursors
        .advance(cursor_key, JournalCursor::new(0), ahead)
        .run(Arc::new(()))
        .await;
    let rejected =
        EventReplicator::import_and_ack::<ReplicaTarget>(batch.clone(), replica_permit(batch))
            .run(Arc::clone(&out_of_order))
            .await;
    let untouched = out_of_order
        .journal
        .cursor(stream.clone())
        .run(Arc::new(()))
        .await;
    matches!(seeded, effect::Exit::Success(_))
        && matches!(rejected, effect::Exit::Success(ReplicaSync::CursorConflict { actual }) if actual == ahead)
        && matches!(untouched, effect::Exit::Success(cursor) if cursor.value() == 0)
}

/// Verifies notification loss leaves checkpoints intact and a restarted observer replays cleanly.
async fn verify_observer_recovery(
    target: &Arc<ReplicaTarget>,
    fixture: &ReplicaFixture,
    batch: &effect::eventlog::ReplicaBatch,
    projection_key: ProjectionKey,
) -> bool {
    let Ok(registry) = InvalidationRegistry::new(PubSubOptions {
        capacity: NonZeroUsize::MIN,
        overflow: PubSubOverflow::Backpressure,
        replay: ReplayPolicy::None,
    }) else {
        return false;
    };
    let Ok(observation_registry) = registry.try_clone() else {
        return false;
    };
    let observation = EventObservation::new(observation_registry, {
        let key = fixture.key.clone();
        move |_| vec![key.clone()]
    });
    if !matches!(
        registry
            .shutdown(PubSubShutdown::Discard)
            .run(Arc::clone(target))
            .await,
        effect::Exit::Success(true)
    ) {
        return false;
    }
    let failed = observation
        .reconcile(
            fixture.stream.clone(),
            JournalCursor::new(0),
            NonZeroUsize::MIN,
        )
        .run(Arc::clone(target))
        .await;
    if !matches!(failed, effect::Exit::Fail(EventObservationError::Notification {
        replay_after, ..
    }) if replay_after.value() == 0)
    {
        return false;
    }
    let cursor_key = ReplicaCursorKey {
        source: fixture.source.clone(),
        stream: fixture.stream.clone(),
    };
    let checkpoint = target.cursors.load(cursor_key).run(Arc::new(())).await;
    if !matches!(checkpoint, effect::Exit::Success(cursor) if cursor.value() == 1) {
        return false;
    }
    let Ok(restarted) = InvalidationRegistry::new(PubSubOptions {
        capacity: NonZeroUsize::MIN,
        overflow: PubSubOverflow::Backpressure,
        replay: ReplayPolicy::None,
    }) else {
        return false;
    };
    let effect::Exit::Success(subscriber) = restarted
        .subscribe::<ReplicaTarget>()
        .run(Arc::clone(target))
        .await
    else {
        return false;
    };
    let observation = EventObservation::new(restarted, {
        let key = fixture.key.clone();
        move |_| vec![key.clone()]
    });
    let recovered = observation
        .reconcile(
            fixture.stream.clone(),
            JournalCursor::new(0),
            NonZeroUsize::MIN,
        )
        .run(Arc::clone(target))
        .await;
    let notification = subscriber.take().run(Arc::clone(target)).await;
    let retry =
        EventReplicator::import_and_ack::<ReplicaTarget>(batch.clone(), replica_permit(batch))
            .run(Arc::clone(target))
            .await;
    let journal_cursor = target
        .journal
        .cursor(fixture.stream.clone())
        .run(Arc::new(()))
        .await;
    let projection_snapshot = target.projections.load(projection_key).run(Arc::new(())).await;
    matches!(recovered, effect::Exit::Success(report) if report.next.value() == 1)
        && matches!(notification, effect::Exit::Success(SubscriptionEvent::Item(batch))
            if batch.keys.as_ref() == [fixture.key.clone()])
        && matches!(retry, effect::Exit::Success(ReplicaSync::Applied { cursor, .. })
            if cursor.value() == 1)
        && matches!(journal_cursor, effect::Exit::Success(cursor) if cursor.value() == 1)
        && matches!(projection_snapshot, effect::Exit::Success(Some(snapshot))
            if *snapshot.state == 1 && snapshot.checkpoint.value() == 1)
}

/// A replica checkpoint and projection survive local notification loss.
///
/// A restarted observer replays from the journal; notification is never used
/// as the source cursor or as proof of an append.
pub async fn replica_observer_restart<R>(environment: Arc<R>) -> bool
where
    R: HasEventJournal<Journal = MemoryEventJournal> + HasCpuExecutor + Send + Sync + 'static,
{
    let Ok(fixture) = replica_fixture() else {
        return false;
    };
    let version = EventVersion::new(NonZeroU32::MIN);
    let payload = {
        let __dsl_program: Effect<Arc<[u8]>, (), R> =
            effect_cpu! { once; body: |_| Arc::from(&b"change"[..]), };
        __dsl_program
    }
    .run(Arc::clone(&environment))
    .await;
    let effect::Exit::Success(payload) = payload else {
        return false;
    };
    let event = EventEnvelope {
        journal: fixture.stream.journal.clone(),
        aggregate: fixture.stream.aggregate.clone(),
        id: fixture.event_id.clone(),
        group: fixture.group.clone(),
        tag: fixture.tag.clone(),
        version,
        payload,
        outcome: None,
        occurred_at: UtcMillis::new(0),
    };
    let appended = environment
        .event_journal()
        .append(event, JournalCursor::new(0))
        .run(Arc::new(()))
        .await;
    if !matches!(
        appended,
        effect::Exit::Success(effect::eventlog::AppendReceipt::Decided(
            effect::eventlog::AppendDecision::Committed(_)
        ))
    ) {
        return false;
    }
    let exported = EventReplicator::export::<R>(
        fixture.source.clone(),
        fixture.stream.clone(),
        JournalCursor::new(0),
        NonZeroUsize::MIN,
    )
    .run(Arc::clone(&environment))
    .await;
    let effect::Exit::Success(ReplicaExport::Batch {
        batch,
        has_more: false,
    }) = exported
    else {
        return false;
    };
    if !verify_out_of_order_rejection(&fixture.source, &fixture.stream, &batch).await {
        return false;
    }
    let target = new_replica_target();
    let imported =
        EventReplicator::import_and_ack::<ReplicaTarget>(batch.clone(), replica_permit(&batch))
            .run(Arc::clone(&target))
            .await;
    if !matches!(imported, effect::Exit::Success(ReplicaSync::Applied {
        cursor, count: 1,
    }) if cursor.value() == 1)
    {
        return false;
    }
    let projection = projection! {
        key: ProjectionKey {
            id: fixture.projection_id.clone(),
            stream: fixture.stream.clone(),
        },
        version: ProjectionVersion::new(NonZeroU32::MIN),
        accepted: BTreeMap::from([((fixture.group.clone(), fixture.tag.clone()), version)]),
        initial: || 0usize,
        fold: |count: &usize, _: &effect::eventlog::JournalEntry| Ok::<usize, ()>(count + 1),
    };
    let advanced = projection
        .advance(NonZeroUsize::MIN)
        .run(Arc::clone(&target))
        .await;
    if !matches!(advanced, effect::Exit::Success(ProjectionAdvance::Advanced {
        snapshot, ..
    }) if *snapshot.state == 1 && snapshot.checkpoint.value() == 1)
    {
        return false;
    }
    verify_observer_recovery(&target, &fixture, &batch, projection.key).await
}

/// Error type of the workflow engine selected by the consumer.
type EngineError<R> = <<R as HasWorkflowEngine>::Engine as WorkflowEngine>::Error;
/// Combines engine-level and activity-level errors from workflow execution.
type WorkflowCpuError<R> = WorkflowRunError<EngineError<R>, ActivityRunError<EngineError<R>, ()>>;
/// Workflow effect paired with the frames selected for running it.
type WorkflowCpuRun<R> = (
    Effect<WorkflowRunResult<i64, i64>, WorkflowCpuError<R>, R>,
    effect::memory::RunFrames,
);

/// Construct workflow execution using the selected CPU provider.
///
/// # Errors
///
/// Returns an error if scope memory, construction, or workflow definition setup fails.
///
/// # Panics
///
/// Unwinds if the fixture capacity handler is unexpectedly invoked.
pub fn workflow_cpu<R>(
    backing: &'static effect::memory::RegionAllocator<'static>,
) -> Result<WorkflowCpuRun<R>, String>
where
    R: HasWorkflowEngine + HasCpuExecutor + Send + Sync + 'static,
{
    let memory = scope_memory::ScopeMemory::<ActivityRunError<EngineError<R>, ()>>::prepare_in(
        8, 4, true, backing,
    )
    .map_err(|error| format!("provider workflow scope: {error:?}"))?;
    let storage = memory
        .construction(|error| {
            std::panic::resume_unwind(Box::new(format!(
                "provider workflow storage refused: {error:?}"
            )))
        })
        .map_err(|error| format!("provider workflow construction: {error:?}"))?;
    let program = (|| -> Result<_, String> {
        let namespace = KeyNamespace::<ProviderDomain>::new("workflow")
            .map_err(|error| format!("workflow namespace: {error:?}"))?;
        let run = WorkflowRunId::from_stable(event_key(&namespace, "run")?);
        let activity_id = WorkflowActivityId::from_stable(event_key(&namespace, "activity")?);
        let definition_id = WorkflowDefinitionId::new("provider-workflow")
            .map_err(|error| format!("workflow definition: {error:?}"))?;
        let activity_body = |value: Arc<i64>| -> Effect<Result<i64, i64>, (), R> {
            let observed = *value;
            effect_cpu! { once; body: move |_| Ok(observed + 1), }
        };
        let activity = activity! {
            name: activity_id,
            input: json_i64(),
            success: json_i64(), error: json_i64(), limits: rpc_limits(),
            body: activity_body,
        };
        let execution_run = run.clone();
        let definition = workflow! {
            name: definition_id,
            version: WorkflowVersion::new(NonZeroU32::MIN),
            payload: json_i64(), success: json_i64(), error: json_i64(),
            compatibility: Arc::from(&b"provider-v1"[..]),
            limits: rpc_limits(),
            storage: storage, scopes: memory.scopes,
            run |value: i64| {
                let activity = activity.clone(); let execution_run = execution_run.clone();
                activity.call(execution_run, NonZeroU32::MIN, value)?
            },
        };
        Ok(definition.run(run, 41))
    })()?;
    Ok((program, memory.frames))
}

/// Construct reactive evaluation using the selected CPU provider.
pub fn reactivity_cpu<R>() -> Effect<bool, AtomError<()>, R>
where
    R: HasCpuExecutor + Send + Sync + 'static,
{
    let program = (|| -> Result<_, String> {
        let namespace = KeyNamespace::<ProviderDomain>::new("reactivity")
            .map_err(|error| format!("reactivity namespace: {error:?}"))?;
        let registry = AtomRegistry::new(PubSubOptions {
            capacity: NonZeroUsize::MIN,
            overflow: PubSubOverflow::Backpressure,
            replay: ReplayPolicy::None,
        })
        .map_err(|error| format!("atom registry: {error:?}"))?;
        let id = AtomId::from_stable(event_key(&namespace, "derived")?);
        let atom = reactive_derived! {
            registry: registry,
            id: id,
            capacity: NonZeroUsize::MIN,
            overflow: PubSubOverflow::Backpressure,
            evaluate: |_| effect_cpu! { once; body: |_| 42, },
        }
        .map_err(|error| format!("derived atom: {error:?}"))?;
        let read = atom
            .try_clone()
            .map_err(|error| format!("atom owner: {error:?}"))?;
        Ok(effect! {
        bind;
        program: atom.refresh(),
        body: move |()| {
                   effect_map! { program: read.read(), map: |state| {
                       state
                           .current_success()
                           .is_some_and(|value| value.with(|number| *number == 42).unwrap_or(false))
                   }, }
               },
        })
    })();
    match program {
        Ok(program) => program,
        Err(error) => effect_die! { defect: Defect::new(error), },
    }
}

/// Error type of the key-value store selected by the consumer.
type StoreError<R> = <<R as HasKeyValueStore>::Store as KeyValueStore>::Error;
/// Persistence-layer error carrying the selected store's failure.
type PersistenceCpuError<R> = PersistenceError<StoreError<R>>;

/// Construct persistence operations whose work runs through the selected CPU provider.
pub fn persistence_cpu<R>() -> Effect<StoredLookup<i64, i64>, PersistenceCpuError<R>, R>
where
    R: HasKeyValueStore + HasCpuExecutor + Send + Sync + 'static,
{
    let program = (|| -> Result<_, String> {
        let namespace = KeyNamespace::<ProviderDomain>::new("persistence")
            .map_err(|error| format!("persistence namespace: {error:?}"))?;
        let version = RecordVersion::new("provider-v1")
            .map_err(|error| format!("record version: {error:?}"))?;
        let definition = persistable! {
            namespace: namespace,
            request: i64,
            key: |_: &i64| -> &'static str { "entry" },
            success: json_i64(), error: json_i64(),
            version: RecordPolicy::new(
                version,
                rpc_limits(),
            ),
        };
        Ok(effect! {
        bind;
        program: { let __dsl_program: Effect < i64 , PersistenceCpuError < R > , R > = effect_cpu! { once; body: |_| 42, }; __dsl_program },
        body: move |value| {
                       let read_definition = definition.clone();
                       effect! {
        bind;
        program: effect::persistence::write(
                           definition.clone(),
                           || 41_i64,
                           move || StoredOutcome::Success(value),
                           None,
                       ),
        body: move |_| {
                           effect::persistence::read(read_definition.clone(), || 41_i64, UtcMillis::new(0))
                       },
        }
                   },
        })
    })();
    match program {
        Ok(program) => program,
        Err(error) => effect_die! { defect: Defect::new(error), },
    }
}

/// Components prepared for the stale-queue versus workflow race fixture.
struct QueueWorkflowFixture {
    /// Shared stable identity for the workflow run and queue record.
    identity: StableKey<ProviderDomain>,
    /// Deferred signal waiting for the job outcome.
    signal: WorkflowSignalId,
    /// Workflow definition registered with the engine.
    definition: WorkflowDefinitionId,
    /// Durable queue wrapping the persisted queue store.
    queue: effect::workflow::DurableQueue<i64, ProviderDomain>,
    /// Claim options for the first worker.
    options: QueueClaimOptions,
    /// Claim options for the replacement worker.
    replacement_options: QueueClaimOptions,
}

/// Prepares identities, durable queue definition, and claim windows for the race scenario.
fn queue_workflow_fixture() -> Result<QueueWorkflowFixture, String> {
    let namespace = KeyNamespace::<ProviderDomain>::new("queue-workflow")
        .map_err(|error| format!("queue workflow namespace: {error:?}"))?;
    let identity = event_key(&namespace, "run")?;
    let signal = WorkflowSignalId::from_stable(event_key(&namespace, "result")?);
    let definition = WorkflowDefinitionId::new("provider-queue-workflow")
        .map_err(|error| format!("workflow definition: {error:?}"))?;
    let queue = durable_queue! { queue: persisted_queue! { name: PersistedQueueName::new("provider-jobs")
        .map_err(|error| format!("queue name: {error:?}"))?, payload: json_i64(), identity: BinaryIdentity::new("provider-job-payload", NonZeroU64::MIN)
        .map_err(|error| format!("queue format: {error:?}"))?, limits: event_limits(), policy: QueueMessagePolicy {
        maximum_attempts: NonZeroU32::MIN.saturating_add(1),
        acknowledged_retention: Duration::ZERO,
    },  }, };
    let options = QueueClaimOptions::new(
        QueueOwner::new("provider-worker").map_err(|error| format!("worker: {error:?}"))?,
        UtcMillis::new(0),
        UtcMillis::new(1),
        NonZeroUsize::MIN,
    )
    .map_err(|error| format!("claim window: {error:?}"))?;
    let replacement_options = QueueClaimOptions::new(
        QueueOwner::new("replacement-worker")
            .map_err(|error| format!("replacement worker: {error:?}"))?,
        UtcMillis::new(1),
        UtcMillis::new(2),
        NonZeroUsize::MIN,
    )
    .map_err(|error| format!("replacement window: {error:?}"))?;
    Ok(QueueWorkflowFixture {
        identity,
        signal,
        definition,
        queue,
        options,
        replacement_options,
    })
}

/// Registers, starts, and enqueues the workflow job for `queue_workflow_race`.
async fn seed_queue_workflow<R>(
    environment: &Arc<R>,
    fixture: &QueueWorkflowFixture,
) -> Option<DurableDeferred<i64>>
where
    R: HasPersistedQueueStore<Store = MemoryPersistedQueueStore>
        + HasWorkflowEngine<Engine = MemoryWorkflowEngine>
        + Send
        + Sync
        + 'static,
{
    let run = WorkflowRunId::from_stable(fixture.identity.clone());
    let version = WorkflowVersion::new(NonZeroU32::MIN);
    let registration = WorkflowRegistration {
        id: fixture.definition.clone(),
        version,
        compatibility: Arc::from(&b"provider-v1"[..]),
    };
    if !matches!(
        environment
            .workflow_engine()
            .register(registration)
            .run(Arc::new(()))
            .await,
        effect::Exit::Success(())
    ) {
        return None;
    }
    let handle = WorkflowHandle {
        run: run.clone(),
        definition: fixture.definition.clone(),
        version,
    };
    if !matches!(
        environment
            .workflow_engine()
            .start(handle, Arc::from(&b"input"[..]))
            .run(Arc::new(()))
            .await,
        effect::Exit::Success(_)
    ) {
        return None;
    }
    let deferred = DurableDeferred {
        run,
        signal: fixture.signal.clone(),
        version,
        codec: json_i64(),
        limits: rpc_limits(),
    };
    let enqueued = fixture
        .queue
        .enqueue(
            fixture.identity.clone(),
            || 41,
            &deferred,
            UtcMillis::new(0),
            UtcMillis::new(0),
        )
        .run(Arc::clone(environment))
        .await;
    matches!(enqueued, effect::Exit::Success(_)).then_some(deferred)
}

/// Claims exactly one durable queue item under `options`.
async fn claim_single_job<R>(
    environment: &Arc<R>,
    queue: &effect::workflow::DurableQueue<i64, ProviderDomain>,
    options: QueueClaimOptions,
) -> Option<effect::persistence::QueueClaim>
where
    R: HasPersistedQueueStore<Store = MemoryPersistedQueueStore>
        + HasWorkflowEngine
        + Send
        + Sync
        + 'static,
{
    let effect::Exit::Success(mut claims) = queue.claim(options).run(Arc::clone(environment)).await
    else {
        return None;
    };
    if claims.len() != 1 {
        return None;
    }
    claims.pop()
}

/// A stale queue settlement can occur after the workflow result is recorded.
///
/// Recovery acknowledges that result with the valid fence and never reruns
/// the handler; queue and workflow storage remain independent capabilities.
pub async fn queue_workflow_race<R>(environment: Arc<R>) -> bool
where
    R: HasPersistedQueueStore<Store = MemoryPersistedQueueStore>
        + HasWorkflowEngine<Engine = MemoryWorkflowEngine>
        + HasCpuExecutor
        + Send
        + Sync
        + 'static,
{
    let Ok(fixture) = queue_workflow_fixture() else {
        return false;
    };
    let Some(deferred) = seed_queue_workflow(&environment, &fixture).await else {
        return false;
    };
    let Some(stale_claim) =
        claim_single_job(&environment, &fixture.queue, fixture.options).await
    else {
        return false;
    };
    let Some(replacement_claim) =
        claim_single_job(&environment, &fixture.queue, fixture.replacement_options).await
    else {
        return false;
    };
    let valid_token = replacement_claim.token;
    let executions = Arc::new(AtomicUsize::new(0));
    let handler_executions = Arc::clone(&executions);
    let stale = fixture
        .queue
        .handle_claim(
            stale_claim,
            deferred.clone(),
            move |value| {
                let executions = Arc::clone(&handler_executions);
                let __dsl_program: Effect<i64, (), R> = effect_cpu! { once; body: move |_| {
                    executions.fetch_add(1, Ordering::AcqRel);
                    value + 1
                }, };
                __dsl_program
            },
            UtcMillis::new(0),
        )
        .run(Arc::clone(&environment))
        .await;
    if !matches!(
        stale,
        effect::Exit::Fail(DurableQueueWorkerError::Queue(
            DurableQueueError::StaleClaim
        ))
    ) {
        return false;
    }
    let recorded = deferred.wait().run(Arc::clone(&environment)).await;
    let claim_state = fixture
        .queue
        .inspect(fixture.identity.clone())
        .run(Arc::clone(&environment))
        .await;
    if !matches!(
        recorded,
        effect::Exit::Success(DurableSignalWait::Ready(42))
    ) || !matches!(claim_state, effect::Exit::Success(Some(record))
            if matches!(record.state, QueueRecordState::Claimed { .. }))
    {
        return false;
    }
    let recovered = fixture
        .queue
        .acknowledge_recorded(valid_token, deferred, UtcMillis::new(1))
        .run(Arc::clone(&environment))
        .await;
    let settled = fixture
        .queue
        .inspect(fixture.identity)
        .run(environment)
        .await;
    matches!(recovered, effect::Exit::Success(QueueSettlement::Applied))
        && matches!(settled, effect::Exit::Success(Some(record))
            if matches!(record.state, QueueRecordState::Acknowledged { .. }))
        && executions.load(Ordering::Acquire) == 1
}

/// Construct an atomic reference-update scenario using the selected CPU provider.
pub fn transaction_cpu<R>(reference: TxRef<i64>) -> Effect<i64, TransactionError<()>, R>
where
    R: HasTransactionDomain + HasCpuExecutor + Send + Sync + 'static,
{
    let policy = TransactionPolicy {
        max_conflicts: NonZeroUsize::MIN,
    };
    effect! {
    bind;
    program: { let __dsl_program: Effect < i64 , TransactionError < () > , R > = effect_cpu! { once; body: |_| 42, }; __dsl_program },
    body: move |value| {
           let read = reference.clone();
           let write = reference.clone();
           let transaction: Transaction<i64, ()> = transaction! {
               write.write(Arc::new(value))?;
               let stored = read.read()?;
               *stored
           };
           transaction.atomically(policy)
       },
    }
}

#[derive(Debug)]
/// Failures from the transaction-to-reactivity bridge and its visibility assertions.
pub enum TransactionReactiveError {
    /// Transactional subscription setup or observation failed.
    Subscription(
        /** The subscription failure returned by the transaction provider. */ TxSubscriptionError,
    ),
    /// Atomic transaction execution failed.
    Transaction(
        /** The typed transaction failure before invalidation publication. */ TransactionError<()>,
    ),
    /// Committed invalidation publication failed.
    Invalidation(
        /** The publication error returned by the invalidation store. */ InvalidationError,
    ),
    /// An aborted transaction became externally visible.
    AbortInvariant,
    /// Failed notification was incorrectly reported as published.
    NotificationInvariant,
}

impl std::fmt::Display for TransactionReactiveError {
    /// Formats the underlying provider error or the violated visibility assertion.
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Subscription(error) => std::fmt::Debug::fmt(error, formatter),
            Self::Transaction(error) => std::fmt::Debug::fmt(error, formatter),
            Self::Invalidation(error) => std::fmt::Debug::fmt(error, formatter),
            Self::AbortInvariant => formatter.write_str("aborted transaction became visible"),
            Self::NotificationInvariant => {
                formatter.write_str("failed notification was reported as published")
            }
        }
    }
}

/// Verify transactional commits and aborts produce the corresponding reactive visibility.
pub fn transactional_reactive<R>(
    source: TxSubscriptionRef<i64>,
) -> Effect<bool, TransactionReactiveError, R>
where
    R: HasTransactionDomain + HasCpuExecutor + Send + Sync + 'static,
{
    let policy = TransactionPolicy {
        max_conflicts: NonZeroUsize::MIN,
    };
    effect! {
     bind;
     program: effect_map_error! { program: source
            .subscribe(), map: TransactionReactiveError::Subscription, },
     body: move |(initial, subscription)| {
                let source = source.clone();
                effect! {
     bind;
     program: effect_map_error! { program: { let __dsl_transaction = source
                    .set::<()>(Arc::new(0)); transaction! {
    __dsl_transaction.clone()?; Transaction::<(), ()>::fail_with(|| ())?
    } }
                    .atomically(policy)
                    .either(), map: TransactionReactiveError::Transaction, },
     body: move |aborted| {
                        if !matches!(aborted, Err(TransactionError::Domain(()))) {
                            return effect_try_sync! { body: { let __dsl_error = || TransactionReactiveError::AbortInvariant; move || Err(__dsl_error()) }, on_error: ::core::convert::identity, };
                        }
                        let source = source.clone();
                        let subscription = subscription.clone();
                        let initial = Arc::clone(&initial);
                        effect! {
     bind;
     program: effect_map_error! { program: source
                            .read_committed::<R>(), map: TransactionReactiveError::Subscription, },
     body: move |before| {
                                if *before != 41 {
                                    return effect_try_sync! { body: { let __dsl_error = || {
                                        TransactionReactiveError::AbortInvariant
                                    }; move || Err(__dsl_error()) }, on_error: ::core::convert::identity, };
                                }
                                let source = source.clone();
                                let subscription = subscription.clone();
                                let initial = Arc::clone(&initial);
                                effect! {
     bind;
     program: { let __dsl_program: Effect < i64 , TransactionReactiveError , R > = effect_cpu! { once; body: |_| 42, }; __dsl_program },
     body: move |value| {
                                        let subscription = subscription.clone();
                                        let initial = Arc::clone(&initial);
                                        effect! {
     bind;
     program: effect_map_error! { program: source
                                            .set::<()>(Arc::new(value))
                                            .atomically(policy), map: TransactionReactiveError::Transaction, },
     body: move |()| {
                                                let disposal = subscription.clone();
                                                let initial = Arc::clone(&initial);
                                                effect_map! { program: effect_map_error! { program: subscription
                                                    .next(), map: TransactionReactiveError::Subscription, }, map: move |committed| {
                                                        let _ = disposal.dispose();
                                                        *initial == 41 && *committed == 42
                                                    }, }
                                            },
     }
                                    },
     }
                            },
     }
                    },
     }
            },
     }
}

/// Exercise notification loss after an authoritative transaction commit.
pub fn notification_loss_after_commit<R>(
    source: TxSubscriptionRef<i64>,
) -> Effect<bool, TransactionReactiveError, R>
where
    R: HasTransactionDomain + HasCpuExecutor + Send + Sync + 'static,
{
    let program = (|| -> Result<_, String> {
        let namespace = KeyNamespace::<ProviderDomain>::new("transaction-notification")
            .map_err(|error| format!("notification namespace: {error:?}"))?;
        let key = InvalidationKey::from_stable(event_key(&namespace, "source")?);
        let registry = InvalidationRegistry::new(PubSubOptions {
            capacity: NonZeroUsize::MIN,
            overflow: PubSubOverflow::Backpressure,
            replay: ReplayPolicy::None,
        })
        .map_err(|error| format!("invalidation registry: {error:?}"))?;
        let policy = TransactionPolicy {
            max_conflicts: NonZeroUsize::MIN,
        };
        Ok(effect! {
        bind;
        program: { let __dsl_program: Effect < i64 , TransactionReactiveError , R > = effect_cpu! { once; body: |_| 42, }; __dsl_program },
        body: move |value| {
                       let registry = match registry.try_clone() {
                           Ok(registry) => registry,
                           Err(error) => return effect::effect_fail! {error: TransactionReactiveError::Invalidation(InvalidationError::PubSub(effect::PubSubError::Memory(error))),},
                       };
                       let source = source.clone();
                       let key = key.clone();
                       effect! {
        bind;
        program: effect_map_error! { program: source
                           .set::<()>(Arc::new(value))
                           .atomically(policy), map: TransactionReactiveError::Transaction, },
        body: move |()| {
                               let registry = match registry.try_clone() {
                           Ok(registry) => registry,
                           Err(error) => return effect::effect_fail! {error: TransactionReactiveError::Invalidation(InvalidationError::PubSub(effect::PubSubError::Memory(error))),},
                       };
                               let source = source.clone();
                               let key = key.clone();
                               effect! {
        bind;
        program: effect_map_error! { program: registry
                                   .shutdown(PubSubShutdown::Discard), map: TransactionReactiveError::Invalidation, },
        body: move |_was_shutdown| {
                                       let source = source.clone();
                                       effect! {
        bind;
        program: effect_map_error! { program: registry
                                           .invalidate(vec![key.clone()])
                                           .either(), map: TransactionReactiveError::Invalidation, },
        body: move |notification| {
                                               if !matches!(
                                                   notification,
                                                   Err(InvalidationError::PubSub(
                                                       effect::PubSubError::Shutdown
                                                   ))
                                               ) {
                                                   return effect_try_sync! { body: { let __dsl_error = || {
                                                       TransactionReactiveError::NotificationInvariant
                                                   }; move || Err(__dsl_error()) }, on_error: ::core::convert::identity, };
                                               }
                                               effect_map! { program: effect_map_error! { program: source
                                                   .read_committed::<R>(), map: TransactionReactiveError::Subscription, }, map: |committed| *committed == 42, }
                                           },
        }
                                   },
        }
                           },
        }
                   },
        })
    })();
    match program {
        Ok(program) => program,
        Err(error) => effect_die! { defect: Defect::new(error), },
    }
}

/// Consumer cluster executor that dispatches accepted delivery work through its CPU provider.
pub struct CpuClusterExecutor<R>(
    /** Associates the executor with the environment type without owning a provider. */
    PhantomData<fn() -> R>,
);

impl<R> CpuClusterExecutor<R> {
    #[must_use]
    /// Construct an executor specialized to the selected environment type.
    pub fn new() -> Self {
        Self(PhantomData)
    }
}

impl<R> Default for CpuClusterExecutor<R> {
    /// Constructs the executor for this environment type without starting work.
    fn default() -> Self {
        Self::new()
    }
}

impl<R> ClusterExecutor<R> for CpuClusterExecutor<R>
where
    R: HasCpuExecutor + Send + Sync + 'static,
{
    /// Uses the unit domain error for the fixture's echo operation.
    type Error = ();

    /// Copies the accepted encoded request into a saved success reply on the selected CPU provider.
    fn execute(
        &self,
        _address: ClusterAddress,
        encoded_request: effect::memory::BufferView<'static>,
    ) -> Effect<SavedReply, Self::Error, R> {
        effect_cpu! { once; body: move |_| SavedReply {
            kind: ReplyKind::Success,
            payload: Arc::from(encoded_request.as_ref()),
        }, }
    }
}

/// Prepare the cluster message store used by the provider composition scenario.
///
/// # Errors
///
/// Returns an error if the prepared memory region lacks capacity for the store.
pub fn cluster_store(
    memory: &effect::memory::PreparedMemory<'static>,
    region: effect::memory::RegionId,
) -> Result<Arc<MemoryClusterMessageStore>, effect::memory::MemoryError> {
    cluster! { memory: memory, region: region, store_capacity: effect::cluster::PreparedClusterStoreCapacity {
            activation: effect::cluster::PreparedClusterActivationCapacity {
                addresses: NonZeroUsize::MIN.saturating_add(1), identity_bytes_per_address: effect::memory::Bytes::new(1024),
            },
            records: NonZeroUsize::MIN, chunks_per_record: NonZeroUsize::MIN, observers_per_record: NonZeroUsize::MIN,
            identity_bytes_per_record: effect::memory::Bytes::new(1024), identity_bytes_per_observer: effect::memory::Bytes::new(256),
            payloads: NonZeroUsize::MIN.saturating_mul(NonZeroUsize::MIN.saturating_add(7)), bytes_per_payload: effect::memory::Bytes::new(4096),
            snapshots: NonZeroUsize::MIN.saturating_add(3), records_per_page: NonZeroUsize::MIN,
        } }.map(Arc::new)
}

/// Prepared protocol, catalog, address, frame bytes, and activation ID for `entity_macro`.
struct EntityMacroFixture<R: Send + Sync + 'static> {
    /// Registered RPC protocol handler.
    protocol: effect::rpc::RpcProtocol<i64, R>,
    /// Cluster entity definition catalog.
    catalog: ClusterDefinition<String, R>,
    /// Target entity address.
    address: ClusterAddress,
    /// Encoded request frame bytes.
    frame: Vec<u8>,
    /// Activation identifier for acquiring ownership.
    activation: ActivationId,
}

/// Constructs the RPC protocol, cluster entity catalog, and encoded request frame.
fn entity_macro_fixture<R>() -> Result<EntityMacroFixture<R>, String>
where
    R: HasClusterActivationStore + HasWallClock + Send + Sync + 'static,
{
    let policy = RpcEnvelopePolicy {
        frame: rpc_frame(),
        json: rpc_limits(),
    };
    let operation_id = OperationId::new("provider-entity-increment")
        .map_err(|error| format!("entity operation: {error:?}"))?;
    let operation = rpc_operation! {
        id: operation_id,
        version: RpcVersion::new(NonZeroU32::MIN),
        request: json_i64(), success: json_i64(), error: json_i64(),
        limits: rpc_limits(),
    };
    let handler = rpc_operation! { operation: operation.clone(), handler: |request| {
        let __dsl_program: Effect<i64, i64, R> = effect_sync! { once; body: move || request + 1, };
        __dsl_program
    }, };
    let entity_type = ClusterEntityType::new("provider-macro-entity")
        .map_err(|error| format!("entity type: {error:?}"))?;
    let protocol = rpc_protocol! {
        policy: policy,
        handlers: [handler],
    }
    .map_err(|error| format!("protocol registration: {error:?}"))?;
    let dispatch = |_: Arc<()>, request: i64| -> Effect<i64, i64, R> {
        effect_sync! { once; body: move || request + 1, }
    };
    let definition = entity! {
        entity_type: entity_type.clone(),
        resources: entity_resource! { () },
        handlers: [operation.clone() => dispatch],
    };
    let catalog: ClusterDefinition<String, R> = cluster! {
        policy: policy, entities: [definition],
    }
    .map_err(|error| format!("entity catalog: {error:?}"))?;
    let namespace = KeyNamespace::<ProviderDomain>::new("macro-entity")
        .map_err(|error| format!("entity namespace: {error:?}"))?;
    let address = ClusterAddress {
        entity_type,
        entity: ClusterEntityId::from_stable(event_key(&namespace, "entity")?),
        shard: ClusterShardId::from_stable(event_key(&namespace, "shard")?),
    };
    let frame = RpcEnvelope {
        operation: operation.spec().id.clone(),
        version: operation.spec().version,
        call: RpcCallId::new("provider-entity-call")
            .map_err(|error| format!("entity call: {error:?}"))?,
        kind: RpcEnvelopeKind::Request,
        sequence: None,
        payload: JsonValue::from(41),
        metadata: BTreeMap::default(),
    }
    .encode(policy)
    .map_err(|error| format!("entity frame: {error:?}"))?
    .into_bytes()
    .map_err(|error| format!("entity bytes: {error:?}"))?;
    let activation = ActivationId::from_stable(event_key(&namespace, "activation")?);
    Ok(EntityMacroFixture {
        protocol,
        catalog,
        address,
        frame,
        activation,
    })
}

/// Copies an encoded request frame into a prepared buffer view in `backing`.
fn store_entity_frame(
    frame: &[u8],
    backing: &'static effect::memory::RegionAllocator<'static>,
) -> Result<effect::memory::BufferView<'static>, effect::memory::MemoryError> {
    use effect::memory::{BufferView, Bytes, MemoryPlan, Partition, RegionId};
    let region = RegionId::named("provider-entity-frame");
    let capacity = Bytes::new(64 * 1024);
    let memory = MemoryPlan::new(
        capacity,
        &[Partition {
            id: region,
            capacity,
        }],
    )?
    .metadata(region)?
    .prepare_in(backing)?;
    let pool = memory.buffers(region, 1, Bytes::new(frame.len()))?;
    let mut lease = pool.try_checkout()?;
    lease.extend_from_slice(frame)?;
    Ok(BufferView::new(lease.share()))
}

/// Dispatch through a typed catalog after acquiring its checked activation owner.
///
/// # Errors
///
/// Returns an error if fixture construction, ownership activation, frame storage,
/// or entity dispatch fails.
pub async fn entity_macro<R>(
    environment: Arc<R>,
    backing: &'static effect::memory::RegionAllocator<'static>,
) -> Result<(), String>
where
    R: HasClusterActivationStore + HasWallClock + Send + Sync + 'static,
{
    let fixture = entity_macro_fixture::<R>()?;
    let memory = scope_memory::ScopeMemory::<String>::prepare_in(4, 2, true, backing)
        .map_err(|error| format!("entity scope storage: {error:?}"))?;
    let protocol_frames = memory
        .frames
        .try_clone()
        .map_err(|error| format!("entity protocol frames: {error:?}"))?;
    let protocol_outcome = fixture
        .protocol
        .handle(fixture.frame.clone())
        .run_with_frames(Arc::clone(&environment), protocol_frames)
        .await;
    if !matches!(protocol_outcome, effect::Exit::Success(_)) {
        return Err(format!("entity protocol: {protocol_outcome:?}"));
    }
    let clock = environment.wall_clock().now().run(Arc::new(())).await;
    let effect::Exit::Success(now) = clock else {
        return Err("entity clock failed".into());
    };
    let ownership = environment
        .cluster_activation_store()
        .activate(
            fixture.address.clone(),
            fixture.activation,
            now,
            UtcMillis::new(now.value() + 100),
        )
        .run(Arc::new(()))
        .await;
    let effect::Exit::Success(ActivationOutcome::Activated { lease, .. }) = ownership else {
        return Err("entity ownership was not activated".into());
    };
    let catalog = Arc::new(fixture.catalog);
    let address = fixture.address;
    let frame = store_entity_frame(&fixture.frame, backing)
        .map_err(|error| format!("entity frame storage: {error:?}"))?;
    let storage = memory
        .construction(|_| "entity construction capacity exhausted".into())
        .map_err(|error| format!("entity construction: {error:?}"))?;
    let checked = effect_scope! {
        storage: &storage, execution: &memory.execution,
        body: move |scope: Scope<String>| {
            let catalog = Arc::clone(&catalog); let owner = lease.owner.clone();
            let address = address.clone();
            let frame = match frame.try_clone() {
                Ok(frame) => frame,
                Err(error) => return effect_die! { defect: Defect::from(error), },
            };
            effect! {
                let catalog = Arc::clone(&catalog); let owner = owner.clone();
                let prepared = scope.try_clone().and_then(|scope| {
                    let address = address.clone();
                    let frame = frame.try_clone()?;
                    Ok((scope, address, frame))
                });
                let (scope, address, frame) = match prepared {
                    Ok(parts) => parts,
                    Err(error) => effect_die! { defect: Defect::from(error), }?,
                };
                let live = effect_map_error! { program: catalog.activate(scope, owner), map: |_| "entity activation failed".to_owned(), }?;
                effect_map_error! { program: live.execute(address, frame), map: |_| "entity dispatch failed".to_owned(), }?
            }
        },
    };
    match checked.run_with_frames(environment, memory.frames).await {
        effect::Exit::Success(SavedReply {
            kind: ReplyKind::Success,
            ..
        }) => Ok(()),
        outcome @ (effect::Exit::Success(_)
        | effect::Exit::Fail(_)
        | effect::Exit::Die(_)
        | effect::Exit::Interrupted
        | effect::Exit::FinalizationFailed(_)) => Err(format!("entity delivery: {outcome:?}")),
    }
}

/// Accept a fixture cluster request and return the options needed to claim it.
pub fn cluster_prepare(
    store: Arc<MemoryClusterMessageStore>,
) -> Effect<ClaimOptions, PreparedClusterStoreError> {
    let program = (|| -> Result<_, String> {
        let namespace = KeyNamespace::<ProviderDomain>::new("cluster")
            .map_err(|error| format!("cluster namespace: {error:?}"))?;
        let address = ClusterAddress {
            entity_type: ClusterEntityType::new("provider-entity")
                .map_err(|error| format!("entity type: {error:?}"))?,
            entity: ClusterEntityId::from_stable(event_key(&namespace, "entity")?),
            shard: ClusterShardId::from_stable(event_key(&namespace, "shard")?),
        };
        let request = AcceptedRequest {
            address: address.clone(),
            id: ClusterRequestId::from_stable(event_key(&namespace, "request")?),
            payload: Arc::from(&b"provider-message"[..]),
            idempotency_key: None,
            accepted_at: UtcMillis::new(1),
            policy: AcceptancePolicy {
                dedup_retention: Duration::ZERO,
                reply_retention: Duration::ZERO,
                payload_conflict: PayloadConflictPolicy::Reject,
                maximum_attempts: NonZeroU32::MIN,
            },
        };
        let activation = ActivationId::from_stable(event_key(&namespace, "activation")?);
        Ok(effect! {
        bind;
        program: store.accept(request),
        body: move |_| {
                   effect! {
        bind;
        program: effect_map_error! { program: store
                       .activate(
                           address.clone(),
                           activation.clone(),
                           UtcMillis::new(1),
                           UtcMillis::new(3),
                       ), map: PreparedClusterStoreError::Store, },
        body: |outcome| {
                           let lease = match outcome {
                               ActivationOutcome::Activated { lease, .. }
                               | ActivationOutcome::AlreadyActive(lease) => lease,
                               ActivationOutcome::Busy(_) => {
                                   return effect_die! { defect: Defect::new("fixture activation was busy"), };
                               }
                           };
                           effect_sync! { once; body: move || ClaimOptions {
                               owner: lease.owner,
                               now: UtcMillis::new(1),
                               lease_until: UtcMillis::new(2),
                               limit: NonZeroUsize::MIN,
                           }, }
                       },
        }
               },
        })
    })();
    match program {
        Ok(program) => program,
        Err(error) => effect_die! { defect: Defect::new(error), },
    }
}

/// Combines prepared delivery-store, execution, and clock failures for the cluster fixture.
type ClusterCpuError = ClusterRunnerError<PreparedClusterStoreError, (), std::convert::Infallible>;
/// Cluster delivery effect paired with the frames selected for running it.
type ClusterCpuRun<R> = (
    Effect<Vec<Result<ClusterRunOutcome, ClusterCpuError>>, ClusterCpuError, R>,
    effect::memory::RunFrames,
);

/// Construct cluster delivery execution through the selected CPU provider.
///
/// # Errors
///
/// Returns an error if scope memory or construction preparation fails.
pub fn cluster_cpu<R>(
    claim: ClaimOptions,
    backing: &'static effect::memory::RegionAllocator<'static>,
) -> Result<ClusterCpuRun<R>, String>
where
    R: HasClusterMessageStore<Store = MemoryClusterMessageStore>
        + HasClusterExecutor<Executor = CpuClusterExecutor<R>>
        + HasTaskSpawner
        + HasWallClock<Clock = TestWallClock>
        + HasCpuExecutor
        + Send
        + Sync
        + 'static,
{
    let memory = scope_memory::ScopeMemory::<ClusterCpuError>::prepare_in(8, 4, true, backing)
        .map_err(|error| format!("provider cluster scope: {error:?}"))?;
    let storage = memory
        .construction(ClusterRunnerError::Memory)
        .map_err(|error| format!("provider cluster construction: {error:?}"))?;
    Ok((
        ClusterRunner::run_once(&storage, &memory.execution, claim, NonZeroUsize::MIN),
        memory.frames,
    ))
}

#[must_use]
/// Recognize exactly one successfully completed cluster delivery.
pub const fn completed_cluster_run(
    outcomes: &[Result<ClusterRunOutcome, ClusterCpuError>],
) -> bool {
    matches!(
        outcomes,
        [Ok(ClusterRunOutcome {
            completion: StoreCompletion::Completed,
            ..
        })]
    )
}

/// Prepare timer recipe and execution frames in the supplied process backing.
///
/// # Errors
///
/// Returns an error if the backing region cannot satisfy the memory plan, layout, or frame pools.
pub fn timer_storage(
    backing: &'static effect::memory::RegionAllocator<'static>,
) -> Result<
    (
        effect::memory::PreparedMemory<'static>,
        effect::memory::FramePool<'static>,
        effect::memory::RunFrames,
    ),
    effect::memory::MemoryError,
> {
    use effect::memory::{Bytes, MemoryPlan, Partition, RegionId, RunFrames};
    let region = RegionId::named("provider-timer");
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
    .prepare_in(backing)?;
    let layout = std::alloc::Layout::from_size_align(4096, 64)
        .map_err(|_| effect::memory::MemoryError::InvalidLayout)?;
    let recipes = memory.frames(region, 16, layout)?;
    let frames = RunFrames::new(
        memory.frames(region, 64, layout)?,
        memory.frames(region, 1, layout)?,
    )?
    .with_cancellation(&memory, region, 2, 0)?;
    Ok((memory, recipes, frames))
}

/// Construct a native sleep followed by observing the selected monotonic clock.
pub fn monotonic_timer<R>(
    storage: &effect::EffectConstruction<R, effect::memory::MemoryError>,
    duration: Duration,
) -> Effect<Duration, effect::memory::MemoryError, R>
where
    R: HasClock + Send + Sync + 'static,
{
    let now = effect! { clock_now; storage: storage, };
    let sleep = effect! { sleep; storage: storage, duration: duration, };
    effect! {
        storage: storage;
        let now = now.clone();
        sleep.clone()?;
        now?
    }
}

/// Authorizes import of exactly the batch's source and stream for the replica fixture.
fn replica_permit(batch: &effect::eventlog::ReplicaBatch) -> effect::eventlog::ReplicaImportPermit {
    match effect::eventlog::ReplicaImportPermit::authorize(
        batch.source().clone(),
        batch.stream().clone(),
        |_, _| Ok::<(), std::convert::Infallible>(()),
    ) {
        Ok(permit) => permit,
        Err(infallible) => match infallible {},
    }
}
