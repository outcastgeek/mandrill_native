//! Exact fresh-partition demand accounting over `RegionAllocator::fresh_partition_capacity`.

use effect::memory::{
    Bytes, FixedIndex, FramePool, MemoryError, RegionAllocator, RegionalOwner, RunFrames, SlotPool,
};
use effect::{
    PreparedCleanupPool, PreparedLatch, PreparedOneshotPool, PreparedPanicConfig,
    PreparedPanicPool, PreparedPayloadPool, PreparedQueue, PreparedQueueCapacity,
    PreparedWatchPool, ProviderAdmission, QueueCapacity,
};
use std::num::NonZeroUsize;
use std::alloc::Layout;
use std::mem::{align_of, size_of};

/// Exact fresh-partition byte budget, required alignment, and regional allocation count
/// for a prepared pool or host table set (including region allocator headers and rounding).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct PartitionDemand {
    /// Minimum bytes required inside a fresh `RegionAllocator` partition whose start is
    /// aligned to at least `alignment`.
    pub bytes: Bytes,
    /// Minimum required alignment for the partition and `MemoryPlan`.
    pub alignment: usize,
    /// Exact number of non-zero regional allocations performed during preparation.
    pub allocations: usize,
}

impl PartitionDemand {
    /// Empty demand with natural word alignment and zero bytes/allocations.
    pub const ZERO: Self = Self {
        bytes: Bytes::new(0),
        alignment: align_of::<usize>(),
        allocations: 0,
    };

    /// Combine two independent partition demands with checked arithmetic.
    ///
    /// # Errors
    /// Returns `MemoryError::ArithmeticOverflow` if byte or allocation totals overflow.
    pub fn checked_add(self, other: Self) -> Result<Self, MemoryError> {
        Ok(Self {
            bytes: self.bytes.checked_add(other.bytes)?,
            alignment: self.alignment.max(other.alignment),
            allocations: self
                .allocations
                .checked_add(other.allocations)
                .ok_or(MemoryError::ArithmeticOverflow)?,
        })
    }

    /// Multiply this partition demand by `factor` with checked arithmetic.
    ///
    /// # Errors
    /// Returns `MemoryError::ArithmeticOverflow` if scaled bytes or allocation counts overflow.
    pub fn checked_mul(self, factor: usize) -> Result<Self, MemoryError> {
        Ok(Self {
            bytes: self.bytes.checked_mul(factor)?,
            alignment: if factor == 0 {
                align_of::<usize>()
            } else {
                self.alignment
            },
            allocations: self
                .allocations
                .checked_mul(factor)
                .ok_or(MemoryError::ArithmeticOverflow)?,
        })
    }

    /// Exact sequential charge for a single regional allocation with `layout`,
    /// guaranteed never to underestimate even when preceded by other allocations in the
    /// same `RegionAllocator` partition.
    ///
    /// # Errors
    /// Returns `MemoryError::InvalidLayout` or `MemoryError::ArithmeticOverflow` if the
    /// layout or allocator prefix charge cannot be represented.
    pub fn for_layout(layout: Layout) -> Result<Self, MemoryError> {
        if layout.size() == 0 {
            return Ok(Self {
                bytes: Bytes::new(0),
                alignment: layout.align().max(align_of::<usize>()),
                allocations: 0,
            });
        }
        let charge = sequential_allocation_charge(layout)?;
        Ok(Self {
            bytes: charge,
            alignment: layout.align().max(align_of::<usize>()),
            allocations: 1,
        })
    }

    /// Exact sequential charge for `count` identical regional allocations of `layout`.
    ///
    /// # Errors
    /// Returns `MemoryError::InvalidLayout` or `MemoryError::ArithmeticOverflow` if the
    /// layout or scaled charge cannot be represented.
    pub fn for_repeated_layout(layout: Layout, count: usize) -> Result<Self, MemoryError> {
        Self::for_layout(layout)?.checked_mul(count)
    }

    /// Add `count` regional allocations of `layout` to this demand.
    ///
    /// # Errors
    /// Returns layout or overflow errors.
    pub(crate) fn add_repeated_layout(
        self,
        layout: Layout,
        count: usize,
    ) -> Result<Self, MemoryError> {
        self.checked_add(Self::for_repeated_layout(layout, count)?)
    }
}

/// Combine a slice of layouts into the minimal padded envelope layout that satisfies
/// every element's size and alignment requirements.
///
/// # Errors
/// Returns `MemoryError::InvalidLayout` if the padded envelope exceeds layout limits.
pub fn layout_envelope(layouts: &[Layout]) -> Result<Layout, MemoryError> {
    let mut max_size = 0usize;
    let mut max_align = 1usize;
    for layout in layouts {
        max_size = max_size.max(layout.size());
        max_align = max_align.max(layout.align());
    }
    Layout::from_size_align(max_size, max_align)
        .map(|layout| layout.pad_to_align())
        .map_err(|_| MemoryError::InvalidLayout)
}

