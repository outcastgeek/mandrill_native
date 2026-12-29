use serde_json::json;
#[path = "support/campaign_report.rs"]
mod campaign_report;

use effect::cluster::{
    AcceptancePolicy, AcceptedRequest, ActivationId, ActivationOutcome, ClaimOptions, ClaimToken,
    ClusterActivationStore, ClusterAddress, ClusterEntityId, ClusterEntityType,
    ClusterMessageStore, ClusterOwner, ClusterRequestId, ClusterShardId, ClusterStoreError,
    CompletedReply, MemoryClusterMessageStore, MessageAcceptance, MessageDisposition,
    PayloadConflictPolicy, PreparedClusterStoreError, ReplyKind, SavedMessageState, SavedReply,
    StoreCompletion,
};
use effect::{Effect, Exit, JsonValue, KeyDomain, KeyNamespace, KeySegment, StableKey, UtcMillis};
use futures_executor::block_on;
use std::num::{NonZeroU32, NonZeroUsize};
use std::sync::Arc;
use std::time::Duration;

struct CampaignDomain;

impl KeyDomain for CampaignDomain {
    const TAG: &'static str = "cluster-delivery-campaign";
}

/// Builds a stable delivery identifier from one segment in the campaign namespace.
fn key(
    namespace: &KeyNamespace<CampaignDomain>,
    value: KeySegment,
) -> Result<StableKey<CampaignDomain>, String> {
    StableKey::new(namespace, [value])
        .map_err(|error| format!("stable campaign identity: {error:?}"))
}

/// Advances the seeded xorshift generator used to choose delivery operations.
const fn next(state: &mut u64) -> u64 {
    *state ^= *state << 13;
    *state ^= *state >> 7;
    *state ^= *state << 17;
    *state
}

/// Drives a delivery effect with the unit environment and retains its complete exit.
fn run<A: Send + 'static, E: Send + 'static>(program: &Effect<A, E>) -> Exit<A, E> {
    block_on(program.run(Arc::new(())))
}

/// Runs the operation and extracts its value, reporting unexpected outcome channels to the test.
fn success<A: Send + 'static, E: std::fmt::Debug + Send + 'static>(
    program: &Effect<A, E>,
) -> Result<A, String> {
    match run(program) {
        Exit::Success(value) => Ok(value),
        Exit::Fail(error) => Err(format!("cluster failure: {error:?}")),
        Exit::Die(defect) => Err(format!("cluster defect: {defect:?}")),
        Exit::Interrupted => Err("cluster interrupted".into()),
        Exit::FinalizationFailed(error) => Err(format!("cluster finalization: {error:?}")),
    }
}

/// Follows a configuration path to a numeric delivery campaign setting.
fn number(config: &JsonValue, path: &[&str]) -> Result<u64, String> {
    path.iter()
        .try_fold(config, |value, field| {
            value
                .get(*field)
                .ok_or_else(|| format!("campaign field: {field}"))
        })?
        .as_u64()
        .ok_or_else(|| format!("campaign integer: {path:?}"))
}

enum Phase {
    Pending,
    Claimed(ClaimToken),
    Completed { retained_until: i64 },
    DeadLetter,
}

impl Phase {
    const fn disposition(&self) -> MessageDisposition {
        match self {
            Self::Pending => MessageDisposition::Pending,
            Self::Claimed(_) => MessageDisposition::Claimed,
            Self::Completed { .. } => MessageDisposition::Completed,
            Self::DeadLetter => MessageDisposition::DeadLetter,
        }
    }
}

struct Model {
    payload: u8,
    attempts: u32,
    accepted_at: i64,
    phase: Phase,
}

/// Compares the stored message, attempts, timestamps, and disposition with the model.
fn inspect(
    store: &MemoryClusterMessageStore,
    address: &ClusterAddress,
    request: &ClusterRequestId,
    model: Option<&Model>,
) -> Result<(), String> {
    let observed = success(&store.inspect(address.clone(), request.clone()))?;
    match (model, observed) {
        (None, None) => {}
        (Some(expected), Some(actual)) => {
            assert_eq!(actual.payload.as_ref(), &[expected.payload]);
            assert_eq!(actual.accepted_at, UtcMillis::new(expected.accepted_at));
            let disposition = match &actual.state {
                SavedMessageState::Pending => MessageDisposition::Pending,
                SavedMessageState::Claimed(token) => {
                    assert_eq!(token.attempt.get(), expected.attempts);
                    MessageDisposition::Claimed
                }
                SavedMessageState::Completed { retained_until, .. } => {
                    if let Phase::Completed {
                        retained_until: expected_until,
                        ..
                    } = &expected.phase
                    {
                        assert_eq!(*retained_until, UtcMillis::new(*expected_until));
                    }
                    MessageDisposition::Completed
                }
                SavedMessageState::DeadLetter { attempts } => {
                    assert_eq!(attempts.get(), expected.attempts);
                    MessageDisposition::DeadLetter
                }
            };
            assert_eq!(disposition, expected.phase.disposition());
        }
        _ => return Err("cluster inspection differs from independent model".into()),
    }
    Ok(())
}

