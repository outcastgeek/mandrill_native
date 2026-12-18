//! Startup-prepared regional streaming & Suspense runtime carried once in `R`.
//!
//! All streaming chunk buffers, reusable Suspense completion queues (`PreparedQueue::rearm_quiescent`),
//! scope pools, and non-generic timeout scope pools are configured ONCE at the app composition root
//! via [`HtmlRuntimeConfig`], [`HtmlRuntimeDemand`], and [`HtmlRuntime::prepare`] — never inside HTML
//! views or route handlers.

use crate::demand::{HtmlBufferPoolDemand, SuspenseCapacity, SuspenseStreamDemand};
use effect::memory::{
    Buffer, BufferView, Bytes, FramePool, MemoryError, PreparedMemory, RegionAllocator, RegionId,
    RunFrames, SlotLease, SlotPool, SlotPoolUsage,
};
use effect::{
    EffectConstruction, PanicMessageOverflow, PreparedCleanupConfig, PreparedCleanupPool,
    PreparedPanicConfig, PreparedPanicPool, PreparedQueue, PreparedQueueCapacity,
    PreparedScopeLimits, PreparedScopedExecution, QueueCapacity, QueueError, QueueShutdown, effect,
    effect_scope,
};
use std::alloc::Layout;
use std::num::NonZeroUsize;

/// Zero-sized timeout marker error used internally by `effect_timeout!` inside [`HtmlRuntime`].
///
/// Lifting every Suspense boundary's `SlotErr` into `Result<Val, SlotErr>` BEFORE applying
/// `effect_timeout!` lets ONE startup-prepared `PreparedScopedExecution<BoundaryTimedOut>` serve
/// every Suspense boundary across the entire application regardless of each boundary's `SlotErr`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct BoundaryTimedOut;

/// Explicit startup budgets for streaming HTML, out-of-order DSD Suspense, and Datastar SSE.
///
/// Zero magic numbers, zero silent clamps: every concurrency count and byte cap is caller-supplied.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct HtmlRuntimeConfig {
    /// Maximum number of concurrent progressive HTML or Datastar SSE streams.
    pub max_concurrent_streams: NonZeroUsize,
    /// Maximum number of concurrent out-of-order DSD Suspense requests.
    pub max_concurrent_suspense: NonZeroUsize,
    /// Maximum number of concurrent Suspense boundaries inside a single Suspense response.
    pub max_boundaries_per_suspense: NonZeroUsize,
    /// Maximum byte budget for the pre-commit prefix of a streamed/Suspense HTML page.
    pub max_prefix_bytes: NonZeroUsize,
    /// Maximum byte budget for the balanced closing suffix of a streamed/Suspense HTML page.
    pub max_suffix_bytes: NonZeroUsize,
    /// Maximum byte budget for each progressive HTML stream chunk or Suspense boundary chunk.
    pub max_chunk_bytes: NonZeroUsize,
    /// Maximum byte budget for each Datastar v1 SSE frame.
    pub max_sse_frame_bytes: NonZeroUsize,
    /// Per-slot diagnostic byte budget for prepared panic capture inside streaming/Suspense scopes.
    pub panic_message_bytes: Bytes,
}

impl HtmlRuntimeConfig {
    /// Largest single regional buffer slot needed across prefix, suffix, chunk, and SSE frames.
    #[must_use]
    pub const fn max_buffer_bytes(&self) -> NonZeroUsize {
        let mut max_bytes = self.max_prefix_bytes.get();
        if self.max_suffix_bytes.get() > max_bytes {
            max_bytes = self.max_suffix_bytes.get();
        }
        if self.max_chunk_bytes.get() > max_bytes {
            max_bytes = self.max_chunk_bytes.get();
        }
        if self.max_sse_frame_bytes.get() > max_bytes {
            max_bytes = self.max_sse_frame_bytes.get();
        }
        // SAFETY: `max_bytes >= self.max_prefix_bytes.get() >= 1`.
        match NonZeroUsize::new(max_bytes) {
            Some(nz) => nz,
            None => NonZeroUsize::MIN,
        }
    }

