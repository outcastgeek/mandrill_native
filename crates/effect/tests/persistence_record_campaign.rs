use effect::persistable;
use serde_json::json;
#[path = "support/campaign_report.rs"]
mod campaign_report;

use effect::persistence::{
    CompareExchange, ConditionalKeyValueStore, HasKeyValueStore, KeyValueStore,
    MemoryKeyValueStore, Persistable, PersistenceError, RecordVersion, StoreCapacity, StoreEntry,
    StoreRead, StoreRevision, StoredLookup, StoredValue, read_many,
};
use effect::{
    Effect, Exit, JsonValue, KeyDomain, KeyNamespace, KeySegment, ParseLimits, StoredOutcome,
    UtcMillis, json_i64,
};
use futures_executor::block_on;
use std::io::Write;
use std::num::NonZeroUsize;
use std::sync::Arc;
use std::time::Instant;

struct Domain;
impl KeyDomain for Domain {
    const TAG: &'static str = "persistence-record-campaign";
}

struct Environment(Arc<MemoryKeyValueStore>);
impl HasKeyValueStore for Environment {
    type Store = MemoryKeyValueStore;
    fn key_value_store(&self) -> Arc<Self::Store> {
        Arc::clone(&self.0)
    }
}

/// Advances the seeded xorshift generator for record workload choices.
const fn next(state: &mut u64) -> u64 {
    *state ^= *state << 13;
    *state ^= *state >> 7;
    *state ^= *state << 17;
    *state
}

/// Drives a record operation and reports any non-success outcome to the fixture.
fn success<A: Send + 'static, E: std::fmt::Debug + Send + 'static>(
    effect: &Effect<A, E>,
) -> Result<A, String> {
    match block_on(effect.run(Arc::new(()))) {
        Exit::Success(value) => Ok(value),
        Exit::Fail(error) => Err(format!("record failure: {error:?}")),
        Exit::Die(defect) => Err(format!("record defect: {defect:?}")),
        Exit::Interrupted => Err("record interrupted".into()),
        Exit::FinalizationFailed(error) => Err(format!("record finalization: {error:?}")),
    }
}

#[derive(Clone)]
struct ModelEntry {
    bytes: Arc<[u8]>,
    expires_at: Option<UtcMillis>,
    revision: StoreRevision,
    decoded: Option<Result<i64, i64>>,
}

impl ModelEntry {
    fn stored(&self) -> StoreEntry {
        StoreEntry {
            value: StoredValue {
                bytes: Arc::clone(&self.bytes),
                expires_at: self.expires_at,
            },
            revision: self.revision,
        }
    }

    fn read(&self, now: UtcMillis) -> StoreRead {
        if self.expires_at.is_some_and(|expires| now >= expires) {
            StoreRead::Expired(self.stored())
        } else {
            StoreRead::Found(self.stored())
        }
    }
}

struct RecordCampaignConfig {
    seed_base: u64,
    seeds: u64,
    transitions: u64,
    keys_count: usize,
    ttl: i64,
    seconds: u64,
    definition: Persistable<usize, i64, i64, Domain>,
    keys: Vec<Arc<[u8]>>,
}

struct RecordRunState {
    store: Arc<MemoryKeyValueStore>,
    environment: Arc<Environment>,
    model: Vec<Option<ModelEntry>>,
    revision: u64,
    generator: u64,
    now: i64,
    corrupt: u64,
}

