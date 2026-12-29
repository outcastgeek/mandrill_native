use effect::{
    codec, effect_sync, effect_try_sync, event, persistable, persisted_queue, rpc_operation,
};
use serde_json::json;
#[path = "support/campaign_report.rs"]
mod campaign_report;

use effect::encoding::{
    BinaryIdentity, BinaryLimits, BlankLinePolicy, FinalLinePolicy, FrameDecoder, FrameParts,
    FramePolicy, NdjsonDecoder, NdjsonPolicy, NewlinePolicy, SchemaBinary,
};
use effect::eventlog::{
    AggregateId, EventGroupId, EventId, EventJournalId, EventTag, EventVersion,
    HasReplicaProtection, JournalCursor, JournalStream, ProtectedReplicaPayload,
    ProtectedReplicaTransfer, ProtectionMetadata, ReplicaBatch, ReplicaId, ReplicaProtection,
    ReplicaSessionId,
};
use effect::persistence::{
    PersistedQueue, PersistedQueueName, QueueClaim, QueueClaimToken, QueueMessageId,
    QueueMessagePolicy, QueueOwner, RecordVersion,
};
use effect::reactivity::{AtomId, HydrationSchema};
use effect::{
    DuplicateFields, Effect, Exit, JsonValue, KeyDomain, KeyNamespace, KeySegment, ParseLimits,
    ParsePolicy, PureCodec, SchemaErrorMode, SchemaIssue, SchemaIssueKind, StableKey,
    StoredOutcome, UnknownFields, UtcMillis, json_i64,
};
use futures_executor::block_on;
use std::io::Write;
use std::num::{NonZeroU32, NonZeroU64, NonZeroUsize};
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::{Duration, Instant};

struct Domain;
impl KeyDomain for Domain {
    const TAG: &'static str = "encoded-input-campaign";
}

/// Builds a stable replica key from the given segment and campaign namespace.
fn key(namespace: &KeyNamespace<Domain>, name: &'static str) -> Result<StableKey<Domain>, String> {
    StableKey::new(namespace, [KeySegment::Text(Arc::from(name))])
        .map_err(|error| format!("campaign key: {error:?}"))
}

// Xorshift64's shifts define a reproducible generator; the initial seed and
// operation count are explicitly supplied by feature_campaigns.json.
/// Advances the seeded xorshift generator used to select byte mutations.
const fn next(state: &mut u64) -> u64 {
    *state ^= *state << 13;
    *state ^= *state >> 7;
    *state ^= *state << 17;
    *state
}

/// Produces one deterministic mutation of the input subject to the configured maximum length.
fn mutate(base: &[u8], state: &mut u64, maximum: usize) -> Result<Vec<u8>, &'static str> {
    let mut bytes = base.to_vec();
    match next(state) % 4 {
        0 if !bytes.is_empty() => {
            let position = usize::try_from(next(state) % bytes.len() as u64)
                .map_err(|_| "invalid mutation position")?;
            let mask = u8::try_from(next(state) & 0xff).map_err(|_| "invalid mutation mask")?;
            *bytes.get_mut(position).ok_or("invalid mutation position")? ^= mask;
        }
        1 if !bytes.is_empty() => {
            let position = usize::try_from(next(state) % bytes.len() as u64)
                .map_err(|_| "invalid mutation position")?;
            bytes.truncate(position);
        }
        2 if bytes.len() < maximum => {
            let position = usize::try_from(next(state) % (bytes.len() as u64 + 1))
                .map_err(|_| "invalid mutation position")?;
            let inserted = u8::try_from(next(state) & 0xff).map_err(|_| "invalid mutation byte")?;
            bytes.insert(position, inserted);
        }
        _ if !bytes.is_empty() => {
            let position = usize::try_from(next(state) % bytes.len() as u64)
                .map_err(|_| "invalid mutation position")?;
            bytes.remove(position);
        }
        _ => {}
    }
    Ok(bytes)
}