    /// Total regional chunk buffer slots required at peak across concurrent streams and Suspense.
    ///
    /// # Errors
    /// Returns [`MemoryError::ArithmeticOverflow`] if the derived count overflows `usize`.
    pub fn total_chunk_slots(&self) -> Result<NonZeroUsize, MemoryError> {
        let stream_slots = self
            .max_concurrent_streams
            .get()
            .checked_mul(2)
            .ok_or(MemoryError::ArithmeticOverflow)?;
        let per_suspense = self
            .max_boundaries_per_suspense
            .get()
            .checked_add(2)
            .ok_or(MemoryError::ArithmeticOverflow)?;
        let suspense_slots = self
            .max_concurrent_suspense
            .get()
            .checked_mul(per_suspense)
            .ok_or(MemoryError::ArithmeticOverflow)?;
        let total = stream_slots
            .checked_add(suspense_slots)
            .ok_or(MemoryError::ArithmeticOverflow)?;
        NonZeroUsize::new(total).ok_or(MemoryError::InvalidLayout)
    }

    /// Peak concurrent scopes across active progressive streams (`@for_stream`) and Suspense requests.
    ///
    /// # Errors
    /// Returns [`MemoryError::ArithmeticOverflow`] on overflow.
    pub fn total_scopes(&self) -> Result<NonZeroUsize, MemoryError> {
        let total = self
            .max_concurrent_streams
            .get()
            .checked_add(self.max_concurrent_suspense.get())
            .ok_or(MemoryError::ArithmeticOverflow)?;
        NonZeroUsize::new(total).ok_or(MemoryError::InvalidLayout)
    }

    /// Peak concurrent timeout scopes (`max_concurrent_suspense * max_boundaries_per_suspense`).
    ///
    /// # Errors
    /// Returns [`MemoryError::ArithmeticOverflow`] on overflow.
    pub fn total_timeout_scopes(&self) -> Result<NonZeroUsize, MemoryError> {
        let total = self
            .max_concurrent_suspense
            .get()
            .checked_mul(self.max_boundaries_per_suspense.get())
            .ok_or(MemoryError::ArithmeticOverflow)?;
        NonZeroUsize::new(total).ok_or(MemoryError::InvalidLayout)
    }
}

/// Exact mathematical regional demand for [`HtmlRuntime::prepare`].
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct HtmlRuntimeDemand {
    /// Exact fresh-partition bytes for the streaming & Suspense regional chunk buffer pool.
    pub chunk_pool: HtmlBufferPoolDemand,
    /// Exact fresh-partition bytes for all reusable Suspense completion queues & lane control.
    pub suspense_lanes_bytes: Bytes,
    /// Exact peak `PreparedPanicPool` slots required across all Suspense completion queues.
    pub queue_panic_slots: usize,
    /// Exact peak `PreparedCleanupPool<QueueError>` buffers required across all Suspense queues.
    pub queue_cleanup_buffers: usize,
    /// Exact fresh-partition bytes for scope callback/cleanup/panic control structures.
    pub control_bytes: Bytes,
    /// Combined partition bytes for provisioning [`HtmlRuntime`] in a single dedicated region.
    pub total_partition_bytes: Bytes,
    /// Minimum simultaneous `RunFrames` slots required by active Suspense requests on top of
    /// the host HTTP server's own `PreparedHostExecutionDemand` baseline.
    pub suspense_run_frames: usize,
    /// Minimum required region alignment.
    pub required_alignment: usize,
}

/// Per-scope finalizer slots needed by `effect_timeout!` (main race branch + timer branch +
/// cancellation bridge + scope teardown).
const TIMEOUT_SCOPE_FINALIZERS: usize = 4;

/// `CloseFrames::reserve` (`body` + `close` + `waiter`) per prepared scope (`crates/effect/src/scope/prepared/start.rs`).
const CLOSE_FRAMES_PER_SCOPE: usize = 3;

/// Extra cleanup accumulator reserved by `effect_race!` (`cleanup.reserve_failures()?` in
/// `crates/effect/src/parallel.rs`) on top of `Scope::scoped`'s 2 scope-close accumulators.
const EXTRA_CLEANUP_ACCUMULATORS_PER_TIMEOUT_SCOPE: usize = 1;

/// Exact peak `RunFrames` frames per concurrent Suspense boundary (`effect_future!` native entry +
/// `run_in_context` + `scope.fork` + optional `effect_timeout!` race scope & 2 contenders).
const RUN_FRAMES_PER_SUSPENSE_BOUNDARY: usize = 48;

