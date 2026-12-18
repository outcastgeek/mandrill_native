//! Regional active span table, regional `OtelContextPool`, and framed Effect-native
//! `crates/effect_otel` execution driver.
//!
//! - Every Mojo span enters and exits through `crates/effect_otel::Otel::span_in`
//!   (`otel! { storage: ..., ... }`) backed by regional `RunFrames` (`effect! { run_with_frames; ... }`),
//!   regional `EffectConstruction` (`recipe_frames`), `PreparedUnitFuture` (zero `Box::pin`),
//!   `PreparedOneshotPool`, `otel! { current_context; storage: ..., }`, and
//!   `Mutex<FixedIndex<NonZeroU64, _>>`.
//! - Synchronous blocking waits use `effect::prepared_provider::PreparedParker` sized strictly from
//!   consumer's `COtelCapacity::parker_slots`.
//! - Detached `OtelContext` handles are backed by `OtelContextPool` (`SlotPool` + `FixedIndex` in
//!   `REGION_CARRIERS`), eliminating `Box<OtelContext>` across the entire bridge.
//! - Live span mutations (`attribute`, `event`, `status`, `link`) and correlated logs compose
//!   framed `Effect<(), NativeError, R>` programs via `otel! { ...; storage: ... }` and
//!   `Otel::{status_in, link_in, use_span_in, use_providers_in}`.

use crate::abi::{
    COtelSpanContext, OTEL_ERR_NO_ACTIVE_SPAN, OTEL_ERR_PROVIDER_CLOSED, saturating_u32,
};
use crate::demand::REQUIRED_ALIGN;
use core::alloc::Layout;
use core::future::Future;
use core::mem::{DropGuard, align_of};
use core::num::{NonZeroU64, NonZeroUsize};
use core::pin::Pin;
use core::task::{Context, Poll, Waker};
use core::time::Duration;
use effect::memory::{
    Bytes, FixedIndex, FramePool, MemoryError, PreparedMemory, PreparedUnitFuture, RegionId,
    RunFrames, SharedSlot, SlotLease, SlotPool,
};
use effect::prepared_provider::PreparedParker;
use effect::{
    Annotations, Cancellation, CleanupFailure, CleanupFailures, Clock, ClockError, ClockFuture,
    ClockTick, Defect, Effect, EffectConstruction, Exit, Finalization, LogLevel,
    PreparedOneshotPool, PreparedReceiver, PreparedSender, PrimaryOutcome, SharedAnnotations,
    SpanId, SpanOutcome, TraceContext, Tracer,
};
use effect_otel::{
    HasOtel, KeyValue, Link, NativeError, Otel, OtelBackend, OtelContext, SpanKind, Status, otel,
};
use mojo_effect_bridge::abi::BridgeStatus;
use mojo_effect_bridge::allocator::{allocation_charge, word_allocation_overhead};
use opentelemetry::baggage::BaggageExt;
use std::sync::atomic::{AtomicI32, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::Instant;

/// Lock a mutex while recovering cleanly if a prior holder panicked.
fn lock_mutex<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    match mutex.lock() {
        Ok(guard) => guard,
        Err(poison) => poison.into_inner(),
    }
}

/// Work frames held per live active span (`Otel::span_in` + optional `with_trace_context` + gate).
const RUN_WORK_FRAMES_PER_SPAN: usize = 20;
/// Transient peak work frames per concurrent span startup, lifecycle op, or signal/log Effect.
const RUN_WORK_FRAMES_PER_OP: usize = 32;
/// Exact peak cleanup frames per concurrent uninterruptible lifecycle op (`PreparedOwnedProviders::start`
/// / `close` inside `cleanup = true` protected context): `prepare_native` (`start` [1] +
/// `InstrumentationReservation` [`entry`, `restore`, `invoke`, `tag`: 4] = 5 frames) +
/// `dispatch_stored` (`action` [1] + `FutureReservation` [`pending`, `completion`: 2] +
/// `Completion` [1] = 4 frames) = 9 frames.
const RUN_CLEANUP_FRAMES_PER_OP: usize = 9;
/// Exact `EffectConstruction` recipe frames held per live span (`gate_effect` + `Otel::span_in` +
/// `with_span_with_storage` + `with_prepared_poll_instrumentation` + live hook + optional trace + `current_context`).
const RECIPES_PER_SPAN: usize = 8;
/// Exact peak `EffectConstruction` recipe frames per concurrent signal/log Effect
/// (`use_providers_in` (3) + `log_in` (1) + `envelope_in` (5) + outer `bind` + `with_trace_context` (2)).
const RECIPES_PER_SIGNAL_OP: usize = 11;
/// Cancellation listeners per run and per linked child cancellation for blocking/lifecycle runs.
const CANCELLATION_LISTENERS_PER_RUN: usize = 2;
/// Upper poll bound for synchronous in-process `Otel::span_in` gate startup settlement.
const MAX_SYNC_SETTLE_POLLS: usize = 256;

/// Compute exact worst-case regional charge for a `SlotPool<T>` of `count` slots.
fn slot_pool_region_bytes<T>(count: usize) -> Result<Bytes, MemoryError> {
    let size = SlotPool::<T>::storage_bytes(count)?.get();
    let align = align_of::<T>().max(align_of::<usize>());
    let layout = Layout::from_size_align(size, align).map_err(|_| MemoryError::InvalidLayout)?;
    allocation_charge(layout)
}

/// Compute exact worst-case regional charge for a `FramePool` of `count` frames with `frame_layout`.
pub(crate) fn frame_pool_region_bytes(
    count: usize,
    frame_layout: Layout,
) -> Result<Bytes, MemoryError> {
    let total_payload = FramePool::storage_bytes(count, frame_layout)?.get();
    let frames_payload = frame_layout
        .size()
        .checked_mul(count)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let cells_size = total_payload
        .checked_sub(frames_payload)
        .ok_or(MemoryError::InvalidLayout)?;
    let cells_layout = Layout::from_size_align(cells_size, align_of::<usize>())
        .map_err(|_| MemoryError::InvalidLayout)?;
    allocation_charge(cells_layout)?
        .checked_add(allocation_charge(frame_layout)?.checked_mul(count)?)
}

/// Synchronous retirement callback clearing an `OtelContext` slot before returning it to `SlotPool`.
fn retire_otel_context(slot: SharedSlot<'static, OtelContext>) {
    if let Some(mut lease) = slot.into_last() {
        *lease = OtelContext::default();
    }
}

/// Type alias for the `effect::effect_drop_guard!`-managed shared regional `OtelContext` slot.
type RetiringContextSlot =
    DropGuard<SharedSlot<'static, OtelContext>, fn(SharedSlot<'static, OtelContext>)>;

/// Shared regional `OtelContext` owner backed by `effect::effect_drop_guard!` (ZERO `Box`/`Arc`).
pub struct SharedContextGuard(RetiringContextSlot);

impl SharedContextGuard {
    /// Wrap a published `SharedSlot<'static, OtelContext>` in a drop-clearing guard.
    #[must_use]
    fn new(slot: SharedSlot<'static, OtelContext>) -> Self {
        Self(effect::effect_drop_guard! {
            value: slot,
            cleanup: retire_otel_context as fn(SharedSlot<'static, OtelContext>),
        })
    }

    /// Borrow the stable pointer to the regional `OtelContext` stored inside `SlotPool`.
    #[must_use]
    pub fn as_ptr(&self) -> *const OtelContext {
        let slot: &SharedSlot<'static, OtelContext> = &self.0;
        core::ptr::from_ref::<OtelContext>(slot)
    }
}

/// Bounded regional pool of live detached `OtelContext` handles hosted inside `REGION_CARRIERS`.
///
/// Replaces global-heap `Box<OtelContext>` across all `effect_otel_context_*`,
/// `effect_otel_span_current_context`, `effect_otel_propagation_extract`, and ASGI projections.
pub struct OtelContextPool {
    slots: SlotPool<'static, OtelContext>,
    live: Mutex<FixedIndex<'static, usize, SharedContextGuard>>,
}

impl OtelContextPool {
    /// Exact worst-case regional backing bytes inside `REGION_CARRIERS` for `slots` contexts.
    ///
    /// # Errors
    /// Returns `MemoryError::InvalidLayout` or `MemoryError::ArithmeticOverflow` on overflow.
    pub fn region_bytes(slots: NonZeroUsize) -> Result<Bytes, MemoryError> {
        let count = slots.get();
        let slot_slab = slot_pool_region_bytes::<OtelContext>(count)?;
        let index_layout = Layout::array::<(usize, SharedContextGuard)>(count)
            .map_err(|_| MemoryError::InvalidLayout)?;
        slot_slab.checked_add(allocation_charge(index_layout)?)
    }

