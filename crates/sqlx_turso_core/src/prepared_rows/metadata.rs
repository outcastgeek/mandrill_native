//! Allocator-owned immutable metadata controls, without a native `Arc` wrapper.
use super::SharedAllocator;
use std::alloc::{Allocator, Layout};
use std::cell::UnsafeCell;
use std::marker::PhantomData;
use std::mem::DropGuard;
use std::ops::Deref;
use std::ptr::NonNull;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};

/// Sentinel stored in `ReferenceState::fast` once ownership count hands off to the locked carry path.
const OVERFLOW_SENTINEL: usize = usize::MAX;

/// `Base-(usize::MAX` + 1) exact count. Normal ownership uses only the inline
/// digit; exceptional carry storage uses the same allocator as the header.
struct References {
    /// Low digit of the exact owner reference count.
    inline: usize,
    /// Allocator-backed higher reference-count digits used only after inline overflow.
    high: Vec<usize, SharedAllocator>,
}
impl References {
    /// Increment the exact reference count, returning required carry-vector growth before mutating on refusal.
    fn increment(&mut self) -> Result<(), usize> {
        if let Some(count) = self.inline.checked_add(1) {
            self.inline = count;
            return Ok(());
        }
        // Report required growth before changing the count. Allocation and
        // retirement run outside the private lock, including allocator callbacks.
        if self.high.iter().all(|digit| *digit == usize::MAX) {
            if self.high.len() == self.high.capacity() {
                return Err(self.high.len().saturating_add(1));
            }
            // Capacity was admitted outside the lock; push cannot allocate.
            self.high.push(0);
        }
        for digit in &mut self.high {
            if let Some(count) = digit.checked_add(1) {
                *digit = count;
                break;
            }
            *digit = 0;
        }
        self.inline = 0;
        Ok(())
    }

    /// Subtract one exact reference and report whether no counted owner remains.
    fn decrement(&mut self) -> bool {
        if let Some(count) = self.inline.checked_sub(1) {
            self.inline = count;
        } else {
            // A live owner with inline zero has a nonzero higher digit.
            for digit in &mut self.high {
                if let Some(count) = digit.checked_sub(1) {
                    *digit = count;
                    break;
                }
                *digit = usize::MAX;
            }
            while self.high.last() == Some(&0) {
                self.high.pop();
            }
            self.inline = usize::MAX;
        }
        self.inline == 0 && self.high.is_empty()
    }
}

/// Lock-free inline reference counter with one-way sentinel handoff to a locked exact carry path.
struct ReferenceState {
    /// Lock-free reference count in `[1, OVERFLOW_SENTINEL - 1]`, or `OVERFLOW_SENTINEL` once handed off.
    fast: AtomicUsize,
    /// Inline atomic lock protecting reference count digits after sentinel handoff.
    locked: AtomicBool,
    /// Payload protected by this counted owner or reference-state lock.
    value: UnsafeCell<References>,
}
// SAFETY: every access to References is exclusive through the acquire/release
// guard; its contents and allocator are Send. No allocator call holds the guard.
unsafe impl Sync for ReferenceState {}
impl ReferenceState {
    /// Initialize the lock-free reference counter and carry state for one newly created metadata owner.
    const fn new(value: References) -> Self {
        Self {
            fast: AtomicUsize::new(1),
            locked: AtomicBool::new(false),
            value: UnsafeCell::new(value),
        }
    }
    /// Acquire exclusive reference-count access through the inline atomic lock.
    fn lock(&self) -> ReferenceGuard<'_> {
        while self
            .locked
            .compare_exchange_weak(false, true, Ordering::Acquire, Ordering::Relaxed)
            .is_err()
        {
            std::hint::spin_loop();
        }
        ReferenceGuard(self)
    }
}
/// Exclusive inline reference-count lock; drop releases the lock after count access.
struct ReferenceGuard<'a>(
    /// The count state whose inline lock this guard holds.
    &'a ReferenceState,
);
impl Deref for ReferenceGuard<'_> {
    type Target = References;
    fn deref(&self) -> &References {
        // SAFETY: the live guard exclusively holds the inline lock.
        unsafe { &*self.0.value.get() }
    }
}
impl std::ops::DerefMut for ReferenceGuard<'_> {
    fn deref_mut(&mut self) -> &mut References {
        // SAFETY: the live guard exclusively holds the inline lock.
        unsafe { &mut *self.0.value.get() }
    }
}
impl Drop for ReferenceGuard<'_> {
    fn drop(&mut self) {
        self.0.locked.store(false, Ordering::Release);
    }
}