/// Exact sequential charge for a `PreparedCancellationPool` (detached cancellation states).
///
/// # Errors
/// Returns `MemoryError` if cancellation storage demand or arithmetic overflows.
pub fn prepared_cancellation_pool_demand(
    states: usize,
    listeners_per_state: usize,
) -> Result<PartitionDemand, MemoryError> {
    let bytes =
        effect::memory::RunFrames::cancellation_partition_bytes(states, listeners_per_state)?;
    let allocations = states
        .checked_mul(2)
        .and_then(|count| count.checked_add(1))
        .ok_or(MemoryError::ArithmeticOverflow)?;
    Ok(PartitionDemand {
        bytes,
        alignment: align_of::<usize>(),
        allocations,
    })
}

/// Exact worst-case sequential charge for one allocation of `layout` in a `RegionAllocator`
/// partition, derived strictly from `RegionAllocator::fresh_partition_capacity` and `align_of::<usize>()`.
///
/// # Errors
/// Returns `MemoryError` if the layout is invalid or charge arithmetic overflows.
pub fn sequential_allocation_charge(layout: Layout) -> Result<Bytes, MemoryError> {
    if layout.size() == 0 {
        return Ok(Bytes::new(0));
    }
    let fresh = RegionAllocator::fresh_partition_capacity(layout)?.get();
    let word_charge = RegionAllocator::fresh_partition_capacity(Layout::new::<usize>())?.get();
    let header = word_charge
        .checked_sub(size_of::<usize>())
        .ok_or(MemoryError::InvalidLayout)?;
    let block_align = align_of::<usize>();
    let eff_align = layout.align().max(block_align);
    let worst_prefix = header
        .checked_add(eff_align - block_align)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let rounded_size = layout
        .size()
        .checked_add(block_align - 1)
        .ok_or(MemoryError::ArithmeticOverflow)?
        / block_align
        * block_align;
    let sequential = worst_prefix
        .checked_add(rounded_size)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    Ok(Bytes::new(fresh.max(sequential)))
}

/// Exact per-allocation header overhead for a word-aligned `RegionAllocator` allocation.
fn word_allocation_overhead() -> Result<Bytes, MemoryError> {
    let word_charge = RegionAllocator::fresh_partition_capacity(Layout::new::<usize>())?.get();
    word_charge
        .checked_sub(size_of::<usize>())
        .map(Bytes::new)
        .ok_or(MemoryError::InvalidLayout)
}

/// Round `size` up to a multiple of `align` (which must be a power of two).
fn align_up(size: usize, align: usize) -> Result<usize, MemoryError> {
    if !align.is_power_of_two() {
        return Err(MemoryError::InvalidLayout);
    }
    size.checked_add(align - 1)
        .map(|value| value & !(align - 1))
        .ok_or(MemoryError::ArithmeticOverflow)
}

/// Exact sequential charge for a `SlotPool<T>` of `count` slots.
///
/// # Errors
/// Returns `MemoryError` if pool storage layout or arithmetic overflows.
pub fn slot_pool_demand<T>(count: usize) -> Result<PartitionDemand, MemoryError> {
    let size = SlotPool::<T>::storage_bytes(count)?.get();
    let align = align_of::<T>().max(align_of::<usize>());
    let layout = Layout::from_size_align(size, align).map_err(|_| MemoryError::InvalidLayout)?;
    PartitionDemand::for_layout(layout)
}

/// Exact sequential charge for a `FixedVector<T>` of `capacity` elements.
///
/// # Errors
/// Returns `MemoryError` if array layout or arithmetic overflows.
pub fn fixed_vector_demand<T>(capacity: usize) -> Result<PartitionDemand, MemoryError> {
    let layout = Layout::array::<T>(capacity).map_err(|_| MemoryError::InvalidLayout)?;
    PartitionDemand::for_layout(layout)
}