    /// Prepare `slots` regional `OtelContext` backing cells and index entries inside `region`.
    ///
    /// # Errors
    /// Propagates `MemoryError` if `region` cannot fund the slot pool or index.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        slots: NonZeroUsize,
    ) -> Result<Self, MemoryError> {
        let count = slots.get();
        let pool = memory.slots(region, count, |_| Ok(OtelContext::default()))?;
        let live = FixedIndex::prepare(memory.allocator(region)?, count)?;
        Ok(Self {
            slots: pool,
            live: Mutex::new(live),
        })
    }

    /// Checkout one regional `SharedContextGuard` directly (used by `OtelAsgiHook` scope projection).
    ///
    /// # Errors
    /// Returns `MemoryError::NoSlot` if all consumer-configured `context_slots` are occupied.
    pub fn checkout_shared(&self, ctx: OtelContext) -> Result<SharedContextGuard, MemoryError> {
        let mut lease = self.slots.try_checkout()?;
        *lease = ctx;
        Ok(SharedContextGuard::new(lease.share()))
    }

    /// Allocate one regional `OtelContext` and retain it in the live C-ABI table until
    /// `remove_raw` or `clear_all` is invoked.
    ///
    /// # Errors
    /// Returns `MemoryError::NoSlot` if all consumer-configured `context_slots` are occupied.
    pub fn insert_raw(&self, ctx: OtelContext) -> Result<*mut OtelContext, MemoryError> {
        let guard = self.checkout_shared(ctx)?;
        let ptr = guard.as_ptr().cast_mut();
        let key = ptr as usize;
        let inserted = lock_mutex(&self.live).insert(key, guard);
        match inserted {
            Ok(previous) => {
                drop(previous);
                Ok(ptr)
            }
            Err((_, rejected)) => {
                drop(rejected);
                Err(MemoryError::NoSlot)
            }
        }
    }

    /// Remove and retire a regional `OtelContext` handle previously returned by `insert_raw`.
    pub fn remove_raw(&self, ptr: *mut OtelContext) {
        if ptr.is_null() {
            return;
        }
        let key = ptr as usize;
        let removed = lock_mutex(&self.live).remove(&key);
        drop(removed);
    }

    /// Retire every remaining live regional `OtelContext` during bridge teardown.
    pub fn clear_all(&self) {
        lock_mutex(&self.live).clear();
    }

    /// Return the number of currently live C-ABI `OtelContext` handles in this pool.
    #[must_use]
    pub fn active_count(&self) -> usize {
        lock_mutex(&self.live).len()
    }
}

/// Pool of regional `PreparedParker` instances hosted inside `REGION_LIFECYCLE`,
/// sized strictly by consumer's `COtelCapacity::parker_slots`.
pub struct OtelParkerPool {
    parkers: SlotPool<'static, PreparedParker>,
}

impl OtelParkerPool {
    /// Exact worst-case backing bytes required inside `REGION_LIFECYCLE` for `slots` parkers.
    ///
    /// # Errors
    /// Returns layout or arithmetic overflow errors if storage cannot be represented.
    pub fn region_bytes(slots: NonZeroUsize) -> Result<Bytes, MemoryError> {
        let count = slots.get();
        let word = word_allocation_overhead()?;
        let slot_pool = slot_pool_region_bytes::<PreparedParker>(count)?;
        let wake_cells = PreparedParker::storage_bytes().checked_mul(count)?;
        slot_pool
            .checked_add(wake_cells)?
            .checked_add(word.checked_mul(count)?)
    }

    /// Prepare `slots` regional `PreparedParker` instances inside `region`.
    ///
    /// # Errors
    /// Propagates `MemoryError` if `region` cannot fund the slot pool or wake cells.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        slots: NonZeroUsize,
    ) -> Result<Self, MemoryError> {
        let parkers = memory.slots(region, slots.get(), |_| {
            PreparedParker::prepare(memory, region)
        })?;
        Ok(Self { parkers })
    }

    /// Drive `future` to completion synchronously using a regional `PreparedParker`.
    ///
    /// # Errors
    /// Returns `MemoryError::NoSlot` if all configured parker slots are concurrently occupied.
    pub fn drive<F: Future>(&self, future: F) -> Result<F::Output, MemoryError> {
        let mut parker = self.parkers.checkout()?;
        Ok(parker.drive(future))
    }

    /// Checkout a parker non-blockingly when available.
    ///
    /// # Errors
    /// Returns `MemoryError::NoSlot` if all configured parker slots are concurrently occupied.
    pub fn try_checkout(&self) -> Result<SlotLease<'static, PreparedParker>, MemoryError> {
        self.parkers.try_checkout()
    }
}

/// Monotonic clock implementing `effect::Clock` for standalone `OtelBridgeEnv`.
///
/// Provides real monotonic `now()` for `HasOtel` span timing. Because standalone
/// `effect_otel` owns no Tokio timer reactor, non-zero `sleep()` returns
/// `MemoryError::UnsupportedRunContract`.
pub struct OtelMonotonicClock {
    origin: Instant,
}

impl OtelMonotonicClock {
    /// Construct a monotonic clock anchored at the current instant.
    #[must_use]
    pub fn new() -> Self {
        Self {
            origin: Instant::now(),
        }
    }
}

impl Default for OtelMonotonicClock {
    fn default() -> Self {
        Self::new()
    }
}

impl Clock for OtelMonotonicClock {
    fn now(&self) -> Duration {
        self.origin.elapsed()
    }

    fn sleep(
        &self,
        duration: Duration,
        cancellation: Cancellation,
        _frames: Option<&FramePool<'static>>,
    ) -> Result<ClockFuture, MemoryError> {
        if cancellation.is_requested() {
            return Ok(ClockFuture::ready(Err(ClockError::Interrupted)));
        }
        if duration.is_zero() {
            return Ok(ClockFuture::ready(Ok(ClockTick::elapsed())));
        }
        Err(MemoryError::UnsupportedRunContract)
    }
}

/// Environment satisfying `HasOtel + HasTracer + HasClock` via `#[derive(effect::EffectEnvironment)]`.
#[derive(effect::EffectEnvironment)]
#[effect_environment(
    otel(get = &*self.otel),
    tracer(get = &*self.tracer),
    clock(provider = OtelMonotonicClock, get = clock),
)]
pub struct OtelBridgeEnv {
    otel: Arc<OtelBackend>,
    tracer: Arc<Tracer>,
    clock: OtelMonotonicClock,
}

impl OtelBridgeEnv {
    /// Construct a standalone `OtelBridgeEnv` over the shared `OtelBackend` and `Tracer`.
    #[must_use]
    pub fn new(otel: Arc<OtelBackend>, tracer: Arc<Tracer>) -> Self {
        Self {
            otel,
            tracer,
            clock: OtelMonotonicClock::new(),
        }
    }

    /// Borrow the underlying `OtelBackend`.
    #[must_use]
    pub fn backend(&self) -> &OtelBackend {
        &self.otel
    }
}

/// Regional oneshot endpoints handed into one `Otel::span_in` execution via a regional `SharedSlot`.
struct SpanGateEndpoints {
    started_tx: PreparedSender<(Option<SpanId>, OtelContext)>,
    finish_rx: PreparedReceiver<(SpanOutcome, bool)>,
}