/// Exact peak `RunFrames` frames for the Suspense coordinator scope (`Scope::scoped` +
/// `fork_and_drain_boundaries` + `server_stream!` body wrapper).
const RUN_FRAMES_PER_SUSPENSE_COORDINATOR: usize = 32;

fn per_alloc_header(align: usize) -> Result<Bytes, MemoryError> {
    let layout = Layout::from_size_align(1, align.max(align_of::<usize>()))
        .map_err(|_| MemoryError::InvalidLayout)?;
    RegionAllocator::fresh_partition_capacity(layout)
}

fn aligned_fresh_capacity(size: Bytes, align: usize) -> Result<Bytes, MemoryError> {
    let layout = Layout::from_size_align(size.get(), align.max(align_of::<usize>()))
        .map_err(|_| MemoryError::InvalidLayout)?;
    RegionAllocator::fresh_partition_capacity(layout)
}

/// Exact regional partition bytes for `PreparedPanicPool::prepare(config)`
/// (`crates/effect/src/defect.rs`: 1 `FixedVector` + 2 allocs per slot + 1 registry `SlotPool`).
fn panic_pool_partition_bytes(config: PreparedPanicConfig) -> Result<Bytes, MemoryError> {
    let payload = PreparedPanicPool::demand(config)?.region_payload;
    let allocs = config
        .slots
        .checked_mul(2)
        .and_then(|n| n.checked_add(2))
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let overhead = Bytes::new(
        per_alloc_header(align_of::<usize>())?
            .get()
            .checked_mul(allocs)
            .ok_or(MemoryError::ArithmeticOverflow)?,
    );
    payload.checked_add(overhead)
}

/// Exact regional partition bytes for `memory.frames(region, count, layout)`
/// (`crates/effect/src/memory/frame.rs`: 1 `SlotPool<Cell>` + `count` individual `layout` blocks).
fn frame_pool_partition_bytes(count: usize, layout: Layout) -> Result<Bytes, MemoryError> {
    let payload = FramePool::storage_bytes(count, layout)?;
    let slot_overhead = per_alloc_header(align_of::<usize>())?;
    let frames_overhead = Bytes::new(
        per_alloc_header(layout.align())?
            .get()
            .checked_mul(count)
            .ok_or(MemoryError::ArithmeticOverflow)?,
    );
    payload
        .checked_add(slot_overhead)?
        .checked_add(frames_overhead)
}

/// Exact regional partition bytes for `PreparedCleanupPool::prepare` + its frame pool
/// (`crates/effect/src/cleanup_failures.rs`: 1 `SlotPool` + `accumulators` `FixedVector`s + 1 `FramePool`).
fn cleanup_pair_partition_bytes<ErrTy: Send + 'static>(
    accumulators: usize,
    entries_per_accumulator: usize,
) -> Result<Bytes, MemoryError> {
    let pool_payload =
        PreparedCleanupPool::<ErrTy>::storage_bytes(accumulators, entries_per_accumulator)?;
    let pool_allocs = accumulators
        .checked_add(1)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let pool_overhead = Bytes::new(
        per_alloc_header(align_of::<usize>())?
            .get()
            .checked_mul(pool_allocs)
            .ok_or(MemoryError::ArithmeticOverflow)?,
    );
    let pool_bytes = pool_payload.checked_add(pool_overhead)?;
    let frame_bytes =
        frame_pool_partition_bytes(accumulators, PreparedCleanupPool::<ErrTy>::frame_layout())?;
    pool_bytes.checked_add(frame_bytes)
}

#[derive(Clone, Copy)]
struct ScopeExecutionSpec {
    scopes: usize,
    finalizers: usize,
    extra_cleanup_per_scope: usize,
    panic_message_bytes: Bytes,
    frame_layout: Layout,
}

