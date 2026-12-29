use effect::encoding::{BinaryIdentity, BinaryLimits, FramePolicy};
use effect::eventlog::{
    AggregateId, EventCommitPolicy, EventGroupId, EventId, EventInvocation, EventJournal,
    EventJournalId, EventLog, EventRunOutcome, EventTag, EventVersion, HasEventJournal,
    JournalCursor, JournalStream, MemoryEventJournal, MemoryJournalCapacity,
};
use effect::reactivity::{
    InvalidationKey, RpcMiddlewareMutationAtom, RpcMiddlewareMutationError, RpcMutationAtom,
    RpcMutationError,
};
use effect::rpc::{
    InProcessRpcChannel, OperationId, RpcCallId, RpcClient, RpcClientMiddleware, RpcEnvelopePolicy,
    RpcServerError, RpcUnaryServer, RpcVersion,
};
use effect::{
    Effect, Exit, KeyDomain, KeyNamespace, KeySegment, ParseLimits, StableKey, SubscriptionEvent,
    UtcMillis, json_i64,
};
use effect::{effect_sync, effect_try_future, effect_try_sync, event, rpc_operation};
use futures_executor::block_on;
use std::collections::BTreeMap;
use std::num::{NonZeroU32, NonZeroU64, NonZeroUsize};
use std::sync::Arc;

#[path = "support/rpc_memory.rs"]
mod rpc_memory;
use rpc_memory::RpcMemory;

struct Domain;
impl KeyDomain for Domain {
    const TAG: &'static str = "rpc-event-test";
}

struct ServerEnvironment(Arc<MemoryEventJournal>);
impl HasEventJournal for ServerEnvironment {
    type Journal = MemoryEventJournal;
    fn event_journal(&self) -> Arc<Self::Journal> {
        Arc::clone(&self.0)
    }
}

type ClientEnvironment = Arc<InProcessRpcChannel<i64, i64, i64, ServerEnvironment>>;

/// Verify RPC middleware preserves invalidation notifications when its after-hook fails.
fn verify_middleware_after_failure_invalidates(
    memory: &RpcMemory<ServerEnvironment>,
    middleware_client: RpcClient<i64, i64, i64, RpcServerError<i64>>,
    invalidation: &InvalidationKey,
    client_environment: &Arc<ClientEnvironment>,
    subscriber: &effect::Subscription<effect::reactivity::InvalidationBatch>,
) -> Result<(), Box<dyn std::error::Error>> {
    let before = memory.callback.try_clone()?;
    let after = memory.callback.try_clone()?;
    let middleware = RpcClientMiddleware::new(
        &memory.callback,
        middleware_client,
        move |request| {
            let program: Effect<i64, &'static str, ClientEnvironment> =
                effect_sync! { once; storage: &before, body: move || request, };
            program
        },
        move |_| {
            effect_try_sync! { once; storage: &after,
                body: || Err::<i64, _>("after failed"), on_error: std::convert::identity,
            }
        },
    )?;
    let middleware_mutation = RpcMiddlewareMutationAtom::new(
        middleware,
        memory.registry.try_clone()?,
        [invalidation.clone()],
        memory.keys.try_checkout()?,
    )?;
    let after_failed = middleware_mutation.execute(
        &memory.middleware_mutation,
        7,
        RpcCallId::new("after-failed").map_err(|error| format!("middleware call: {error:?}"))?,
        BTreeMap::new(),
    );
    assert!(matches!(
        block_on(
            after_failed.run_with_frames(Arc::clone(client_environment), memory.frames.try_clone()?)
        ),
        Exit::Fail(RpcMiddlewareMutationError::CommittedWithMiddlewareFailure(
            "after failed"
        ))
    ));
    assert!(
        matches!(
            block_on(
                subscriber
                    .take_with_storage(&memory.subscription)
                    .run_with_frames(Arc::clone(client_environment), memory.frames.try_clone()?)
            ),
            Exit::Success(SubscriptionEvent::Item(batch))
                if batch.keys.as_ref() == std::slice::from_ref(invalidation)
        )
    );
    Ok(())
}