/// Exact sequential charge for one `RegionalOwner<T, RegionAllocator<'static>>`.
///
/// # Errors
/// Returns `MemoryError` if layout charge arithmetic overflows.
pub fn regional_owner_demand<T>() -> Result<PartitionDemand, MemoryError> {
    PartitionDemand::for_layout(RegionalOwner::<T, RegionAllocator<'static>>::layout())
}

/// Exact sequential charge for a `FramePool` with `count` frames of `layout` and `0` return listeners.
///
/// # Errors
/// Returns `MemoryError` if frame pool storage layout or arithmetic overflows.
pub fn frame_pool_demand(count: usize, layout: Layout) -> Result<PartitionDemand, MemoryError> {
    let total_payload = FramePool::storage_bytes(count, layout)?.get();
    let frames_payload = layout
        .size()
        .checked_mul(count)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let cells_size = total_payload
        .checked_sub(frames_payload)
        .ok_or(MemoryError::InvalidLayout)?;
    let cells_layout = Layout::from_size_align(cells_size, align_of::<usize>())
        .map_err(|_| MemoryError::InvalidLayout)?;
    PartitionDemand::for_layout(cells_layout)?.add_repeated_layout(layout, count)
}

/// Exact sequential charge for one `PreparedLatch` with `listeners` listeners.
/// (`PreparedLatch::prepare` allocates 1 `SlotPool<PreparedLatchState>` + 1 `Event` = 3 word-aligned slabs.)
///
/// # Errors
/// Returns `MemoryError` if latch storage demand or arithmetic overflows.
pub fn prepared_latch_demand(listeners: usize) -> Result<PartitionDemand, MemoryError> {
    let payload = PreparedLatch::storage_bytes(listeners)?;
    let word = word_allocation_overhead()?;
    let bytes = payload.checked_add(word.checked_mul(3)?)?;
    Ok(PartitionDemand {
        bytes,
        alignment: align_of::<usize>(),
        allocations: 3,
    })
}

/// Exact sequential charge for a `PreparedOneshotPool<T>` of `capacity` channels.
/// (`PreparedOneshotPool::prepare` allocates 1 `SlotPool<State<T>>` + `capacity * 2` event slabs.)
///
/// # Errors
/// Returns `MemoryError` if oneshot storage demand or arithmetic overflows.
pub fn prepared_oneshot_demand<T: Send + 'static>(
    capacity: usize,
) -> Result<PartitionDemand, MemoryError> {
    let payload = PreparedOneshotPool::<T>::storage_bytes(capacity)?;
    let word = word_allocation_overhead()?;
    let align = align_of::<T>().max(align_of::<usize>());
    let block_align = align_of::<usize>();
    // `SlotPool<State<T>>` has alignment `align_of::<T>().max(word)`; the `2 * capacity`
    // notification `Event` slabs are word-aligned.
    let state_extra_align = align.saturating_sub(block_align);
    let event_allocs = capacity
        .checked_mul(2)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let total_allocs = event_allocs
        .checked_add(1)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let rounded_payload = align_up(payload.get(), block_align)?;
    let bytes = Bytes::new(rounded_payload)
        .checked_add(word.checked_mul(total_allocs)?)?
        .checked_add(Bytes::new(state_extra_align))?;
    Ok(PartitionDemand {
        bytes,
        alignment: align,
        allocations: total_allocs,
    })
}

/// Exact sequential charge for a `PreparedWatchPool<T>`.
/// (`PreparedWatchPool::prepare` allocates 1 `SlotPool<State<T>>` + per watch:
/// 1 `SlotPool<Mutex<Option<T>>>` + 2 notification `Event` slabs.)
///
/// # Errors
/// Returns `MemoryError` if watch storage demand or arithmetic overflows.
pub fn prepared_watch_demand<T: Send + 'static>(
    watches: usize,
    receivers: usize,
    versions: usize,
) -> Result<PartitionDemand, MemoryError> {
    let payload = PreparedWatchPool::<T>::storage_bytes(watches, receivers, versions)?;
    let word = word_allocation_overhead()?;
    let align = align_of::<std::sync::Mutex<Option<T>>>().max(align_of::<usize>());
    let block_align = align_of::<usize>();
    let version_extra_align = align.saturating_sub(block_align);
    let per_watch_allocs = 3usize;
    let total_allocs = watches
        .checked_mul(per_watch_allocs)
        .and_then(|n| n.checked_add(1))
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let extra_align_bytes = version_extra_align
        .checked_mul(watches)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let rounded_payload = align_up(payload.get(), block_align)?;
    let bytes = Bytes::new(rounded_payload)
        .checked_add(word.checked_mul(total_allocs)?)?
        .checked_add(Bytes::new(extra_align_bytes))?;
    Ok(PartitionDemand {
        bytes,
        alignment: align,
        allocations: total_allocs,
    })
}

/// Exact sequential charge for a `PreparedPayloadPool<T>`.
/// (`PreparedPayloadPool::prepare` allocates 1 `SlotPool<PayloadCell<T>>`.)
///
/// # Errors
/// Returns `MemoryError` if payload pool layout or arithmetic overflows.
pub fn prepared_payload_demand<T: Send + Sync + 'static>(
    capacity: usize,
) -> Result<PartitionDemand, MemoryError> {
    let size = PreparedPayloadPool::<T>::storage_bytes(capacity)?.get();
    let align = align_of::<T>().max(align_of::<usize>());
    let layout = Layout::from_size_align(size, align).map_err(|_| MemoryError::InvalidLayout)?;
    PartitionDemand::for_layout(layout)
}

