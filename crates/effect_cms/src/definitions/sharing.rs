//! Shared collection handles that preserve the definition data-sharing contract.
//!
//! A copy of a `ResourceDefinition` copies each collection **header** (backing-store
//! pointer, length, capacity) and each map handle, so the two observable consequences
//! are:
//!
//! - an in-place element mutation — a filter field such as `Param` or
//!   `DefaultValue`, or an aux route value — writes into the shared backing
//!   storage and is therefore visible through every other header, whether the
//!   write happens on the caller's own collection after registration or through a
//!   registry lookup result; and
//! - appending through one header does not change another header's length, so the
//!   number of elements another copy observes stays fixed. Within the appending
//!   header's capacity the append writes into the shared backing storage: when that
//!   storage already reaches past the appending header's length, the append overwrites
//!   the element in that slot, and every header whose length reaches it observes the new
//!   value in place of what it held before. Once the appending header's capacity is
//!   exhausted the append allocates a fresh backing store for that header alone, so the
//!   two headers stop sharing storage — reallocation independence.
//!
//! Rust value semantics would detach those collections completely and silently
//! change the first property. The model therefore keeps them as explicit shared
//! handles. This is a data-sharing
//! representation, not a capability, service locator or global: every handle is
//! created by the value that owns it, is moved or cloned together with that value,
//! and is reachable only through that value; nothing is discovered at runtime.
//!
//! # What the list handle models, and what it does not claim
//!
//! [`SharedList`] models a collection header as **one shared backing store plus a
//! per-handle start, length and capacity**:
//!
//! - element mutation is in place and shared through every handle to the store;
//! - a clone copies the header: same backing store, same length, same capacity;
//! - an append inside this handle's capacity writes at this handle's own length in the
//!   shared store. A longer handle that reaches that slot observes the new value in
//!   place of the old one; no other handle's length changes;
//! - an append that exhausts this handle's capacity allocates a fresh backing store for
//!   this handle, copies this handle's visible prefix into it and appends there. The
//!   copy clones the elements, so a nested collection handle inside an element stays
//!   shared, while the two outer headers stop sharing storage (reallocation
//!   independence);
//! - a nil header has length and capacity zero. Its first append detaches that
//!   header; untouched clones remain nil. A wrapped nonnil empty header can have
//!   zero or positive capacity.
//!
//! Detached storage uses the capacity of its native allocation. Supplied storage
//! retains its own capacity. Spare allocation is not initialized data; only ranges
//! actually present in the backing vector can be viewed.
//!
//! [`SharedList::wrap`] preserves the capacity of supplied storage, while
//! [`SharedList::view`] creates an overlapping header over initialized elements.
//!
//! [`SharedMap`] shares the whole map, and an insertion through any handle is visible
//! through every handle.
//!
//! Builders receive owned vectors rather than handles, so a builder's outer collection
//! is detached.
//!
//! # Locking
//!
//! The handles are `Send + Sync` whenever their contents are `Send`, so the plain
//! shared-data contract stays usable across threads without `unsafe` in this module.
//! Each accessor takes [`effect::memory::MetadataLock`] for the duration of its
//! callback, and the callback borrows the contents: a retained borrow cannot escape
//! the callback, and a callback must not re-enter the same handle. Because
//! [`effect::memory::MetadataLock`] does not poison on panic, no lock-poison
//! recovery or `PoisonError::into_inner` exists here.

use std::collections::BTreeMap;
use std::fmt;
use std::sync::Arc;

use effect::memory::MetadataLock;

/// A shared ordered collection with a per-handle collection header.
///
/// Cloning copies the header: the same backing store with this handle's current length
/// and capacity. Element mutations are shared in place, an append inside the capacity
/// writes into the shared store, and an append that exhausts it allocates a fresh store
/// for this handle only. See the module documentation for the exact model and for what
/// is deliberately not claimed.
pub struct SharedList<T> {
    /// Shared backing vector synchronized by a non-poisoning metadata lock.
    values: Option<Arc<MetadataLock<Vec<T>>>>,
    /// Starting element offset within `values`.
    start: usize,
    /// Visible element count from `start`.
    length: usize,
    /// Maximum visible length before an append detaches into a fresh backing store.
    capacity: usize,
    /// Whether this header represents the nil empty collection.
    nil: bool,
}