/// Paused future polled synchronously inside `Otel::span_in`, communicating solely through
/// regional `PreparedOneshotPool` channels.
struct SpanGateFuture {
    finish_rx: Option<PreparedReceiver<(SpanOutcome, bool)>>,
}

impl Future for SpanGateFuture {
    type Output = Exit<(), ()>;

    fn poll(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Self::Output> {
        let this = self.get_mut();
        let Some(rx) = this.finish_rx.as_mut() else {
            return Poll::Ready(Exit::Die(Defect::static_message(
                "otel span gate missing finish channel",
            )));
        };
        match Pin::new(rx).poll(cx) {
            Poll::Pending => Poll::Pending,
            Poll::Ready(Ok((outcome, cleanup_failed))) => {
                this.finish_rx = None;
                Poll::Ready(exit_for_span_outcome(outcome, cleanup_failed))
            }
            Poll::Ready(Err(_)) => {
                this.finish_rx = None;
                Poll::Ready(Exit::Success(()))
            }
        }
    }
}

/// Map a C-ABI `SpanOutcome` and `cleanup_failed` flag into an Effect `Exit<(), ()>`.
fn exit_for_span_outcome(outcome: SpanOutcome, cleanup_failed: bool) -> Exit<(), ()> {
    if cleanup_failed {
        let primary = match outcome {
            SpanOutcome::Succeeded | SpanOutcome::Abandoned => PrimaryOutcome::Succeeded,
            SpanOutcome::Failed => PrimaryOutcome::Failed(()),
            SpanOutcome::Defected => PrimaryOutcome::Defected(Defect::static_message(
                "span defected with cleanup failure",
            )),
            SpanOutcome::Interrupted => PrimaryOutcome::WasInterrupted,
        };
        return Exit::FinalizationFailed(Finalization {
            primary,
            first: CleanupFailure::ReleaseFailure(()),
            rest: CleanupFailures::default(),
        });
    }
    match outcome {
        SpanOutcome::Succeeded | SpanOutcome::Abandoned => Exit::Success(()),
        SpanOutcome::Failed => Exit::Fail(()),
        SpanOutcome::Defected => Exit::Die(Defect::static_message("span defected")),
        SpanOutcome::Interrupted => Exit::Interrupted,
    }
}

/// Concrete regional runner future wrapping `effect! { run_with_frames; ... }` for `PreparedUnitFuture`.
async fn span_runner_future(
    program: Effect<(), (), OtelBridgeEnv>,
    env: Arc<OtelBridgeEnv>,
    frames: RunFrames,
    exit_code: SharedSlot<'static, AtomicI32>,
) {
    let exit = effect::effect! {
        run_with_frames;
        program: program,
        environment: Arc::clone(&env),
        frames: frames,
    }
    .await;
    let code = match exit {
        Exit::Die(defect) => {
            env.backend().diagnostics().record(defect);
            BridgeStatus::Defect.as_i32()
        }
        Exit::Success(()) | Exit::Fail(()) | Exit::Interrupted | Exit::FinalizationFailed(_) => {
            OTEL_ERR_NO_ACTIVE_SPAN
        }
    };
    exit_code.store(code, Ordering::Release);
}

/// Return the compile-time `Layout` of the future returned by a four-argument async function.
const fn future_layout_of<A, B, C, D, F, Fut>(_: &F) -> Layout
where
    F: FnOnce(A, B, C, D) -> Fut,
{
    Layout::new::<Fut>()
}

/// Exact compile-time `Layout` of `span_runner_future` for `PreparedUnitFuture`'s `FramePool`.
#[must_use]
const fn span_future_frame_layout() -> Layout {
    future_layout_of(&span_runner_future)
}

/// Frame layout for `OtelSpanTable`'s `RunFrames` and `recipe_frames` pools from consumer's `run_frame_size`.
fn run_frame_layout(run_frame_size: NonZeroUsize) -> Result<Layout, MemoryError> {
    Layout::from_size_align(run_frame_size.get(), REQUIRED_ALIGN)
        .map_err(|_| MemoryError::InvalidLayout)
}

/// One live Mojo span parked inside `OtelSpanTable`.
struct ActiveSpanEntry {
    effect_span_id: SpanId,
    otel_context: OtelContext,
    finish_tx: Option<PreparedSender<(SpanOutcome, bool)>>,
    future: PreparedUnitFuture,
}

/// Regional slot storing one optional live span.
struct SpanTableSlot {
    entry: Option<ActiveSpanEntry>,
}

/// Derived frame and cancellation counts for `OtelSpanTable` pools.
struct SpanTableCounts {
    run_slots: usize,
    work_count: usize,
    cleanup_count: usize,
    recipe_count: usize,
}

/// Compute exact checked frame and cancellation counts from consumer `spans` and `parker_slots`.
fn span_table_counts(
    spans: NonZeroUsize,
    parker_slots: NonZeroUsize,
) -> Result<SpanTableCounts, MemoryError> {
    let count = spans.get();
    let ops = parker_slots.get();
    let run_slots = count
        .checked_add(ops)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let work_count = count
        .checked_mul(RUN_WORK_FRAMES_PER_SPAN)
        .and_then(|v| v.checked_add(ops.checked_mul(RUN_WORK_FRAMES_PER_OP)?))
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let recipe_count = count
        .checked_mul(RECIPES_PER_SPAN)
        .and_then(|v| v.checked_add(ops.checked_mul(RECIPES_PER_SIGNAL_OP)?))
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let cleanup_count = ops
        .checked_mul(RUN_CLEANUP_FRAMES_PER_OP)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    Ok(SpanTableCounts {
        run_slots,
        work_count,
        cleanup_count,
        recipe_count,
    })
}

/// Compute exact worst-case regional backing bytes required by `OtelSpanTable` inside `REGION_SIGNALS`.
///
/// # Errors
/// Returns `MemoryError::InvalidLayout` or `MemoryError::ArithmeticOverflow` on overflow.
pub fn span_table_region_bytes(
    spans: NonZeroUsize,
    parker_slots: NonZeroUsize,
    run_frame_size: NonZeroUsize,
) -> Result<Bytes, MemoryError> {
    let count = spans.get();
    let word = word_allocation_overhead()?;
    let counts = span_table_counts(spans, parker_slots)?;

    let table_slots = slot_pool_region_bytes::<SpanTableSlot>(count)?;
    let index_layout = Layout::array::<(NonZeroU64, SlotLease<'static, SpanTableSlot>)>(count)
        .map_err(|_| MemoryError::InvalidLayout)?;
    let table_and_index = table_slots.checked_add(allocation_charge(index_layout)?)?;

    // Each `PreparedOneshotPool::prepare(count)` allocates 1 `SlotPool` + `count * 2` `Event` slabs.
    let oneshot_allocs = 1usize
        .checked_add(
            count
                .checked_mul(2)
                .ok_or(MemoryError::ArithmeticOverflow)?,
        )
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let started_bytes = PreparedOneshotPool::<(Option<SpanId>, OtelContext)>::storage_bytes(count)?
        .checked_add(word.checked_mul(oneshot_allocs)?)?;
    let finish_bytes = PreparedOneshotPool::<(SpanOutcome, bool)>::storage_bytes(count)?
        .checked_add(word.checked_mul(oneshot_allocs)?)?;

    let gate_bytes = slot_pool_region_bytes::<Mutex<Option<SpanGateEndpoints>>>(count)?;
    let exit_bytes = slot_pool_region_bytes::<AtomicI32>(count)?;
    let fut_bytes = frame_pool_region_bytes(count, span_future_frame_layout())?;

    let run_layout = run_frame_layout(run_frame_size)?;
    let recipe_bytes = frame_pool_region_bytes(counts.recipe_count, run_layout)?;
    let work_bytes = frame_pool_region_bytes(counts.work_count, run_layout)?;
    let cleanup_bytes = frame_pool_region_bytes(counts.cleanup_count, run_layout)?;
    let cancel_bytes =
        RunFrames::cancellation_partition_bytes(counts.run_slots, CANCELLATION_LISTENERS_PER_RUN)?;
    let child_cancel_bytes = RunFrames::child_cancellation_groups_partition_bytes(
        parker_slots.get(),
        CANCELLATION_LISTENERS_PER_RUN,
        parker_slots,
        NonZeroUsize::MIN,
    )?;

    table_and_index
        .checked_add(started_bytes)?
        .checked_add(finish_bytes)?
        .checked_add(gate_bytes)?
        .checked_add(exit_bytes)?
        .checked_add(fut_bytes)?
        .checked_add(recipe_bytes)?
        .checked_add(work_bytes)?
        .checked_add(cleanup_bytes)?
        .checked_add(cancel_bytes)?
        .checked_add(child_cancel_bytes)
}

/// Bounded regional active span table hosted strictly inside `REGION_SIGNALS`.
pub struct OtelSpanTable {
    pool: SlotPool<'static, SpanTableSlot>,
    index: Mutex<FixedIndex<'static, NonZeroU64, SlotLease<'static, SpanTableSlot>>>,
    started_pool: PreparedOneshotPool<(Option<SpanId>, OtelContext)>,
    finish_pool: PreparedOneshotPool<(SpanOutcome, bool)>,
    gate_slots: SlotPool<'static, Mutex<Option<SpanGateEndpoints>>>,
    exit_codes: SlotPool<'static, AtomicI32>,
    span_futures: FramePool<'static>,
    recipe_frames: FramePool<'static>,
    run_frames: RunFrames,
    next_handle: AtomicU64,
}

impl OtelSpanTable {
    /// Prepare bounded active span storage, regional recipe frames, and `RunFrames` inside `REGION_SIGNALS`.
    ///
    /// # Errors
    /// Propagates `MemoryError` if `REGION_SIGNALS` cannot fund any pool, index, or frame backing.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        spans: NonZeroUsize,
        parker_slots: NonZeroUsize,
        run_frame_size: NonZeroUsize,
    ) -> Result<Self, MemoryError> {
        let count = spans.get();
        let counts = span_table_counts(spans, parker_slots)?;
        let pool = memory.slots(region, count, |_| Ok(SpanTableSlot { entry: None }))?;
        let index = FixedIndex::prepare(memory.allocator(region)?, count)?;
        let started_pool = PreparedOneshotPool::prepare(memory, region, count)?;
        let finish_pool = PreparedOneshotPool::prepare(memory, region, count)?;
        let gate_slots = memory.slots(region, count, |_| Ok(Mutex::new(None)))?;
        let exit_codes = memory.slots(region, count, |_| Ok(AtomicI32::new(0)))?;
        let span_futures = memory.frames(region, count, span_future_frame_layout())?;

        let run_layout = run_frame_layout(run_frame_size)?;
        let recipe_frames = memory.frames(region, counts.recipe_count, run_layout)?;
        let work_frames = memory.frames(region, counts.work_count, run_layout)?;
        let cleanup_frames = memory.frames(region, counts.cleanup_count, run_layout)?;
        let run_frames = RunFrames::new(work_frames, cleanup_frames)?
            .with_cancellation(
                memory,
                region,
                counts.run_slots,
                CANCELLATION_LISTENERS_PER_RUN,
            )?
            .with_child_cancellation_groups(
                memory,
                region,
                parker_slots.get(),
                CANCELLATION_LISTENERS_PER_RUN,
                parker_slots,
                NonZeroUsize::MIN,
            )?;

        Ok(Self {
            pool,
            index: Mutex::new(index),
            started_pool,
            finish_pool,
            gate_slots,
            exit_codes,
            span_futures,
            recipe_frames,
            run_frames,
            next_handle: AtomicU64::new(1),
        })
    }

    /// Retain a handle to the regional `RunFrames` for framed lifecycle and signal execution.
    ///
    /// # Errors
    /// Propagates `MemoryError` if `RunFrames` ownership cannot be retained.
    pub fn clone_run_frames(&self) -> Result<RunFrames, MemoryError> {
        self.run_frames.try_clone()
    }

    /// Construct a framed `EffectConstruction` over `recipe_frames` for signal/log Effects.
    ///
    /// # Errors
    /// Propagates `MemoryError` if recipe pool ownership cannot be retained.
    pub fn signal_storage(
        &self,
    ) -> Result<EffectConstruction<OtelBridgeEnv, NativeError>, MemoryError> {
        effect::effect! {
            construction;
            pool: &self.recipe_frames,
            on_capacity: NativeError::Memory,
        }
    }

    /// Construct a framed `EffectConstruction` over `recipe_frames` for span driver Effects.
    fn span_storage(&self) -> Result<EffectConstruction<OtelBridgeEnv, ()>, MemoryError> {
        effect::effect! {
            construction;
            pool: &self.recipe_frames,
            on_capacity: |_| (),
        }
    }

    /// Acquire the active-span index mutex, recovering cleanly from poison.
    fn lock_index(
        &self,
    ) -> MutexGuard<'_, FixedIndex<'static, NonZeroU64, SlotLease<'static, SpanTableSlot>>> {
        lock_mutex(&self.index)
    }

