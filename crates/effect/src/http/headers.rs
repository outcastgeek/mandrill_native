//! Immutable regional HTTP fields with a single transactional bounded builder.
use crate::memory::{
    Bytes, FixedVector, MemoryError, PreparedMemory, RegionAllocator, RegionId, SharedSlot,
    SlotLease, SlotPool,
};

/// Physical field storage, selected independently by the composition root.
#[derive(Clone, Copy, Debug)]
pub struct HttpHeadersCapacity {
    /// Number of independently retained immutable header tables.
    pub tables: usize,
    /// Maximum fields stored in each table.
    pub headers: usize,
    /// Maximum UTF-8 bytes stored in each field name.
    pub key_bytes: usize,
    /// Maximum UTF-8 bytes stored in each field value.
    pub value_bytes: usize,
}
struct ByteCell {
    values: Vec<u8, RegionAllocator<'static>>,
    limit: usize,
}
impl ByteCell {
    fn prepare(allocator: RegionAllocator<'static>, limit: usize) -> Result<Self, MemoryError> {
        Ok(Self {
            values: allocator.vector(limit)?,
            limit,
        })
    }
    const fn capacity(&self) -> usize {
        self.limit
    }
    fn as_slice(&self) -> &[u8] {
        &self.values
    }
    fn clear(&mut self) {
        self.values.clear();
    }
    fn replace_reserved(&mut self, bytes: &[u8]) {
        self.values.clear();
        self.values.extend_from_slice(bytes);
    }
}
struct Entry {
    key: ByteCell,
    value: ByteCell,
}
impl Entry {
    fn key_bytes(&self) -> &[u8] {
        self.key.as_slice()
    }
}
struct Cell {
    entries: FixedVector<'static, Entry>,
    order: FixedVector<'static, usize>,
}
impl Cell {
    fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        capacity: HttpHeadersCapacity,
    ) -> Result<Self, MemoryError> {
        let mut entries = FixedVector::prepare(memory.allocator(region)?, capacity.headers)?;
        for _ in 0..capacity.headers {
            entries
                .push(Entry {
                    key: ByteCell::prepare(memory.allocator(region)?, capacity.key_bytes)?,
                    value: ByteCell::prepare(memory.allocator(region)?, capacity.value_bytes)?,
                })
                .map_err(|_| MemoryError::NoSlot)?;
        }
        Ok(Self {
            entries,
            order: FixedVector::prepare(memory.allocator(region)?, capacity.headers)?,
        })
    }
    fn clear(&mut self) {
        for entry in self.entries.as_mut_slice() {
            entry.key.clear();
            entry.value.clear();
        }
        self.order.clear();
    }
    fn insert(&mut self, key: &str, value: &str) -> Result<(), MemoryError> {
        let entries = self.entries.as_slice();
        let position = self.order.as_slice().binary_search_by(|entry_index| {
            entries
                .get(*entry_index)
                .map(Entry::key_bytes)
                .cmp(&Some(key.as_bytes()))
        });
        let index = if let Ok(order_pos) = position {
            *self
                .order
                .as_slice()
                .get(order_pos)
                .ok_or(MemoryError::UnsupportedRunContract)?
        } else {
            if self.order.len() == self.entries.len() {
                return Err(MemoryError::NoSlot);
            }
            self.order.len()
        };
        let entry = self
            .entries
            .as_slice()
            .get(index)
            .ok_or(MemoryError::UnsupportedRunContract)?;
        if key.len() > entry.key.capacity() {
            return Err(MemoryError::ValueTooLarge {
                requested: Bytes::new(key.len()),
                capacity: Bytes::new(entry.key.capacity()),
            });
        }
        if value.len() > entry.value.capacity() {
            return Err(MemoryError::ValueTooLarge {
                requested: Bytes::new(value.len()),
                capacity: Bytes::new(entry.value.capacity()),
            });
        }
        // All capacity decisions precede mutation. Byte copies and order shifts
        // run no user callbacks and do not allocate or fail after admission.
        let entry = self
            .entries
            .as_mut_slice()
            .get_mut(index)
            .ok_or(MemoryError::UnsupportedRunContract)?;
        entry.value.replace_reserved(value.as_bytes());
        if let Err(insert_pos) = position {
            entry.key.replace_reserved(key.as_bytes());
            self.order.push_reserved(index);
            if let Some(tail) = self.order.as_mut_slice().get_mut(insert_pos..)
                && tail.len() > 1
            {
                tail.rotate_right(1);
            }
        }
        Ok(())
    }
    fn copy_sorted(&mut self, headers: &HttpHeaders) -> Result<(), MemoryError> {
        for (index, (key, value)) in headers.iter().enumerate() {
            let Some(entry) = self.entries.as_mut_slice().get_mut(index) else {
                return Err(MemoryError::NoSlot);
            };
            if key.len() > entry.key.capacity() {
                return Err(MemoryError::ValueTooLarge {
                    requested: Bytes::new(key.len()),
                    capacity: Bytes::new(entry.key.capacity()),
                });
            }
            if value.len() > entry.value.capacity() {
                return Err(MemoryError::ValueTooLarge {
                    requested: Bytes::new(value.len()),
                    capacity: Bytes::new(entry.value.capacity()),
                });
            }
            entry.key.replace_reserved(key.as_bytes());
            entry.value.replace_reserved(value.as_bytes());
            self.order.push_reserved(index);
        }
        Ok(())
    }
}
/// Startup-prepared immutable header tables. No heap-backed map fallback exists.
pub struct HttpHeadersMemory {
    cells: SlotPool<'static, Cell>,
}
impl HttpHeadersMemory {
    /// Checked regional storage demand for `capacity`, excluding allocator headers and alignment padding.
    ///
    /// # Errors
    /// Returns a layout or arithmetic-overflow error if the header tables or byte cells cannot be sized.
    pub fn storage_bytes(capacity: HttpHeadersCapacity) -> Result<Bytes, MemoryError> {
        let bytes_per_entry =
            Bytes::new(capacity.key_bytes).checked_add(Bytes::new(capacity.value_bytes))?;
        let per_table = FixedVector::<'_, Entry>::storage_bytes(capacity.headers)?
            .checked_add(FixedVector::<'_, usize>::storage_bytes(capacity.headers)?)?
            .checked_add(bytes_per_entry.checked_mul(capacity.headers)?)?;
        SlotPool::<Cell>::storage_bytes(capacity.tables)?
            .checked_add(per_table.checked_mul(capacity.tables)?)
    }
    /// # Errors
    /// Returns regional allocation or pool preparation errors for the selected table and field capacities.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        capacity: HttpHeadersCapacity,
    ) -> Result<Self, MemoryError> {
        Ok(Self {
            cells: memory.slots(region, capacity.tables, |_| {
                Cell::prepare(memory, region, capacity)
            })?,
        })
    }
    /// # Errors
    /// Returns an ownership admission error if the regional pool or table cannot retain another owner.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            cells: self.cells.try_clone()?,
        })
    }
    /// # Errors
    /// Returns slot admission refusal when a table cannot be checked out.
    pub fn builder(&self) -> Result<HttpHeadersBuilder, MemoryError> {
        Ok(HttpHeadersBuilder {
            cell: Some(self.cells.checkout()?),
        })
    }
    /// # Errors
    /// Returns table admission or field capacity errors; a refused staging table is cleared and retired.
    pub fn copy(&self, headers: &HttpHeaders) -> Result<HttpHeadersBuilder, MemoryError> {
        let mut builder = self.builder()?;
        builder
            .cell
            .as_mut()
            .ok_or(MemoryError::UnsupportedRunContract)?
            .copy_sorted(headers)?;
        Ok(builder)
    }
}
/// Immutable fields retain their exact table until the last checked alias drops.
/// An empty value has no control owner and requires no allocation.
pub struct HttpHeaders {
    cell: Option<SharedSlot<'static, Cell>>,
}
impl HttpHeaders {
    #[must_use]
    /// Create an empty header set without retaining a prepared table.
    pub const fn new() -> Self {
        Self { cell: None }
    }
    /// # Errors
    /// Returns an ownership admission error if the regional pool or table cannot retain another owner.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            cell: self.cell.as_ref().map(SharedSlot::try_clone).transpose()?,
        })
    }
    #[must_use]
    /// Count the fields retained by this immutable table.
    pub fn len(&self) -> usize {
        self.cell.as_ref().map_or(0, |cell| cell.order.len())
    }
    #[must_use]
    /// Report whether this header set contains no fields.
    pub fn is_empty(&self) -> bool {
        self.len() == 0
    }
    #[must_use]
    /// Borrow the value whose stored name exactly matches the supplied key.
    pub fn get(&self, key: &str) -> Option<&str> {
        let cell = self.cell.as_ref()?;
        let entries = cell.entries.as_slice();
        let position = cell
            .order
            .as_slice()
            .binary_search_by(|entry_index| {
                entries
                    .get(*entry_index)
                    .map(Entry::key_bytes)
                    .cmp(&Some(key.as_bytes()))
            })
            .ok()?;
        let entry_index = *cell.order.as_slice().get(position)?;
        let entry = entries.get(entry_index)?;
        // SAFETY: insert and copy_sorted copy complete UTF-8 str inputs only after
        // checking their full lengths. Immutable views cannot mutate these buffers.
        Some(unsafe { std::str::from_utf8_unchecked(entry.value.as_slice()) })
    }
    #[must_use]
    /// Iterate borrowed names and values in the table's stored order.
    pub const fn iter(&self) -> HttpHeadersIter<'_> {
        HttpHeadersIter {
            headers: self,
            index: 0,
        }
    }
}
impl<'a> IntoIterator for &'a HttpHeaders {
    type Item = (&'a str, &'a str);
    type IntoIter = HttpHeadersIter<'a>;

