//! Regional `crates/effect::transactional` STM engine (`TransactionDomain`,
//! `PreparedTxValuePool`, `PreparedTxRef`, `PreparedTxQueue`) executed strictly
//! through `transaction!` and framed `MandrillRuntimeEnv::block_on_framed`.

use crate::abi::MandrillStatus;
use crate::engines_a::{exact_payload_demand, prepare_engine_region};
use crate::engines_a_abi::MandrillStmConfig;
use crate::ffi::{BridgeResult, map_defect_status, map_memory_status};
use crate::memory::BASE_ALIGNMENT;
use crate::runtime::{MandrillRuntimeEnv, MandrillRuntimeInner, usize_to_i64_sat};
use effect::memory::{FixedIndex, FixedVector, Memory, MetadataLock, RegionId};
use effect::transactional::{
    HasTransactionDomain, PreparedTransactionCapacity, PreparedTxQueue, PreparedTxQueueCapacity,
    PreparedTxQueueStorage, PreparedTxRef, PreparedTxValue, PreparedTxValuePool, Transaction,
    TransactionDomain, TransactionDomainError, TransactionError, TransactionPolicy, TxValue,
};
use effect::{Exit, LogLevel, effect_provide_some, transaction};
use effect_tracing::SinkFieldValue;
use effect_server::partition_demand::fixed_index_demand;
use std::num::NonZeroUsize;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};

const STM_REGION: RegionId = RegionId::named("mandrill.engines_a.stm");
const MAX_STM_BOUND: u32 = 16_384;

/// Immutable versioned byte payload stored inside regional `PreparedTxRef` frames.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct VersionedBytes {
    pub(crate) ver: u64,
    pub(crate) data: Vec<u8>,
}

impl TxValue for VersionedBytes {}

type StmReadTxList =
    Option<FixedVector<'static, (Transaction<PreparedTxValue<VersionedBytes>, MandrillStatus>, u64)>>;

struct StmEnv(Arc<TransactionDomain>);

impl HasTransactionDomain for StmEnv {
    fn transaction_domain(&self) -> Arc<TransactionDomain> {
        Arc::clone(&self.0)
    }
}

/// Validated non-zero STM bounds derived from [`MandrillStmConfig`].
struct ValidStmConfig {
    domain_cap: PreparedTransactionCapacity,
    value_slots: NonZeroUsize,
    queue_cap: PreparedTxQueueCapacity,
    policy: TransactionPolicy,
}

fn resolve_bound(raw: u32, default_val: u32, label: &'static str) -> BridgeResult<NonZeroUsize> {
    let effective = if raw == 0 { default_val } else { raw };
    if effective > MAX_STM_BOUND {
        return Err((MandrillStatus::InvalidConfig, label));
    }
    usize::try_from(effective)
        .ok()
        .and_then(NonZeroUsize::new)
        .ok_or((MandrillStatus::InvalidConfig, label))
}

impl ValidStmConfig {
    fn from_abi(raw: MandrillStmConfig) -> BridgeResult<Self> {
        let defs = MandrillStmConfig::defaults();
        let user_cells = resolve_bound(raw.max_cells, defs.max_cells, "invalid stm max_cells")?;
        let total_cells = user_cells
            .checked_add(1)
            .ok_or((MandrillStatus::InvalidConfig, "stm max_cells overflow"))?;
        let reads = resolve_bound(raw.max_reads, defs.max_reads, "invalid stm max_reads")?;
        let writes = resolve_bound(raw.max_writes, defs.max_writes, "invalid stm max_writes")?;
        let journals = resolve_bound(
            raw.max_journals,
            defs.max_journals,
            "invalid stm max_journals",
        )?;
        let retry_waiters = resolve_bound(
            raw.max_retry_waiters,
            defs.max_retry_waiters,
            "invalid stm max_retry_waiters",
        )?;
        let value_slots = resolve_bound(
            raw.value_slots,
            defs.value_slots,
            "invalid stm value_slots",
        )?;
        let queue_items = resolve_bound(
            raw.queue_items,
            defs.queue_items,
            "invalid stm queue_items",
        )?;
        let queue_snapshots = resolve_bound(
            raw.queue_snapshots,
            defs.queue_snapshots,
            "invalid stm queue_snapshots",
        )?;
        let queue_items_per_snapshot = resolve_bound(
            raw.queue_items_per_snapshot,
            defs.queue_items_per_snapshot,
            "invalid stm queue_items_per_snapshot",
        )?;
        let max_conflicts = resolve_bound(
            raw.max_conflicts,
            defs.max_conflicts,
            "invalid stm max_conflicts",
        )?;
        Ok(Self {
            domain_cap: PreparedTransactionCapacity {
                cells: total_cells,
                reads,
                writes,
                journals,
                retry_waiters,
            },
            value_slots,
            queue_cap: PreparedTxQueueCapacity {
                items: queue_items,
                snapshots: queue_snapshots,
                items_per_snapshot: queue_items_per_snapshot,
            },
            policy: TransactionPolicy { max_conflicts },
        })
    }
}

