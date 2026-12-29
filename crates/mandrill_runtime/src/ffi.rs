//! Shared C-ABI marshaling helpers, canonical status mapping, regional byte-payload
//! storage, and panic-guarded `run_ffi` / `run_ffi_rt` entry wrappers.

use crate::abi::{MandrillRuntime, MandrillStatus, MandrillSubsystem};
use crate::runtime::MandrillRuntimeInner;
use effect::Defect;
use effect::memory::{Allocation, FixedIndex, FixedVector, MemoryError, MetadataLock, RegionAllocator};
use effect_tracing::native::with_default as with_tracing_default;
use native_interop::{BorrowedSlice, catch_ffi};
use std::alloc::Layout;
use std::sync::atomic::{AtomicU64, Ordering};

/// Canonical error carrier across `mandrill_runtime` modules.
pub type BridgeResult<T> = Result<T, (MandrillStatus, &'static str)>;

/// Map any `effect::memory::MemoryError` to its exact `MandrillStatus` code.
#[must_use]
pub const fn map_memory_status(err: MemoryError) -> MandrillStatus {
    match err {
        MemoryError::NoSlot | MemoryError::OwnerLimit | MemoryError::CapacityExceeded { .. } => {
            MandrillStatus::NoSlot
        }
        MemoryError::Closed | MemoryError::Sealed | MemoryError::PreparedOnly => {
            MandrillStatus::Closed
        }
        MemoryError::BudgetExceeded { .. }
        | MemoryError::Exhausted { .. }
        | MemoryError::ValueTooLarge { .. }
        | MemoryError::BackingAllocationFailed
        | MemoryError::BackingExceedsBudget { .. }
        | MemoryError::CollectionReservationFailed => MandrillStatus::MemoryUnderbudget,
        MemoryError::InvalidLayout
        | MemoryError::InvalidRange
        | MemoryError::InvalidUtf8Boundary
        | MemoryError::DuplicateRegion(_)
        | MemoryError::UnknownRegion(_)
        | MemoryError::UnsupportedAlignment { .. }
        | MemoryError::UnsupportedRunContract
        | MemoryError::ArithmeticOverflow => MandrillStatus::InvalidConfig,
        MemoryError::Busy
        | MemoryError::NotSealed
        | MemoryError::MissingRuntimeStorage
        | MemoryError::ConstructionAlreadyBound
        | MemoryError::ConstructionUnbound
        | MemoryError::ConstructionDuplicateKey(_)
        | MemoryError::ConstructionMissingKey(_)
        | MemoryError::ConstructionTypeMismatch(_)
        | MemoryError::ConstructionAlreadyClaimed(_)
        | MemoryError::ControlPoolAlias => MandrillStatus::InternalDefect,
    }
}

/// Map a runtime `Defect` to its canonical `MandrillStatus`.
#[must_use]
pub fn map_defect_status(defect: &Defect) -> MandrillStatus {
    let msg = defect.message();
    if msg.contains("memory") || msg.contains("budget") {
        MandrillStatus::MemoryUnderbudget
    } else if msg.contains("closed") || msg.contains("shutdown") {
        MandrillStatus::Closed
    } else {
        MandrillStatus::InternalDefect
    }
}

/// Borrow a live opaque `MandrillRuntime` pointer.
///
/// # Safety
/// `ptr` must be null or point to a live `MandrillRuntimeInner` created by `mandrill_runtime_create`.
pub unsafe fn borrow_runtime<'a>(
    ptr: *mut MandrillRuntime,
) -> Result<&'a MandrillRuntimeInner, MandrillStatus> {
    if ptr.is_null() {
        return Err(MandrillStatus::InvalidArg);
    }
    // SAFETY: caller guarantees `ptr` points to a live `MandrillRuntimeInner`.
    Ok(unsafe { &*ptr.cast::<MandrillRuntimeInner>() })
}

/// Borrow a raw C byte buffer safely.
///
/// # Safety
/// When `len > 0`, `ptr` must be non-null and valid for reads of `len` bytes for `'a`.
pub const unsafe fn read_bytes<'a>(
    ptr: *const u8,
    len: usize,
) -> Result<&'a [u8], MandrillStatus> {
    if len == 0 {
        return Ok(&[]);
    }
    if ptr.is_null() {
        return Err(MandrillStatus::InvalidArg);
    }
    // SAFETY: caller guarantees `ptr..ptr+len` is valid for `'a`.
    Ok(unsafe { core::slice::from_raw_parts(ptr, len) })
}

