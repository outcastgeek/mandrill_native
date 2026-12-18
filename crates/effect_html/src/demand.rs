//! Exact regional memory demand calculators for `effect_html`.
//!
//! Zero magic numbers, zero arbitrary cushions, zero silent clamps: every byte count
//! and alignment derives mathematically from `Layout`, `RegionAllocator::fresh_partition_capacity`,
//! `SlotPool::storage_bytes`, and `PreparedQueue::demand`.

use effect::memory::{Buffer, BufferView, Bytes, MemoryError, RegionAllocator, SlotPool};
use std::alloc::Layout;
use std::num::NonZeroUsize;

/// Exact fresh-partition demand for a single bounded HTML render allocation.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct HtmlRenderDemand {
    /// Minimum fresh-partition bytes required for one exact-fit regional buffer of `max_html_bytes`.
    pub partition_bytes: Bytes,
    /// Minimum required alignment for the HTML partition.
    pub required_alignment: usize,
}

impl HtmlRenderDemand {
    /// Compute exact fresh-partition bytes for one regional [`Buffer`] holding up to `max_html_bytes`.
    ///
    /// # Errors
    /// Returns [`MemoryError::InvalidLayout`] or [`MemoryError::ArithmeticOverflow`] if the layout
    /// cannot be represented on this target.
    pub fn exact_fit(max_html_bytes: Bytes) -> Result<Self, MemoryError> {
        let layout = Layout::array::<u8>(max_html_bytes.get())
            .map_err(|_| MemoryError::InvalidLayout)?;
        let partition_bytes = RegionAllocator::fresh_partition_capacity(layout)?;
        Ok(Self {
            partition_bytes,
            required_alignment: layout.align(),
        })
    }
}

/// Exact regional demand for a prepared [`SlotPool<'static, Buffer<'static>>`].
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct HtmlBufferPoolDemand {
    /// Control and slot-table bytes for `SlotPool<'static, Buffer<'static>>`.
    pub pool_control_bytes: Bytes,
    /// Per-slot regional [`Buffer`] allocation bytes (including allocator prefix/rounding).
    pub per_buffer_partition_bytes: Bytes,
    /// Exact total fresh-partition bytes for the pool plus all `slots` backing buffers.
    pub total_partition_bytes: Bytes,
    /// Minimum required partition alignment.
    pub required_alignment: usize,
}

impl HtmlBufferPoolDemand {
    /// Compute exact fresh-partition bytes for `slots` buffers each holding `buffer_bytes`.
    ///
    /// # Errors
    /// Returns layout or arithmetic overflow refusals if the combined backing cannot be represented.
    pub fn demand(slots: NonZeroUsize, buffer_bytes: NonZeroUsize) -> Result<Self, MemoryError> {
        let pool_storage = SlotPool::<Buffer<'static>>::storage_bytes(slots.get())?;
        let pool_align = Layout::new::<Buffer<'static>>().align().max(align_of::<usize>());
        let pool_layout = Layout::from_size_align(pool_storage.get(), pool_align)
            .map_err(|_| MemoryError::InvalidLayout)?;
        let pool_control_bytes = RegionAllocator::fresh_partition_capacity(pool_layout)?;

        let per_buf = HtmlRenderDemand::exact_fit(Bytes::new(buffer_bytes.get()))?;
        let all_buffers_bytes = per_buf
            .partition_bytes
            .get()
            .checked_mul(slots.get())
            .ok_or(MemoryError::ArithmeticOverflow)?;
        let total = pool_control_bytes
            .get()
            .checked_add(all_buffers_bytes)
            .ok_or(MemoryError::ArithmeticOverflow)?;

        Ok(Self {
            pool_control_bytes,
            per_buffer_partition_bytes: per_buf.partition_bytes,
            total_partition_bytes: Bytes::new(total),
            required_alignment: pool_align.max(per_buf.required_alignment),
        })
    }
}