    /// Number of currently active spans.
    #[must_use]
    pub fn active_count(&self) -> usize {
        self.lock_index().len()
    }

    /// Look up the `effect::SpanId` and `OtelContext` of a live span handle.
    #[must_use]
    pub fn lookup(&self, handle: u64) -> Option<(SpanId, OtelContext)> {
        let target = NonZeroU64::new(handle)?;
        self.lock_index()
            .get(&target)
            .and_then(|slot| slot.entry.as_ref())
            .map(|entry| (entry.effect_span_id.clone(), entry.otel_context.clone()))
    }

    /// Build the framed `Otel::span_in` driver program in `storage`.
    #[allow(clippy::too_many_arguments)]
    fn build_span_program(
        storage: &EffectConstruction<OtelBridgeEnv, ()>,
        gate_shared: SharedSlot<'static, Mutex<Option<SpanGateEndpoints>>>,
        name: &str,
        kind: SpanKind,
        parent: Option<OtelContext>,
        annotations: Annotations,
        attributes: Vec<KeyValue>,
        links: Vec<Link>,
    ) -> Effect<(), (), OtelBridgeEnv> {
        let ctx_storage = match storage.try_clone() {
            Ok(cloned) => cloned,
            Err(error) => return Effect::construction_refused(storage, error),
        };
        let gate_effect: Effect<(), (), OtelBridgeEnv> = effect::effect_future! {
            exit_with_context;
            storage: storage,
            body: move |env: Arc<OtelBridgeEnv>, ctx: effect::NativeContext| {
                let endpoints = lock_mutex(&gate_shared).take();
                let inner_storage = ctx_storage.try_clone();
                async move {
                    let (started_tx, finish_rx) = match endpoints {
                        Some(ep) => (Some(ep.started_tx), Some(ep.finish_rx)),
                        None => (None, None),
                    };
                    let span_id = ctx.trace().ok().and_then(|t| t.span.clone());
                    let Ok(inner_storage) = inner_storage else {
                        return Exit::Die(Defect::from(MemoryError::OwnerLimit));
                    };
                    let otel_ctx_prog: Effect<OtelContext, (), OtelBridgeEnv> =
                        otel! { current_context; storage: &inner_storage, };
                    let otel_ctx = match effect::effect! {
                        run_in_context;
                        context: ctx,
                        program: otel_ctx_prog,
                        environment: env,
                    }
                    .await
                    {
                        Exit::Success(otel_ctx) => otel_ctx,
                        Exit::Fail(()) => return Exit::Fail(()),
                        Exit::Die(defect) => return Exit::Die(defect),
                        Exit::Interrupted => return Exit::Interrupted,
                        Exit::FinalizationFailed(fin) => return Exit::FinalizationFailed(fin),
                    };
                    if let Some(tx) = started_tx {
                        let _ = tx.send((span_id, otel_ctx));
                    }
                    SpanGateFuture { finish_rx }.await
                }
            },
        };

        let span_program = otel! {
            storage: storage,
            name: name.to_owned(),
            kind: kind,
            parent_option: parent,
            attributes: attributes,
            links: links,
            effect: gate_effect,
        };
        if annotations.is_empty() {
            span_program
        } else {
            let initial_trace = TraceContext {
                span: None,
                annotations: SharedAnnotations::new(annotations),
            };
            span_program.with_trace_context_with_storage(storage, initial_trace)
        }
    }