impl<T: fmt::Debug> fmt::Debug for SharedList<T> {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        let mut debug = formatter.debug_struct("SharedList");
        if let Some(backing) = &self.values {
            backing.with(|values| {
                debug.field("values", &self.visible(values));
            });
        } else {
            let empty: &[T] = &[];
            debug.field("values", &empty);
        }
        debug
            .field("start", &self.start)
            .field("length", &self.length)
            .field("capacity", &self.capacity)
            .field("nil", &self.nil)
            .finish()
    }
}

/// A shared keyed collection.
///
/// Copying the handle shares the map contents. Iteration order is deterministic
/// because the representation is ordered; map iteration order is not a contract.
pub struct SharedMap<K, V> {
    /// Shared map synchronized by a non-poisoning metadata lock.
    value: Arc<MetadataLock<BTreeMap<K, V>>>,
}

impl<K: fmt::Debug, V: fmt::Debug> fmt::Debug for SharedMap<K, V> {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        self.value.with(|values| {
            formatter
                .debug_struct("SharedMap")
                .field("value", values)
                .finish()
        })
    }
}

impl<T> SharedList<T> {
    /// Own a detached collection as this handle's backing store and view.
    ///
    /// Empty input produces a nil header. Nonempty input is moved into fresh
    /// storage without carrying over the input's spare capacity.
    #[must_use]
    pub fn new(values: Vec<T>) -> Self {
        let length = values.len();
        if length == 0 {
            return Self {
                values: None,
                start: 0,
                length: 0,
                capacity: 0,
                nil: true,
            };
        }
        let detached = if values.capacity() == length {
            values
        } else {
            let mut detached = Vec::with_capacity(length);
            detached.extend(values);
            detached
        };
        let capacity = detached.capacity();
        Self {
            values: Some(Arc::new(MetadataLock::new(detached))),
            start: 0,
            length,
            capacity,
            nil: false,
        }
    }

    /// Wrap supplied storage as a nonnil header, retaining its spare capacity.
    #[must_use]
    pub fn wrap(values: Vec<T>) -> Self {
        let length = values.len();
        let capacity = values.capacity();
        if capacity == 0 {
            return Self {
                values: None,
                start: 0,
                length: 0,
                capacity: 0,
                nil: false,
            };
        }
        Self {
            values: Some(Arc::new(MetadataLock::new(values))),
            start: 0,
            length,
            capacity,
            nil: false,
        }
    }

    /// Create a shared view of the initialized range `start..end`.
    ///
    /// The resulting capacity extends from `start` to this header's capacity.
    /// An initialized range can extend beyond this header's current length. Returns
    /// `None` for an invalid range, one beyond capacity, or one reaching uninitialized
    /// backing storage.
    #[must_use]
    pub fn view(&self, start: usize, end: usize) -> Option<Self> {
        if start > end || end > self.capacity {
            return None;
        }
        let absolute_start = self.start.checked_add(start)?;
        let absolute_end = self.start.checked_add(end)?;
        let backing_len = self
            .values
            .as_ref()
            .map_or(0, |backing| backing.with(|values| values.len()));
        if absolute_end > backing_len {
            return None;
        }
        Some(Self {
            values: self.values.as_ref().map(Arc::clone),
            start: absolute_start,
            length: end - start,
            capacity: self.capacity - start,
            nil: self.nil,
        })
    }

    /// This handle's length.
    #[must_use]
    pub const fn len(&self) -> usize {
        self.length
    }

    /// This handle's capacity: how many elements it can hold before an append
    /// allocates a fresh backing store instead of writing into the shared one.
    #[must_use]
    pub const fn capacity(&self) -> usize {
        self.capacity
    }

    /// Whether this handle's view holds no elements.
    #[must_use]
    pub const fn is_empty(&self) -> bool {
        self.length == 0
    }

    /// Whether this handle has a nil header.
    #[must_use]
    pub const fn is_nil(&self) -> bool {
        self.nil
    }

    /// Borrow this handle's elements for one read without copying them.
    pub fn with<R>(&self, reader: impl FnOnce(&[T]) -> R) -> R {
        if self.length == 0 {
            return reader(&[]);
        }
        let Some(backing) = &self.values else {
            return reader(&[]);
        };
        backing.with(|values| reader(self.visible(values)))
    }