/// Single allocator-owned block retaining reference state, allocator authority, and payload.
struct Header<T> {
    /// Exact counted ownership state governing payload destruction.
    references: ReferenceState,
    /// Retained allocator used for the header and exceptional count storage.
    allocator: SharedAllocator,
    /// Payload protected by this counted owner or reference-state lock.
    value: T,
}
/// No Weak handles exist. Unique mutation additionally requires an exclusive
/// owner borrow, so a successful uniqueness check cannot race another clone.
pub struct Owner<T> {
    /// Stable pointer to the counted header retaining this payload.
    pointer: NonNull<Header<T>>,
    /// Type ownership marker carrying the payload transfer and drop relationship.
    marker: PhantomData<Header<T>>,
}
// SAFETY: immutable shared borrows require synchronized T and allocator; locked
// ownership retains both the exact payload and allocator until the last drop.
unsafe impl<T: Send + Sync> Send for Owner<T> {}
unsafe impl<T: Send + Sync> Sync for Owner<T> {}
impl<T> Owner<T> {
    /// Return the complete counted allocation layout used for this owner's payload and header.
    pub(super) const fn layout() -> Layout {
        Layout::new::<Header<T>>()
    }
    /// Allocate and initialize a counted payload through the supplied retained allocator.
    pub(super) fn try_new(
        value: T,
        allocator: SharedAllocator,
    ) -> Result<Self, super::PreparedTursoRowMemoryError> {
        let high_allocator = allocator.try_clone()?;
        let block = allocator
            .allocate(Self::layout())
            .map_err(|_| super::PreparedTursoRowMemoryError::Allocation)?;
        let pointer = block.cast::<Header<T>>();
        // SAFETY: the exact nonzero Header layout is uniquely allocated and
        // initialized once before a shared owner can be observed.
        unsafe {
            pointer.as_ptr().write(Header {
                references: ReferenceState::new(References {
                    inline: 0,
                    high: Vec::new_in(high_allocator),
                }),
                allocator,
                value,
            });
        }
        Ok(Self {
            pointer,
            marker: PhantomData,
        })
    }
    /// Grant mutable payload access only when no other counted owners remain.
    pub(super) fn get_mut(&mut self) -> Option<&mut T> {
        // SAFETY: the exclusive owner borrow and absence of Weak prevent creation
        // of another owner once the sole-reference observation succeeds.
        {
            let header = unsafe { self.pointer.as_ref() };
            let count = header.references.fast.load(Ordering::Acquire);
            if count != 1 {
                if count != OVERFLOW_SENTINEL {
                    return None;
                }
                let references = header.references.lock();
                if references.inline != 1 || !references.high.is_empty() {
                    return None;
                }
            }
        }
        Some(unsafe { &mut (*self.pointer.as_ptr()).value })
    }

    /// Retain another owner via lock-free fast refcount, handing off to carry storage at sentinel.
    fn retain_with<E>(
        &self,
        grow: impl Fn(usize, &SharedAllocator) -> Result<Vec<usize, SharedAllocator>, E>,
    ) -> Result<Self, E> {
        // SAFETY: this live owner retains the initialized header and its reference state.
        let header = unsafe { self.pointer.as_ref() };
        let mut current = header.references.fast.load(Ordering::Relaxed);
        while current < OVERFLOW_SENTINEL - 1 {
            match header.references.fast.compare_exchange_weak(
                current,
                current + 1,
                Ordering::Relaxed,
                Ordering::Relaxed,
            ) {
                Ok(_) => {
                    return Ok(Self {
                        pointer: self.pointer,
                        marker: PhantomData,
                    });
                }
                Err(observed) => current = observed,
            }
        }
        loop {
            let required = {
                let mut references = header.references.lock();
                if header.references.fast.load(Ordering::Relaxed) != OVERFLOW_SENTINEL {
                    let previous = header
                        .references
                        .fast
                        .swap(OVERFLOW_SENTINEL, Ordering::AcqRel);
                    references.inline = previous;
                }
                match references.increment() {
                    Ok(()) => {
                        return Ok(Self {
                            pointer: self.pointer,
                            marker: PhantomData,
                        });
                    }
                    Err(required) => required,
                }
            };
            // Only representationally exceptional counts reach this allocation.
            // It uses the original authority and runs without the private lock,
            // so allocator code cannot reenter a held reference-count lock.
            let mut growth = grow(required, &header.allocator)?;
            {
                let mut references = header.references.lock();
                // Other owners may have changed the count while allocating.
                // Copy/install only if the new buffer still supplies headroom.
                if growth.capacity() > references.high.len() {
                    growth.extend_from_slice(&references.high);
                    std::mem::swap(&mut references.high, &mut growth);
                }
            }
            // Retire replaced/unused backing only after unlocking as well.
            drop(growth);
        }
    }

