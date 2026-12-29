extern crate effect as fx;

#[path = "support/scope_memory.rs"]
mod scope_memory;

use effect::{
    effect, effect_die, effect_future, effect_scope, effect_sync, effect_try_sync, entity,
    rpc_operation, rpc_stream_operation,
};
use serde_json::json;
#[path = "support/campaign_report.rs"]
mod campaign_report;

use effect::cluster::{
    ClusterAddress, ClusterEntityId, ClusterEntityType, ClusterExecutor, ClusterShardId,
    EntityDispatchError, ReplyKind,
};
use effect::encoding::{FrameDecoder, FramePolicy};
use effect::memory::{BufferView, Bytes, MemoryPlan, Partition, RegionId};
use effect::rpc::{
    HasRpcStreamConnector, OperationId, RpcCallId, RpcEnvelope, RpcEnvelopeKind, RpcEnvelopePolicy,
    RpcProduced, RpcServerError, RpcStreamClient, RpcStreamConnector, RpcStreamError,
    RpcStreamItem, RpcStreamProducer, RpcStreamServer, RpcStreamServerError, RpcStreamSession,
    RpcUnaryServer, RpcVersion,
};
use effect::{
    Effect, Exit, JsonValue, KeyDomain, KeyNamespace, KeySegment, ParseLimits, StableKey, json_i64,
};
use futures_executor::block_on;
use std::collections::{BTreeMap, VecDeque};
use std::num::{NonZeroU32, NonZeroU64, NonZeroUsize};
use std::sync::{
    Arc, Mutex,
    atomic::{AtomicUsize, Ordering},
};

struct Domain;
impl KeyDomain for Domain {
    const TAG: &'static str = "rpc-cluster-test";
}

const fn rpc_policy(limit: NonZeroUsize) -> RpcEnvelopePolicy {
    RpcEnvelopePolicy {
        frame: FramePolicy {
            maximum_payload: limit,
        },
        json: ParseLimits {
            bytes: limit,
            depth: limit,
            nodes: limit,
            collection: limit,
            issues: limit,
        },
    }
}

fn load_campaign_config() -> Result<JsonValue, Box<dyn std::error::Error>> {
    let configured = std::env::var_os("EFFECT_CAMPAIGN_CONFIG").map_or_else(
        || std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/feature_campaigns.json"),
        std::path::PathBuf::from,
    );
    Ok(std::fs::read_to_string(configured)?.parse()?)
}

fn decode_single_frame(
    bytes: &[u8],
    policy: RpcEnvelopePolicy,
    label: &str,
) -> Result<RpcEnvelope, String> {
    let mut decoder = FrameDecoder::new(policy.frame);
    let frames = decoder
        .push(bytes)
        .map_err(|error| format!("{label} frames: {error:?}"))?;
    decoder
        .finish()
        .map_err(|error| format!("{label} framing: {error:?}"))?;
    if frames.len() != 1 {
        return Err(format!("{label}: expected 1 frame, got {}", frames.len()));
    }
    let first = frames
        .first()
        .ok_or_else(|| format!("missing {label} frame"))?;
    RpcEnvelope::decode(first, policy).map_err(|error| format!("{label} envelope: {error:?}"))
}

fn encode_dispatch_request(
    operation_name: &'static str,
    revision: RpcVersion,
    policy: RpcEnvelopePolicy,
    value: i64,
) -> Result<Vec<u8>, String> {
    RpcEnvelope {
        operation: OperationId::new(operation_name)
            .map_err(|error| format!("request operation identity: {error:?}"))?,
        version: revision,
        call: RpcCallId::new("call")
            .map_err(|error| format!("request call identity: {error:?}"))?,
        kind: RpcEnvelopeKind::Request,
        sequence: None,
        payload: JsonValue::from(value),
        metadata: BTreeMap::new(),
    }
    .encode(policy)
    .map_err(|error| format!("request envelope: {error:?}"))?
    .into_bytes()
    .map_err(|error| format!("request frame: {error:?}"))
}

fn make_dispatch_address(
    entity_type: ClusterEntityType,
) -> Result<(ClusterAddress, Arc<[u8]>), String> {
    let namespace = KeyNamespace::<Domain>::new("entities")
        .map_err(|error| format!("entity namespace: {error:?}"))?;
    let expected = StableKey::new(&namespace, [KeySegment::Text(Arc::from("expected"))])
        .map_err(|error| format!("expected identity: {error:?}"))?;
    let shard = StableKey::new(&namespace, [KeySegment::Text(Arc::from("shard"))])
        .map_err(|error| format!("shard identity: {error:?}"))?;
    let expected_bytes: Arc<[u8]> = Arc::from(expected.as_bytes());
    let address = ClusterAddress {
        entity_type,
        entity: ClusterEntityId::from_stable(expected),
        shard: ClusterShardId::from_stable(shard),
    };
    Ok((address, expected_bytes))
}

fn make_entity_id(name: &'static str) -> Result<ClusterEntityId, String> {
    let namespace = KeyNamespace::<Domain>::new("entities")
        .map_err(|error| format!("entity namespace: {error:?}"))?;
    let key = StableKey::new(&namespace, [KeySegment::Text(Arc::from(name))])
        .map_err(|error| format!("{name} identity: {error:?}"))?;
    Ok(ClusterEntityId::from_stable(key))
}

fn build_dispatch_memory(region: RegionId) -> Result<effect::memory::PreparedMemory<'static>, String> {
    let capacity = Bytes::new(65536);
    MemoryPlan::new(
        capacity,
        &[Partition {
            id: region,
            capacity,
        }],
    )
    .and_then(|plan| plan.metadata(region))
    .and_then(MemoryPlan::prepare)
    .map_err(|error| format!("request memory: {error:?}"))
}

