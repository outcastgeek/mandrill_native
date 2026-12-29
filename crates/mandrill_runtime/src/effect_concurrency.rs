//! Regional `crates/effect` `Prepared*` concurrency, pub/sub, watch, semaphore, gate,
//! deferred, latch, atomic/synchronized/subscription ref, scoped `Pool`, and
//! `PreparedStream` (`PreparedChunkPool` + `PreparedFoldPool`) bridge.
//!
//! Every primitive is funded strictly inside a regional `PreparedMemory` sized via
//! `crates/effect`'s exact `::storage_bytes` / `::demand` calculators and
//! `effect_server::partition_demand` — zero magic cushions and zero leaks on `shutdown()`.

use crate::abi::MandrillStatus;
use crate::ffi::{BridgeResult, RegionalHandleTable, map_defect_status, map_memory_status};
use crate::memory::{
    BASE_ALIGNMENT, exact_payload_demand, prepare_subregion_with_alloc, run_frames_work_layout,
};
use crate::runtime::{
    MandrillRuntimeEnv, MandrillRuntimeInner, race_futures, status_name, u64_to_i64_sat,
};
use crate::tokio_ops::{await_with_prepared_timeout, map_clock_err};
use effect::memory::{
    Bytes, Memory, MemoryError, MemoryPolicy, PreparedMemory, RegionAllocator, RegionId, RunFrames,
};
use effect::{
    CallbackContention, CallbackDrop, CallbackOverflow, CallbackPubSubOptions, CallbackPublish,
    Cancellation, Deferred, DynamicRunContract, Effect, EffectConstruction, Exit, LibraryDefect,
    LogLevel, PanicMessageOverflow, Pool, PoolEndStatus, PoolLease, PreparedAtomicRef,
    PreparedCallbackPubSub, PreparedCancellation, PreparedChunkPool, PreparedCleanupConfig,
    PreparedCleanupPool, PreparedDeferred, PreparedDeferredError, PreparedFoldPool, PreparedGate,
    PreparedLatch, PreparedPanicConfig, PreparedPanicPool, PreparedPartitionedSemaphore,
    PreparedPayloadView, PreparedPoolStorage, PreparedPubSub, PreparedPubSubCapacity,
    PreparedPubSubError, PreparedQueue, PreparedQueueCapacity, PreparedScopeLimits,
    PreparedScopeOwner, PreparedSemaphore, PreparedSemaphoreError, PreparedSemaphorePermit,
    PreparedSubscription, PreparedSubscriptionEvent, PreparedSubscriptionRef,
    PreparedSynchronizedRef, PreparedWatchClosed, PreparedWatchPool, PreparedWatchReceiver,
    PreparedWatchSender, PubSubError, PubSubOptions, PubSubOverflow, PubSubShutdown, QueueCapacity,
    QueueError, QueueShutdown, ReplayPolicy, Scope, SemaphoreError, effect, effect_drop_guard,
    effect_fail, effect_future, effect_prepare, effect_scope, effect_sync, effect_try_future, pool,
    sink, stream,
};
use effect_tracing::SinkFieldValue;
use effect_server::partition_demand::{
    PartitionDemand, frame_pool_demand, layout_envelope, prepared_cleanup_pool_demand,
    prepared_panic_pool_demand, prepared_queue_demand, run_frames_demand,
};
use std::alloc::Layout;
use std::future::Future;
use std::mem::align_of;
use std::num::NonZeroUsize;
use std::pin::pin;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::task::{Context, Poll, Waker};
use std::time::Duration;

const CONC_REGION: RegionId = RegionId::named("mandrill.effect.conc");
const PANIC_MSG_BYTES: usize = 128;
const CLEANUP_ENTRIES: usize = 4;
const GRAPH_RECORD_ALLOCS: usize = 24;
const CANCEL_DOMAIN_ALLOCS: usize = 8;

/// Configuration for `EffectConcurrencyState::pubsub_create`.
#[derive(Clone, Copy, Debug)]
pub struct PubSubCreateSpec {
    pub capacity: usize,
    pub overflow_raw: u32,
    pub replay_len: usize,
    pub retain_current: bool,
    pub publishers: usize,
    pub subscribers: usize,
}

/// Configuration for `EffectConcurrencyState::callback_pubsub_create`.
#[derive(Clone, Copy, Debug)]
pub struct CallbackPubSubCreateSpec {
    pub capacity: usize,
    pub overflow_raw: u32,
    pub replay_len: usize,
    pub contention_raw: u32,
    pub subscribers: usize,
}

/// Outcome of `EffectConcurrencyState::pubsub_sub_take`.
pub enum PubSubTakeOutcome {
    Item(Vec<u8>),
    Lagged(usize),
    End,
}

/// Outcome of `EffectConcurrencyState::deferred_try_take`.
pub enum DeferredTakeOutcome {
    Pending,
    Ready { status_code: i32, bytes: Vec<u8> },
}

// ===========================================================================
// Exact Regional Funding & Mapping Helpers
// ===========================================================================

fn prepare_exact_region(
    alloc: &RegionAllocator<'static>,
    demand: PartitionDemand,
) -> BridgeResult<PreparedMemory<'static>> {
    let cloned = crate::memory::clone_region_alloc(alloc, "regional concurrency allocator clone refused")?;
    prepare_subregion_with_alloc(
        cloned,
        CONC_REGION,
        demand,
        MemoryPolicy::PreparedReuse,
        "regional concurrency memory plan refused",
    )
}

fn panic_config(slots: usize) -> PreparedPanicConfig {
    PreparedPanicConfig {
        slots: slots.max(1),
        bytes_per_message: Bytes::new(PANIC_MSG_BYTES),
        overflow: PanicMessageOverflow::Utf8Prefix,
    }
}

fn prepare_cleanup<E: Send + 'static>(
    memory: &PreparedMemory<'static>,
    count: usize,
) -> Result<PreparedCleanupConfig<E>, MemoryError> {
    let pool = PreparedCleanupPool::<E>::prepare(memory, CONC_REGION, count, CLEANUP_ENTRIES)?;
    let frames = memory.frames(
        CONC_REGION,
        count,
        PreparedCleanupPool::<E>::frame_layout(),
    )?;
    Ok(PreparedCleanupConfig::new(pool, frames))
}

fn poll_while_woken<F: Future>(mut fut: std::pin::Pin<&mut F>) -> Poll<F::Output> {
    let mut cx = Context::from_waker(Waker::noop());
    fut.as_mut().poll(&mut cx)
}

fn run_framed_with_optional_timeout<F, T>(
    env: &Arc<MandrillRuntimeEnv>,
    timeout_ms: u64,
    fut: F,
) -> Result<T, MandrillStatus>
where
    F: Future<Output = T> + Send + 'static,
    T: Send + 'static,
{
    if timeout_ms == 0 {
        let mut fut = pin!(fut);
        return match poll_while_woken(fut.as_mut()) {
            Poll::Ready(out) => Ok(out),
            Poll::Pending => Err(MandrillStatus::Timeout),
        };
    }
    let sleep = env
        .prepared_clock
        .reserve_sleep(Duration::from_millis(timeout_ms))
        .map_err(|e| map_clock_err(&e))?;
    let eff: Effect<T, MandrillStatus, MandrillRuntimeEnv> = effect_try_future! {
        once;
        body: move |cancel| async move {
            await_with_prepared_timeout(fut, sleep, cancel).await
        },
        on_error: core::convert::identity,
    };
    let exit = env.block_on_framed(&eff).map_err(map_memory_status)?;
    match exit {
        Exit::Success(val) => Ok(val),
        Exit::Fail(st) => Err(st),
        Exit::Interrupted => Err(MandrillStatus::Cancelled),
        Exit::Die(d) => Err(map_defect_status(&d)),
        Exit::FinalizationFailed(_) => Err(MandrillStatus::InternalDefect),
    }
}

const fn status_from_i32(code: i32) -> MandrillStatus {
    match code {
        0 => MandrillStatus::Ok,
        1 => MandrillStatus::InvalidArg,
        2 => MandrillStatus::InvalidConfig,
        3 => MandrillStatus::MemoryUnderbudget,
        4 => MandrillStatus::NoSlot,
        5 => MandrillStatus::Closed,
        6 => MandrillStatus::Timeout,
        7 => MandrillStatus::Cancelled,
        8 => MandrillStatus::NotFound,
        9 => MandrillStatus::Conflict,
        10 => MandrillStatus::Unauthorized,
        11 => MandrillStatus::Forbidden,
        12 => MandrillStatus::CommitOutcomeUnknown,
        13 => MandrillStatus::IoError,
        14 => MandrillStatus::ProtocolError,
        16 => MandrillStatus::AbiMismatch,
        17 => MandrillStatus::SubsystemDisabled,
        _ => MandrillStatus::InternalDefect,
    }
}

const fn map_sem_error(err: SemaphoreError) -> MandrillStatus {
    match err {
        SemaphoreError::Closed => MandrillStatus::Closed,
        SemaphoreError::InvalidInitialPermits | SemaphoreError::RequestExceedsCapacity => {
            MandrillStatus::InvalidArg
        }
        SemaphoreError::CapacityExceeded | SemaphoreError::WaiterIdExhausted => {
            MandrillStatus::NoSlot
        }
        SemaphoreError::Memory(m) => map_memory_status(m),
        SemaphoreError::PermitAccountingViolation | SemaphoreError::PartitionKeyConsumed => {
            MandrillStatus::InternalDefect
        }
    }
}

const fn map_prep_sem_error(err: &PreparedSemaphoreError) -> MandrillStatus {
    match err {
        PreparedSemaphoreError::Memory(m) => map_memory_status(*m),
        PreparedSemaphoreError::Semaphore(s) => map_sem_error(*s),
    }
}

const fn map_pubsub_error(err: PubSubError) -> MandrillStatus {
    match err {
        PubSubError::Memory(m) => map_memory_status(m),
        PubSubError::Shutdown => MandrillStatus::Closed,
        PubSubError::Contended | PubSubError::Lagged { .. } => MandrillStatus::Conflict,
        PubSubError::InvalidReplay => MandrillStatus::InvalidConfig,
        PubSubError::SubscriptionIdExhausted | PubSubError::LagCountOverflow => {
            MandrillStatus::NoSlot
        }
        PubSubError::PublishValueConsumed => MandrillStatus::InternalDefect,
    }
}

const fn map_prep_pubsub_error(err: &PreparedPubSubError) -> MandrillStatus {
    match err {
        PreparedPubSubError::Memory(m) => map_memory_status(*m),
        PreparedPubSubError::Policy(p) => map_pubsub_error(*p),
    }
}

const fn parse_pubsub_overflow(raw: u32) -> BridgeResult<PubSubOverflow> {
    match raw {
        0 => Ok(PubSubOverflow::Backpressure),
        1 => Ok(PubSubOverflow::DropNewest),
        2 => Ok(PubSubOverflow::DropOldest),
        _ => Err((MandrillStatus::InvalidConfig, "invalid PubSubOverflow discriminant")),
    }
}

fn parse_replay(replay_len: usize) -> ReplayPolicy {
    NonZeroUsize::new(replay_len).map_or(ReplayPolicy::None, ReplayPolicy::Last)
}

const fn parse_pubsub_shutdown(mode_raw: u32) -> BridgeResult<PubSubShutdown> {
    match mode_raw {
        0 => Ok(PubSubShutdown::Drain),
        1 => Ok(PubSubShutdown::Discard),
        _ => Err((MandrillStatus::InvalidArg, "invalid PubSubShutdown mode")),
    }
}

const fn parse_queue_shutdown(mode_raw: u32) -> BridgeResult<QueueShutdown> {
    match mode_raw {
        0 => Ok(QueueShutdown::Drain),
        1 => Ok(QueueShutdown::Discard),
        _ => Err((MandrillStatus::InvalidArg, "invalid QueueShutdown mode")),
    }
}

fn pubsub_region_allocs(publishers: usize, subscribers: usize) -> Result<usize, MemoryError> {
    let pub_a = publishers
        .checked_mul(3)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let sub_a = subscribers
        .checked_mul(4)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    10_usize
        .checked_add(pub_a)
        .and_then(|n| n.checked_add(sub_a))
        .ok_or(MemoryError::ArithmeticOverflow)
}

fn cancel_demand(listeners: usize) -> Result<PartitionDemand, MemoryError> {
    let bytes = PreparedCancellation::storage_bytes(1, listeners.max(1))?;
    exact_payload_demand(bytes, CANCEL_DOMAIN_ALLOCS, align_of::<usize>())
}

// ===========================================================================
// Erased `PreparedGraph` Runners (Strictly DSL-Macro Driven)
// ===========================================================================

struct PubSubPublishEnv {
    hub: PreparedPubSub<Vec<u8>>,
    cleanup: PreparedCleanupConfig<MandrillStatus>,
    payload: Vec<u8>,
}

trait PubSubPublishRunner: Send + Sync {
    fn publish(
        &self,
        env: &Arc<MandrillRuntimeEnv>,
        hub: PreparedPubSub<Vec<u8>>,
        cleanup: PreparedCleanupConfig<MandrillStatus>,
        payload: Vec<u8>,
        timeout_ms: u64,
    ) -> BridgeResult<(usize, usize)>;
    fn close(&self);
}

struct AtomicSwapEnv {
    reference: PreparedAtomicRef<Vec<u8>>,
    next: Vec<u8>,
}

trait AtomicSwapRunner: Send + Sync {
    fn swap(
        &self,
        env: &Arc<MandrillRuntimeEnv>,
        reference: PreparedAtomicRef<Vec<u8>>,
        next: Vec<u8>,
    ) -> BridgeResult<Vec<u8>>;
    fn close(&self);
}

struct SyncRefUpdateEnv {
    reference: PreparedSynchronizedRef<Vec<u8>>,
    next: Vec<u8>,
}

trait SyncRefUpdateRunner: Send + Sync {
    fn update(
        &self,
        env: &Arc<MandrillRuntimeEnv>,
        reference: PreparedSynchronizedRef<Vec<u8>>,
        next: Vec<u8>,
        timeout_ms: u64,
    ) -> BridgeResult<Vec<u8>>;
    fn close(&self);
}

struct SubRefReadEnv {
    reference: PreparedSubscriptionRef<Vec<u8>>,
}

struct SubRefSetEnv {
    reference: PreparedSubscriptionRef<Vec<u8>>,
    cleanup: PreparedCleanupConfig<MandrillStatus>,
    next: Vec<u8>,
}

trait SubRefOpsRunner: Send + Sync {
    fn read(
        &self,
        env: &Arc<MandrillRuntimeEnv>,
        reference: PreparedSubscriptionRef<Vec<u8>>,
    ) -> BridgeResult<Vec<u8>>;
    fn set(
        &self,
        env: &Arc<MandrillRuntimeEnv>,
        reference: PreparedSubscriptionRef<Vec<u8>>,
        cleanup: PreparedCleanupConfig<MandrillStatus>,
        next: Vec<u8>,
        timeout_ms: u64,
    ) -> BridgeResult<(usize, usize)>;
    fn close(&self);
}

fn extract_graph_exit<A: Clone + Send + 'static>(
    exit: &Exit<A, MandrillStatus>,
    op_label: &'static str,
) -> BridgeResult<A> {
    match exit {
        Exit::Success(val) => Ok(val.clone()),
        Exit::Fail(st) => Err((*st, op_label)),
        Exit::Interrupted => Err((MandrillStatus::Cancelled, op_label)),
        Exit::Die(d) => Err((map_defect_status(d), op_label)),
        Exit::FinalizationFailed(_) => Err((MandrillStatus::InternalDefect, op_label)),
    }
}

fn graph_demand_for(
    record_payload: Bytes,
    frames_per_run: usize,
    frame_layout: Layout,
    capacity: usize,
) -> Result<PartitionDemand, MemoryError> {
    let total_frames = frames_per_run
        .checked_mul(capacity)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let frames_d = frame_pool_demand(total_frames, frame_layout)?;
    let record_allocs = GRAPH_RECORD_ALLOCS
        .checked_mul(capacity)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let records_d = exact_payload_demand(
        record_payload,
        record_allocs,
        frame_layout.align().max(BASE_ALIGNMENT),
    )?;
    frames_d.checked_add(records_d)
}

// ===========================================================================
// Managed Resource Records (Field Drop Order: Leaves FIRST, `_memory` LAST)
// ===========================================================================

struct ManagedQueue {
    queue: PreparedQueue<Vec<u8>>,
    pending_take: Option<Vec<u8>>,
    memory: Memory<'static>,
}

impl ManagedQueue {
    fn close(self) {
        let _ = self.queue.shutdown_now(QueueShutdown::Discard);
        self.memory.close();
        drop(self);
    }
}

struct ManagedPubSub {
    hub: PreparedPubSub<Vec<u8>>,
    cleanup: PreparedCleanupConfig<MandrillStatus>,
    cancel: PreparedCancellation,
    runner: Arc<dyn PubSubPublishRunner>,
    memory: Arc<Memory<'static>>,
}

impl ManagedPubSub {
    fn close(self) {
        self.runner.close();
        let _ = self.hub.shutdown_now(PubSubShutdown::Discard);
        self.memory.close();
        drop(self);
    }
}

struct ManagedCallbackPubSub {
    hub: PreparedCallbackPubSub<Vec<u8>>,
    cancel: PreparedCancellation,
    drop_newest: bool,
    memory: Arc<Memory<'static>>,
}

impl ManagedCallbackPubSub {
    fn close(self) {
        let _ = self.hub.hub().shutdown_now(PubSubShutdown::Discard);
        self.memory.close();
        drop(self);
    }
}

struct ManagedSubscription {
    sub: PreparedSubscription<Vec<u8>>,
    cancel: PreparedCancellation,
    skip_lagged: bool,
    pending_item: Option<Vec<u8>>,
    _memory: Arc<Memory<'static>>,
}

impl ManagedSubscription {
    fn close(mut self) {
        let _ = self.sub.close_now();
        drop(self);
    }
}

struct ManagedWatch {
    sender: PreparedWatchSender<Vec<u8>>,
    receiver: Option<PreparedWatchReceiver<Vec<u8>>>,
    _pool: PreparedWatchPool<Vec<u8>>,
    memory: Memory<'static>,
}

impl ManagedWatch {
    fn close(mut self) {
        drop(self.receiver.take());
        self.memory.close();
        drop(self);
    }
}

