use std::fmt;

/// Exact bytes. Decimal and binary constructors use checked arithmetic.
#[derive(Clone, Copy, Debug, Default, Eq, Ord, PartialEq, PartialOrd)]
pub struct Bytes(
    #[doc = "Byte quantity represented without implicit allocation or unit conversion."] usize,
);

impl From<usize> for Bytes {
    /// Preserve the source byte count or memory failure in its typed wrapper.
    fn from(value: usize) -> Self {
        Self::new(value)
    }
}

impl Bytes {
    #[must_use]
    /// Wrap an exact byte count without applying a unit conversion.
    pub const fn new(bytes: usize) -> Self {
        Self(bytes)
    }
    #[must_use]
    /// Return the exact underlying byte count.
    pub const fn get(self) -> usize {
        self.0
    }
    ///
    /// # Errors
    /// Returns `MemoryError::ArithmeticOverflow` if scaling to bytes exceeds `usize`.
    pub const fn kib(value: usize) -> Result<Self, MemoryError> {
        Self::new(value).checked_mul(1024)
    }
    ///
    /// # Errors
    /// Returns `MemoryError::ArithmeticOverflow` if scaling to bytes exceeds `usize`.
    pub const fn mib(value: usize) -> Result<Self, MemoryError> {
        Self::new(value).checked_mul(1024 * 1024)
    }
    ///
    /// # Errors
    /// Returns `MemoryError::ArithmeticOverflow` if scaling to bytes exceeds `usize`.
    pub const fn kb(value: usize) -> Result<Self, MemoryError> {
        Self::new(value).checked_mul(1000)
    }
    ///
    /// # Errors
    /// Returns `MemoryError::ArithmeticOverflow` if scaling to bytes exceeds `usize`.
    pub const fn mb(value: usize) -> Result<Self, MemoryError> {
        Self::new(value).checked_mul(1000 * 1000)
    }
    ///
    /// # Errors
    /// Returns `MemoryError::ArithmeticOverflow` if the byte sum exceeds `usize`.
    pub const fn checked_add(self, other: Self) -> Result<Self, MemoryError> {
        match self.0.checked_add(other.0) {
            Some(value) => Ok(Self(value)),
            None => Err(MemoryError::ArithmeticOverflow),
        }
    }
    ///
    /// # Errors
    /// Returns `MemoryError::ArithmeticOverflow` if the byte product exceeds `usize`.
    pub const fn checked_mul(self, count: usize) -> Result<Self, MemoryError> {
        match self.0.checked_mul(count) {
            Some(value) => Ok(Self(value)),
            None => Err(MemoryError::ArithmeticOverflow),
        }
    }
}

/// Numeric identity within a memory plan; no dynamically allocated labels.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct RegionId(
    #[doc = "Stable region identifier value used to match configured partitions."] pub u32,
);

/// Explicit execution policy. Neither policy grows backing storage.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum MemoryPolicy {
    /// Allocation requests are permitted only before sealing. Prepared owners
    /// remain usable afterwards; higher-level pools lease those existing owners.
    PreparedReuse,
    /// Execution may fallibly allocate and recycle within the fixed region.
    BoundedAllocation,
}

/// A partition's complete storage allowance, including its allocation headers
/// and padding. Payload demand must not assume this bookkeeping is free.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct Partition {
    /// Identity used to select this partition in the memory plan.
    pub id: RegionId,
    /// Complete byte allowance available to this partition.
    pub capacity: Bytes,
}