/// Borrow a raw C UTF-8 string slice safely.
///
/// # Safety
/// Same as [`read_bytes`].
pub unsafe fn read_utf8<'a>(ptr: *const u8, len: usize) -> Result<&'a str, MandrillStatus> {
    // SAFETY: forwarded to `read_bytes`.
    let bytes = unsafe { read_bytes(ptr, len)? };
    core::str::from_utf8(bytes).map_err(|_| MandrillStatus::InvalidArg)
}

/// Borrow a `BorrowedSlice<u8>` as `&[u8]`.
///
/// # Safety
/// `slice` must satisfy `read_bytes` for its `data`/`length`.
pub const unsafe fn read_slice<'a>(slice: BorrowedSlice<u8>) -> Result<&'a [u8], MandrillStatus> {
    // SAFETY: forwarded from caller.
    unsafe { read_bytes(slice.data, slice.length) }
}

/// Borrow a `BorrowedSlice<u8>` as `&str`.
///
/// # Safety
/// `slice` must satisfy `read_bytes` for its `data`/`length`.
pub unsafe fn read_slice_utf8<'a>(slice: BorrowedSlice<u8>) -> Result<&'a str, MandrillStatus> {
    // SAFETY: forwarded from caller.
    unsafe { read_utf8(slice.data, slice.length) }
}

