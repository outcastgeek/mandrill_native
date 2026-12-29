//! Regional `crates/effect::cluster` engine (`ClusterAddress`, `ClusterEntityId`,
//! `OwnershipGeneration`, `ActivationLease`, `ClusterDefinition` via `cluster!` / `entity!`,
//! `MemoryClusterMessageStore` via `cluster!`, and `PreparedClusterRunnerMemory`).

use crate::abi::MandrillStatus;
use crate::engines_a::{exact_payload_demand, prepare_engine_region};
use crate::event_ring::StackFmt;
use crate::ffi::{BridgeResult, map_defect_status, map_memory_status};
use crate::memory::BASE_ALIGNMENT;
use crate::runtime::{MandrillRuntimeEnv, MandrillRuntimeInner, u64_to_i64_sat};
use core::fmt::Write as _;
use effect::cluster::{
    AcceptancePolicy, ActivationId, ActivationOutcome, ActivationPhase, ClusterActivationStore,
    ClusterAddress, ClusterDefinition, ClusterEntityId, ClusterEntityType, ClusterObserverId,
    ClusterOwner, ClusterRequestId, ClusterRunOutcome, ClusterRunner, ClusterShardId,
    ClusterStoreError, MemoryClusterMessageStore, MessageAcceptance, OwnershipGeneration,
    PayloadConflictPolicy, PreparedAcceptedRequest, PreparedClusterActivationCapacity,
    PreparedClusterDelivery, PreparedClusterExecutor, PreparedClusterRunRequest,
    PreparedClusterRunnerError, PreparedClusterRunnerMemory, PreparedClusterStoreCapacity,
    PreparedClusterStoreError, ReplyKind,
};
use effect::encoding::FramePolicy;
use effect::memory::{Bytes, Memory, MemoryError, RegionId};
use effect::rpc::{OperationId, RpcEnvelopePolicy, RpcVersion};
use effect::{
    Effect, Exit, KeyDomain, KeyNamespace, KeySegment, LogLevel, ParseLimits, StableKey, UtcMillis,
    cluster, effect_provide_some, effect_sync, effect_try_future, entity, entity_resource,
    json_string, rpc_operation,
};
use effect_tracing::SinkFieldValue;
use std::convert::Infallible;
use std::future::Future;
use std::num::{NonZeroU32, NonZeroU64, NonZeroUsize};
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;

const CLUSTER_REGION: RegionId = RegionId::named("mandrill.engines_a.cluster");
const MAX_SHARD_COUNT: u32 = 1024;
const CLUSTER_ADDRESSES: usize = 64;
const CLUSTER_RECORDS: usize = 128;
const CLUSTER_PAYLOADS: usize = 256;
const CLUSTER_PAYLOAD_BYTES: usize = 4096;
const CLUSTER_SNAPSHOTS: usize = 8;
const CLUSTER_RECORDS_PER_PAGE: usize = 4;
const CLUSTER_MAX_PENDING: usize = 16;
const DISPATCH_LEASE_MS: u64 = 5_000;

struct ClusterDomain;

impl KeyDomain for ClusterDomain {
    const TAG: &'static str = "mandrill.engines_a.cluster";
}

/// Deterministic FNV-1a 64-bit shard assignment across `0..shard_count`.
fn compute_shard_index(entity_type: &str, entity_id: &str, shard_count: NonZeroU32) -> u64 {
    let mut hash: u64 = 0xcbf2_9ce4_8422_2325;
    for &b in entity_type.as_bytes() {
        hash ^= u64::from(b);
        hash = hash.wrapping_mul(0x0100_0000_01b3);
    }
    hash ^= 0xff;
    hash = hash.wrapping_mul(0x0100_0000_01b3);
    for &b in entity_id.as_bytes() {
        hash ^= u64::from(b);
        hash = hash.wrapping_mul(0x0100_0000_01b3);
    }
    hash % u64::from(shard_count.get())
}