/// Prepares a single-record in-memory cluster store backed by a sealed plan.
fn prepare_store() -> Result<MemoryClusterMessageStore, String> {
    use effect::memory::{Bytes, MemoryPlan, Partition, RegionId};
    let records = NonZeroUsize::MIN;
    let capacity = effect::cluster::PreparedClusterStoreCapacity {
        activation: effect::cluster::PreparedClusterActivationCapacity {
            addresses: records,
            identity_bytes_per_address: Bytes::new(1024),
        },
        records,
        chunks_per_record: NonZeroUsize::MIN,
        observers_per_record: NonZeroUsize::MIN,
        identity_bytes_per_record: Bytes::new(1024),
        identity_bytes_per_observer: Bytes::new(256),
        payloads: records.saturating_mul(NonZeroUsize::MIN.saturating_add(7)),
        bytes_per_payload: Bytes::new(4096),
        snapshots: NonZeroUsize::MIN.saturating_add(3),
        records_per_page: records,
    };
    let region = RegionId::named("cluster-store");
    let bytes = capacity
        .storage_bytes()
        .and_then(|value| value.checked_add(Bytes::new(64 * 1024)))
        .map_err(|error| format!("cluster store bytes: {error:?}"))?;
    let memory = MemoryPlan::new(
        bytes,
        &[Partition {
            id: region,
            capacity: bytes,
        }],
    )
    .and_then(|plan| plan.metadata(region))
    .and_then(MemoryPlan::prepare)
    .map_err(|error| format!("cluster store memory: {error:?}"))?;
    effect::cluster! { memory: &memory, region: region, store_capacity: capacity, }
        .map_err(|error| format!("cluster store preparation: {error:?}"))
}

/// Shared store and request parameters for an acceptance or conflict step.
struct AcceptStepContext<'a> {
    store: &'a MemoryClusterMessageStore,
    address: &'a ClusterAddress,
    request: &'a ClusterRequestId,
    policy: AcceptancePolicy,
}

/// Applies one acceptance or duplicate-conflict step against the store and model.
fn step_accept(
    ctx: &AcceptStepContext<'_>,
    choice: usize,
    now: i64,
    model: &mut Option<Model>,
    accepted_count: &mut u64,
) -> Result<(), String> {
    let AcceptStepContext {
        store,
        address,
        request,
        policy,
    } = *ctx;
    let payload = if choice == 0 {
        model.as_ref().map_or(0, |entry| entry.payload)
    } else {
        model
            .as_ref()
            .map_or(1, |entry| entry.payload.wrapping_add(1))
    };
    let offered = AcceptedRequest {
        address: address.clone(),
        id: request.clone(),
        payload: Arc::from([payload]),
        idempotency_key: None,
        accepted_at: UtcMillis::new(now),
        policy,
    };
    let replace = model.as_ref().is_none_or(|entry| {
        matches!(
            entry.phase, Phase::Completed { retained_until, .. }
                if retained_until <= now
        )
    });
    match run(&store.accept(offered)) {
        Exit::Success(MessageAcceptance::Accepted { order }) if replace => {
            *accepted_count += 1;
            assert_eq!(order.get(), *accepted_count);
            *model = Some(Model {
                payload,
                attempts: 0,
                accepted_at: now,
                phase: Phase::Pending,
            });
            Ok(())
        }
        Exit::Success(MessageAcceptance::Duplicate { disposition }) if choice == 0 && !replace => {
            assert_eq!(
                disposition,
                model
                    .as_ref()
                    .ok_or("missing duplicate record")?
                    .phase
                    .disposition()
            );
            Ok(())
        }
        Exit::Fail(PreparedClusterStoreError::Store(ClusterStoreError::PayloadConflict))
            if choice == 1 && !replace =>
        {
            Ok(())
        }
        outcome @ (Exit::Success(_)
        | Exit::Fail(_)
        | Exit::Die(_)
        | Exit::Interrupted
        | Exit::FinalizationFailed(_)) => Err(format!(
            "cluster acceptance differs from independent model: {outcome:?}"
        )),
    }
}