// This is an integrity-checking fault-injection fake, not an authentication or
// encryption provider. It lets malformed authenticated plaintext reach the
// replica parser; provider security conformance is a separate EL09 gate.
struct TestProtection;
/// Computes the fixture's test tag over the session bytes followed by the payload.
fn checksum(session: &[u8], bytes: &[u8]) -> [u8; 8] {
    let mut value = 0xcbf2_9ce4_8422_2325_u64;
    for byte in session.iter().chain(bytes) {
        value = (value ^ u64::from(*byte)).wrapping_mul(0x0100_0000_01b3);
    }
    value.to_be_bytes()
}
/// Wraps a replica payload with its session and the fixture's matching protection tag.
fn protected(session: ReplicaSessionId, bytes: Vec<u8>) -> ProtectedReplicaPayload {
    let tag = checksum(session.as_bytes(), &bytes);
    ProtectedReplicaPayload {
        session,
        metadata: ProtectionMetadata {
            scheme: Arc::from("test-checksum"),
            key_id: Arc::from(&b"fixture-key"[..]),
            nonce: Arc::from(tag),
        },
        ciphertext: Arc::from(bytes),
    }
}
impl ReplicaProtection for TestProtection {
    type Error = ();
    fn seal(
        &self,
        session: ReplicaSessionId,
        plaintext: Arc<[u8]>,
    ) -> Effect<ProtectedReplicaPayload, Self::Error> {
        effect_sync! { once; body: move || protected(session, plaintext.to_vec()), }
    }
    fn open(&self, payload: ProtectedReplicaPayload) -> Effect<Arc<[u8]>, Self::Error> {
        effect_try_sync! { once; body: move || {
            let expected = checksum(payload.session.as_bytes(), &payload.ciphertext);
            if payload.metadata.scheme.as_ref() != "test-checksum"
                || payload.metadata.key_id.as_ref() != b"fixture-key"
                || payload.metadata.nonce.as_ref() != expected
            {
                Err(())
            } else {
                Ok(payload.ciphertext)
            }
        }, on_error: |error| error, }
    }
}
struct ReplicaEnvironment(Arc<TestProtection>);
impl HasReplicaProtection for ReplicaEnvironment {
    type Protection = TestProtection;
    fn replica_protection(&self) -> Arc<Self::Protection> {
        Arc::clone(&self.0)
    }
}

/// Constructs the typed invalid-value diagnostic used for malformed replica batches.
fn issue() -> SchemaIssue {
    SchemaIssue::new(SchemaIssueKind::InvalidValue {
        code: Arc::from("replica-batch"),
    })
}

/// Loaded configuration and policies for the encoded-input mutation campaign.
struct InputCampaignConfig {
    seed: u64,
    mutations: usize,
    maximum: usize,
    seconds: u64,
    limits: ParseLimits,
    binary_limits: BinaryLimits,
    parse_policy: ParsePolicy,
    frame_policy: FramePolicy,
    rpc_policy: effect::rpc::RpcEnvelopePolicy,
    ndjson_policy: NdjsonPolicy,
}

fn nonzero(value: usize) -> NonZeroUsize {
    assert!(value > 0, "zero campaign budget");
    NonZeroUsize::MIN.saturating_add(value - 1)
}

fn load_input_config() -> Result<InputCampaignConfig, Box<dyn std::error::Error>> {
    let configured = std::env::var_os("EFFECT_CAMPAIGN_CONFIG").map_or_else(
        || std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/feature_campaigns.json"),
        std::path::PathBuf::from,
    );
    let config: JsonValue = std::fs::read_to_string(configured)?.parse()?;
    let number = |path: &[&str]| -> Result<usize, String> {
        path.iter()
            .try_fold(&config, |value, field| {
                value
                    .get(*field)
                    .ok_or_else(|| format!("missing campaign field {field}"))
            })?
            .as_u64()
            .and_then(|value| usize::try_from(value).ok())
            .ok_or_else(|| format!("campaign integer: {path:?}"))
    };
    let mutations = number(&["campaigns", "encoded_input", "mutations"])?;
    let maximum = number(&["budgets", "bytes"])?;
    let depth = number(&["budgets", "depth"])?;
    let width = number(&["budgets", "width"])?;
    let steps = number(&["budgets", "steps"])?;
    let seconds = number(&["budgets", "seconds"])?;
    assert!(
        mutations >= 100_000
            && maximum > 0
            && depth > 0
            && width > 0
            && steps >= mutations
            && seconds > 0
    );
    let limits = ParseLimits {
        bytes: nonzero(maximum),
        depth: nonzero(depth),
        nodes: nonzero(steps),
        collection: nonzero(width),
        issues: nonzero(width),
    };
    let binary_limits = BinaryLimits {
        bytes: nonzero(maximum),
        depth: nonzero(depth),
        nodes: nonzero(steps),
        collection: nonzero(width),
        steps: nonzero(steps),
    };
    let parse_policy = ParsePolicy {
        limits,
        errors: SchemaErrorMode::First,
        unknown_fields: UnknownFields::Reject,
        duplicate_fields: DuplicateFields::Reject,
    };
    let frame_policy = FramePolicy {
        maximum_payload: nonzero(maximum),
    };
    let rpc_policy = effect::rpc::RpcEnvelopePolicy {
        frame: frame_policy,
        json: limits,
    };
    let ndjson_policy = NdjsonPolicy {
        maximum_line: nonzero(maximum),
        newline: NewlinePolicy::Lf,
        blank: BlankLinePolicy::Reject,
        final_line: FinalLinePolicy::RequireNewline,
    };
    Ok(InputCampaignConfig {
        seed: number(&["seed"])? as u64,
        mutations,
        maximum,
        seconds: u64::try_from(seconds)?,
        limits,
        binary_limits,
        parse_policy,
        frame_policy,
        rpc_policy,
        ndjson_policy,
    })
}