    /// Resolve optional parent `OtelContext` from either an explicit context or a live span handle.
    fn resolve_parent_context(
        &self,
        parent_span_handle: u64,
        explicit_parent_ctx: Option<&OtelContext>,
    ) -> Result<Option<OtelContext>, i32> {
        if let Some(ctx) = explicit_parent_ctx {
            Ok(Some(ctx.clone()))
        } else if parent_span_handle != 0 {
            let Some((_, parent_ctx)) = self.lookup(parent_span_handle) else {
                return Err(OTEL_ERR_NO_ACTIVE_SPAN);
            };
            Ok(Some(parent_ctx))
        } else {
            Ok(None)
        }
    }

    /// Start a live OpenTelemetry span through framed `effect_otel::Otel::span_in` backed by
    /// regional `EffectConstruction`, `RunFrames`, `PreparedUnitFuture`, and `PreparedOneshotPool`.
    ///
    /// # Errors
    /// Returns a C-ABI status code on closed provider, full span table, or invalid parent.
    #[allow(clippy::too_many_arguments)]
    pub fn start_span(
        &self,
        env: &Arc<OtelBridgeEnv>,
        providers_open: bool,
        name: &str,
        kind: SpanKind,
        parent_span_handle: u64,
        explicit_parent_ctx: Option<&OtelContext>,
        annotations: Annotations,
        attributes: Vec<KeyValue>,
        links: Vec<Link>,
    ) -> Result<(u64, COtelSpanContext), i32> {
        if !providers_open {
            return Err(OTEL_ERR_PROVIDER_CLOSED);
        }
        let map_mem = |err: MemoryError| BridgeStatus::from_memory(err).as_i32();
        let mut slot = self.pool.checkout().map_err(map_mem)?;
        let (started_tx, mut started_rx) = self.started_pool.try_channel().map_err(map_mem)?;
        let (finish_tx, finish_rx) = self.finish_pool.try_channel().map_err(map_mem)?;
        let gate_slot = self.gate_slots.checkout().map_err(map_mem)?;
        *lock_mutex(&gate_slot) = Some(SpanGateEndpoints {
            started_tx,
            finish_rx,
        });
        let gate_shared = gate_slot.share();
        let exit_slot = self.exit_codes.checkout().map_err(map_mem)?;
        exit_slot.store(0, Ordering::Release);
        let exit_shared = exit_slot.share();
        let exit_for_runner = exit_shared.try_clone().map_err(map_mem)?;
        let run_frames = self.run_frames.try_clone().map_err(map_mem)?;
        let storage = self.span_storage().map_err(map_mem)?;
        let parent = self.resolve_parent_context(parent_span_handle, explicit_parent_ctx)?;
        let program = Self::build_span_program(
            &storage,
            gate_shared,
            name,
            kind,
            parent,
            annotations,
            attributes,
            links,
        );
        let mut future = PreparedUnitFuture::try_admit(
            &self.span_futures,
            span_runner_future(program, Arc::clone(env), run_frames, exit_for_runner),
        )
        .map_err(|(err, _)| BridgeStatus::from_memory(err).as_i32())?;
        let (effect_span_id, otel_context) =
            Self::poll_until_started(&mut future, &mut started_rx, &exit_shared)?;
        let abi_ctx = otel_context_to_abi(&otel_context);
        let raw_handle = self.allocate_handle();
        slot.entry = Some(ActiveSpanEntry {
            effect_span_id,
            otel_context,
            finish_tx: Some(finish_tx),
            future,
        });
        if self.lock_index().insert(raw_handle, slot).is_err() {
            return Err(BridgeStatus::MemoryNoSlot.as_i32());
        }
        Ok((raw_handle.get(), abi_ctx))
    }

    /// Poll `future` synchronously until `started_rx` delivers the active span ID and `OtelContext`.
    fn poll_until_started(
        future: &mut PreparedUnitFuture,
        started_rx: &mut PreparedReceiver<(Option<SpanId>, OtelContext)>,
        exit_code: &SharedSlot<'static, AtomicI32>,
    ) -> Result<(SpanId, OtelContext), i32> {
        let mut cx = Context::from_waker(Waker::noop());
        for _ in 0..MAX_SYNC_SETTLE_POLLS {
            let done = Pin::new(&mut *future).poll(&mut cx).is_ready();
            if let Poll::Ready(Ok((maybe_id, ctx))) = Pin::new(&mut *started_rx).poll(&mut cx) {
                return maybe_id.map_or(Err(OTEL_ERR_NO_ACTIVE_SPAN), |id| Ok((id, ctx)));
            }
            if done {
                let recorded = exit_code.load(Ordering::Acquire);
                return Err(if recorded != 0 {
                    recorded
                } else {
                    BridgeStatus::Defect.as_i32()
                });
            }
        }
        Err(BridgeStatus::Defect.as_i32())
    }

    /// Finish a live span with exact `SpanOutcome` and `cleanup_failed`, retiring its permit.
    ///
    /// # Errors
    /// Returns `OTEL_ERR_NO_ACTIVE_SPAN` if `handle` is not currently active, or
    /// `BridgeStatus::MemoryNoSlot` if all regional `PreparedParker` slots are concurrently occupied.
    pub fn finish_span(
        &self,
        parkers: &OtelParkerPool,
        handle: u64,
        outcome: SpanOutcome,
        cleanup_failed: bool,
    ) -> Result<(), i32> {
        let target = NonZeroU64::new(handle).ok_or(OTEL_ERR_NO_ACTIVE_SPAN)?;
        let parker = if outcome == SpanOutcome::Abandoned {
            None
        } else {
            Some(
                parkers
                    .try_checkout()
                    .map_err(|err| BridgeStatus::from_memory(err).as_i32())?,
            )
        };
        let Some((_, mut removed)) = self.lock_index().remove(&target) else {
            return Err(OTEL_ERR_NO_ACTIVE_SPAN);
        };

        if let Some(mut entry) = removed.entry.take() {
            if outcome == SpanOutcome::Abandoned {
                drop(entry);
            } else {
                if let Some(tx) = entry.finish_tx.take() {
                    let _ = tx.send((outcome, cleanup_failed));
                }
                if let Some(mut parker) = parker {
                    parker.drive(entry.future);
                }
            }
        }
        drop(removed);
        Ok(())
    }

    /// Pop the last live span slot from the bounded index for teardown retirement.
    fn pop_last_slot(&self) -> Option<(NonZeroU64, SlotLease<'static, SpanTableSlot>)> {
        let mut guard = self.lock_index();
        let key = guard.entries().last().map(|(k, _)| *k);
        let removed = key.and_then(|k| guard.remove(&k));
        drop(guard);
        removed
    }

    /// Execute a framed `Effect<(), NativeError, OtelBridgeEnv>` inside regional `RunFrames`
    /// (`effect! { run_with_frames; ... }`) driven by `OtelParkerPool`.
    ///
    /// # Errors
    /// Propagates `NativeError` on closed provider admission, missing/retired span, regional
    /// frame or parker refusal (`MemoryError::NoSlot`), or native telemetry defect.
    pub fn run_signal_effect(
        &self,
        parkers: &OtelParkerPool,
        env: &Arc<OtelBridgeEnv>,
        program: &Effect<(), NativeError, OtelBridgeEnv>,
    ) -> Result<(), NativeError> {
        let mut parker = parkers.try_checkout().map_err(NativeError::Memory)?;
        let frames = self.run_frames.try_clone().map_err(NativeError::Memory)?;
        let future = effect::effect! {
            run_with_frames;
            program: program,
            environment: Arc::clone(env),
            frames: frames,
        };
        let exit = parker.drive(future);
        exit_to_native_result(exit)
    }

