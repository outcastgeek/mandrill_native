//! Opt-in `crates/effect::persistence` engines:
//! - Regional `PreparedMemoryKeyValueStore` (`put`/`get`/`compare_exchange`/`remove`/`cleanup_expired`)
//! - Generation-fenced `PersistedQueue` (via `persisted_queue!`) + `MemoryPersistedQueueStore`
//! - `RateLimiter` (`FixedWindow` / `AdaptiveWindowPolicy`) + `MemoryRateLimitStore`.

use crate::abi::MandrillStatus;
use crate::engines_a::{exact_payload_demand, prepare_engine_region};
use crate::engines_a_abi::{
    MandrillPersistKvConfig, MandrillQueueSettleAction, MandrillRateLimitSignal,
};
use crate::ffi::{BridgeResult, RegionalMap, map_defect_status, map_memory_status};
use crate::memory::BASE_ALIGNMENT;
use crate::runtime::{MandrillRuntimeEnv, MandrillRuntimeInner, u64_to_i64_sat};
use effect::encoding::{BinaryIdentity, BinaryLimits};
use effect::memory::{Bytes, Memory, RegionId};
use effect::persistence::{
    AdaptiveFeedback, AdaptiveSignal, AdaptiveWindowPolicy, CompareExchange, FeedbackOutcome,
    HasPersistedQueueStore, HasRateLimitStore, MemoryPersistedQueueStore, MemoryQueueStoreError,
    MemoryRateLimitError, MemoryRateLimitStore, PersistedQueue, PersistedQueueError,
    PersistedQueueName, PreparedMemoryKeyValueStore, PreparedStoreCapacity, PreparedStoreError,
    PreparedStoreRead, QueueClaimOptions, QueueClaimToken, QueueDeadLetterReason, QueueMessageId,
    QueueMessagePolicy, QueueOfferOutcome, QueueOwner, QueueRetry, QueueSettlement,
    QueueSettlementAction, QueueStoreCapacity, RateLimitDecision, RateLimitError, RateLimitPeriod,
    RateLimitPolicy, RateLimitStoreCapacity, RateLimiter, StoreRevision,
};
use effect::{
    Exit, KeyDomain, KeyNamespace, KeySegment, LogLevel, StableKey, UtcMillis, effect_provide_some,
    json_bytes, persisted_queue,
};
use effect_tracing::SinkFieldValue;
use std::num::{NonZeroU32, NonZeroU64, NonZeroUsize};
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;

const PERSIST_KV_REGION: RegionId = RegionId::named("mandrill.engines_a.kv");
const MAX_KV_SLOTS: u32 = 16_384;
const MAX_KV_BYTES: u32 = 1_048_576;
const MAX_QUEUE_CAPACITY: usize = 16_384;
const RATELIMIT_STORE_CAP: usize = 4096;
const QUEUE_LEASE_MS: u64 = 30_000;
const QUEUE_MAX_ATTEMPTS: u32 = 64;
const QUEUE_ACK_RETENTION_SECS: u64 = 60;

// ===========================================================================
// 1. Regional `PreparedMemoryKeyValueStore`
// ===========================================================================

fn resolve_kv_slots(raw: u32, default_val: u32, label: &'static str) -> BridgeResult<NonZeroUsize> {
    let effective = if raw == 0 { default_val } else { raw };
    if effective > MAX_KV_SLOTS {
        return Err((MandrillStatus::InvalidConfig, label));
    }
    usize::try_from(effective)
        .ok()
        .and_then(NonZeroUsize::new)
        .ok_or((MandrillStatus::InvalidConfig, label))
}

fn resolve_kv_bytes(raw: u32, default_val: u32, label: &'static str) -> BridgeResult<Bytes> {
    let effective = if raw == 0 { default_val } else { raw };
    if effective > MAX_KV_BYTES {
        return Err((MandrillStatus::InvalidConfig, label));
    }
    usize::try_from(effective)
        .map(Bytes::new)
        .map_err(|_| (MandrillStatus::InvalidConfig, label))
}