/// Checks that a rejected RPC envelope never invokes the handler, while a valid envelope calls it once.
fn verify_rpc_rejection_control(
    codec: &PureCodec<i64, JsonValue>,
    cfg: &InputCampaignConfig,
    rpc: Vec<u8>,
) -> Result<(), Box<dyn std::error::Error>> {
    let handler_calls = Arc::new(AtomicUsize::new(0));
    let invoked = Arc::clone(&handler_calls);
    let operation = rpc_operation! { id: effect::rpc::OperationId::new("campaign-operation")
    .map_err(|error| format!("operation: {error:?}"))?, version: effect::rpc::RpcVersion::new(NonZeroU32::MIN), request: codec.clone(), success: codec.clone(), error: codec.clone(), limits: cfg.limits,  };
    let server = effect::rpc::RpcUnaryServer::new(
        rpc_operation! { operation: operation, handler: move |request| {
            invoked.fetch_add(1, Ordering::SeqCst);
            { let __dsl_program: Effect < i64 , i64 , () > = effect_sync! { once; body: move || request, }; __dsl_program }
        }, },
        cfg.rpc_policy,
    );
    let rejected_frame = FrameParts::new(b"{".to_vec(), cfg.frame_policy)
        .map_err(|error| format!("malformed payload frame: {error:?}"))?
        .into_bytes()
        .map_err(|error| format!("malformed request bytes: {error:?}"))?;
    assert!(!matches!(
        block_on(server.handle(rejected_frame).run(Arc::new(()))),
        Exit::Success(_)
    ));
    assert_eq!(
        handler_calls.load(Ordering::SeqCst),
        0,
        "a rejected RPC envelope must not call its handler"
    );
    assert!(matches!(
        block_on(server.handle(rpc).run(Arc::new(()))),
        Exit::Success(_)
    ));
    assert_eq!(
        handler_calls.load(Ordering::SeqCst),
        1,
        "the valid control must call the handler exactly once"
    );
    Ok(())
}

/// Checks exact-limit and limit-plus-one boundaries for the first four decoders.
fn verify_exact_limits(
    cfg: &InputCampaignConfig,
    b: &InputBoundaries,
) -> Result<(), Box<dyn std::error::Error>> {
    verify_exact_primary_limits(cfg, b)?;
    verify_exact_stream_and_replica_limits(cfg, b)
}