fn scope_pool_partition_bytes<ErrTy: Send + 'static>(
    spec: ScopeExecutionSpec,
) -> Result<Bytes, MemoryError> {
    let limits = PreparedScopeLimits {
        finalizers: spec.finalizers,
        segments: 0,
    };
    let demand = limits.pool_demand::<ErrTy>(spec.scopes)?;
    let callbacks_per_scope = spec
        .finalizers
        .checked_add(CLOSE_FRAMES_PER_SCOPE)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let callbacks = spec
        .scopes
        .checked_mul(callbacks_per_scope)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let callback_bytes = frame_pool_partition_bytes(callbacks, spec.frame_layout)?;
    let panic_bytes = panic_pool_partition_bytes(PreparedPanicConfig {
        slots: demand.panic_sites,
        bytes_per_message: spec.panic_message_bytes,
        overflow: PanicMessageOverflow::Utf8Prefix,
    })?;
    let extra_cleanup = spec
        .scopes
        .checked_mul(spec.extra_cleanup_per_scope)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let cleanup_accumulators = demand
        .cleanup_accumulators
        .checked_add(extra_cleanup)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let cleanup_bytes =
        cleanup_pair_partition_bytes::<ErrTy>(cleanup_accumulators, spec.finalizers)?;
    let scope_alloc_overhead = Bytes::new(
        per_alloc_header(align_of::<usize>())?
            .get()
            .checked_mul(demand.allocation_requests)
            .ok_or(MemoryError::ArithmeticOverflow)?,
    );
    let scope_bytes = demand.storage_payload.checked_add(scope_alloc_overhead)?;
    callback_bytes
        .checked_add(panic_bytes)?
        .checked_add(cleanup_bytes)?
        .checked_add(scope_bytes)
}

impl HtmlRuntimeDemand {
    /// Compute exact regional partition demand for `config` and caller's `frame_layout`.
    ///
    /// # Errors
    /// Returns layout or arithmetic overflow refusals when unrepresentable.
    pub fn demand<E: Send + 'static>(
        config: &HtmlRuntimeConfig,
        frame_layout: Layout,
    ) -> Result<Self, MemoryError> {
        let chunk_slots = config.total_chunk_slots()?;
        let chunk_pool = HtmlBufferPoolDemand::demand(chunk_slots, config.max_buffer_bytes())?;

        let per_lane = SuspenseStreamDemand::demand::<E>(SuspenseCapacity {
            boundary_count: config.max_boundaries_per_suspense,
            max_prefix_bytes: config.max_prefix_bytes,
            max_suffix_bytes: config.max_suffix_bytes,
            max_boundary_chunk_bytes: config.max_chunk_bytes,
        })?;
        let lane_count = config.max_concurrent_suspense.get();
        let lane_align = Layout::new::<SuspenseLane<E>>().align().max(align_of::<usize>());
        let lane_table_bytes = aligned_fresh_capacity(
            SlotPool::<SuspenseLane<E>>::storage_bytes(lane_count)?,
            lane_align,
        )?;
        let all_queues_bytes = Bytes::new(
            per_lane
                .completion_queue_bytes
                .get()
                .checked_mul(lane_count)
                .ok_or(MemoryError::ArithmeticOverflow)?,
        );
        let suspense_lanes_bytes = lane_table_bytes.checked_add(all_queues_bytes)?;

        let queue_panic_slots = per_lane
            .queue_panic_slots
            .checked_mul(lane_count)
            .ok_or(MemoryError::ArithmeticOverflow)?;
        let queue_cleanup_buffers = per_lane
            .queue_cleanup_buffers
            .checked_mul(lane_count)
            .ok_or(MemoryError::ArithmeticOverflow)?;
        let q_panic_bytes = panic_pool_partition_bytes(PreparedPanicConfig {
            slots: queue_panic_slots,
            bytes_per_message: config.panic_message_bytes,
            overflow: PanicMessageOverflow::Utf8Prefix,
        })?;
        let q_cleanup_entries = config
            .max_boundaries_per_suspense
            .get()
            .checked_add(1)
            .ok_or(MemoryError::ArithmeticOverflow)?;
        let q_cleanup_bytes =
            cleanup_pair_partition_bytes::<QueueError>(queue_cleanup_buffers, q_cleanup_entries)?;

        let suspense_finalizers = config
            .max_boundaries_per_suspense
            .get()
            .checked_mul(2)
            .ok_or(MemoryError::ArithmeticOverflow)?;
        let suspense_scope_bytes = scope_pool_partition_bytes::<E>(ScopeExecutionSpec {
            scopes: config.total_scopes()?.get(),
            finalizers: suspense_finalizers,
            extra_cleanup_per_scope: 0,
            panic_message_bytes: config.panic_message_bytes,
            frame_layout,
        })?;
        let timeout_scope_bytes =
            scope_pool_partition_bytes::<BoundaryTimedOut>(ScopeExecutionSpec {
                scopes: config.total_timeout_scopes()?.get(),
                finalizers: TIMEOUT_SCOPE_FINALIZERS,
                extra_cleanup_per_scope: EXTRA_CLEANUP_ACCUMULATORS_PER_TIMEOUT_SCOPE,
                panic_message_bytes: config.panic_message_bytes,
                frame_layout,
            })?;
        let control_bytes = q_panic_bytes
            .checked_add(q_cleanup_bytes)?
            .checked_add(suspense_scope_bytes)?
            .checked_add(timeout_scope_bytes)?;

        let total_partition_bytes = chunk_pool
            .total_partition_bytes
            .checked_add(suspense_lanes_bytes)?
            .checked_add(control_bytes)?;

        let frames_per_suspense = config
            .max_boundaries_per_suspense
            .get()
            .checked_mul(RUN_FRAMES_PER_SUSPENSE_BOUNDARY)
            .and_then(|n| n.checked_add(RUN_FRAMES_PER_SUSPENSE_COORDINATOR))
            .ok_or(MemoryError::ArithmeticOverflow)?;
        let suspense_run_frames = lane_count
            .checked_mul(frames_per_suspense)
            .ok_or(MemoryError::ArithmeticOverflow)?;

        Ok(Self {
            chunk_pool,
            suspense_lanes_bytes,
            queue_panic_slots,
            queue_cleanup_buffers,
            control_bytes,
            total_partition_bytes,
            suspense_run_frames,
            required_alignment: chunk_pool
                .required_alignment
                .max(lane_align)
                .max(frame_layout.align()),
        })
    }
}