fn parse_kv_capacity(raw: MandrillPersistKvConfig) -> BridgeResult<PreparedStoreCapacity> {
    let defs = MandrillPersistKvConfig::defaults();
    Ok(PreparedStoreCapacity {
        entries: resolve_kv_slots(raw.entries, defs.entries, "invalid kv entries")?,
        key_slots: resolve_kv_slots(raw.key_slots, defs.key_slots, "invalid kv key_slots")?,
        key_bytes: resolve_kv_bytes(raw.key_bytes, defs.key_bytes, "invalid kv key_bytes")?,
        value_slots: resolve_kv_slots(raw.value_slots, defs.value_slots, "invalid kv value_slots")?,
        value_bytes: resolve_kv_bytes(raw.value_bytes, defs.value_bytes, "invalid kv value_bytes")?,
        batches: resolve_kv_slots(raw.batches, defs.batches, "invalid kv batches")?,
        keys_per_batch: resolve_kv_slots(
            raw.keys_per_batch,
            defs.keys_per_batch,
            "invalid kv keys_per_batch",
        )?,
    })
}

const fn map_kv_error(err: PreparedStoreError) -> MandrillStatus {
    match err {
        PreparedStoreError::Memory(m) => map_memory_status(m),
        PreparedStoreError::RevisionOverflow => MandrillStatus::Conflict,
    }
}

fn compute_expiry(rt: &MandrillRuntimeInner, ttl_ms: u64) -> BridgeResult<Option<UtcMillis>> {
    if ttl_ms == 0 {
        return Ok(None);
    }
    rt.env
        .wall_clock
        .now_utc_millis()
        .checked_add(Duration::from_millis(ttl_ms))
        .map(Some)
        .map_err(|_| (MandrillStatus::InvalidArg, "KV ttl_ms timestamp overflow"))
}

/// Owned regional `PreparedMemoryKeyValueStore`.
///
/// Field declaration order ensures `store` drops BEFORE `_memory`.
pub struct KvHandle {
    store: PreparedMemoryKeyValueStore,
    reserved_bytes: u64,
    _memory: Memory<'static>,
}

impl KvHandle {
    pub(crate) fn create(
        alloc: effect::memory::RegionAllocator<'static>,
        raw: MandrillPersistKvConfig,
    ) -> BridgeResult<Self> {
        let cap = parse_kv_capacity(raw)?;
        let map_mem = |e| (map_memory_status(e), "KV regional storage calculation failed");
        let payload = PreparedMemoryKeyValueStore::storage_bytes(cap).map_err(map_mem)?;
        let allocs = cap
            .key_slots
            .get()
            .saturating_add(cap.value_slots.get())
            .saturating_add(cap.batches.get())
            .saturating_add(32);
        let demand = exact_payload_demand(payload, allocs, BASE_ALIGNMENT).map_err(map_mem)?;
        let prepared = prepare_engine_region(
            alloc,
            PERSIST_KV_REGION,
            demand,
            "KV region preparation refused",
        )?;
        let reserved_bytes = u64::try_from(prepared.report().reserved.get()).unwrap_or(u64::MAX);
        let store = PreparedMemoryKeyValueStore::prepare(&prepared, PERSIST_KV_REGION, cap)
            .map_err(|e| (map_memory_status(e), "PreparedMemoryKeyValueStore prepare refused"))?;
        Ok(Self {
            store,
            reserved_bytes,
            _memory: prepared.seal(),
        })
    }

    #[must_use]
    pub(crate) const fn reserved_bytes(&self) -> u64 {
        self.reserved_bytes
    }

    pub(crate) fn put(
        &self,
        rt: &MandrillRuntimeInner,
        key: &[u8],
        val: &[u8],
        ttl_ms: u64,
    ) -> BridgeResult<u64> {
        let expires_at = compute_expiry(rt, ttl_ms)?;
        self.store
            .put(key, val, expires_at)
            .map(StoreRevision::value)
            .map_err(|e| (map_kv_error(e), "KV put refused"))
    }

    pub(crate) fn get(
        &self,
        rt: &MandrillRuntimeInner,
        key: &[u8],
    ) -> BridgeResult<(u64, Vec<u8>)> {
        let now = rt.env.wall_clock.now_utc_millis();
        let read = self
            .store
            .get(key, now)
            .map_err(|e| (map_memory_status(e), "KV get refused"))?;
        match read {
            PreparedStoreRead::Found(entry) => {
                Ok((entry.revision.value(), entry.value.bytes().to_vec()))
            }
            PreparedStoreRead::Missing => Err((MandrillStatus::NotFound, "KV key not found")),
            PreparedStoreRead::Expired(_) => Err((MandrillStatus::NotFound, "KV key expired")),
        }
    }