/// Applies one claim step against the store and model.
fn step_claim(
    store: &MemoryClusterMessageStore,
    owner: &ClusterOwner,
    now: i64,
    lease: i64,
    max_attempts: NonZeroU32,
    model: &mut Option<Model>,
) -> Result<(), String> {
    let mut claims = success(&store.claim(ClaimOptions {
        owner: owner.clone(),
        now: UtcMillis::new(now),
        lease_until: UtcMillis::new(now + lease),
        limit: NonZeroUsize::MIN,
    }))?;
    let eligible = model.as_ref().is_some_and(|entry| match &entry.phase {
        Phase::Pending => true,
        Phase::Claimed(token) => token.owner != *owner || now >= token.lease_until.value(),
        Phase::Completed { .. } | Phase::DeadLetter => false,
    });
    if eligible {
        let entry = model.as_mut().ok_or("missing eligible record")?;
        if entry.attempts >= max_attempts.get() {
            assert!(claims.as_slice().is_empty());
            entry.phase = Phase::DeadLetter;
        } else {
            assert_eq!(claims.as_slice().len(), 1);
            let claim = claims.pop_front().ok_or("missing bounded claim")?;
            entry.attempts += 1;
            assert_eq!(claim.token.attempt.get(), entry.attempts);
            assert_eq!(claim.token.owner, *owner);
            entry.phase = Phase::Claimed(claim.token);
        }
    } else {
        assert!(claims.as_slice().is_empty());
    }
    Ok(())
}

/// Applies one completion step against the store and model when currently claimed.
fn step_complete(
    store: &MemoryClusterMessageStore,
    owner: &ClusterOwner,
    now: i64,
    retention: u64,
    model: &mut Option<Model>,
) -> Result<(), String> {
    if let Some(Model {
        phase: Phase::Claimed(token),
        ..
    }) = model
    {
        let token = token.clone();
        let reply = SavedReply {
            kind: ReplyKind::Success,
            payload: Arc::from([42]),
        };
        let completion = CompletedReply {
            token: token.clone(),
            reply,
            completed_at: UtcMillis::new(now),
        };
        let expected = if token.owner != *owner {
            Err(ClusterStoreError::WrongOwner)
        } else if now >= token.lease_until.value() {
            Err(ClusterStoreError::StaleClaim)
        } else {
            Ok(StoreCompletion::Completed)
        };
        match (run(&store.complete(completion)), expected) {
            (Exit::Success(actual), Ok(expected)) if actual == expected => {
                model.as_mut().ok_or("missing claimed record")?.phase = Phase::Completed {
                    retained_until: now
                        + i64::try_from(retention).map_err(|error| format!("retention time: {error}"))?,
                };
            }
            (Exit::Fail(PreparedClusterStoreError::Store(actual)), Err(expected))
                if actual == expected => {}
            _ => return Err("cluster completion differs from independent model".into()),
        }
    }
    Ok(())
}

/// Shared immutable parameters for running a seeded delivery history.
struct DeliverySeedContext<'a> {
    namespace: &'a KeyNamespace<CampaignDomain>,
    address: &'a ClusterAddress,
    request: &'a ClusterRequestId,
    policy: AcceptancePolicy,
    base_seed: u64,
    transitions: u64,
    lease: i64,
    retention: u64,
    max_attempts: NonZeroU32,
}