const fn map_cluster_store_error(err: ClusterStoreError) -> MandrillStatus {
    match err {
        ClusterStoreError::LeaseNotAfterClaim
        | ClusterStoreError::RetentionOverflow
        | ClusterStoreError::InvalidAcknowledgement
        | ClusterStoreError::LeaseRegression => MandrillStatus::InvalidArg,
        ClusterStoreError::CapacityExceeded
        | ClusterStoreError::SequenceExhausted
        | ClusterStoreError::ClaimGenerationExhausted
        | ClusterStoreError::AttemptExhausted
        | ClusterStoreError::ActivationGenerationExhausted => MandrillStatus::NoSlot,
        ClusterStoreError::MissingRequest => MandrillStatus::NotFound,
        ClusterStoreError::WrongOwner
        | ClusterStoreError::StaleClaim
        | ClusterStoreError::AlreadyCompleted
        | ClusterStoreError::ChunkGap
        | ClusterStoreError::ChunkConflict
        | ClusterStoreError::ReplyConflict
        | ClusterStoreError::PayloadConflict
        | ClusterStoreError::ActivationLeaseExpired => MandrillStatus::Conflict,
        ClusterStoreError::InputConsumed => MandrillStatus::InternalDefect,
    }
}

const fn map_prepared_cluster_error(err: PreparedClusterStoreError) -> MandrillStatus {
    match err {
        PreparedClusterStoreError::Store(s) => map_cluster_store_error(s),
        PreparedClusterStoreError::Memory(m) => map_memory_status(m),
    }
}

const fn map_runner_error(
    err: &PreparedClusterRunnerError<Infallible, Infallible>,
) -> MandrillStatus {
    match err {
        PreparedClusterRunnerError::Memory(m) => map_memory_status(*m),
        PreparedClusterRunnerError::UncertainClaim(s) => map_cluster_store_error(*s),
        PreparedClusterRunnerError::Execution { .. }
        | PreparedClusterRunnerError::UncertainCompletionClock { .. } => {
            MandrillStatus::InternalDefect
        }
        PreparedClusterRunnerError::UncertainCompletion { source, .. } => {
            map_prepared_cluster_error(*source)
        }
    }
}

/// Prepared native executor that records a fenced deterministic reply into the preadmitted buffer.
struct FencedEchoExecutor {
    entity_type: String,
    entity_id: String,
    generation: u64,
}

impl PreparedClusterExecutor for FencedEchoExecutor {
    type Reservation = ();
    type Error = Infallible;

    fn try_reserve(
        &self,
        _owner: &ClusterOwner,
        _reply_capacity: Bytes,
    ) -> Result<Self::Reservation, MemoryError> {
        Ok(())
    }

    fn execute(
        &self,
        (): Self::Reservation,
        mut delivery: PreparedClusterDelivery,
    ) -> impl Future<Output = Result<(PreparedClusterDelivery, ReplyKind), Self::Error>> + Send
    {
        let mut gen_buf = StackFmt::<32>::new();
        let _ = write!(gen_buf, ":gen={}:", self.generation);
        let _ = delivery.append_reply(b"ok:");
        let _ = delivery.append_reply(self.entity_type.as_bytes());
        let _ = delivery.append_reply(b":");
        let _ = delivery.append_reply(self.entity_id.as_bytes());
        let _ = delivery.append_reply(gen_buf.as_str().as_bytes());
        let len = delivery.payload().len();
        if len > 0 {
            let mut payload_copy = [0_u8; CLUSTER_PAYLOAD_BYTES];
            if let (Some(src), Some(dst)) =
                (delivery.payload().get(..len), payload_copy.get_mut(..len))
            {
                dst.copy_from_slice(src);
                let _ = delivery.append_reply(dst);
            }
        }
        core::future::ready(Ok((delivery, ReplyKind::Success)))
    }
}

fn cluster_echo_handler(
    state: Arc<()>,
    req: String,
) -> Effect<String, String, MandrillRuntimeEnv> {
    effect_sync! {
        once;
        body: move || {
            drop(state);
            req
        },
    }
}

fn build_cluster_catalog() -> BridgeResult<ClusterDefinition<MandrillStatus, MandrillRuntimeEnv>> {
    let limit = NonZeroUsize::MIN.saturating_add(4095);
    let policy = RpcEnvelopePolicy {
        frame: FramePolicy {
            maximum_payload: limit,
        },
        json: ParseLimits {
            bytes: limit,
            depth: NonZeroUsize::MIN.saturating_add(63),
            nodes: limit,
            collection: limit,
            issues: NonZeroUsize::MIN.saturating_add(63),
        },
    };
    let op_id = OperationId::new("dispatch")
        .map_err(|_| (MandrillStatus::InternalDefect, "invalid cluster op id"))?;
    let dispatch_op = rpc_operation! {
        id: op_id,
        version: RpcVersion::new(NonZeroU32::MIN),
        request: json_string(),
        success: json_string(),
        error: json_string(),
        limits: policy.json,
    };
    let entity_type = ClusterEntityType::new("mandrill.entity")
        .map_err(|_| (MandrillStatus::InternalDefect, "invalid cluster entity type"))?;
    let resources = entity_resource! { () };
    let entity_def = entity! {
        entity_type: entity_type,
        resources: resources,
        handlers: [
            dispatch_op => cluster_echo_handler,
        ],
    };
    cluster! {
        policy: policy,
        entities: [entity_def],
    }
    .map_err(|_| (MandrillStatus::InternalDefect, "cluster catalog assembly failed"))
}