    /// Acquire another counted reference without cloning or moving the payload.
    pub(super) fn try_clone(&self) -> Result<Self, super::PreparedTursoRowMemoryError> {
        self.retain_with(|required, allocator| {
            let mut growth = Vec::new_in(allocator.try_clone()?);
            growth
                .try_reserve_exact(required)
                .map_err(|_| super::PreparedTursoRowMemoryError::Allocation)?;
            Ok(growth)
        })
    }
}
impl<T> Clone for Owner<T> {
    fn clone(&self) -> Self {
        match self.retain_with::<std::convert::Infallible>(|required, allocator| {
            Ok(Vec::with_capacity_in(required, allocator.clone()))
        }) {
            Ok(owner) => owner,
            Err(impossible) => match impossible {},
        }
    }
}
impl<T> Deref for Owner<T> {
    type Target = T;
    fn deref(&self) -> &T {
        // SAFETY: the counted owner retains initialized immutable T for the borrow.
        unsafe { &self.pointer.as_ref().value }
    }
}
impl<T> Drop for Owner<T> {
    fn drop(&mut self) {
        // SAFETY: this is one counted owner of this exact initialized header.
        // Synchronize with all prior owner accesses before retiring on final decrement.
        let last = {
            let header = unsafe { self.pointer.as_ref() };
            let mut current = header.references.fast.load(Ordering::Relaxed);
            loop {
                if current == OVERFLOW_SENTINEL {
                    break header.references.lock().decrement();
                }
                match header.references.fast.compare_exchange_weak(
                    current,
                    current.saturating_sub(1),
                    Ordering::Release,
                    Ordering::Relaxed,
                ) {
                    Ok(_) => {
                        if current == 1 {
                            std::sync::atomic::fence(Ordering::Acquire);
                            break true;
                        }
                        break false;
                    }
                    Err(observed) => current = observed,
                }
            }
        };
        if !last {
            return;
        }
        let pointer = self.pointer;
        // SAFETY: last-owner retirement uniquely moves the allocator out. The
        // remaining Header is never dropped as a whole after this move.
        let allocator = unsafe { std::ptr::addr_of!((*pointer.as_ptr()).allocator).read() };
        let _free = DropGuard::new(allocator, |allocator| {
            // SAFETY: all payload borrows ended; original allocator and exact
            // original Header layout are retained even if T::drop unwinds.
            unsafe {
                allocator.deallocate(pointer.cast(), Self::layout());
            }
        });
        // SAFETY: no owners or lock guards remain. Return exceptional count
        // storage before the header; the retained allocator survives both count
        // and payload destruction, including a payload destructor unwind.
        unsafe {
            std::ptr::addr_of_mut!((*pointer.as_ptr()).references).drop_in_place();
            std::ptr::addr_of_mut!((*pointer.as_ptr()).value).drop_in_place();
        }
    }
}

use super::{Buffer, PreparedTursoRowMemoryError as Error};
use crate::TursoColumn;

#[derive(Clone)]
/// UTF-8 metadata name owned by a `String` or an immutable range in retained regional bytes.
pub struct ColumnName(
    /// The selected ordinary or regional metadata backing.
    NameStorage,
);
#[derive(Clone)]
/// Distinguish ordinary owned names from projections that retain their prepared byte owner.
enum NameStorage {
    /// Own a separate allocation for an ordinary metadata name.
    Ordinary(
        /// The bytes owned directly by the metadata name.
        String,
    ),
    /// Project a byte range while retaining ownership of the shared prepared buffer.
    Regional {
        /// Counted byte owner retained by a regional name projection.
        owner: Owner<Buffer<u8>>,
        /// UTF-8 byte bounds established during immutable metadata capture.
        range: std::ops::Range<usize>,
    },
}
impl ColumnName {
    /// Take ownership of an ordinary metadata name without changing its bytes.
    pub(crate) const fn ordinary(name: String) -> Self {
        Self(NameStorage::Ordinary(name))
    }
    /// Retain a range whose UTF-8 validity was established during metadata capture.
    const fn regional(owner: Owner<Buffer<u8>>, range: std::ops::Range<usize>) -> Self {
        Self(NameStorage::Regional { owner, range })
    }
    /// Retain regional name backing or fallibly copy an ordinary name into a new `String`.
    pub(crate) fn try_clone_prepared(&self) -> Result<Self, Error> {
        Ok(Self(match &self.0 {
            NameStorage::Ordinary(name) => {
                let mut copy = String::new();
                copy.try_reserve_exact(name.len())
                    .map_err(|_| Error::Allocation)?;
                copy.push_str(name);
                NameStorage::Ordinary(copy)
            }
            NameStorage::Regional { owner, range } => NameStorage::Regional {
                owner: owner.try_clone()?,
                range: range.clone(),
            },
        }))
    }
    /// Borrow the captured name while keeping its original owner alive.
    pub(crate) fn as_str(&self) -> &str {
        match &self.0 {
            NameStorage::Ordinary(name) => name,
            NameStorage::Regional { owner, range } => {
                // SAFETY: preparation copies complete UTF-8 column names and records
                // their byte boundaries before publishing the immutable counted owner.
                let (_, suffix) = owner.split_at(range.start);
                let (name, _) = suffix.split_at(range.len());
                unsafe { std::str::from_utf8_unchecked(name) }
            }
        }
    }
}
impl std::fmt::Debug for ColumnName {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        self.as_str().fmt(f)
    }
}
#[cfg(feature = "offline")]
impl serde::Serialize for ColumnName {
    fn serialize<S: serde::Serializer>(&self, s: S) -> Result<S::Ok, S::Error> {
        s.serialize_str(self.as_str())
    }
}
#[cfg(feature = "offline")]
impl<'de> serde::Deserialize<'de> for ColumnName {
    fn deserialize<D: serde::Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        <String as serde::Deserialize>::deserialize(d).map(Self::ordinary)
    }
}