    fn into_iter(self) -> Self::IntoIter {
        self.iter()
    }
}
impl Default for HttpHeaders {
    fn default() -> Self {
        Self::new()
    }
}
impl Drop for HttpHeaders {
    fn drop(&mut self) {
        if let Some(cell) = self.cell.take()
            && let Some(mut cell) = cell.into_last()
        {
            cell.clear();
        }
    }
}
/// Borrowing iterator over immutable header names and values.
pub struct HttpHeadersIter<'a> {
    /// Immutable table whose retained backing supplies yielded fields.
    headers: &'a HttpHeaders,
    /// Position of the next field in the table's stored order.
    index: usize,
}
impl<'a> Iterator for HttpHeadersIter<'a> {
    type Item = (&'a str, &'a str);
    fn next(&mut self) -> Option<Self::Item> {
        let cell = self.headers.cell.as_ref()?;
        let entry = cell
            .entries
            .as_slice()
            .get(*cell.order.as_slice().get(self.index)?)?;
        self.index += 1;
        // SAFETY: insert copies complete UTF-8 str inputs only after checking
        // their full lengths. Immutable views cannot mutate these buffers.
        Some(unsafe {
            (
                std::str::from_utf8_unchecked(entry.key.as_slice()),
                std::str::from_utf8_unchecked(entry.value.as_slice()),
            )
        })
    }
    fn size_hint(&self) -> (usize, Option<usize>) {
        let count = self.headers.len().saturating_sub(self.index);
        (count, Some(count))
    }
}
impl ExactSizeIterator for HttpHeadersIter<'_> {}
/// Mutable staging has sole cell ownership. Abandonment or refusal clears the
/// stage; commit moves the admitted table without another capacity decision.
pub struct HttpHeadersBuilder {
    cell: Option<SlotLease<'static, Cell>>,
}
impl HttpHeadersBuilder {
    /// # Errors
    /// Returns `NoSlot` for a full table, `ValueTooLarge` for oversized fields, or `UnsupportedRunContract` for an invalid stage.
    pub fn insert(&mut self, key: &str, value: &str) -> Result<(), MemoryError> {
        self.cell
            .as_mut()
            .ok_or(MemoryError::UnsupportedRunContract)?
            .insert(key, value)
    }
    /// # Errors
    /// Returns `UnsupportedRunContract` if the staging table is absent.
    pub fn finish(mut self) -> Result<HttpHeaders, MemoryError> {
        Ok(HttpHeaders {
            cell: Some(
                self.cell
                    .take()
                    .ok_or(MemoryError::UnsupportedRunContract)?
                    .share(),
            ),
        })
    }
}
impl Drop for HttpHeadersBuilder {
    fn drop(&mut self) {
        if let Some(cell) = self.cell.as_mut() {
            cell.clear();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::memory::{MemoryPlan, Partition};
    use crate::telemetry::counted_test_allocations;
    #[test]
    fn bounded_headers_preserve_case_order_replacement_and_transactional_refusal()
    -> Result<(), MemoryError> {
        let region = RegionId(0);
        let bytes = Bytes::new(1024 * 1024);
        let prepared = MemoryPlan::new(
            bytes,
            &[Partition {
                id: region,
                capacity: bytes,
            }],
        )?
        .metadata(region)?
        .alignment(64)?
        .prepare()?;
        let memory = HttpHeadersMemory::prepare(
            &prepared,
            region,
            HttpHeadersCapacity {
                tables: 2,
                headers: 2,
                key_bytes: 8,
                value_bytes: 8,
            },
        )?;
        let _sealed = prepared.seal();
        let (result, allocations) = counted_test_allocations(|| {
            let mut builder = memory.builder()?;
            builder.insert("b", "one")?;
            builder.insert("A", "two")?;
            builder.insert("b", "three")?;
            assert!(matches!(
                builder.insert("c", "value"),
                Err(MemoryError::NoSlot)
            ));
            assert!(matches!(
                builder.insert("b", "too-large"),
                Err(MemoryError::ValueTooLarge { .. })
            ));
            let original = builder.finish()?;
            assert_eq!(original.len(), 2);
            assert_eq!(original.get("b"), Some("three"));
            assert_eq!(original.get("a"), None);
            let mut fields = original.iter();
            assert_eq!(fields.next(), Some(("A", "two")));
            assert_eq!(fields.next(), Some(("b", "three")));
            assert_eq!(fields.next(), None);
            let escaped = original.try_clone()?;
            drop(original);
            {
                let mut stage = memory.copy(&escaped)?;
                stage.insert("b", "éééé")?;
                assert!(matches!(
                    stage.insert("b", "ééééé"),
                    Err(MemoryError::ValueTooLarge { .. })
                ));
                assert!(matches!(
                    stage.insert("c", "value"),
                    Err(MemoryError::NoSlot)
                ));
                // Failed injection abandons this whole stage; the old view is exact.
            }
            assert_eq!(escaped.get("b"), Some("three"));
            assert_eq!(memory.cells.active(), 1);
            let mut stage = memory.copy(&escaped)?;
            stage.insert("b", "éééé")?;
            let committed = stage.finish()?;
            assert_eq!(committed.get("b"), Some("éééé"));
            assert_eq!(escaped.get("b"), Some("three"));
            assert!(matches!(memory.builder(), Err(MemoryError::NoSlot)));
            drop(escaped);
            let alias = committed.try_clone()?;
            drop(committed);
            assert_eq!(alias.get("b"), Some("éééé"));
            let mut replacement = memory.builder()?;
            replacement.insert("fresh", "ok")?;
            drop(replacement);
            drop(alias);
            assert_eq!(memory.cells.active(), 0);
            let replacement = memory.builder()?.finish()?;
            assert!(replacement.is_empty());
            drop(replacement);
            Ok::<_, MemoryError>(())
        });
        result?;
        assert_eq!(allocations, 0);
        Ok(())
    }
}