#[test]
/// Checks that framed dispatch validates the destination before invoking the typed handler.
fn framed_rpc_dispatch_checks_address_before_invoking_typed_handler() -> Result<(), String> {
    let policy = rpc_policy(NonZeroUsize::MIN.saturating_add(511));
    let operation_id =
        OperationId::new("increment").map_err(|error| format!("operation identity: {error:?}"))?;
    let revision = RpcVersion::new(NonZeroU32::MIN);
    let operation = rpc_operation! { id: operation_id, version: revision, request: json_i64(), success: json_i64(), error: json_i64(), limits: policy.json,  };
    let calls = Arc::new(AtomicUsize::new(0));
    let witness = Arc::clone(&calls);
    let handler = rpc_operation! { operation: operation, handler: move |request| {
        let witness = Arc::clone(&witness);
        if request < 0 {
            { let __dsl_program: Effect < i64 , i64 , () > = effect_try_sync! { body: { let __dsl_error = move || {
                witness.fetch_add(1, Ordering::SeqCst);
                request
            }; move || Err(__dsl_error()) }, on_error: ::core::convert::identity, }; __dsl_program }
        } else {
            { let __dsl_program: Effect < i64 , i64 , () > = effect_sync! { once; body: move || {
                witness.fetch_add(1, Ordering::SeqCst);
                request + 1
            }, }; __dsl_program }
        }
    }, };
    let entity_type =
        ClusterEntityType::new("counter").map_err(|error| format!("entity type: {error:?}"))?;
    let (address, expected_bytes) = make_dispatch_address(entity_type.clone())?;
    let dispatcher = entity! { dispatcher: policy, entity_type: entity_type, handler: handler, accepts: move |addr, _| addr.entity.as_bytes() == expected_bytes.as_ref(), }
        .map_err(|error| format!("addressed dispatcher: {error:?}"))?;
    let region = RegionId::named("rpc-dispatch-wire");
    let memory = build_dispatch_memory(region)?;
    let input = memory
        .buffers(region, 2, Bytes::new(4096))
        .map_err(|error| format!("request buffers: {error:?}"))?;
    let _sealed = memory.seal();
    let encode = |bytes: &[u8]| -> Result<BufferView<'static>, String> {
        let mut lease = input
            .try_checkout()
            .map_err(|error| format!("request buffer: {error:?}"))?;
        lease.clear();
        lease
            .extend_from_slice(bytes)
            .map_err(|error| format!("request bytes: {error:?}"))?;
        Ok(BufferView::new(lease.share()))
    };
    let funding = scope_memory::ScopeMemory::<EntityDispatchError>::prepare_parallel(8, 4)
        .map_err(|error| format!("dispatch run authority: {error:?}"))?;
    let frames = || {
        funding
            .frames
            .try_clone()
            .map_err(|error| format!("dispatch frames: {error:?}"))
    };
    let mut wrong = address.clone();
    wrong.entity = make_entity_id("wrong")?;
    let valid_req = encode_dispatch_request("increment", revision, policy, 41)?;
    let mismatch = block_on(dispatcher.execute(wrong, encode(&valid_req)?).run_with_frames(Arc::new(()), frames()?));
    assert!(matches!(mismatch, Exit::Fail(EntityDispatchError::AddressMismatch)));
    assert_eq!(calls.load(Ordering::SeqCst), 0);
    let call_outcome = block_on(dispatcher.execute(address.clone(), encode(&valid_req)?).run_with_frames(Arc::new(()), frames()?));
    let Exit::Success(success) = call_outcome else {
        return Err(format!("dispatch must succeed: {call_outcome:?}; run pools: {:?}", funding.frames.usage()));
    };
    assert_eq!(success.kind, ReplyKind::Success);
    let envelope = decode_single_frame(&success.payload, policy, "reply")?;
    assert_eq!(envelope.kind, RpcEnvelopeKind::Success);
    assert_eq!(envelope.payload, JsonValue::from(42));
    let neg_req = encode_dispatch_request("increment", revision, policy, -7)?;
    let Exit::Success(failure) = block_on(dispatcher.execute(address.clone(), encode(&neg_req)?).run_with_frames(Arc::new(()), frames()?)) else {
        return Err(String::from("expected a domain reply"));
    };
    assert_eq!(failure.kind, ReplyKind::DomainError);
    let unknown = encode_dispatch_request("missing", revision, policy, 41)?;
    let unknown_exit = block_on(dispatcher.execute(address.clone(), encode(&unknown)?).run_with_frames(Arc::new(()), frames()?));
    assert!(matches!(unknown_exit, Exit::Fail(EntityDispatchError::UnknownOperation { .. })));
    let wire_exit = block_on(dispatcher.execute(address, encode(b"truncated")?).run_with_frames(Arc::new(()), frames()?));
    assert!(matches!(wire_exit, Exit::Fail(EntityDispatchError::Wire(_))));
    assert_eq!(calls.load(Ordering::SeqCst), 2);
    Ok(())
}

/// Looks up an unsigned RPC campaign setting by its configuration path.
fn campaign_number(value: &JsonValue, path: &[&str]) -> Result<u64, String> {
    path.iter()
        .try_fold(value, |current, segment| current.get(*segment))
        .and_then(JsonValue::as_u64)
        .ok_or_else(|| format!("configured RPC workload: {path:?}"))
}

/// Advances the seeded xorshift generator for RPC workload choices.
const fn campaign_next(state: &mut u64) -> u64 {
    *state ^= *state << 13;
    *state ^= *state >> 7;
    *state ^= *state << 17;
    *state
}