struct ManagedSemaphore {
    sem: PreparedSemaphore,
    memory: Arc<Memory<'static>>,
}

impl ManagedSemaphore {
    fn close(self) {
        let _ = self.sem.close_now();
        self.memory.close();
        drop(self);
    }
}

struct ManagedGate {
    gate: PreparedGate,
    memory: Arc<Memory<'static>>,
}

impl ManagedGate {
    fn close(self) {
        let _ = self.gate.close_now();
        self.memory.close();
        drop(self);
    }
}

struct ManagedPartSem {
    sem: PreparedPartitionedSemaphore<String>,
    panics: PreparedPanicPool,
    cleanup: PreparedCleanupConfig<SemaphoreError>,
    memory: Arc<Memory<'static>>,
}

impl ManagedPartSem {
    fn close(self) {
        let _ = self.sem.close_now(&self.panics, &self.cleanup);
        self.memory.close();
        drop(self);
    }
}

struct ManagedPermit {
    _permit: PreparedSemaphorePermit,
    _memory: Arc<Memory<'static>>,
}

struct ManagedDeferred {
    deferred: PreparedDeferred<Vec<u8>, MandrillStatus>,
    cached: Option<(i32, Vec<u8>)>,
    memory: Memory<'static>,
}

impl ManagedDeferred {
    fn close(self) {
        self.memory.close();
        drop(self);
    }
}

struct ManagedLatch {
    latch: PreparedLatch,
    memory: Memory<'static>,
}

impl ManagedLatch {
    fn close(self) {
        let _ = self.latch.open_now();
        self.memory.close();
        drop(self);
    }
}

struct ManagedAtomicRef {
    reference: PreparedAtomicRef<Vec<u8>>,
    runner: Arc<dyn AtomicSwapRunner>,
    memory: Memory<'static>,
}

impl ManagedAtomicRef {
    fn close(self) {
        self.runner.close();
        self.memory.close();
        drop(self);
    }
}

struct ManagedSyncRef {
    reference: PreparedSynchronizedRef<Vec<u8>>,
    runner: Arc<dyn SyncRefUpdateRunner>,
    memory: Memory<'static>,
}

impl ManagedSyncRef {
    fn close(self) {
        self.runner.close();
        self.memory.close();
        drop(self);
    }
}

struct ManagedSubRef {
    reference: PreparedSubscriptionRef<Vec<u8>>,
    cleanup: PreparedCleanupConfig<MandrillStatus>,
    cancel: PreparedCancellation,
    runner: Arc<dyn SubRefOpsRunner>,
    memory: Arc<Memory<'static>>,
}

impl ManagedSubRef {
    fn close(self) {
        self.runner.close();
        let _ = self.reference.shutdown_now(PubSubShutdown::Discard);
        self.memory.close();
        drop(self);
    }
}

struct ManagedPool {
    pool: Pool<u64, MandrillStatus>,
    scope: Scope<MandrillStatus>,
    close_signal: Cancellation,
    done: Deferred<(), ()>,
    env: Arc<MandrillRuntimeEnv>,
    memory: Option<Arc<PreparedMemory<'static>>>,
}

impl ManagedPool {
    fn teardown(mut self) {
        let _ = self.close_signal.request();
        let env = Arc::clone(&self.env);
        let mem = self.memory.take();
        let done = self.done;
        drop(self.pool);
        drop(self.scope);
        if let Ok(cancel) = Cancellation::try_new()
            && let Ok(sleep) = env.prepared_clock.reserve_sleep(Duration::from_millis(
                u64::from(env.policy.teardown_drain_timeout_ms),
            ))
        {
            let env_wait = Arc::clone(&env);
            let wait_eff: Effect<(), MandrillStatus, MandrillRuntimeEnv> = effect_try_future! {
                once;
                body: move |run_cancel| async move {
                    let _ = await_with_prepared_timeout(
                        env_wait.await_deferred(&done, cancel),
                        sleep,
                        run_cancel,
                    )
                    .await?;
                    Ok(())
                },
                on_error: core::convert::identity,
            };
            let _ = env.block_on_framed(&wait_eff);
        }
        if let Some(arc_mem) = mem
            && let Ok(prepared) = Arc::try_unwrap(arc_mem)
        {
            let sealed = prepared.seal();
            sealed.close();
            drop(sealed);
        }
    }
}

struct ManagedPoolLease {
    pool_id: u64,
    lease: PoolLease<u64, MandrillStatus>,
}

// ===========================================================================
// `EffectConcurrencyState`
// ===========================================================================

/// Runtime-owned regional handle tables for all `crates/effect` `Prepared*`
/// concurrency, pub/sub, synchronization, ref, pool, and stream primitives.
pub struct EffectConcurrencyState {
    alloc: RegionAllocator<'static>,
    handle_capacity: usize,
    next_id: AtomicU64,
    queues: RegionalHandleTable<ManagedQueue>,
    pubsubs: RegionalHandleTable<ManagedPubSub>,
    callback_pubsubs: RegionalHandleTable<ManagedCallbackPubSub>,
    subscriptions: RegionalHandleTable<ManagedSubscription>,
    watches: RegionalHandleTable<ManagedWatch>,
    semaphores: RegionalHandleTable<ManagedSemaphore>,
    gates: RegionalHandleTable<ManagedGate>,
    part_sems: RegionalHandleTable<ManagedPartSem>,
    permits: RegionalHandleTable<ManagedPermit>,
    deferreds: RegionalHandleTable<ManagedDeferred>,
    latches: RegionalHandleTable<ManagedLatch>,
    atomic_refs: RegionalHandleTable<ManagedAtomicRef>,
    sync_refs: RegionalHandleTable<ManagedSyncRef>,
    sub_refs: RegionalHandleTable<ManagedSubRef>,
    pools: RegionalHandleTable<ManagedPool>,
    pool_leases: RegionalHandleTable<ManagedPoolLease>,
}

impl EffectConcurrencyState {
    /// Construct empty regional concurrency handle tables budgeted strictly inside `alloc`.
    #[must_use]
    pub const fn new(alloc: RegionAllocator<'static>, handle_capacity: usize) -> Self {
        Self {
            alloc,
            handle_capacity,
            next_id: AtomicU64::new(1),
            queues: RegionalHandleTable::new(),
            pubsubs: RegionalHandleTable::new(),
            callback_pubsubs: RegionalHandleTable::new(),
            subscriptions: RegionalHandleTable::new(),
            watches: RegionalHandleTable::new(),
            semaphores: RegionalHandleTable::new(),
            gates: RegionalHandleTable::new(),
            part_sems: RegionalHandleTable::new(),
            permits: RegionalHandleTable::new(),
            deferreds: RegionalHandleTable::new(),
            latches: RegionalHandleTable::new(),
            atomic_refs: RegionalHandleTable::new(),
            sync_refs: RegionalHandleTable::new(),
            sub_refs: RegionalHandleTable::new(),
            pools: RegionalHandleTable::new(),
            pool_leases: RegionalHandleTable::new(),
        }
    }

    fn alloc_id(&self) -> u64 {
        self.next_id.fetch_add(1, Ordering::Relaxed)
    }

    /// Deterministically tear down every leaf handle before closing every backing `Memory`.
    pub fn shutdown(&self) {
        self.pool_leases.clear_and_release();
        self.pools.drain_each(|_, pool| pool.teardown());
        self.permits.clear_and_release();
        self.subscriptions.drain_each(|_, sub| sub.close());
        self.shutdown_messaging();
        self.shutdown_sync_and_refs();
    }

    fn shutdown_messaging(&self) {
        self.pubsubs.drain_each(|_, ps| ps.close());
        self.callback_pubsubs.drain_each(|_, cb| cb.close());
        self.sub_refs.drain_each(|_, sr| sr.close());
        self.queues.drain_each(|_, q| q.close());
    }

    fn shutdown_sync_and_refs(&self) {
        self.watches.drain_each(|_, w| w.close());
        self.semaphores.drain_each(|_, s| s.close());
        self.gates.drain_each(|_, g| g.close());
        self.part_sems.drain_each(|_, ps| ps.close());
        self.deferreds.drain_each(|_, d| d.close());
        self.latches.drain_each(|_, l| l.close());
        self.atomic_refs.drain_each(|_, r| r.close());
        self.sync_refs.drain_each(|_, r| r.close());
    }

    // -----------------------------------------------------------------------
    // 1. `PreparedQueue<Vec<u8>>`
    // -----------------------------------------------------------------------

    pub fn queue_create(
        &self,
        capacity: usize,
        producers: usize,
        takers: usize,
    ) -> BridgeResult<u64> {
        if producers == 0 || takers == 0 {
            return Err((
                MandrillStatus::InvalidConfig,
                "PreparedQueue producers and takers must be > 0",
            ));
        }
        let logical = NonZeroUsize::new(capacity)
            .map_or(QueueCapacity::Rendezvous, QueueCapacity::Bounded);
        let payloads = capacity
            .max(1)
            .checked_add(producers)
            .and_then(|n| n.checked_add(takers))
            .ok_or((MandrillStatus::InvalidConfig, "PreparedQueue payload count overflow"))?;
        let phys = PreparedQueueCapacity {
            payloads,
            producers,
            takers,
        };
        let map_mem = |e| (map_memory_status(e), "PreparedQueue demand refused");
        let qd = PreparedQueue::<Vec<u8>>::demand(logical, phys).map_err(map_mem)?;
        let panic_slots = qd
            .shutdown_panic_slots
            .checked_add(
                producers
                    .checked_mul(qd.offer_panic_slots)
                    .ok_or((MandrillStatus::InvalidConfig, "queue panic slots overflow"))?,
            )
            .and_then(|n| n.checked_add(takers.checked_mul(qd.take_panic_slots)?))
            .ok_or((MandrillStatus::InvalidConfig, "queue panic slots overflow"))?;
        let cleanup_count = 2_usize
            .checked_add(producers)
            .and_then(|n| n.checked_add(takers))
            .ok_or((MandrillStatus::InvalidConfig, "queue cleanup count overflow"))?;
        let pcfg = panic_config(panic_slots);
        let demand = prepared_queue_demand::<Vec<u8>>(logical, phys)
            .and_then(|d| d.checked_add(prepared_panic_pool_demand(pcfg)?))
            .and_then(|d| d.checked_add(prepared_cleanup_pool_demand::<QueueError>(cleanup_count, CLEANUP_ENTRIES)?))
            .map_err(map_mem)?;
        let prepared = prepare_exact_region(&self.alloc, demand)?;
        let panics = PreparedPanicPool::prepare(&prepared, CONC_REGION, pcfg).map_err(map_mem)?;
        let cleanup = prepare_cleanup::<QueueError>(&prepared, cleanup_count).map_err(map_mem)?;
        let queue = PreparedQueue::prepare(&prepared, CONC_REGION, logical, phys, &cleanup, &panics)
            .map_err(map_mem)?;
        let id = self.alloc_id();
        if let Err((st, msg, rejected)) = self.queues.try_insert_in(
            &self.alloc,
            self.handle_capacity,
            id,
            ManagedQueue {
                queue,
                pending_take: None,
                memory: prepared.seal(),
            },
            "PreparedQueue handle table capacity exhausted",
        ) {
            rejected.close();
            return Err((st, msg));
        }
        Ok(id)
    }

    pub fn queue_offer(
        &self,
        rt: &MandrillRuntimeInner,
        id: u64,
        bytes: Vec<u8>,
        timeout_ms: u64,
    ) -> BridgeResult<()> {
        let queue = self
            .queues
            .get_with(&id, |q| {
                q.queue
                    .try_clone()
                    .map_err(|e| (map_memory_status(e), "PreparedQueue clone refused"))
            })
            .ok_or((MandrillStatus::NotFound, "PreparedQueue not found"))??;
        let offer = queue.offer_native(move || bytes).map_err(|(e, _)| {
            let st = map_memory_status(e);
            if st == MandrillStatus::NoSlot {
                rt.env.otel_emit_borrowed(
                    LogLevel::Warn,
                    "effect::concurrency",
                    "concurrency.queue.full",
                    &[
                        ("queue_id", SinkFieldValue::I64(u64_to_i64_sat(id))),
                        ("status", SinkFieldValue::Str(status_name(st))),
                    ],
                );
            }
            (st, "PreparedQueue offer admission refused")
        })?;
        let exit = run_framed_with_optional_timeout(&rt.env, timeout_ms, offer).map_err(|st| {
            if matches!(st, MandrillStatus::Timeout | MandrillStatus::NoSlot) {
                rt.env.otel_emit_borrowed(
                    LogLevel::Warn,
                    "effect::concurrency",
                    "concurrency.queue.full",
                    &[
                        ("queue_id", SinkFieldValue::I64(u64_to_i64_sat(id))),
                        ("status", SinkFieldValue::Str(status_name(st))),
                    ],
                );
            }
            (st, "PreparedQueue offer timed out")
        })?;
        match exit {
            Exit::Success(()) => Ok(()),
            Exit::Fail(QueueError::Shutdown) => Err((MandrillStatus::Closed, "PreparedQueue shut down")),
            Exit::Interrupted => Err((MandrillStatus::Cancelled, "PreparedQueue offer interrupted")),
            Exit::Die(d) => Err((map_defect_status(&d), "PreparedQueue offer defect")),
            Exit::FinalizationFailed(_) => {
                rt.env.otel_emit_borrowed(
                    LogLevel::Error,
                    "effect::scope",
                    "scope.cleanup_failed",
                    &[
                        ("op", SinkFieldValue::Str("queue_offer")),
                        ("resource_id", SinkFieldValue::I64(u64_to_i64_sat(id))),
                    ],
                );
                Err((MandrillStatus::InternalDefect, "PreparedQueue offer finalization failed"))
            }
        }
    }

    pub fn queue_take(
        &self,
        rt: &MandrillRuntimeInner,
        id: u64,
        timeout_ms: u64,
        out_cap: usize,
    ) -> BridgeResult<Vec<u8>> {
        if let Some(cached) = self
            .queues
            .get_mut_with(&id, |entry| {
                let take_owned = entry
                    .pending_take
                    .as_ref()
                    .is_some_and(|bytes| out_cap >= bytes.len());
                if take_owned {
                    entry.pending_take.take()
                } else {
                    entry.pending_take.clone()
                }
            })
            .ok_or((MandrillStatus::NotFound, "PreparedQueue not found"))?
        {
            return Ok(cached);
        }
        let queue = self
            .queues
            .get_with(&id, |q| {
                q.queue
                    .try_clone()
                    .map_err(|e| (map_memory_status(e), "PreparedQueue clone refused"))
            })
            .ok_or((MandrillStatus::NotFound, "PreparedQueue not found"))??;
        let take = queue
            .take_native()
            .map_err(|e| (map_memory_status(e), "PreparedQueue take admission refused"))?;
        let exit = run_framed_with_optional_timeout(&rt.env, timeout_ms, take)
            .map_err(|st| (st, "PreparedQueue take timed out"))?;
        match exit {
            Exit::Success(item) => {
                let bytes = item.into_inner();
                if out_cap < bytes.len() {
                    let _ = self.queues.get_mut_with(&id, |entry| {
                        entry.pending_take = Some(bytes.clone());
                    });
                }
                Ok(bytes)
            }
            Exit::Fail(QueueError::Shutdown) => Err((MandrillStatus::Closed, "PreparedQueue shut down")),
            Exit::Interrupted => Err((MandrillStatus::Cancelled, "PreparedQueue take interrupted")),
            Exit::Die(d) => Err((map_defect_status(&d), "PreparedQueue take defect")),
            Exit::FinalizationFailed(_) => {
                Err((MandrillStatus::InternalDefect, "PreparedQueue take finalization failed"))
            }
        }
    }

    pub fn queue_size(&self, id: u64) -> BridgeResult<usize> {
        self.queues
            .get_with(&id, |q| q.queue.size_now())
            .ok_or((MandrillStatus::NotFound, "PreparedQueue not found"))
    }

    pub fn queue_rearm(&self, id: u64) -> BridgeResult<()> {
        self.queues
            .get_mut_with(&id, |entry| {
                entry.queue.rearm_quiescent().map_err(|e| {
                    if matches!(e, MemoryError::Busy) {
                        (
                            MandrillStatus::Conflict,
                            "PreparedQueue is not quiescent (must be closed and drained)",
                        )
                    } else {
                        (map_memory_status(e), "PreparedQueue rearm refused")
                    }
                })
            })
            .ok_or((MandrillStatus::NotFound, "PreparedQueue not found"))?
    }

    pub fn queue_shutdown(&self, id: u64, mode_raw: u32) -> BridgeResult<()> {
        let mode = parse_queue_shutdown(mode_raw)?;
        self.queues
            .get_with(&id, |entry| match entry.queue.shutdown_now(mode) {
                Ok(Exit::Success(())) => Ok(()),
                Ok(
                    Exit::Fail(_)
                    | Exit::Interrupted
                    | Exit::Die(_)
                    | Exit::FinalizationFailed(_),
                ) => Err((MandrillStatus::InternalDefect, "PreparedQueue shutdown defect")),
                Err(e) => Err((map_memory_status(e), "PreparedQueue shutdown refused")),
            })
            .ok_or((MandrillStatus::NotFound, "PreparedQueue not found"))?
    }

    pub fn queue_destroy(&self, id: u64) -> BridgeResult<()> {
        self.queues.remove(&id).map_or(
            Err((MandrillStatus::NotFound, "PreparedQueue not found")),
            |entry| {
                entry.close();
                Ok(())
            },
        )
    }

    // -----------------------------------------------------------------------
    // 2. `PreparedPubSub<Vec<u8>>` & `PreparedCallbackPubSub<Vec<u8>>`
    // -----------------------------------------------------------------------