/// Exact sequential charge for a `PreparedQueue<T>`.
///
/// # Errors
/// Returns `MemoryError` if queue demand, layout, or arithmetic overflows.
pub fn prepared_queue_demand<T: Send + 'static>(
    logical: QueueCapacity,
    capacity: PreparedQueueCapacity,
) -> Result<PartitionDemand, MemoryError> {
    let q = PreparedQueue::<T>::demand(logical, capacity)?;
    let operations = capacity
        .producers
        .checked_add(capacity.takers)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let scratch_count = operations
        .checked_add(1)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let discard = capacity
        .producers
        .checked_add(q.buffer_slots)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let panic_slots = q
        .offer_panic_slots
        .max(q.take_panic_slots)
        .max(q.shutdown_panic_slots);

    // Exact non-zero regional allocations made inside `PreparedQueue::prepare`:
    // 1. `root: SlotPool<QueueState<T>>` (1)
    // 2. `payloads: SlotPool<MaybeUninit<T>>` (1)
    // 3. `offers: SlotPool<Control<()>>` (1) + `producers * 2` (`Event`)
    // 4. `takers: SlotPool<Control<PreparedQueueItem<T>>>` (1) + `takers * 2` (`Event`)
    // 5. `scratch: SlotPool<Scratch<T>>` (1) + per scratch: `notify`, `discard`, `panics`, `defects`
    // 6. `buffer: FixedRing` (`buffer_slots > 0`)
    // 7. `offers: PreparedWaiting` (`producers > 0`)
    // 8. `takers: PreparedWaiting` (`takers > 0`)
    let event_allocs = operations
        .checked_mul(2)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let per_scratch_vecs =
        usize::from(operations > 0) + usize::from(discard > 0) + usize::from(panic_slots > 0) * 2;
    let scratch_vec_allocs = scratch_count
        .checked_mul(per_scratch_vecs)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let state_vecs = usize::from(q.buffer_slots > 0)
        + usize::from(capacity.producers > 0)
        + usize::from(capacity.takers > 0);
    let total_allocs = 5usize
        .checked_add(event_allocs)
        .and_then(|n| n.checked_add(scratch_vec_allocs))
        .and_then(|n| n.checked_add(state_vecs))
        .ok_or(MemoryError::ArithmeticOverflow)?;

    let word = word_allocation_overhead()?;
    let block_align = align_of::<usize>();
    let align = align_of::<T>().max(block_align);
    let payload_extra_align = align.saturating_sub(block_align);
    // Each sub-allocation can lose up to `block_align - 1` rounding bytes if its unrounded
    // payload size wasn't already word-aligned, plus `payload_extra_align` for the payload slab.
    let worst_rounding = (block_align - 1)
        .checked_mul(total_allocs)
        .and_then(|n| n.checked_add(payload_extra_align))
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let bytes = q
        .region_bytes
        .checked_add(word.checked_mul(total_allocs)?)?
        .checked_add(Bytes::new(worst_rounding))?;
    Ok(PartitionDemand {
        bytes,
        alignment: align,
        allocations: total_allocs,
    })
}

/// Exact sequential charge for a `FixedIndex<K, V>` of `capacity` entries.
///
/// # Errors
/// Returns `MemoryError` if the index storage layout or arithmetic overflows.
pub fn fixed_index_demand<K: Eq, V>(capacity: usize) -> Result<PartitionDemand, MemoryError> {
    let size = FixedIndex::<K, V>::storage_bytes(capacity)?.get();
    let align = align_of::<(K, V)>().max(align_of::<usize>());
    let layout = Layout::from_size_align(size, align).map_err(|_| MemoryError::InvalidLayout)?;
    PartitionDemand::for_layout(layout)
}

/// Exact sequential charge for a `PreparedPanicPool` matching `config`.
///
/// # Errors
/// Returns `MemoryError` if demand calculation or arithmetic overflows.
pub fn prepared_panic_pool_demand(
    config: PreparedPanicConfig,
) -> Result<PartitionDemand, MemoryError> {
    let payload = PreparedPanicPool::demand(config)?.region_payload;
    let allocations = config
        .slots
        .checked_mul(2)
        .and_then(|n| n.checked_add(2))
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let word = word_allocation_overhead()?;
    let bytes = payload.checked_add(word.checked_mul(allocations)?)?;
    Ok(PartitionDemand {
        bytes,
        alignment: align_of::<usize>(),
        allocations,
    })
}

/// Exact sequential charge for a `PreparedCleanupPool<E>` plus its companion frame pool.
///
/// # Errors
/// Returns `MemoryError` if storage layout or arithmetic overflows.
pub fn prepared_cleanup_pool_demand<E: Send + 'static>(
    accumulators: usize,
    entries_per_accumulator: usize,
) -> Result<PartitionDemand, MemoryError> {
    let payload = PreparedCleanupPool::<E>::storage_bytes(accumulators, entries_per_accumulator)?;
    let pool_allocs = accumulators
        .checked_add(1)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let word = word_allocation_overhead()?;
    let pool_demand = PartitionDemand {
        bytes: payload.checked_add(word.checked_mul(pool_allocs)?)?,
        alignment: align_of::<usize>(),
        allocations: pool_allocs,
    };
    let frames = frame_pool_demand(accumulators, PreparedCleanupPool::<E>::frame_layout())?;
    pool_demand.checked_add(frames)
}

/// Exact sequential charge for a `ProviderAdmission::reserve(prepared, region, slots)` bank.
///
/// # Errors
/// Returns `MemoryError` if storage layout or arithmetic overflows.
pub fn provider_admission_demand(slots: usize) -> Result<PartitionDemand, MemoryError> {
    let payload = ProviderAdmission::storage_bytes(slots)?;
    let allocations = slots
        .checked_mul(4)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let word = word_allocation_overhead()?;
    Ok(PartitionDemand {
        bytes: payload.checked_add(word.checked_mul(allocations)?)?,
        alignment: align_of::<usize>(),
        allocations,
    })
}