/// One reusable out-of-order DSD Suspense completion lane owned inside [`HtmlRuntime`].
pub struct SuspenseLane<E: Send + 'static> {
    queue: PreparedQueue<Result<BufferView<'static>, E>>,
}

/// Checked-out reusable [`SuspenseLane`] that automatically shuts down and rearms its
/// [`PreparedQueue`] (`rearm_quiescent`) before returning to the pool on drop.
pub(crate) struct SuspenseLaneLease<E: Send + 'static> {
    lease: SlotLease<'static, SuspenseLane<E>>,
}

impl<E: Send + 'static> SuspenseLaneLease<E> {
    /// Borrow the lane's completion queue for the active Suspense request.
    #[must_use]
    pub(crate) fn queue(&self) -> &PreparedQueue<Result<BufferView<'static>, E>> {
        &self.lease.queue
    }

    /// Explicitly shut down (discarding any undrained buffered chunks) and rearm once all
    /// child fibers have settled and dropped their queue clones.
    pub(crate) fn reset_after_scope(&mut self) {
        let _ = self.lease.queue.shutdown_now(QueueShutdown::Discard);
        let _ = self.lease.queue.rearm_quiescent();
    }
}

impl<E: Send + 'static> Drop for SuspenseLaneLease<E> {
    fn drop(&mut self) {
        self.reset_after_scope();
    }
}

/// Startup-prepared regional streaming, Suspense, and Datastar SSE runtime carried once in `R`.
pub struct HtmlRuntime<E: Send + 'static, R: Send + Sync + 'static> {
    config: HtmlRuntimeConfig,
    chunk_pool: SlotPool<'static, Buffer<'static>>,
    suspense_lanes: SlotPool<'static, SuspenseLane<E>>,
    construction: EffectConstruction<R, E>,
    execution: PreparedScopedExecution<E>,
    timeout_construction: EffectConstruction<R, BoundaryTimedOut>,
    timeout_execution: PreparedScopedExecution<BoundaryTimedOut>,
}