/// Build the RPC envelope policy and binary encoding limits for the event-invalidation fixture.
const fn fixture_policies(
    limit: NonZeroUsize,
) -> (ParseLimits, RpcEnvelopePolicy, BinaryLimits) {
    let limits = ParseLimits {
        bytes: limit,
        depth: limit,
        nodes: limit,
        collection: limit,
        issues: limit,
    };
    let policy = RpcEnvelopePolicy {
        frame: FramePolicy {
            maximum_payload: limit,
        },
        json: limits,
    };
    let binary_limits = BinaryLimits {
        bytes: limit,
        depth: limit,
        nodes: limit,
        collection: limit,
        steps: limit,
    };
    (limits, policy, binary_limits)
}

type EventLogMutationFixture = (
    JournalStream,
    Arc<MemoryEventJournal>,
    effect::eventlog::EventLog<i64, i64, i64>,
    effect::rpc::RpcOperation<i64, i64, i64>,
);

fn build_event_log_mutation_fixture(
    limit: NonZeroUsize,
    limits: ParseLimits,
    binary_limits: BinaryLimits,
) -> Result<EventLogMutationFixture, Box<dyn std::error::Error>> {
    let namespace = KeyNamespace::<Domain>::new("events")
        .map_err(|error| format!("event namespace: {error:?}"))?;
    let key = |name: &'static str| {
        StableKey::new(&namespace, [KeySegment::Text(Arc::from(name))])
            .map_err(|error| format!("{name} identity: {error:?}"))
    };
    let journal_id = EventJournalId::from_stable(key("journal")?);
    let aggregate = AggregateId::from_stable(key("aggregate")?);
    let stream = JournalStream {
        journal: journal_id,
        aggregate,
    };
    let journal = Arc::new(MemoryEventJournal::new(MemoryJournalCapacity {
        streams: limit,
        entries_per_stream: limit,
        tombstones_per_stream: limit,
    }));
    let version = NonZeroU64::MIN;
    let identity = |name| {
        BinaryIdentity::new(name, version)
            .map_err(|error| format!("{name} binary identity: {error:?}"))
    };
    let event_definition = event! { group: EventGroupId::new("orders")
    .map_err(|error| format!("event group: {error:?}"))?, tag: EventTag::new("changed").map_err(|error| format!("event tag: {error:?}"))?, version: EventVersion::new(NonZeroU32::MIN), payload: json_i64(), success: json_i64(), error: json_i64(), payload_identity: identity("request")?, success_identity: identity("result")?, error_identity: identity("error")?, limits: binary_limits, };
    let event_log = EventLog::new(event_definition, EventCommitPolicy::SuccessOnly);
    let operation = rpc_operation! { id: OperationId::new("change-order").map_err(|error| format!("RPC operation: {error:?}"))?, version: RpcVersion::new(NonZeroU32::MIN), request: json_i64(), success: json_i64(), error: json_i64(), limits: limits,  };
    Ok((stream, journal, event_log, operation))
}