/// Exact regional demand for single-tree split rendering (`prefix` + `suffix` exact-fit buffers).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct HtmlSplitDemand {
    /// Exact fresh-partition bytes for the prefix buffer.
    pub prefix_partition_bytes: Bytes,
    /// Exact fresh-partition bytes for the suffix buffer.
    pub suffix_partition_bytes: Bytes,
    /// Exact combined fresh-partition bytes for both buffers.
    pub total_partition_bytes: Bytes,
    /// Minimum required partition alignment.
    pub required_alignment: usize,
}

impl HtmlSplitDemand {
    /// Compute exact combined partition bytes for one balanced `(prefix, suffix)` split render.
    ///
    /// # Errors
    /// Returns layout or arithmetic overflow refusals if either cap cannot be represented.
    pub fn demand(max_prefix_bytes: Bytes, max_suffix_bytes: Bytes) -> Result<Self, MemoryError> {
        let prefix = HtmlRenderDemand::exact_fit(max_prefix_bytes)?;
        let suffix = HtmlRenderDemand::exact_fit(max_suffix_bytes)?;
        let total = prefix
            .partition_bytes
            .get()
            .checked_add(suffix.partition_bytes.get())
            .ok_or(MemoryError::ArithmeticOverflow)?;
        Ok(Self {
            prefix_partition_bytes: prefix.partition_bytes,
            suffix_partition_bytes: suffix.partition_bytes,
            total_partition_bytes: Bytes::new(total),
            required_alignment: prefix.required_alignment.max(suffix.required_alignment),
        })
    }
}

/// Explicit consumer capacity plan for concurrent out-of-order HTML5 DSD Suspense.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct SuspenseCapacity {
    /// Number of concurrent Suspense boundaries settled during one request.
    pub boundary_count: NonZeroUsize,
    /// Maximum prefix byte budget emitted before `stream_outlet()`.
    pub max_prefix_bytes: NonZeroUsize,
    /// Maximum suffix byte budget emitted after all boundaries settle.
    pub max_suffix_bytes: NonZeroUsize,
    /// Maximum byte budget for each individual Suspense boundary chunk.
    pub max_boundary_chunk_bytes: NonZeroUsize,
}

/// Exact regional demand for one concurrent out-of-order HTML5 DSD Suspense response.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct SuspenseStreamDemand {
    /// Exact regional buffer pool demand for prefix, suffix, and `boundary_count` concurrent chunks.
    pub buffer_pool: HtmlBufferPoolDemand,
    /// Exact `PreparedQueue` regional backing for out-of-order completion delivery.
    pub completion_queue_bytes: Bytes,
    /// Exact peak `PreparedPanicPool` slots required by one Suspense completion queue
    /// (`shutdown_panic_slots + boundary_count * offer_panic_slots + take_panic_slots`).
    pub queue_panic_slots: usize,
    /// Exact peak `PreparedCleanupPool<QueueError>` failure buffers required by one Suspense queue
    /// (`shutdown_cleanup_buffers + boundary_count + 1`).
    pub queue_cleanup_buffers: usize,
    /// Exact total fresh-partition bytes required across buffers and completion queue.
    pub total_partition_bytes: Bytes,
    /// Minimum required partition alignment.
    pub required_alignment: usize,
}

impl SuspenseStreamDemand {
    /// Compute exact regional demand for `capacity` using `SlotPool` + `PreparedQueue::demand`.
    ///
    /// # Errors
    /// Returns layout, queue capacity, or arithmetic overflow refusals when unrepresentable.
    pub fn demand<E: Send + 'static>(capacity: SuspenseCapacity) -> Result<Self, MemoryError> {
        let max_slot_bytes = capacity
            .max_prefix_bytes
            .get()
            .max(capacity.max_suffix_bytes.get())
            .max(capacity.max_boundary_chunk_bytes.get());
        let max_slot_nz = NonZeroUsize::new(max_slot_bytes).ok_or(MemoryError::InvalidLayout)?;
        // Prefix + suffix + all N concurrent boundary chunks live simultaneously at peak.
        let total_slots = capacity
            .boundary_count
            .get()
            .checked_add(2)
            .and_then(NonZeroUsize::new)
            .ok_or(MemoryError::ArithmeticOverflow)?;
        let buffer_pool = HtmlBufferPoolDemand::demand(total_slots, max_slot_nz)?;