fn build_unary_request_bytes(
    operation_id: &OperationId,
    version: RpcVersion,
    call: &RpcCallId,
    choice: usize,
    kind: RpcEnvelopeKind,
    request: i64,
    policy: RpcEnvelopePolicy,
) -> Result<Vec<u8>, String> {
    if choice == 3 {
        return Ok(Vec::new());
    }
    let envelope = RpcEnvelope {
        operation: if choice == 4 {
            OperationId::new("campaign-other-operation")
                .map_err(|error| format!("other operation: {error:?}"))?
        } else {
            operation_id.clone()
        },
        version: if choice == 5 {
            RpcVersion::new(version.value().saturating_add(1))
        } else {
            version
        },
        call: call.clone(),
        kind,
        sequence: None,
        payload: JsonValue::from(request),
        metadata: BTreeMap::new(),
    };
    envelope
        .encode(policy)
        .map_err(|error| format!("campaign envelope: {error:?}"))?
        .into_bytes()
        .map_err(|error| format!("campaign frame: {error:?}"))
}

fn verify_unary_outcome<E>(
    actual: Exit<effect::encoding::FrameParts, RpcServerError<E>>,
    choice: usize,
    request: i64,
    call: &RpcCallId,
    operation_id: &OperationId,
    version: RpcVersion,
    policy: RpcEnvelopePolicy,
) -> Result<usize, Box<dyn std::error::Error>> {
    match choice {
        0..=2 => {
            let Exit::Success(frame) = actual else {
                return Err("valid call rejected".into());
            };
            let encoded = frame
                .into_bytes()
                .map_err(|error| format!("response frame: {error:?}"))?;
            let response = decode_single_frame(&encoded, policy, "response")?;
            assert_eq!(response.call, *call);
            assert_eq!(response.operation, *operation_id);
            assert_eq!(response.version, version);
            assert_eq!(
                response.kind,
                if request < 0 {
                    RpcEnvelopeKind::DomainError
                } else {
                    RpcEnvelopeKind::Success
                }
            );
            assert_eq!(
                response.payload,
                JsonValue::from(if request < 0 { request } else { request + 1 })
            );
            Ok(1)
        }
        3 => {
            assert!(matches!(actual, Exit::Fail(RpcServerError::MissingRequest)));
            Ok(0)
        }
        4 | 5 => {
            assert!(matches!(
                actual,
                Exit::Fail(RpcServerError::OperationMismatch)
            ));
            Ok(0)
        }
        6 => {
            assert!(matches!(
                actual,
                Exit::Fail(RpcServerError::UnexpectedRequestKind(
                    RpcEnvelopeKind::Success
                ))
            ));
            Ok(0)
        }
        _ => Err("invalid case index".into()),
    }
}

#[test]
/// Checks generated unary RPC histories for reply correlation and for gating handler invocation on admission.
fn configured_rpc_unary_histories_preserve_correlation_and_handler_gate()
-> Result<(), Box<dyn std::error::Error>> {
    let config = load_campaign_config()?;
    let seeds = campaign_number(&config, &["campaigns", "rpc", "seeds"])?;
    let transitions = campaign_number(&config, &["campaigns", "rpc", "transitions"])?;
    let bytes = usize::try_from(campaign_number(&config, &["budgets", "bytes"])?)?;
    let limit = NonZeroUsize::new(bytes).ok_or("zero byte budget")?;
    assert!(seeds >= 1_000 && transitions >= 100);
    let policy = rpc_policy(limit);
    let operation_id = OperationId::new("campaign-rpc-increment")
        .map_err(|error| format!("operation identity: {error:?}"))?;
    let version = RpcVersion::new(NonZeroU32::MIN);
    let operation = rpc_operation! { id: operation_id.clone(), version: version, request: json_i64(), success: json_i64(), error: json_i64(), limits: policy.json,  };
    let invocations = Arc::new(AtomicUsize::new(0));
    let observed = Arc::clone(&invocations);
    let server = RpcUnaryServer::new(
        rpc_operation! { operation: operation, handler: move |request| {
            observed.fetch_add(1, Ordering::SeqCst);
            { let __dsl_program: Effect < i64 , i64 , () > = effect_try_sync! { once; body: { let __dsl_result = if request < 0 {
                Err(request)
            } else {
                Ok(request + 1)
            }; move || __dsl_result }, on_error: ::core::convert::identity, }; __dsl_program }
        }, },
        policy,
    );
    let cases = [
        RpcEnvelopeKind::Request,
        RpcEnvelopeKind::Request,
        RpcEnvelopeKind::Request,
        RpcEnvelopeKind::Request,
        RpcEnvelopeKind::Request,
        RpcEnvelopeKind::Request,
        RpcEnvelopeKind::Success,
    ];
    let mut coverage = vec![0_u64; cases.len()];
    let mut handled = 0_usize;
    for seed in 0..seeds {
        let mut state = campaign_number(&config, &["seed"])?
            .wrapping_add(seed)
            .max(1);
        for transition in 0..transitions {
            let choice = usize::try_from(campaign_next(&mut state) % cases.len() as u64)?;
            *coverage.get_mut(choice).ok_or("invalid case index")? += 1;
            let value = i64::try_from(campaign_next(&mut state) % transitions)?;
            let request = if choice == 1 { -value - 1 } else { value };
            let call = RpcCallId::new(format!("campaign-call-{}", transition % transitions))
                .map_err(|error| format!("call identity: {error:?}"))?;
            let kind = *cases.get(choice).ok_or("invalid case index")?;
            let bytes =
                build_unary_request_bytes(&operation_id, version, &call, choice, kind, request, policy)?;
            let actual = block_on(server.handle(bytes).run(Arc::new(())));
            handled += verify_unary_outcome(
                actual,
                choice,
                request,
                &call,
                &operation_id,
                version,
                policy,
            )?;
            assert_eq!(invocations.load(Ordering::SeqCst), handled);
        }
    }
    assert!(coverage.iter().all(|count| *count > 0));
    campaign_report::completed(
        "rpc_unary",
        &json!({
            "seeds": seeds, "transitions": transitions, "coverage": coverage,
        }),
    )?;
    Ok(())
}

