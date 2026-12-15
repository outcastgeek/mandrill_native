use super::{FixedVector, MemoryError, RegionAllocator};

/// A fixed-capacity linear index with no rehashing, dynamic bucket allocation
/// or hidden fallback.
///
/// Lookup is O(capacity); adapters needing larger indexes can choose a
/// different prepared index without changing byte-ownership contracts.
/// Keys/values retain their own allocation domains; an outer index cannot bound
/// allocations performed inside arbitrary user-owned K/V implementations.
pub struct FixedIndex<'a, K, V> {
    /// Bounded identity-to-value entries retained by this regional index.
    entries: FixedVector<'a, (K, V)>,
}
impl<'a, K: Eq, V> FixedIndex<'a, K, V> {
    /// Checked byte footprint of the backing array for `capacity` entries, excluding allocator headers and alignment.
    ///
    /// # Errors
    /// Returns `MemoryError::InvalidLayout` if the entry array layout overflows.
    pub fn storage_bytes(capacity: usize) -> Result<super::Bytes, MemoryError> {
        FixedVector::<'_, (K, V)>::storage_bytes(capacity)
    }
    ///
    /// # Errors
    /// Returns the actual layout or collection-reservation refusal for fixed index backing.
    pub fn prepare(allocator: RegionAllocator<'a>, capacity: usize) -> Result<Self, MemoryError> {
        Ok(Self {
            entries: FixedVector::prepare(allocator, capacity)?,
        })
    }
    #[must_use]
    /// Return the number of occupied key/value entries.
    pub const fn len(&self) -> usize {
        self.entries.len()
    }
    #[must_use]
    /// Report whether the index contains no entries.
    pub const fn is_empty(&self) -> bool {
        self.entries.is_empty()
    }
    #[must_use]
    /// Return the fixed maximum number of index entries.
    pub const fn capacity(&self) -> usize {
        self.entries.capacity()
    }
    #[must_use]
    /// Borrow the value matching this key, using a linear search.
    pub fn get(&self, key: &K) -> Option<&V> {
        self.entries
            .as_slice()
            .iter()
            .find(|(stored, _)| stored == key)
            .map(|(_, value)| value)
    }
    /// Mutably borrow the value matching this key, using a linear search.
    pub fn get_mut(&mut self, key: &K) -> Option<&mut V> {
        self.entries
            .as_mut_slice()
            .iter_mut()
            .find(|(stored, _)| stored == key)
            .map(|(_, value)| value)
    }
    /// Replacement needs no additional entry; new-entry refusal returns ownership
    /// of both arguments without silently evicting an existing value.
    ///
    /// # Errors
    /// Returns the original key and value if inserting a new identity would exceed the fixed capacity.
    pub fn insert(&mut self, key: K, value: V) -> Result<Option<V>, (K, V)> {
        if let Some(existing) = self.get_mut(&key) {
            return Ok(Some(std::mem::replace(existing, value)));
        }
        self.entries.push((key, value)).map(|()| None)
    }
    /// Removal may reorder entries; no stable-address or insertion-order promise.
    pub fn remove(&mut self, key: &K) -> Option<(K, V)> {
        let position = self
            .entries
            .as_slice()
            .iter()
            .position(|(stored, _)| stored == key)?;
        // A found position proves nonempty storage and an in-bounds swap.
        let last_index = self.entries.len() - 1;
        self.entries.as_mut_slice().swap(position, last_index);
        self.entries.pop()
    }
    #[must_use]
    /// Borrow all occupied key/value pairs in their current storage order.
    pub fn entries(&self) -> &[(K, V)] {
        self.entries.as_slice()
    }
    /// Drop every entry while retaining the fixed index backing.
    pub fn clear(&mut self) {
        self.entries.clear();
    }
}