fn build_cluster_capacity() -> BridgeResult<PreparedClusterStoreCapacity> {
    let make_nz = |n: usize| {
        NonZeroUsize::new(n)
            .ok_or((MandrillStatus::InternalDefect, "cluster capacity constant zero"))
    };
    Ok(PreparedClusterStoreCapacity {
        activation: PreparedClusterActivationCapacity {
            addresses: make_nz(CLUSTER_ADDRESSES)?,
            identity_bytes_per_address: Bytes::new(512),
        },
        records: make_nz(CLUSTER_RECORDS)?,
        chunks_per_record: NonZeroUsize::MIN,
        observers_per_record: NonZeroUsize::MIN.saturating_add(1),
        identity_bytes_per_record: Bytes::new(512),
        identity_bytes_per_observer: Bytes::new(128),
        payloads: make_nz(CLUSTER_PAYLOADS)?,
        bytes_per_payload: Bytes::new(CLUSTER_PAYLOAD_BYTES),
        snapshots: make_nz(CLUSTER_SNAPSHOTS)?,
        records_per_page: make_nz(CLUSTER_RECORDS_PER_PAGE)?,
    })
}

/// Owned regional `MemoryClusterMessageStore`, `PreparedClusterRunnerMemory`, and `ClusterDefinition`.
///
/// Field declaration order guarantees every regional pool drops BEFORE `_memory`.
pub struct ClusterHandle {
    shard_count: NonZeroU32,
    store: MemoryClusterMessageStore,
    runner_memory: Arc<PreparedClusterRunnerMemory>,
    _catalog: ClusterDefinition<MandrillStatus, MandrillRuntimeEnv>,
    entity_ns: KeyNamespace<ClusterDomain>,
    shard_ns: KeyNamespace<ClusterDomain>,
    owner_ns: KeyNamespace<ClusterDomain>,
    req_ns: KeyNamespace<ClusterDomain>,
    obs_ns: KeyNamespace<ClusterDomain>,
    next_req_id: AtomicU64,
    reserved_bytes: u64,
    _memory: Memory<'static>,
}