struct ScriptedStreamSession {
    incoming: Arc<Mutex<VecDeque<Option<Vec<u8>>>>>,
    sent: Arc<Mutex<Vec<Vec<u8>>>>,
    closes: Arc<AtomicUsize>,
}

impl RpcStreamSession for ScriptedStreamSession {
    type Error = ();

    fn send(&self, frame: effect::encoding::FrameParts) -> Effect<(), Self::Error> {
        let sent = Arc::clone(&self.sent);
        effect_try_sync! { once; body: move || {
            let bytes = frame.into_bytes().map_err(|_| ())?;
            sent.lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .push(bytes);
            Ok(())
        }, on_error: std::convert::identity, }
    }

    fn receive_frame(&self) -> Effect<Option<Vec<u8>>, Self::Error> {
        let incoming = Arc::clone(&self.incoming);
        effect_sync! { body: move || {
            incoming
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .pop_front()
                .flatten()
        }, }
    }

    fn close(&self) -> Effect<(), Self::Error> {
        let closes = Arc::clone(&self.closes);
        effect_sync! { body: move || {
            closes.fetch_add(1, Ordering::SeqCst);
        }, }
    }
}

struct ScriptedStreamConnector(Arc<ScriptedStreamSession>);

impl RpcStreamConnector for ScriptedStreamConnector {
    type Error = ();
    type Session = ScriptedStreamSession;

    fn open(&self) -> Effect<Arc<Self::Session>, Self::Error> {
        let session = Arc::clone(&self.0);
        effect_sync! { body: move || Arc::clone(&session), }
    }
}

/// Provisions bounded backing for scripted RPC recipes and their run frames.
fn scripted_recipe_storage() -> Result<
    (
        effect::memory::PreparedMemory<'static>,
        effect::memory::FramePool<'static>,
        effect::memory::RunFrames,
    ),
    String,
> {
    use effect::memory::{Bytes, MemoryError, MemoryPlan, Partition, RegionId, RunFrames};
    let region = RegionId::named("scripted-rpc-recipes");
    let capacity = Bytes::new(4 * 1024 * 1024);
    let prepared = (|| -> Result<_, MemoryError> {
        let memory = MemoryPlan::new(
            capacity,
            &[Partition {
                id: region,
                capacity,
            }],
        )?
        .metadata(region)?
        .alignment(64)?
        .prepare()?;
        let layout = std::alloc::Layout::from_size_align(4096, 64)
            .map_err(|_| MemoryError::InvalidLayout)?;
        let recipes = memory.frames(region, 64, layout)?;
        // The server's scoped execution frame needs 4,880 bytes; its recipes
        // fit the separately bounded 4 KiB construction frames.
        let runtime_layout = std::alloc::Layout::from_size_align(8192, 64)
            .map_err(|_| MemoryError::InvalidLayout)?;
        let frames = RunFrames::new(
            memory.frames(region, 128, runtime_layout)?,
            memory.frames(region, 64, runtime_layout)?,
        )?
        .with_cancellation(&memory, region, 4, 16)?;
        Ok((memory, recipes, frames))
    })();
    prepared.map_err(|error| format!("scripted RPC storage: {error:?}"))
}

struct StreamEnvironment {
    connector: Arc<ScriptedStreamConnector>,
    recipes: effect::memory::FramePool<'static>,
    frames: effect::memory::RunFrames,
}

impl HasRpcStreamConnector for StreamEnvironment {
    type Connector = ScriptedStreamConnector;

    fn rpc_stream_connector(&self) -> Arc<Self::Connector> {
        Arc::clone(&self.connector)
    }
}

/// Encodes a scripted stream envelope carrying the fixture's numeric data payload.
fn stream_frame(
    operation: OperationId,
    version: RpcVersion,
    call: RpcCallId,
    kind: RpcEnvelopeKind,
    sequence: Option<NonZeroU64>,
    policy: RpcEnvelopePolicy,
) -> Result<Vec<u8>, String> {
    RpcEnvelope {
        operation,
        version,
        call,
        kind,
        sequence,
        payload: JsonValue::from(42),
        metadata: BTreeMap::new(),
    }
    .encode(policy)
    .map_err(|error| format!("scripted response envelope: {error:?}"))?
    .into_bytes()
    .map_err(|error| format!("scripted response frame: {error:?}"))
}

/// Encodes a scripted control envelope carrying a null payload.
fn control_frame(
    operation: OperationId,
    version: RpcVersion,
    call: RpcCallId,
    kind: RpcEnvelopeKind,
    sequence: Option<NonZeroU64>,
    policy: RpcEnvelopePolicy,
) -> Result<Vec<u8>, String> {
    RpcEnvelope {
        operation,
        version,
        call,
        kind,
        sequence,
        payload: JsonValue::Null,
        metadata: BTreeMap::new(),
    }
    .encode(policy)
    .map_err(|error| format!("scripted control envelope: {error:?}"))?
    .into_bytes()
    .map_err(|error| format!("scripted control frame: {error:?}"))
}

fn build_stream_incoming(
    choice: usize,
    operation: &OperationId,
    version: RpcVersion,
    call: &RpcCallId,
    policy: RpcEnvelopePolicy,
) -> Result<VecDeque<Option<Vec<u8>>>, String> {
    let first = NonZeroU64::MIN;
    let second = first.saturating_add(1);
    let chunk = |sequence, call: RpcCallId| {
        stream_frame(
            operation.clone(),
            version,
            call,
            RpcEnvelopeKind::StreamChunk,
            Some(sequence),
            policy,
        )
    };
    let terminal = || {
        stream_frame(
            operation.clone(),
            version,
            call.clone(),
            RpcEnvelopeKind::StreamEnd,
            None,
            policy,
        )
    };
    match choice {
        0 | 2 => Ok(VecDeque::from([
            Some(chunk(first, call.clone())?),
            Some(terminal()?),
        ])),
        1 => Ok(VecDeque::from([Some(chunk(second, call.clone())?)])),
        3 => Ok(VecDeque::from([
            Some(chunk(first, call.clone())?),
            Some(chunk(first, call.clone())?),
        ])),
        4 => Ok(VecDeque::from([None])),
        5 => Ok(VecDeque::from([Some(chunk(
            first,
            RpcCallId::new("other-call").map_err(|error| format!("other call: {error:?}"))?,
        )?)])),
        6 => Ok(VecDeque::new()),
        _ => Err(String::from("invalid scenario index")),
    }
}