fn verify_exact_primary_limits(
    cfg: &InputCampaignConfig,
    b: &InputBoundaries,
) -> Result<(), Box<dyn std::error::Error>> {
    let tight_parse = |length| ParseLimits {
        bytes: nonzero(length),
        ..cfg.limits
    };
    let schema_exact = ParsePolicy {
        limits: tight_parse(b"42".len()),
        ..cfg.parse_policy
    };
    assert!(b.codec.parse_str("42", schema_exact).is_ok());
    assert!(b.codec.parse_str("42 ", schema_exact).is_err());

    let rpc_exact = effect::rpc::RpcEnvelopePolicy {
        json: tight_parse(b.rpc_payload.len()),
        ..cfg.rpc_policy
    };
    assert!(effect::rpc::RpcEnvelope::decode(&b.rpc_payload, rpc_exact).is_ok());
    let mut rpc_over = b.rpc_payload.clone();
    rpc_over.push(b' ');
    assert!(effect::rpc::RpcEnvelope::decode(&rpc_over, rpc_exact).is_err());

    let record_exact = persistable! { native; namespace: b.namespace.clone(), request: i64, version: RecordVersion::new("campaign-v1").map_err(|error| format!("record version: {error:?}"))?, key: |_| Ok(vec![KeySegment::Text(Arc::from("record"))]), success: b.codec.clone(), error: b.codec.clone(), limits: tight_parse(b.stored.len()), };
    assert!(record_exact.decode(&b.stored).is_ok());
    let mut stored_over = b.stored.clone();
    stored_over.push(b' ');
    assert!(record_exact.decode(&stored_over).is_err());

    let tight_binary = |length| BinaryLimits {
        bytes: nonzero(length),
        ..cfg.binary_limits
    };
    let queue_exact = {
        let __dsl_program: PersistedQueue<i64, Domain> = persisted_queue! { name: PersistedQueueName::new("campaign-queue")
            .map_err(|error| format!("queue name: {error:?}"))?, payload: b.codec.clone(), identity: b.identity.clone(), limits: tight_binary(b.queue_payload.len()), policy: QueueMessagePolicy {
            maximum_attempts: NonZeroU32::MIN,
            acknowledged_retention: Duration::ZERO,
        },  };
        __dsl_program
    };
    let claim = |payload: Vec<u8>| QueueClaim {
        token: b.token.clone(),
        payload: Arc::from(payload),
        attempt: NonZeroU32::MIN,
        offered_at: UtcMillis::new(0),
        available_at: UtcMillis::new(0),
        claimed_at: UtcMillis::new(0),
        lease_until: UtcMillis::new(1),
    };
    assert!(queue_exact.decode_claim(claim(b.queue_payload.clone())).is_ok());
    let mut queue_over = b.queue_payload.clone();
    queue_over.push(0);
    assert!(queue_exact.decode_claim(claim(queue_over)).is_err());

    let hydration_exact = HydrationSchema::new(
        AtomId::from_stable(key(&b.namespace, "atom")?),
        RecordVersion::new("campaign-v1")
            .map_err(|error| format!("hydration version: {error:?}"))?,
        b.codec.clone(),
        tight_parse(b.hydrated.len()),
    );
    assert!(hydration_exact.decode(&b.hydrated).is_ok());
    let mut hydrated_over = b.hydrated.clone();
    hydrated_over.push(b' ');
    assert!(hydration_exact.decode(&hydrated_over).is_err());
    Ok(())
}

