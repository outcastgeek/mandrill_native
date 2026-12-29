use serde_json::json;
#[path = "support/campaign_report.rs"]
mod campaign_report;

use effect::persistence::{
    MemoryPersistedQueueStore, PersistedQueueName, PersistedQueueStore, QueueClaimOptions,
    QueueClaimToken, QueueDeadLetterReason, QueueDisposition, QueueMessageId, QueueMessagePolicy,
    QueueOffer, QueueOfferOutcome, QueueOwner, QueueRecordState, QueueRequeue,
    QueueRequeueAttempts, QueueRequeueOutcome, QueueRetry, QueueSettlement, QueueSettlementAction,
    QueueStoreCapacity,
};
use effect::{Effect, Exit, JsonValue, KeyDomain, KeyNamespace, KeySegment, StableKey, UtcMillis};
use futures_executor::block_on;
use std::io::Write;
use std::num::{NonZeroU32, NonZeroU64, NonZeroUsize};
use std::sync::Arc;
use std::time::{Duration, Instant};

struct CampaignDomain;
impl KeyDomain for CampaignDomain {
    const TAG: &'static str = "persistence-queue-campaign";
}

/// Advances the seeded xorshift generator used to select queue operations.
const fn next(state: &mut u64) -> u64 {
    *state ^= *state << 13;
    *state ^= *state >> 7;
    *state ^= *state << 17;
    *state
}

/// Drives a queue operation and reports any non-success outcome to the fixture.
fn success<A: Send + 'static, E: std::fmt::Debug + Send + 'static>(
    effect: &Effect<A, E>,
) -> Result<A, String> {
    match block_on(effect.run(Arc::new(()))) {
        Exit::Success(value) => Ok(value),
        Exit::Fail(error) => Err(format!("queue failure: {error:?}")),
        Exit::Die(defect) => Err(format!("queue defect: {defect:?}")),
        Exit::Interrupted => Err("queue interrupted".into()),
        Exit::FinalizationFailed(error) => Err(format!("queue finalization: {error:?}")),
    }
}

enum Phase {
    Ready,
    Claimed {
        token: QueueClaimToken,
        at: i64,
        until: i64,
    },
    Acknowledged {
        retained_until: i64,
    },
    DeadLetter,
}

impl Phase {
    const fn disposition(&self) -> QueueDisposition {
        match self {
            Self::Ready => QueueDisposition::Ready,
            Self::Claimed { .. } => QueueDisposition::Claimed,
            Self::Acknowledged { .. } => QueueDisposition::Acknowledged,
            Self::DeadLetter => QueueDisposition::DeadLetter,
        }
    }
}

struct Model {
    payload: u8,
    sequence: u64,
    attempts: u32,
    available: i64,
    phase: Phase,
}

struct QueueCampaignConfig {
    seed_base: u64,
    seeds: u64,
    transitions: u64,
    maximum_attempts: NonZeroU32,
    lease: i64,
    retention: i64,
    seconds: u64,
    policy: QueueMessagePolicy,
    queue: PersistedQueueName,
    id: QueueMessageId,
    owners: [QueueOwner; 2],
}

struct QueueRunState {
    store: MemoryPersistedQueueStore,
    generator: u64,
    model: Option<Model>,
    sequence: u64,
    last_generation: u64,
    now: i64,
}

/// Compares the stored message and claim state against the expected queue record.
fn inspect(
    store: &MemoryPersistedQueueStore,
    queue: &PersistedQueueName,
    id: &QueueMessageId,
    model: Option<&Model>,
) -> Result<(), String> {
    let observed = success(&store.inspect(queue.clone(), id.clone()))?;
    match (model, observed) {
        (None, None) => {}
        (Some(expected), Some(record)) => {
            assert_eq!(record.payload.as_ref(), &[expected.payload]);
            assert_eq!(record.sequence.get(), expected.sequence);
            assert_eq!(record.attempts, expected.attempts);
            assert_eq!(record.available_at, UtcMillis::new(expected.available));
            assert_eq!(record.state.disposition(), expected.phase.disposition());
            match (&expected.phase, &record.state) {
                (
                    Phase::Claimed { token, at, until },
                    QueueRecordState::Claimed {
                        token: actual,
                        claimed_at,
                        lease_until,
                    },
                ) => {
                    assert_eq!(actual, token);
                    assert_eq!(*claimed_at, UtcMillis::new(*at));
                    assert_eq!(*lease_until, UtcMillis::new(*until));
                }
                (
                    Phase::Acknowledged { retained_until },
                    QueueRecordState::Acknowledged {
                        retained_until: actual,
                    },
                ) => assert_eq!(*actual, UtcMillis::new(*retained_until)),
                _ => {}
            }
        }
        _ => return Err("queue inspection disagrees with the independent history model".into()),
    }
    Ok(())
}