fn build_server_incoming(
    choice: usize,
    operation: &OperationId,
    version: RpcVersion,
    call: &RpcCallId,
    policy: RpcEnvelopePolicy,
) -> Result<VecDeque<Option<Vec<u8>>>, String> {
    let first = NonZeroU64::MIN;
    let second = first.saturating_add(1);
    let request_operation = if choice == 6 {
        OperationId::new("other-stream-operation")
            .map_err(|error| format!("other stream operation: {error:?}"))?
    } else {
        operation.clone()
    };
    let request = if choice == 5 {
        Vec::new()
    } else {
        stream_frame(
            request_operation,
            version,
            call.clone(),
            RpcEnvelopeKind::Request,
            None,
            policy,
        )?
    };
    let control = match choice {
        0 => Some(control_frame(
            operation.clone(),
            version,
            call.clone(),
            RpcEnvelopeKind::Acknowledge,
            Some(first),
            policy,
        )?),
        1 => Some(control_frame(
            operation.clone(),
            version,
            call.clone(),
            RpcEnvelopeKind::Acknowledge,
            Some(second),
            policy,
        )?),
        2 => Some(control_frame(
            operation.clone(),
            version,
            call.clone(),
            RpcEnvelopeKind::Cancel,
            None,
            policy,
        )?),
        4 => Some(control_frame(
            operation.clone(),
            version,
            RpcCallId::new("other-control-call")
                .map_err(|error| format!("other control call: {error:?}"))?,
            RpcEnvelopeKind::Acknowledge,
            Some(first),
            policy,
        )?),
        3 | 5 | 6 => None,
        _ => return Err(String::from("invalid scenario index")),
    };
    Ok(VecDeque::from([Some(request), control]))
}

fn verify_stream_client_outbound(
    session: &ScriptedStreamSession,
    choice: usize,
    operation: &OperationId,
    version: RpcVersion,
    call: &RpcCallId,
    policy: RpcEnvelopePolicy,
) -> Result<(), String> {
    let first = NonZeroU64::MIN;
    assert_eq!(session.closes.load(Ordering::SeqCst), 1);
    let sent = session
        .sent
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner);
    assert_eq!(
        sent.len(),
        if matches!(choice, 0 | 2 | 3 | 6) {
            2
        } else {
            1
        }
    );
    for (index, bytes) in sent.iter().enumerate() {
        let message = decode_single_frame(bytes, policy, "outbound")?;
        assert_eq!(message.call, *call);
        assert_eq!(message.operation, *operation);
        assert_eq!(message.version, version);
        assert_eq!(
            message.kind,
            if index == 0 {
                RpcEnvelopeKind::Request
            } else if choice == 6 {
                RpcEnvelopeKind::Cancel
            } else {
                RpcEnvelopeKind::Acknowledge
            }
        );
        assert_eq!(
            message.sequence,
            if index == 1 && choice != 6 {
                Some(first)
            } else {
                None
            }
        );
    }
    drop(sent);
    Ok(())
}

fn is_expected_server_exit(
    outcome: &Exit<(), RpcStreamServerError<i64, ()>>,
    choice: usize,
) -> Result<bool, String> {
    let first = NonZeroU64::MIN;
    let second = first.saturating_add(1);
    match choice {
        0 => Ok(matches!(outcome, Exit::Success(()))),
        1 => Ok(matches!(
            outcome,
            Exit::Fail(RpcStreamServerError::SequenceMismatch { expected, actual })
                if *expected == first && *actual == second
        )),
        2 => Ok(matches!(outcome, Exit::Fail(RpcStreamServerError::Cancelled))),
        3 => Ok(matches!(
            outcome,
            Exit::Fail(RpcStreamServerError::Disconnected)
        )),
        4 => Ok(matches!(
            outcome,
            Exit::Fail(RpcStreamServerError::CorrelationMismatch)
        )),
        5 => Ok(matches!(outcome, Exit::Fail(RpcStreamServerError::Wire(_)))),
        6 => Ok(matches!(
            outcome,
            Exit::Fail(RpcStreamServerError::OperationMismatch)
        )),
        _ => Err(String::from("invalid scenario index")),
    }
}

fn verify_stream_server_sent(
    session: &ScriptedStreamSession,
    choice: usize,
    operation: &OperationId,
    version: RpcVersion,
    call: &RpcCallId,
    policy: RpcEnvelopePolicy,
) -> Result<(), String> {
    let first = NonZeroU64::MIN;
    assert_eq!(session.closes.load(Ordering::SeqCst), 1);
    let server_sent = session
        .sent
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner);
    assert_eq!(
        server_sent.len(),
        if choice == 0 {
            2
        } else {
            usize::from(choice <= 4)
        }
    );
    for (index, bytes) in server_sent.iter().enumerate() {
        let message = decode_single_frame(bytes, policy, "server")?;
        assert_eq!(message.operation, *operation);
        assert_eq!(message.call, *call);
        assert_eq!(message.version, version);
        assert_eq!(
            message.kind,
            if index == 0 {
                RpcEnvelopeKind::StreamChunk
            } else {
                RpcEnvelopeKind::StreamEnd
            }
        );
        assert_eq!(message.sequence, if index == 0 { Some(first) } else { None });
        assert_eq!(
            message.payload,
            JsonValue::from(if index == 0 { 43 } else { 44 })
        );
    }
    drop(server_sent);
    Ok(())
}