    pub fn pubsub_create(&self, spec: PubSubCreateSpec) -> BridgeResult<u64> {
        let cap = NonZeroUsize::new(spec.capacity)
            .ok_or((MandrillStatus::InvalidConfig, "PreparedPubSub capacity must be > 0"))?;
        if spec.publishers == 0 || spec.subscribers == 0 {
            return Err((
                MandrillStatus::InvalidConfig,
                "PreparedPubSub publishers and subscribers must be > 0",
            ));
        }
        let options = PubSubOptions {
            capacity: cap,
            overflow: parse_pubsub_overflow(spec.overflow_raw)?,
            replay: parse_replay(spec.replay_len),
        };
        options
            .validate()
            .map_err(|e| (map_pubsub_error(e), "invalid PreparedPubSub replay policy"))?;
        let payloads = spec
            .subscribers
            .checked_mul(spec.capacity)
            .and_then(|n| n.checked_add(spec.replay_len))
            .and_then(|n| n.checked_add(spec.publishers))
            .and_then(|n| n.checked_add(2))
            .ok_or((MandrillStatus::InvalidConfig, "PreparedPubSub payload count overflow"))?;
        let phys = PreparedPubSubCapacity {
            payloads,
            publishers: spec.publishers,
            subscribers: spec.subscribers,
            takers_per_subscriber: 2,
        };
        let (hub, cleanup, cancel, runner, sealed) =
            prepare_managed_pubsub(&self.alloc, options, phys, spec.retain_current)?;
        let id = self.alloc_id();
        if let Err((st, msg, rejected)) = self.pubsubs.try_insert_in(
            &self.alloc,
            self.handle_capacity,
            id,
            ManagedPubSub {
                hub,
                cleanup,
                cancel,
                runner,
                memory: Arc::new(sealed),
            },
            "PreparedPubSub handle table capacity exhausted",
        ) {
            rejected.close();
            return Err((st, msg));
        }
        Ok(id)
    }

    pub fn pubsub_subscribe(&self, id: u64) -> BridgeResult<u64> {
        let (sub, cancel, memory) = self
            .pubsubs
            .get_with(&id, |ps| {
                let sub = ps
                    .hub
                    .subscribe()
                    .map_err(|e| (map_prep_pubsub_error(&e), "PreparedPubSub subscribe refused"))?;
                let cancel = ps
                    .cancel
                    .try_clone()
                    .map_err(|e| (map_memory_status(e), "PreparedPubSub cancel clone refused"))?;
                Ok((sub, cancel, Arc::clone(&ps.memory)))
            })
            .ok_or((MandrillStatus::NotFound, "PreparedPubSub not found"))??;
        let sub_id = self.alloc_id();
        if let Err((st, msg, rejected)) = self.subscriptions.try_insert_in(
            &self.alloc,
            self.handle_capacity,
            sub_id,
            ManagedSubscription {
                sub,
                cancel,
                skip_lagged: false,
                pending_item: None,
                _memory: memory,
            },
            "PreparedSubscription handle table capacity exhausted",
        ) {
            rejected.close();
            return Err((st, msg));
        }
        Ok(sub_id)
    }

    pub fn pubsub_subscribe_current(&self, id: u64) -> BridgeResult<(Vec<u8>, u64)> {
        let (current, sub, cancel, memory) = self
            .pubsubs
            .get_with(&id, |ps| {
                let (view, sub) = ps.hub.subscribe_current().map_err(|e| {
                    (map_prep_pubsub_error(&e), "PreparedPubSub subscribe_current refused")
                })?;
                let bytes = (*view).clone();
                drop(view);
                let cancel = ps
                    .cancel
                    .try_clone()
                    .map_err(|e| (map_memory_status(e), "PreparedPubSub cancel clone refused"))?;
                Ok((bytes, sub, cancel, Arc::clone(&ps.memory)))
            })
            .ok_or((MandrillStatus::NotFound, "PreparedPubSub not found"))??;
        let sub_id = self.alloc_id();
        if let Err((st, msg, rejected)) = self.subscriptions.try_insert_in(
            &self.alloc,
            self.handle_capacity,
            sub_id,
            ManagedSubscription {
                sub,
                cancel,
                skip_lagged: false,
                pending_item: None,
                _memory: memory,
            },
            "PreparedSubscription handle table capacity exhausted",
        ) {
            rejected.close();
            return Err((st, msg));
        }
        Ok((current, sub_id))
    }

    pub fn pubsub_publish(
        &self,
        rt: &MandrillRuntimeInner,
        id: u64,
        bytes: Vec<u8>,
        timeout_ms: u64,
    ) -> BridgeResult<(usize, usize)> {
        let (hub, cleanup, runner) = self
            .pubsubs
            .get_with(&id, |entry| {
                let hub = entry
                    .hub
                    .try_clone()
                    .map_err(|e| (map_memory_status(e), "PreparedPubSub clone refused"))?;
                let cleanup = entry
                    .cleanup
                    .try_clone()
                    .map_err(|e| (map_memory_status(e), "PreparedPubSub cleanup clone refused"))?;
                Ok((hub, cleanup, Arc::clone(&entry.runner)))
            })
            .ok_or((MandrillStatus::NotFound, "PreparedPubSub not found"))??;
        runner.publish(&rt.env, hub, cleanup, bytes, timeout_ms)
    }

    pub fn pubsub_sub_take(
        &self,
        rt: &MandrillRuntimeInner,
        sub_id: u64,
        timeout_ms: u64,
        out_cap: usize,
    ) -> BridgeResult<PubSubTakeOutcome> {
        if let Some(cached) = self
            .subscriptions
            .get_mut_with(&sub_id, |entry| {
                let take_owned = entry
                    .pending_item
                    .as_ref()
                    .is_some_and(|bytes| out_cap >= bytes.len());
                if take_owned {
                    entry.pending_item.take()
                } else {
                    entry.pending_item.clone()
                }
            })
            .ok_or((MandrillStatus::NotFound, "PreparedSubscription not found"))?
        {
            return Ok(PubSubTakeOutcome::Item(cached));
        }
        loop {
            let (take_fut, skip_lagged) = self
                .subscriptions
                .get_with(&sub_id, |entry| {
                    let fut = entry
                        .sub
                        .take(&entry.cancel)
                        .map_err(|e| (map_memory_status(e), "PreparedSubscription take refused"))?;
                    Ok((fut, entry.skip_lagged))
                })
                .ok_or((MandrillStatus::NotFound, "PreparedSubscription not found"))??;
            let exit = run_framed_with_optional_timeout(&rt.env, timeout_ms, take_fut)
                .map_err(|st| (st, "PreparedSubscription take timed out"))?;
            match exit {
                Exit::Success(PreparedSubscriptionEvent::Item(view)) => {
                    let bytes = (*view).clone();
                    drop(view);
                    if out_cap < bytes.len() {
                        let _ = self.subscriptions.get_mut_with(&sub_id, |entry| {
                            entry.pending_item = Some(bytes.clone());
                        });
                    }
                    return Ok(PubSubTakeOutcome::Item(bytes));
                }
                Exit::Success(PreparedSubscriptionEvent::Lagged(n)) => {
                    if skip_lagged {
                        continue;
                    }
                    return Ok(PubSubTakeOutcome::Lagged(n.get()));
                }
                Exit::Success(PreparedSubscriptionEvent::End) => return Ok(PubSubTakeOutcome::End),
                Exit::Fail(e) => {
                    return Err((map_pubsub_error(e), "PreparedSubscription take failed"));
                }
                Exit::Interrupted => {
                    return Err((MandrillStatus::Cancelled, "PreparedSubscription interrupted"));
                }
                Exit::Die(d) => {
                    return Err((map_defect_status(&d), "PreparedSubscription defect"));
                }
                Exit::FinalizationFailed(_) => {
                    return Err((
                        MandrillStatus::InternalDefect,
                        "PreparedSubscription finalization failed",
                    ));
                }
            }
        }
    }

    pub fn pubsub_sub_close(&self, sub_id: u64) -> BridgeResult<()> {
        self.subscriptions.remove(&sub_id).map_or(
            Err((MandrillStatus::NotFound, "PreparedSubscription not found")),
            |entry| {
                entry.close();
                Ok(())
            },
        )
    }

    pub fn pubsub_shutdown(&self, id: u64, mode_raw: u32) -> BridgeResult<bool> {
        let mode = parse_pubsub_shutdown(mode_raw)?;
        self.pubsubs
            .get_with(&id, |ps| {
                ps.hub
                    .shutdown_now(mode)
                    .map_err(|e| (map_memory_status(e), "PreparedPubSub shutdown refused"))
            })
            .ok_or((MandrillStatus::NotFound, "PreparedPubSub not found"))?
    }

    pub fn pubsub_destroy(&self, id: u64) -> BridgeResult<()> {
        self.pubsubs.remove(&id).map_or(
            Err((MandrillStatus::NotFound, "PreparedPubSub not found")),
            |entry| {
                entry.close();
                Ok(())
            },
        )
    }

    pub fn callback_pubsub_create(&self, spec: CallbackPubSubCreateSpec) -> BridgeResult<u64> {
        let (cb_opts, pubsub_opts, phys) = validate_callback_pubsub_spec(spec)?;
        let map_mem = |e| (map_memory_status(e), "CallbackPubSub memory plan refused");
        let ps_d = PreparedPubSub::<Vec<u8>>::demand(pubsub_opts, phys, false)
            .map_err(|e| (map_prep_pubsub_error(&e), "CallbackPubSub demand refused"))?;
        let allocs = pubsub_region_allocs(phys.publishers, phys.subscribers).map_err(map_mem)?;
        let pcfg = panic_config(phys.publishers);
        let listeners = phys.subscribers.saturating_mul(2).saturating_add(2);
        let demand = exact_payload_demand(ps_d.region_bytes, allocs, BASE_ALIGNMENT)
            .and_then(|d| d.checked_add(prepared_panic_pool_demand(pcfg)?))
            .and_then(|d| d.checked_add(cancel_demand(listeners)?))
            .map_err(map_mem)?;
        let prepared = prepare_exact_region(&self.alloc, demand)?;
        let panics = PreparedPanicPool::prepare(&prepared, CONC_REGION, pcfg).map_err(map_mem)?;
        let cancel = PreparedCancellation::prepare(&prepared, CONC_REGION, 1, listeners)
            .map_err(map_mem)?;
        let hub = PreparedCallbackPubSub::prepare(&prepared, CONC_REGION, cb_opts, phys, &panics)
            .map_err(|e| (map_prep_pubsub_error(&e), "CallbackPubSub prepare refused"))?;
        let drop_newest = matches!(cb_opts.overflow, CallbackOverflow::DropNewest);
        let id = self.alloc_id();
        if let Err((st, msg, rejected)) = self.callback_pubsubs.try_insert_in(
            &self.alloc,
            self.handle_capacity,
            id,
            ManagedCallbackPubSub {
                hub,
                cancel,
                drop_newest,
                memory: Arc::new(prepared.seal()),
            },
            "PreparedCallbackPubSub handle table capacity exhausted",
        ) {
            rejected.close();
            return Err((st, msg));
        }
        Ok(id)
    }

    pub fn callback_pubsub_try_publish(
        &self,
        id: u64,
        bytes: Vec<u8>,
    ) -> BridgeResult<(u32, usize, usize)> {
        self.callback_pubsubs
            .get_with(&id, |entry| match entry.hub.try_publish(bytes) {
                Ok(Ok(CallbackPublish::Accepted(r))) => Ok((0, r.delivered, r.dropped)),
                Ok(Ok(CallbackPublish::Dropped(CallbackDrop::Full(r)))) => {
                    Ok((1, r.delivered, r.dropped))
                }
                Ok(Ok(CallbackPublish::Dropped(CallbackDrop::Contended))) => Ok((2, 0, 0)),
                Ok(Ok(CallbackPublish::Closed)) => Ok((3, 0, 0)),
                Ok(Err(e)) => Err((map_pubsub_error(e), "PreparedCallbackPubSub publish rejected")),
                Err((e, _)) => Err((map_memory_status(e), "PreparedCallbackPubSub admission refused")),
            })
            .ok_or((MandrillStatus::NotFound, "PreparedCallbackPubSub not found"))?
    }

    pub fn callback_pubsub_subscribe(&self, id: u64) -> BridgeResult<u64> {
        let (sub, cancel, skip_lagged, memory) = self
            .callback_pubsubs
            .get_with(&id, |entry| {
                let sub = entry.hub.hub().subscribe().map_err(|e| {
                    (map_prep_pubsub_error(&e), "PreparedCallbackPubSub subscribe refused")
                })?;
                let cancel = entry
                    .cancel
                    .try_clone()
                    .map_err(|e| (map_memory_status(e), "CallbackPubSub cancel clone refused"))?;
                Ok((sub, cancel, entry.drop_newest, Arc::clone(&entry.memory)))
            })
            .ok_or((MandrillStatus::NotFound, "PreparedCallbackPubSub not found"))??;
        let sub_id = self.alloc_id();
        if let Err((st, msg, rejected)) = self.subscriptions.try_insert_in(
            &self.alloc,
            self.handle_capacity,
            sub_id,
            ManagedSubscription {
                sub,
                cancel,
                skip_lagged,
                pending_item: None,
                _memory: memory,
            },
            "PreparedSubscription handle table capacity exhausted",
        ) {
            rejected.close();
            return Err((st, msg));
        }
        Ok(sub_id)
    }

    pub fn callback_pubsub_destroy(&self, id: u64) -> BridgeResult<()> {
        self.callback_pubsubs.remove(&id).map_or(
            Err((MandrillStatus::NotFound, "PreparedCallbackPubSub not found")),
            |entry| {
                entry.close();
                Ok(())
            },
        )
    }

    // -----------------------------------------------------------------------
    // 3. `PreparedWatchPool<Vec<u8>>`
    // -----------------------------------------------------------------------

    pub fn watch_create(
        &self,
        receivers: usize,
        versions: usize,
        initial: Vec<u8>,
    ) -> BridgeResult<u64> {
        if receivers == 0 || versions < 2 {
            return Err((
                MandrillStatus::InvalidConfig,
                "PreparedWatch requires receivers >= 1 and versions >= 2",
            ));
        }
        let map_mem = |e| (map_memory_status(e), "PreparedWatchPool demand refused");
        let bytes =
            PreparedWatchPool::<Vec<u8>>::storage_bytes(1, receivers, versions).map_err(map_mem)?;
        let demand = exact_payload_demand(bytes, 6, BASE_ALIGNMENT).map_err(map_mem)?;
        let prepared = prepare_exact_region(&self.alloc, demand)?;
        let pool =
            PreparedWatchPool::prepare(&prepared, CONC_REGION, 1, receivers, versions)
                .map_err(map_mem)?;
        let sealed = prepared.seal();
        let (sender, rx) = pool
            .try_watch(initial)
            .map_err(|(e, _)| (map_memory_status(e), "PreparedWatch initial reservation refused"))?;
        let id = self.alloc_id();
        if let Err((st, msg, rejected)) = self.watches.try_insert_in(
            &self.alloc,
            self.handle_capacity,
            id,
            ManagedWatch {
                sender,
                receiver: Some(rx),
                _pool: pool,
                memory: sealed,
            },
            "PreparedWatch handle table capacity exhausted",
        ) {
            rejected.close();
            return Err((st, msg));
        }
        Ok(id)
    }

    pub fn watch_publish(&self, id: u64, next: Vec<u8>) -> BridgeResult<()> {
        self.watches
            .get_with(&id, |w| {
                w.sender
                    .publish_retained(next)
                    .map_err(|(e, _)| (map_memory_status(e), "PreparedWatch publish refused"))
            })
            .ok_or((MandrillStatus::NotFound, "PreparedWatch not found"))?
    }

    pub fn watch_borrow(&self, id: u64) -> BridgeResult<Vec<u8>> {
        self.watches
            .get_mut_with(&id, |w| {
                let rx = w
                    .receiver
                    .as_mut()
                    .ok_or((MandrillStatus::Conflict, "PreparedWatch receiver busy in changed()"))?;
                let view = rx
                    .borrow_and_update()
                    .map_err(|e| (map_memory_status(e), "PreparedWatch borrow refused"))?
                    .ok_or((MandrillStatus::Closed, "PreparedWatch has no current value"))?;
                let out = view
                    .borrow()
                    .and_then(|g| g.get().cloned())
                    .ok_or((MandrillStatus::Closed, "PreparedWatch version unavailable"))?;
                drop(view);
                Ok(out)
            })
            .ok_or((MandrillStatus::NotFound, "PreparedWatch not found"))?
    }

    fn restore_watch_receiver(&self, id: u64, rx: PreparedWatchReceiver<Vec<u8>>) {
        let _ = self.watches.get_mut_with(&id, |w| {
            w.receiver = Some(rx);
        });
    }

    pub fn watch_changed(
        &self,
        rt: &MandrillRuntimeInner,
        id: u64,
        timeout_ms: u64,
    ) -> BridgeResult<()> {
        type WatchChangedEffect = Effect<
            (PreparedWatchReceiver<Vec<u8>>, Result<(), MandrillStatus>),
            MandrillStatus,
            MandrillRuntimeEnv,
        >;
        let mut rx = self
            .watches
            .get_mut_with(&id, |w| w.receiver.take())
            .ok_or((MandrillStatus::NotFound, "PreparedWatch not found"))?
            .ok_or((MandrillStatus::Conflict, "PreparedWatch receiver already waiting"))?;
        if timeout_ms == 0 {
            let res = match poll_while_woken(pin!(rx.changed())) {
                Poll::Ready(Ok(())) => Ok(()),
                Poll::Ready(Err(PreparedWatchClosed)) => {
                    Err((MandrillStatus::Closed, "PreparedWatch senders closed"))
                }
                Poll::Pending => Err((MandrillStatus::Timeout, "PreparedWatch changed timed out")),
            };
            self.restore_watch_receiver(id, rx);
            return res;
        }
        let sleep = match rt
            .env
            .prepared_clock
            .reserve_sleep(Duration::from_millis(timeout_ms))
        {
            Ok(s) => s,
            Err(err) => {
                self.restore_watch_receiver(id, rx);
                return Err((map_clock_err(&err), "PreparedWatch timeout sleep refused"));
            }
        };
        let frames = match rt.env.run_frames.try_clone() {
            Ok(f) => f,
            Err(err) => {
                self.restore_watch_receiver(id, rx);
                return Err((map_memory_status(err), "PreparedWatch changed frames refused"));
            }
        };
        let eff: WatchChangedEffect = effect_future! {
            once;
            body: move |cancel| async move {
                let res = match await_with_prepared_timeout(rx.changed(), sleep, cancel).await {
                    Ok(Ok(())) => Ok(()),
                    Ok(Err(PreparedWatchClosed)) => Err(MandrillStatus::Closed),
                    Err(st) => Err(st),
                };
                (rx, res)
            },
        };
        match rt.env.block_on_with_frames(&eff, frames) {
            Exit::Success((returned_rx, res)) => {
                self.restore_watch_receiver(id, returned_rx);
                res.map_err(|st| (st, "PreparedWatch changed timed out"))
            }
            Exit::Fail(st) => Err((st, "PreparedWatch changed failed")),
            Exit::Interrupted => Err((MandrillStatus::Cancelled, "PreparedWatch changed cancelled")),
            Exit::Die(d) => Err((map_defect_status(&d), "PreparedWatch changed defect")),
            Exit::FinalizationFailed(_) => {
                Err((MandrillStatus::InternalDefect, "PreparedWatch changed finalization failed"))
            }
        }
    }