    pub(crate) fn cas(
        &self,
        rt: &MandrillRuntimeInner,
        key: &[u8],
        expected_rev: u64,
        new_val: &[u8],
        ttl_ms: u64,
    ) -> BridgeResult<(u64, bool)> {
        let expected = if expected_rev == 0 {
            None
        } else {
            let rev = StoreRevision::from_recorded(expected_rev)
                .map_err(|_| (MandrillStatus::InvalidArg, "invalid expected_rev"))?;
            Some(rev)
        };
        let expires_at = compute_expiry(rt, ttl_ms)?;
        let outcome = self
            .store
            .compare_exchange(key, expected, Some((new_val, expires_at)))
            .map_err(|e| (map_kv_error(e), "KV compare_exchange refused"))?;
        match outcome {
            CompareExchange::Written(rev) => Ok((rev.value(), true)),
            CompareExchange::Conflict { actual } => {
                let actual_rev = actual.map_or(0, StoreRevision::value);
                rt.env.otel_emit_borrowed(
                    LogLevel::Warn,
                    "effect::persistence",
                    "persistence.cas_conflict",
                    &[
                        ("kind", SinkFieldValue::Str("kv_cas")),
                        (
                            "expected_rev",
                            SinkFieldValue::I64(u64_to_i64_sat(expected_rev)),
                        ),
                        ("actual_rev", SinkFieldValue::I64(u64_to_i64_sat(actual_rev))),
                    ],
                );
                Ok((actual_rev, false))
            }
        }
    }

    pub(crate) fn remove(&self, key: &[u8]) -> BridgeResult<()> {
        if self.store.remove(key).is_some() {
            Ok(())
        } else {
            Err((MandrillStatus::NotFound, "KV key not found for removal"))
        }
    }

    pub(crate) fn cleanup_expired(&self, rt: &MandrillRuntimeInner) -> u64 {
        let now = rt.env.wall_clock.now_utc_millis();
        u64::try_from(self.store.cleanup_expired(now)).unwrap_or(u64::MAX)
    }
}

// ===========================================================================
// 2. Generation-Fenced `PersistedQueue` (`persisted_queue!`)
// ===========================================================================

struct PersistQueueDomain;

impl KeyDomain for PersistQueueDomain {
    const TAG: &'static str = "mandrill.engines_a.persist_queue";
}

struct PersistQueueEnv(Arc<MemoryPersistedQueueStore>);

impl HasPersistedQueueStore for PersistQueueEnv {
    type Store = MemoryPersistedQueueStore;

    fn persisted_queue_store(&self) -> Arc<Self::Store> {
        Arc::clone(&self.0)
    }
}

/// Outcome of claiming one message from `PersistQueueHandle`.
pub enum QueueClaimResult {
    Claimed {
        claim_id: u64,
        generation: u64,
        payload: Vec<u8>,
    },
    Underbudget(usize),
}

const fn map_queue_store_error(err: MemoryQueueStoreError) -> MandrillStatus {
    match err {
        MemoryQueueStoreError::CapacityExceeded => MandrillStatus::NoSlot,
        MemoryQueueStoreError::SequenceOverflow
        | MemoryQueueStoreError::GenerationOverflow
        | MemoryQueueStoreError::AttemptOverflow => MandrillStatus::Conflict,
        MemoryQueueStoreError::Time(_) => MandrillStatus::InvalidArg,
        MemoryQueueStoreError::InconsistentState => MandrillStatus::InternalDefect,
    }
}

const fn map_persisted_queue_error(
    err: &PersistedQueueError<MemoryQueueStoreError>,
) -> MandrillStatus {
    match err {
        PersistedQueueError::Encoding(_) => MandrillStatus::ProtocolError,
        PersistedQueueError::WrongQueue | PersistedQueueError::InputConsumed => {
            MandrillStatus::InternalDefect
        }
        PersistedQueueError::Backend(b) | PersistedQueueError::Uncertain { source: b, .. } => {
            map_queue_store_error(*b)
        }
    }
}