/// Prepared immutable column snapshot with separately bounded name and declared-type byte budgets.
pub struct Metadata {
    /// Prepared or ordinary column vector retained by this metadata snapshot.
    columns: Buffer<TursoColumn>,
    /// Counted byte backing containing captured names and declared types.
    names: Owner<Buffer<u8>>,
    /// Independent configured byte budget for column names.
    name_bytes: usize,
    /// Independent configured byte budget for declared type names.
    type_bytes: usize,
    #[cfg(feature = "any")]
    /// Lazily built shared name map required only at the `SQLx` Any conversion boundary.
    column_names:
        std::sync::OnceLock<std::sync::Arc<sqlx_core::HashMap<sqlx_core::ext::ustr::UStr, usize>>>,
}
impl Metadata {
    /// Prepare fixed metadata vectors and counted byte ownership before any cursor captures columns.
    pub(super) fn prepare(
        allocator: SharedAllocator,
        columns: usize,
        name_bytes: usize,
        type_bytes: usize,
    ) -> Result<Owner<Self>, Error> {
        let values = super::vector(allocator.try_clone()?, columns)?;
        let names = Owner::try_new(
            super::vector(
                allocator.try_clone()?,
                name_bytes
                    .checked_add(type_bytes)
                    .ok_or(Error::ArithmeticOverflow)?,
            )?,
            allocator.try_clone()?,
        )?;
        Owner::try_new(
            Self {
                columns: values,
                names,
                name_bytes,
                type_bytes,
                #[cfg(feature = "any")]
                column_names: std::sync::OnceLock::new(),
            },
            allocator,
        )
    }
    /// Compute checked metadata vector and owner-header demand for one snapshot.
    pub(super) fn demand(
        columns: usize,
        name_bytes: usize,
        type_bytes: usize,
    ) -> Result<usize, Error> {
        Layout::array::<TursoColumn>(columns)
            .map_err(|_| Error::ArithmeticOverflow)?
            .size()
            .checked_add(name_bytes)
            .and_then(|n| n.checked_add(type_bytes))
            .and_then(|n| n.checked_add(Owner::<Buffer<u8>>::layout().size()))
            .and_then(|n| n.checked_add(Owner::<Self>::layout().size()))
            .ok_or(Error::ArithmeticOverflow)
    }
    /// Compute allocator-charged partition bytes for one metadata snapshot using `charge`.
    pub(super) fn partition_demand(
        columns: usize,
        name_bytes: usize,
        type_bytes: usize,
        charge: &mut impl FnMut(Layout) -> Result<usize, Error>,
    ) -> Result<usize, Error> {
        let columns_layout =
            Layout::array::<TursoColumn>(columns).map_err(|_| Error::ArithmeticOverflow)?;
        let names_len = name_bytes
            .checked_add(type_bytes)
            .ok_or(Error::ArithmeticOverflow)?;
        let names_layout = Layout::array::<u8>(names_len).map_err(|_| Error::ArithmeticOverflow)?;
        charge(columns_layout)?
            .checked_add(charge(names_layout)?)
            .and_then(|n| n.checked_add(charge(Owner::<Buffer<u8>>::layout()).ok()?))
            .and_then(|n| n.checked_add(charge(Owner::<Self>::layout()).ok()?))
            .ok_or(Error::ArithmeticOverflow)
    }
    /// Copy complete names and declared types, publishing columns only within prepared capacities.
    pub(super) fn capture(
        owner: &mut Owner<Self>,
        native: &[turso::Column],
    ) -> Result<ColumnStorage, Error> {
        let metadata = owner.get_mut().ok_or(Error::NoSlot)?;
        let bytes = native.iter().try_fold(0usize, |n, column| {
            n.checked_add(column.name().len())
                .ok_or(Error::ArithmeticOverflow)
        })?;
        let type_bytes = native.iter().try_fold(0usize, |n, column| {
            n.checked_add(column.decl_type().map_or(0, str::len))
                .ok_or(Error::ArithmeticOverflow)
        })?;
        if native.len() > metadata.columns.capacity()
            || bytes > metadata.name_bytes
            || type_bytes > metadata.type_bytes
        {
            return Err(Error::Capacity);
        }
        metadata.columns.clear();
        #[cfg(feature = "any")]
        metadata.column_names.take();
        let names = metadata.names.get_mut().ok_or(Error::NoSlot)?;
        names.clear();
        for column in native {
            names.extend_from_slice(column.name().as_bytes());
            if let Some(kind) = column.decl_type()
                && crate::TursoTypeInfo::static_name(kind).is_none()
            {
                names.extend_from_slice(kind.as_bytes());
            }
        }
        let mut start = 0;
        for (ordinal, column) in native.iter().enumerate() {
            let end = start + column.name().len();
            let name = ColumnName::regional(metadata.names.try_clone()?, start..end);
            let (kind, next_start) = match column.decl_type() {
                Some(decl) => {
                    if let Some(static_decl) = crate::TursoTypeInfo::static_name(decl) {
                        (crate::TursoTypeInfo::new(static_decl), end)
                    } else {
                        let kind_end = end + decl.len();
                        let kind = crate::TursoTypeInfo::from_prepared(ColumnName::regional(
                            metadata.names.try_clone()?,
                            end..kind_end,
                        ));
                        (kind, kind_end)
                    }
                }
                None => (crate::TursoTypeInfo::NULL, end),
            };
            metadata
                .columns
                .push(TursoColumn::from_prepared(ordinal, column, name, kind));
            start = next_start;
        }
        Ok(ColumnStorage::Regional(owner.try_clone()?))
    }
}