    pub fn watch_destroy(&self, id: u64) -> BridgeResult<()> {
        self.watches.remove(&id).map_or(
            Err((MandrillStatus::NotFound, "PreparedWatch not found")),
            |entry| {
                entry.close();
                Ok(())
            },
        )
    }

    // -----------------------------------------------------------------------
    // 4. `PreparedSemaphore` & `PreparedGate`
    // -----------------------------------------------------------------------

    pub fn semaphore_create(
        &self,
        capacity: usize,
        initial: usize,
        waiters: usize,
    ) -> BridgeResult<u64> {
        let cap = NonZeroUsize::new(capacity)
            .ok_or((MandrillStatus::InvalidConfig, "PreparedSemaphore capacity must be > 0"))?;
        let map_mem = |e| (map_memory_status(e), "PreparedSemaphore demand refused");
        let bytes = PreparedSemaphore::storage_bytes(waiters).map_err(map_mem)?;
        let demand = exact_payload_demand(bytes, 4, align_of::<usize>()).map_err(map_mem)?;
        let prepared = prepare_exact_region(&self.alloc, demand)?;
        let sem = PreparedSemaphore::prepare(&prepared, CONC_REGION, cap, initial, waiters)
            .map_err(|e| (map_prep_sem_error(&e), "PreparedSemaphore prepare refused"))?;
        let id = self.alloc_id();
        if let Err((st, msg, rejected)) = self.semaphores.try_insert_in(
            &self.alloc,
            self.handle_capacity,
            id,
            ManagedSemaphore {
                sem,
                memory: Arc::new(prepared.seal()),
            },
            "PreparedSemaphore handle table capacity exhausted",
        ) {
            rejected.close();
            return Err((st, msg));
        }
        Ok(id)
    }

    pub fn semaphore_available(&self, id: u64) -> BridgeResult<usize> {
        self.semaphores
            .get_with(&id, |s| s.sem.available_now())
            .ok_or((MandrillStatus::NotFound, "PreparedSemaphore not found"))
    }

    pub fn semaphore_try_acquire(&self, id: u64, count: usize) -> BridgeResult<u64> {
        let n = NonZeroUsize::new(count)
            .ok_or((MandrillStatus::InvalidArg, "permit count must be > 0"))?;
        let acquired = self
            .semaphores
            .get_with(&id, |entry| {
                let opt = entry
                    .sem
                    .try_acquire_now(n)
                    .map_err(|e| (map_prep_sem_error(&e), "PreparedSemaphore try_acquire failed"))?;
                Ok(opt.map(|permit| (permit, Arc::clone(&entry.memory))))
            })
            .ok_or((MandrillStatus::NotFound, "PreparedSemaphore not found"))??;
        acquired.map_or(Ok(0), |(permit, memory)| {
            self.insert_permit(permit, memory, self.handle_capacity)
        })
    }

    pub fn semaphore_acquire(
        &self,
        rt: &MandrillRuntimeInner,
        id: u64,
        count: usize,
        timeout_ms: u64,
    ) -> BridgeResult<u64> {
        let n = NonZeroUsize::new(count)
            .ok_or((MandrillStatus::InvalidArg, "permit count must be > 0"))?;
        let (acq, memory) = self
            .semaphores
            .get_with(&id, |entry| {
                let acq = entry
                    .sem
                    .acquire(n)
                    .map_err(|e| (map_prep_sem_error(&e), "PreparedSemaphore acquire refused"))?;
                Ok((acq, Arc::clone(&entry.memory)))
            })
            .ok_or((MandrillStatus::NotFound, "PreparedSemaphore not found"))??;
        let res = run_framed_with_optional_timeout(&rt.env, timeout_ms, acq)
            .map_err(|st| (st, "PreparedSemaphore acquire timed out"))?;
        let permit = res.map_err(|e| (map_sem_error(e), "PreparedSemaphore acquire failed"))?;
        self.insert_permit(permit, memory, rt.env.handle_capacity())
    }

    fn insert_permit(
        &self,
        permit: PreparedSemaphorePermit,
        memory: Arc<Memory<'static>>,
        cap: usize,
    ) -> BridgeResult<u64> {
        let permit_id = self.alloc_id();
        if let Err((st, msg, rejected)) = self.permits.try_insert_in(
            &self.alloc,
            cap,
            permit_id,
            ManagedPermit {
                _permit: permit,
                _memory: memory,
            },
            "semaphore permit handle table capacity exhausted",
        ) {
            drop(rejected);
            return Err((st, msg));
        }
        Ok(permit_id)
    }

    pub fn semaphore_permit_release(&self, permit_id: u64) -> BridgeResult<()> {
        if self.permits.remove(&permit_id).is_some() {
            Ok(())
        } else {
            Err((MandrillStatus::NotFound, "semaphore permit not found"))
        }
    }

    pub fn semaphore_add_permits(&self, id: u64, count: usize) -> BridgeResult<()> {
        let n = NonZeroUsize::new(count)
            .ok_or((MandrillStatus::InvalidArg, "add_permits count must be > 0"))?;
        self.semaphores
            .get_with(&id, |entry| {
                entry
                    .sem
                    .add_permits_now(n)
                    .map_err(|e| (map_sem_error(e), "PreparedSemaphore add_permits failed"))
            })
            .ok_or((MandrillStatus::NotFound, "PreparedSemaphore not found"))?
    }

    pub fn semaphore_close(&self, id: u64) -> BridgeResult<bool> {
        self.semaphores
            .get_with(&id, |s| s.sem.close_now())
            .ok_or((MandrillStatus::NotFound, "PreparedSemaphore not found"))
    }

    pub fn semaphore_destroy(&self, id: u64) -> BridgeResult<()> {
        self.semaphores.remove(&id).map_or(
            Err((MandrillStatus::NotFound, "PreparedSemaphore not found")),
            |entry| {
                entry.close();
                Ok(())
            },
        )
    }

    pub fn gate_create(&self, waiters: usize) -> BridgeResult<u64> {
        let map_mem = |e| (map_memory_status(e), "PreparedGate demand refused");
        let bytes = PreparedGate::storage_bytes(waiters).map_err(map_mem)?;
        let demand = exact_payload_demand(bytes, 4, align_of::<usize>()).map_err(map_mem)?;
        let prepared = prepare_exact_region(&self.alloc, demand)?;
        let gate = PreparedGate::prepare(&prepared, CONC_REGION, waiters)
            .map_err(|e| (map_prep_sem_error(&e), "PreparedGate prepare refused"))?;
        let id = self.alloc_id();
        if let Err((st, msg, rejected)) = self.gates.try_insert_in(
            &self.alloc,
            self.handle_capacity,
            id,
            ManagedGate {
                gate,
                memory: Arc::new(prepared.seal()),
            },
            "PreparedGate handle table capacity exhausted",
        ) {
            rejected.close();
            return Err((st, msg));
        }
        Ok(id)
    }

    pub fn gate_enter(
        &self,
        rt: &MandrillRuntimeInner,
        id: u64,
        timeout_ms: u64,
    ) -> BridgeResult<u64> {
        let (acq, memory) = self
            .gates
            .get_with(&id, |entry| {
                let acq = entry
                    .gate
                    .enter()
                    .map_err(|e| (map_prep_sem_error(&e), "PreparedGate enter refused"))?;
                Ok((acq, Arc::clone(&entry.memory)))
            })
            .ok_or((MandrillStatus::NotFound, "PreparedGate not found"))??;
        let res = run_framed_with_optional_timeout(&rt.env, timeout_ms, acq)
            .map_err(|st| (st, "PreparedGate enter timed out"))?;
        let permit = res.map_err(|e| (map_sem_error(e), "PreparedGate enter failed"))?;
        self.insert_permit(permit, memory, rt.env.handle_capacity())
    }

    pub fn gate_close(&self, id: u64) -> BridgeResult<bool> {
        self.gates
            .get_with(&id, |g| g.gate.close_now())
            .ok_or((MandrillStatus::NotFound, "PreparedGate not found"))
    }

    pub fn gate_destroy(&self, id: u64) -> BridgeResult<()> {
        self.gates.remove(&id).map_or(
            Err((MandrillStatus::NotFound, "PreparedGate not found")),
            |entry| {
                entry.close();
                Ok(())
            },
        )
    }

    // -----------------------------------------------------------------------
    // 5. `PreparedPartitionedSemaphore<String>`
    // -----------------------------------------------------------------------

    pub fn part_sem_create(
        &self,
        cap_per_part: usize,
        partitions: usize,
        waiters_per_part: usize,
    ) -> BridgeResult<u64> {
        let cap = NonZeroUsize::new(cap_per_part).ok_or((
            MandrillStatus::InvalidConfig,
            "PreparedPartitionedSemaphore cap_per_part must be > 0",
        ))?;
        if partitions == 0 {
            return Err((
                MandrillStatus::InvalidConfig,
                "PreparedPartitionedSemaphore partitions must be > 0",
            ));
        }
        let map_mem = |e| (map_memory_status(e), "PreparedPartitionedSemaphore demand refused");
        let bytes =
            PreparedPartitionedSemaphore::<String>::storage_bytes(partitions, waiters_per_part)
                .map_err(map_mem)?;
        let allocs = partitions
            .checked_mul(4)
            .and_then(|n| n.checked_add(5))
            .ok_or((MandrillStatus::InvalidConfig, "partition alloc count overflow"))?;
        let panic_slots = partitions
            .checked_mul(2)
            .ok_or((MandrillStatus::InvalidConfig, "partition panic count overflow"))?;
        let pcfg = panic_config(panic_slots);
        let demand = exact_payload_demand(bytes, allocs, BASE_ALIGNMENT)
            .and_then(|d| d.checked_add(prepared_panic_pool_demand(pcfg)?))
            .and_then(|d| {
                d.checked_add(prepared_cleanup_pool_demand::<SemaphoreError>(
                    2,
                    CLEANUP_ENTRIES,
                )?)
            })
            .map_err(map_mem)?;
        let prepared = prepare_exact_region(&self.alloc, demand)?;
        let panics = PreparedPanicPool::prepare(&prepared, CONC_REGION, pcfg).map_err(map_mem)?;
        let cleanup = prepare_cleanup::<SemaphoreError>(&prepared, 2).map_err(map_mem)?;
        let sem = PreparedPartitionedSemaphore::<String>::prepare(
            &prepared,
            CONC_REGION,
            cap,
            partitions,
            waiters_per_part,
        )
        .map_err(map_mem)?;
        let id = self.alloc_id();
        if let Err((st, msg, rejected)) = self.part_sems.try_insert_in(
            &self.alloc,
            self.handle_capacity,
            id,
            ManagedPartSem {
                sem,
                panics,
                cleanup,
                memory: Arc::new(prepared.seal()),
            },
            "PreparedPartitionedSemaphore handle table capacity exhausted",
        ) {
            rejected.close();
            return Err((st, msg));
        }
        Ok(id)
    }

    pub fn part_sem_try_acquire(&self, id: u64, key: &str, count: usize) -> BridgeResult<u64> {
        let n = NonZeroUsize::new(count)
            .ok_or((MandrillStatus::InvalidArg, "permit count must be > 0"))?;
        let acquired = self
            .part_sems
            .get_with(&id, |entry| {
                let part_sem = entry.sem.partition(key.to_owned()).map_err(|(e, _)| {
                    (map_memory_status(e), "PreparedPartitionedSemaphore partition refused")
                })?;
                let opt = part_sem
                    .try_acquire_now(n)
                    .map_err(|e| (map_prep_sem_error(&e), "partition try_acquire failed"))?;
                // Drop transient `PreparedSemaphore` clone immediately so releasing the
                // permit leaves `state.is_unique() == true` for `prune_idle`.
                drop(part_sem);
                Ok(opt.map(|permit| (permit, Arc::clone(&entry.memory))))
            })
            .ok_or((MandrillStatus::NotFound, "PreparedPartitionedSemaphore not found"))??;
        acquired.map_or(Ok(0), |(permit, memory)| {
            self.insert_permit(permit, memory, self.handle_capacity)
        })
    }

    pub fn part_sem_prune_idle(&self, id: u64) -> BridgeResult<usize> {
        self.part_sems
            .get_with(&id, |entry| match entry.sem.prune_idle(&entry.panics, &entry.cleanup) {
                Ok(Exit::Success(count)) => Ok(count),
                Ok(Exit::Fail(e)) => Err((map_sem_error(e), "part_sem prune_idle failed")),
                Ok(Exit::Interrupted | Exit::Die(_) | Exit::FinalizationFailed(_)) => {
                    Err((MandrillStatus::InternalDefect, "part_sem prune_idle defect"))
                }
                Err(e) => {
                    if matches!(e, MemoryError::Busy) {
                        Err((MandrillStatus::Conflict, "part_sem prune busy"))
                    } else {
                        Err((map_memory_status(e), "part_sem prune_idle refused"))
                    }
                }
            })
            .ok_or((MandrillStatus::NotFound, "PreparedPartitionedSemaphore not found"))?
    }

    pub fn part_sem_close(&self, id: u64) -> BridgeResult<bool> {
        self.part_sems
            .get_with(&id, |entry| match entry.sem.close_now(&entry.panics, &entry.cleanup) {
                Ok(Exit::Success(first)) => Ok(first),
                Ok(Exit::Fail(e)) => Err((map_sem_error(e), "part_sem close failed")),
                Ok(Exit::Interrupted | Exit::Die(_) | Exit::FinalizationFailed(_)) => {
                    Err((MandrillStatus::InternalDefect, "part_sem close defect"))
                }
                Err(e) => {
                    if matches!(e, MemoryError::Busy) {
                        Err((MandrillStatus::Conflict, "part_sem close busy"))
                    } else {
                        Err((map_memory_status(e), "part_sem close refused"))
                    }
                }
            })
            .ok_or((MandrillStatus::NotFound, "PreparedPartitionedSemaphore not found"))?
    }

    pub fn part_sem_destroy(&self, id: u64) -> BridgeResult<()> {
        self.part_sems.remove(&id).map_or(
            Err((MandrillStatus::NotFound, "PreparedPartitionedSemaphore not found")),
            |entry| {
                entry.close();
                Ok(())
            },
        )
    }

    // -----------------------------------------------------------------------
    // 6. `PreparedDeferred<Vec<u8>, MandrillStatus>` & `PreparedLatch`
    // -----------------------------------------------------------------------

    pub fn deferred_create(&self, listeners: usize) -> BridgeResult<u64> {
        let map_mem = |e| (map_memory_status(e), "PreparedDeferred demand refused");
        let bytes = PreparedDeferred::<Vec<u8>, MandrillStatus>::storage_bytes(listeners)
            .map_err(map_mem)?;
        let demand = exact_payload_demand(bytes, 4, align_of::<usize>()).map_err(map_mem)?;
        let prepared = prepare_exact_region(&self.alloc, demand)?;
        let deferred = PreparedDeferred::prepare(&prepared, CONC_REGION, listeners)
            .map_err(map_mem)?;
        let id = self.alloc_id();
        if let Err((st, msg, rejected)) = self.deferreds.try_insert_in(
            &self.alloc,
            self.handle_capacity,
            id,
            ManagedDeferred {
                deferred,
                cached: None,
                memory: prepared.seal(),
            },
            "PreparedDeferred handle table capacity exhausted",
        ) {
            rejected.close();
            return Err((st, msg));
        }
        Ok(id)
    }

    pub fn deferred_publish(&self, id: u64, status_code: i32, bytes: Vec<u8>) -> BridgeResult<()> {
        let outcome = if status_code == MandrillStatus::Ok.as_i32() {
            Exit::Success(bytes)
        } else {
            Exit::Fail(status_from_i32(status_code))
        };
        self.deferreds
            .get_with(&id, |entry| {
                entry
                    .deferred
                    .publish_now(outcome)
                    .map_err(|_| (MandrillStatus::Conflict, "PreparedDeferred already completed"))
            })
            .ok_or((MandrillStatus::NotFound, "PreparedDeferred not found"))?
    }

    pub fn deferred_try_take(
        &self,
        id: u64,
        out_cap: usize,
    ) -> BridgeResult<DeferredTakeOutcome> {
        self.deferreds
            .get_mut_with(&id, |entry| {
                let take_owned = entry
                    .cached
                    .as_ref()
                    .is_some_and(|(_, bytes)| out_cap >= bytes.len());
                if take_owned
                    && let Some((st, owned)) = entry.cached.take()
                {
                    return Ok(DeferredTakeOutcome::Ready {
                        status_code: st,
                        bytes: owned,
                    });
                }
                if let Some((status_code, bytes)) = entry.cached.as_ref() {
                    return Ok(DeferredTakeOutcome::Ready {
                        status_code: *status_code,
                        bytes: bytes.clone(),
                    });
                }
                match entry.deferred.try_take_owned() {
                    Ok(None) => Ok(DeferredTakeOutcome::Pending),
                    Ok(Some(exit)) => {
                        let (status_code, bytes) = unpack_deferred_exit(&exit);
                        if out_cap < bytes.len() {
                            entry.cached = Some((status_code, bytes.clone()));
                        }
                        Ok(DeferredTakeOutcome::Ready { status_code, bytes })
                    }
                    Err(defect) => {
                        if defect == LibraryDefect::DeferredOutcomeConsumed {
                            Err((MandrillStatus::Closed, "PreparedDeferred already consumed"))
                        } else if defect == LibraryDefect::DeferredOutcomeShared {
                            Err((
                                MandrillStatus::Conflict,
                                "PreparedDeferred shared outcome still held",
                            ))
                        } else {
                            Err((MandrillStatus::InternalDefect, "PreparedDeferred take defect"))
                        }
                    }
                }
            })
            .ok_or((MandrillStatus::NotFound, "PreparedDeferred not found"))?
    }

