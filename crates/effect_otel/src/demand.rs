//! Exact fresh-partition demand accounting over `RegionAllocator::fresh_partition_capacity`.

use effect::memory::{
    Buffer, Bytes, FramePool, MemoryError, RegionAllocator, RegionalOwner, SlotPool,
};
use std::alloc::Layout;
use std::mem::{align_of, size_of};

/// Exact checked regional demand for preparing an OpenTelemetry storage component
/// inside a fresh aligned `RegionAllocator` partition.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct PartitionDemand {
    /// Exact payload bytes excluding region allocator headers, block rounding,
    /// and sequential alignment padding.
    pub storage_bytes: Bytes,
    /// Exact minimum partition capacity including region allocator headers,
    /// block rounding, and worst-case sequential alignment padding for every
    /// internal regional allocation.
    pub partition_bytes: Bytes,
    /// Minimum required alignment for the backing partition and `MemoryPlan`.
    pub alignment: usize,
    /// Exact number of non-zero regional allocations performed during preparation.
    pub allocations: usize,
}

impl PartitionDemand {
    /// Empty demand with natural word alignment and zero bytes/allocations.
    pub const ZERO: Self = Self {
        storage_bytes: Bytes::new(0),
        partition_bytes: Bytes::new(0),
        alignment: align_of::<usize>(),
        allocations: 0,
    };

    /// Combine two independent partition demands with checked arithmetic.
    ///
    /// # Errors
    /// Returns `MemoryError::ArithmeticOverflow` if byte or allocation totals overflow.
    pub fn checked_add(self, other: Self) -> Result<Self, MemoryError> {
        Ok(Self {
            storage_bytes: self.storage_bytes.checked_add(other.storage_bytes)?,
            partition_bytes: self.partition_bytes.checked_add(other.partition_bytes)?,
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
            storage_bytes: self.storage_bytes.checked_mul(factor)?,
            partition_bytes: self.partition_bytes.checked_mul(factor)?,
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
    /// guaranteed never to underestimate even when preceded by other allocations
    /// in the same `RegionAllocator` partition.
    ///
    /// # Errors
    /// Returns `MemoryError::InvalidLayout` or `MemoryError::ArithmeticOverflow` if
    /// the layout or allocator prefix charge cannot be represented.
    pub fn for_layout(layout: Layout) -> Result<Self, MemoryError> {
        if layout.size() == 0 {
            return Ok(Self {
                storage_bytes: Bytes::new(0),
                partition_bytes: Bytes::new(0),
                alignment: layout.align().max(align_of::<usize>()),
                allocations: 0,
            });
        }
        let partition_bytes = sequential_allocation_charge(layout)?;
        Ok(Self {
            storage_bytes: Bytes::new(layout.size()),
            partition_bytes,
            alignment: layout.align().max(align_of::<usize>()),
            allocations: 1,
        })
    }

    /// Exact sequential charge for `count` identical regional allocations of `layout`.
    ///
    /// # Errors
    /// Returns `MemoryError::InvalidLayout` or `MemoryError::ArithmeticOverflow` if
    /// the layout or scaled charge cannot be represented.
    pub fn for_repeated_layout(layout: Layout, count: usize) -> Result<Self, MemoryError> {
        Self::for_layout(layout)?.checked_mul(count)
    }
}

/// Exact worst-case sequential charge for one allocation of `layout` in a
/// `RegionAllocator` partition, derived strictly from
/// `RegionAllocator::fresh_partition_capacity` and `align_of::<usize>()`.
pub fn sequential_allocation_charge(layout: Layout) -> Result<Bytes, MemoryError> {
    if layout.size() == 0 {
        return Ok(Bytes::new(0));
    }
    let fresh = RegionAllocator::fresh_partition_capacity(layout)?.get();
    let header = word_allocation_overhead()?.get();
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
pub fn word_allocation_overhead() -> Result<Bytes, MemoryError> {
    let word_charge = RegionAllocator::fresh_partition_capacity(Layout::new::<usize>())?.get();
    word_charge
        .checked_sub(size_of::<usize>())
        .map(Bytes::new)
        .ok_or(MemoryError::InvalidLayout)
}

/// Exact sequential demand for a `SlotPool<T>` of `count` slots.
pub fn slot_pool_demand<T>(count: usize) -> Result<PartitionDemand, MemoryError> {
    let size = SlotPool::<T>::storage_bytes(count)?.get();
    let align = align_of::<T>().max(align_of::<usize>());
    let layout = Layout::from_size_align(size, align).map_err(|_| MemoryError::InvalidLayout)?;
    PartitionDemand::for_layout(layout)
}

/// Exact sequential demand for a `FixedVector<T>` of `capacity` elements.
pub fn fixed_vector_demand<T>(capacity: usize) -> Result<PartitionDemand, MemoryError> {
    let layout = Layout::array::<T>(capacity).map_err(|_| MemoryError::InvalidLayout)?;
    PartitionDemand::for_layout(layout)
}

/// Exact sequential demand for one `RegionalOwner<T, RegionAllocator<'static>>`.
pub fn regional_owner_demand<T>() -> Result<PartitionDemand, MemoryError> {
    PartitionDemand::for_layout(RegionalOwner::<T, RegionAllocator<'static>>::layout())
}

/// Exact sequential demand for a `FramePool` with `count` frames of `layout` and `0` return listeners.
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
    PartitionDemand::for_layout(cells_layout)?
        .checked_add(PartitionDemand::for_repeated_layout(layout, count)?)
}

/// Exact sequential demand for `PreparedMemory::buffers(region, count, bytes_per_buffer)`.
pub fn buffer_pool_demand(
    count: usize,
    bytes_per_buffer: Bytes,
) -> Result<PartitionDemand, MemoryError> {
    let buffer_layout =
        Layout::array::<u8>(bytes_per_buffer.get()).map_err(|_| MemoryError::InvalidLayout)?;
    slot_pool_demand::<Buffer<'static>>(count)?
        .checked_add(PartitionDemand::for_repeated_layout(buffer_layout, count)?)
}

/// Exact sequential demand for a fixed set of `allocations` word-aligned slabs
/// whose exact combined payload size (each already word-aligned) is `storage_bytes`.
pub fn word_aligned_slabs_demand(
    storage_bytes: Bytes,
    allocations: usize,
) -> Result<PartitionDemand, MemoryError> {
    let partition_bytes =
        storage_bytes.checked_add(word_allocation_overhead()?.checked_mul(allocations)?)?;
    Ok(PartitionDemand {
        storage_bytes,
        partition_bytes,
        alignment: align_of::<usize>(),
        allocations,
    })
}

/// Minimal compile-time layout envelope covering `left` and `right` without panicking.
pub const fn layout_union(left: Layout, right: Layout) -> Layout {
    let align = if left.align() >= right.align() {
        left.align()
    } else {
        right.align()
    };
    let size = if left.size() >= right.size() {
        left.size()
    } else {
        right.size()
    };
    let padded = (size + (align - 1)) & !(align - 1);
    match Layout::from_size_align(padded, align) {
        Ok(layout) => layout,
        Err(_) => left,
    }
}