/// Generation-fenced `PersistedQueue` handle backed by `MemoryPersistedQueueStore`.
pub struct PersistQueueHandle {
    store: Arc<MemoryPersistedQueueStore>,
    queue: PersistedQueue<Vec<u8>, PersistQueueDomain>,
    namespace: KeyNamespace<PersistQueueDomain>,
    owner: QueueOwner,
    next_msg_id: AtomicU64,
    capacity: usize,
    key_to_id: RegionalMap<Arc<[u8]>, u64>,
}

impl PersistQueueHandle {
    /// Release the regional key-to-id index prior to runtime memory seal.
    pub(crate) fn close(&self) {
        self.key_to_id.clear_and_release();
    }

    pub(crate) fn create(capacity: usize) -> BridgeResult<Self> {
        if capacity == 0 || capacity > MAX_QUEUE_CAPACITY {
            return Err((
                MandrillStatus::InvalidConfig,
                "persist queue capacity must be in 1..=16384",
            ));
        }
        let cap = NonZeroUsize::new(capacity)
            .ok_or((MandrillStatus::InvalidConfig, "persist queue capacity zero"))?;
        let name = PersistedQueueName::new("mandrill.persist.queue")
            .map_err(|_| (MandrillStatus::InternalDefect, "invalid queue name"))?;
        let identity = BinaryIdentity::new("mandrill.queue.bytes", NonZeroU64::MIN)
            .map_err(|_| (MandrillStatus::InternalDefect, "invalid binary identity"))?;
        let limit_bytes = NonZeroUsize::MIN.saturating_add(1_048_575);
        let limit_small = NonZeroUsize::MIN.saturating_add(1023);
        let limits = BinaryLimits {
            bytes: limit_bytes,
            depth: limit_small,
            nodes: limit_small,
            collection: limit_bytes,
            steps: limit_bytes,
        };
        let max_attempts = NonZeroU32::new(QUEUE_MAX_ATTEMPTS)
            .ok_or((MandrillStatus::InternalDefect, "invalid max attempts"))?;
        let queue: PersistedQueue<Vec<u8>, PersistQueueDomain> = persisted_queue! {
            name: name,
            payload: json_bytes(None),
            identity: identity,
            limits: limits,
            policy: QueueMessagePolicy {
                maximum_attempts: max_attempts,
                acknowledged_retention: Duration::from_secs(QUEUE_ACK_RETENTION_SECS),
            },
        };
        let namespace = KeyNamespace::<PersistQueueDomain>::new("items")
            .map_err(|_| (MandrillStatus::InternalDefect, "invalid queue key namespace"))?;
        let owner = QueueOwner::new("mandrill-worker")
            .map_err(|_| (MandrillStatus::InternalDefect, "invalid queue owner"))?;
        let store = Arc::new(MemoryPersistedQueueStore::new(QueueStoreCapacity::Bounded(
            cap,
        )));
        Ok(Self {
            store,
            queue,
            namespace,
            owner,
            next_msg_id: AtomicU64::new(1),
            capacity,
            key_to_id: RegionalMap::new(),
        })
    }

    fn make_key(&self, id: u64) -> BridgeResult<StableKey<PersistQueueDomain>> {
        StableKey::new(&self.namespace, [KeySegment::Unsigned(id)])
            .map_err(|_| (MandrillStatus::InvalidArg, "failed to encode queue message key"))
    }