    pub fn deferred_wait(
        &self,
        rt: &MandrillRuntimeInner,
        id: u64,
        timeout_ms: u64,
    ) -> BridgeResult<(i32, Vec<u8>)> {
        let (wait_fut, cloned) = self
            .deferreds
            .get_with(&id, |entry| {
                let w = entry
                    .deferred
                    .wait()
                    .map_err(|e| (map_memory_status(e), "PreparedDeferred wait refused"))?;
                let c = entry
                    .deferred
                    .try_clone()
                    .map_err(|e| (map_memory_status(e), "PreparedDeferred clone refused"))?;
                Ok((w, c))
            })
            .ok_or((MandrillStatus::NotFound, "PreparedDeferred not found"))??;
        run_framed_with_optional_timeout(&rt.env, timeout_ms, wait_fut)
            .map_err(|st| (st, "PreparedDeferred wait timed out"))?;
        let shared = cloned
            .try_share()
            .map_err(|e| match e {
                PreparedDeferredError::Memory(m) => {
                    (map_memory_status(m), "PreparedDeferred share refused")
                }
                PreparedDeferredError::Library(_) => {
                    (MandrillStatus::Closed, "PreparedDeferred already consumed")
                }
            })?
            .ok_or((MandrillStatus::InternalDefect, "PreparedDeferred pending after wait"))?;
        let out = shared
            .borrow()
            .and_then(|b| b.get().map(unpack_deferred_exit))
            .ok_or((MandrillStatus::Closed, "PreparedDeferred outcome unavailable"))?;
        drop(shared);
        Ok(out)
    }

    pub fn deferred_destroy(&self, id: u64) -> BridgeResult<()> {
        self.deferreds.remove(&id).map_or(
            Err((MandrillStatus::NotFound, "PreparedDeferred not found")),
            |entry| {
                entry.close();
                Ok(())
            },
        )
    }

    pub fn latch_create(&self, capacity: usize) -> BridgeResult<u64> {
        let map_mem = |e| (map_memory_status(e), "PreparedLatch demand refused");
        let bytes = PreparedLatch::storage_bytes(capacity).map_err(map_mem)?;
        let demand = exact_payload_demand(bytes, 4, BASE_ALIGNMENT).map_err(map_mem)?;
        let prepared = prepare_exact_region(&self.alloc, demand)?;
        let latch = PreparedLatch::prepare(&prepared, CONC_REGION, capacity).map_err(map_mem)?;
        let id = self.alloc_id();
        if let Err((st, msg, rejected)) = self.latches.try_insert_in(
            &self.alloc,
            self.handle_capacity,
            id,
            ManagedLatch {
                latch,
                memory: prepared.seal(),
            },
            "PreparedLatch handle table capacity exhausted",
        ) {
            rejected.close();
            return Err((st, msg));
        }
        Ok(id)
    }

    pub fn latch_open(&self, id: u64) -> BridgeResult<bool> {
        self.latches
            .get_with(&id, |l| l.latch.open_now())
            .ok_or((MandrillStatus::NotFound, "PreparedLatch not found"))
    }

    pub fn latch_wait(
        &self,
        rt: &MandrillRuntimeInner,
        id: u64,
        timeout_ms: u64,
    ) -> BridgeResult<()> {
        let wait_fut = self
            .latches
            .get_with(&id, |entry| {
                entry
                    .latch
                    .wait()
                    .map_err(|e| (map_memory_status(e), "PreparedLatch wait refused"))
            })
            .ok_or((MandrillStatus::NotFound, "PreparedLatch not found"))??;
        run_framed_with_optional_timeout(&rt.env, timeout_ms, wait_fut)
            .map_err(|st| (st, "PreparedLatch wait timed out"))
    }

    pub fn latch_reset(&self, id: u64) -> BridgeResult<()> {
        self.latches
            .get_mut_with(&id, |entry| {
                entry.latch.reset().map_err(|e| {
                    if matches!(e, MemoryError::Busy) {
                        (
                            MandrillStatus::Conflict,
                            "PreparedLatch reset refused while waiters remain",
                        )
                    } else {
                        (map_memory_status(e), "PreparedLatch reset refused")
                    }
                })
            })
            .ok_or((MandrillStatus::NotFound, "PreparedLatch not found"))?
    }

    pub fn latch_destroy(&self, id: u64) -> BridgeResult<()> {
        self.latches.remove(&id).map_or(
            Err((MandrillStatus::NotFound, "PreparedLatch not found")),
            |entry| {
                entry.close();
                Ok(())
            },
        )
    }

    // -----------------------------------------------------------------------
    // 7. `PreparedAtomicRef`, `PreparedSynchronizedRef`, `PreparedSubscriptionRef`
    // -----------------------------------------------------------------------

    pub fn atomic_ref_create(&self, initial: Vec<u8>) -> BridgeResult<u64> {
        let (reference, runner, sealed) = prepare_managed_atomic_ref(&self.alloc, initial)?;
        let id = self.alloc_id();
        if let Err((st, msg, rejected)) = self.atomic_refs.try_insert_in(
            &self.alloc,
            self.handle_capacity,
            id,
            ManagedAtomicRef {
                reference,
                runner,
                memory: sealed,
            },
            "PreparedAtomicRef handle table capacity exhausted",
        ) {
            rejected.close();
            return Err((st, msg));
        }
        Ok(id)
    }

    pub fn atomic_ref_get(&self, id: u64) -> BridgeResult<Vec<u8>> {
        self.atomic_refs
            .get_with(&id, |r| r.reference.get_now())
            .ok_or((MandrillStatus::NotFound, "PreparedAtomicRef not found"))
    }

    pub fn atomic_ref_set(&self, id: u64, bytes: Vec<u8>) -> BridgeResult<()> {
        self.atomic_refs
            .get_with(&id, |entry| {
                entry.reference.set_with_now(move || bytes);
            })
            .ok_or((MandrillStatus::NotFound, "PreparedAtomicRef not found"))
    }

    pub fn atomic_ref_swap(
        &self,
        rt: &MandrillRuntimeInner,
        id: u64,
        bytes: Vec<u8>,
    ) -> BridgeResult<Vec<u8>> {
        let (reference, runner) = self
            .atomic_refs
            .get_with(&id, |entry| {
                let reference = entry
                    .reference
                    .try_clone()
                    .map_err(|e| (map_memory_status(e), "PreparedAtomicRef clone refused"))?;
                Ok((reference, Arc::clone(&entry.runner)))
            })
            .ok_or((MandrillStatus::NotFound, "PreparedAtomicRef not found"))??;
        runner.swap(&rt.env, reference, bytes)
    }

    pub fn atomic_ref_destroy(&self, id: u64) -> BridgeResult<()> {
        self.atomic_refs.remove(&id).map_or(
            Err((MandrillStatus::NotFound, "PreparedAtomicRef not found")),
            |entry| {
                entry.close();
                Ok(())
            },
        )
    }

    pub fn sync_ref_create(
        &self,
        versions: usize,
        waiters: usize,
        initial: Vec<u8>,
    ) -> BridgeResult<u64> {
        if versions < 2 {
            return Err((
                MandrillStatus::InvalidConfig,
                "PreparedSynchronizedRef requires versions >= 2",
            ));
        }
        let (reference, runner, sealed) =
            prepare_managed_sync_ref(&self.alloc, versions, waiters, initial)?;
        let id = self.alloc_id();
        if let Err((st, msg, rejected)) = self.sync_refs.try_insert_in(
            &self.alloc,
            self.handle_capacity,
            id,
            ManagedSyncRef {
                reference,
                runner,
                memory: sealed,
            },
            "PreparedSynchronizedRef handle table capacity exhausted",
        ) {
            rejected.close();
            return Err((st, msg));
        }
        Ok(id)
    }

    pub fn sync_ref_read(&self, id: u64) -> BridgeResult<Vec<u8>> {
        self.sync_refs
            .get_with(&id, |entry| {
                let view = entry
                    .reference
                    .read_now()
                    .map_err(|e| (map_memory_status(e), "PreparedSynchronizedRef read refused"))?;
                let out = (*view).clone();
                drop(view);
                Ok(out)
            })
            .ok_or((MandrillStatus::NotFound, "PreparedSynchronizedRef not found"))?
    }

    pub fn sync_ref_update(
        &self,
        rt: &MandrillRuntimeInner,
        id: u64,
        bytes: Vec<u8>,
        timeout_ms: u64,
    ) -> BridgeResult<Vec<u8>> {
        let (reference, runner) = self
            .sync_refs
            .get_with(&id, |entry| {
                let reference = entry
                    .reference
                    .try_clone()
                    .map_err(|e| (map_memory_status(e), "PreparedSynchronizedRef clone refused"))?;
                Ok((reference, Arc::clone(&entry.runner)))
            })
            .ok_or((MandrillStatus::NotFound, "PreparedSynchronizedRef not found"))??;
        runner.update(&rt.env, reference, bytes, timeout_ms)
    }

    pub fn sync_ref_destroy(&self, id: u64) -> BridgeResult<()> {
        self.sync_refs.remove(&id).map_or(
            Err((MandrillStatus::NotFound, "PreparedSynchronizedRef not found")),
            |entry| {
                entry.close();
                Ok(())
            },
        )
    }

    pub fn sub_ref_create(
        &self,
        capacity: usize,
        overflow_raw: u32,
        subscribers: usize,
        initial: Vec<u8>,
    ) -> BridgeResult<u64> {
        let cap = NonZeroUsize::new(capacity).ok_or((
            MandrillStatus::InvalidConfig,
            "PreparedSubscriptionRef capacity must be > 0",
        ))?;
        if subscribers == 0 {
            return Err((
                MandrillStatus::InvalidConfig,
                "PreparedSubscriptionRef subscribers must be > 0",
            ));
        }
        let overflow = parse_pubsub_overflow(overflow_raw)?;
        let (reference, cleanup, cancel, runner, sealed) =
            prepare_managed_sub_ref(&self.alloc, cap, overflow, subscribers, initial)?;
        let id = self.alloc_id();
        if let Err((st, msg, rejected)) = self.sub_refs.try_insert_in(
            &self.alloc,
            self.handle_capacity,
            id,
            ManagedSubRef {
                reference,
                cleanup,
                cancel,
                runner,
                memory: Arc::new(sealed),
            },
            "PreparedSubscriptionRef handle table capacity exhausted",
        ) {
            rejected.close();
            return Err((st, msg));
        }
        Ok(id)
    }

    pub fn sub_ref_read(&self, rt: &MandrillRuntimeInner, id: u64) -> BridgeResult<Vec<u8>> {
        let (reference, runner) = self
            .sub_refs
            .get_with(&id, |entry| {
                let reference = entry
                    .reference
                    .try_clone()
                    .map_err(|e| (map_memory_status(e), "PreparedSubscriptionRef clone refused"))?;
                Ok((reference, Arc::clone(&entry.runner)))
            })
            .ok_or((MandrillStatus::NotFound, "PreparedSubscriptionRef not found"))??;
        runner.read(&rt.env, reference)
    }

    pub fn sub_ref_set(
        &self,
        rt: &MandrillRuntimeInner,
        id: u64,
        bytes: Vec<u8>,
        timeout_ms: u64,
    ) -> BridgeResult<(usize, usize)> {
        let (reference, cleanup, runner) = self
            .sub_refs
            .get_with(&id, |entry| {
                let reference = entry
                    .reference
                    .try_clone()
                    .map_err(|e| (map_memory_status(e), "PreparedSubscriptionRef clone refused"))?;
                let cleanup = entry.cleanup.try_clone().map_err(|e| {
                    (map_memory_status(e), "PreparedSubscriptionRef cleanup clone refused")
                })?;
                Ok((reference, cleanup, Arc::clone(&entry.runner)))
            })
            .ok_or((MandrillStatus::NotFound, "PreparedSubscriptionRef not found"))??;
        runner.set(&rt.env, reference, cleanup, bytes, timeout_ms)
    }

    pub fn sub_ref_subscribe(
        &self,
        rt: &MandrillRuntimeInner,
        id: u64,
    ) -> BridgeResult<(Vec<u8>, u64)> {
        let (bytes, sub, cancel, mem) = self
            .sub_refs
            .get_with(&id, |entry| {
                let snap = entry.reference.subscribe_now().map_err(|e| {
                    (map_prep_pubsub_error(&e), "PreparedSubscriptionRef subscribe refused")
                })?;
                let bytes = (*snap.current).clone();
                drop(snap.current);
                let cancel = entry.cancel.try_clone().map_err(|e| {
                    (map_memory_status(e), "PreparedSubscriptionRef cancel clone refused")
                })?;
                Ok((bytes, snap.changes, cancel, Arc::clone(&entry.memory)))
            })
            .ok_or((MandrillStatus::NotFound, "PreparedSubscriptionRef not found"))??;
        let sub_id = self.alloc_id();
        if let Err((st, msg, rejected)) = self.subscriptions.try_insert_in(
            &self.alloc,
            rt.env.handle_capacity(),
            sub_id,
            ManagedSubscription {
                sub,
                cancel,
                skip_lagged: false,
                pending_item: None,
                _memory: mem,
            },
            "PreparedSubscription handle table capacity exhausted",
        ) {
            rejected.close();
            return Err((st, msg));
        }
        Ok((bytes, sub_id))
    }

    pub fn sub_ref_destroy(&self, id: u64) -> BridgeResult<()> {
        self.sub_refs.remove(&id).map_or(
            Err((MandrillStatus::NotFound, "PreparedSubscriptionRef not found")),
            |entry| {
                entry.close();
                Ok(())
            },
        )
    }

    // -----------------------------------------------------------------------
    // 8. Scoped `Pool` (`PreparedPoolStorage`) & `PreparedStream`
    // -----------------------------------------------------------------------

    pub fn pool_create(
        &self,
        rt: &MandrillRuntimeInner,
        capacity: usize,
        idle_ttl_ms: u64,
    ) -> BridgeResult<u64> {
        let cap = NonZeroUsize::new(capacity)
            .ok_or((MandrillStatus::InvalidConfig, "Pool capacity must be > 0"))?;
        let waiters = capacity.saturating_mul(2).max(4);
        let lease_controls = NonZeroUsize::new(capacity.saturating_mul(8).max(16))
            .ok_or((MandrillStatus::InvalidConfig, "Pool lease_controls overflow"))?;
        let pop_calls = NonZeroUsize::MIN;
        let cleanup_outcomes = NonZeroUsize::new(capacity.saturating_mul(4).max(8))
            .ok_or((MandrillStatus::InvalidConfig, "Pool cleanup_outcomes overflow"))?;
        let (prepared_mem, scope_parts) = prepare_pool_region_and_scope(
            &self.alloc,
            cap,
            waiters,
            pop_calls,
            lease_controls,
            cleanup_outcomes,
        )?;
        let storage = PreparedPoolStorage {
            capacity: cap,
            memory: Arc::clone(&prepared_mem),
            region: CONC_REGION,
            waiters,
            lease_controls,
            population_calls: pop_calls,
            cleanup_outcomes,
            cleanup_entries: CLEANUP_ENTRIES,
            on_error: Arc::new(|e| map_prep_sem_error(&e)),
        };
        let idle_ttl = (idle_ttl_ms > 0).then(|| Duration::from_millis(idle_ttl_ms));
        let (pool_val, scope_val, close_signal, done) =
            spawn_managed_pool(rt, storage, scope_parts, idle_ttl)?;
        let id = self.alloc_id();
        if let Err((st, msg, rejected)) = self.pools.try_insert_in(
            &self.alloc,
            rt.env.handle_capacity(),
            id,
            ManagedPool {
                pool: pool_val,
                scope: scope_val,
                close_signal,
                done,
                env: Arc::clone(&rt.env),
                memory: Some(prepared_mem),
            },
            "Pool handle table capacity exhausted",
        ) {
            rejected.teardown();
            return Err((st, msg));
        }
        Ok(id)
    }

    pub fn pool_acquire(&self, rt: &MandrillRuntimeInner, id: u64) -> BridgeResult<(u64, u64)> {
        let (pool_clone, scope_clone) = self
            .pools
            .get_with(&id, |entry| {
                let scope = entry
                    .scope
                    .try_clone()
                    .map_err(|e| (map_memory_status(e), "Pool scope clone refused"))?;
                Ok((entry.pool.clone(), scope))
            })
            .ok_or((MandrillStatus::NotFound, "Pool not found"))??;
        let eff: Effect<PoolLease<u64, MandrillStatus>, MandrillStatus, MandrillRuntimeEnv> =
            pool! { acquire; pool: pool_clone, scope: scope_clone, };
        let exit = rt
            .env
            .block_on_framed(&eff)
            .map_err(|e| (map_memory_status(e), "Pool acquire frames refused"))?;
        let lease = match exit {
            Exit::Success(l) => l,
            Exit::Fail(st) => return Err((st, "Pool acquire failed")),
            Exit::Interrupted => return Err((MandrillStatus::Cancelled, "Pool acquire interrupted")),
            Exit::Die(d) => return Err((map_defect_status(&d), "Pool acquire defect")),
            Exit::FinalizationFailed(_) => {
                rt.env.otel_emit_borrowed(
                    LogLevel::Error,
                    "effect::scope",
                    "scope.cleanup_failed",
                    &[
                        ("op", SinkFieldValue::Str("pool_acquire")),
                        ("resource_id", SinkFieldValue::I64(u64_to_i64_sat(id))),
                    ],
                );
                return Err((MandrillStatus::InternalDefect, "Pool acquire finalization failed"));
            }
        };
        let token = lease
            .with(|v| *v)
            .map_err(|d| (map_defect_status(&d), "Pool lease inspection failed"))?;
        let lease_id = self.alloc_id();
        if let Err((st, msg, rejected)) = self.pool_leases.try_insert_in(
            &self.alloc,
            rt.env.handle_capacity(),
            lease_id,
            ManagedPoolLease { pool_id: id, lease },
            "PoolLease handle table capacity exhausted",
        ) {
            let release_eff: Effect<PoolEndStatus, MandrillStatus, MandrillRuntimeEnv> =
                pool! { release; lease: rejected.lease, };
            let _ = rt.env.block_on_framed(&release_eff);
            return Err((st, msg));
        }
        Ok((lease_id, token))
    }