    /// Abandon and retire every remaining live span (used during handle teardown before shutdown).
    pub fn abandon_all(&self) {
        while let Some((_, mut slot)) = self.pop_last_slot() {
            drop(slot.entry.take());
            drop(slot);
        }
    }

    /// Generate the next non-zero opaque span handle identifier.
    fn allocate_handle(&self) -> NonZeroU64 {
        loop {
            let next = self.next_handle.fetch_add(1, Ordering::Relaxed);
            if let Some(nz) = NonZeroU64::new(next) {
                return nz;
            }
        }
    }
}

impl Drop for OtelSpanTable {
    fn drop(&mut self) {
        self.abandon_all();
    }
}

/// Project an `OtelContext` into fixed-size C-ABI `COtelSpanContext`.
#[must_use]
pub fn otel_context_to_abi(ctx: &OtelContext) -> COtelSpanContext {
    let sc = ctx.span_context();
    let baggage_count = saturating_u32(ctx.native().baggage().len());
    COtelSpanContext {
        trace_id: sc.trace_id().to_bytes(),
        span_id: sc.span_id().to_bytes(),
        trace_flags: sc.trace_flags().to_u8(),
        is_remote: u8::from(sc.is_remote()),
        is_valid: u8::from(sc.is_valid()),
        pad: 0,
        baggage_count,
    }
}

/// Convert an Effect `Exit<(), NativeError>` into a typed `Result<(), NativeError>`.
fn exit_to_native_result(exit: Exit<(), NativeError>) -> Result<(), NativeError> {
    match exit {
        Exit::Success(()) => Ok(()),
        Exit::Fail(err) => Err(err),
        Exit::Die(defect) => Err(NativeError::Native(defect)),
        Exit::Interrupted => Err(NativeError::Native(Defect::static_message(
            "otel signal effect interrupted",
        ))),
        Exit::FinalizationFailed(_) => Err(NativeError::Native(Defect::static_message(
            "otel signal effect finalization failed",
        ))),
    }
}

/// Construct a `TraceContext` referencing only `span_id`.
fn trace_for_span(span_id: SpanId) -> TraceContext {
    TraceContext {
        span: Some(span_id),
        annotations: SharedAnnotations::default(),
    }
}

/// Compose a framed `Effect<(), NativeError, R>` that checks provider admission + live span
/// via `Otel::use_span_in` and then executes `mutation` under `span_id`'s `TraceContext`.
fn span_mutation_effect_in<R>(
    storage: &EffectConstruction<R, NativeError>,
    span_id: SpanId,
    mutation: Effect<(), NativeError, R>,
) -> Effect<(), NativeError, R>
where
    R: HasOtel + Send + Sync + 'static,
{
    let inner_storage = match storage.try_clone() {
        Ok(cloned) => cloned,
        Err(error) => return Effect::construction_refused(storage, error),
    };
    let verify: Effect<(), NativeError, R> = Otel::use_span_in(storage, |_| Ok(()));
    let bound = effect::effect! {
        bind;
        storage: storage,
        program: verify,
        body: move |()| match mutation.try_clone_recipe() {
            Ok(prog) => prog,
            Err(error) => Effect::construction_refused(&inner_storage, error),
        },
    };
    bound.with_trace_context_with_storage(storage, trace_for_span(span_id))
}

/// Build the framed `Effect` for a live span attribute using `otel! { attribute; storage: ..., ... }`.
pub(crate) fn attribute_effect_in<R>(
    storage: &EffectConstruction<R, NativeError>,
    span_id: SpanId,
    kv: KeyValue,
) -> Effect<(), NativeError, R>
where
    R: HasOtel + Send + Sync + 'static,
{
    let mutation: Effect<(), NativeError, R> = otel! {
        attribute;
        storage: storage,
        key: kv.key,
        value: kv.value,
    };
    span_mutation_effect_in(storage, span_id, mutation)
}

/// Build the framed `Effect` for a live span event using `otel! { event; storage: ..., ... }`.
pub(crate) fn event_effect_in<R>(
    storage: &EffectConstruction<R, NativeError>,
    span_id: SpanId,
    name: String,
    attrs: Vec<KeyValue>,
) -> Effect<(), NativeError, R>
where
    R: HasOtel + Send + Sync + 'static,
{
    let mutation: Effect<(), NativeError, R> = otel! {
        event;
        storage: storage,
        name: name,
        attributes: attrs,
    };
    span_mutation_effect_in(storage, span_id, mutation)
}

/// Build the framed `Effect` for a live span status using `Otel::status_in`.
pub(crate) fn status_effect_in<R>(
    storage: &EffectConstruction<R, NativeError>,
    span_id: SpanId,
    status: Status,
) -> Effect<(), NativeError, R>
where
    R: HasOtel + Send + Sync + 'static,
{
    let mutation: Effect<(), NativeError, R> = Otel::status_in(storage, status);
    span_mutation_effect_in(storage, span_id, mutation)
}

/// Build the framed `Effect` for a live span link using `Otel::link_in`.
pub(crate) fn link_effect_in<R>(
    storage: &EffectConstruction<R, NativeError>,
    span_id: SpanId,
    link: Link,
) -> Effect<(), NativeError, R>
where
    R: HasOtel + Send + Sync + 'static,
{
    let mutation: Effect<(), NativeError, R> = Otel::link_in(storage, link);
    span_mutation_effect_in(storage, span_id, mutation)
}

/// Build the framed `Effect` for log emission via `otel! { log; storage: ..., ... }` and (for
/// detached contexts) `otel! { envelope; storage: ..., ... }`.
pub(crate) fn log_effect_in<R>(
    storage: &EffectConstruction<R, NativeError>,
    span_id: Option<SpanId>,
    envelope_ctx: Option<OtelContext>,
    annotations: Annotations,
    level: LogLevel,
    message: &str,
) -> Effect<(), NativeError, R>
where
    R: HasOtel + Send + Sync + 'static,
{
    let inner_storage = match storage.try_clone() {
        Ok(cloned) => cloned,
        Err(error) => return Effect::construction_refused(storage, error),
    };
    let trace = TraceContext {
        span: span_id,
        annotations: SharedAnnotations::new(annotations),
    };
    let verify: Effect<(), NativeError, R> = Otel::use_providers_in(storage, |_| Ok(()));
    let log_step: Effect<(), NativeError, R> = otel! {
        log;
        storage: storage,
        level: level,
        message: Arc::<str>::from(message),
    };
    let body: Effect<(), NativeError, R> = if trace.span.is_none()
        && let Some(ctx) = envelope_ctx
    {
        otel! {
            envelope;
            storage: storage,
            context: ctx,
            program: log_step,
        }
    } else {
        log_step
    };
    let bound = effect::effect! {
        bind;
        storage: storage,
        program: verify,
        body: move |()| match body.try_clone_recipe() {
            Ok(prog) => prog,
            Err(error) => Effect::construction_refused(&inner_storage, error),
        },
    };
    bound.with_trace_context_with_storage(storage, trace)
}