/// Reads the modeled keys as one typed batch and compares values and expiry at the supplied time.
fn verify_typed_batch(
    environment: Arc<Environment>,
    definition: &Persistable<usize, i64, i64, Domain>,
    model: &[Option<ModelEntry>],
    now: UtcMillis,
) -> Result<(), String> {
    let count = model.len();
    let Exit::Success(actual) = block_on(
        read_many::<Environment, usize, i64, i64, Domain>(
            definition.clone(),
            move || (0..count).collect(),
            now,
        )
        .run(environment),
    ) else {
        return Err("typed batch availability failure is not injected in this model".into());
    };
    assert_eq!(actual.len(), model.len());
    for (expected, result) in model.iter().zip(actual) {
        match (expected, result) {
            (None, Ok(StoredLookup::Missing)) => {}
            (
                Some(entry),
                Ok(StoredLookup::Expired {
                    revision,
                    expires_at,
                }),
            ) if entry.expires_at == Some(expires_at)
                && entry.revision == revision
                && now >= expires_at => {}
            (Some(entry), Ok(StoredLookup::Found { revision, outcome }))
                if entry.revision == revision && entry.expires_at.is_none_or(|at| now < at) =>
            {
                match (entry.decoded, outcome) {
                    (Some(Ok(expected)), StoredOutcome::Success(actual))
                    | (Some(Err(expected)), StoredOutcome::Failure(actual)) => {
                        assert_eq!(actual, expected);
                    }
                    _ => return Err("typed outcome differs from independent record model".into()),
                }
            }
            (Some(entry), Err(PersistenceError::Corrupt(_)))
                if entry.decoded.is_none() && entry.expires_at.is_none_or(|at| now < at) => {}
            _ => return Err("typed batch outcome differs from independent record model".into()),
        }
    }
    Ok(())
}

/// Loads campaign parameters and constructs record definitions and keys from configuration.
fn load_record_config() -> Result<RecordCampaignConfig, Box<dyn std::error::Error>> {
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
    let keys_count = usize::try_from(number(&["campaigns", "persistence", "records", "keys"])?)?;
    let ttl = i64::try_from(number(&[
        "campaigns",
        "persistence",
        "records",
        "ttl_millis",
    ])?)?;
    let seconds = number(&["budgets", "seconds"])?;
    assert!(seeds >= 1_000 && transitions >= 100 && keys_count >= 2 && ttl > 0);
    let nonzero = |value| {
        assert!(value > 0, "zero campaign budget");
        NonZeroUsize::MIN.saturating_add(value - 1)
    };
    let limits = ParseLimits {
        bytes: nonzero(usize::try_from(number(&["budgets", "bytes"])?)?),
        depth: nonzero(usize::try_from(number(&["budgets", "depth"])?)?),
        nodes: nonzero(usize::try_from(number(&["budgets", "steps"])?)?),
        collection: nonzero(usize::try_from(number(&["budgets", "width"])?)?),
        issues: nonzero(usize::try_from(number(&["budgets", "width"])?)?),
    };
    let namespace =
        KeyNamespace::<Domain>::new("campaign").map_err(|error| format!("namespace: {error:?}"))?;
    let definition = persistable! { native; namespace: namespace, request: usize, version: RecordVersion::new("campaign-v1").map_err(|error| format!("record version: {error:?}"))?, key: |index| Ok(vec![KeySegment::Text(Arc::from(index.to_string()))]), success: json_i64(), error: json_i64(), limits: limits, };
    let keys: Vec<Arc<[u8]>> = (0..keys_count)
        .map(|index| definition.key(&index).map(effect::StableKey::into_bytes))
        .collect::<Result<_, _>>()
        .map_err(|error| format!("record key: {error:?}"))?;
    Ok(RecordCampaignConfig {
        seed_base,
        seeds,
        transitions,
        keys_count,
        ttl,
        seconds,
        definition,
        keys,
    })
}

/// Applies a put transition and updates the model entry.
fn step_put(
    cfg: &RecordCampaignConfig,
    state: &mut RecordRunState,
    slot: usize,
    key: &Arc<[u8]>,
) -> Result<(), Box<dyn std::error::Error>> {
    let value = next(&mut state.generator).cast_signed();
    let kind = next(&mut state.generator) % 5;
    let decoded = if kind == 0 {
        None
    } else if kind & 1 == 0 {
        Some(Ok(value))
    } else {
        Some(Err(value))
    };
    let bytes = match decoded {
        Some(Ok(value)) => cfg
            .definition
            .encode(&StoredOutcome::Success(value))
            .map_err(|error| format!("success encoding: {error:?}"))?,
        Some(Err(value)) => cfg
            .definition
            .encode(&StoredOutcome::Failure(value))
            .map_err(|error| format!("error encoding: {error:?}"))?,
        None => {
            state.corrupt += 1;
            Arc::from(&b"{"[..])
        }
    };
    let expires_at = if next(&mut state.generator) & 1 == 0 {
        Some(UtcMillis::new(state.now + cfg.ttl))
    } else {
        None
    };
    let actual = success(&state.store.put(
        Arc::clone(key),
        StoredValue {
            bytes: Arc::clone(&bytes),
            expires_at,
        },
    ))?;
    state.revision += 1;
    assert_eq!(actual.value(), state.revision);
    *state.model.get_mut(slot).ok_or("invalid model slot")? = Some(ModelEntry {
        bytes,
        expires_at,
        revision: actual,
        decoded,
    });
    Ok(())
}

