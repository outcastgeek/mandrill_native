"""Physical storage, reservations and admission."""

from .cleanup import (
    PreparedCleanupPool,
    PreparedCleanupConfig,
    PreparedCleanupReservation,
    PreparedCleanupAccumulator,
    PreparedExitMapper,
    CleanupReturnWaiter,
)

from .program import ProgramAllocator
from .region import RegionAllocator
from .region_allocation import RegionAllocation
from .region_demand import RegionAllocationDemand
from .payload import (
    PreparedPayloadPool,
    PreparedPayloadReservation,
    PreparedPayloadLink,
    PreparedPayloadView,
    PublishedLinks,
    validate_payload_links,
)
from .layout import MemoryLayout
from .program_usage import ProgramAllocatorUsage, ProgramAllocatorTraffic

from .storage import (
    BorrowedLease,
    BorrowedMemory,
    BorrowedReservation,
    BorrowedSharedSlot,
    BufferLease,
    CACHE_LINE_ALIGNMENT,
    ErasedLease,
    HasMemory,
    MemoryError,
    MemoryPlan,
    MemoryReport,
    MemoryUsage,
    Partition,
    PoolLease,
    PreparedMemory,
    Region,
    RegionKey,
    Reservation,
    ReturnListenerPool,
    ReturnSubscription,
    ReturnWaker,
    SealedPlan,
    SealedRegion,
    SharedErasedLease,
    SharedSlot,
    SlotLease,
    SlotPool,
)
from .storage import PhysicalPoolLease
from .resource_admission import (
    CapacityUnit,
    ResourceCapacity,
    Admission,
    AdmissionUsage,
    AdmissionBundle,
    BackedAdmission,
)
from .ffi_bridge import (
    FFI_STATUS_MEMORY_BUDGET,
    FFI_STATUS_MEMORY_CLOSED,
    FFI_STATUS_MEMORY_NO_SLOT,
    FFI_STATUS_MEMORY_TOO_LARGE,
    FFI_STATUS_OK,
    FfiAllocateFn,
    FfiAllocatorVTable,
    FfiDeallocateFn,
    FfiDropCtxFn,
    FfiWakeFn,
    MojoWakeBox,
    RustWakeSlot,
    export_ffi_region_allocator,
    notify_rust_wake_slot,
    pin_in_memory,
    pinned_ptr,
    unpin_and_drop,
    wake_mojo_from_rust,
)