#[cfg(test)]
mod tests {
    use super::{
        OtelBridgeEnv, OtelContextPool, OtelParkerPool, OtelSpanTable, attribute_effect_in,
        event_effect_in, link_effect_in, log_effect_in, status_effect_in,
    };
    use crate::OtelBridgeHandle;
    use crate::abi::{
        COtelCapacity, COtelExportLimits, COtelSegmentBudget, OTEL_PROVIDER_IN_MEMORY,
        OTEL_SPAN_LEVEL_INFO,
    };
    use crate::demand::{
        MIN_CONTROL_FRAMES, REGION_CARRIERS, REGION_LIFECYCLE, REGION_SIGNALS, REQUIRED_ALIGN,
        compute_otel_demand,
    };
    use core::alloc::Layout;
    use core::ffi::c_void;
    use core::num::NonZeroUsize;
    use effect::memory::{Bytes, MemoryError, MemoryPolicy, Partition, PreparedMemory};
    use effect::{Annotations, LogLevel, SpanId, SpanOutcome};
    use effect_otel::{KeyValue, Link, NativeError, OtelContext, SpanContext, SpanKind, Status};
    use mojo_effect_bridge::abi::{BridgeStatus, MojoAllocatorVTable};
    use mojo_effect_bridge::allocator::{
        align_up, plan_control_layout_in_mojo, plan_layout_in_mojo, prepare_partitioned_segment,
    };
    use opentelemetry::trace::{SpanId as OtelSpanId, TraceFlags, TraceId, TraceState};
    use std::alloc::{alloc, dealloc};
    use std::sync::Arc;

    /// Test allocator callback for isolated `OtelSpanTable` unit tests.
    unsafe extern "C" fn test_alloc(
        _ctx: *mut c_void,
        size: usize,
        align: usize,
        out_err: *mut i32,
    ) -> *mut u8 {
        let Ok(layout) = Layout::from_size_align(size, align) else {
            if !out_err.is_null() {
                // SAFETY: caller supplied writable status out-pointer.
                unsafe { *out_err = BridgeStatus::Invalid.as_i32() };
            }
            return core::ptr::null_mut();
        };
        // SAFETY: valid non-zero layout from Rust test harness.
        let raw = unsafe { alloc(layout) };
        if !out_err.is_null() {
            // SAFETY: caller supplied writable status out-pointer.
            unsafe {
                *out_err = if raw.is_null() {
                    BridgeStatus::MemoryBudget.as_i32()
                } else {
                    BridgeStatus::Ok.as_i32()
                };
            }
        }
        raw
    }

    /// Test deallocator callback matching `test_alloc`.
    unsafe extern "C" fn test_dealloc(_ctx: *mut c_void, ptr: *mut u8, size: usize, align: usize) {
        if let Ok(layout) = Layout::from_size_align(size, align) {
            // SAFETY: matches `test_alloc`.
            unsafe { dealloc(ptr, layout) };
        }
    }

    /// Test no-op drop callback.
    unsafe extern "C" fn test_drop_ctx(_ctx: *mut c_void) {}

    /// Build a test `MojoAllocatorVTable`.
    fn test_vtable() -> MojoAllocatorVTable {
        MojoAllocatorVTable {
            ctx: core::ptr::null_mut(),
            allocate: test_alloc,
            deallocate: test_dealloc,
            drop_ctx: test_drop_ctx,
        }
    }

    /// Construct a minimal valid `COtelCapacity` with all explicit consumer fields.
    fn minimal_capacity() -> COtelCapacity {
        COtelCapacity {
            spans: 2,
            name_bytes: 32,
            annotations: 2,
            annotation_bytes: 64,
            signal_records: 2,
            signal_record_bytes: 256,
            event_name_bytes: 32,
            signal_attributes: 4,
            signal_links: 2,
            metric_descriptors: 2,
            metric_series_per_descriptor: 2,
            metric_drafts: 1,
            metric_labels_per_series: 2,
            metric_label_bytes_per_series: 64,
            propagation_carriers: 1,
            propagation_fields: 4,
            propagation_values: 4,
            propagation_bytes: 256,
            export_batches: 1,
            export_bytes_per_batch: 512,
            controls_frames: MIN_CONTROL_FRAMES + 1,
            diagnostic_entries: 2,
            diagnostic_message_bytes: 64,
            diagnostic_snapshots: 1,
            lifecycle_additional_observers: 0,
            shutdown_workers: 1,
            shutdown_panic_bytes: 64,
            shutdown_worker_stack_bytes: 1024 * 1024,
            parker_slots: 4,
            run_frame_size: crate::demand::min_run_frame_bytes(),
            blocking_queue_capacity: 2,
            blocking_workers: 1,
            context_slots: 4,
        }
    }

    /// Construct minimal valid `COtelExportLimits` with explicit `span_level` and export bounds.
    const fn minimal_limits() -> COtelExportLimits {
        COtelExportLimits {
            trace_interval_ms: 100,
            log_interval_ms: 100,
            metric_interval_ms: 100,
            shutdown_budget_ms: 1_000,
            max_export_timeout_ms: 5_000,
            native_access: 8,
            trace_queue: 8,
            trace_batch: 4,
            trace_record_bytes: 512,
            log_queue: 8,
            log_batch: 4,
            log_record_bytes: 512,
            metric_series_limit: 16,
            metrics_per_export: 8,
            max_concurrent_exports: 1,
            max_events_per_span: 16,
            max_attributes_per_span: 16,
            max_links_per_span: 8,
            max_attributes_per_event: 8,
            max_attributes_per_link: 8,
            reserved_u32: 0,
            log_nesting: 4,
            temporality: 0,
            log_routing: 0,
            flush_before_shutdown: 1,
            provider_mode: OTEL_PROVIDER_IN_MEMORY,
            span_level: OTEL_SPAN_LEVEL_INFO,
            pad0: 0,
            pad1: 0,
        }
    }

    /// Create an owned test `OtelBridgeHandle` at its exact demand floor.
    fn create_test_bridge() -> Option<OtelBridgeHandle> {
        let cap = minimal_capacity();
        let demand = compute_otel_demand(&cap);
        assert!(demand.is_ok());
        let demand = demand.ok()?;
        let budget = COtelSegmentBudget {
            total_segment_bytes: demand.min_total_bytes,
            alignment: demand.required_alignment,
            signals_bytes: demand.min_signals_bytes,
            metrics_bytes: demand.min_metrics_bytes,
            carriers_bytes: demand.min_carriers_bytes,
            export_bytes: demand.min_export_bytes,
            lifecycle_bytes: demand.min_lifecycle_bytes,
            shutdown_bytes: demand.min_shutdown_bytes,
        };
        let handle = OtelBridgeHandle::create(
            test_vtable(),
            budget,
            cap,
            minimal_limits(),
            "parker.test",
            "parker-svc",
        );
        assert!(
            handle.is_ok(),
            "create_test_bridge failed with status={:?}",
            handle.err()
        );
        handle.ok()
    }

    /// Prepare isolated `OtelParkerPool`, `OtelSpanTable`, and `OtelContextPool` for unit tests.
    fn prepare_isolated_pools(
        parker_slots: NonZeroUsize,
        run_frame_size: NonZeroUsize,
        context_slots: NonZeroUsize,
    ) -> Option<(
        PreparedMemory<'static>,
        OtelParkerPool,
        OtelSpanTable,
        OtelContextPool,
    )> {
        let parker_bytes = OtelParkerPool::region_bytes(parker_slots).ok()?;
        let table_bytes =
            super::span_table_region_bytes(NonZeroUsize::MIN, parker_slots, run_frame_size).ok()?;
        let ctx_bytes = OtelContextPool::region_bytes(context_slots).ok()?;
        let probe = [
            Partition {
                id: REGION_LIFECYCLE,
                capacity: Bytes::new(0),
            },
            Partition {
                id: REGION_SIGNALS,
                capacity: Bytes::new(0),
            },
            Partition {
                id: REGION_CARRIERS,
                capacity: Bytes::new(0),
            },
        ];
        let control = plan_control_layout_in_mojo(
            REQUIRED_ALIGN,
            &probe,
            REGION_LIFECYCLE,
            MemoryPolicy::PreparedReuse,
        )
        .ok()?;
        let slack = REQUIRED_ALIGN - 1;
        let lifecycle_cap = align_up(
            align_up(control.size(), REQUIRED_ALIGN)?
                .checked_add(parker_bytes.get())?
                .checked_add(slack)?,
            REQUIRED_ALIGN,
        )?;
        let signals_cap = align_up(table_bytes.get().checked_add(slack)?, REQUIRED_ALIGN)?;
        let carriers_cap = align_up(ctx_bytes.get().checked_add(slack)?, REQUIRED_ALIGN)?;
        let parts = [
            Partition {
                id: REGION_LIFECYCLE,
                capacity: Bytes::new(lifecycle_cap),
            },
            Partition {
                id: REGION_SIGNALS,
                capacity: Bytes::new(signals_cap),
            },
            Partition {
                id: REGION_CARRIERS,
                capacity: Bytes::new(carriers_cap),
            },
        ];
        let total = lifecycle_cap
            .checked_add(signals_cap)?
            .checked_add(carriers_cap)?;
        let layout = plan_layout_in_mojo(
            total,
            REQUIRED_ALIGN,
            &parts,
            REGION_LIFECYCLE,
            MemoryPolicy::PreparedReuse,
        )
        .ok()?;
        let memory = prepare_partitioned_segment(
            test_vtable(),
            layout.size(),
            layout.align().max(REQUIRED_ALIGN),
            &parts,
            REGION_LIFECYCLE,
            MemoryPolicy::PreparedReuse,
        )
        .ok()?;
        let parkers = OtelParkerPool::prepare(&memory, REGION_LIFECYCLE, parker_slots).ok()?;
        let table = OtelSpanTable::prepare(
            &memory,
            REGION_SIGNALS,
            NonZeroUsize::MIN,
            parker_slots,
            run_frame_size,
        )
        .ok()?;
        let contexts = OtelContextPool::prepare(&memory, REGION_CARRIERS, context_slots).ok()?;
        Some((memory, parkers, table, contexts))
    }