/// Loads campaign parameters and constructs fixed queue identities from configuration.
fn load_queue_config() -> Result<QueueCampaignConfig, Box<dyn std::error::Error>> {
    let configured = std::env::var_os("EFFECT_CAMPAIGN_CONFIG").map_or_else(
        || std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/feature_campaigns.json"),
        std::path::PathBuf::from,
    );
    let config: JsonValue = std::fs::read_to_string(configured)?.parse()?;
    let number = |path: &[&str]| -> Result<u64, String> {
        path.iter()
            .try_fold(&config, |value, field| {
                value
                    .get(*field)
                    .ok_or_else(|| format!("missing campaign field {field}"))
            })?
            .as_u64()
            .ok_or_else(|| format!("campaign integer: {path:?}"))
    };
    let seed_base = number(&["seed"])?;
    let seeds = number(&["campaigns", "persistence", "seeds"])?;
    let transitions = number(&["campaigns", "persistence", "transitions"])?;
    let maximum_attempts = NonZeroU32::new(u32::try_from(number(&[
        "campaigns",
        "persistence",
        "queue",
        "maximum_attempts",
    ])?)?)
    .ok_or("zero attempt policy")?;
    let lease = i64::try_from(number(&[
        "campaigns",
        "persistence",
        "queue",
        "lease_millis",
    ])?)?;
    let retention = i64::try_from(number(&[
        "campaigns",
        "persistence",
        "queue",
        "retention_millis",
    ])?)?;
    let seconds = number(&["budgets", "seconds"])?;
    assert!(seeds >= 1_000 && transitions >= 100 && maximum_attempts.get() > 1);
    assert!(lease > 0 && retention > 0 && seconds > 0);
    let policy = QueueMessagePolicy {
        maximum_attempts,
        acknowledged_retention: Duration::from_millis(retention.cast_unsigned()),
    };
    let namespace = KeyNamespace::<CampaignDomain>::new("queue")
        .map_err(|error| format!("namespace: {error:?}"))?;
    let id = QueueMessageId::from_key(
        StableKey::new(&namespace, [KeySegment::Text(Arc::from("message"))])
            .map_err(|error| format!("campaign key: {error:?}"))?,
    );
    let queue =
        PersistedQueueName::new("campaign").map_err(|error| format!("queue name: {error:?}"))?;
    let owners = [
        QueueOwner::new("first").map_err(|error| format!("first owner: {error:?}"))?,
        QueueOwner::new("second").map_err(|error| format!("second owner: {error:?}"))?,
    ];
    Ok(QueueCampaignConfig {
        seed_base,
        seeds,
        transitions,
        maximum_attempts,
        lease,
        retention,
        seconds,
        policy,
        queue,
        id,
        owners,
    })
}

/// Applies an offer transition and asserts agreement with the model.
fn step_offer(
    cfg: &QueueCampaignConfig,
    state: &mut QueueRunState,
) -> Result<(), Box<dyn std::error::Error>> {
    let payload = u8::try_from(next(&mut state.generator) & 0xff)?;
    let outcome = success(&state.store.offer(QueueOffer::new(
        cfg.queue.clone(),
        cfg.id.clone(),
        Arc::from([payload]),
        cfg.policy,
        UtcMillis::new(state.now),
        UtcMillis::new(state.now),
    )))?;
    let replace = state.model.as_ref().is_none_or(|record| {
        matches!(
            record.phase,
            Phase::Acknowledged { retained_until } if retained_until <= state.now
        )
    });
    if replace {
        state.sequence += 1;
        assert_eq!(
            outcome,
            QueueOfferOutcome::Accepted {
                sequence: NonZeroU64::new(state.sequence).ok_or("zero sequence")?
            }
        );
        state.model = Some(Model {
            payload,
            sequence: state.sequence,
            attempts: 0,
            available: state.now,
            phase: Phase::Ready,
        });
    } else {
        let record = state.model.as_ref().ok_or("missing model record")?;
        let expected = if record.payload == payload {
            QueueOfferOutcome::Duplicate {
                disposition: record.phase.disposition(),
            }
        } else {
            QueueOfferOutcome::ConflictingId
        };
        assert_eq!(outcome, expected);
    }
    Ok(())
}