#[test]
/// Verify RPC mutation publishes invalidation only after its journal append is acknowledged.
fn rpc_mutation_invalidates_only_after_event_append_is_acknowledged()
-> Result<(), Box<dyn std::error::Error>> {
    let limit = NonZeroUsize::MIN.saturating_add(511);
    let (limits, policy, binary_limits) = fixture_policies(limit);
    let (stream, journal, event_log, operation) =
        build_event_log_mutation_fixture(limit, limits, binary_limits)?;
    let namespace = KeyNamespace::<Domain>::new("events")
        .map_err(|error| format!("event namespace: {error:?}"))?;
    let key = |name: &'static str| {
        StableKey::new(&namespace, [KeySegment::Text(Arc::from(name))])
            .map_err(|error| format!("{name} identity: {error:?}"))
    };
    let journal_id = stream.journal.clone();
    let aggregate = stream.aggregate.clone();
    let event_id = EventId::from_stable(key("event")?);
    let server_environment = Arc::new(ServerEnvironment(Arc::clone(&journal)));
    let memory = RpcMemory::<ServerEnvironment>::prepare()?;
    let handler_storage = memory.handler.try_clone()?;
    let handler_frames = memory.frames.try_clone()?;
    let client_operation = operation.clone();
    let handler = rpc_operation! { operation: operation, handler: move |request| {
        if request < 0 {
            return effect_try_sync! { once; storage: &handler_storage,
                body: move || Err(-1), on_error: std::convert::identity,
            };
        }
        let log = event_log.clone();
        let journal = journal_id.clone();
        let aggregate = aggregate.clone();
        let event = event_id.clone();
        let frames = handler_frames.try_clone();
        effect_try_future! { with_env; storage: &handler_storage, body: move |environment, _| {
            let frames = frames.as_ref().map_err(|_| -100).and_then(|frames| frames.try_clone().map_err(|_| -100));
            let invocation = EventInvocation {
                journal: journal.clone(), aggregate: aggregate.clone(), event: event.clone(),
                expected: JournalCursor::new(0), occurred_at: UtcMillis::new(1), payload: Arc::new(request),
            };
            let log = log.clone();
            async move {
                let event = log.execute::<ServerEnvironment, ()>(invocation, move |_| {
                    effect_sync! { once; body: move || Ok::<_, i64>(request + 1), }
                });
                match event.run_with_frames(environment, frames?).await {
                    Exit::Success(EventRunOutcome::Committed { result: Ok(value), .. } | EventRunOutcome::Duplicate { result: Ok(value), .. }) => Ok(value),
                    Exit::Success(_) => Err(-3),
                    Exit::Fail(_) => Err(-2),
                    Exit::Die(_) | Exit::Interrupted | Exit::FinalizationFailed(_) => {
                        std::panic::resume_unwind(Box::new("unexpected event handler termination"))
                    }
                }
            }
        }, }
    }, };
    let server = RpcUnaryServer::new(handler, policy);
    let channel = Arc::new(InProcessRpcChannel::new_with_storage(server, server_environment, &memory.channel, &memory.server, &memory.server_cleanup)?);
    let client = RpcClient::<i64, i64, i64, RpcServerError<i64>>::new(client_operation, policy, NonZeroUsize::MIN, &memory.admission)
        .map_err(|error| format!("RPC client: {error:?}"))?;
    let middleware_client = client.try_clone()?;
    let registry = &memory.registry;
    let invalidation = InvalidationKey::from_stable(key("query")?);
    let mutation = RpcMutationAtom::new(client, registry.try_clone()?, [invalidation.clone()], memory.keys.try_checkout()?)?;
    let client_environment = Arc::new(channel);
    let frames = || memory.frames.try_clone();
    let Exit::Success(subscriber) = block_on(registry.subscribe().run_with_frames(Arc::clone(&client_environment), frames()?)) else {
        return Err("invalidation subscription must succeed".into());
    };
    let failed = mutation.execute(&memory.mutation, -1, RpcCallId::new("rejected").map_err(|error| format!("rejected call: {error:?}"))?, BTreeMap::new());
    assert!(matches!(block_on(failed.run_with_frames(Arc::clone(&client_environment), frames()?)), Exit::Fail(RpcMutationError::Client(_))));
    assert!(matches!(block_on(journal.cursor(stream.clone()).run(Arc::new(()))), Exit::Success(cursor) if cursor.value() == 0));
    let committed = mutation.execute(&memory.mutation, 7, RpcCallId::new("committed").map_err(|error| format!("committed call: {error:?}"))?, BTreeMap::new());
    assert!(matches!(block_on(committed.run_with_frames(Arc::clone(&client_environment), frames()?)), Exit::Success(8)));
    assert!(matches!(block_on(journal.cursor(stream.clone()).run(Arc::new(()))), Exit::Success(cursor) if cursor.value() == 1));
    assert!(matches!(block_on(subscriber.take_with_storage(&memory.subscription).run_with_frames(Arc::clone(&client_environment), frames()?)), Exit::Success(SubscriptionEvent::Item(batch)) if batch.keys.as_ref() == std::slice::from_ref(&invalidation)));
    verify_middleware_after_failure_invalidates(&memory, middleware_client, &invalidation, &client_environment, &subscriber)?;
    assert!(matches!(block_on(registry.shutdown(effect::PubSubShutdown::Discard).run_with_frames(Arc::clone(&client_environment), frames()?)), Exit::Success(true)));
    let acknowledged_without_notification = mutation.execute(&memory.mutation, 7, RpcCallId::new("retry").map_err(|error| format!("retry call: {error:?}"))?, BTreeMap::new());
    assert!(matches!(block_on(acknowledged_without_notification.run_with_frames(client_environment, frames()?)), Exit::Fail(RpcMutationError::CommittedWithoutInvalidation(_))));
    assert!(matches!(block_on(journal.cursor(stream).run(Arc::new(()))), Exit::Success(cursor) if cursor.value() == 1));
    Ok(())
}