    pub fn pool_lease_release(
        &self,
        rt: &MandrillRuntimeInner,
        lease_id: u64,
    ) -> BridgeResult<()> {
        let removed = self
            .pool_leases
            .remove(&lease_id)
            .ok_or((MandrillStatus::NotFound, "PoolLease not found"))?;
        let eff: Effect<PoolEndStatus, MandrillStatus, MandrillRuntimeEnv> =
            pool! { release; lease: removed.lease, };
        map_pool_end_exit(
            rt.env
                .block_on_framed(&eff)
                .map_err(|e| (map_memory_status(e), "PoolLease release frames refused"))?,
            "PoolLease release",
        )
    }

    pub fn pool_lease_discard(
        &self,
        rt: &MandrillRuntimeInner,
        lease_id: u64,
    ) -> BridgeResult<()> {
        let removed = self
            .pool_leases
            .remove(&lease_id)
            .ok_or((MandrillStatus::NotFound, "PoolLease not found"))?;
        let eff: Effect<PoolEndStatus, MandrillStatus, MandrillRuntimeEnv> =
            removed.lease.discard();
        map_pool_end_exit(
            rt.env
                .block_on_framed(&eff)
                .map_err(|e| (map_memory_status(e), "PoolLease discard frames refused"))?,
            "PoolLease discard",
        )
    }

    pub fn pool_shutdown(&self, rt: &MandrillRuntimeInner, id: u64) -> BridgeResult<()> {
        let pool_clone = self
            .pools
            .get_with(&id, |p| p.pool.clone())
            .ok_or((MandrillStatus::NotFound, "Pool not found"))?;
        let eff: Effect<PoolEndStatus, MandrillStatus, MandrillRuntimeEnv> = pool_clone.shutdown();
        map_pool_end_exit(
            rt.env
                .block_on_framed(&eff)
                .map_err(|e| (map_memory_status(e), "Pool shutdown frames refused"))?,
            "Pool shutdown",
        )
    }

    pub fn pool_destroy(&self, id: u64) -> BridgeResult<()> {
        loop {
            let mut matching = [0u64; 32];
            let mut count = 0usize;
            self.pool_leases.with_entries(|entries| {
                for (lease_id, lease) in entries {
                    if lease.pool_id == id
                        && let Some(slot) = matching.get_mut(count)
                    {
                        *slot = *lease_id;
                        count += 1;
                        if count == matching.len() {
                            break;
                        }
                    }
                }
            });
            if count == 0 {
                break;
            }
            for lease_id in matching.iter().take(count) {
                let _ = self.pool_leases.remove(lease_id);
            }
        }
        self.pools.remove(&id).map_or(
            Err((MandrillStatus::NotFound, "Pool not found")),
            |entry| {
                entry.teardown();
                Ok(())
            },
        )
    }

    /// Exercise real `PreparedChunkPool`, `PreparedStream::from_iterable`,
    /// `PreparedStream::rechunk`, and `PreparedFoldPool` (`PreparedStream::fold`)
    /// inside a sealed regional `Memory` via framed `Effect` execution.
    pub fn stream_rechunk_and_fold(
        rt: &MandrillRuntimeInner,
        chunks: &[&[u8]],
        batch_size: usize,
    ) -> BridgeResult<Vec<u8>> {
        let dst_items = NonZeroUsize::new(batch_size)
            .ok_or((MandrillStatus::InvalidConfig, "stream batch_size must be > 0"))?;
        let max_src = chunks.iter().map(|c| c.len()).max().unwrap_or(1).max(1);
        let src_items = NonZeroUsize::new(max_src)
            .ok_or((MandrillStatus::InvalidConfig, "invalid source chunk size"))?;
        let batches = NonZeroUsize::MIN.saturating_add(1);
        let map_mem = |e| (map_memory_status(e), "PreparedStream memory plan refused");
        let d_src = exact_payload_demand(
            PreparedChunkPool::<u8>::storage_bytes(batches, src_items).map_err(map_mem)?,
            3,
            BASE_ALIGNMENT,
        )
        .map_err(map_mem)?;
        let d_dst = exact_payload_demand(
            PreparedChunkPool::<u8>::storage_bytes(batches, dst_items).map_err(map_mem)?,
            3,
            BASE_ALIGNMENT,
        )
        .map_err(map_mem)?;
        let d_fold = exact_payload_demand(
            PreparedFoldPool::<Vec<u8>>::storage_bytes(1).map_err(map_mem)?,
            1,
            BASE_ALIGNMENT,
        )
        .map_err(map_mem)?;
        let total_demand = d_src
            .checked_add(d_dst)
            .and_then(|d| d.checked_add(d_fold))
            .map_err(map_mem)?;
        let prepared = prepare_exact_region(&rt.effect_concurrency.alloc, total_demand)?;
        let source_pool =
            PreparedChunkPool::<u8>::prepare(&prepared, CONC_REGION, batches, src_items)
                .map_err(map_mem)?;
        let rechunk_pool =
            PreparedChunkPool::<u8>::prepare(&prepared, CONC_REGION, batches, dst_items)
                .map_err(map_mem)?;
        let fold_pool =
            PreparedFoldPool::<Vec<u8>>::prepare(&prepared, CONC_REGION, 1).map_err(map_mem)?;
        let sealed = prepared.seal();

        let total_bytes: usize = chunks.iter().map(|c| c.len()).sum();
        let mut flat = Vec::with_capacity(total_bytes);
        for chunk in chunks {
            flat.extend_from_slice(chunk);
        }
        let prog = build_stream_fold_effect(flat, source_pool, rechunk_pool, fold_pool);
        let exit = rt
            .env
            .block_on_framed(&prog)
            .map_err(|e| (map_memory_status(e), "PreparedStream run_frames refused"))?;
        sealed.close();
        drop(sealed);
        match exit {
            Exit::Success(out) => Ok(out),
            Exit::Fail(st) => Err((st, "PreparedStream rechunk/fold failed")),
            Exit::Interrupted => Err((MandrillStatus::Cancelled, "PreparedStream interrupted")),
            Exit::Die(d) => Err((map_defect_status(&d), "PreparedStream defect")),
            Exit::FinalizationFailed(_) => {
                Err((MandrillStatus::InternalDefect, "PreparedStream finalization failed"))
            }
        }
    }
}

// ===========================================================================
// Focused Construction Helpers (Keeping Every Function Concise < 90 Lines)
// ===========================================================================

fn unpack_deferred_exit(exit: &Exit<Vec<u8>, MandrillStatus>) -> (i32, Vec<u8>) {
    match exit {
        Exit::Success(bytes) => (MandrillStatus::Ok.as_i32(), bytes.clone()),
        Exit::Fail(st) => (st.as_i32(), Vec::new()),
        Exit::Interrupted => (MandrillStatus::Cancelled.as_i32(), Vec::new()),
        Exit::Die(d) => (map_defect_status(d).as_i32(), Vec::new()),
        Exit::FinalizationFailed(_) => (MandrillStatus::InternalDefect.as_i32(), Vec::new()),
    }
}

fn map_pool_end_exit(
    exit: Exit<PoolEndStatus, MandrillStatus>,
    label: &'static str,
) -> BridgeResult<()> {
    match exit {
        Exit::Success(PoolEndStatus::Clean) => Ok(()),
        Exit::Success(PoolEndStatus::Failed) | Exit::FinalizationFailed(_) => {
            Err((MandrillStatus::InternalDefect, label))
        }
        Exit::Fail(st) => Err((st, label)),
        Exit::Interrupted => Err((MandrillStatus::Cancelled, label)),
        Exit::Die(d) => Err((map_defect_status(&d), label)),
    }
}

fn build_stream_fold_effect(
    input: Vec<u8>,
    source_pool: PreparedChunkPool<u8>,
    rechunk_pool: PreparedChunkPool<u8>,
    fold_pool: PreparedFoldPool<Vec<u8>>,
) -> Effect<Vec<u8>, MandrillStatus, MandrillRuntimeEnv> {
    effect_try_future! {
        once;
        body: move |_cancel| async move {
            let src = stream! {
                iterable_prepared;
                iterable: input.into_iter(),
                memory: source_pool,
                on_capacity: map_memory_status,
            };
            let mut rechunked = stream! {
                rechunk;
                stream: src,
                memory: rechunk_pool,
                on_capacity: map_memory_status,
            };
            let folded = sink! {
                fold_prepared;
                stream: &mut rechunked,
                memory: &fold_pool,
                initial: Vec::<u8>::new,
                step: |acc: &mut Vec<u8>, b: u8| {
                    acc.push(b);
                    Ok(())
                },
                on_capacity: map_memory_status,
            }
            .await;
            match folded {
                Exit::Success(val) => Ok(val.value().clone()),
                Exit::Fail(st) => Err(st),
                Exit::Interrupted => Err(MandrillStatus::Cancelled),
                Exit::Die(d) => Err(map_defect_status(&d)),
                Exit::FinalizationFailed(_) => Err(MandrillStatus::InternalDefect),
            }
        },
        on_error: core::convert::identity,
    }
}

fn validate_callback_pubsub_spec(
    spec: CallbackPubSubCreateSpec,
) -> BridgeResult<(CallbackPubSubOptions, PubSubOptions, PreparedPubSubCapacity)> {
    let cap = NonZeroUsize::new(spec.capacity).ok_or((
        MandrillStatus::InvalidConfig,
        "PreparedCallbackPubSub capacity must be > 0",
    ))?;
    if spec.subscribers == 0 {
        return Err((
            MandrillStatus::InvalidConfig,
            "PreparedCallbackPubSub subscribers must be > 0",
        ));
    }
    let overflow = match spec.overflow_raw {
        0 => CallbackOverflow::DropNewest,
        1 => CallbackOverflow::DropOldest,
        _ => return Err((MandrillStatus::InvalidConfig, "invalid CallbackOverflow discriminant")),
    };
    let contention = match spec.contention_raw {
        0 => CallbackContention::DropNewest,
        1 => CallbackContention::Reject,
        _ => return Err((MandrillStatus::InvalidConfig, "invalid CallbackContention discriminant")),
    };
    let replay = parse_replay(spec.replay_len);
    let pubsub_opts = PubSubOptions {
        capacity: cap,
        overflow: match overflow {
            CallbackOverflow::DropNewest => PubSubOverflow::DropNewest,
            CallbackOverflow::DropOldest => PubSubOverflow::DropOldest,
        },
        replay,
    };
    pubsub_opts
        .validate()
        .map_err(|e| (map_pubsub_error(e), "invalid CallbackPubSub replay policy"))?;
    let payloads = spec
        .subscribers
        .checked_mul(spec.capacity)
        .and_then(|n| n.checked_add(spec.replay_len))
        .and_then(|n| n.checked_add(4))
        .ok_or((MandrillStatus::InvalidConfig, "CallbackPubSub payload overflow"))?;
    let phys = PreparedPubSubCapacity {
        payloads,
        publishers: 2,
        subscribers: spec.subscribers,
        takers_per_subscriber: 2,
    };
    let cb_opts = CallbackPubSubOptions {
        capacity: cap,
        overflow,
        replay,
        contention,
    };
    Ok((cb_opts, pubsub_opts, phys))
}

struct ConcretePubSubRunner<F, D: effect::__private::prepared_graph::Description>(
    effect::__private::prepared_graph::PreparedGraph<F, D>,
);

impl<F, D> PubSubPublishRunner for ConcretePubSubRunner<F, D>
where
    F: Fn() -> D + Send + Sync + 'static,
    D: effect::__private::prepared_graph::Description<
            Value = (usize, usize),
            Error = MandrillStatus,
            Env = PubSubPublishEnv,
        >,
{
    fn publish(
        &self,
        env: &Arc<MandrillRuntimeEnv>,
        hub: PreparedPubSub<Vec<u8>>,
        cleanup: PreparedCleanupConfig<MandrillStatus>,
        payload: Vec<u8>,
        timeout_ms: u64,
    ) -> BridgeResult<(usize, usize)> {
        let run_env = Arc::new(PubSubPublishEnv {
            hub,
            cleanup,
            payload,
        });
        let inv = effect_prepare! {
            admit;
            run: &self.0,
            environment: run_env,
        }
        .map_err(|e| (map_memory_status(e), "PreparedPubSub publish admission refused"))?;
        let output = run_framed_with_optional_timeout(
            env,
            timeout_ms,
            effect_prepare! { run; invocation: inv, },
        )
        .map_err(|st| (st, "PreparedPubSub publish timed out"))?;
        let leased = output
            .map(|exit| extract_graph_exit(exit, "PreparedPubSub publish failed"))
            .map_err(|_| {
                (MandrillStatus::InternalDefect, "PreparedPubSub output consumer conflict")
            })?;
        *leased
    }

    fn close(&self) {
        self.0.close();
    }
}

struct GraphDemandInfo {
    record_payload: Bytes,
    frames_per_run: usize,
    frame_layout: Layout,
    panic_sites: usize,
    cleanup_sites: usize,
}

fn compute_pubsub_region_demand(
    options: PubSubOptions,
    phys: PreparedPubSubCapacity,
    retain_current: bool,
    gd: &GraphDemandInfo,
) -> BridgeResult<(PartitionDemand, usize, usize, usize)> {
    let map_mem = |e| (map_memory_status(e), "PreparedPubSub plan demand refused");
    let cap = phys.publishers;
    let ps_d = PreparedPubSub::<Vec<u8>>::demand(options, phys, retain_current)
        .map_err(|e| (map_prep_pubsub_error(&e), "PreparedPubSub demand refused"))?;
    let ps_allocs = pubsub_region_allocs(phys.publishers, phys.subscribers).map_err(map_mem)?;
    let panic_slots = gd.panic_sites.saturating_mul(cap).saturating_add(cap);
    let cleanup_count = gd.cleanup_sites.saturating_add(1).saturating_mul(cap);
    let listeners = phys.subscribers.saturating_mul(2).saturating_add(2);
    let pcfg = panic_config(panic_slots);
    let demand = exact_payload_demand(ps_d.region_bytes, ps_allocs, BASE_ALIGNMENT)
        .and_then(|d| {
            d.checked_add(graph_demand_for(
                gd.record_payload,
                gd.frames_per_run,
                gd.frame_layout,
                cap,
            )?)
        })
        .and_then(|d| d.checked_add(prepared_panic_pool_demand(pcfg)?))
        .and_then(|d| {
            d.checked_add(prepared_cleanup_pool_demand::<MandrillStatus>(
                cleanup_count,
                CLEANUP_ENTRIES,
            )?)
        })
        .and_then(|d| d.checked_add(cancel_demand(listeners)?))
        .map_err(map_mem)?;
    Ok((demand, panic_slots, cleanup_count, listeners))
}

type ManagedPubSubBundle = (
    PreparedPubSub<Vec<u8>>,
    PreparedCleanupConfig<MandrillStatus>,
    PreparedCancellation,
    Arc<dyn PubSubPublishRunner>,
    Memory<'static>,
);

fn prepare_managed_pubsub(
    alloc: &RegionAllocator<'static>,
    options: PubSubOptions,
    phys: PreparedPubSubCapacity,
    retain_current: bool,
) -> BridgeResult<ManagedPubSubBundle> {
    let plan = effect_prepare! {
        graph;
        program: effect! {
            let report = effect_future! {
                prepared_pubsub_publish;
                channel |env: &PubSubPublishEnv| { &env.hub },
                cleanup |env: &PubSubPublishEnv| { &env.cleanup },
                on_capacity |e: MemoryError| { map_memory_status(e) },
                on_error |e: PreparedPubSubError| { map_prep_pubsub_error(&e) },
                body |env: &PubSubPublishEnv| { env.payload.clone() },
            }?;
            (report.delivered, report.dropped)
        },
        contract: DynamicRunContract::GeneratedGraph {
            clock_ticks: 0,
            contexts: 1,
            listeners: 2,
            bridges: 0,
        },
    };
    let map_mem = |e| (map_memory_status(e), "PreparedPubSub prepare refused");
    let cap = phys.publishers;
    let gd = plan.demand(cap).map_err(map_mem)?;
    let info = GraphDemandInfo {
        record_payload: gd.record_payload,
        frames_per_run: gd.frames_per_run,
        frame_layout: gd.frame_layout,
        panic_sites: gd.panic_sites,
        cleanup_sites: gd.cleanup_sites,
    };
    let (demand, panic_slots, cleanup_count, listeners) =
        compute_pubsub_region_demand(options, phys, retain_current, &info)?;
    let prepared = prepare_exact_region(alloc, demand)?;
    let panics = PreparedPanicPool::prepare(&prepared, CONC_REGION, panic_config(panic_slots))
        .map_err(map_mem)?;
    let cleanup = prepare_cleanup::<MandrillStatus>(&prepared, cleanup_count).map_err(map_mem)?;
    let cancel =
        PreparedCancellation::prepare(&prepared, CONC_REGION, 1, listeners).map_err(map_mem)?;
    let hub = PreparedPubSub::prepare(&prepared, CONC_REGION, options, phys, retain_current, &panics)
        .map_err(|e| (map_prep_pubsub_error(&e), "PreparedPubSub prepare refused"))?;
    let frames = prepared
        .frames(CONC_REGION, gd.frames_per_run.saturating_mul(cap), gd.frame_layout)
        .map_err(map_mem)?;
    let run = effect_prepare! {
        prepare;
        plan: plan
            .with_cleanup(cleanup.try_clone().map_err(map_mem)?)
            .with_panic_diagnostics(panics),
        memory: prepared,
        region: CONC_REGION,
        capacity: cap,
        frames: frames,
    }
    .map_err(map_mem)?;
    Ok((hub, cleanup, cancel, Arc::new(ConcretePubSubRunner(run)), prepared.seal()))
}

struct ConcreteAtomicSwapRunner<F, D: effect::__private::prepared_graph::Description>(
    effect::__private::prepared_graph::PreparedGraph<F, D>,
);