/// Exact sequential charge for a prepared regional `RunFrames` (work + cleanup pools plus
/// optional detached and linked child cancellation banks).
///
/// # Errors
/// Returns `MemoryError` if any frame layout or arithmetic overflows.
#[allow(clippy::too_many_arguments)]
pub fn run_frames_demand(
    work_frames: usize,
    work_layout: Layout,
    cleanup_frames: usize,
    cleanup_layout: Layout,
    detached_cancellations: usize,
    cancellation_listeners: usize,
    child_cancellation_nodes: usize,
    child_cancellation_groups: usize,
) -> Result<PartitionDemand, MemoryError> {
    let mut total = frame_pool_demand(work_frames, work_layout)?
        .checked_add(frame_pool_demand(cleanup_frames, cleanup_layout)?)?;
    if detached_cancellations > 0 {
        total = total.checked_add(prepared_cancellation_pool_demand(
            detached_cancellations,
            cancellation_listeners,
        )?)?;
    }
    if let Some(links) = NonZeroUsize::new(child_cancellation_nodes) {
        let groups = NonZeroUsize::new(child_cancellation_groups.max(1))
            .ok_or(MemoryError::InvalidLayout)?;
        let bytes = RunFrames::child_cancellation_groups_partition_bytes(
            child_cancellation_nodes,
            cancellation_listeners.max(2),
            groups,
            links,
        )?;
        let allocs = child_cancellation_nodes
            .checked_mul(3)
            .and_then(|n| n.checked_add(groups.get() * 2 + 2))
            .ok_or(MemoryError::ArithmeticOverflow)?;
        total = total.checked_add(PartitionDemand {
            bytes,
            alignment: align_of::<usize>(),
            allocations: allocs,
        })?;
    }
    Ok(total)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{
        BodyLimit, BodyPolicy, HostPolicy, HttpProtocols, PreparedBodyChannelCapacity,
        PreparedConnectionTaskDemand, PreparedHostCapacity, PreparedHostExecutionDemand,
        PreparedNativeBytesCapacity, PreparedNativeBytesPool, PreparedRequestControlCapacity,
        PreparedRequestStorageCapacity, PreparedRequestStoragePool, PreparedResponseHeadersPool,
        PreparedServer, Request, Router, Server, ServerError, SsePolicy, sse_cursor,
    };
    use effect::memory::{MemoryPlan, Partition, PreparedMemory, RegionId};
    use effect::{
        PanicMessageOverflow, PreparedCleanupConfig, PreparedCleanupPool, PreparedPanicConfig,
        PreparedPanicPool,
    };
    use std::net::{IpAddr, Ipv4Addr, SocketAddr};
    use std::num::NonZeroUsize;
    use std::time::Duration;

    /// Prepare a `MemoryPlan` where `target` has EXACTLY `demand.bytes` usable capacity
    /// (metadata lives in a separate `meta` partition whose size is a multiple of `align`).
    fn prepare_exact_partition(
        demand: PartitionDemand,
    ) -> Result<(PreparedMemory<'static>, RegionId, RegionId), MemoryError> {
        let meta = RegionId(0);
        let target = RegionId(1);
        let align = demand.alignment.max(64);
        let meta_bytes = Bytes::new(64 * 1024);
        let total = meta_bytes.checked_add(demand.bytes)?;
        let memory = MemoryPlan::new(
            total,
            &[
                Partition {
                    id: meta,
                    capacity: meta_bytes,
                },
                Partition {
                    id: target,
                    capacity: demand.bytes,
                },
            ],
        )?
        .metadata(meta)?
        .alignment(align)?
        .prepare()?;
        Ok((memory, meta, target))
    }

    #[test]
    fn request_storage_pool_fits_exact_partition_demand() -> Result<(), MemoryError> {
        let capacity = PreparedRequestStorageCapacity {
            requests: 2,
            snapshots: 8,
        };
        let demand = PreparedRequestStoragePool::partition_demand(capacity)?;
        let (memory, _meta, target) = prepare_exact_partition(demand)?;
        let owner = PreparedRequestStoragePool::prepare(&memory, target, capacity)?;
        assert_eq!(owner.capacity().requests, 2);
        assert_eq!(owner.capacity().snapshots, 8);
        Ok(())
    }

    #[test]
    fn response_headers_pool_fits_exact_partition_demand() -> Result<(), MemoryError> {
        let demand = PreparedResponseHeadersPool::partition_demand(4)?;
        let (memory, _meta, target) = prepare_exact_partition(demand)?;
        let pool = PreparedResponseHeadersPool::prepare(&memory, target, 4)?;
        let _headers = pool.reserve()?;
        Ok(())
    }

    #[test]
    fn native_bytes_pool_fits_exact_partition_demand() -> Result<(), MemoryError> {
        let capacity = PreparedNativeBytesCapacity {
            buffers: 3,
            bytes_per_buffer: 128,
        };
        let demand = capacity.partition_demand()?;
        let (memory, _meta, target) = prepare_exact_partition(demand)?;
        let pool = PreparedNativeBytesPool::prepare(&memory, target, capacity)?;
        assert!(pool.actual_native_bytes().get() >= 3 * 128);
        Ok(())
    }

    #[test]
    fn body_channel_pool_fits_exact_partition_demand() -> Result<(), MemoryError> {
        let policy = BodyPolicy {
            frames: NonZeroUsize::MIN.saturating_add(1),
            chunk_bytes: NonZeroUsize::MIN.saturating_add(63),
        };
        let capacity = PreparedBodyChannelCapacity {
            channels: 2,
            payloads_per_channel: 2,
            writers_per_channel: 2,
            blocking_sinks_per_channel: 1,
        };
        let channel_demand =
            crate::prepared_streaming_channel::BodyChannelPool::demand(policy, capacity)?;
        let demand = capacity.partition_demand(policy)?;
        let (memory, meta, target) = prepare_exact_partition(demand)?;
        let cleanup_buffers = capacity.channels
            * (channel_demand.shutdown_cleanup_buffers_per_channel
                + channel_demand.receiver_cleanup_buffers_per_channel);
        let panic_slots = capacity.channels
            * (channel_demand.shutdown_diagnostics_per_channel
                + channel_demand.receiver_diagnostics_per_channel);
        let cleanup = PreparedCleanupConfig::new(
            PreparedCleanupPool::<effect::QueueError>::prepare(&memory, meta, cleanup_buffers, 4)?,
            memory.frames(
                meta,
                cleanup_buffers,
                PreparedCleanupPool::<effect::QueueError>::frame_layout(),
            )?,
        );
        let panics = PreparedPanicPool::prepare(
            &memory,
            meta,
            PreparedPanicConfig {
                slots: panic_slots,
                bytes_per_message: Bytes::new(32),
                overflow: PanicMessageOverflow::Summary,
            },
        )?;
        let pool = crate::prepared_streaming_channel::BodyChannelPool::prepare_owner(
            &memory, target, policy, capacity, &cleanup, &panics,
        )?;
        let _vacancy = pool.reserve()?;
        Ok(())
    }

    struct TestEnv {
        runtime: tokio::runtime::Handle,
        cancellation: effect::Cancellation,
        spawner: effect_tokio::TokioTasks,
    }
    impl crate::HasTokio for TestEnv {
        fn tokio(&self) -> &tokio::runtime::Handle {
            &self.runtime
        }
    }
    impl effect::HasCancellation for TestEnv {
        fn cancellation(&self) -> &effect::Cancellation {
            &self.cancellation
        }
    }
    impl effect::HasTaskSpawner for TestEnv {
        type Tasks = effect_tokio::TokioTasks;
        fn task_spawner(&self) -> &Self::Tasks {
            &self.spawner
        }
    }

    fn minimal_server() -> Result<Server<ServerError, TestEnv>, ServerError> {
        let policy = crate::server! {
            policy;
            body_policy: BodyPolicy {
                frames: NonZeroUsize::MIN,
                chunk_bytes: NonZeroUsize::MIN.saturating_add(63),
            },
            host_policy: HostPolicy {
                drain: Duration::from_millis(50),
            },
            native_error: core::convert::identity,
            on_error: |_| effect::effect_sync! { body: || crate::reply! { empty() }, },
        };
        let addr = SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), 0);
        let routes: Router<ServerError, TestEnv> = crate::router! {}?;
        let binding = crate::server! {
            request_binding;
            body: |_| {
                effect::effect_from_result! {
                    once;
                    result: Err(ServerError::Invalid("test binding".into())),
                }
            },
        };
        crate::server! {
            policy: policy,
            environment: binding,
            listen: addr,
            protocols: HttpProtocols::Http1,
            routes: routes,
        }
    }

    #[test]
    fn host_tables_fit_exact_partition_demand_and_require_prepared_storage()
    -> Result<(), MemoryError> {
        let capacity = PreparedHostCapacity {
            connections: 1,
            requests_per_connection: 1,
            children_per_connection: 2,
            terminal_origins: 1,
        };
        let controls = PreparedRequestControlCapacity {
            inner_responses: 1,
            classification_receivers: 3,
            classification_versions: 3,
            selection_receivers: 2,
            selection_versions: 2,
            body_records: PreparedHostExecutionDemand::BODY_RECORDS_PER_REQUEST,
            body_listeners: 2,
        };
        let demand =
            PreparedServer::<ServerError, TestEnv>::host_partition_demand_with_request_controls(
                capacity, controls, 0,
            )?;
        assert_eq!(
            demand.bytes,
            PreparedServer::<ServerError, TestEnv>::host_partition_bytes_with_request_controls(
                capacity, controls, 0
            )?
        );
        assert_eq!(
            PreparedServer::<ServerError, TestEnv>::request_control_startup_arc_controls(capacity)?,
            0
        );
        assert_eq!(
            PreparedServer::<ServerError, TestEnv>::request_control_startup_arc_controls_with(
                capacity, controls
            )?,
            0
        );
        assert_eq!(
            PreparedServer::<ServerError, TestEnv>::observer_batch_startup_arc_controls(),
            0
        );
        assert_eq!(PreparedConnectionTaskDemand::MIN_CONTEXTS, 2);
        assert_eq!(PreparedConnectionTaskDemand::MIN_LISTENERS, 2);

        let exec = PreparedServer::<ServerError, TestEnv>::host_execution_demand::<()>(
            capacity, controls, 0,
        )?;
        assert_eq!(
            exec.body_records_per_request,
            PreparedHostExecutionDemand::BODY_RECORDS_PER_REQUEST
        );
        assert_eq!(
            exec.request_snapshots_per_request,
            PreparedHostExecutionDemand::REQUEST_SNAPSHOTS_PER_REQUEST
        );
        assert!(exec.recipe_frame_layout.size() > 0);
        assert!(exec.work_frame_layout.size() > 0);
        assert!(exec.cleanup_run_frame_layout.size() > 0);
        assert!(exec.scope_callback_frame_layout.size() > 0);
        assert_eq!(exec.result_frames, 1);
        assert_eq!(exec.cleanup_return_listeners, 1);

        // Prepare host tables inside a partition of EXACTLY `demand.bytes`!
        let (memory, meta, target) = prepare_exact_partition(demand)?;
        let result_frames = memory.frames(
            meta,
            1,
            PreparedServer::<ServerError, TestEnv>::result_frame_layout::<()>(),
        )?;
        let cleanup = PreparedCleanupConfig::new(
            PreparedCleanupPool::<ServerError>::prepare_with_return_listeners(
                &memory, meta, 16, 4, 1,
            )?,
            memory.frames_with_return_listeners(
                meta,
                16,
                PreparedCleanupPool::<ServerError>::frame_layout(),
                1,
            )?,
        );
        let server = minimal_server().map_err(|_| MemoryError::InvalidLayout)?;
        let prepared = match crate::server! {
            source: server,
            memory: &memory,
            region: target,
            capacity: capacity,
            result_frames: result_frames,
            cleanup: cleanup,
            request_controls: controls,
        } {
            Ok(prepared) => prepared,
            Err(ServerError::Memory(error)) => return Err(error),
            Err(_) => return Err(MemoryError::InvalidLayout),
        };
        // Must reject missing prepared request_storage & response_headers instead of silent heap fallback.
        let scope_mem = crate::scope_test_memory::ScopeMemory::<TestEnv>::prepare()?;
        let missing = crate::server! {
            with_host;
            source: prepared,
            storage: &scope_mem.storage,
            execution: &scope_mem.execution,
            body: |_| effect::effect_sync! { body: || (), },
        };
        assert!(matches!(missing, Err(MemoryError::MissingRuntimeStorage)));
        Ok(())
    }

    #[cfg(feature = "websocket")]
    #[test]
    fn websocket_upgrade_memory_fits_exact_partition_demand_and_exposes_frame_layouts()
    -> Result<(), MemoryError> {
        let demand = crate::WebSocketUpgradeMemory::demand(2, 4)?;
        assert_eq!(
            demand.region_bytes,
            crate::WebSocketUpgradeMemory::storage_bytes(2, 4)?
        );
        assert_eq!(
            demand.partition,
            crate::WebSocketUpgradeMemory::partition_demand(2, 4)?
        );
        let (memory, _meta, target) = prepare_exact_partition(demand.partition)?;
        let upgrades = crate::WebSocketUpgradeMemory::prepare(&memory, target, 2, 4)?;
        let _cloned = upgrades.try_clone()?;

        let layouts = crate::WebSocketPolicy::<ServerError, TestEnv>::frame_layouts()?;
        assert!(layouts.transport_frame.size() >= layouts.socket_slot.size());
        assert!(layouts.transport_frame.size() >= layouts.send_half.size());
        assert!(layouts.transport_frame.size() >= layouts.receive_half.size());
        assert!(layouts.transport_frame.size() >= layouts.disposal_future.size());
        assert!(layouts.transport_frame.size() >= layouts.send_future.size());
        assert!(layouts.transport_frame.size() >= layouts.receive_future.size());
        assert!(layouts.transport_frame.size() >= layouts.close_future.size());
        assert_eq!(layouts.transport_frames_per_upgrade, 6);
        Ok(())
    }

    #[test]
    fn html_escaping_and_sse_cursor_zero_alloc_duplicate_check() -> Result<(), ServerError> {
        assert_eq!(
            crate::HtmlContent::text("a<b>c&d\"e'f").as_str(),
            "a&lt;b&gt;c&amp;d&quot;e&#39;f"
        );
        assert_eq!(crate::HtmlContent::text("plain").as_str(), "plain");

        let mut req = http::Request::new(axum::body::Body::empty());
        req.headers_mut()
            .append("last-event-id", http::HeaderValue::from_static("1"));
        req.headers_mut()
            .append("last-event-id", http::HeaderValue::from_static("2"));
        let cancel = effect::Cancellation::try_new().map_err(ServerError::Memory)?;
        let request = Request::from_native(req, cancel).map_err(ServerError::Memory)?;
        let policy = SsePolicy {
            frame_bytes: NonZeroUsize::MIN.saturating_add(63),
            cursor_bytes: NonZeroUsize::MIN.saturating_add(15),
        };
        assert!(matches!(
            sse_cursor(&request, policy),
            Err(ServerError::Duplicate(_))
        ));
        Ok(())
    }

    fn run_async<T>(
        future: impl std::future::Future<Output = Result<T, Box<dyn std::error::Error>>>,
    ) -> Result<T, Box<dyn std::error::Error>> {
        let runtime = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()?;
        runtime.block_on(future)
    }

    #[test]
    fn read_admitted_body_rejects_limit_exceeding_buffer_capacity()
    -> Result<(), Box<dyn std::error::Error>> {
        run_async(async {
            let region = RegionId(0);
            let bytes = Bytes::new(64 * 1024);
            let memory = MemoryPlan::new(
                bytes,
                &[Partition {
                    id: region,
                    capacity: bytes,
                }],
            )?
            .metadata(region)?
            .alignment(64)?
            .prepare()?;
            let pool = crate::PreparedEndpointBytePools::body_only(memory.buffers(
                region,
                1,
                Bytes::new(16),
            )?);
            let leases = pool.reserve(None)?;
            let cancel = effect::Cancellation::try_new()?;
            let req =
                Request::from_native(http::Request::new(axum::body::Body::from("hello")), cancel)?;
            req.install_endpoint_bytes(leases);
            let limit = BodyLimit::new(NonZeroUsize::MIN.saturating_add(31));
            let err = req.read_bytes(limit).await;
            assert!(matches!(
                err,
                Err(ServerError::Memory(MemoryError::ValueTooLarge {
                    requested,
                    capacity
                })) if requested.get() == 32 && capacity.get() == 16
            ));
            Ok(())
        })
    }

    #[test]
    fn multipart_policy_enforces_explicit_memory_bytes_and_max_headers()
    -> Result<(), Box<dyn std::error::Error>> {
        run_async(async {
            struct Sink;
            impl crate::MultipartFieldDestination for Sink {
                fn begin_field(&mut self, _name: &[u8]) -> Result<(), ServerError> {
                    Ok(())
                }
                fn append_field(&mut self, _bytes: &[u8]) -> Result<(), ServerError> {
                    Ok(())
                }
                fn finish_field(&mut self) -> Result<(), ServerError> {
                    Ok(())
                }
            }
            let body_text = concat!(
                "--b\r\n",
                "Content-Disposition: form-data; name=\"a\"\r\n",
                "X-Extra: one\r\n",
                "\r\n",
                "val\r\n",
                "--b--\r\n",
            );
            let build_req = || -> Result<Request, MemoryError> {
                let mut req = http::Request::new(axum::body::Body::from(body_text));
                req.headers_mut().insert(
                    http::header::CONTENT_TYPE,
                    http::HeaderValue::from_static("multipart/form-data; boundary=b"),
                );
                Request::from_native(req, effect::Cancellation::try_new()?)
            };
            let tight_headers = crate::MultipartPolicy {
                body: BodyLimit::new(NonZeroUsize::MIN.saturating_add(1023)),
                part_bytes: NonZeroUsize::MIN.saturating_add(1023),
                header_bytes: NonZeroUsize::MIN.saturating_add(1023),
                max_headers: NonZeroUsize::MIN,
                parts: NonZeroUsize::MIN.saturating_add(3),
                field_bytes: NonZeroUsize::MIN.saturating_add(1023),
                memory_bytes: NonZeroUsize::MIN.saturating_add(4095),
            };
            let err = build_req()?
                .read_accounted_multipart_into(
                    tight_headers,
                    NonZeroUsize::MIN.saturating_add(1023),
                    0,
                    &mut Sink,
                )
                .await;
            assert!(matches!(err, Err(ServerError::Limit(ref msg)) if msg == "multipart headers"));

            let tight_memory = crate::MultipartPolicy {
                max_headers: NonZeroUsize::MIN.saturating_add(15),
                memory_bytes: NonZeroUsize::MIN,
                ..tight_headers
            };
            let err = build_req()?
                .read_accounted_multipart_into(
                    tight_memory,
                    NonZeroUsize::MIN.saturating_add(1023),
                    0,
                    &mut Sink,
                )
                .await;
            assert!(matches!(err, Err(ServerError::Limit(ref msg)) if msg == "multipart memory"));

            let sufficient = crate::MultipartPolicy {
                max_headers: NonZeroUsize::MIN.saturating_add(15),
                memory_bytes: NonZeroUsize::MIN.saturating_add(4095),
                ..tight_headers
            };
            build_req()?
                .read_accounted_multipart_into(
                    sufficient,
                    NonZeroUsize::MIN.saturating_add(1023),
                    0,
                    &mut Sink,
                )
                .await?;
            Ok(())
        })
    }
}