/// Runs one seeded delivery history against the acceptance, claim, completion, and fencing model.
fn run_delivery_seed(
    ctx: &DeliverySeedContext<'_>,
    seed: u64,
    operations: &mut [u64; 7],
) -> Result<(), String> {
    let DeliverySeedContext {
        namespace,
        address,
        request,
        policy,
        base_seed,
        transitions,
        lease,
        retention,
        max_attempts,
    } = *ctx;
    let store = prepare_store()?;
    let mut generator = base_seed.wrapping_add(seed).max(1);
    let mut owner_serial = 0_u64;
    let initial_activation =
        ActivationId::from_stable(key(namespace, KeySegment::Unsigned(owner_serial))?);
    let horizon = i64::try_from(transitions)
        .map_err(|error| format!("history time: {error}"))?
        .checked_add(lease)
        .ok_or("activation horizon overflow")?;
    let ActivationOutcome::Activated {
        lease: activation, ..
    } = success(&store.activate(
        address.clone(),
        initial_activation,
        UtcMillis::new(0),
        UtcMillis::new(horizon),
    ))?
    else {
        return Err("initial activation must acquire ownership".into());
    };
    let mut owner: ClusterOwner = activation.owner;
    let mut model: Option<Model> = None;
    let mut accepted_count = 0_u64;

    for now in 0..transitions {
        let now = i64::try_from(now).map_err(|error| format!("history time: {error}"))?;
        let choice = usize::try_from(next(&mut generator) % operations.len() as u64)
            .map_err(|error| format!("choice fits usize: {error}"))?;
        *operations
            .get_mut(choice)
            .ok_or("operation outside history table")? += 1;
        match choice {
            0 | 1 => {
                let accept_ctx = AcceptStepContext {
                    store: &store,
                    address,
                    request,
                    policy,
                };
                step_accept(&accept_ctx, choice, now, &mut model, &mut accepted_count)?;
            }
            2 => step_claim(&store, &owner, now, lease, max_attempts, &mut model)?,
            3 => step_complete(&store, &owner, now, retention, &mut model)?,
            4 => inspect(&store, address, request, model.as_ref())?,
            5 => {
                let expired = model.as_ref().is_some_and(|entry| {
                    matches!(
                        entry.phase, Phase::Completed { retained_until, .. }
                            if retained_until <= now
                    )
                });
                let removed = success(&store.cleanup(UtcMillis::new(now)))?;
                assert_eq!(removed, usize::from(expired));
                if expired {
                    model = None;
                }
            }
            6 => {
                assert!(success(&store.abandon(owner.clone(), UtcMillis::new(now)))?);
                owner_serial += 1;
                let activation = ActivationId::from_stable(key(
                    namespace,
                    KeySegment::Unsigned(owner_serial),
                )?);
                let acquired = success(&store.activate(
                    address.clone(),
                    activation,
                    UtcMillis::new(now),
                    UtcMillis::new(now + horizon),
                ))?;
                let ActivationOutcome::Activated { lease, .. } = acquired else {
                    return Err("abandoned owner must be replaceable".into());
                };
                assert!(lease.owner.generation.value().get() > owner.generation.value().get());
                owner = lease.owner;
            }
            _ => return Err("operation outside history table".into()),
        }
        inspect(&store, address, request, model.as_ref())?;
    }
    Ok(())
}

#[test]
/// Replays configured delivery histories against a reference model for acceptance and ownership fencing.
fn configured_delivery_histories_match_acceptance_and_fencing_model() -> Result<(), String> {
    let configured = std::env::var_os("EFFECT_CAMPAIGN_CONFIG")
        .map(std::fs::read_to_string)
        .transpose()
        .map_err(|error| format!("campaign configuration: {error}"))?
        .unwrap_or_else(|| include_str!("feature_campaigns.json").to_owned());
    let config: JsonValue =
        serde_json::from_str(&configured).map_err(|error| format!("campaign JSON: {error}"))?;
    let seeds = number(&config, &["campaigns", "delivery", "seeds"])?;
    let transitions = number(&config, &["campaigns", "delivery", "transitions"])?;
    let base_seed = number(&config, &["seed"])?;
    let lease = i64::try_from(number(
        &config,
        &["campaigns", "delivery", "claim_lease_millis"],
    )?)
    .map_err(|error| format!("claim lease: {error}"))?;
    let retention = number(&config, &["campaigns", "delivery", "retention_millis"])?;
    let max_attempts = NonZeroU32::new(
        u32::try_from(number(
            &config,
            &["campaigns", "delivery", "maximum_attempts"],
        )?)
        .map_err(|error| format!("attempt policy: {error}"))?,
    )
    .ok_or("zero attempt policy")?;
    assert!(lease > 0);
    let namespace = KeyNamespace::<CampaignDomain>::new("delivery")
        .map_err(|error| format!("namespace: {error:?}"))?;
    let address = ClusterAddress {
        entity_type: ClusterEntityType::new("counter")
            .map_err(|error| format!("entity type: {error:?}"))?,
        entity: ClusterEntityId::from_stable(key(
            &namespace,
            KeySegment::Text(Arc::from("entity")),
        )?),
        shard: ClusterShardId::from_stable(key(&namespace, KeySegment::Text(Arc::from("shard")))?),
    };
    let request =
        ClusterRequestId::from_stable(key(&namespace, KeySegment::Text(Arc::from("request")))?);
    let policy = AcceptancePolicy {
        dedup_retention: Duration::from_millis(retention),
        reply_retention: Duration::from_millis(retention),
        payload_conflict: PayloadConflictPolicy::Reject,
        maximum_attempts: max_attempts,
    };
    let mut operations = [0_u64; 7];

    let seed_ctx = DeliverySeedContext {
        namespace: &namespace,
        address: &address,
        request: &request,
        policy,
        base_seed,
        transitions,
        lease,
        retention,
        max_attempts,
    };
    for seed in 0..seeds {
        run_delivery_seed(&seed_ctx, seed, &mut operations)?;
    }
    assert!(operations.into_iter().all(|count| count > 0));
    campaign_report::completed(
        "delivery",
        &json!({
            "seeds": seeds, "transitions": transitions, "operations": operations,
        }),
    )?;
    Ok(())
}