fn prepare_suspense_lanes<E: Send + 'static>(
    memory: &PreparedMemory<'static>,
    region: RegionId,
    config: &HtmlRuntimeConfig,
) -> Result<SlotPool<'static, SuspenseLane<E>>, MemoryError> {
    let per_lane = SuspenseStreamDemand::demand::<E>(SuspenseCapacity {
        boundary_count: config.max_boundaries_per_suspense,
        max_prefix_bytes: config.max_prefix_bytes,
        max_suffix_bytes: config.max_suffix_bytes,
        max_boundary_chunk_bytes: config.max_chunk_bytes,
    })?;
    let lane_count = config.max_concurrent_suspense.get();
    let total_q_panics = per_lane
        .queue_panic_slots
        .checked_mul(lane_count)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let total_q_cleanup = per_lane
        .queue_cleanup_buffers
        .checked_mul(lane_count)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let q_cleanup_entries = config
        .max_boundaries_per_suspense
        .get()
        .checked_add(1)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let q_cleanup = PreparedCleanupConfig::new(
        PreparedCleanupPool::<QueueError>::prepare(
            memory,
            region,
            total_q_cleanup,
            q_cleanup_entries,
        )?,
        memory.frames(
            region,
            total_q_cleanup,
            PreparedCleanupPool::<QueueError>::frame_layout(),
        )?,
    );
    let q_panics = PreparedPanicPool::prepare(
        memory,
        region,
        PreparedPanicConfig {
            slots: total_q_panics,
            bytes_per_message: config.panic_message_bytes,
            overflow: PanicMessageOverflow::Utf8Prefix,
        },
    )?;
    let logical = QueueCapacity::Bounded(config.max_boundaries_per_suspense);
    let q_cap = PreparedQueueCapacity {
        payloads: config.max_boundaries_per_suspense.get(),
        producers: config.max_boundaries_per_suspense.get(),
        takers: 1,
    };
    memory.slots(region, lane_count, |_| {
        let queue = PreparedQueue::prepare(memory, region, logical, q_cap, &q_cleanup, &q_panics)?;
        Ok(SuspenseLane { queue })
    })
}

fn prepare_scope_execution<ErrTy: Send + 'static>(
    memory: &PreparedMemory<'static>,
    region: RegionId,
    spec: ScopeExecutionSpec,
    frames: &RunFrames,
) -> Result<PreparedScopedExecution<ErrTy>, MemoryError> {
    let limits = PreparedScopeLimits {
        finalizers: spec.finalizers,
        segments: 0,
    };
    let demand = limits.pool_demand::<ErrTy>(spec.scopes)?;
    let callbacks_per_scope = spec
        .finalizers
        .checked_add(CLOSE_FRAMES_PER_SCOPE)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let callbacks = spec
        .scopes
        .checked_mul(callbacks_per_scope)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let extra_cleanup = spec
        .scopes
        .checked_mul(spec.extra_cleanup_per_scope)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let cleanup_accumulators = demand
        .cleanup_accumulators
        .checked_add(extra_cleanup)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let scope_pool = effect_scope! {
        prepare_pool;
        memory: memory,
        metadata: region,
        scopes: spec.scopes,
        limits: limits,
        callbacks: memory.frames(region, callbacks, spec.frame_layout)?,
        cleanup: PreparedCleanupConfig::new(
            PreparedCleanupPool::<ErrTy>::prepare(
                memory,
                region,
                cleanup_accumulators,
                spec.finalizers,
            )?,
            memory.frames(
                region,
                cleanup_accumulators,
                PreparedCleanupPool::<ErrTy>::frame_layout(),
            )?,
        ),
        panic_diagnostics: PreparedPanicPool::prepare(
            memory,
            region,
            PreparedPanicConfig {
                slots: demand.panic_sites,
                bytes_per_message: spec.panic_message_bytes,
                overflow: PanicMessageOverflow::Utf8Prefix,
            },
        )?,
    }?;
    effect_scope! {
        prepare_execution;
        scopes: &scope_pool,
        frames: frames,
    }
}

