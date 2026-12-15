//! Upfront pure frame and partition demand calculators for prepared Effect Identity.
//!
//! Every layout and byte count in this module is derived strictly from Rust type
//! layouts, `effect` runtime frame invariants, and `RegionAllocator::fresh_partition_capacity`
//! without probing by constructing dummy `Effect`s or allocating from the global heap.

#[cfg(feature = "sqlx-turso")]
use effect::memory::{Buffer, SlotPool};
use effect::memory::{
    Bytes, FramePool, MemoryError, MetadataLock, RegionAllocator, RegionalOwner, RunFrames,
};
use effect::{Effect, Exit, NativeContext, PreparedProviderAdmission};
pub use effect_server::PartitionDemand;
use std::alloc::Layout;
use std::future::Future;
use std::mem::{MaybeUninit, align_of, size_of};
use std::sync::Arc;

/// Exact recipe-pool frame count and uniform frame layout required for one constructed Identity `Effect`.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct IdentityRecipeDemand {
    /// Exact number of recipe frames simultaneously retained while the constructed `Effect` is live.
    pub frame_count: usize,
    /// Smallest uniform padded `Layout` accommodating every recipe frame reserved by this operation.
    pub frame_layout: Layout,
}

impl IdentityRecipeDemand {
    /// Empty recipe demand requiring zero frames.
    pub const ZERO: Self = Self {
        frame_count: 0,
        frame_layout: Layout::new::<()>(),
    };

    /// Construct a recipe demand from an exact frame count and uniform frame layout.
    #[must_use]
    pub const fn new(frame_count: usize, frame_layout: Layout) -> Self {
        Self {
            frame_count,
            frame_layout,
        }
    }

    /// Combine two alternative recipe demands into the larger frame count and smallest uniform
    /// layout covering either.
    ///
    /// # Errors
    /// Returns `MemoryError::InvalidLayout` if the combined layout overflows.
    pub fn union(self, other: Self) -> Result<Self, MemoryError> {
        Ok(Self {
            frame_count: self.frame_count.max(other.frame_count),
            frame_layout: max_layout(self.frame_layout, other.frame_layout)?,
        })
    }

    /// Combine two simultaneously live recipe demands (adding frame counts and widening the layout).
    ///
    /// # Errors
    /// Returns `MemoryError::ArithmeticOverflow` or `MemoryError::InvalidLayout` if totals overflow.
    pub fn sequential_add(self, other: Self) -> Result<Self, MemoryError> {
        Ok(Self {
            frame_count: self
                .frame_count
                .checked_add(other.frame_count)
                .ok_or(MemoryError::ArithmeticOverflow)?,
            frame_layout: max_layout(self.frame_layout, other.frame_layout)?,
        })
    }

    /// Add `extra_frames` of `extra_layout` to this recipe demand.
    ///
    /// # Errors
    /// Returns `MemoryError::ArithmeticOverflow` or `MemoryError::InvalidLayout` if totals overflow.
    pub fn add_frames(
        self,
        extra_frames: usize,
        extra_layout: Layout,
    ) -> Result<Self, MemoryError> {
        self.sequential_add(Self::new(extra_frames, extra_layout))
    }

    /// Exact recipe-pool payload bytes (excluding region allocator headers/padding) for `instances`
    /// simultaneous recipes.
    ///
    /// # Errors
    /// Returns a layout or arithmetic-overflow error if the combined footprint cannot be represented.
    pub fn storage_bytes(self, instances: usize) -> Result<Bytes, MemoryError> {
        let frames = self
            .frame_count
            .checked_mul(instances)
            .ok_or(MemoryError::ArithmeticOverflow)?;
        FramePool::storage_bytes(frames, self.frame_layout)
    }

    /// Exact fresh-partition demand (including `RegionAllocator::fresh_partition_capacity` headers
    /// and sequential alignment padding) for a recipe `FramePool` holding `instances` simultaneous recipes.
    ///
    /// # Errors
    /// Returns a layout or arithmetic-overflow error if the combined footprint cannot be represented.
    pub fn partition_demand(self, instances: usize) -> Result<PartitionDemand, MemoryError> {
        let frames = self
            .frame_count
            .checked_mul(instances)
            .ok_or(MemoryError::ArithmeticOverflow)?;
        frame_pool_partition_demand(frames, self.frame_layout)
    }
}