const fn map_domain_error(err: TransactionDomainError) -> MandrillStatus {
    match err {
        TransactionDomainError::Capacity | TransactionDomainError::IdentityExhausted => {
            MandrillStatus::NoSlot
        }
        TransactionDomainError::Memory(m) => map_memory_status(m),
    }
}

const fn map_tx_error(err: &TransactionError<MandrillStatus>) -> MandrillStatus {
    match err {
        TransactionError::Domain(st) => *st,
        TransactionError::ConflictLimit => MandrillStatus::Conflict,
        TransactionError::Cancelled => MandrillStatus::Cancelled,
        TransactionError::Memory(m) => map_memory_status(*m),
        TransactionError::MissingCell => MandrillStatus::NotFound,
        TransactionError::MixedDomain
        | TransactionError::WrongValueType
        | TransactionError::VersionExhausted
        | TransactionError::RetryWithoutReads => MandrillStatus::InternalDefect,
    }
}

/// Owned regional STM domain, ref registry, and `PreparedTxQueue<Vec<u8>>`.
///
/// Field declaration order guarantees every regional handle drops BEFORE `_memory`.
pub struct StmHandle {
    refs: MetadataLock<FixedIndex<'static, u64, PreparedTxRef<VersionedBytes>>>,
    queue: PreparedTxQueue<Vec<u8>>,
    value_pool: PreparedTxValuePool<VersionedBytes>,
    domain: Arc<TransactionDomain>,
    next_ref_id: AtomicU64,
    policy: TransactionPolicy,
    reserved_bytes: u64,
    _memory: Memory<'static>,
}

impl StmHandle {
    /// Prepare a self-contained regional STM domain and FIFO queue.
    pub(crate) fn create(
        alloc: effect::memory::RegionAllocator<'static>,
        raw: MandrillStmConfig,
    ) -> BridgeResult<Self> {
        let cfg = ValidStmConfig::from_abi(raw)?;
        let map_mem = |e| (map_memory_status(e), "STM regional storage calculation failed");
        let domain_bytes = TransactionDomain::storage_bytes(cfg.domain_cap).map_err(map_mem)?;
        let pool_bytes =
            PreparedTxValuePool::<VersionedBytes>::storage_bytes(cfg.value_slots).map_err(map_mem)?;
        let queue_bytes =
            PreparedTxQueueStorage::<Vec<u8>>::storage_bytes(cfg.queue_cap).map_err(map_mem)?;
        let payload = domain_bytes
            .checked_add(pool_bytes)
            .and_then(|b| b.checked_add(queue_bytes))
            .map_err(map_mem)?;
        let allocs = cfg
            .domain_cap
            .journals
            .get()
            .saturating_mul(3)
            .saturating_add(cfg.domain_cap.retry_waiters.get().saturating_mul(2))
            .saturating_add(cfg.value_slots.get())
            .saturating_add(cfg.queue_cap.items.get())
            .saturating_add(cfg.queue_cap.snapshots.get().saturating_mul(2))
            .saturating_add(64);
        let refs_demand =
            fixed_index_demand::<u64, PreparedTxRef<VersionedBytes>>(cfg.value_slots.get())
                .map_err(map_mem)?;
        let demand = exact_payload_demand(payload, allocs, BASE_ALIGNMENT)
            .and_then(|d| d.checked_add(refs_demand))
            .map_err(map_mem)?;
        let prepared =
            prepare_engine_region(alloc, STM_REGION, demand, "STM region preparation refused")?;
        let reserved_bytes = u64::try_from(prepared.report().reserved.get()).unwrap_or(u64::MAX);
        let refs = FixedIndex::prepare(
            prepared
                .allocator(STM_REGION)
                .map_err(|e| (map_memory_status(e), "STM refs allocator refused"))?,
            cfg.value_slots.get(),
        )
        .map_err(|e| (map_memory_status(e), "STM refs FixedIndex prepare refused"))?;
        let domain = transaction! {
            prepare_domain;
            memory: &prepared,
            region: STM_REGION,
            capacity: cfg.domain_cap,
        }
        .map_err(|e| (map_memory_status(e), "STM TransactionDomain prepare refused"))?;
        let value_pool =
            PreparedTxValuePool::<VersionedBytes>::prepare(&prepared, STM_REGION, cfg.value_slots)
                .map_err(|e| (map_memory_status(e), "STM PreparedTxValuePool prepare refused"))?;
        let queue_storage =
            PreparedTxQueueStorage::<Vec<u8>>::prepare(&prepared, STM_REGION, cfg.queue_cap)
                .map_err(|e| (map_memory_status(e), "STM PreparedTxQueue storage refused"))?;
        let queue = PreparedTxQueue::new(&domain, queue_storage)
            .map_err(|e| (map_domain_error(e), "STM PreparedTxQueue creation refused"))?;
        let memory = prepared.seal();
        Ok(Self {
            refs: MetadataLock::new(refs),
            queue,
            value_pool,
            domain: Arc::new(domain),
            next_ref_id: AtomicU64::new(1),
            policy: cfg.policy,
            reserved_bytes,
            _memory: memory,
        })
    }