impl ClusterHandle {
    /// Prepare a self-contained regional cluster store, activation fence table, and runner memory.
    pub(crate) fn create(
        alloc: effect::memory::RegionAllocator<'static>,
        shard_count: u32,
    ) -> BridgeResult<Self> {
        if shard_count == 0 || shard_count > MAX_SHARD_COUNT {
            return Err((
                MandrillStatus::InvalidConfig,
                "cluster shard_count must be in 1..=1024",
            ));
        }
        let shards = NonZeroU32::new(shard_count)
            .ok_or((MandrillStatus::InvalidConfig, "invalid shard_count"))?;
        let cap = build_cluster_capacity()?;
        let max_pending = NonZeroUsize::new(CLUSTER_MAX_PENDING)
            .ok_or((MandrillStatus::InternalDefect, "invalid max_pending"))?;
        let map_mem = |e| (map_memory_status(e), "cluster regional storage calculation failed");
        let store_bytes = cap.storage_bytes().map_err(map_mem)?;
        let runner_bytes =
            PreparedClusterRunnerMemory::storage_bytes(max_pending).map_err(map_mem)?;
        let payload = store_bytes.checked_add(runner_bytes).map_err(map_mem)?;
        let snapshot_records = cap
            .snapshots
            .get()
            .saturating_mul(cap.records_per_page.get());
        let allocs = cap
            .payloads
            .get()
            .saturating_add(cap.records.get().saturating_mul(2))
            .saturating_add(snapshot_records.saturating_mul(2))
            .saturating_add(cap.snapshots.get().saturating_mul(2))
            .saturating_add(max_pending.get())
            .saturating_add(96);
        let demand = exact_payload_demand(payload, allocs, BASE_ALIGNMENT).map_err(map_mem)?;
        let prepared = prepare_engine_region(
            alloc,
            CLUSTER_REGION,
            demand,
            "cluster region preparation refused",
        )?;
        let reserved_bytes = u64::try_from(prepared.report().reserved.get()).unwrap_or(u64::MAX);
        let store = cluster! {
            memory: &prepared,
            region: CLUSTER_REGION,
            store_capacity: cap,
        }
        .map_err(|e| (map_memory_status(e), "MemoryClusterMessageStore prepare refused"))?;
        let runner_memory = PreparedClusterRunnerMemory::prepare(
            &prepared,
            CLUSTER_REGION,
            max_pending,
            NonZeroUsize::MIN.saturating_add(3),
        )
        .map_err(|e| (map_memory_status(e), "PreparedClusterRunnerMemory prepare refused"))?;
        let catalog = build_cluster_catalog()?;
        let make_ns = |name: &'static str| {
            KeyNamespace::<ClusterDomain>::new(name)
                .map_err(|_| (MandrillStatus::InternalDefect, "invalid cluster namespace"))
        };
        Ok(Self {
            shard_count: shards,
            store,
            runner_memory: Arc::new(runner_memory),
            _catalog: catalog,
            entity_ns: make_ns("entities")?,
            shard_ns: make_ns("shards")?,
            owner_ns: make_ns("owners")?,
            req_ns: make_ns("requests")?,
            obs_ns: make_ns("observers")?,
            next_req_id: AtomicU64::new(1),
            reserved_bytes,
            _memory: prepared.seal(),
        })
    }

    #[must_use]
    pub(crate) const fn reserved_bytes(&self) -> u64 {
        self.reserved_bytes
    }

    fn build_address(&self, entity_type: &str, entity_id: &str) -> BridgeResult<ClusterAddress> {
        if entity_type.trim().is_empty() || entity_id.trim().is_empty() {
            return Err((
                MandrillStatus::InvalidArg,
                "entity_type and entity_id must be non-empty",
            ));
        }
        let ty = ClusterEntityType::new(entity_type)
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid entity_type"))?;
        let ent_key = StableKey::new(&self.entity_ns, [KeySegment::Text(Arc::from(entity_id))])
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid entity_id key"))?;
        let shard_idx = compute_shard_index(entity_type, entity_id, self.shard_count);
        let shard_key = StableKey::new(&self.shard_ns, [KeySegment::Unsigned(shard_idx)])
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid shard key"))?;
        Ok(ClusterAddress {
            entity_type: ty,
            entity: ClusterEntityId::from_stable(ent_key),
            shard: ClusterShardId::from_stable(shard_key),
        })
    }

    fn run_store_effect<A: Send + 'static>(
        rt: &MandrillRuntimeInner,
        store_eff: Effect<A, ClusterStoreError>,
        label: &'static str,
    ) -> BridgeResult<A> {
        let eff = effect_provide_some! {
            program: store_eff,
            project: |_: &MandrillRuntimeEnv| (),
        };
        let exit = rt
            .env
            .block_on_framed(&eff)
            .map_err(|e| (map_memory_status(e), label))?;
        match exit {
            Exit::Success(v) => Ok(v),
            Exit::Fail(e) => Err((map_cluster_store_error(e), label)),
            Exit::Interrupted => Err((MandrillStatus::Cancelled, label)),
            Exit::Die(d) => Err((map_defect_status(&d), label)),
            Exit::FinalizationFailed(_) => Err((MandrillStatus::InternalDefect, label)),
        }
    }

    /// Acquire or renew a fenced activation lease for `(entity_type, entity_id)` owned by `owner`.
    pub(crate) fn lease_acquire(
        &self,
        rt: &MandrillRuntimeInner,
        entity_type: &str,
        entity_id: &str,
        owner: &str,
        ttl_ms: u64,
    ) -> BridgeResult<u64> {
        if owner.trim().is_empty() || ttl_ms == 0 {
            return Err((
                MandrillStatus::InvalidArg,
                "cluster owner must be non-empty and ttl_ms > 0",
            ));
        }
        let address = self.build_address(entity_type, entity_id)?;
        let owner_key = StableKey::new(&self.owner_ns, [KeySegment::Text(Arc::from(owner))])
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid owner key"))?;
        let activation = ActivationId::from_stable(owner_key);
        let now = rt.env.wall_clock.now_utc_millis();
        let lease_until = now
            .checked_add(Duration::from_millis(ttl_ms))
            .map_err(|_| (MandrillStatus::InvalidArg, "cluster lease ttl overflow"))?;
        let outcome = Self::run_store_effect(
            rt,
            self.store.activate(address, activation, now, lease_until),
            "cluster lease_acquire failed",
        )?;
        match outcome {
            ActivationOutcome::Activated { lease, .. } => {
                Ok(lease.owner.generation.value().get())
            }
            ActivationOutcome::AlreadyActive(lease) => {
                let renewed = Self::run_store_effect(
                    rt,
                    self.store.renew(lease.owner, now, lease_until),
                    "cluster lease_renew failed",
                )?;
                Ok(renewed.owner.generation.value().get())
            }
            ActivationOutcome::Busy(_) => {
                rt.env.otel_emit_borrowed(
                    LogLevel::Warn,
                    "effect::cluster",
                    "cluster.lease.fenced",
                    &[
                        ("entity_type", SinkFieldValue::Str(entity_type)),
                        ("generation", SinkFieldValue::I64(0_i64)),
                        ("reason", SinkFieldValue::Str("busy")),
                    ],
                );
                Err((
                    MandrillStatus::Conflict,
                    "cluster entity currently leased by another active owner",
                ))
            }
        }
    }

    /// Check whether `generation` holds an active unexpired activation lease at `now_ms` (0 => wall clock).
    pub(crate) fn lease_check(
        &self,
        rt: &MandrillRuntimeInner,
        entity_type: &str,
        entity_id: &str,
        generation: u64,
        now_ms: i64,
    ) -> BridgeResult<bool> {
        let req_gen = NonZeroU64::new(generation)
            .map(OwnershipGeneration::new)
            .ok_or((MandrillStatus::InvalidArg, "cluster generation must be > 0"))?;
        let address = self.build_address(entity_type, entity_id)?;
        let now = if now_ms == 0 {
            rt.env.wall_clock.now_utc_millis()
        } else {
            UtcMillis::new(now_ms)
        };
        let status = Self::run_store_effect(
            rt,
            self.store.inspect_activation(address),
            "cluster lease_check failed",
        )?;
        let valid = status.is_some_and(|st| {
            st.phase == ActivationPhase::Active
                && st.lease.owner.generation == req_gen
                && now < st.lease.lease_until
        });
        Ok(valid)
    }

    fn verify_fenced_owner(
        &self,
        rt: &MandrillRuntimeInner,
        address: &ClusterAddress,
        req_gen: OwnershipGeneration,
        now: UtcMillis,
    ) -> BridgeResult<ClusterOwner> {
        let status = Self::run_store_effect(
            rt,
            self.store.inspect_activation(address.clone()),
            "cluster dispatch activation inspect failed",
        )?
        .ok_or((MandrillStatus::NotFound, "cluster entity has no activation lease"))?;
        if status.phase != ActivationPhase::Active
            || status.lease.owner.generation != req_gen
            || now >= status.lease.lease_until
        {
            let gen_val = req_gen.value().get();
            let reason = if now >= status.lease.lease_until {
                "lease_expired"
            } else {
                "stale_generation"
            };
            rt.env.otel_emit_borrowed(
                LogLevel::Warn,
                "effect::cluster",
                "cluster.lease.fenced",
                &[
                    ("entity_type", SinkFieldValue::Str(address.entity_type.as_str())),
                    ("generation", SinkFieldValue::I64(u64_to_i64_sat(gen_val))),
                    ("reason", SinkFieldValue::Str(reason)),
                ],
            );
            return Err((
                MandrillStatus::Conflict,
                "cluster dispatch fenced: stale generation or expired lease",
            ));
        }
        Ok(ClusterOwner {
            address: address.clone(),
            activation: status.lease.owner.activation,
            generation: req_gen,
        })
    }

    fn accept_dispatch_payload(
        &self,
        address: &ClusterAddress,
        seq: u64,
        now: UtcMillis,
        payload: &[u8],
    ) -> BridgeResult<ClusterRequestId> {
        let req_key = StableKey::new(&self.req_ns, [KeySegment::Unsigned(seq)])
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid cluster request key"))?;
        let req_id = ClusterRequestId::from_stable(req_key);
        let mut reserved = self
            .store
            .reserve_prepared_payload()
            .map_err(|e| (map_memory_status(e), "cluster payload reservation refused"))?;
        reserved
            .extend_from_slice(payload)
            .map_err(|e| (map_memory_status(e), "cluster payload exceeds buffer capacity"))?;
        let accepted = self
            .store
            .accept_prepared_now(
                PreparedAcceptedRequest {
                    address: address.clone(),
                    id: req_id.clone(),
                    idempotency_key: None,
                    accepted_at: now,
                    policy: AcceptancePolicy {
                        dedup_retention: Duration::ZERO,
                        reply_retention: Duration::from_secs(60),
                        payload_conflict: PayloadConflictPolicy::Reject,
                        maximum_attempts: NonZeroU32::MIN.saturating_add(1),
                    },
                },
                reserved,
            )
            .map_err(|e| (map_prepared_cluster_error(e), "cluster accept failed"))?;
        if !matches!(accepted, MessageAcceptance::Accepted { .. }) {
            return Err((MandrillStatus::Conflict, "cluster request id conflict"));
        }
        Ok(req_id)
    }

    /// Accept, generation-fenced claim, execute via `ClusterRunner::run_next_prepared`, and return reply.
    pub(crate) fn dispatch(
        &self,
        rt: &MandrillRuntimeInner,
        entity_type: &str,
        entity_id: &str,
        generation: u64,
        payload: &[u8],
    ) -> BridgeResult<Vec<u8>> {
        let req_gen = NonZeroU64::new(generation)
            .map(OwnershipGeneration::new)
            .ok_or((MandrillStatus::InvalidArg, "cluster generation must be > 0"))?;
        let address = self.build_address(entity_type, entity_id)?;
        let now = rt.env.wall_clock.now_utc_millis();
        let owner = self.verify_fenced_owner(rt, &address, req_gen, now)?;
        let seq = self.next_req_id.fetch_add(1, Ordering::Relaxed);
        let req_id = self.accept_dispatch_payload(&address, seq, now, payload)?;
        let claim_until = now
            .checked_add(Duration::from_millis(DISPATCH_LEASE_MS))
            .map_err(|_| (MandrillStatus::InvalidArg, "cluster claim lease overflow"))?;
        let executor = FencedEchoExecutor {
            entity_type: entity_type.to_owned(),
            entity_id: entity_id.to_owned(),
            generation,
        };
        let store_ref = self
            .store
            .try_clone()
            .map_err(|e| (map_memory_status(e), "cluster store clone refused"))?;
        let run_req = PreparedClusterRunRequest {
            owner,
            now,
            lease_until: claim_until,
        };
        let outcome = self.execute_prepared_claim(rt, store_ref, executor, run_req, now)?;
        if outcome.is_none() {
            return Err((MandrillStatus::Conflict, "cluster claim returned no message"));
        }
        let obs_key = StableKey::new(&self.obs_ns, [KeySegment::Unsigned(seq)])
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid cluster observer key"))?;
        let observation = self
            .store
            .observe_prepared_now(address, req_id, ClusterObserverId::from_stable(obs_key), None)
            .map_err(|e| (map_prepared_cluster_error(e), "cluster observe reply failed"))?;
        let reply = observation
            .reply
            .ok_or((MandrillStatus::InternalDefect, "cluster reply missing after completion"))?;
        Ok(reply.payload.as_ref().to_vec())
    }

    fn execute_prepared_claim(
        &self,
        rt: &MandrillRuntimeInner,
        store: MemoryClusterMessageStore,
        executor: FencedEchoExecutor,
        request: PreparedClusterRunRequest,
        completed_at: UtcMillis,
    ) -> BridgeResult<Option<ClusterRunOutcome>> {
        let runner_mem = Arc::clone(&self.runner_memory);
        let run_eff: Effect<Option<ClusterRunOutcome>, MandrillStatus, MandrillRuntimeEnv> =
            effect_try_future! {
                once;
                body: move |_cancel| async move {
                    ClusterRunner::run_next_prepared(
                        &store,
                        &runner_mem,
                        &executor,
                        request,
                        move || Ok::<UtcMillis, Infallible>(completed_at),
                    )
                    .await
                },
                on_error: |err| map_runner_error(&err),
            };
        rt.run_sync_effect(&run_eff, "cluster dispatch runner failed")
    }
}