impl<F, D> AtomicSwapRunner for ConcreteAtomicSwapRunner<F, D>
where
    F: Fn() -> D + Send + Sync + 'static,
    D: effect::__private::prepared_graph::Description<
            Value = Vec<u8>,
            Error = MandrillStatus,
            Env = AtomicSwapEnv,
        >,
{
    fn swap(
        &self,
        env: &Arc<MandrillRuntimeEnv>,
        reference: PreparedAtomicRef<Vec<u8>>,
        next: Vec<u8>,
    ) -> BridgeResult<Vec<u8>> {
        let run_env = Arc::new(AtomicSwapEnv { reference, next });
        let inv = effect_prepare! {
            admit;
            run: &self.0,
            environment: run_env,
        }
        .map_err(|e| (map_memory_status(e), "PreparedAtomicRef swap admission refused"))?;
        let output = run_framed_with_optional_timeout(
            env,
            u64::from(env.policy.teardown_drain_timeout_ms),
            effect_prepare! { run; invocation: inv, },
        )
        .map_err(|st| (st, "PreparedAtomicRef swap stalled"))?;
        let leased = output
            .map(|exit| extract_graph_exit(exit, "PreparedAtomicRef swap failed"))
            .map_err(|_| {
                (MandrillStatus::InternalDefect, "PreparedAtomicRef output consumer conflict")
            })?;
        leased.clone()
    }

    fn close(&self) {
        self.0.close();
    }
}

type ManagedAtomicRefBundle = (
    PreparedAtomicRef<Vec<u8>>,
    Arc<dyn AtomicSwapRunner>,
    Memory<'static>,
);

fn prepare_managed_atomic_ref(
    alloc: &RegionAllocator<'static>,
    initial: Vec<u8>,
) -> BridgeResult<ManagedAtomicRefBundle> {
    let plan = effect_prepare! {
        graph;
        program: effect! {
            let next = service! {
                env |env: &AtomicSwapEnv| { env.next.clone() },
            }?;
            let prev = effect_ref! {
                prepared_modify;
                reference |env: &AtomicSwapEnv| { &env.reference },
                modify |current: &Vec<u8>| { (current.clone(), next) },
            }?;
            prev
        },
        contract: DynamicRunContract::GeneratedGraph {
            clock_ticks: 0,
            contexts: 1,
            listeners: 2,
            bridges: 0,
        },
    };
    let map_mem = |e| (map_memory_status(e), "PreparedAtomicRef demand refused");
    let gd = plan.demand(1).map_err(map_mem)?;
    let pcfg = panic_config(gd.panic_sites.max(1));
    let ref_bytes = PreparedAtomicRef::<Vec<u8>>::storage_bytes().map_err(map_mem)?;
    let demand = exact_payload_demand(ref_bytes, 1, BASE_ALIGNMENT)
        .and_then(|d| {
            d.checked_add(graph_demand_for(gd.record_payload, gd.frames_per_run, gd.frame_layout, 1)?)
        })
        .and_then(|d| d.checked_add(prepared_panic_pool_demand(pcfg)?))
        .and_then(|d| {
            d.checked_add(prepared_cleanup_pool_demand::<MandrillStatus>(
                gd.cleanup_sites.max(1),
                CLEANUP_ENTRIES,
            )?)
        })
        .map_err(map_mem)?;
    let prepared = prepare_exact_region(alloc, demand)?;
    let panics = PreparedPanicPool::prepare(&prepared, CONC_REGION, pcfg).map_err(map_mem)?;
    let cleanup =
        prepare_cleanup::<MandrillStatus>(&prepared, gd.cleanup_sites.max(1)).map_err(map_mem)?;
    let reference = PreparedAtomicRef::prepare(&prepared, CONC_REGION, initial)
        .map_err(|(e, _)| (map_memory_status(e), "PreparedAtomicRef prepare refused"))?;
    let frames = prepared
        .frames(CONC_REGION, gd.frames_per_run, gd.frame_layout)
        .map_err(map_mem)?;
    let run = effect_prepare! {
        prepare;
        plan: plan.with_cleanup(cleanup).with_panic_diagnostics(panics),
        memory: prepared,
        region: CONC_REGION,
        capacity: 1,
        frames: frames,
    }
    .map_err(map_mem)?;
    Ok((reference, Arc::new(ConcreteAtomicSwapRunner(run)), prepared.seal()))
}

struct ConcreteSyncRefRunner<F, D: effect::__private::prepared_graph::Description>(
    effect::__private::prepared_graph::PreparedGraph<F, D>,
);

impl<F, D> SyncRefUpdateRunner for ConcreteSyncRefRunner<F, D>
where
    F: Fn() -> D + Send + Sync + 'static,
    D: effect::__private::prepared_graph::Description<
            Value = Vec<u8>,
            Error = MandrillStatus,
            Env = SyncRefUpdateEnv,
        >,
{
    fn update(
        &self,
        env: &Arc<MandrillRuntimeEnv>,
        reference: PreparedSynchronizedRef<Vec<u8>>,
        next: Vec<u8>,
        timeout_ms: u64,
    ) -> BridgeResult<Vec<u8>> {
        let run_env = Arc::new(SyncRefUpdateEnv { reference, next });
        let inv = effect_prepare! {
            admit;
            run: &self.0,
            environment: run_env,
        }
        .map_err(|e| (map_memory_status(e), "PreparedSynchronizedRef update admission refused"))?;
        let output = run_framed_with_optional_timeout(
            env,
            timeout_ms,
            effect_prepare! { run; invocation: inv, },
        )
        .map_err(|st| (st, "PreparedSynchronizedRef update timed out"))?;
        let leased = output
            .map(|exit| extract_graph_exit(exit, "PreparedSynchronizedRef update failed"))
            .map_err(|_| {
                (
                    MandrillStatus::InternalDefect,
                    "PreparedSynchronizedRef output consumer conflict",
                )
            })?;
        leased.clone()
    }

    fn close(&self) {
        self.0.close();
    }
}

fn compute_sync_ref_demand(
    versions: usize,
    waiters: usize,
    gd: &GraphDemandInfo,
) -> BridgeResult<(PartitionDemand, usize, usize)> {
    let map_mem = |e| (map_memory_status(e), "PreparedSynchronizedRef demand refused");
    let sd = PreparedSynchronizedRef::<Vec<u8>>::demand(versions, waiters).map_err(map_mem)?;
    let panic_slots = gd.panic_sites.saturating_add(sd.diagnostics_per_update).max(4);
    let cleanup_count = gd.cleanup_sites.saturating_add(sd.cleanup_buffers_per_update).max(2);
    let demand = exact_payload_demand(sd.region_bytes, 6, BASE_ALIGNMENT)
        .and_then(|d| {
            d.checked_add(graph_demand_for(gd.record_payload, gd.frames_per_run, gd.frame_layout, 1)?)
        })
        .and_then(|d| d.checked_add(prepared_panic_pool_demand(panic_config(panic_slots))?))
        .and_then(|d| {
            d.checked_add(prepared_cleanup_pool_demand::<MandrillStatus>(
                cleanup_count,
                CLEANUP_ENTRIES,
            )?)
        })
        .map_err(map_mem)?;
    Ok((demand, panic_slots, cleanup_count))
}

type ManagedSyncRefBundle = (
    PreparedSynchronizedRef<Vec<u8>>,
    Arc<dyn SyncRefUpdateRunner>,
    Memory<'static>,
);

fn prepare_managed_sync_ref(
    alloc: &RegionAllocator<'static>,
    versions: usize,
    waiters: usize,
    initial: Vec<u8>,
) -> BridgeResult<ManagedSyncRefBundle> {
    let plan = effect_prepare! {
        graph;
        program: effect! {
            let next = service! {
                env |env: &SyncRefUpdateEnv| { env.next.clone() },
            }?;
            let prev = effect_ref! {
                prepared_synchronized_pure;
                reference |env: &SyncRefUpdateEnv| { &env.reference },
                modify |current: PreparedPayloadView<Vec<u8>>| { ((*current).clone(), next) },
                on_error |e: PreparedSemaphoreError| { map_prep_sem_error(&e) },
            }?;
            prev
        },
        contract: DynamicRunContract::GeneratedGraph {
            clock_ticks: 0,
            contexts: 2,
            listeners: 4,
            bridges: 0,
        },
    };
    let map_mem = |e| (map_memory_status(e), "PreparedSynchronizedRef prepare refused");
    let gd = plan.demand(1).map_err(map_mem)?;
    let info = GraphDemandInfo {
        record_payload: gd.record_payload,
        frames_per_run: gd.frames_per_run,
        frame_layout: gd.frame_layout,
        panic_sites: gd.panic_sites,
        cleanup_sites: gd.cleanup_sites,
    };
    let (demand, panic_slots, cleanup_count) = compute_sync_ref_demand(versions, waiters, &info)?;
    let prepared = prepare_exact_region(alloc, demand)?;
    let panics = PreparedPanicPool::prepare(&prepared, CONC_REGION, panic_config(panic_slots))
        .map_err(map_mem)?;
    let cleanup = prepare_cleanup::<MandrillStatus>(&prepared, cleanup_count).map_err(map_mem)?;
    let reference = PreparedSynchronizedRef::prepare(
        &prepared,
        CONC_REGION,
        versions,
        waiters,
        &panics,
        initial,
    )
    .map_err(|(e, _)| (map_prep_sem_error(&e), "PreparedSynchronizedRef prepare refused"))?;
    let frames = prepared
        .frames(CONC_REGION, gd.frames_per_run, gd.frame_layout)
        .map_err(map_mem)?;
    let run = effect_prepare! {
        prepare;
        plan: plan.with_cleanup(cleanup).with_panic_diagnostics(panics),
        memory: prepared,
        region: CONC_REGION,
        capacity: 1,
        frames: frames,
    }
    .map_err(map_mem)?;
    Ok((reference, Arc::new(ConcreteSyncRefRunner(run)), prepared.seal()))
}

struct ConcreteSubRefRunner<FR, DR, FS, DS>
where
    DR: effect::__private::prepared_graph::Description,
    DS: effect::__private::prepared_graph::Description,
{
    read: effect::__private::prepared_graph::PreparedGraph<FR, DR>,
    set: effect::__private::prepared_graph::PreparedGraph<FS, DS>,
}

impl<FR, DR, FS, DS> SubRefOpsRunner for ConcreteSubRefRunner<FR, DR, FS, DS>
where
    FR: Fn() -> DR + Send + Sync + 'static,
    DR: effect::__private::prepared_graph::Description<
            Value = Vec<u8>,
            Error = MandrillStatus,
            Env = SubRefReadEnv,
        >,
    FS: Fn() -> DS + Send + Sync + 'static,
    DS: effect::__private::prepared_graph::Description<
            Value = (usize, usize),
            Error = MandrillStatus,
            Env = SubRefSetEnv,
        >,
{
    fn read(
        &self,
        env: &Arc<MandrillRuntimeEnv>,
        reference: PreparedSubscriptionRef<Vec<u8>>,
    ) -> BridgeResult<Vec<u8>> {
        let inv = effect_prepare! {
            admit;
            run: &self.read,
            environment: Arc::new(SubRefReadEnv { reference }),
        }
        .map_err(|e| (map_memory_status(e), "PreparedSubscriptionRef read refused"))?;
        let output = run_framed_with_optional_timeout(
            env,
            u64::from(env.policy.teardown_drain_timeout_ms),
            effect_prepare! { run; invocation: inv, },
        )
        .map_err(|st| (st, "PreparedSubscriptionRef read stalled"))?;
        let leased = output
            .map(|exit| extract_graph_exit(exit, "PreparedSubscriptionRef read failed"))
            .map_err(|_| {
                (MandrillStatus::InternalDefect, "PreparedSubscriptionRef read output conflict")
            })?;
        leased.clone()
    }

    fn set(
        &self,
        env: &Arc<MandrillRuntimeEnv>,
        reference: PreparedSubscriptionRef<Vec<u8>>,
        cleanup: PreparedCleanupConfig<MandrillStatus>,
        next: Vec<u8>,
        timeout_ms: u64,
    ) -> BridgeResult<(usize, usize)> {
        let inv = effect_prepare! {
            admit;
            run: &self.set,
            environment: Arc::new(SubRefSetEnv {
                reference,
                cleanup,
                next,
            }),
        }
        .map_err(|e| (map_memory_status(e), "PreparedSubscriptionRef set refused"))?;
        let output = run_framed_with_optional_timeout(
            env,
            timeout_ms,
            effect_prepare! { run; invocation: inv, },
        )
        .map_err(|st| (st, "PreparedSubscriptionRef set timed out"))?;
        let leased = output
            .map(|exit| extract_graph_exit(exit, "PreparedSubscriptionRef set failed"))
            .map_err(|_| {
                (MandrillStatus::InternalDefect, "PreparedSubscriptionRef set output conflict")
            })?;
        *leased
    }

    fn close(&self) {
        self.read.close();
        self.set.close();
    }
}

struct SubRefPlanSpec {
    cap: NonZeroUsize,
    overflow: PubSubOverflow,
    phys: PreparedPubSubCapacity,
    panic_slots: usize,
    cleanup_count: usize,
    listeners: usize,
}

fn sub_ref_region_demand(
    spec: &SubRefPlanSpec,
    [d0, d1]: [PartitionDemand; 2],
) -> BridgeResult<PartitionDemand> {
    let map_mem = |e| (map_memory_status(e), "PreparedSubscriptionRef demand refused");
    let srd = PreparedSubscriptionRef::<Vec<u8>>::demand(spec.cap, spec.overflow, spec.phys)
        .map_err(|e| (map_prep_pubsub_error(&e), "PreparedSubscriptionRef demand refused"))?;
    let sr_allocs =
        pubsub_region_allocs(spec.phys.publishers, spec.phys.subscribers).map_err(map_mem)?;
    let pcfg = panic_config(spec.panic_slots);
    exact_payload_demand(srd.region_bytes, sr_allocs, BASE_ALIGNMENT)
        .and_then(|d| d.checked_add(d0))
        .and_then(|d| d.checked_add(d1))
        .and_then(|d| d.checked_add(prepared_panic_pool_demand(pcfg)?))
        .and_then(|d| {
            d.checked_add(prepared_cleanup_pool_demand::<MandrillStatus>(
                spec.cleanup_count,
                CLEANUP_ENTRIES,
            )?)
        })
        .and_then(|d| d.checked_add(cancel_demand(spec.listeners)?))
        .map_err(map_mem)
}

fn prepare_sub_ref_graphs<FR, DR, FS, DS>(
    prepared: &PreparedMemory<'static>,
    panics: PreparedPanicPool,
    cleanup: &PreparedCleanupConfig<MandrillStatus>,
    plans: (
        effect::__private::prepared_graph::PreparedGraphPlan<FR, DR>,
        effect::__private::prepared_graph::PreparedGraphPlan<FS, DS>,
    ),
    layouts: [(usize, Layout); 2],
) -> BridgeResult<Arc<dyn SubRefOpsRunner>>
where
    FR: Fn() -> DR + Send + Sync + 'static,
    DR: effect::__private::prepared_graph::Description<
            Value = Vec<u8>,
            Error = MandrillStatus,
            Env = SubRefReadEnv,
        >,
    FS: Fn() -> DS + Send + Sync + 'static,
    DS: effect::__private::prepared_graph::Description<
            Value = (usize, usize),
            Error = MandrillStatus,
            Env = SubRefSetEnv,
        >,
{
    let map_mem = |e| (map_memory_status(e), "PreparedSubscriptionRef graph prepare refused");
    let (read_plan, set_plan) = plans;
    let [(read_count, read_layout), (set_count, set_layout)] = layouts;
    let read_run = effect_prepare! {
        prepare;
        plan: read_plan
            .with_cleanup(cleanup.try_clone().map_err(map_mem)?)
            .with_panic_diagnostics(panics.try_clone().map_err(map_mem)?),
        memory: prepared,
        region: CONC_REGION,
        capacity: 1,
        frames: prepared.frames(CONC_REGION, read_count, read_layout).map_err(map_mem)?,
    }
    .map_err(map_mem)?;
    let set_run = effect_prepare! {
        prepare;
        plan: set_plan
            .with_cleanup(cleanup.try_clone().map_err(map_mem)?)
            .with_panic_diagnostics(panics),
        memory: prepared,
        region: CONC_REGION,
        capacity: 1,
        frames: prepared.frames(CONC_REGION, set_count, set_layout).map_err(map_mem)?,
    }
    .map_err(map_mem)?;
    Ok(Arc::new(ConcreteSubRefRunner {
        read: read_run,
        set: set_run,
    }))
}

fn sub_ref_capacity(
    cap: NonZeroUsize,
    subscribers: usize,
) -> BridgeResult<PreparedPubSubCapacity> {
    let payloads = subscribers
        .checked_mul(cap.get())
        .and_then(|n| n.checked_add(4))
        .ok_or((MandrillStatus::InvalidConfig, "PreparedSubscriptionRef payload overflow"))?;
    Ok(PreparedPubSubCapacity {
        payloads,
        publishers: 2,
        subscribers,
        takers_per_subscriber: 2,
    })
}

type SubRefCoreBundle = (
    PreparedMemory<'static>,
    PreparedPanicPool,
    PreparedCleanupConfig<MandrillStatus>,
    PreparedCancellation,
    PreparedSubscriptionRef<Vec<u8>>,
);

type SubRefSpecAndDemands = (SubRefPlanSpec, [PartitionDemand; 2], [(usize, Layout); 2]);

type ManagedSubRefBundle = (
    PreparedSubscriptionRef<Vec<u8>>,
    PreparedCleanupConfig<MandrillStatus>,
    PreparedCancellation,
    Arc<dyn SubRefOpsRunner>,
    Memory<'static>,
);

fn prepare_sub_ref_core(
    alloc: &RegionAllocator<'static>,
    spec: &SubRefPlanSpec,
    g_demands: [PartitionDemand; 2],
    initial: Vec<u8>,
) -> BridgeResult<SubRefCoreBundle> {
    let map_mem = |e| (map_memory_status(e), "PreparedSubscriptionRef prepare refused");
    let prepared = prepare_exact_region(alloc, sub_ref_region_demand(spec, g_demands)?)?;
    let panics = PreparedPanicPool::prepare(&prepared, CONC_REGION, panic_config(spec.panic_slots))
        .map_err(map_mem)?;
    let cleanup = prepare_cleanup::<MandrillStatus>(&prepared, spec.cleanup_count).map_err(map_mem)?;
    let cancel = PreparedCancellation::prepare(&prepared, CONC_REGION, 1, spec.listeners)
        .map_err(map_mem)?;
    let reference = PreparedSubscriptionRef::prepare(
        &prepared,
        CONC_REGION,
        spec.cap,
        spec.overflow,
        spec.phys,
        &panics,
        initial,
    )
    .map_err(|(e, _)| (map_prep_pubsub_error(&e), "PreparedSubscriptionRef prepare refused"))?;
    Ok((prepared, panics, cleanup, cancel, reference))
}