fn verify_exact_stream_and_replica_limits(
    cfg: &InputCampaignConfig,
    b: &InputBoundaries,
) -> Result<(), Box<dyn std::error::Error>> {
    let tight_binary = |length| BinaryLimits {
        bytes: nonzero(length),
        ..cfg.binary_limits
    };
    let event_exact = event! { group: EventGroupId::new("campaign-events")
    .map_err(|error| format!("event group: {error:?}"))?, tag: EventTag::new("changed").map_err(|error| format!("event tag: {error:?}"))?, version: EventVersion::new(NonZeroU32::MIN), payload: b.codec.clone(), success: b.codec.clone(), error: b.codec.clone(), payload_identity: b.identity.clone(), success_identity: b.identity.clone(), error_identity: b.identity.clone(), limits: tight_binary(b.envelope.payload.len()), };
    assert!(event_exact.decode_payload(&b.envelope).is_ok());
    let mut event_over = b.envelope.clone();
    let mut payload_over = b.envelope.payload.to_vec();
    payload_over.push(0);
    event_over.payload = Arc::from(payload_over);
    assert!(event_exact.decode_payload(&event_over).is_err());

    let tight_frame = FramePolicy {
        maximum_payload: NonZeroUsize::MIN,
    };
    assert!(FrameParts::new(vec![42], tight_frame).is_ok());
    assert!(FrameParts::new(vec![42, 42], tight_frame).is_err());
    let tight_ndjson = NdjsonPolicy {
        maximum_line: nonzero(b"42".len()),
        ..cfg.ndjson_policy
    };
    assert!(effect::encoding::encode_ndjson(&JsonValue::from(42), tight_ndjson).is_ok());
    let mut ndjson_over = NdjsonDecoder::new(tight_ndjson);
    assert!(ndjson_over.push(b"42 \n").is_err());
    let binary_exact = SchemaBinary::new(
        b.codec.ast().clone(),
        b.identity.clone(),
        tight_binary(b.queue_payload.len()),
    );
    assert!(binary_exact.decode_typed(&b.codec, &b.queue_payload).is_ok());
    let mut binary_over = b.queue_payload.clone();
    binary_over.push(0);
    assert!(binary_exact.decode_typed(&b.codec, &binary_over).is_err());
    let mut replica_exact = b"null".to_vec();
    replica_exact.resize(cfg.maximum, b' ');
    assert!(matches!(
        block_on(
            b.transfer
                .open::<ReplicaEnvironment>(
                    b.session.clone(),
                    protected(b.session.clone(), replica_exact.clone())
                )
                .run(Arc::clone(&b.replica_environment))
        ),
        Exit::Success(_)
    ));
    replica_exact.push(b' ');
    assert!(!matches!(
        block_on(
            b.transfer
                .open::<ReplicaEnvironment>(
                    b.session.clone(),
                    protected(b.session.clone(), replica_exact)
                )
                .run(Arc::clone(&b.replica_environment))
        ),
        Exit::Success(_)
    ));
    Ok(())
}

/// Prepared decode boundaries and valid baseline payloads for the mutation campaign.
struct InputBoundaries {
    codec: PureCodec<i64, JsonValue>,
    namespace: KeyNamespace<Domain>,
    identity: BinaryIdentity,
    binary: SchemaBinary,
    record: effect::persistence::Persistable<i64, i64, i64, Domain>,
    queue: PersistedQueue<i64, Domain>,
    token: QueueClaimToken,
    hydration: HydrationSchema<i64>,
    event: effect::eventlog::EventDefinition<i64, i64, i64>,
    envelope: effect::eventlog::EventEnvelope,
    transfer: ProtectedReplicaTransfer,
    session: ReplicaSessionId,
    replica_environment: Arc<ReplicaEnvironment>,
    rpc: Vec<u8>,
    rpc_payload: Vec<u8>,
    stored: Vec<u8>,
    queue_payload: Vec<u8>,
    hydrated: Vec<u8>,
    shared_frame: Vec<u8>,
    shared_ndjson: Vec<u8>,
}

fn build_replica_boundary(
    cfg: &InputCampaignConfig,
    namespace: &KeyNamespace<Domain>,
    envelope: &effect::eventlog::EventEnvelope,
) -> Result<(ProtectedReplicaTransfer, ReplicaSessionId, Arc<ReplicaEnvironment>), Box<dyn std::error::Error>> {
    let stream = JournalStream {
        journal: envelope.journal.clone(),
        aggregate: envelope.aggregate.clone(),
    };
    let source = ReplicaId::from_stable(key(namespace, "replica")?);
    let replica_codec = {
        let __dsl_program: PureCodec<ReplicaBatch, JsonValue> = codec! { pure; decode: move |value| {
            if value.is_null() {
                ReplicaBatch::new(
                    source.clone(),
                    stream.clone(),
                    JournalCursor::new(0),
                    Arc::from([]),
                    NonZeroUsize::MIN,
                )
                .map_err(|_| issue())
            } else {
                Err(issue())
            }
        }, encode: |_| Ok(JsonValue::Null), };
        __dsl_program
    };
    let transfer = ProtectedReplicaTransfer::new(replica_codec, cfg.parse_policy);
    let session = ReplicaSessionId::from_stable(key(namespace, "session")?);
    let replica_environment = Arc::new(ReplicaEnvironment(Arc::new(TestProtection)));
    Ok((transfer, session, replica_environment))
}