/// Applies a compare-exchange transition and asserts agreement with the model.
fn step_cas(
    cfg: &RecordCampaignConfig,
    state: &mut RecordRunState,
    slot: usize,
    key: &Arc<[u8]>,
) -> Result<(), Box<dyn std::error::Error>> {
    let expected = if next(&mut state.generator) & 1 == 0 {
        state
            .model
            .get(slot)
            .ok_or("invalid model slot")?
            .as_ref()
            .map(|entry| entry.revision)
    } else {
        None
    };
    let replace = next(&mut state.generator) & 1 == 0;
    let value = next(&mut state.generator).cast_signed();
    let bytes = cfg
        .definition
        .encode(&StoredOutcome::Success(value))
        .map_err(|error| format!("CAS encoding: {error:?}"))?;
    let replacement = replace.then(|| StoredValue {
        bytes: Arc::clone(&bytes),
        expires_at: Some(UtcMillis::new(state.now + cfg.ttl)),
    });
    let actual = success(
        &state
            .store
            .compare_exchange(Arc::clone(key), expected, replacement),
    )?;
    let current = state
        .model
        .get(slot)
        .ok_or("invalid model slot")?
        .as_ref()
        .map(|entry| entry.revision);
    if expected == current {
        state.revision += 1;
        let next_revision = StoreRevision::from_recorded(state.revision)
            .map_err(|error| format!("model revision: {error:?}"))?;
        assert_eq!(actual, CompareExchange::Written(next_revision));
        *state.model.get_mut(slot).ok_or("invalid model slot")? =
            replace.then_some(ModelEntry {
                bytes,
                expires_at: Some(UtcMillis::new(state.now + cfg.ttl)),
                revision: next_revision,
                decoded: Some(Ok(value)),
            });
    } else {
        assert_eq!(actual, CompareExchange::Conflict { actual: current });
    }
    Ok(())
}

/// Applies one generated record transition and verifies the store read state.
fn step_record(
    cfg: &RecordCampaignConfig,
    state: &mut RecordRunState,
    choice: usize,
    slot: usize,
) -> Result<(), Box<dyn std::error::Error>> {
    let key = cfg.keys.get(slot).ok_or("invalid key slot")?;
    let now = UtcMillis::new(state.now);
    match choice {
        0 => step_put(cfg, state, slot, key)?,
        1 => {
            let actual = success(&state.store.get(Arc::clone(key), now))?;
            let expected = state
                .model
                .get(slot)
                .ok_or("invalid model slot")?
                .as_ref()
                .map_or(StoreRead::Missing, |entry| entry.read(now));
            assert_eq!(actual, expected);
        }
        2 => {
            let actual = success(&state.store.get_many(cfg.keys.clone(), now))?;
            assert_eq!(actual.len(), cfg.keys_count);
            for ((item, k), model_entry) in actual.into_iter().zip(&cfg.keys).zip(&state.model) {
                assert_eq!(&item.key, k);
                let expected = model_entry
                    .as_ref()
                    .map_or(StoreRead::Missing, |entry| entry.read(now));
                assert_eq!(
                    item.result
                        .map_err(|error| format!("memory batch item: {error:?}"))?,
                    expected
                );
            }
            verify_typed_batch(
                Arc::clone(&state.environment),
                &cfg.definition,
                &state.model,
                now,
            )?;
        }
        3 => step_cas(cfg, state, slot, key)?,
        4 => {
            let actual = success(&state.store.remove(Arc::clone(key)))?;
            let expected = state
                .model
                .get_mut(slot)
                .ok_or("invalid model slot")?
                .take()
                .map(|entry| entry.stored());
            assert_eq!(actual, expected);
        }
        5 => {
            let actual = success(&state.store.cleanup_expired(now))?;
            let mut removed = 0;
            for entry in &mut state.model {
                if entry
                    .as_ref()
                    .is_some_and(|value| value.expires_at.is_some_and(|at| now >= at))
                {
                    *entry = None;
                    removed += 1;
                }
            }
            assert_eq!(actual, removed);
        }
        _ => return Err("invalid operation index".into()),
    }
    let actual = success(&state.store.get(Arc::clone(key), now))?;
    let expected = state
        .model
        .get(slot)
        .ok_or("invalid model slot")?
        .as_ref()
        .map_or(StoreRead::Missing, |entry| entry.read(now));
    assert_eq!(actual, expected);
    Ok(())
}