        let logical = effect::QueueCapacity::Bounded(capacity.boundary_count);
        let queue_cap = effect::PreparedQueueCapacity {
            payloads: capacity.boundary_count.get(),
            producers: capacity.boundary_count.get(),
            takers: 1,
        };
        let queue_demand =
            effect::PreparedQueue::<Result<BufferView<'static>, E>>::demand(logical, queue_cap)?;
        // Exact `RegionAllocator` allocation count inside `PreparedQueue::prepare`
        // (`crates/effect/src/prepared_queue.rs`):
        //   8 base pools/rings/waiting vectors (scratch pool, payloads, offers, takers,
        //   ring buffer, offer waiting, taker waiting, root state)
        // + 4 `FixedVector`s per `(operations + 1)` scratch slots
        // + 2 `SlotPool`s per `Event::prepare` across `operations` (`producers + takers`).
        let operations = queue_cap
            .producers
            .checked_add(queue_cap.takers)
            .ok_or(MemoryError::ArithmeticOverflow)?;
        let queue_allocs = operations
            .checked_mul(6)
            .and_then(|n| n.checked_add(12))
            .ok_or(MemoryError::ArithmeticOverflow)?;
        let per_alloc_header = RegionAllocator::fresh_partition_capacity(
            Layout::from_size_align(1, align_of::<usize>()).map_err(|_| MemoryError::InvalidLayout)?,
        )?;
        let queue_overhead = Bytes::new(
            per_alloc_header
                .get()
                .checked_mul(queue_allocs)
                .ok_or(MemoryError::ArithmeticOverflow)?,
        );
        let completion_queue_bytes = queue_demand.region_bytes.checked_add(queue_overhead)?;
        let queue_align = align_of::<usize>();
        let queue_panic_slots = capacity
            .boundary_count
            .get()
            .checked_mul(queue_demand.offer_panic_slots)
            .and_then(|offers| offers.checked_add(queue_demand.take_panic_slots))
            .and_then(|live| live.checked_add(queue_demand.shutdown_panic_slots))
            .ok_or(MemoryError::ArithmeticOverflow)?;
        let queue_cleanup_buffers = queue_demand
            .shutdown_cleanup_buffers
            .checked_add(capacity.boundary_count.get())
            .and_then(|n| n.checked_add(1))
            .ok_or(MemoryError::ArithmeticOverflow)?;

        let total = buffer_pool
            .total_partition_bytes
            .get()
            .checked_add(completion_queue_bytes.get())
            .ok_or(MemoryError::ArithmeticOverflow)?;
        Ok(Self {
            buffer_pool,
            completion_queue_bytes,
            queue_panic_slots,
            queue_cleanup_buffers,
            total_partition_bytes: Bytes::new(total),
            required_alignment: buffer_pool.required_alignment.max(queue_align),
        })
    }
}

/// Exact regional demand for Datastar v1 SSE frame buffer pools.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct DatastarSseDemand {
    /// Exact prepared buffer pool demand for `max_in_flight` frames of `max_frame_bytes`.
    pub buffer_pool: HtmlBufferPoolDemand,
}

impl DatastarSseDemand {
    /// Compute exact regional partition demand for `max_in_flight` SSE frames up to `max_frame_bytes`.
    ///
    /// # Errors
    /// Returns layout or arithmetic overflow refusals if unrepresentable.
    pub fn demand(
        max_frame_bytes: NonZeroUsize,
        max_in_flight: NonZeroUsize,
    ) -> Result<Self, MemoryError> {
        Ok(Self {
            buffer_pool: HtmlBufferPoolDemand::demand(max_in_flight, max_frame_bytes)?,
        })
    }
}