/// Applies a claim transition and asserts agreement with the model.
fn step_claim(
    cfg: &QueueCampaignConfig,
    state: &mut QueueRunState,
) -> Result<(), Box<dyn std::error::Error>> {
    let owner_index = usize::try_from(next(&mut state.generator) % cfg.owners.len() as u64)?;
    let owner = cfg
        .owners
        .get(owner_index)
        .ok_or("invalid owner index")?
        .clone();
    let claims = success(
        &state.store.claim(
            cfg.queue.clone(),
            QueueClaimOptions::new(
                owner.clone(),
                UtcMillis::new(state.now),
                UtcMillis::new(state.now + cfg.lease),
                NonZeroUsize::MIN,
            )
            .map_err(|error| format!("claim interval: {error:?}"))?,
        ),
    )?;
    let eligible = state.model.as_ref().is_some_and(|record| {
        record.available <= state.now
            && match &record.phase {
                Phase::Ready => true,
                Phase::Claimed { until, .. } => *until <= state.now,
                Phase::Acknowledged { .. } | Phase::DeadLetter => false,
            }
    });
    if eligible {
        let record = state.model.as_mut().ok_or("missing eligible record")?;
        if record.attempts >= cfg.maximum_attempts.get() {
            assert!(claims.is_empty());
            record.phase = Phase::DeadLetter;
        } else {
            assert_eq!(claims.len(), 1);
            let claim = claims.first().ok_or("missing bounded claim")?;
            state.last_generation += 1;
            assert_eq!(claim.token.generation().get(), state.last_generation);
            assert_eq!(claim.token.owner(), &owner);
            assert_eq!(claim.payload.as_ref(), &[record.payload]);
            assert_eq!(claim.attempt.get(), record.attempts + 1);
            record.attempts += 1;
            record.phase = Phase::Claimed {
                token: claim.token.clone(),
                at: state.now,
                until: state.now + cfg.lease,
            };
        }
    } else {
        assert!(claims.is_empty());
    }
    Ok(())
}

/// Applies a settle transition and asserts agreement with the model.
fn step_settle(
    cfg: &QueueCampaignConfig,
    state: &mut QueueRunState,
) -> Result<(), Box<dyn std::error::Error>> {
    let current = state.model.as_ref().and_then(|record| match &record.phase {
        Phase::Claimed { token, until, .. } if state.now < *until => Some(token.clone()),
        Phase::Claimed { .. } | Phase::Ready | Phase::Acknowledged { .. } | Phase::DeadLetter => {
            None
        }
    });
    let token = current.clone().map_or_else(
        || -> Result<_, &'static str> {
            Ok(QueueClaimToken::new(
                cfg.queue.clone(),
                cfg.id.clone(),
                cfg.owners.first().ok_or("missing first owner")?.clone(),
                NonZeroU64::MAX,
            ))
        },
        Ok,
    )?;
    let action = next(&mut state.generator) % 3;
    let settlement = success(
        &state.store.settle(
            token,
            match action {
                0 => QueueSettlementAction::Acknowledge {
                    at: UtcMillis::new(state.now),
                },
                1 => QueueSettlementAction::Retry(
                    QueueRetry::new(
                        UtcMillis::new(state.now),
                        UtcMillis::new(state.now + cfg.lease),
                    )
                    .map_err(|error| format!("retry interval: {error:?}"))?,
                ),
                _ => QueueSettlementAction::DeadLetter {
                    at: UtcMillis::new(state.now),
                    reason: QueueDeadLetterReason::Administrative(Arc::from("campaign")),
                },
            },
        ),
    )?;
    let expected = if current.is_some() {
        QueueSettlement::Applied
    } else if state.model.is_some() {
        QueueSettlement::StaleClaim
    } else {
        QueueSettlement::Missing
    };
    assert_eq!(settlement, expected);
    if current.is_some() {
        let record = state.model.as_mut().ok_or("missing claimed model record")?;
        record.phase = match action {
            0 => Phase::Acknowledged {
                retained_until: state.now + cfg.retention,
            },
            1 => {
                record.available = state.now + cfg.lease;
                Phase::Ready
            }
            _ => Phase::DeadLetter,
        };
    }
    Ok(())
}