    fn run_queue_effect<A: Send + 'static>(
        &self,
        rt: &MandrillRuntimeInner,
        inner: effect::Effect<A, PersistedQueueError<MemoryQueueStoreError>, PersistQueueEnv>,
        label: &'static str,
    ) -> BridgeResult<A> {
        let env = Arc::new(PersistQueueEnv(Arc::clone(&self.store)));
        let eff = effect_provide_some! {
            shared;
            program: inner,
            project: move |_: &MandrillRuntimeEnv| Arc::clone(&env),
        };
        let exit = rt
            .env
            .block_on_framed(&eff)
            .map_err(|e| (map_memory_status(e), label))?;
        match exit {
            Exit::Success(val) => Ok(val),
            Exit::Fail(err) => Err((map_persisted_queue_error(&err), label)),
            Exit::Interrupted => Err((MandrillStatus::Cancelled, label)),
            Exit::Die(d) => Err((map_defect_status(&d), label)),
            Exit::FinalizationFailed(_) => Err((MandrillStatus::InternalDefect, label)),
        }
    }

    pub(crate) fn offer(&self, rt: &MandrillRuntimeInner, payload: &[u8]) -> BridgeResult<u64> {
        let id = self.next_msg_id.fetch_add(1, Ordering::Relaxed);
        let key = self.make_key(id)?;
        let key_bytes: Arc<[u8]> = Arc::from(QueueMessageId::from_key(key.clone()).as_bytes());
        let now = rt.env.wall_clock.now_utc_millis();
        let bytes = payload.to_vec();
        let outcome = self.run_queue_effect(
            rt,
            self.queue.offer(key, move || bytes.clone(), now, now),
            "persist queue offer failed",
        )?;
        match outcome {
            QueueOfferOutcome::Accepted { .. } => {
                let _ = self.key_to_id.insert_in(
                    &rt.engines_a.alloc,
                    self.capacity,
                    key_bytes,
                    id,
                    "persist queue key_to_id refused",
                )?;
                Ok(id)
            }
            QueueOfferOutcome::Duplicate { .. } | QueueOfferOutcome::ConflictingId => {
                Err((MandrillStatus::Conflict, "persist queue offer id conflict"))
            }
        }
    }

    pub(crate) fn claim(
        &self,
        rt: &MandrillRuntimeInner,
        out_cap: usize,
    ) -> BridgeResult<QueueClaimResult> {
        let now = rt.env.wall_clock.now_utc_millis();
        let lease_until = now
            .checked_add(Duration::from_millis(QUEUE_LEASE_MS))
            .map_err(|_| (MandrillStatus::InvalidArg, "queue lease timestamp overflow"))?;
        let opts = QueueClaimOptions::new(self.owner.clone(), now, lease_until, NonZeroUsize::MIN)
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid queue claim options"))?;
        let claims = self.run_queue_effect(rt, self.queue.claim(opts), "persist queue claim")?;
        let Some(claim) = claims.into_iter().next() else {
            return Err((MandrillStatus::NotFound, "persist queue has no ready items"));
        };
        let decoded = self
            .queue
            .decode_claim(claim)
            .map_err(|_| (MandrillStatus::ProtocolError, "persist queue claim decode failed"))?;
        if out_cap < decoded.payload.len() {
            let retry = QueueRetry::new(now, now)
                .map_err(|_| (MandrillStatus::InternalDefect, "queue retry bounds invalid"))?;
            let _ = self.run_queue_effect(
                rt,
                self.queue
                    .settle(decoded.claim.token, QueueSettlementAction::Retry(retry)),
                "persist queue underbudget retry",
            );
            return Ok(QueueClaimResult::Underbudget(decoded.payload.len()));
        }
        let id_bytes = decoded.claim.token.id().as_bytes();
        let claim_id = self
            .key_to_id
            .with_entries(|entries| {
                entries
                    .iter()
                    .find(|(k, _)| k.as_ref() == id_bytes)
                    .map(|(_, id)| *id)
            })
            .ok_or((MandrillStatus::InternalDefect, "claimed queue key untracked"))?;
        Ok(QueueClaimResult::Claimed {
            claim_id,
            generation: decoded.claim.token.generation().get(),
            payload: decoded.payload,
        })
    }

    pub(crate) fn settle(
        &self,
        rt: &MandrillRuntimeInner,
        claim_id: u64,
        claim_gen: u64,
        action: MandrillQueueSettleAction,
    ) -> BridgeResult<()> {
        if claim_id == 0 {
            return Err((MandrillStatus::InvalidArg, "claim_id must be non-zero"));
        }
        let generation = NonZeroU64::new(claim_gen)
            .ok_or((MandrillStatus::InvalidArg, "claim_gen must be non-zero"))?;
        let key = self.make_key(claim_id)?;
        let msg_id = QueueMessageId::from_key(key);
        let key_bytes: Arc<[u8]> = Arc::from(msg_id.as_bytes());
        let token = QueueClaimToken::new(
            self.queue.name().clone(),
            msg_id,
            self.owner.clone(),
            generation,
        );
        let now = rt.env.wall_clock.now_utc_millis();
        let settle_action = match action {
            MandrillQueueSettleAction::Ack => QueueSettlementAction::Acknowledge { at: now },
            MandrillQueueSettleAction::Requeue => {
                let retry = QueueRetry::new(now, now)
                    .map_err(|_| (MandrillStatus::InvalidArg, "invalid queue requeue instant"))?;
                QueueSettlementAction::Retry(retry)
            }
            MandrillQueueSettleAction::DeadLetter => QueueSettlementAction::DeadLetter {
                at: now,
                reason: QueueDeadLetterReason::Administrative(Arc::from("ffi-dead-letter")),
            },
        };
        let outcome = self.run_queue_effect(
            rt,
            self.queue.settle(token, settle_action),
            "persist queue settle failed",
        )?;
        match outcome {
            QueueSettlement::Applied => {
                if matches!(
                    action,
                    MandrillQueueSettleAction::Ack | MandrillQueueSettleAction::DeadLetter
                ) {
                    let _ = self.key_to_id.remove(&key_bytes);
                }
                Ok(())
            }
            QueueSettlement::StaleClaim => {
                rt.env.otel_emit_borrowed(
                    LogLevel::Warn,
                    "effect::persistence",
                    "persistence.cas_conflict",
                    &[
                        ("kind", SinkFieldValue::Str("queue_stale_claim")),
                        ("claim_id", SinkFieldValue::I64(u64_to_i64_sat(claim_id))),
                        ("claim_gen", SinkFieldValue::I64(u64_to_i64_sat(claim_gen))),
                    ],
                );
                Err((
                    MandrillStatus::Conflict,
                    "stale queue claim generation rejected",
                ))
            }
            QueueSettlement::Missing => {
                Err((MandrillStatus::NotFound, "queue message not found"))
            }
        }
    }
}