/// Errors remain ordinary typed outcomes; no overload path aborts on OOM.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum MemoryError {
    /// Byte or capacity arithmetic cannot be represented by the host size type.
    ArithmeticOverflow,
    /// Retaining another shared owner would exceed its admitted owner count.
    OwnerLimit,
    /// No prepared cell is available for this operation.
    NoSlot,
    /// The backing collection refused its requested reservation.
    CollectionReservationFailed,
    /// The resource is currently held by an incompatible operation.
    Busy,
    /// A text operation would split a UTF-8 code point.
    InvalidUtf8Boundary,
    /// The requested slice or buffer range is invalid.
    InvalidRange,
    /// Execution requires runtime storage that was not supplied.
    MissingRuntimeStorage,
    /// The selected execution shape cannot satisfy the prepared run contract.
    UnsupportedRunContract,
    /// An affine construction binding was supplied more than once.
    ConstructionAlreadyBound,
    /// An affine construction binding was used before publication.
    ConstructionUnbound,
    /// A construction key appears more than once in the binding set.
    ConstructionDuplicateKey(
        #[doc = "Typed value retained by this memory capability or diagnostic."] u64,
    ),
    /// A required construction key is absent from the binding set.
    ConstructionMissingKey(
        #[doc = "Typed value retained by this memory capability or diagnostic."] u64,
    ),
    /// The value bound to a construction key has an incompatible type.
    ConstructionTypeMismatch(
        #[doc = "Typed value retained by this memory capability or diagnostic."] u64,
    ),
    /// The affine value for this construction key was already claimed.
    ConstructionAlreadyClaimed(
        #[doc = "Typed value retained by this memory capability or diagnostic."] u64,
    ),
    /// Two incompatible control roles would alias the same physical pool.
    ControlPoolAlias,
    /// The requested value does not fit its admitted physical storage.
    ValueTooLarge {
        /// Bytes needed to store the value.
        requested: Bytes,
        /// Bytes admitted for the value.
        capacity: Bytes,
    },
    /// The requested resource count exceeds the available admitted capacity.
    CapacityExceeded {
        /// Resource index whose capacity was exceeded.
        resource: usize,
        /// Number of resource units requested.
        requested: usize,
        /// Number of resource units currently available.
        available: usize,
        /// Whether the exhausted units are control storage.
        control: bool,
    },
    /// The requested allocation layout cannot be represented.
    InvalidLayout,
    /// The memory plan declares the same region identity more than once.
    DuplicateRegion(
        #[doc = "Stable region identifier value used to match configured partitions."] RegionId,
    ),
    /// The requested region identity is absent from the memory plan.
    UnknownRegion(
        #[doc = "Stable region identifier value used to match configured partitions."] RegionId,
    ),
    /// The required managed storage exceeds the supplied budget.
    BudgetExceeded {
        /// Bytes required by the requested plan.
        required: Bytes,
        /// Bytes supplied by the selected budget.
        available: Bytes,
    },
    /// The backing allocator refused preparation of the region block.
    BackingAllocationFailed,
    /// The allocator returned a block larger than the admitted budget.
    BackingExceedsBudget {
        /// Allocator-visible size of the returned block.
        returned: Bytes,
        /// Maximum backing size admitted by the caller.
        budget: Bytes,
    },
    /// The requested alignment exceeds the backing provider guarantee.
    UnsupportedAlignment {
        /// Alignment required by the requested layout.
        requested: usize,
        /// Maximum alignment supported by the backing provider.
        supported: usize,
    },
    /// Preparation attempted to allocate after the memory plan was sealed.
    Sealed,
    /// The operation requires a sealed memory plan.
    NotSealed,
    /// The region policy permits preparation-time allocation only.
    PreparedOnly,
    /// The storage owner has closed admission.
    Closed,
    /// The selected region has insufficient free storage for the request.
    Exhausted {
        /// Region unable to satisfy this request.
        region: RegionId,
        /// Payload byte count of the refused allocation.
        requested: Bytes,
    },
}

impl fmt::Display for MemoryError {
    /// Format the retained memory error or ownership value through its typed representation.
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(formatter, "memory: {self:?}")
    }
}
impl std::error::Error for MemoryError {}

/// Startup layout accounting. All fields describe the allocator-visible block,
/// not malloc rounding, process RSS, native provider memory or thread stacks.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct MemoryReport {
    /// Declared managed-region budget (not an admission quota).
    pub reserved: Bytes,
    /// Allocator-visible owned block, or exclusively borrowed region bytes.
    /// Includes control, padding and unassigned capacity; not RSS/page commitment.
    pub committed: Bytes,
    /// Compatibility name for committed. Breakdown fields sum to this total.
    pub backing: Bytes,
    /// Bytes occupied by allocator control records.
    pub control: Bytes,
    /// Bytes assigned to partition storage spans.
    pub partition_storage: Bytes,
    /// Alignment padding between allocator-visible storage areas.
    pub padding: Bytes,
    /// Backed bytes not assigned to control records or partitions.
    pub unassigned: Bytes,
    /// Alignment guaranteed for the allocator-visible backing block.
    pub alignment: usize,
}

/// A synchronized partition snapshot; rejected counts saturate rather than wrap.
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub struct MemoryUsage {
    /// Declared partition allowance, including any charged shared metadata.
    pub reserved: Bytes,
    /// Usable fixed partition span, already backed at preparation.
    pub committed: Bytes,
    /// Subset of `active_backing` held at explicit retention/share boundaries.
    pub retained_backing: Bytes,
    /// Largest observed retained-backing charge.
    pub high_water_retained: Bytes,
    /// Requested sizes of all live nonzero allocations, including idle pools.
    pub active_payload: Bytes,
    /// Full live free-list charges, including `retained_backing` (not additive).
    pub active_backing: Bytes,
    /// Largest observed total live backing charge.
    pub high_water_backing: Bytes,
    /// Number of currently live nonzero allocations.
    pub active_allocations: usize,
    /// Saturating count of refused allocation requests.
    pub rejected_allocations: usize,
}