/// Applies a requeue transition and asserts agreement with the model.
fn step_requeue(
    cfg: &QueueCampaignConfig,
    state: &mut QueueRunState,
) -> Result<(), Box<dyn std::error::Error>> {
    let reset = next(&mut state.generator) & 1 == 0;
    let outcome = success(
        &state.store.requeue(
            cfg.queue.clone(),
            cfg.id.clone(),
            QueueRequeue::new(
                UtcMillis::new(state.now),
                UtcMillis::new(state.now + cfg.lease),
                if reset {
                    QueueRequeueAttempts::Reset
                } else {
                    QueueRequeueAttempts::Preserve
                },
            )
            .map_err(|error| format!("requeue interval: {error:?}"))?,
        ),
    )?;
    let expected = match state.model.as_mut() {
        None => QueueRequeueOutcome::Missing,
        Some(record) if matches!(record.phase, Phase::DeadLetter) => {
            if !reset && record.attempts >= cfg.maximum_attempts.get() {
                QueueRequeueOutcome::AttemptsExhausted
            } else {
                if reset {
                    record.attempts = 0;
                }
                record.available = state.now + cfg.lease;
                record.phase = Phase::Ready;
                QueueRequeueOutcome::Requeued
            }
        }
        Some(_) => QueueRequeueOutcome::NotDeadLetter,
    };
    assert_eq!(outcome, expected);
    Ok(())
}

/// Applies a cleanup transition and asserts agreement with the model.
fn step_cleanup(
    cfg: &QueueCampaignConfig,
    state: &mut QueueRunState,
) -> Result<(), Box<dyn std::error::Error>> {
    let removed = success(&state.store.cleanup(cfg.queue.clone(), UtcMillis::new(state.now)))?;
    let expired = state.model.as_ref().is_some_and(|record| {
        matches!(
            record.phase,
            Phase::Acknowledged { retained_until } if retained_until <= state.now
        )
    });
    assert_eq!(removed, usize::from(expired));
    if expired {
        state.model = None;
    }
    Ok(())
}

#[test]
/// Verify configured queue histories agree with an independent queue state model.
fn configured_queue_histories_match_independent_state_model()
-> Result<(), Box<dyn std::error::Error>> {
    let cfg = load_queue_config()?;
    let started = Instant::now();
    let mut operations = [0_u64; 5];
    for seed in 0..cfg.seeds {
        let mut state = QueueRunState {
            store: MemoryPersistedQueueStore::new(QueueStoreCapacity::Unbounded),
            generator: cfg.seed_base.wrapping_add(seed).max(1),
            model: None,
            sequence: 0,
            last_generation: 0,
            now: 0,
        };
        for _ in 0..cfg.transitions {
            let choice = usize::try_from(next(&mut state.generator) % operations.len() as u64)?;
            *operations
                .get_mut(choice)
                .ok_or("invalid operation index")? += 1;
            match choice {
                0 => step_offer(&cfg, &mut state)?,
                1 => step_claim(&cfg, &mut state)?,
                2 => step_settle(&cfg, &mut state)?,
                3 => step_requeue(&cfg, &mut state)?,
                4 => step_cleanup(&cfg, &mut state)?,
                _ => return Err("invalid operation index".into()),
            }
            inspect(&state.store, &cfg.queue, &cfg.id, state.model.as_ref())?;
            let advance = next(&mut state.generator) % (cfg.lease.cast_unsigned() + 2);
            state.now += i64::try_from(advance)?;
            assert!(
                started.elapsed().as_secs() <= cfg.seconds,
                "queue campaign timed out"
            );
        }
    }
    assert!(operations.into_iter().all(|count| count > 0));
    campaign_report::completed(
        "persistence_queue",
        &json!({
            "seeds": cfg.seeds, "transitions": cfg.transitions, "operations": operations,
        }),
    )?;
    writeln!(
        std::io::stderr().lock(),
        "queue model completed {} seeds x {} transitions; operations={operations:?}",
        cfg.seeds,
        cfg.transitions
    )?;
    Ok(())
}