fn run_stream_client_scenario(
    choice: usize,
    client: Arc<RpcStreamClient<i64, i64, i64, i64, ()>>,
    call: RpcCallId,
    environment: &Arc<StreamEnvironment>,
    scopes: &scope_memory::ScopeMemory<RpcStreamError<i64, ()>>,
) -> Result<Exit<bool, RpcStreamError<i64, ()>>, Box<dyn std::error::Error>> {
    let first = NonZeroU64::MIN;
    let second = first.saturating_add(1);
    let construction = effect! { construction; environment: &**environment, select: |env| &env.recipes, on_capacity: RpcStreamError::Memory, }
        .map_err(|error| format!("RPC construction: {error:?}"))?;
    let construction = effect! { retain_construction; storage: &construction, };
    let outer = scopes
        .construction(RpcStreamError::Memory)
        .map_err(|error| format!("stream scope construction: {error:?}"))?;
    let body_storage = Arc::new(outer.try_clone()?);
    let body_scopes = Arc::new(scopes.scopes.try_clone()?);
    let program: Effect<bool, RpcStreamError<i64, ()>, StreamEnvironment> = effect_scope! {
        storage: &outer, execution: &scopes.execution,
        body: move |scope| {
            let client = Arc::clone(&client);
            let call = call.clone();
            let construction = construction.clone();
            let scope = match scope.try_clone() {
                Ok(cloned) => Arc::new(cloned),
                Err(error) => {
                    return effect::effect_from_result! {
                        once;
                        result: Err(RpcStreamError::Memory(error)),
                    };
                }
            };
            effect! {
                storage: body_storage.as_ref(); scopes: body_scopes.as_ref();
                let client = client.clone(); let call = call.clone(); let construction = construction.clone(); let scope = Arc::clone(&scope);
                let storage = construction?;
                let reader = client.open(&storage, &scope, 0, call, BTreeMap::new())?;
                match choice {
                    0 | 2 => {
                        let after_chunk = effect::effect_from_result! { once; result: reader.try_clone().map_err(RpcStreamError::Memory), }?;
                        let item = reader.next::<StreamEnvironment>(&storage)?;
                        let valid_chunk = matches!(item, RpcStreamItem::Chunk { sequence, value } if sequence == first && value == 42);
                        let after_ack = effect::effect_from_result! { once; result: after_chunk.try_clone().map_err(RpcStreamError::Memory), }?;
                        let blocked = if choice == 2 {
                            let result = after_chunk.next::<StreamEnvironment>(&storage).either()?;
                            matches!(result, Err(RpcStreamError::AcknowledgementRequired(sequence)) if sequence == first)
                        } else { true };
                        let after_ack = effect::effect_from_result! { once; result: after_ack.try_clone().map_err(RpcStreamError::Memory), }?;
                        after_ack.acknowledge::<StreamEnvironment>(first, &storage)?;
                        let item = after_ack.next::<StreamEnvironment>(&storage)?;
                        valid_chunk && blocked && matches!(item, RpcStreamItem::Terminal(42))
                    }
                    1 => {
                        let result = reader.next::<StreamEnvironment>(&storage).either()?;
                        matches!(result, Err(RpcStreamError::SequenceMismatch { expected, actual }) if expected == first && actual == second)
                    }
                    3 => {
                        let after_chunk = effect::effect_from_result! { once; result: reader.try_clone().map_err(RpcStreamError::Memory), }?;
                        reader.next::<StreamEnvironment>(&storage)?;
                        let after_ack = effect::effect_from_result! { once; result: after_chunk.try_clone().map_err(RpcStreamError::Memory), }?;
                        after_chunk.acknowledge::<StreamEnvironment>(first, &storage)?;
                        let result = after_ack.next::<StreamEnvironment>(&storage).either()?;
                        matches!(result, Err(RpcStreamError::SequenceMismatch { expected, actual }) if expected == second && actual == first)
                    }
                    4 => {
                        let result = reader.next::<StreamEnvironment>(&storage).either()?;
                        matches!(result, Err(RpcStreamError::Disconnected))
                    }
                    5 => {
                        let result = reader.next::<StreamEnvironment>(&storage).either()?;
                        matches!(result, Err(RpcStreamError::CorrelationMismatch))
                    }
                    6 => { reader.cancel::<StreamEnvironment>(&storage)?; true }
                    _ => effect_die! { defect: effect::Defect::new("invalid scenario index"), }?,
                }
            }
        },
    };
    Ok(block_on(
        program.run_with_frames(Arc::clone(environment), scopes.frames.try_clone()?),
    ))
}

fn make_stream_session(incoming: VecDeque<Option<Vec<u8>>>) -> Arc<ScriptedStreamSession> {
    Arc::new(ScriptedStreamSession {
        incoming: Arc::new(Mutex::new(incoming)),
        sent: Arc::new(Mutex::new(Vec::new())),
        closes: Arc::new(AtomicUsize::new(0)),
    })
}

fn make_stream_client(
    operation: &OperationId,
    version: RpcVersion,
    policy: RpcEnvelopePolicy,
) -> Arc<RpcStreamClient<i64, i64, i64, i64, ()>> {
    Arc::new(RpcStreamClient::new(
        rpc_stream_operation! { id: operation.clone(), version: version, request: json_i64(), chunk: json_i64(), terminal: json_i64(), error: json_i64(), limits: policy.json,  },
        policy,
    ))
}

fn prepare_stream_scopes()
-> Result<scope_memory::ScopeMemory<RpcStreamError<i64, ()>>, String> {
    scope_memory::ScopeMemory::prepare_with_limits(
        effect::PreparedScopeLimits {
            finalizers: 8,
            segments: 2,
        },
        4,
    )
    .map_err(|error| format!("stream scopes: {error:?}"))
}