    #[test]
    fn parker_exhaustion_propagates_no_slot_without_dropping_active_span() {
        let (Some(handle), Ok(parker_slots), Ok(run_frame_size)) = (
            create_test_bridge(),
            NonZeroUsize::try_from(4usize),
            NonZeroUsize::try_from(2048usize),
        ) else {
            return;
        };
        let Ok((backend, tracer)) = handle.backend_and_tracer() else {
            return;
        };
        let Some((memory, parkers, table, contexts)) =
            prepare_isolated_pools(parker_slots, run_frame_size, NonZeroUsize::MIN)
        else {
            return;
        };

        let env = Arc::new(OtelBridgeEnv::new(
            Arc::clone(&backend),
            Arc::clone(&tracer),
        ));
        let Ok((span_handle, _)) = table.start_span(
            &env,
            true,
            "exhausted.span",
            SpanKind::Internal,
            0,
            None,
            Annotations::default(),
            Vec::new(),
            Vec::new(),
        ) else {
            return;
        };

        let mut held = Vec::with_capacity(parker_slots.get());
        for _ in 0..parker_slots.get() {
            if let Ok(p) = parkers.try_checkout() {
                held.push(p);
            }
        }
        assert_eq!(held.len(), parker_slots.get());
        assert!(matches!(parkers.try_checkout(), Err(MemoryError::NoSlot)));

        let Ok(storage) = table.signal_storage() else {
            return;
        };
        let blocked = log_effect_in(
            &storage,
            None,
            None,
            Annotations::default(),
            LogLevel::Info,
            "blocked",
        );
        assert!(matches!(
            table.run_signal_effect(&parkers, &env, &blocked),
            Err(NativeError::Memory(MemoryError::NoSlot))
        ));
        assert_eq!(
            table.finish_span(&parkers, span_handle, SpanOutcome::Succeeded, false),
            Err(BridgeStatus::MemoryNoSlot.as_i32())
        );
        assert_eq!(table.active_count(), 1);

        drop(held.pop());
        let ok_log = log_effect_in(
            &storage,
            None,
            None,
            Annotations::default(),
            LogLevel::Info,
            "ok",
        );
        assert!(table.run_signal_effect(&parkers, &env, &ok_log).is_ok());
        assert_eq!(
            table.finish_span(&parkers, span_handle, SpanOutcome::Succeeded, false),
            Ok(())
        );
        assert_eq!(table.active_count(), 0);

        drop((
            blocked, ok_log, storage, held, contexts, table, parkers, memory, env, tracer, backend,
            handle,
        ));
    }

    #[test]
    fn regional_context_pool_enforces_slots_and_reclaims_handles() {
        let Ok(parker_slots) = NonZeroUsize::try_from(2usize) else {
            return;
        };
        let Ok(run_frame_size) = NonZeroUsize::try_from(crate::demand::min_run_frame_bytes()) else {
            return;
        };
        let Ok(ctx_slots) = NonZeroUsize::try_from(2usize) else {
            return;
        };
        let Some((memory, parkers, table, contexts)) =
            prepare_isolated_pools(parker_slots, run_frame_size, ctx_slots)
        else {
            return;
        };

        let c1 = contexts.insert_raw(OtelContext::default());
        let c2 = contexts.insert_raw(OtelContext::default());
        assert!(c1.is_ok() && c2.is_ok());
        assert_eq!(contexts.active_count(), 2);
        assert!(matches!(
            contexts.insert_raw(OtelContext::default()),
            Err(MemoryError::NoSlot)
        ));
        if let Ok(ptr) = c1 {
            contexts.remove_raw(ptr);
        }
        assert_eq!(contexts.active_count(), 1);
        contexts.clear_all();
        assert_eq!(contexts.active_count(), 0);

        drop(contexts);
        drop(table);
        drop(parkers);
        drop(memory);
    }

    #[test]
    fn framed_signal_effects_reject_missing_span_and_emit_log() {
        let Some(handle) = create_test_bridge() else {
            return;
        };
        let Ok((backend, tracer)) = handle.backend_and_tracer() else {
            return;
        };
        let Ok(parker_slots) = NonZeroUsize::try_from(2usize) else {
            return;
        };
        let Ok(run_frame_size) = NonZeroUsize::try_from(crate::demand::min_run_frame_bytes()) else {
            return;
        };
        let Some((memory, parkers, table, contexts)) =
            prepare_isolated_pools(parker_slots, run_frame_size, NonZeroUsize::MIN)
        else {
            return;
        };
        let env = Arc::new(OtelBridgeEnv::new(
            Arc::clone(&backend),
            Arc::clone(&tracer),
        ));
        let Ok(storage) = table.signal_storage() else {
            return;
        };

        let missing = SpanId::new("nonexistent");
        assert!(matches!(
            table.run_signal_effect(
                &parkers,
                &env,
                &attribute_effect_in(&storage, missing.clone(), KeyValue::new("k", "v")),
            ),
            Err(NativeError::NoActiveSpan)
        ));
        assert!(matches!(
            table.run_signal_effect(
                &parkers,
                &env,
                &event_effect_in(&storage, missing.clone(), "ev".to_owned(), Vec::new()),
            ),
            Err(NativeError::NoActiveSpan)
        ));
        assert!(matches!(
            table.run_signal_effect(
                &parkers,
                &env,
                &status_effect_in(&storage, missing.clone(), Status::Ok),
            ),
            Err(NativeError::NoActiveSpan)
        ));
        let dummy_link = Link::new(
            SpanContext::new(
                TraceId::from_bytes([1; 16]),
                OtelSpanId::from_bytes([2; 8]),
                TraceFlags::SAMPLED,
                true,
                TraceState::default(),
            ),
            Vec::new(),
            0,
        );
        assert!(matches!(
            table.run_signal_effect(
                &parkers,
                &env,
                &link_effect_in(&storage, missing, dummy_link),
            ),
            Err(NativeError::NoActiveSpan)
        ));
        assert!(
            table
                .run_signal_effect(
                    &parkers,
                    &env,
                    &log_effect_in(
                        &storage,
                        None,
                        None,
                        Annotations::default(),
                        LogLevel::Info,
                        "test.framed.log",
                    ),
                )
                .is_ok()
        );

        drop(storage);
        drop(contexts);
        drop(table);
        drop(parkers);
        drop(memory);
        drop(env);
        drop(tracer);
        drop(backend);
        drop(handle);
    }
}