    /// Clear all retained ref entries before releasing regional memory.
    pub(crate) fn close(&self) {
        self.refs.with(FixedIndex::clear);
    }

    #[must_use]
    pub(crate) const fn reserved_bytes(&self) -> u64 {
        self.reserved_bytes
    }

    fn run_tx<A: Send + 'static>(
        &self,
        rt: &MandrillRuntimeInner,
        tx: &Transaction<A, MandrillStatus>,
        label: &'static str,
    ) -> BridgeResult<A> {
        let stm_env = Arc::new(StmEnv(Arc::clone(&self.domain)));
        let atomic = transaction! {
            atomically;
            program: tx,
            policy: self.policy,
        };
        let eff = effect_provide_some! {
            shared;
            program: atomic,
            project: move |_: &MandrillRuntimeEnv| Arc::clone(&stm_env),
        };
        let exit = rt
            .env
            .block_on_framed(&eff)
            .map_err(|e| (map_memory_status(e), label))?;
        match exit {
            Exit::Success(val) => Ok(val),
            Exit::Fail(err) => {
                if matches!(err, TransactionError::ConflictLimit) {
                    let max_conflicts = self.policy.max_conflicts.get();
                    rt.env.otel_emit_borrowed(
                        LogLevel::Warn,
                        "effect::stm",
                        "stm.retry.exhausted",
                        &[
                            (
                                "max_conflicts",
                                SinkFieldValue::I64(usize_to_i64_sat(max_conflicts)),
                            ),
                            ("op", SinkFieldValue::Str(label)),
                        ],
                    );
                }
                Err((map_tx_error(&err), label))
            }
            Exit::Interrupted => Err((MandrillStatus::Cancelled, label)),
            Exit::Die(d) => Err((map_defect_status(&d), label)),
            Exit::FinalizationFailed(_) => Err((MandrillStatus::InternalDefect, label)),
        }
    }

    /// Create a new versioned regional `PreparedTxRef` initialized to version 1.
    pub(crate) fn ref_create(&self, initial: &[u8]) -> BridgeResult<u64> {
        let pool = self
            .value_pool
            .try_clone()
            .map_err(|e| (map_memory_status(e), "STM value pool clone refused"))?;
        let cell = self
            .domain
            .reference_prepared(
                VersionedBytes {
                    ver: 1,
                    data: initial.to_vec(),
                },
                pool,
            )
            .map_err(|e| (map_domain_error(e), "STM ref creation refused"))?;
        let id = self.next_ref_id.fetch_add(1, Ordering::Relaxed);
        let inserted = self.refs.with(|map| map.insert(id, cell));
        match inserted {
            Ok(_) => Ok(id),
            Err((_, dropped)) => {
                drop(dropped);
                Err((MandrillStatus::NoSlot, "STM ref table capacity exhausted"))
            }
        }
    }

    /// Atomically read `(version, bytes)` from a registered `PreparedTxRef`.
    pub(crate) fn ref_get(
        &self,
        rt: &MandrillRuntimeInner,
        ref_id: u64,
    ) -> BridgeResult<(u64, Vec<u8>)> {
        let cell = self.clone_ref(ref_id)?;
        let read = cell.read::<MandrillStatus>();
        let tx: Transaction<(u64, Vec<u8>), MandrillStatus> = transaction! {
            let current = read.clone()?;
            (current.ver, current.data.clone())
        };
        self.run_tx(rt, &tx, "STM ref_get failed")
    }

    fn prepare_read_txs(
        &self,
        rt: &MandrillRuntimeInner,
        reads: &[(u64, u64)],
    ) -> BridgeResult<StmReadTxList> {
        if reads.is_empty() {
            return Ok(None);
        }
        let alloc = crate::memory::clone_region_alloc(
            &rt.engines_a.alloc,
            "STM tx_commit read allocator clone refused",
        )?;
        let mut read_txs = FixedVector::prepare(alloc, reads.len())
            .map_err(|e| (map_memory_status(e), "STM tx_commit read vector refused"))?;
        for &(ref_id, expected_ver) in reads {
            let cell = self.clone_ref(ref_id)?;
            read_txs
                .push((cell.read::<MandrillStatus>(), expected_ver))
                .map_err(|_| (MandrillStatus::NoSlot, "STM tx_commit read vector full"))?;
        }
        Ok(Some(read_txs))
    }

    fn prepare_write_txs(
        &self,
        rt: &MandrillRuntimeInner,
        writes: &[(u64, Vec<u8>)],
    ) -> BridgeResult<Option<FixedVector<'static, Transaction<(), MandrillStatus>>>> {
        if writes.is_empty() {
            return Ok(None);
        }
        let alloc = crate::memory::clone_region_alloc(
            &rt.engines_a.alloc,
            "STM tx_commit write allocator clone refused",
        )?;
        let mut write_txs = FixedVector::prepare(alloc, writes.len())
            .map_err(|e| (map_memory_status(e), "STM tx_commit write vector refused"))?;
        for (ref_id, payload) in writes {
            let cell = self.clone_ref(*ref_id)?;
            let next_data = payload.clone();
            let update_tx = cell
                .update(move |cur| {
                    let next_ver = cur
                        .ver
                        .checked_add(1)
                        .ok_or(MandrillStatus::InvalidConfig)?;
                    Ok((
                        VersionedBytes {
                            ver: next_ver,
                            data: next_data.clone(),
                        },
                        (),
                    ))
                })
                .map_err(|e| (map_memory_status(e), "STM tx write prepare refused"))?;
            write_txs
                .push(update_tx)
                .map_err(|_| (MandrillStatus::NoSlot, "STM tx_commit write vector full"))?;
        }
        Ok(Some(write_txs))
    }

    /// Atomically validate every `(ref_id, expected_ver)` read and commit all staged writes.
    pub(crate) fn tx_commit(
        &self,
        rt: &MandrillRuntimeInner,
        reads: &[(u64, u64)],
        writes: &[(u64, Vec<u8>)],
    ) -> BridgeResult<bool> {
        let read_txs = self.prepare_read_txs(rt, reads)?;
        let write_txs = self.prepare_write_txs(rt, writes)?;
        let tx: Transaction<bool, MandrillStatus> = transaction! {
            for (read_tx, expected_ver) in read_txs.as_ref().map_or(&[][..], FixedVector::as_slice) {
                let current = read_tx.clone()?;
                if current.ver != *expected_ver {
                    return false;
                }
            }
            for write_tx in write_txs.as_ref().map_or(&[][..], FixedVector::as_slice) {
                write_tx.clone()?;
            }
            true
        };
        self.run_tx(rt, &tx, "STM tx_commit failed")
    }

    /// Atomically enqueue an item onto the regional `PreparedTxQueue<Vec<u8>>`.
    pub(crate) fn queue_offer(&self, rt: &MandrillRuntimeInner, item: &[u8]) -> BridgeResult<()> {
        let prepared = self
            .queue
            .prepare_item(item.to_vec())
            .map_err(|(e, _)| (map_memory_status(e), "STM queue item reservation refused"))?;
        let tx = self
            .queue
            .offer::<MandrillStatus>(prepared)
            .map_err(|e| (map_memory_status(e), "STM queue offer prepare refused"))?;
        self.run_tx(rt, &tx, "STM queue_offer failed")
    }

    /// Atomically dequeue the front item from `PreparedTxQueue<Vec<u8>>` without blocking on empty.
    pub(crate) fn queue_take(&self, rt: &MandrillRuntimeInner) -> BridgeResult<Vec<u8>> {
        let len_tx = self.queue.len::<MandrillStatus>();
        let take_tx = self
            .queue
            .take::<MandrillStatus>()
            .map_err(|e| (map_memory_status(e), "STM queue take prepare refused"))?;
        let tx: Transaction<Option<Vec<u8>>, MandrillStatus> = transaction! {
            let count = len_tx.clone()?;
            if count == 0 {
                None
            } else {
                let item = take_tx.clone()?;
                Some(item.to_vec())
            }
        };
        let maybe_item = self.run_tx(rt, &tx, "STM queue_take failed")?;
        maybe_item.ok_or((MandrillStatus::NotFound, "STM queue is empty"))
    }

    fn clone_ref(&self, ref_id: u64) -> BridgeResult<PreparedTxRef<VersionedBytes>> {
        let found = self
            .refs
            .with(|map| map.get(&ref_id).map(PreparedTxRef::try_clone));
        match found {
            Some(Ok(cell)) => Ok(cell),
            Some(Err(mem)) => Err((map_memory_status(mem), "STM ref clone refused")),
            None => Err((MandrillStatus::NotFound, "STM ref_id not found")),
        }
    }
}