fn expected_server_pulls(choice: usize) -> usize {
    if choice == 0 {
        2
    } else {
        usize::from(choice <= 4)
    }
}

#[test]
/// Checks generated stream histories for acknowledgement ordering and scoped ownership.
fn configured_rpc_stream_histories_preserve_acknowledgement_and_scope()
-> Result<(), Box<dyn std::error::Error>> {
    let config = load_campaign_config()?;
    let seeds = campaign_number(&config, &["campaigns", "rpc", "seeds"])?;
    let transitions = campaign_number(&config, &["campaigns", "rpc", "transitions"])?;
    let limit = NonZeroUsize::new(usize::try_from(campaign_number(&config, &["budgets", "bytes"])?)?)
        .ok_or("zero byte budget")?;
    let policy = rpc_policy(limit);
    let operation = OperationId::new("campaign-rpc-stream")
        .map_err(|error| format!("stream operation: {error:?}"))?;
    let version = RpcVersion::new(NonZeroU32::MIN);
    let client = make_stream_client(&operation, version, policy);
    let observed_pulls = Arc::new(AtomicUsize::new(0));
    let pulls = Arc::clone(&observed_pulls);
    let server = RpcStreamServer::new(
        rpc_stream_operation! { operation: rpc_stream_operation! { id: operation.clone(), version: version, request: json_i64(), chunk: json_i64(), terminal: json_i64(), error: json_i64(), limits: policy.json,  }, handler: move |request, _| {
            let pulls = Arc::clone(&pulls);
            effect_sync! { once; body: move || {
                let local = Arc::new(AtomicUsize::new(0));
                RpcStreamProducer::new(move || {
                    let local = Arc::clone(&local);
                    let pulls = Arc::clone(&pulls);
                    let program: Effect<RpcProduced<i64, i64>, i64, StreamEnvironment> = effect_sync! { body: move || {
                        pulls.fetch_add(1, Ordering::SeqCst);
                        if local.fetch_add(1, Ordering::SeqCst) == 0 {
                            RpcProduced::Chunk(request + 1)
                        } else {
                            RpcProduced::Terminal(request + 2)
                        }
                    }, };
                    program
                })
            }, }
        }, },
        policy,
    );
    let scenarios = ["ordered", "reordered", "ack-required", "duplicate", "disconnect", "wrong-call", "cancel"];
    let mut coverage = vec![0_u64; scenarios.len()];
    let (memory, recipes, frames) = scripted_recipe_storage()?;
    let _sealed = memory.seal();
    let scopes = prepare_stream_scopes()?;
    let server_scopes = scope_memory::ScopeMemory::prepare(8, 4)
        .map_err(|error| format!("server scopes: {error:?}"))?;
    for seed in 0..seeds {
        let mut state = campaign_number(&config, &["seed"])?.wrapping_add(seed).max(1);
        for transition in 0..transitions {
            let choice = usize::try_from(campaign_next(&mut state) % scenarios.len() as u64)?;
            *coverage.get_mut(choice).ok_or("invalid scenario index")? += 1;
            let call = RpcCallId::new(format!("stream-{seed}-{transition}"))
                .map_err(|error| format!("stream call: {error:?}"))?;
            let session = make_stream_session(build_stream_incoming(choice, &operation, version, &call, policy)?);
            let environment = Arc::new(StreamEnvironment {
                connector: Arc::new(ScriptedStreamConnector(Arc::clone(&session))),
                recipes: recipes.try_clone()?,
                frames: frames.try_clone()?,
            });
            let result = run_stream_client_scenario(choice, Arc::clone(&client), call.clone(), &environment, &scopes)?;
            assert!(matches!(result, Exit::Success(true)), "{scenarios:?}, seed {seed}, transition {transition}: {result:?}");
            verify_stream_client_outbound(&session, choice, &operation, version, &call, policy)?;
            let server_session = make_stream_session(build_server_incoming(choice, &operation, version, &call, policy)?);
            let before_pulls = observed_pulls.load(Ordering::SeqCst);
            let server_storage = effect! { construction; environment: &*environment, select: |env| &env.recipes, on_capacity: RpcStreamServerError::Memory, }
                .map_err(|error| format!("server construction: {error:?}"))?;
            let server_exit = block_on(server.serve(&server_storage, &server_scopes.execution, Arc::clone(&server_session)).run_with_frames(Arc::clone(&environment), environment.frames.try_clone()?));
            assert!(is_expected_server_exit(&server_exit, choice)?, "server scenario {choice}, seed {seed}, transition {transition}: {server_exit:?}; run pools: {:?}", environment.frames.usage());
            assert_eq!(observed_pulls.load(Ordering::SeqCst) - before_pulls, expected_server_pulls(choice));
            verify_stream_server_sent(&server_session, choice, &operation, version, &call, policy)?;
        }
    }
    assert!(coverage.iter().all(|count| *count > 0));
    campaign_report::completed("rpc_stream", &json!({ "seeds": seeds, "transitions": transitions, "coverage": coverage }))?;
    Ok(())
}

#[path = "support/drive.rs"]
mod correction_drive;
struct InterruptingStreamSession {
    inner: ScriptedStreamSession,
    sends: AtomicUsize,
    entered: Arc<AtomicUsize>,
}

impl RpcStreamSession for InterruptingStreamSession {
    type Error = ();

    fn send(&self, frame: effect::encoding::FrameParts) -> Effect<(), ()> {
        if self.sends.fetch_add(1, Ordering::SeqCst) == 1 {
            let entered = Arc::clone(&self.entered);
            effect_future! { body: move |cancel| {
                entered.store(1, Ordering::SeqCst);
                async move {
                    let _ = cancel.cancelled().await;
                }
            }, }
        } else {
            self.inner.send(frame)
        }
    }