/// Exact upfront recipe-pool and `RunFrames` (work, cleanup, detached cancellation) demand for
/// constructing and executing one Identity `Effect` without probing or heap fallback.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct IdentityOperationDemand {
    /// Recipe-pool frames consumed during `Effect` construction (and retained while live).
    pub recipe: IdentityRecipeDemand,
    /// Peak `RunFrames` work frames required by this operation itself (excluding root runner overhead).
    pub work_frames: usize,
    /// Smallest uniform padded `Layout` accommodating every `RunFrames` work frame for this operation.
    pub work_layout: Layout,
    /// Peak `RunFrames` cleanup frames required by this operation.
    pub cleanup_frames: usize,
    /// Smallest uniform padded `Layout` accommodating every `RunFrames` cleanup frame for this operation.
    pub cleanup_layout: Layout,
    /// Detached cancellation states reserved from `RunFrames` during this operation (0 listeners each).
    pub detached_cancellations: usize,
}

impl IdentityOperationDemand {
    /// Root `evaluate_frames` overhead (`1 ParallelContextReservation + 2 PreparedNestedReservation`).
    pub const ROOT_WORK_FRAMES: usize = 3;
    /// Peak work frames for `uninterruptible_with_storage`: while `RegionNativeStart` (1) and
    /// `finish` instrumentation (3) remain live during the start callback, reserving
    /// `ProtectedFinish` (1) and `ParallelContextReservation` (1) reaches `3 + 1 + 1 + 1 = 6`.
    pub const UNINTERRUPTIBLE_WORK_FRAMES: usize = 6;
    /// Peak cleanup frames inside `uninterruptible_with_storage(from_exit_future_with_context_with_storage)`:
    /// `try_protected()` switches to the cleanup pool where `start_context_future` reserves
    /// `2 FutureReservation` frames while `RegionNativeStart` (1) and `finish` instrumentation (3)
    /// are still live on the call stack (`3 + 1 + 2 = 6`).
    pub const UNINTERRUPTIBLE_CLEANUP_FRAMES: usize = 6;
    /// Detached cancellation state reserved by `Context::try_protected()` inside `uninterruptible_with_storage`.
    pub const UNINTERRUPTIBLE_DETACHED_CANCELLATIONS: usize = 1;
    /// Peak work frames for one `sync_with_storage` leaf (`1 ReservedSyncRun + 1 ReservedSyncCompletion + 4 InstrumentationReservation`).
    pub const SYNC_LEAF_WORK_FRAMES: usize = 6;
    /// Peak work frames for one `new_in` native leaf (`1 RegionNativeStart + 4 InstrumentationReservation`).
    pub const NATIVE_LEAF_WORK_FRAMES: usize = 5;
    /// Peak work frames for one `from_exit_future_with_context_with_storage` without `uninterruptible`
    /// (`3 finish instrumentation + 1 live RegionNativeStart + 2 FutureReservation = 6`).
    pub const CONTEXT_FUTURE_WORK_FRAMES: usize = 6;
    /// Work frames retained by one `flat_map_with_storage` (`3 InstrumentationReservation` frames in `finish`) while its successor runs.
    pub const COMPOSE_RETAINED_WORK_FRAMES: usize = 3;
    /// Work frames held active by one `flat_map_with_storage` (`RegionComposeNext` + 3 `InstrumentationReservation` frames) while its source runs.
    pub const COMPOSE_ACTIVE_WORK_FRAMES: usize = 4;
    /// Work frames held by one `flat_map_with_storage` during source start (`RegionComposeStart` + `RegionComposeNext` + 3 `finish`)
    /// or successor handoff (`Invoke` + `RegionComposeNext` + 3 `finish`).
    pub const COMPOSE_HANDOFF_WORK_FRAMES: usize = 5;
    /// Peak work frames on entry to `flat_map_with_storage` (`1 RegionComposeNext + 1 RegionComposeStart + 4 InstrumentationReservation`).
    pub const COMPOSE_ENTRY_WORK_FRAMES: usize = 6;