fn build_boundaries(cfg: &InputCampaignConfig) -> Result<InputBoundaries, Box<dyn std::error::Error>> {
    let codec = json_i64();
    let namespace =
        KeyNamespace::<Domain>::new("campaign").map_err(|error| format!("namespace: {error:?}"))?;
    let record = persistable! { native; namespace: namespace.clone(), request: i64, version: RecordVersion::new("campaign-v1").map_err(|error| format!("record version: {error:?}"))?, key: |_| Ok(vec![KeySegment::Text(Arc::from("record"))]), success: codec.clone(), error: codec.clone(), limits: cfg.limits, };
    let stored = record
        .encode(&StoredOutcome::<i64, i64>::Success(42))
        .map_err(|error| format!("stored baseline: {error:?}"))?;
    let identity = BinaryIdentity::new("campaign-number", NonZeroU64::MIN)
        .map_err(|error| format!("binary identity: {error:?}"))?;
    let binary = SchemaBinary::new(codec.ast().clone(), identity.clone(), cfg.binary_limits);
    let queue_payload = binary
        .encode_typed(&codec, &42)
        .map_err(|error| format!("queue baseline: {error:?}"))?;
    let queue_name = PersistedQueueName::new("campaign-queue")
        .map_err(|error| format!("queue name: {error:?}"))?;
    let queue = {
        let __dsl_program: PersistedQueue<i64, Domain> = persisted_queue! { name: queue_name.clone(), payload: codec.clone(), identity: identity.clone(), limits: cfg.binary_limits, policy: QueueMessagePolicy {
            maximum_attempts: NonZeroU32::MIN,
            acknowledged_retention: Duration::ZERO,
        },  };
        __dsl_program
    };
    let token = QueueClaimToken::new(
        queue_name,
        QueueMessageId::from_key(key(&namespace, "queue")?),
        QueueOwner::new("campaign-worker").map_err(|error| format!("queue owner: {error:?}"))?,
        NonZeroU64::MIN,
    );
    let hydration = HydrationSchema::new(
        AtomId::from_stable(key(&namespace, "atom")?),
        RecordVersion::new("campaign-v1")
            .map_err(|error| format!("hydration version: {error:?}"))?,
        codec.clone(),
        cfg.limits,
    );
    let hydrated = hydration
        .encode(&42, NonZeroU64::MIN)
        .map_err(|error| format!("hydration baseline: {error:?}"))?;
    let event = event! { group: EventGroupId::new("campaign-events")
    .map_err(|error| format!("event group: {error:?}"))?, tag: EventTag::new("changed").map_err(|error| format!("event tag: {error:?}"))?, version: EventVersion::new(NonZeroU32::MIN), payload: codec.clone(), success: codec.clone(), error: codec.clone(), payload_identity: identity.clone(), success_identity: identity.clone(), error_identity: identity.clone(), limits: cfg.binary_limits, };
    let envelope = event
        .envelope(
            EventJournalId::from_stable(key(&namespace, "journal")?),
            AggregateId::from_stable(key(&namespace, "aggregate")?),
            EventId::from_stable(key(&namespace, "event")?),
            &42,
            None,
            UtcMillis::new(0),
        )
        .map_err(|error| format!("event baseline: {error:?}"))?;
    let (transfer, session, replica_environment) =
        build_replica_boundary(cfg, &namespace, &envelope)?;
    let rpc = effect::rpc::RpcEnvelope {
        operation: effect::rpc::OperationId::new("campaign-operation")
            .map_err(|error| format!("operation: {error:?}"))?,
        version: effect::rpc::RpcVersion::new(NonZeroU32::MIN),
        call: effect::rpc::RpcCallId::new("campaign-call")
            .map_err(|error| format!("call: {error:?}"))?,
        kind: effect::rpc::RpcEnvelopeKind::Request,
        sequence: None,
        payload: JsonValue::from(42),
        metadata: std::collections::BTreeMap::default(),
    }
    .encode(cfg.rpc_policy)
    .map_err(|error| format!("RPC baseline: {error:?}"))?
    .into_bytes()
    .map_err(|error| format!("RPC bytes: {error:?}"))?;
    let mut decoder = FrameDecoder::new(cfg.frame_policy);
    let rpc_payload = decoder
        .push(&rpc)
        .map_err(|error| format!("RPC frame: {error:?}"))?
        .pop()
        .ok_or("missing RPC payload")?;
    let shared_frame = FrameParts::new(vec![42], cfg.frame_policy)
        .map_err(|error| format!("shared frame: {error:?}"))?
        .into_bytes()
        .map_err(|error| format!("shared bytes: {error:?}"))?;
    let shared_ndjson = effect::encoding::encode_ndjson(&JsonValue::from(42), cfg.ndjson_policy)
        .map_err(|error| format!("NDJSON baseline: {error:?}"))?;
    Ok(InputBoundaries {
        codec, namespace, identity, binary, record, queue, token, hydration, event, envelope,
        transfer, session, replica_environment, rpc, rpc_payload, stored: stored.to_vec(),
        queue_payload, hydrated: hydrated.to_vec(), shared_frame, shared_ndjson,
    })
}