/// Pre-flight output buffer validation for side-effecting mutating FFI endpoints (ACL2 Domain 9):
/// rejects null pointers or 0-capacity probes BEFORE mutating DB/session state so callers never
/// trigger duplicate mutations on retry.
pub const fn require_writable_out_buf(
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> Result<(), MandrillStatus> {
    if out_len.is_null() || out_ptr.is_null() || out_cap == 0 {
        return Err(MandrillStatus::InvalidArg);
    }
    Ok(())
}

/// Write `src` into a caller-supplied two-phase resizable output buffer.
///
/// Always records `src.len()` into `*out_len`. Returns `MemoryUnderbudget` when `out_cap < src.len()`.
///
/// # Safety
/// `out_len` must be non-null and writable; when `out_cap > 0`, `out_ptr` must be writable for `out_cap` bytes.
pub const unsafe fn write_out_bytes(
    src: &[u8],
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> Result<(), MandrillStatus> {
    if out_len.is_null() {
        return Err(MandrillStatus::InvalidArg);
    }
    // SAFETY: `out_len` checked non-null and guaranteed writable by caller.
    unsafe { out_len.write(src.len()) };
    if src.is_empty() {
        return Ok(());
    }
    if out_cap < src.len() {
        return Err(MandrillStatus::MemoryUnderbudget);
    }
    if out_ptr.is_null() {
        return Err(MandrillStatus::InvalidArg);
    }
    // SAFETY: `out_ptr` is non-null with at least `src.len()` writable bytes.
    unsafe { core::ptr::copy_nonoverlapping(src.as_ptr(), out_ptr, src.len()) };
    Ok(())
}

/// Write a UTF-8 string into a two-phase resizable output buffer.
///
/// # Safety
/// Same as [`write_out_bytes`].
pub const unsafe fn write_out_str(
    src: &str,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> Result<(), MandrillStatus> {
    // SAFETY: forwarded to `write_out_bytes`.
    unsafe { write_out_bytes(src.as_bytes(), out_ptr, out_cap, out_len) }
}

/// Caller-owned two-phase output buffer descriptor for `write_two_out_bytes`.
pub struct OutBuf<'a> {
    pub src: &'a [u8],
    pub ptr: *mut u8,
    pub cap: usize,
    pub len: *mut usize,
}

/// Write two output buffers atomically, reporting both exact lengths on underbudget in one round-trip.
///
/// # Safety
/// Both `len` pointers must be non-null and writable; non-empty capacities must have valid writable pointers.
pub const unsafe fn write_two_out_bytes(
    first: &OutBuf<'_>,
    second: &OutBuf<'_>,
) -> Result<(), MandrillStatus> {
    if first.len.is_null() || second.len.is_null() {
        return Err(MandrillStatus::InvalidArg);
    }
    // SAFETY: both length pointers checked non-null and guaranteed writable.
    unsafe {
        first.len.write(first.src.len());
        second.len.write(second.src.len());
    }
    if first.cap < first.src.len() || second.cap < second.src.len() {
        return Err(MandrillStatus::MemoryUnderbudget);
    }
    if !first.src.is_empty() {
        if first.ptr.is_null() {
            return Err(MandrillStatus::InvalidArg);
        }
        // SAFETY: `first.ptr` has at least `first.src.len()` writable bytes.
        unsafe { core::ptr::copy_nonoverlapping(first.src.as_ptr(), first.ptr, first.src.len()) };
    }
    if !second.src.is_empty() {
        if second.ptr.is_null() {
            return Err(MandrillStatus::InvalidArg);
        }
        // SAFETY: `second.ptr` has at least `second.src.len()` writable bytes.
        unsafe {
            core::ptr::copy_nonoverlapping(second.src.as_ptr(), second.ptr, second.src.len());
        }
    }
    Ok(())
}

/// Write a scalar value into `*out`, rejecting null pointers.
///
/// # Safety
/// `out` must be null or aligned and writable for one `T`.
pub unsafe fn write_out_scalar<T>(out: *mut T, value: T) -> Result<(), MandrillStatus> {
    if out.is_null() {
        return Err(MandrillStatus::InvalidArg);
    }
    // SAFETY: non-null writable pointer guaranteed by caller.
    unsafe { out.write(value) };
    Ok(())
}

/// Regional byte-payload pin table backed by `FixedIndex<'static, u64, Allocation<'static>>`.
///
/// Holds pinned regional payload allocations transferred through `MandrillEvent::payload_ptr`
/// until the Common Lisp consumer explicitly calls `mandrill_event_release_payload`.
pub struct RegionalByteStore {
    allocator: RegionAllocator<'static>,
    next_id: AtomicU64,
    entries: MetadataLock<FixedIndex<'static, u64, Allocation<'static>>>,
}

impl RegionalByteStore {
    pub fn prepare(
        allocator: RegionAllocator<'static>,
        capacity: usize,
    ) -> Result<Self, MemoryError> {
        let index = FixedIndex::prepare(allocator.try_clone()?, capacity)?;
        Ok(Self {
            allocator,
            next_id: AtomicU64::new(1),
            entries: MetadataLock::new(index),
        })
    }

    /// Pin `bytes` inside the configured region and return `(resource_id, ptr, len)`.
    pub fn pin(&self, bytes: &[u8]) -> Result<(u64, *const u8, u32), MandrillStatus> {
        let len_u32 = u32::try_from(bytes.len()).map_err(|_| MandrillStatus::InvalidArg)?;
        if bytes.is_empty() {
            return Ok((0, core::ptr::null(), 0));
        }
        let layout =
            Layout::from_size_align(bytes.len(), 1).map_err(|_| MandrillStatus::InvalidArg)?;
        let mut allocation = self
            .allocator
            .allocate_bytes(layout)
            .map_err(map_memory_status)?;
        allocation.copy_from_slice(bytes);
        let ptr = allocation.as_ptr();
        let id = self.next_id.fetch_add(1, Ordering::Relaxed);
        let inserted = self.entries.with(|idx| idx.insert(id, allocation));
        match inserted {
            Ok(_) => Ok((id, ptr, len_u32)),
            Err((_, dropped)) => {
                drop(dropped);
                Err(MandrillStatus::NoSlot)
            }
        }
    }

    /// Release a previously pinned payload buffer, returning its exact bytes to the region.
    pub fn release(&self, id: u64) -> Result<(), MandrillStatus> {
        if id == 0 {
            return Ok(());
        }
        let removed = self.entries.with(|idx| idx.remove(&id));
        if removed.is_some() {
            Ok(())
        } else {
            Err(MandrillStatus::NotFound)
        }
    }

    /// Borrow a pinned payload's bytes into a caller callback (zero copy for FFI out-writes).
    pub fn with_bytes<R>(&self, id: u64, f: impl FnOnce(&[u8]) -> R) -> Option<R> {
        self.entries
            .with(|idx| idx.get(&id).map(|alloc| f(alloc.as_ref())))
    }

    /// Count currently pinned payloads awaiting release.
    #[must_use]
    pub fn active_count(&self) -> usize {
        self.entries.with(|idx| idx.entries().len())
    }

    /// Clear all remaining pinned payloads prior to shutdown leak audit.
    pub fn clear(&self) {
        self.entries.with(FixedIndex::clear);
    }
}

/// Lazy-prepared regional key-value map backed strictly by `FixedIndex<'static, K, V>`
/// carved from a consumer-budgeted `RegionAllocator<'static>` (`R`).
///
/// Allocates **0 bytes** until first insertion and releases 100% of its backing via
/// [`Self::drain_each`] or [`Self::clear_and_release`] prior to `PreparedMemory::seal()`.
pub struct RegionalMap<K: Eq + 'static, V: 'static> {
    entries: MetadataLock<Option<FixedIndex<'static, K, V>>>,
}

/// Regional handle table keyed by `u64` handle IDs, backed strictly by `FixedIndex` in `R`.
pub type RegionalHandleTable<V> = RegionalMap<u64, V>;

impl<K: Eq + 'static, V: 'static> RegionalMap<K, V> {
    /// Construct an empty zero-cost regional map (0 allocated bytes).
    #[must_use]
    pub const fn new() -> Self {
        Self {
            entries: MetadataLock::new(None),
        }
    }

    /// Lazily prepare backing in `alloc` (on first insert) and insert `(key, value)`.
    /// On refusal (`NoSlot` or `MemoryUnderbudget`), returns ownership of `value` so callers
    /// can deterministically close/teardown regional resources without leaking.
    ///
    /// # Errors
    /// Returns `(status, label, value)` on allocator clone, backing refusal, or full capacity.
    pub fn try_insert_in(
        &self,
        alloc: &RegionAllocator<'static>,
        capacity: usize,
        key: K,
        value: V,
        label: &'static str,
    ) -> Result<Option<V>, (MandrillStatus, &'static str, V)> {
        self.entries.with(|slot| {
            if slot.is_none() {
                if capacity == 0 {
                    return Err((MandrillStatus::InvalidConfig, label, value));
                }
                let cloned = match alloc.try_clone() {
                    Ok(a) => a,
                    Err(err) => return Err((map_memory_status(err), label, value)),
                };
                match FixedIndex::prepare(cloned, capacity) {
                    Ok(idx) => *slot = Some(idx),
                    Err(err) => return Err((map_memory_status(err), label, value)),
                }
            }
            let Some(idx) = slot.as_mut() else {
                return Err((MandrillStatus::Closed, label, value));
            };
            match idx.insert(key, value) {
                Ok(prev) => Ok(prev),
                Err((_, rejected)) => Err((MandrillStatus::NoSlot, label, rejected)),
            }
        })
    }

    /// Lazily prepare backing in `alloc` and insert `(key, value)`, dropping `value` on refusal.
    pub fn insert_in(
        &self,
        alloc: &RegionAllocator<'static>,
        capacity: usize,
        key: K,
        value: V,
        label: &'static str,
    ) -> BridgeResult<Option<V>> {
        self.try_insert_in(alloc, capacity, key, value, label)
            .map_err(|(st, msg, _)| (st, msg))
    }

    /// Borrow `&V` for `key` under the metadata lock.
    pub fn get_with<R>(&self, key: &K, f: impl FnOnce(&V) -> R) -> Option<R> {
        self.entries
            .with(|slot| slot.as_ref().and_then(|idx| idx.get(key)).map(f))
    }

    /// Mutably borrow `&mut V` for `key` under the metadata lock.
    pub fn get_mut_with<R>(&self, key: &K, f: impl FnOnce(&mut V) -> R) -> Option<R> {
        self.entries
            .with(|slot| slot.as_mut().and_then(|idx| idx.get_mut(key)).map(f))
    }

    /// Check whether `key` is currently present.
    #[must_use]
    pub fn contains_key(&self, key: &K) -> bool {
        self.entries
            .with(|slot| slot.as_ref().is_some_and(|idx| idx.get(key).is_some()))
    }

    /// Remove and return the value stored under `key`, if present.
    pub fn remove(&self, key: &K) -> Option<V> {
        self.entries
            .with(|slot| slot.as_mut().and_then(|idx| idx.remove(key)).map(|(_, v)| v))
    }

    /// Return the current number of occupied entries.
    #[must_use]
    pub fn len(&self) -> usize {
        self.entries
            .with(|slot| slot.as_ref().map_or(0, FixedIndex::len))
    }

    /// Report whether no entries are currently stored.
    #[must_use]
    pub fn is_empty(&self) -> bool {
        self.len() == 0
    }

    /// Inspect all stored entries as a contiguous slice under the metadata lock.
    pub fn with_entries<R>(&self, f: impl FnOnce(&[(K, V)]) -> R) -> R {
        self.entries
            .with(|slot| f(slot.as_ref().map_or(&[], FixedIndex::entries)))
    }

    /// Pop one arbitrary entry without heap allocation (requires `K: Clone`).
    pub fn pop_first(&self) -> Option<(K, V)>
    where
        K: Clone,
    {
        self.entries.with(|slot| {
            let idx = slot.as_mut()?;
            let key = idx.entries().first().map(|(k, _)| k.clone())?;
            idx.remove(&key)
        })
    }

    /// Deterministically drain every entry outside the lock (zero heap `Vec`),
    /// then release the underlying `FixedIndex` allocation back to its region.
    pub fn drain_each(&self, mut on_entry: impl FnMut(K, V))
    where
        K: Clone,
    {
        while let Some((k, v)) = self.pop_first() {
            on_entry(k, v);
        }
        self.clear_and_release();
    }

    /// Drop all entries and release the underlying `FixedIndex` backing to its region.
    pub fn clear_and_release(&self) {
        self.entries.with(|slot| {
            *slot = None;
        });
    }
}

/// Lazy-prepared bounded regional vector backed strictly by `FixedVector<'static, T>` in `R`.
pub struct RegionalVec<T: 'static> {
    items: MetadataLock<Option<FixedVector<'static, T>>>,
}

impl<T: 'static> RegionalVec<T> {
    /// Construct an empty zero-cost regional vector (0 allocated bytes).
    #[must_use]
    pub const fn new() -> Self {
        Self {
            items: MetadataLock::new(None),
        }
    }

    /// Lazily prepare backing in `alloc` (on first push) and append `value`.
    pub fn push_in(
        &self,
        alloc: &RegionAllocator<'static>,
        capacity: usize,
        value: T,
        label: &'static str,
    ) -> BridgeResult<()> {
        self.items.with(|slot| {
            if slot.is_none() {
                if capacity == 0 {
                    return Err((MandrillStatus::InvalidConfig, label));
                }
                let cloned = alloc
                    .try_clone()
                    .map_err(|err| (map_memory_status(err), label))?;
                let vec = FixedVector::prepare(cloned, capacity)
                    .map_err(|err| (map_memory_status(err), label))?;
                *slot = Some(vec);
            }
            let Some(vec) = slot.as_mut() else {
                return Err((MandrillStatus::Closed, label));
            };
            vec.push(value).map_err(|_| (MandrillStatus::NoSlot, label))
        })
    }

    /// Borrow all stored elements as a slice under the metadata lock.
    pub fn with_slice<R>(&self, f: impl FnOnce(&[T]) -> R) -> R {
        self.items
            .with(|slot| f(slot.as_ref().map_or(&[], FixedVector::as_slice)))
    }

    /// Mutably borrow all stored elements as a slice under the metadata lock.
    pub fn with_mut_slice<R>(&self, f: impl FnOnce(&mut [T]) -> R) -> R {
        self.items
            .with(|slot| f(slot.as_mut().map_or(&mut [], FixedVector::as_mut_slice)))
    }

    /// Pop the last element without heap allocation.
    pub fn pop(&self) -> Option<T> {
        self.items
            .with(|slot| slot.as_mut().and_then(FixedVector::pop))
    }

    /// Return the current number of stored elements.
    #[must_use]
    pub fn len(&self) -> usize {
        self.items
            .with(|slot| slot.as_ref().map_or(0, FixedVector::len))
    }

    /// Deterministically drain every element outside the lock and release the regional backing.
    pub fn drain_each(&self, mut on_item: impl FnMut(T)) {
        while let Some(item) = self.pop() {
            on_item(item);
        }
        self.clear_and_release();
    }

    /// Drop all elements and release the underlying `FixedVector` backing to its region.
    pub fn clear_and_release(&self) {
        self.items.with(|slot| {
            *slot = None;
        });
    }
}