    /// Combine two alternative operation demands into the smallest envelope covering either.
    ///
    /// # Errors
    /// Returns `MemoryError::InvalidLayout` if any combined layout overflows.
    pub fn union(self, other: Self) -> Result<Self, MemoryError> {
        Ok(Self {
            recipe: self.recipe.union(other.recipe)?,
            work_frames: self.work_frames.max(other.work_frames),
            work_layout: max_layout(self.work_layout, other.work_layout)?,
            cleanup_frames: self.cleanup_frames.max(other.cleanup_frames),
            cleanup_layout: max_layout(self.cleanup_layout, other.cleanup_layout)?,
            detached_cancellations: self
                .detached_cancellations
                .max(other.detached_cancellations),
        })
    }

    /// Add standalone root runner demand for executing this `Effect` via `run_cancellable_with_frames`
    /// (`external_cancellation == true`) or `run_with_frames` (`external_cancellation == false`).
    ///
    /// # Errors
    /// Returns `MemoryError::ArithmeticOverflow` if frame or cancellation counts overflow.
    pub fn with_root_run(self, external_cancellation: bool) -> Result<Self, MemoryError> {
        Ok(Self {
            work_frames: self
                .work_frames
                .checked_add(Self::ROOT_WORK_FRAMES)
                .ok_or(MemoryError::ArithmeticOverflow)?,
            detached_cancellations: self
                .detached_cancellations
                .checked_add(usize::from(!external_cancellation))
                .ok_or(MemoryError::ArithmeticOverflow)?,
            ..self
        })
    }

    /// Exact fresh-partition demand for the recipe `FramePool` holding `instances` simultaneous recipes.
    ///
    /// # Errors
    /// Returns a layout or arithmetic-overflow error if the footprint cannot be represented.
    pub fn recipe_partition_demand(self, instances: usize) -> Result<PartitionDemand, MemoryError> {
        self.recipe.partition_demand(instances)
    }

    /// Exact fresh-partition demand for the `RunFrames` work `FramePool` for `concurrent_runs`.
    ///
    /// # Errors
    /// Returns a layout or arithmetic-overflow error if the footprint cannot be represented.
    pub fn work_partition_demand(
        self,
        concurrent_runs: usize,
    ) -> Result<PartitionDemand, MemoryError> {
        let frames = self
            .work_frames
            .checked_mul(concurrent_runs)
            .ok_or(MemoryError::ArithmeticOverflow)?;
        frame_pool_partition_demand(frames, self.work_layout)
    }

    /// Exact fresh-partition demand for the `RunFrames` cleanup `FramePool` for `concurrent_runs`.
    ///
    /// # Errors
    /// Returns a layout or arithmetic-overflow error if the footprint cannot be represented.
    pub fn cleanup_partition_demand(
        self,
        concurrent_runs: usize,
    ) -> Result<PartitionDemand, MemoryError> {
        let frames = self
            .cleanup_frames
            .checked_mul(concurrent_runs)
            .ok_or(MemoryError::ArithmeticOverflow)?;
        frame_pool_partition_demand(frames, self.cleanup_layout)
    }