/// Checks that every valid baseline encoding is accepted by its corresponding decoder.
fn verify_baselines(
    cfg: &InputCampaignConfig,
    b: &InputBoundaries,
) -> Result<(), Box<dyn std::error::Error>> {
    assert_eq!(b.codec.parse_str("42", cfg.parse_policy)?, 42);
    assert!(effect::rpc::RpcEnvelope::decode(&b.rpc_payload, cfg.rpc_policy).is_ok());
    assert!(b.record.decode(&b.stored).is_ok());
    assert!(
        b.queue
            .decode_claim(QueueClaim {
                token: b.token.clone(),
                payload: Arc::from(b.queue_payload.as_slice()),
                attempt: NonZeroU32::MIN,
                offered_at: UtcMillis::new(0),
                available_at: UtcMillis::new(0),
                claimed_at: UtcMillis::new(0),
                lease_until: UtcMillis::new(1),
            })
            .is_ok()
    );
    assert!(b.hydration.decode(&b.hydrated).is_ok());
    assert!(b.event.decode_payload(&b.envelope).is_ok());
    assert!(matches!(
        block_on(
            b.transfer
                .open::<ReplicaEnvironment>(
                    b.session.clone(),
                    protected(b.session.clone(), b"null".to_vec())
                )
                .run(Arc::clone(&b.replica_environment))
        ),
        Exit::Success(_)
    ));
    let mut baseline_frame = FrameDecoder::new(cfg.frame_policy);
    assert_eq!(
        baseline_frame
            .push(&b.shared_frame)
            .map_err(|error| format!("frame baseline: {error:?}"))?,
        vec![vec![42]]
    );
    baseline_frame
        .finish()
        .map_err(|error| format!("frame completion: {error:?}"))?;
    assert_eq!(
        b.binary
            .decode_typed(&b.codec, &b.queue_payload)
            .map_err(|error| format!("binary baseline: {error:?}"))?,
        42
    );
    let mut baseline_ndjson = NdjsonDecoder::new(cfg.ndjson_policy);
    assert_eq!(
        baseline_ndjson
            .push(&b.shared_ndjson)
            .map_err(|error| format!("NDJSON baseline: {error:?}"))?,
        vec![b"42".to_vec()]
    );
    baseline_ndjson
        .finish()
        .map_err(|error| format!("NDJSON completion: {error:?}"))?;
    Ok(())
}