// ===========================================================================
// 3. `RateLimiter` (`FixedWindow` / `AdaptiveWindowPolicy`)
// ===========================================================================

struct RateLimitDomain;

impl KeyDomain for RateLimitDomain {
    const TAG: &'static str = "mandrill.engines_a.ratelimit";
}

struct RateLimitEnv(Arc<MemoryRateLimitStore>);

impl HasRateLimitStore for RateLimitEnv {
    type Store = MemoryRateLimitStore;

    fn rate_limit_store(&self) -> Arc<Self::Store> {
        Arc::clone(&self.0)
    }
}

const fn map_ratelimit_error(err: &RateLimitError<MemoryRateLimitError>) -> MandrillStatus {
    match err {
        RateLimitError::UnsupportedFeedback => MandrillStatus::InvalidConfig,
        RateLimitError::Uncertain(MemoryRateLimitError::CapacityExceeded) => MandrillStatus::NoSlot,
        RateLimitError::Uncertain(
            MemoryRateLimitError::PolicyConflict | MemoryRateLimitError::ClockRegression,
        ) => MandrillStatus::Conflict,
        RateLimitError::Uncertain(MemoryRateLimitError::ArithmeticOverflow) => {
            MandrillStatus::InvalidArg
        }
    }
}

/// Owned `RateLimiter` + `MemoryRateLimitStore` handle.
pub struct RateLimitHandle {
    store: Arc<MemoryRateLimitStore>,
    limiter: RateLimiter<RateLimitDomain>,
    namespace: KeyNamespace<RateLimitDomain>,
    next_ordinal: AtomicU64,
}

impl RateLimitHandle {
    pub(crate) fn create(
        limit: u64,
        window_ms: u64,
        min_limit: u64,
        max_limit: u64,
    ) -> BridgeResult<Self> {
        let initial = NonZeroU64::new(limit)
            .ok_or((MandrillStatus::InvalidConfig, "ratelimit limit must be > 0"))?;
        let period_ms = NonZeroU64::new(window_ms).ok_or((
            MandrillStatus::InvalidConfig,
            "ratelimit window_ms must be > 0",
        ))?;
        let period = RateLimitPeriod::from_millis(period_ms);
        let policy = if min_limit == 0 && max_limit == 0 {
            RateLimitPolicy::FixedWindow {
                capacity: initial,
                period,
            }
        } else {
            let min = NonZeroU64::new(min_limit).ok_or((
                MandrillStatus::InvalidConfig,
                "ratelimit min_limit must be > 0 when adaptive",
            ))?;
            let max = NonZeroU64::new(max_limit).ok_or((
                MandrillStatus::InvalidConfig,
                "ratelimit max_limit must be > 0 when adaptive",
            ))?;
            let adaptive = AdaptiveWindowPolicy::new(
                period,
                min,
                max,
                initial,
                NonZeroU64::MIN,
                NonZeroU64::MIN,
            )
            .map_err(|_| (MandrillStatus::InvalidConfig, "invalid adaptive ratelimit bounds"))?;
            RateLimitPolicy::AdaptiveWindow(adaptive)
        };
        let cap = NonZeroUsize::new(RATELIMIT_STORE_CAP)
            .ok_or((MandrillStatus::InternalDefect, "invalid ratelimit store cap"))?;
        let namespace = KeyNamespace::<RateLimitDomain>::new("keys")
            .map_err(|_| (MandrillStatus::InternalDefect, "invalid ratelimit namespace"))?;
        Ok(Self {
            store: Arc::new(MemoryRateLimitStore::new(RateLimitStoreCapacity::Bounded(
                cap,
            ))),
            limiter: RateLimiter::new(policy),
            namespace,
            next_ordinal: AtomicU64::new(1),
        })
    }