    /// Exact fresh-partition demand for `RunFrames::with_cancellation` detached cancellation states.
    ///
    /// # Errors
    /// Returns a layout or arithmetic-overflow error if the footprint cannot be represented.
    pub fn cancellation_partition_demand(
        self,
        concurrent_runs: usize,
        listeners_per_cancellation: usize,
    ) -> Result<PartitionDemand, MemoryError> {
        let states = self
            .detached_cancellations
            .checked_mul(concurrent_runs)
            .ok_or(MemoryError::ArithmeticOverflow)?;
        if states == 0 {
            return Ok(PartitionDemand::ZERO);
        }
        let bytes = RunFrames::cancellation_partition_bytes(states, listeners_per_cancellation)?;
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

    /// Combined fresh-partition demand for `RunFrames` (work + cleanup + optional detached cancellations).
    ///
    /// # Errors
    /// Returns a layout or arithmetic-overflow error if the footprint cannot be represented.
    pub fn run_frames_partition_demand(
        self,
        concurrent_runs: usize,
        listeners_per_cancellation: usize,
    ) -> Result<PartitionDemand, MemoryError> {
        self.work_partition_demand(concurrent_runs)?
            .checked_add(self.cleanup_partition_demand(concurrent_runs)?)?
            .checked_add(
                self.cancellation_partition_demand(concurrent_runs, listeners_per_cancellation)?,
            )
    }

    /// Combined fresh-partition demand for both the recipe `FramePool` and `RunFrames`.
    ///
    /// # Errors
    /// Returns a layout or arithmetic-overflow error if the footprint cannot be represented.
    pub fn total_partition_demand(
        self,
        recipe_instances: usize,
        concurrent_runs: usize,
        listeners_per_cancellation: usize,
    ) -> Result<PartitionDemand, MemoryError> {
        self.recipe_partition_demand(recipe_instances)?.checked_add(
            self.run_frames_partition_demand(concurrent_runs, listeners_per_cancellation)?,
        )
    }
}

/// Exact fresh-partition demand for [`PreparedProviderAdmission::prepare`] with `listeners`
/// concurrent drain observers.
///
/// `PreparedProviderAdmission::prepare` performs 3 word-aligned `SlotPool` allocations
/// (`Event::listeners`, `Event::State`, and `Admission::State`).
///
/// # Errors
/// Returns a layout or arithmetic-overflow error if the demand cannot be represented.
pub fn prepared_provider_admission_partition_demand(
    listeners: usize,
) -> Result<PartitionDemand, MemoryError> {
    let payload = PreparedProviderAdmission::storage_bytes(listeners)?;
    let word = word_allocation_overhead()?;
    let bytes = payload.checked_add(word.checked_mul(3)?)?;
    Ok(PartitionDemand {
        bytes,
        alignment: align_of::<usize>(),
        allocations: 3,
    })
}

/// Exact per-allocation `RegionAllocator` header overhead for a word-aligned allocation.
pub(crate) fn word_allocation_overhead() -> Result<Bytes, MemoryError> {
    let word_charge = RegionAllocator::fresh_partition_capacity(Layout::new::<usize>())?.get();
    word_charge
        .checked_sub(size_of::<usize>())
        .map(Bytes::new)
        .ok_or(MemoryError::InvalidLayout)
}

/// Smallest padded `Layout` accommodating either `a` or `b`.
pub(crate) fn max_layout(a: Layout, b: Layout) -> Result<Layout, MemoryError> {
    let size = a.size().max(b.size());
    let align = a.align().max(b.align());
    Layout::from_size_align(size, align)
        .map(|layout| layout.pad_to_align())
        .map_err(|_| MemoryError::InvalidLayout)
}

/// Smallest padded `Layout` accommodating every layout in `layouts`.
pub(crate) fn layout_envelope(layouts: &[Layout]) -> Result<Layout, MemoryError> {
    let mut size = 0usize;
    let mut align = 1usize;
    for layout in layouts {
        size = size.max(layout.size());
        align = align.max(layout.align());
    }
    Layout::from_size_align(size, align)
        .map(|layout| layout.pad_to_align())
        .map_err(|_| MemoryError::InvalidLayout)
}

/// Exact fresh-partition demand for one `SlotPool<'static, T>` of `count` slots.
#[cfg(feature = "sqlx-turso")]
pub(crate) fn slot_pool_partition_demand<T>(count: usize) -> Result<PartitionDemand, MemoryError> {
    let size = SlotPool::<T>::storage_bytes(count)?.get();
    let align = align_of::<T>().max(align_of::<usize>());
    let layout = Layout::from_size_align(size, align).map_err(|_| MemoryError::InvalidLayout)?;
    PartitionDemand::for_layout(layout)
}

/// Exact fresh-partition demand for `PreparedMemory::buffers(region, count, bytes)`.
#[cfg(feature = "sqlx-turso")]
pub(crate) fn buffer_pool_partition_demand(
    count: usize,
    bytes: Bytes,
) -> Result<PartitionDemand, MemoryError> {
    let buffer_layout = Layout::array::<u8>(bytes.get()).map_err(|_| MemoryError::InvalidLayout)?;
    slot_pool_partition_demand::<Buffer<'static>>(count)?
        .checked_add(PartitionDemand::for_repeated_layout(buffer_layout, count)?)
}

/// Exact fresh-partition demand for `PreparedMemory::frames(region, count, layout)`.
pub(crate) fn frame_pool_partition_demand(
    count: usize,
    layout: Layout,
) -> Result<PartitionDemand, MemoryError> {
    // `FramePool::storage_bytes(count, Layout::new::<()>())` returns the exact `SlotPool<Cell>` slab bytes.
    let cells_size = FramePool::storage_bytes(count, Layout::new::<()>())?.get();
    let cells_layout = Layout::from_size_align(cells_size, align_of::<usize>())
        .map_err(|_| MemoryError::InvalidLayout)?;
    PartitionDemand::for_layout(cells_layout)?
        .checked_add(PartitionDemand::for_repeated_layout(layout, count)?)
}

/// Exact fresh-partition demand for one `RegionalOwner<T, RegionAllocator<'static>>`.
pub(crate) fn regional_owner_partition_demand<T>() -> Result<PartitionDemand, MemoryError> {
    PartitionDemand::for_layout(RegionalOwner::<T, RegionAllocator<'static>>::layout())
}

/// Exact recipe-pool `Layout` reserved by `Effect::from_exit_future_with_context_with_storage`
/// for contextual future factory `F` and error type `E`.
pub(crate) const fn context_future_recipe_layout<F, E>(_: &F) -> Layout {
    Layout::new::<(F, fn(MemoryError) -> E)>()
}

/// Exact recipe-pool `Layout` reserved by `Effect::uninterruptible_with_storage`.
pub(crate) const fn uninterruptible_recipe_layout<A, E, R>() -> Layout
where
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    Layout::new::<(Effect<A, E, R>, fn(MemoryError) -> E, fn(MemoryError) -> E)>()
}

/// Exact recipe-pool `Layout` reserved by `Effect::try_sync_once_with_storage` /
/// `Effect::from_result_once_with_storage`.
pub(crate) const fn try_sync_once_recipe_layout<F, M, E>() -> Layout {
    Layout::new::<(MetadataLock<MaybeUninit<(F, M)>>, fn(MemoryError) -> E)>()
}

/// Exact recipe-pool `Layout` reserved by `Effect::flat_map_with_storage`.
pub(crate) const fn composition_recipe_layout<A, E, R, F>() -> Layout
where
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    Layout::new::<(Effect<A, E, R>, F, fn(MemoryError) -> E)>()
}