fn build_sub_ref_spec_and_demands(
    cap: NonZeroUsize,
    overflow: PubSubOverflow,
    subscribers: usize,
    demands: &[GraphDemandInfo; 2],
) -> BridgeResult<SubRefSpecAndDemands> {
    let map_mem = |e| (map_memory_status(e), "PreparedSubscriptionRef demand refused");
    let [dr, ds] = demands;
    let phys = sub_ref_capacity(cap, subscribers)?;
    let spec = SubRefPlanSpec {
        cap,
        overflow,
        phys,
        panic_slots: dr.panic_sites + ds.panic_sites + phys.publishers,
        cleanup_count: (dr.cleanup_sites + ds.cleanup_sites + phys.publishers).max(4),
        listeners: subscribers.saturating_mul(2).saturating_add(2),
    };
    let g_demands = [
        graph_demand_for(dr.record_payload, dr.frames_per_run, dr.frame_layout, 1)
            .map_err(map_mem)?,
        graph_demand_for(ds.record_payload, ds.frames_per_run, ds.frame_layout, 1)
            .map_err(map_mem)?,
    ];
    let layouts = [
        (dr.frames_per_run, dr.frame_layout),
        (ds.frames_per_run, ds.frame_layout),
    ];
    Ok((spec, g_demands, layouts))
}

fn to_graph_demand_info<F, D>(
    plan: &effect::__private::prepared_graph::PreparedGraphPlan<F, D>,
    capacity: usize,
) -> BridgeResult<GraphDemandInfo>
where
    D: effect::__private::prepared_graph::Description,
    F: Fn() -> D + Send + Sync + 'static,
{
    let gd = plan
        .demand(capacity)
        .map_err(|e| (map_memory_status(e), "prepared graph demand refused"))?;
    Ok(GraphDemandInfo {
        record_payload: gd.record_payload,
        frames_per_run: gd.frames_per_run,
        frame_layout: gd.frame_layout,
        panic_sites: gd.panic_sites,
        cleanup_sites: gd.cleanup_sites,
    })
}

fn prepare_managed_sub_ref(
    alloc: &RegionAllocator<'static>,
    cap: NonZeroUsize,
    overflow: PubSubOverflow,
    subscribers: usize,
    initial: Vec<u8>,
) -> BridgeResult<ManagedSubRefBundle> {
    let contract = DynamicRunContract::GeneratedGraph {
        clock_ticks: 0,
        contexts: 1,
        listeners: 2,
        bridges: 0,
    };
    let read_plan = effect_prepare! {
        graph;
        program: effect! {
            let view = effect_ref! {
                prepared_subscription_read;
                reference |env: &SubRefReadEnv| { &env.reference },
                on_error |e: PreparedPubSubError| { map_prep_pubsub_error(&e) },
            }?;
            (*view).clone()
        },
        contract: contract,
    };
    let set_plan = effect_prepare! {
        graph;
        program: effect! {
            let report = effect_future! {
                prepared_subscription_set;
                reference |env: &SubRefSetEnv| { &env.reference },
                cleanup |env: &SubRefSetEnv| { &env.cleanup },
                on_capacity |e: MemoryError| { map_memory_status(e) },
                on_error |e: PreparedPubSubError| { map_prep_pubsub_error(&e) },
                body |env: &SubRefSetEnv| { env.next.clone() },
            }?;
            (report.delivered, report.dropped)
        },
        contract: contract,
    };
    let raw_demands = [
        to_graph_demand_info(&read_plan, 1)?,
        to_graph_demand_info(&set_plan, 1)?,
    ];
    let (spec, g_demands, layouts) =
        build_sub_ref_spec_and_demands(cap, overflow, subscribers, &raw_demands)?;
    let (prepared, panics, cleanup, cancel, reference) =
        prepare_sub_ref_core(alloc, &spec, g_demands, initial)?;
    let runner =
        prepare_sub_ref_graphs(&prepared, panics, &cleanup, (read_plan, set_plan), layouts)?;
    Ok((reference, cleanup, cancel, runner, prepared.seal()))
}

const POOL_SCOPE_LIMITS: PreparedScopeLimits = PreparedScopeLimits {
    finalizers: 8,
    segments: 0,
};

const POOL_SCOPE_PANIC_CFG: PreparedPanicConfig = PreparedPanicConfig {
    slots: 8,
    bytes_per_message: Bytes::new(PANIC_MSG_BYTES),
    overflow: PanicMessageOverflow::Utf8Prefix,
};

struct PoolScopeParts {
    construction: EffectConstruction<MandrillRuntimeEnv, MandrillStatus>,
    scope_owner: PreparedScopeOwner<MandrillStatus>,
    run_frames: RunFrames,
}

fn prepare_pool_region_and_scope(
    alloc: &RegionAllocator<'static>,
    capacity: NonZeroUsize,
    waiters: usize,
    pop_calls: NonZeroUsize,
    lease_controls: NonZeroUsize,
    cleanup_outcomes: NonZeroUsize,
) -> BridgeResult<(Arc<PreparedMemory<'static>>, PoolScopeParts)> {
    let map_mem = |e| (map_memory_status(e), "Pool PreparedPoolStorage demand refused");
    let payload = Pool::<u64, MandrillStatus>::prepared_storage_bytes(
        capacity,
        waiters,
        pop_calls,
        lease_controls,
        cleanup_outcomes,
        CLEANUP_ENTRIES,
    )
    .map_err(map_mem)?;
    let cap = capacity.get();
    let nodes = cap.saturating_add(waiters).saturating_add(2);
    let allocs = 24_usize
        .saturating_add(cleanup_outcomes.get().saturating_mul(2))
        .saturating_add(nodes.saturating_mul(3))
        .saturating_add(cap.saturating_mul(8))
        .saturating_add(lease_controls.get().saturating_mul(2))
        .saturating_add(pop_calls.get().saturating_mul(3));
    let pool_demand = exact_payload_demand(payload, allocs, BASE_ALIGNMENT).map_err(map_mem)?;
    let base_layout = Layout::from_size_align(4096, 64)
        .map_err(|_| (MandrillStatus::InvalidConfig, "invalid pool scope frame layout"))?;
    let layout = layout_envelope(&[base_layout, run_frames_work_layout().map_err(map_mem)?])
        .map_err(map_mem)?;
    let scope_demand = POOL_SCOPE_LIMITS
        .pool_demand::<MandrillStatus>(1)
        .map_err(map_mem)?;
    let total_demand = pool_demand
        .checked_add(frame_pool_demand(16, layout).map_err(map_mem)?)
        .and_then(|d| d.checked_add(frame_pool_demand(16, layout)?))
        .and_then(|d| d.checked_add(run_frames_demand(64, layout, 16, layout, 8, 8, 16, 4)?))
        .and_then(|d| d.checked_add(prepared_cleanup_pool_demand::<MandrillStatus>(16, 8)?))
        .and_then(|d| d.checked_add(prepared_panic_pool_demand(POOL_SCOPE_PANIC_CFG)?))
        .and_then(|d| {
            d.checked_add(exact_payload_demand(
                scope_demand.storage_payload,
                scope_demand.allocation_requests,
                BASE_ALIGNMENT,
            )?)
        })
        .map_err(map_mem)?;
    let mem = Arc::new(prepare_exact_region(alloc, total_demand)?);
    let parts = prepare_pool_scope_parts(&mem, layout)?;
    Ok((mem, parts))
}

fn prepare_pool_scope_parts(
    mem: &PreparedMemory<'static>,
    layout: Layout,
) -> BridgeResult<PoolScopeParts> {
    let map_mem = |e| (map_memory_status(e), "Pool scope preparation refused");
    let recipes = mem.frames(CONC_REGION, 16, layout).map_err(map_mem)?;
    let run_frames = RunFrames::new(
        mem.frames(CONC_REGION, 64, layout).map_err(map_mem)?,
        mem.frames(CONC_REGION, 16, layout).map_err(map_mem)?,
    )
    .and_then(|rf| rf.with_cancellation(mem, CONC_REGION, 8, 8))
    .and_then(|rf| {
        rf.with_child_cancellation_groups(
            mem,
            CONC_REGION,
            16,
            8,
            NonZeroUsize::MIN.saturating_add(3),
            NonZeroUsize::MIN.saturating_add(15),
        )
    })
    .map_err(map_mem)?;
    let cleanup = PreparedCleanupConfig::new(
        PreparedCleanupPool::<MandrillStatus>::prepare(mem, CONC_REGION, 16, 8).map_err(map_mem)?,
        mem.frames(
            CONC_REGION,
            16,
            PreparedCleanupPool::<MandrillStatus>::frame_layout(),
        )
        .map_err(map_mem)?,
    );
    let panics =
        PreparedPanicPool::prepare(mem, CONC_REGION, POOL_SCOPE_PANIC_CFG).map_err(map_mem)?;
    let scope_owner = effect_scope! {
        prepare;
        memory: mem,
        metadata: CONC_REGION,
        limits: POOL_SCOPE_LIMITS,
        callbacks: mem.frames(CONC_REGION, 16, layout).map_err(map_mem)?,
        cleanup: cleanup,
        panic_diagnostics: panics,
    }
    .map_err(map_mem)?;
    let construction = effect! {
        construction;
        pool: &recipes,
        on_capacity: map_memory_status,
    }
    .map_err(map_mem)?;
    Ok(PoolScopeParts {
        construction,
        scope_owner,
        run_frames,
    })
}

fn pool_dispose_entry(_val: u64) -> Effect<(), MandrillStatus, MandrillRuntimeEnv> {
    effect_sync! { body: || (), }
}

struct PoolScopeArgs {
    storage: PreparedPoolStorage<MandrillStatus>,
    construction: EffectConstruction<MandrillRuntimeEnv, MandrillStatus>,
    scope_owner: PreparedScopeOwner<MandrillStatus>,
    idle_ttl: Option<Duration>,
    ready_ok: Deferred<(Pool<u64, MandrillStatus>, Scope<MandrillStatus>), MandrillStatus>,
    close_wait: Cancellation,
    env_for_task: Arc<MandrillRuntimeEnv>,
}

fn build_pool_scope_effect(
    args: PoolScopeArgs,
) -> BridgeResult<Effect<(), MandrillStatus, MandrillRuntimeEnv>> {
    let PoolScopeArgs {
        storage,
        construction,
        scope_owner,
        idle_ttl,
        ready_ok,
        close_wait,
        env_for_task,
    } = args;
    let next_token = Arc::new(AtomicU64::new(1));
    effect_scope! {
        prepared;
        owner: scope_owner,
        body: move |prepared_scope| {
            let scope = match effect_scope! {
                from_prepared;
                scope: prepared_scope,
                storage: &construction,
            } {
                Ok(s) => s,
                Err(mem) => return effect_fail! { error: map_memory_status(mem) },
            };
            let scope_for_pool = match scope.try_clone() {
                Ok(s) => s,
                Err(mem) => return effect_fail! { error: map_memory_status(mem) },
            };
            let scope_for_caller = match scope.try_clone() {
                Ok(s) => s,
                Err(mem) => return effect_fail! { error: map_memory_status(mem) },
            };
            let create_eff: Effect<u64, MandrillStatus, MandrillRuntimeEnv> = effect_sync! {
                body: move || next_token.fetch_add(1, Ordering::Relaxed),
            };
            let open_pool_eff = pool! {
                scope: scope_for_pool,
                memory: storage,
                idle_ttl: idle_ttl,
                create: create_eff,
                validate: |_val: &u64| effect_sync! { body: || true, },
                dispose: pool_dispose_entry,
            };
            let cw_outer = close_wait.try_clone().ok();
            effect! {
                bind;
                program: open_pool_eff,
                body: move |created| {
                    let ready_inner = ready_ok.clone();
                    let env_inner = Arc::clone(&env_for_task);
                    let caller_scope = scope_for_caller.try_clone();
                    let cw = cw_outer.as_ref().and_then(|c| c.try_clone().ok());
                    effect_future! {
                        once;
                        body: move |cancel| async move {
                            match caller_scope {
                                Ok(sc) => {
                                    let _ = env_inner.complete_deferred_now(
                                        &ready_inner,
                                        Exit::Success((created, sc)),
                                    );
                                }
                                Err(mem) => {
                                    let _ = env_inner.complete_deferred_now(
                                        &ready_inner,
                                        Exit::Fail(map_memory_status(mem)),
                                    );
                                    return;
                                }
                            }
                            if let Some(sig) = cw {
                                let _ = race_futures(cancel.cancelled(), sig.cancelled()).await;
                            } else {
                                let _ = cancel.cancelled().await;
                            }
                        },
                    }
                },
            }
        },
    }
    .map_err(|e| (map_memory_status(e), "Pool scope admission refused"))
}

type SpawnedPoolBundle = (
    Pool<u64, MandrillStatus>,
    Scope<MandrillStatus>,
    Cancellation,
    Deferred<(), ()>,
);

fn spawn_managed_pool(
    rt: &MandrillRuntimeInner,
    storage: PreparedPoolStorage<MandrillStatus>,
    scope_parts: PoolScopeParts,
    idle_ttl: Option<Duration>,
) -> BridgeResult<SpawnedPoolBundle> {
    type DoneDrop = (Arc<MandrillRuntimeEnv>, Deferred<(), ()>);
    let ready = Deferred::<(Pool<u64, MandrillStatus>, Scope<MandrillStatus>), MandrillStatus>::new();
    let ready_err = ready.clone();
    let done = Deferred::<(), ()>::new();
    let done_task = done.clone();
    let close_signal = Cancellation::try_new()
        .map_err(|e| (map_memory_status(e), "Pool close Cancellation refused"))?;
    let close_wait = close_signal
        .try_clone()
        .map_err(|e| (map_memory_status(e), "Pool close Cancellation clone refused"))?;
    let task_frames = scope_parts.run_frames;
    let scope_prog = build_pool_scope_effect(PoolScopeArgs {
        storage,
        construction: scope_parts.construction,
        scope_owner: scope_parts.scope_owner,
        idle_ttl,
        ready_ok: ready.clone(),
        close_wait,
        env_for_task: Arc::clone(&rt.env),
    })?;
    let env_run = Arc::clone(&rt.env);
    let env_for_err = Arc::clone(&rt.env);
    let env_for_done = Arc::clone(&rt.env);
    let finish_fn: fn(DoneDrop) = |(env, d)| {
        let _ = env.complete_deferred_now(&d, Exit::Success(()));
    };
    let (trace_hi, trace_lo, span_id) = crate::otel::call_trace_triplet();
    let inflight = crate::event_ring::InFlightGuard::begin_actor(
        Arc::clone(&rt.env),
        crate::event_ring::InFlightMeta {
            op_id: rt.env.next_actor_op_id(),
            subsystem: "effect",
            label: "pool_actor",
            resource_id: 0,
            trace_id_hi: trace_hi,
            trace_id_lo: trace_lo,
            span_id,
        },
    );
    rt.env.spawn_tracked_task(async move {
        let _inflight = inflight;
        let _done_guard = effect_drop_guard! {
            value: (env_for_done, done_task),
            cleanup: finish_fn,
        };
        let exit = effect! {
            run_with_frames;
            program: scope_prog,
            environment: env_run,
            frames: task_frames,
        }
        .await;
        let err_st = match exit {
            Exit::Fail(st) => st,
            Exit::Interrupted => MandrillStatus::Cancelled,
            Exit::Die(d) => map_defect_status(&d),
            Exit::FinalizationFailed(_) => {
                env_for_err.otel_emit_borrowed(
                    LogLevel::Error,
                    "effect::scope",
                    "scope.cleanup_failed",
                    &[
                        ("op", SinkFieldValue::Str("pool_scope_exit")),
                        ("resource_id", SinkFieldValue::I64(0)),
                    ],
                );
                MandrillStatus::Closed
            }
            Exit::Success(()) => MandrillStatus::Closed,
        };
        let _ = env_for_err.complete_deferred_now(&ready_err, Exit::Fail(err_st));
    });
    await_managed_pool_ready(rt, &ready, close_signal, done)
}

type PoolReadyEffect = Effect<
    Exit<(Pool<u64, MandrillStatus>, Scope<MandrillStatus>), MandrillStatus>,
    MandrillStatus,
    MandrillRuntimeEnv,
>;

fn await_managed_pool_ready(
    rt: &MandrillRuntimeInner,
    ready: &Deferred<(Pool<u64, MandrillStatus>, Scope<MandrillStatus>), MandrillStatus>,
    close_signal: Cancellation,
    done: Deferred<(), ()>,
) -> BridgeResult<SpawnedPoolBundle> {
    let wait_cancel = rt
        .env
        .cancellation
        .try_clone()
        .map_err(|e| (map_memory_status(e), "Pool ready wait Cancellation refused"))?;
    let sleep = rt
        .env
        .prepared_clock
        .reserve_sleep(Duration::from_millis(u64::from(
            rt.env.policy.teardown_drain_timeout_ms,
        )))
        .map_err(|e| (map_clock_err(&e), "Pool ready timeout sleep refused"))?;
    let env_wait = Arc::clone(&rt.env);
    let ready_wait = ready.clone();
    let ready_eff: PoolReadyEffect = effect_try_future! {
        once;
        body: move |cancel| async move {
            await_with_prepared_timeout(
                env_wait.await_deferred(&ready_wait, wait_cancel),
                sleep,
                cancel,
            )
            .await
        },
        on_error: core::convert::identity,
    };
    let ready_exit = rt.run_sync_effect(&ready_eff, "Pool creation timed out")?;
    match ready_exit {
        Exit::Success((p, s)) => Ok((p, s, close_signal, done)),
        Exit::Fail(st) => Err((st, "Pool creation failed")),
        Exit::Interrupted => Err((MandrillStatus::Cancelled, "Pool creation cancelled")),
        Exit::Die(d) => Err((map_defect_status(&d), "Pool creation defect")),
        Exit::FinalizationFailed(_) => {
            Err((MandrillStatus::InternalDefect, "Pool creation finalization failed"))
        }
    }
}