/// Ordinary shared column metadata.
pub struct NativeMetadata {
    /// Prepared or ordinary column vector retained by this metadata snapshot.
    columns: Vec<TursoColumn>,
    #[cfg(feature = "any")]
    /// Lazily built shared name map required only at the `SQLx` Any conversion boundary.
    column_names:
        std::sync::OnceLock<std::sync::Arc<sqlx_core::HashMap<sqlx_core::ext::ustr::UStr, usize>>>,
}
#[derive(Clone, Default)]
/// Shared immutable result columns across ordinary, regional, and externally supplied ownership.
pub enum ColumnStorage {
    #[default]
    /// No result columns; requires no metadata allocation.
    Empty,
    /// Columns held in an ordinary shared native metadata owner.
    Ordinary(
        /// Shared metadata holding native column information.
        std::sync::Arc<NativeMetadata>,
    ),
    /// Columns and names retained in prepared allocator-backed metadata.
    Regional(
        /// Prepared owner retaining column entries and name bytes.
        Owner<Metadata>,
    ),
    /// Externally supplied columns and name map; lookup follows the supplied map.
    External {
        /// Immutable result columns retained from an external adapter boundary.
        columns: std::sync::Arc<[TursoColumn]>,
        /// External name-to-ordinal mapping used verbatim for name lookup.
        names: std::sync::Arc<sqlx_core::HashMap<sqlx_core::ext::ustr::UStr, usize>>,
    },
}
impl std::fmt::Debug for ColumnStorage {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        self.deref().fmt(f)
    }
}
impl Deref for ColumnStorage {
    type Target = [TursoColumn];
    fn deref(&self) -> &Self::Target {
        match self {
            Self::Empty => &[],
            Self::Ordinary(owner) => &owner.columns,
            Self::Regional(owner) => &owner.columns,
            Self::External { columns, .. } => columns,
        }
    }
}
impl ColumnStorage {
    /// Retain ordinary columns in one shared owner; empty columns require no allocation.
    pub(crate) fn ordinary(columns: Vec<TursoColumn>) -> Self {
        if columns.is_empty() {
            return Self::Empty;
        }
        Self::Ordinary(std::sync::Arc::new(NativeMetadata {
            columns,
            #[cfg(feature = "any")]
            column_names: std::sync::OnceLock::new(),
        }))
    }
    /// Resolve exact column names; internally captured duplicates select the final matching ordinal.
    ///
    /// Both ordinary and regional metadata scan their pre-admitted column slice directly without
    /// lazy global-heap map promotion.
    pub(crate) fn index(&self, name: &str) -> Option<usize> {
        use sqlx_core::column::Column;
        match self {
            Self::Empty => None,
            Self::External { names, .. } => names.get(name).copied(),
            Self::Ordinary(owner) => owner
                .columns
                .iter()
                .rev()
                .find(|column| column.name() == name)
                .map(Column::ordinal),
            Self::Regional(owner) => owner
                .columns
                .iter()
                .rev()
                .find(|column| column.name() == name)
                .map(Column::ordinal),
        }
    }
    #[cfg(feature = "any")]
    /// Materialize and retain the shared map required by `SQLx` Any at that interface boundary.
    pub(crate) fn column_names(
        &self,
    ) -> std::sync::Arc<sqlx_core::HashMap<sqlx_core::ext::ustr::UStr, usize>> {
        match self {
            Self::Empty => {
                // SQLx Any requires this owned Arc<Map>; retain one shared empty
                // conversion only at that interface, never on ordinary defaults.
                /// Lazily retain the empty name map required by the `SQLx` Any conversion interface.
                static EMPTY: std::sync::OnceLock<
                    std::sync::Arc<sqlx_core::HashMap<sqlx_core::ext::ustr::UStr, usize>>,
                > = std::sync::OnceLock::new();
                EMPTY
                    .get_or_init(|| crate::column::collect_column_names(&[]))
                    .clone()
            }
            Self::Ordinary(owner) => owner
                .column_names
                .get_or_init(|| crate::column::collect_column_names(self))
                .clone(),
            Self::Regional(owner) => owner
                .column_names
                .get_or_init(|| crate::column::collect_column_names(self))
                .clone(),
            Self::External { names, .. } => names.clone(),
        }
    }
}