    fn receive_frame(&self) -> Effect<Option<Vec<u8>>, ()> {
        self.inner.receive_frame()
    }

    fn close(&self) -> Effect<(), ()> {
        let closes = Arc::clone(&self.inner.closes);
        effect! {
            bind;
            program: effect_sync! { body: move || {
                closes.fetch_add(1, Ordering::SeqCst);
            }, },
            body: |()| effect_try_sync! { body: move || Err(()), on_error: ::core::convert::identity, },
        }
    }
}

struct InterruptingStreamConnector(Arc<InterruptingStreamSession>);

impl RpcStreamConnector for InterruptingStreamConnector {
    type Error = ();
    type Session = InterruptingStreamSession;

    fn open(&self) -> Effect<Arc<InterruptingStreamSession>, ()> {
        let session = Arc::clone(&self.0);
        effect_sync! { body: move || Arc::clone(&session), }
    }
}

struct InterruptingStreamEnv {
    connector: Arc<InterruptingStreamConnector>,
    cancel: effect::Cancellation,
    recipes: effect::memory::FramePool<'static>,
}

impl HasRpcStreamConnector for InterruptingStreamEnv {
    type Connector = InterruptingStreamConnector;

    fn rpc_stream_connector(&self) -> Arc<InterruptingStreamConnector> {
        Arc::clone(&self.connector)
    }
}

impl effect::HasCancellation for InterruptingStreamEnv {
    fn cancellation(&self) -> &effect::Cancellation {
        &self.cancel
    }
}

#[test]
/// Checks that interruption while awaiting acknowledgement closes the stream once and retains any close failure.
fn interrupted_rpc_acknowledgement_closes_once_and_preserves_close_failure() -> Result<(), String> {
    use effect::{CleanupFailure, PrimaryOutcome};
    let policy = rpc_policy(NonZeroUsize::MIN.saturating_add(1023));
    let operation =
        OperationId::new("interrupted-ack").map_err(|error| format!("operation: {error:?}"))?;
    let version = RpcVersion::new(NonZeroU32::MIN);
    let call = RpcCallId::new("ack").map_err(|error| format!("call: {error:?}"))?;
    let first = NonZeroU64::MIN;
    let closes = Arc::new(AtomicUsize::new(0));
    let entered = Arc::new(AtomicUsize::new(0));
    let incoming = VecDeque::from([Some(stream_frame(
        operation.clone(),
        version,
        call.clone(),
        RpcEnvelopeKind::StreamChunk,
        Some(first),
        policy,
    )?)]);
    let session = Arc::new(InterruptingStreamSession {
        inner: ScriptedStreamSession {
            incoming: Arc::new(Mutex::new(incoming)),
            sent: Arc::new(Mutex::new(Vec::new())),
            closes: Arc::clone(&closes),
        },
        sends: AtomicUsize::new(0),
        entered: Arc::clone(&entered),
    });
    let (memory, recipes, frames) = scripted_recipe_storage()?;
    let cancel = frames
        .reserve_cancellation()
        .map_err(|error| error.to_string())?;
    let env = Arc::new(InterruptingStreamEnv {
        connector: Arc::new(InterruptingStreamConnector(session)),
        cancel,
        recipes,
    });
    let _sealed = memory.seal();
    let construction = effect! { construction; environment: &*env, select: |env| &env.recipes, on_capacity: RpcStreamError::Memory, }
        .map_err(|error| format!("cancellable construction: {error:?}"))?;
    let construction = effect! { retain_construction; storage: &construction, };
    let client = Arc::new(RpcStreamClient::<i64, i64, i64, i64, ()>::new(
        rpc_stream_operation! { id: operation, version: version, request: json_i64(), chunk: json_i64(), terminal: json_i64(), error: json_i64(), limits: policy.json,  },
        policy,
    ));
    let scopes = scope_memory::ScopeMemory::prepare(8, 4)
        .map_err(|error| format!("cancellable stream scopes: {error:?}"))?;
    let outer = scopes
        .construction(RpcStreamError::Memory)
        .map_err(|error| format!("cancellable scope construction: {error:?}"))?;
    let program: Effect<(), RpcStreamError<i64, ()>, InterruptingStreamEnv> = effect_scope! {
        storage: &outer, execution: &scopes.execution,
        body: move |scope| {
            let client = client.clone(); let call = call.clone(); let construction = construction.clone();
            let scope = match scope.try_clone() {
                Ok(cloned) => Arc::new(cloned),
                Err(error) => {
                    return effect::effect_from_result! {
                        once;
                        result: Err(RpcStreamError::Memory(error)),
                    };
                }
            };
            effect! {
                let client = client.clone(); let call = call.clone(); let construction = construction.clone(); let scope = Arc::clone(&scope);
                let storage = construction?;
                let reader = client.open(&storage, &scope, 0, call, BTreeMap::new())?;
                let acknowledge = effect::effect_from_result! { once; result: reader.try_clone().map_err(RpcStreamError::Memory), }?;
                reader.next::<InterruptingStreamEnv>(&storage)?;
                acknowledge.acknowledge::<InterruptingStreamEnv>(first, &storage)?;
            }
        },
    };
    let mut future = Box::pin(program.run_cancellable_with_frames(Arc::clone(&env), scopes.frames));
    correction_drive::until(future.as_mut(), || entered.load(Ordering::SeqCst) == 1);
    assert!(env.cancel.request());
    let outcome = block_on(future);
    assert!(
        matches!(outcome,Exit::FinalizationFailed(ref details) if matches!(&details.primary,PrimaryOutcome::WasInterrupted)&&matches!(&details.first,CleanupFailure::ReleaseFailure(RpcStreamError::Transport(()))))
    );
    assert_eq!(closes.load(Ordering::SeqCst), 1);
    Ok(())
}