/// Panic-guarded C-ABI wrapper for stateless entrypoints.
pub fn run_ffi(body: impl FnOnce() -> Result<(), MandrillStatus>) -> i32 {
    catch_ffi(|| {
        Ok(match body() {
            Ok(()) => MandrillStatus::Ok.as_i32(),
            Err(status) => status.as_i32(),
        })
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Panic-guarded C-ABI wrapper borrowing `MandrillRuntimeInner`, installing the active
/// runtime `SharedDispatch` so real `crates/effect*` `tracing`/`Logger` events route
/// through `R`'s configured `FilterSinkLayer`, and recording failure details on `Err`.
///
/// # Safety
/// `runtime` must be null or point to a live `MandrillRuntimeInner`.
pub unsafe fn run_ffi_rt(
    runtime: *mut MandrillRuntime,
    subsystem: MandrillSubsystem,
    body: impl FnOnce(&MandrillRuntimeInner) -> BridgeResult<()>,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: caller guarantees `runtime` validity.
        match unsafe { borrow_runtime(runtime) } {
            Ok(rt) => {
                let dispatch = rt.env.dispatch_slot.as_dispatch();
                Ok(with_tracing_default(&dispatch, || match body(rt) {
                    Ok(()) => MandrillStatus::Ok.as_i32(),
                    Err((status, msg)) => {
                        let (hi, lo, sid) = crate::otel::call_trace_triplet();
                        rt.record_error(subsystem, status, hi, lo, sid, msg);
                        status.as_i32()
                    }
                }))
            }
            Err(status) => Ok(status.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}