/// Named trait alias allowing shared contextual future factory builders to return an opaque
/// `Fn(Arc<R>, NativeContext) -> Future` accepted by both `effect_future!` and
/// `Effect::stored_exit_future_with_context_layouts`.
pub(crate) trait ContextFutureFactory<A, E, R>:
    Fn(Arc<R>, NativeContext) -> Self::Future + Send + Sync + 'static
{
    /// Concrete future returned on each invocation.
    type Future: Future<Output = Exit<A, E>> + Send + 'static;
}

impl<A, E, R, F, P> ContextFutureFactory<A, E, R> for F
where
    F: Fn(Arc<R>, NativeContext) -> P + Send + Sync + 'static,
    P: Future<Output = Exit<A, E>> + Send + 'static,
{
    type Future = P;
}

/// Compute exact recipe, work, cleanup, and detached-cancellation demand for
/// `effect_uninterruptible! { storage, program: effect_future! { exit_with_context; storage, body: factory } }`
/// plus any additional recipe captures (`extra_recipe_frames` of `extra_recipe_layout`).
pub(crate) fn uninterruptible_context_future_demand<A, E, R, F, P>(
    factory: &F,
    extra_recipe_frames: usize,
    extra_recipe_layout: Layout,
) -> Result<IdentityOperationDemand, MemoryError>
where
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    F: Fn(Arc<R>, NativeContext) -> P + Send + Sync + 'static,
    P: Future<Output = Exit<A, E>> + Send + 'static,
{
    let sync_layout = Effect::<A, E, R>::sync_execution_layout()?;
    let (outer_pending, outer_completion) =
        Effect::<A, E, R>::stored_exit_future_with_context_layouts(factory);
    let cleanup_layout = layout_envelope(&[sync_layout, outer_pending, outer_completion])?;
    let recipe_frames = 2usize
        .checked_add(extra_recipe_frames)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let recipe_layout = layout_envelope(&[
        context_future_recipe_layout::<F, E>(factory),
        uninterruptible_recipe_layout::<A, E, R>(),
        extra_recipe_layout,
    ])?;
    Ok(IdentityOperationDemand {
        recipe: IdentityRecipeDemand::new(recipe_frames, recipe_layout),
        work_frames: IdentityOperationDemand::UNINTERRUPTIBLE_WORK_FRAMES,
        work_layout: sync_layout,
        cleanup_frames: IdentityOperationDemand::UNINTERRUPTIBLE_CLEANUP_FRAMES,
        cleanup_layout,
        detached_cancellations: IdentityOperationDemand::UNINTERRUPTIBLE_DETACHED_CANCELLATIONS,
    })
}