    // Constructors and views publish initialized ranges; append only grows backing
    // length, and detachment resets start to zero. Thus this header's complete
    // start..start+length range remains present.
    fn visible<'a>(&self, values: &'a [T]) -> &'a [T] {
        self.start
            .checked_add(self.length)
            .and_then(|end| values.get(self.start..end))
            .map_or(&[], |slice| slice)
    }

    /// Compare two handles' visible slices without allocating detached copies.
    pub(crate) fn eq_contents(&self, other: &Self) -> bool
    where
        T: PartialEq,
    {
        if self.length != other.length {
            return false;
        }
        if self.length == 0 {
            return true;
        }
        match (&self.values, &other.values) {
            (Some(left), Some(right)) if Arc::ptr_eq(left, right) => {
                if self.start == other.start {
                    return true;
                }
                left.with(|values| self.visible(values) == other.visible(values))
            }
            (Some(left), Some(right)) => {
                if Arc::as_ptr(left).addr() <= Arc::as_ptr(right).addr() {
                    left.with(|left_values| {
                        right.with(|right_values| {
                            self.visible(left_values) == other.visible(right_values)
                        })
                    })
                } else {
                    right.with(|right_values| {
                        left.with(|left_values| {
                            self.visible(left_values) == other.visible(right_values)
                        })
                    })
                }
            }
            (None | Some(_), None) | (None, Some(_)) => false,
        }
    }

    /// Inspect the view while avoiding nested waits on shared collection owners.
    pub(crate) fn try_with<R>(
        &self,
        reader: impl FnOnce(&[T]) -> R,
    ) -> Result<R, effect::memory::MemoryError> {
        use effect::memory::MemoryError;
        let Some(backing) = &self.values else {
            return Ok(reader(&[]));
        };
        backing
            .try_with(|values| {
                let end = self
                    .start
                    .checked_add(self.length)
                    .ok_or(MemoryError::InvalidRange)?;
                let view = values
                    .get(self.start..end)
                    .ok_or(MemoryError::InvalidRange)?;
                Ok(reader(view))
            })
            .ok_or(MemoryError::Busy)?
    }

    /// Mutate one element of this handle in place.
    ///
    /// The mutation writes into the shared backing store, so it is observed through
    /// every other handle to the same store; it cannot change any handle's length.
    /// Returns whether `index` is inside this handle's view.
    #[must_use]
    pub fn with_element_mut(&self, index: usize, writer: impl FnOnce(&mut T)) -> bool {
        if index >= self.length {
            return false;
        }
        let Some(backing) = &self.values else {
            return false;
        };
        let Some(index) = self.start.checked_add(index) else {
            return false;
        };
        backing.with(|values| {
            let Some(value) = values.get_mut(index) else {
                return false;
            };
            writer(value);
            true
        })
    }
}

impl<T: Clone> SharedList<T> {
    /// Append one element through this handle, with the collection-header rules.
    ///
    /// Inside this handle's capacity the value is written at this handle's own length in
    /// the shared store, so this handle sees it, no other handle's length changes, and a
    /// longer handle that already reaches that slot observes the new value there. When
    /// the capacity is exhausted the element is added to a fresh backing store holding a
    /// clone of this handle's visible prefix, and this handle moves to it; every other
    /// handle keeps the previous store (reallocation independence).
    pub fn push(&mut self, value: T) {
        if self.length < self.capacity
            && let Some(backing) = &self.values
        {
            // The initialized header range ends at or before the backing length.
            let index = self.start + self.length;
            let replaced = backing.with(|values| {
                if let Some(slot) = values.get_mut(index) {
                    Some(std::mem::replace(slot, value))
                } else {
                    // With index <= values.len(), absence means the exact append slot.
                    values.push(value);
                    None
                }
            });
            // Commit the shared write and this header before user destruction.
            // Drop may re-enter another handle or unwind; neither may retain
            // the lock or leave this completed append uncommitted.
            self.length += 1;
            self.nil = false;
            drop(replaced);
            return;
        }

        let mut values = match &self.values {
            Some(backing) if self.length > 0 => backing.with(|guard| {
                let visible = self.visible(guard);
                let mut next = Vec::with_capacity(visible.len() + 1);
                next.extend_from_slice(visible);
                next
            }),
            Some(_) | None => Vec::with_capacity(1),
        };
        values.push(value);
        let capacity = values.capacity();
        self.values = Some(Arc::new(MetadataLock::new(values)));
        self.start = 0;
        self.length += 1;
        self.capacity = capacity;
        self.nil = false;
    }

    /// Detached copy of this handle's elements, in order.
    #[must_use]
    pub fn to_vec(&self) -> Vec<T> {
        self.with(<[T]>::to_vec)
    }
}