#[cfg(test)]
/// Counted regional ownership, allocator refusal, and unwind-safe payload retirement contracts.
mod tests {
    use super::*;
    use std::sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    };
    #[derive(Clone)]
    /// System allocator wrapper measuring live bytes and allocation calls for owner-lifetime contracts.
    struct TrackedAllocator {
        /// Externally observed live allocation byte counter for ownership tests.
        live: Arc<AtomicUsize>,
        /// Externally observed successful allocation call count.
        allocations: Arc<AtomicUsize>,
    }
    unsafe impl Allocator for TrackedAllocator {
        fn allocate(&self, layout: Layout) -> Result<NonNull<[u8]>, std::alloc::AllocError> {
            let block = std::alloc::System.allocate(layout)?;
            self.live.fetch_add(layout.size(), Ordering::SeqCst);
            self.allocations.fetch_add(1, Ordering::SeqCst);
            Ok(block)
        }
        unsafe fn deallocate(&self, pointer: NonNull<u8>, layout: Layout) {
            self.live.fetch_sub(layout.size(), Ordering::SeqCst);
            unsafe { std::alloc::System.deallocate(pointer, layout) };
        }
    }
    /// Create a tracked allocator and externally observable live-byte/allocation counters for ownership contracts.
    fn tracked_allocator() -> (TrackedAllocator, Arc<AtomicUsize>, Arc<AtomicUsize>) {
        let live = Arc::new(AtomicUsize::new(0));
        let allocations = Arc::new(AtomicUsize::new(0));
        (
            TrackedAllocator {
                live: live.clone(),
                allocations: allocations.clone(),
            },
            live,
            allocations,
        )
    }
    /// Create a self-hosted shared allocator and externally observable live-byte/allocation counters.
    fn allocator() -> Result<(SharedAllocator, Arc<AtomicUsize>, Arc<AtomicUsize>), Error> {
        let (tracked, live, allocations) = tracked_allocator();
        Ok((SharedAllocator::try_new(tracked)?, live, allocations))
    }
    #[test]
    /// Verify that the selected allocator backs the header and cross-thread retention frees it exactly once.
    fn header_uses_selected_allocator_and_last_cross_thread_owner_frees_once() -> Result<(), Error>
    {
        /// Payload drop counter proving that shared ownership destroys the value exactly once.
        struct Value(
            /// The counter incremented when the final owner drops the payload.
            Arc<AtomicUsize>,
        );
        impl Drop for Value {
            fn drop(&mut self) {
                self.0.fetch_add(1, Ordering::SeqCst);
            }
        }
        let (allocator, live, allocations) = allocator()?;
        let drops = Arc::new(AtomicUsize::new(0));
        let owner = Owner::try_new(Value(drops.clone()), allocator)?;
        assert_eq!(
            live.load(Ordering::SeqCst),
            SharedAllocator::layout::<TrackedAllocator>().size() + Owner::<Value>::layout().size()
        );
        assert_eq!(allocations.load(Ordering::SeqCst), 2);
        let other = owner.clone();
        drop(owner);
        assert!(std::thread::spawn(move || drop(other)).join().is_ok());
        assert_eq!(drops.load(Ordering::SeqCst), 1);
        assert_eq!(live.load(Ordering::SeqCst), 0);
        Ok(())
    }
    #[test]
    /// Verify low-digit wrap, borrow and exclusivity in the exact ownership counter.
    fn exact_counter_two_digit_carry_borrow_and_uniqueness() -> Result<(), Error> {
        let (allocator, live, _) = allocator()?;
        let mut owner = Owner::try_new(7u64, allocator)?;
        // Verify fast-to-slow sentinel handoff right before usize::MAX.
        {
            let header = unsafe { owner.pointer.as_ref() };
            header
                .references
                .fast
                .store(OVERFLOW_SENTINEL - 1, Ordering::SeqCst);
        }
        let handoff = owner.clone();
        {
            let header = unsafe { owner.pointer.as_ref() };
            assert_eq!(
                header.references.fast.load(Ordering::SeqCst),
                OVERFLOW_SENTINEL
            );
            let references = header.references.lock();
            assert_eq!(references.inline, usize::MAX);
            assert_eq!(references.high, [] as [usize; 0]);
        }
        assert!(owner.get_mut().is_none());
        drop(handoff);
        // Exercise exceptional arithmetic without creating usize::MAX aliases.
        {
            let header = unsafe { owner.pointer.as_ref() };
            let mut references = header.references.lock();
            assert_eq!(references.inline, usize::MAX - 1);
            references.inline = usize::MAX;
            references.high = Vec::with_capacity_in(2, header.allocator.clone());
            references.high.extend([usize::MAX, usize::MAX]);
        }
        let alias = owner.clone();
        {
            let references = unsafe { owner.pointer.as_ref() }.references.lock();
            assert_eq!(references.inline, 0);
            assert_eq!(references.high.as_slice(), &[0, 0, 1]);
        }
        assert!(owner.get_mut().is_none());
        drop(alias);
        {
            let mut references = unsafe { owner.pointer.as_ref() }.references.lock();
            assert_eq!(references.inline, usize::MAX);
            assert_eq!(references.high.as_slice(), &[usize::MAX, usize::MAX]);
            references.inline = 1;
            references.high.clear();
        }
        if let Some(value) = owner.get_mut() {
            *value = 9;
        }
        assert_eq!(*owner, 9);
        drop(owner);
        assert_eq!(live.load(Ordering::SeqCst), 0);
        Ok(())
    }
    #[test]
    /// Verify that carrying an ownership count reports a prepared-storage refusal when required.
    fn runtime_refusal_prepared_row_owner_carry() -> Result<(), Error> {
        /// Allocator fixture that can refuse growth after an owner has already been created.
        struct RefusingAllocator {
            /// Underlying allocator whose allocations and releases remain observable.
            tracked: TrackedAllocator,
            /// Test-controlled flag refusing new allocations without invalidating existing blocks.
            refuse: Arc<AtomicBool>,
        }
        // SAFETY: successful allocations and every deallocation delegate to the
        // tracked allocator with the original pointer and exact layout.
        unsafe impl Allocator for RefusingAllocator {
            fn allocate(&self, layout: Layout) -> Result<NonNull<[u8]>, std::alloc::AllocError> {
                if self.refuse.load(Ordering::SeqCst) {
                    return Err(std::alloc::AllocError);
                }
                self.tracked.allocate(layout)
            }
            unsafe fn deallocate(&self, pointer: NonNull<u8>, layout: Layout) {
                unsafe { self.tracked.deallocate(pointer, layout) };
            }
        }
        let live = Arc::new(AtomicUsize::new(0));
        let allocations = Arc::new(AtomicUsize::new(0));
        let refuse = Arc::new(AtomicBool::new(false));
        let allocator = SharedAllocator::try_new(RefusingAllocator {
            tracked: TrackedAllocator {
                live: live.clone(),
                allocations,
            },
            refuse: refuse.clone(),
        })?;
        let owner = Owner::try_new(7u64, allocator)?;
        {
            // SAFETY: this live owner retains the exact initialized header.
            let header = unsafe { owner.pointer.as_ref() };
            let mut references = header.references.lock();
            header
                .references
                .fast
                .store(OVERFLOW_SENTINEL, Ordering::SeqCst);
            references.inline = usize::MAX;
        }
        refuse.store(true, Ordering::SeqCst);
        // Drop any unexpected successful alias before restoring the artificial
        // count, so even a failed assertion cannot corrupt owner retirement.
        let result = owner.try_clone().map(drop);
        let (inline, high_len) = {
            // SAFETY: this live owner retains the exact initialized header.
            let mut references = unsafe { owner.pointer.as_ref() }.references.lock();
            let observed = (references.inline, references.high.len());
            references.inline = 1;
            observed
        };
        assert_eq!(result, Err(Error::Allocation));
        assert_eq!(inline, usize::MAX);
        assert_eq!(high_len, 0);
        drop(owner);
        assert_eq!(live.load(Ordering::SeqCst), 0);
        Ok(())
    }
    #[test]
    /// Verify that the allocator recovers the header even when its payload destructor unwinds.
    fn destructor_panic_still_returns_exact_header_allocation() -> Result<(), Error> {
        /// Payload fixture whose destructor unwinds to verify owner header and allocator cleanup.
        struct Panics;
        impl Drop for Panics {
            fn drop(&mut self) {
                std::panic::resume_unwind(Box::new("metadata owner test destructor"));
            }
        }
        let (allocator, live, allocations) = allocator()?;
        let owner = Owner::try_new(Panics, allocator.try_clone()?)?;
        assert!(std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| drop(owner))).is_err());
        assert_eq!(
            live.load(Ordering::SeqCst),
            SharedAllocator::layout::<TrackedAllocator>().size()
        );
        let next = Owner::try_new(17u64, allocator)?;
        assert_eq!(*next, 17);
        drop(next);
        assert_eq!(live.load(Ordering::SeqCst), 0);
        assert_eq!(allocations.load(Ordering::SeqCst), 3);
        Ok(())
    }

    #[tokio::test]
    /// Verify precise prepared row accounting and that escaped bytes retain their original backing.
    async fn prepared_row_owners_charge_exactly_and_escaped_bytes_pin_their_cell()
    -> Result<(), Box<dyn std::error::Error + Send + Sync>> {
        use super::super::{PreparedTursoRowsCapacity, PreparedTursoRowsPool};
        use sqlx_core::{
            connection::ConnectOptions,
            decode::Decode,
            row::Row,
            sql_str::SqlStr,
            value::{Value, ValueRef},
        };

        let capacity = PreparedTursoRowsCapacity {
            rows: 1,
            max_columns: 1,
            bytes_per_row: 8,
            column_name_bytes: 8,
            column_type_bytes: 8,
        };
        let demand = capacity.demand::<TrackedAllocator>()?;
        let exact_partition =
            capacity.partition_demand::<TrackedAllocator>(|layout| Ok(layout.size()))?;
        let (allocator, live, allocations) = tracked_allocator();
        let pool = PreparedTursoRowsPool::prepare(allocator, capacity)?;
        assert_eq!(demand.startup_arc_controls, 0);
        assert_eq!(exact_partition, demand.requested_vector_bytes);
        assert_eq!(live.load(Ordering::SeqCst), demand.requested_vector_bytes);
        let startup_allocations = allocations.load(Ordering::SeqCst);

        let mut connection = crate::TursoConnectOptions::new().connect().await?;
        let mut cursor = connection
            .owned_incremental_cursor_reserved(
                SqlStr::from_static("SELECT 'retained' AS body"),
                None,
                pool.reserve_cursor()?,
            )
            .await?;
        let Some(either::Either::Right(row)) = cursor.try_next().await? else {
            return Err("missing prepared row".into());
        };
        let bytes = ValueRef::to_owned(&row.try_get_raw(0)?);
        drop((row, cursor));
        drop(connection);
        assert!(matches!(pool.reserve(), Err(Error::NoSlot)));
        assert_eq!(allocations.load(Ordering::SeqCst), startup_allocations);
        drop(pool);
        assert_eq!(
            <&str as Decode<crate::Turso>>::decode(bytes.as_ref())?,
            "retained"
        );
        assert_ne!(live.load(Ordering::SeqCst), 0);
        assert!(std::thread::spawn(move || drop(bytes)).join().is_ok());
        assert_eq!(live.load(Ordering::SeqCst), 0);
        Ok(())
    }

    #[tokio::test]
    /// Verify that an escaped column prevents metadata reuse without changing duplicate-name lookup.
    async fn escaped_column_blocks_name_reuse_and_preserves_duplicate_lookup()
    -> Result<(), Box<dyn std::error::Error>> {
        use sqlx_core::{
            column::{Column, ColumnIndex},
            row::Row,
        };
        let database = turso::Builder::new_local(":memory:").build().await?;
        let connection = database.connect()?;
        let statement = connection.prepare("SELECT 1 AS x, 2 AS x").await?;
        let native = statement.columns();
        drop((statement, connection, database));
        let (allocator, live, _) = allocator()?;
        let mut metadata = Metadata::prepare(allocator.try_clone()?, 2, 2, 0)?;
        let columns = Metadata::capture(&mut metadata, &native)?;
        let row = crate::TursoRow::with_shared_columns(
            columns,
            vec![crate::TursoValue::integer(1), crate::TursoValue::integer(2)],
        );
        assert_eq!("x".index(&row)?, 1);
        #[cfg(feature = "any")]
        {
            let first = row.column_names();
            let again = row.column_names();
            assert!(Arc::ptr_eq(&first, &again));
            assert_eq!(first.get("x"), Some(&1));
        }
        assert!("X".index(&row).is_err());
        let escaped = row.columns().first().ok_or(Error::Capacity)?.clone();
        drop(row);
        assert!(matches!(
            Metadata::capture(&mut metadata, &native),
            Err(Error::NoSlot)
        ));
        assert!(
            std::thread::spawn(move || {
                assert_eq!(escaped.name(), "x");
                drop(escaped);
            })
            .join()
            .is_ok()
        );
        drop(Metadata::capture(&mut metadata, &native)?);
        drop(metadata);
        assert_eq!(
            live.load(Ordering::SeqCst),
            SharedAllocator::layout::<TrackedAllocator>().size()
        );
        let mut too_small = Metadata::prepare(allocator, 2, 1, 0)?;
        assert!(matches!(
            Metadata::capture(&mut too_small, &native),
            Err(Error::Capacity)
        ));
        drop(too_small);
        assert_eq!(live.load(Ordering::SeqCst), 0);
        Ok(())
    }
}