/// Checks exact boundary expiration behavior around `ttl`.
fn verify_boundary_store(cfg: &RecordCampaignConfig) -> Result<(), Box<dyn std::error::Error>> {
    let boundary_store = MemoryKeyValueStore::new(StoreCapacity::Unbounded);
    let boundary_key = Arc::clone(cfg.keys.first().ok_or("missing boundary key")?);
    let boundary_bytes = cfg
        .definition
        .encode(&StoredOutcome::Success(1))
        .map_err(|error| format!("boundary record: {error:?}"))?;
    success(&boundary_store.put(
        Arc::clone(&boundary_key),
        StoredValue {
            bytes: boundary_bytes,
            expires_at: Some(UtcMillis::new(cfg.ttl)),
        },
    ))?;
    assert!(matches!(
        success(&boundary_store.get(Arc::clone(&boundary_key), UtcMillis::new(cfg.ttl - 1)))?,
        StoreRead::Found(_)
    ));
    assert!(matches!(
        success(&boundary_store.get(Arc::clone(&boundary_key), UtcMillis::new(cfg.ttl)))?,
        StoreRead::Expired(_)
    ));
    assert!(matches!(
        success(&boundary_store.get(boundary_key, UtcMillis::new(cfg.ttl + 1)))?,
        StoreRead::Expired(_)
    ));
    Ok(())
}

#[test]
/// Compares generated record operations with a model of expiry and batch reads.
fn configured_record_histories_match_expiry_and_batch_model()
-> Result<(), Box<dyn std::error::Error>> {
    let cfg = load_record_config()?;
    let started = Instant::now();
    let mut operations = [0_u64; 6];
    let mut corrupt = 0_u64;
    for seed in 0..cfg.seeds {
        let store = Arc::new(MemoryKeyValueStore::new(StoreCapacity::Unbounded));
        let environment = Arc::new(Environment(Arc::clone(&store)));
        let mut state = RecordRunState {
            store,
            environment,
            model: vec![None::<ModelEntry>; cfg.keys_count],
            revision: 0,
            generator: cfg.seed_base.wrapping_add(seed).max(1),
            now: 0,
            corrupt: 0,
        };
        for _ in 0..cfg.transitions {
            let choice = usize::try_from(next(&mut state.generator) % operations.len() as u64)?;
            let slot = usize::try_from(next(&mut state.generator) % cfg.keys_count as u64)?;
            *operations
                .get_mut(choice)
                .ok_or("invalid operation index")? += 1;
            step_record(&cfg, &mut state, choice, slot)?;
            state.now += i64::try_from(next(&mut state.generator) % (cfg.ttl.cast_unsigned() + 2))?;
            assert!(
                started.elapsed().as_secs() <= cfg.seconds,
                "record campaign timed out"
            );
        }
        corrupt += state.corrupt;
    }
    assert!(operations.into_iter().all(|count| count > 0));
    assert!(corrupt > 0);
    verify_boundary_store(&cfg)?;
    campaign_report::completed(
        "persistence_record",
        &json!({
            "seeds": cfg.seeds, "transitions": cfg.transitions,
            "operations": operations, "corrupt": corrupt,
        }),
    )?;
    writeln!(
        std::io::stderr().lock(),
        "record model completed {} seeds x {} transitions; operations={operations:?}; corrupt={corrupt}",
        cfg.seeds,
        cfg.transitions
    )?;
    Ok(())
}