/// Runs the bounded mutation loop across all eight decoder categories.
fn run_mutation_loop(
    cfg: &InputCampaignConfig,
    b: &InputBoundaries,
) -> Result<([usize; 8], [usize; 8]), Box<dyn std::error::Error>> {
    let baselines: [&[u8]; 8] = [
        b"42",
        &b.rpc_payload,
        &b.stored,
        &b.queue_payload,
        &b.hydrated,
        &b.envelope.payload,
        b"null",
        &b.shared_frame,
    ];
    let mut generator = cfg.seed;
    assert_ne!(generator, 0, "xorshift requires a nonzero seed");
    let mut visited = [0usize; 8];
    let mut rejected = [0usize; 8];
    let started = Instant::now();
    for index in 0..cfg.mutations {
        let category = index % baselines.len();
        let changed = mutate(
            baselines.get(category).ok_or("invalid baseline category")?,
            &mut generator,
            cfg.maximum,
        )?;
        let accepted = match category {
            0 => std::str::from_utf8(&changed)
                .ok()
                .and_then(|text| b.codec.parse_str(text, cfg.parse_policy).ok())
                .is_some(),
            1 => effect::rpc::RpcEnvelope::decode(&changed, cfg.rpc_policy).is_ok(),
            2 => b.record.decode(&changed).is_ok(),
            3 => b
                .queue
                .decode_claim(QueueClaim {
                    token: b.token.clone(),
                    payload: Arc::from(changed),
                    attempt: NonZeroU32::MIN,
                    offered_at: UtcMillis::new(0),
                    available_at: UtcMillis::new(0),
                    claimed_at: UtcMillis::new(0),
                    lease_until: UtcMillis::new(1),
                })
                .is_ok(),
            4 => b.hydration.decode(&changed).is_ok(),
            5 => {
                let mut changed_event = b.envelope.clone();
                changed_event.payload = Arc::from(changed);
                b.event.decode_payload(&changed_event).is_ok()
            }
            6 => matches!(
                block_on(
                    b.transfer
                        .open::<ReplicaEnvironment>(
                            b.session.clone(),
                            protected(b.session.clone(), changed)
                        )
                        .run(Arc::clone(&b.replica_environment))
                ),
                Exit::Success(_)
            ),
            7 => {
                let mut frame = FrameDecoder::new(cfg.frame_policy);
                let frame_ok = frame.push(&changed).is_ok() && frame.finish().is_ok();
                let mut ndjson = NdjsonDecoder::new(cfg.ndjson_policy);
                let line_ok = ndjson.push(&changed).is_ok() && ndjson.finish().is_ok();
                let binary_ok = b.binary.decode_typed(&b.codec, &changed).is_ok();
                frame_ok || line_ok || binary_ok
            }
            _ => return Err("invalid baseline category".into()),
        };
        *visited
            .get_mut(category)
            .ok_or("invalid visited category")? += 1;
        *rejected
            .get_mut(category)
            .ok_or("invalid rejected category")? += usize::from(!accepted);
        assert!(
            started.elapsed().as_secs() <= cfg.seconds,
            "campaign exceeded time budget"
        );
    }
    Ok((visited, rejected))
}

#[test]
/// Verify bounded malformed-input mutations exercise eight actual decoding boundaries.
fn bounded_mutations_visit_eight_real_decode_boundaries() -> Result<(), Box<dyn std::error::Error>>
{
    let cfg = load_input_config()?;
    let b = build_boundaries(&cfg)?;
    verify_baselines(&cfg, &b)?;
    verify_rpc_rejection_control(&b.codec, &cfg, b.rpc.clone())?;
    let (visited, rejected) = run_mutation_loop(&cfg, &b)?;
    assert!(visited.into_iter().all(|count| count > 0));
    assert!(rejected.into_iter().all(|count| count > 0));
    verify_exact_limits(&cfg, &b)?;
    assert!(
        json_i64()
            .parse_str(&"a".repeat(cfg.maximum + 1), cfg.parse_policy)
            .is_err()
    );
    assert!(FrameParts::new(vec![0; cfg.maximum + 1], cfg.frame_policy).is_err());
    assert!(b.record.decode(&vec![0; cfg.maximum + 1]).is_err());
    assert!(b.hydration.decode(&vec![0; cfg.maximum + 1]).is_err());
    assert!(b.event.decode_payload(&b.envelope).is_ok());
    assert!(matches!(
        block_on(
            b.transfer
                .open::<ReplicaEnvironment>(
                    b.session.clone(),
                    protected(b.session, b"null".to_vec())
                )
                .run(b.replica_environment)
        ),
        Exit::Success(_)
    ));
    let mut ndjson = NdjsonDecoder::new(cfg.ndjson_policy);
    assert!(ndjson.push(&b.shared_ndjson).is_ok());
    assert!(ndjson.finish().is_ok());
    campaign_report::completed(
        "encoded_input",
        &json!({
            "mutations": cfg.mutations,
            "formats": {
                "schema": visited[0], "rpc": visited[1],
                "stored_outcome": visited[2], "queue": visited[3],
                "hydration": visited[4], "event": visited[5],
                "replica": visited[6], "shared": visited[7],
            },
        }),
    )?;
    writeln!(
        std::io::stderr().lock(),
        "encoded-input campaign completed {} bounded mutations; visited={visited:?}; rejected={rejected:?}",
        cfg.mutations
    )?;
    Ok(())
}