#[cfg(test)]
/// Exercise metadata sharing and cursor admission through native database queries.
mod cursor_tests {
    use super::*;
    use sqlx_core::{
        column::Column,
        connection::{ConnectOptions, Connection},
        executor::Executor,
        row::Row,
        sql_str::{AssertSqlSafe, SqlSafeStr},
    };
    #[tokio::test]
    /// Verify that escaped metadata occupies its slot, prepared cursors do not pollute `StatementCache`,
    /// and refusal occurs before native query execution.
    async fn normal_prepared_cursor_retains_escaped_metadata_and_refuses_before_query()
    -> Result<(), Box<dyn std::error::Error>> {
        let mut connection = crate::TursoConnectOptions::new().connect().await?;
        let capacity = super::super::PreparedTursoRowsCapacity {
            rows: 1,
            max_columns: 1,
            bytes_per_row: 8,
            column_name_bytes: 8,
            column_type_bytes: 8,
        };
        let pool = super::super::PreparedTursoRowsPool::prepare(std::alloc::System, capacity)?;
        let permit = pool.reserve_cursor()?;
        let mut cursor = connection
            .owned_incremental_cursor_reserved(
                AssertSqlSafe("SELECT 7 AS kept").into_sql_str(),
                None,
                permit,
            )
            .await?;
        assert_eq!(
            connection.cached_statements_size(),
            0,
            "prepared incremental cursors must not populate ordinary StatementCache metadata"
        );
        let Some(either::Either::Right(row)) = cursor.try_next().await? else {
            return Err("expected prepared result row".into());
        };
        assert_eq!(row.try_get::<i64, _>("kept")?, 7);
        let escaped = row.columns().first().ok_or(Error::Capacity)?.clone();
        drop(cursor);
        drop(pool);
        drop(row);
        #[cfg(feature = "offline")]
        {
            let encoded = serde_json::to_string(&escaped)?;
            let decoded: crate::TursoColumn = serde_json::from_str(&encoded)?;
            assert_eq!(decoded.name(), "kept");
            assert_eq!(decoded.ordinal(), 0);
            assert_eq!(decoded.type_info(), escaped.type_info());
        }
        assert!(
            std::thread::spawn(move || {
                assert_eq!(escaped.name(), "kept");
                drop(escaped);
            })
            .join()
            .is_ok()
        );

        connection
            .execute("CREATE TABLE metadata_refusal(id INTEGER)")
            .await?;
        for (column_name_bytes, column_type_bytes) in [(0, 8), (8, 0)] {
            let pool = super::super::PreparedTursoRowsPool::prepare(
                std::alloc::System,
                super::super::PreparedTursoRowsCapacity {
                    column_name_bytes,
                    column_type_bytes,
                    ..capacity
                },
            )?;
            let permit = pool.reserve_cursor()?;
            let mut cursor = connection
                .owned_incremental_cursor_reserved(
                    AssertSqlSafe("INSERT INTO metadata_refusal VALUES(1) RETURNING id")
                        .into_sql_str(),
                    None,
                    permit,
                )
                .await?;
            assert!(matches!(
                cursor.try_next().await,
                Err(crate::PreparedTursoCursorError::Memory(Error::Capacity))
            ));
            drop(cursor);
            drop(pool);
            let count = connection
                .fetch_one("SELECT COUNT(*) AS count FROM metadata_refusal")
                .await?;
            assert_eq!(
                count.try_get::<i64, _>(0usize)?,
                0,
                "metadata admission ran the mutating query before refusal"
            );
        }
        drop(connection);
        Ok(())
    }
}