    fn make_key(&self, key: &[u8]) -> BridgeResult<StableKey<RateLimitDomain>> {
        StableKey::new(&self.namespace, [KeySegment::Binary(Arc::from(key))])
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid ratelimit key"))
    }

    fn run_rl_effect<A: Send + 'static>(
        &self,
        rt: &MandrillRuntimeInner,
        inner: effect::Effect<A, RateLimitError<MemoryRateLimitError>, RateLimitEnv>,
        label: &'static str,
    ) -> BridgeResult<A> {
        let env = Arc::new(RateLimitEnv(Arc::clone(&self.store)));
        let eff = effect_provide_some! {
            shared;
            program: inner,
            project: move |_: &MandrillRuntimeEnv| Arc::clone(&env),
        };
        let exit = rt
            .env
            .block_on_framed(&eff)
            .map_err(|e| (map_memory_status(e), label))?;
        match exit {
            Exit::Success(val) => Ok(val),
            Exit::Fail(err) => Err((map_ratelimit_error(&err), label)),
            Exit::Interrupted => Err((MandrillStatus::Cancelled, label)),
            Exit::Die(d) => Err((map_defect_status(&d), label)),
            Exit::FinalizationFailed(_) => Err((MandrillStatus::InternalDefect, label)),
        }
    }

    pub(crate) fn check(
        &self,
        rt: &MandrillRuntimeInner,
        key: &[u8],
    ) -> BridgeResult<(bool, u64)> {
        let stable_key = self.make_key(key)?;
        let now = rt.env.wall_clock.now_utc_millis();
        let decision = self.run_rl_effect(
            rt,
            self.limiter.acquire(stable_key, now, NonZeroU64::MIN),
            "ratelimit check failed",
        )?;
        match decision {
            RateLimitDecision::Allowed { remaining } => Ok((true, remaining)),
            RateLimitDecision::Denied { remaining, .. } => Ok((false, remaining)),
            RateLimitDecision::ImpossibleCost { .. }
            | RateLimitDecision::AdaptationRequired { .. } => Ok((false, 0)),
        }
    }

    pub(crate) fn feedback(
        &self,
        rt: &MandrillRuntimeInner,
        key: &[u8],
        signal: MandrillRateLimitSignal,
    ) -> BridgeResult<u64> {
        let stable_key = self.make_key(key)?;
        let now = rt.env.wall_clock.now_utc_millis();
        let raw_ord = self.next_ordinal.fetch_add(1, Ordering::Relaxed);
        let ordinal = NonZeroU64::new(raw_ord)
            .ok_or((MandrillStatus::Conflict, "ratelimit feedback ordinal overflow"))?;
        let adaptive_signal = match signal {
            MandrillRateLimitSignal::Healthy => AdaptiveSignal::Healthy,
            MandrillRateLimitSignal::Overloaded => AdaptiveSignal::Overloaded,
        };
        let outcome = self.run_rl_effect(
            rt,
            self.limiter.feedback(
                stable_key,
                AdaptiveFeedback {
                    instant: now,
                    ordinal,
                    signal: adaptive_signal,
                },
            ),
            "ratelimit feedback failed",
        )?;
        match outcome {
            FeedbackOutcome::Applied { current } | FeedbackOutcome::IgnoredStale { current } => {
                Ok(current.get())
            }
        }
    }
}