impl<T> Clone for SharedList<T> {
    fn clone(&self) -> Self {
        Self {
            values: self.values.as_ref().map(Arc::clone),
            start: self.start,
            length: self.length,
            capacity: self.capacity,
            nil: self.nil,
        }
    }
}

impl<T> Default for SharedList<T> {
    fn default() -> Self {
        Self {
            values: None,
            start: 0,
            length: 0,
            capacity: 0,
            nil: true,
        }
    }
}

impl<K, V> SharedMap<K, V> {
    /// Own one map whose mutations are shared through cloned handles.
    #[must_use]
    pub fn new(values: BTreeMap<K, V>) -> Self {
        Self {
            value: Arc::new(MetadataLock::new(values)),
        }
    }

    /// Borrow the shared map for one read without copying it.
    pub fn with<R>(&self, reader: impl FnOnce(&BTreeMap<K, V>) -> R) -> R {
        self.value.with(|values| reader(values))
    }

    /// Borrow the shared map for one mutation.
    ///
    /// Mutating through this borrow is observed by every handle to the same map.
    pub fn with_mut<R>(&self, writer: impl FnOnce(&mut BTreeMap<K, V>) -> R) -> R {
        self.value.with(writer)
    }

    /// Compare two shared maps without cloning or recursively locking the same backing store.
    pub(crate) fn eq_contents(&self, other: &Self) -> bool
    where
        K: PartialEq,
        V: PartialEq,
    {
        if Arc::ptr_eq(&self.value, &other.value) {
            return true;
        }
        if Arc::as_ptr(&self.value).addr() <= Arc::as_ptr(&other.value).addr() {
            self.value
                .with(|left| other.value.with(|right| *left == *right))
        } else {
            other
                .value
                .with(|right| self.value.with(|left| *left == *right))
        }
    }
}

impl<K: Ord, V> SharedMap<K, V> {
    /// Replace the value stored for `key`, returning the previous value.
    pub fn insert(&self, key: K, value: V) -> Option<V> {
        self.value.with(|values| values.insert(key, value))
    }
}

impl<K: Ord + Clone, V: Clone> SharedMap<K, V> {
    /// Detached copy of the value currently stored for `key`.
    #[must_use]
    pub fn get(&self, key: &K) -> Option<V> {
        self.value.with(|values| values.get(key).cloned())
    }
}

impl<K, V> Clone for SharedMap<K, V> {
    fn clone(&self) -> Self {
        Self {
            value: Arc::clone(&self.value),
        }
    }
}

impl<K, V> Default for SharedMap<K, V> {
    fn default() -> Self {
        Self {
            value: Arc::new(MetadataLock::new(BTreeMap::new())),
        }
    }
}

#[cfg(test)]
mod replacement_drop_tests {
    use super::SharedList;
    use effect::memory::MetadataLock;
    use std::sync::{
        Arc, Weak,
        atomic::{AtomicUsize, Ordering},
    };

    #[derive(Clone)]
    struct Probe {
        backing: Weak<MetadataLock<Vec<Self>>>,
        observed: Arc<AtomicUsize>,
        generation: usize,
    }
    impl Drop for Probe {
        fn drop(&mut self) {
            if let Some(backing) = self.backing.upgrade() {
                let observed = backing
                    .try_with(|values| values.first().map(|value| value.generation))
                    .flatten();
                self.observed.store(observed.unwrap_or(0), Ordering::SeqCst);
            }
        }
    }

    #[test]
    fn shared_list_replacement_releases_lock_before_element_drop() -> Result<(), &'static str> {
        let observed = Arc::new(AtomicUsize::new(0));
        let original = SharedList::wrap(vec![Probe {
            backing: Weak::new(),
            observed: Arc::clone(&observed),
            generation: 0,
        }]);
        let backing = Arc::downgrade(original.values.as_ref().ok_or("missing backing")?);
        assert!(original.with_element_mut(0, |value| value.backing = backing));
        let mut prefix = original.view(0, 0).ok_or("empty prefix view")?;
        prefix.push(Probe {
            backing: Weak::new(),
            observed: Arc::clone(&observed),
            generation: 1,
        });
        assert_eq!(observed.load(Ordering::SeqCst), 1);
        assert_eq!(prefix.len(), 1);
        assert!(!prefix.is_nil());
        Ok(())
    }
}