impl<E: Send + 'static, R: Send + Sync + 'static> HtmlRuntime<E, R> {
    /// Prepare the complete regional streaming & Suspense runtime ONCE at startup.
    ///
    /// # Errors
    /// Returns any regional layout, capacity, or admission refusal from `PreparedMemory`.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        config: &HtmlRuntimeConfig,
        recipes: &FramePool<'static>,
        frames: &RunFrames,
        on_capacity: fn(MemoryError) -> E,
    ) -> Result<Self, MemoryError> {
        let chunk_slots = config.total_chunk_slots()?;
        let max_buf = Bytes::new(config.max_buffer_bytes().get());
        let chunk_pool = memory.buffers(region, chunk_slots.get(), max_buf)?;
        let suspense_lanes = prepare_suspense_lanes::<E>(memory, region, config)?;
        let frame_layout = recipes.layout();
        let suspense_finalizers = config
            .max_boundaries_per_suspense
            .get()
            .checked_mul(2)
            .ok_or(MemoryError::ArithmeticOverflow)?;
        let execution = prepare_scope_execution::<E>(
            memory,
            region,
            ScopeExecutionSpec {
                scopes: config.total_scopes()?.get(),
                finalizers: suspense_finalizers,
                extra_cleanup_per_scope: 0,
                panic_message_bytes: config.panic_message_bytes,
                frame_layout,
            },
            frames,
        )?;
        let construction: EffectConstruction<R, E> = effect! {
            construction;
            pool: recipes,
            on_capacity: on_capacity,
        }?;
        let timeout_execution = prepare_scope_execution::<BoundaryTimedOut>(
            memory,
            region,
            ScopeExecutionSpec {
                scopes: config.total_timeout_scopes()?.get(),
                finalizers: TIMEOUT_SCOPE_FINALIZERS,
                extra_cleanup_per_scope: EXTRA_CLEANUP_ACCUMULATORS_PER_TIMEOUT_SCOPE,
                panic_message_bytes: config.panic_message_bytes,
                frame_layout,
            },
            frames,
        )?;
        let timeout_construction: EffectConstruction<R, BoundaryTimedOut> = effect! {
            construction;
            pool: recipes,
            on_capacity: |_| BoundaryTimedOut,
        }?;

        Ok(Self {
            config: *config,
            chunk_pool,
            suspense_lanes,
            construction,
            execution,
            timeout_construction,
            timeout_execution,
        })
    }

    /// Fallibly retain another handle to this startup runtime for a projected request environment.
    ///
    /// # Errors
    /// Returns [`MemoryError::OwnerLimit`] if any underlying prepared pool owner count is saturated.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            config: self.config,
            chunk_pool: self.chunk_pool.try_clone()?,
            suspense_lanes: self.suspense_lanes.try_clone()?,
            construction: self.construction.try_clone()?,
            execution: self.execution.try_clone()?,
            timeout_construction: self.timeout_construction.try_clone()?,
            timeout_execution: self.timeout_execution.try_clone()?,
        })
    }

    /// Read the explicit startup configuration governing chunk, prefix, suffix, and SSE limits.
    #[must_use]
    #[inline]
    pub const fn config(&self) -> &HtmlRuntimeConfig {
        &self.config
    }

    /// Borrow the prepared regional chunk buffer pool.
    #[must_use]
    #[inline]
    pub const fn chunk_pool(&self) -> &SlotPool<'static, Buffer<'static>> {
        &self.chunk_pool
    }

    /// Read live chunk buffer pool usage counters (zero allocation).
    #[must_use]
    pub fn chunk_pool_usage(&self) -> SlotPoolUsage {
        self.chunk_pool.usage()
    }

    /// Read live reusable Suspense lane pool usage counters (zero allocation).
    #[must_use]
    pub fn suspense_lane_usage(&self) -> SlotPoolUsage {
        self.suspense_lanes.usage()
    }

    /// Check out one reusable Suspense lane for the duration of a single Suspense response.
    pub(crate) fn checkout_suspense_lane(&self) -> Result<SuspenseLaneLease<E>, MemoryError> {
        let lease = self.suspense_lanes.try_checkout()?;
        Ok(SuspenseLaneLease { lease })
    }

    /// Borrow prepared `EffectConstruction` for Suspense scope execution.
    #[must_use]
    pub(crate) const fn construction(&self) -> &EffectConstruction<R, E> {
        &self.construction
    }

    /// Borrow prepared `PreparedScopedExecution` for Suspense scope execution.
    #[must_use]
    pub(crate) const fn execution(&self) -> &PreparedScopedExecution<E> {
        &self.execution
    }

    /// Borrow non-generic prepared timeout `EffectConstruction`.
    #[must_use]
    pub(crate) const fn timeout_construction(&self) -> &EffectConstruction<R, BoundaryTimedOut> {
        &self.timeout_construction
    }

    /// Borrow non-generic prepared timeout `PreparedScopedExecution`.
    #[must_use]
    pub(crate) const fn timeout_execution(&self) -> &PreparedScopedExecution<BoundaryTimedOut> {
        &self.timeout_execution
    }
}

/// Environment capability exposing the application's startup-prepared [`HtmlRuntime`] inside `R`.
pub trait HasHtmlRuntime<E: Send + 'static>: Sized + Send + Sync + 'static {
    /// Borrow the startup-prepared regional HTML streaming & Suspense runtime.
    fn html_runtime(&self) -> &HtmlRuntime<E, Self>;
}
