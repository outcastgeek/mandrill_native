//! Immutable connection metadata with caller-selected physical quotas.
use std::ptr::NonNull;

use crate::memory::{
    Bytes, FixedVector, MemoryError, PreparedMemory, RegionAllocator, RegionId, SharedSlot,
    SlotLease, SlotPool,
};

#[derive(Clone, Copy, Debug)]
/// Independent bounds for retained URI, offered-protocol, and close-description metadata.
pub struct WebSocketMetadataCapacity {
    /// Number of independently retained URI text slots.
    pub uris: usize,
    /// Maximum UTF-8 bytes stored in one URI.
    pub uri_bytes: usize,
    /// Number of independently retained ordered protocol sets.
    pub protocol_sets: usize,
    /// Maximum offered protocols in one retained set.
    pub protocols_per_set: usize,
    /// Maximum UTF-8 bytes stored in each offered protocol.
    pub protocol_bytes: usize,
    /// Number of close-description text slots reserved for native receive.
    pub close_descriptions: usize,
    /// Maximum UTF-8 bytes stored in one close description.
    pub close_description_bytes: usize,
}
/// Fixed region-backed UTF-8 bytes for one metadata string.
struct TextCell {
    /// Pre-reserved regional byte vector storing the metadata text.
    values: Vec<u8, RegionAllocator<'static>>,
    /// Fixed logical byte limit enforced before copying text.
    limit: usize,
}
impl TextCell {
    /// Prepare a fixed-capacity regional byte vector for metadata text.
    fn prepare(allocator: RegionAllocator<'static>, limit: usize) -> Result<Self, MemoryError> {
        Ok(Self {
            values: allocator.vector(limit)?,
            limit,
        })
    }
    /// Return the fixed maximum byte length admitted by this text cell.
    const fn capacity(&self) -> usize {
        self.limit
    }
    /// Borrow the initialized UTF-8 bytes stored in this text cell.
    fn as_slice(&self) -> &[u8] {
        &self.values
    }
    /// Reset the initialized byte length while retaining fixed backing.
    fn clear(&mut self) {
        self.values.clear();
    }
    /// Replace initialized bytes after checking that the input fits this cell.
    fn replace_reserved(&mut self, bytes: &[u8]) {
        self.values.clear();
        self.values.extend_from_slice(bytes);
    }
}
/// Reusable offered-protocol slot containing per-entry byte buffers.
struct ProtocolCell {
    /// Per-protocol buffers retained in configured order for the whole slot.
    entries: FixedVector<'static, TextCell>,
    /// Count of offered protocols whose text has been initialized for this checkout.
    len: usize,
}
impl ProtocolCell {
    /// Clear every text buffer and reset the initialized protocol prefix before reuse.
    fn clear(&mut self) {
        for text in self.entries.as_mut_slice() {
            text.clear();
        }
        self.len = 0;
    }
}
/// Prepared pools for immutable connection metadata and reserved close descriptions.
pub struct WebSocketMetadataMemory {
    /// Separate text pool for request URIs.
    uris: SlotPool<'static, TextCell>,
    /// Pool of protocol sets with individually bounded entries.
    protocols: SlotPool<'static, ProtocolCell>,
    /// Text slots reserved for close descriptions.
    descriptions: SlotPool<'static, TextCell>,
}
impl WebSocketMetadataMemory {
    /// Exact control/cell/vector layouts, before allocator headers and padding.
    ///
    /// # Errors
    /// Returns an invalid-layout or arithmetic-overflow error if URI, protocol, or close-description backing cannot be represented.
    pub fn storage_bytes(capacity: WebSocketMetadataCapacity) -> Result<Bytes, MemoryError> {
        let uri = std::alloc::Layout::array::<u8>(capacity.uri_bytes)
            .map_err(|_| MemoryError::InvalidLayout)?;
        let description = std::alloc::Layout::array::<u8>(capacity.close_description_bytes)
            .map_err(|_| MemoryError::InvalidLayout)?;
        let entries = std::alloc::Layout::array::<TextCell>(capacity.protocols_per_set)
            .map_err(|_| MemoryError::InvalidLayout)?;
        let protocol = std::alloc::Layout::array::<u8>(capacity.protocol_bytes)
            .map_err(|_| MemoryError::InvalidLayout)?;
        let protocol_payload = Bytes::new(entries.size())
            .checked_add(Bytes::new(protocol.size()).checked_mul(capacity.protocols_per_set)?)?
            .checked_mul(capacity.protocol_sets)?;
        SlotPool::<TextCell>::storage_bytes(capacity.uris)?
            .checked_add(Bytes::new(uri.size()).checked_mul(capacity.uris)?)?
            .checked_add(SlotPool::<ProtocolCell>::storage_bytes(
                capacity.protocol_sets,
            )?)?
            .checked_add(protocol_payload)?
            .checked_add(SlotPool::<TextCell>::storage_bytes(
                capacity.close_descriptions,
            )?)?
            .checked_add(Bytes::new(description.size()).checked_mul(capacity.close_descriptions)?)
    }
    ///
    /// # Errors
    /// Returns the actual layout, arithmetic, region-selection, or allocation refusal while preparing metadata backing.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        capacity: WebSocketMetadataCapacity,
    ) -> Result<Self, MemoryError> {
        let _ = Self::storage_bytes(capacity)?;
        Ok(Self {
            uris: memory.slots(region, capacity.uris, |_| {
                TextCell::prepare(memory.allocator(region)?, capacity.uri_bytes)
            })?,
            protocols: memory.slots(region, capacity.protocol_sets, |_| {
                let mut entries =
                    FixedVector::prepare(memory.allocator(region)?, capacity.protocols_per_set)?;
                for _ in 0..capacity.protocols_per_set {
                    entries.push_reserved(TextCell::prepare(
                        memory.allocator(region)?,
                        capacity.protocol_bytes,
                    )?);
                }
                Ok(ProtocolCell { entries, len: 0 })
            })?,
            descriptions: memory.slots(region, capacity.close_descriptions, |_| {
                TextCell::prepare(memory.allocator(region)?, capacity.close_description_bytes)
            })?,
        })
    }
    ///
    /// # Errors
    /// Returns the actual memory refusal if existing regional ownership cannot be retained.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            uris: self.uris.try_clone()?,
            protocols: self.protocols.try_clone()?,
            descriptions: self.descriptions.try_clone()?,
        })
    }
    ///
    /// # Errors
    /// Returns actual URI slot admission or byte-capacity refusal before publishing the complete UTF-8 value.
    pub fn uri(&self, value: &str) -> Result<WebSocketMetadataText, MemoryError> {
        WebSocketTextStorage(Some(self.uris.try_checkout()?)).finish(value)
    }
    /// Reserve the physical description before starting native receive. Keeping
    /// the token distinct from Option preserves absent vs present-empty values.
    ///
    /// # Errors
    /// Returns actual closed, busy, exhausted description capacity, or ownership refusal before native receive starts.
    pub fn reserve_close_description(&self) -> Result<WebSocketTextStorage, MemoryError> {
        Ok(WebSocketTextStorage(Some(
            self.descriptions.try_checkout()?,
        )))
    }
    /// Preserve input order, duplicates, exact case, and complete UTF-8 values.
    ///
    /// # Errors
    /// Returns actual protocol-set admission, entry-count, or complete UTF-8 byte-capacity refusal without publishing a partial set.
    pub fn protocols<'a, I>(&self, values: I) -> Result<WebSocketProtocols, MemoryError>
    where
        I: IntoIterator<Item = &'a str>,
    {
        let mut staging = ProtocolStorage(Some(self.protocols.try_checkout()?));
        let cell = staging
            .0
            .as_mut()
            .ok_or(MemoryError::UnsupportedRunContract)?;
        cell.clear();
        for value in values {
            let index = cell.len;
            if index == cell.entries.len() {
                return Err(MemoryError::NoSlot);
            }
            copy_text(
                cell.entries
                    .as_mut_slice()
                    .get_mut(index)
                    .ok_or(MemoryError::UnsupportedRunContract)?,
                value,
            )?;
            cell.len += 1;
        }
        Ok(WebSocketProtocols(staging.0.take().map(SlotLease::share)))
    }
}
/// Copy complete UTF-8 bytes only after checking their length against the slot.
fn copy_text(cell: &mut TextCell, value: &str) -> Result<(), MemoryError> {
    if value.len() > cell.capacity() {
        return Err(MemoryError::ValueTooLarge {
            requested: Bytes::new(value.len()),
            capacity: Bytes::new(cell.capacity()),
        });
    }
    cell.replace_reserved(value.as_bytes());
    Ok(())
}
/// Borrow text written from a complete string while retaining the backing.
fn text(cell: &TextCell) -> &str {
    // SAFETY: complete str inputs are copied before sharing; no mutable view
    // exists while any immutable metadata owner survives.
    unsafe { std::str::from_utf8_unchecked(cell.as_slice()) }
}
/// Exclusive metadata text slot reserved before native connection work begins.
pub struct WebSocketTextStorage(
    /** Exclusive byte lease until publication or abandonment. */
    Option<SlotLease<'static, TextCell>>,
);
impl WebSocketTextStorage {
    ///
    /// # Errors
    /// Returns unsupported storage ownership or actual complete UTF-8 byte-capacity refusal before publishing metadata.
    pub fn finish(mut self, value: &str) -> Result<WebSocketMetadataText, MemoryError> {
        copy_text(
            self.0.as_mut().ok_or(MemoryError::UnsupportedRunContract)?,
            value,
        )?;
        Ok(WebSocketMetadataText(self.0.take().map(SlotLease::share)))
    }
}
impl Drop for WebSocketTextStorage {
    /// Clear unpublished bytes before returning their slot.
    fn drop(&mut self) {
        if let Some(cell) = self.0.as_mut() {
            cell.clear();
        }
    }
}
/// Immutable metadata text retaining its prepared byte slot.
pub struct WebSocketMetadataText(
    /** Shared byte slot, absent for the empty metadata value. */
    Option<SharedSlot<'static, TextCell>>,
);
impl WebSocketMetadataText {
    ///
    /// # Errors
    /// Returns the actual memory refusal if existing regional ownership cannot be retained.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self(
            self.0.as_ref().map(SharedSlot::try_clone).transpose()?,
        ))
    }
}
impl std::ops::Deref for WebSocketMetadataText {
    /// String view of the retained UTF-8 bytes.
    type Target = str;
    /// Borrow the retained text, including an empty value without a slot.
    fn deref(&self) -> &str {
        self.0.as_ref().map_or("", |cell| text(cell))
    }
}
impl AsRef<str> for WebSocketMetadataText {
    /// Expose the same immutable string view used by dereferencing.
    fn as_ref(&self) -> &str {
        self
    }
}
impl std::fmt::Debug for WebSocketMetadataText {
    /// Format the borrowed string without detaching its backing.
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        std::fmt::Debug::fmt(&**self, f)
    }
}
impl Drop for WebSocketMetadataText {
    /// Clear the slot only after the final shared owner retires.
    fn drop(&mut self) {
        if let Some(cell) = self.0.take()
            && let Some(mut cell) = cell.into_last()
        {
            cell.clear();
        }
    }
}
/// Staging owner for an offered set that may be rejected before publication.
struct ProtocolStorage(
    /** Exclusive protocol slot kept until sharing or cleanup. */
    Option<SlotLease<'static, ProtocolCell>>,
);
impl Drop for ProtocolStorage {
    /// Reset any partially constructed protocol list before returning its slot.
    fn drop(&mut self) {
        if let Some(cell) = self.0.as_mut() {
            cell.clear();
        }
    }
}
/// Immutable offered-protocol set preserving exact input order, case, and duplicates.
pub struct WebSocketProtocols(
    /** Shared slot retaining every offered entry or no backing for an empty list. */
    Option<SharedSlot<'static, ProtocolCell>>,
);
impl WebSocketProtocols {
    ///
    /// # Errors
    /// Returns the actual memory refusal if existing regional ownership cannot be retained.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self(
            self.0.as_ref().map(SharedSlot::try_clone).transpose()?,
        ))
    }
    #[must_use]
    /// Count protocols in the retained offered set.
    pub fn len(&self) -> usize {
        self.0.as_ref().map_or(0, |cell| cell.len)
    }
    #[must_use]
    /// Report whether the offered-protocol set contains no entries.
    pub fn is_empty(&self) -> bool {
        self.len() == 0
    }
    /// Borrow each offered protocol in its original input order.
    pub fn iter(&self) -> impl ExactSizeIterator<Item = &str> {
        self.0
            .as_ref()
            .map_or(&[][..], |cell| cell.entries.as_slice())
            .iter()
            .take(self.len())
            .map(text)
    }
    /// Consume a preheld owner into a negotiated view without another alias
    /// reservation after native acquisition. Unmatched values remain explicit.
    ///
    /// # Errors
    /// Returns `WebSocketProtocolError::Unoffered` when the selected value does not exactly match an offered protocol.
    pub fn select(self, value: &str) -> Result<WebSocketProtocol, WebSocketProtocolError> {
        let index = self
            .iter()
            .position(|offered| offered == value)
            .ok_or(WebSocketProtocolError::Unoffered)?;
        self.select_index(index)
    }
    /// Consume this preheld set into an index checked against its immutable
    /// logical length. No new owner admission occurs after native acquisition.
    ///
    /// # Errors
    /// Returns `WebSocketProtocolError::Unoffered` if the index is outside the immutable offered set or its owner is absent.
    pub fn select_index(
        mut self,
        index: usize,
    ) -> Result<WebSocketProtocol, WebSocketProtocolError> {
        if index >= self.len() {
            return Err(WebSocketProtocolError::Unoffered);
        }
        let protocols = self.0.take().ok_or(WebSocketProtocolError::Unoffered)?;
        let entry = NonNull::from(
            protocols
                .entries
                .as_slice()
                .get(index)
                .ok_or(WebSocketProtocolError::Unoffered)?,
        );
        Ok(WebSocketProtocol { protocols, entry })
    }
}
impl Drop for WebSocketProtocols {
    /// Reset offered text and initialized length on the final owner.
    fn drop(&mut self) {
        if let Some(cell) = self.0.take()
            && let Some(mut cell) = cell.into_last()
        {
            cell.clear();
        }
    }
}
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
/// Negotiated protocol selection failed against the retained offered set.
pub enum WebSocketProtocolError {
    /// The selected protocol value or index was absent from the offered set.
    Unoffered,
}
/// Negotiated protocol view retaining the immutable set that owns its bytes.
pub struct WebSocketProtocol {
    /// Retained protocol set keeping the selected entry immutable and stable.
    protocols: SharedSlot<'static, ProtocolCell>,
    /// Projection into the same retained protocol set.
    entry: NonNull<TextCell>,
}
// SAFETY: the projection comes from this retained immutable protocol set. Its
// fixed regional entries cannot move, mutate, or be reused while an owner lives;
// TextCell and the retained SharedSlot support transfer across threads.
unsafe impl Send for WebSocketProtocol {}
// SAFETY: shared access reads only the same immutable TextCell kept alive by
// protocols; no mutable lease can coexist with this retained shared owner.
unsafe impl Sync for WebSocketProtocol {}
impl WebSocketProtocol {
    ///
    /// # Errors
    /// Returns the actual memory refusal if existing regional ownership cannot be retained.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            protocols: self.protocols.try_clone()?,
            entry: self.entry,
        })
    }
}
impl std::ops::Deref for WebSocketProtocol {
    /// Borrowed protocol text belonging to the selected entry.
    type Target = str;
    /// Borrow the selected entry while the immutable set remains retained.
    fn deref(&self) -> &str {
        // SAFETY: select_index checked this entry in the same immutable set
        // retained by protocols. Clones retain that owner before copying the
        // projection, so the entry stays initialized and stable for this borrow.
        text(unsafe { self.entry.as_ref() })
    }
}

#[cfg(test)]
/// Tests for ordered metadata ownership and pool recycling.
mod tests {
    use super::*;
    use crate::memory::{MemoryPlan, Partition};
    use crate::telemetry::counted_test_allocations;
    #[test]
    /// Confirm a selected entry retains its exact offered set and reused slots reset longer lists.
    fn ordered_metadata_retains_exact_owners_and_resets_long_lists()
    -> Result<(), Box<dyn std::error::Error>> {
        let region = RegionId(0);
        let bytes = Bytes::new(1024 * 1024);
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
        let capacity = WebSocketMetadataCapacity {
            uris: 1,
            uri_bytes: 8,
            protocol_sets: 1,
            protocols_per_set: 3,
            protocol_bytes: 4,
            close_descriptions: 1,
            close_description_bytes: 4,
        };
        assert!(WebSocketMetadataMemory::storage_bytes(capacity)?.get() > 24);
        let (metadata, allocations) = counted_test_allocations(|| {
            WebSocketMetadataMemory::prepare(&memory, region, capacity)
        });
        let metadata = metadata?;
        assert_eq!(allocations, 0);
        let _sealed = memory.seal();
        let (_, positive) = counted_test_allocations(|| std::hint::black_box(Box::new(3usize)));
        assert!(positive > 0);
        let (result, allocations) = counted_test_allocations(|| {
            let uri = metadata.uri("ws://é")?;
            assert_eq!(&*uri, "ws://é");
            assert!(matches!(metadata.uri(""), Err(MemoryError::NoSlot)));
            drop(uri);
            assert!(matches!(
                metadata.uri("123456789"),
                Err(MemoryError::ValueTooLarge { .. })
            ));
            assert!(matches!(
                metadata.protocols(["a", "b", "c", "d"]),
                Err(MemoryError::NoSlot)
            ));
            assert!(matches!(
                metadata.protocols(["large"]),
                Err(MemoryError::ValueTooLarge { .. })
            ));
            let offered = metadata.protocols(["x", "X", "x"])?;
            assert!(offered.iter().eq(["x", "X", "x"]));
            let selected = offered
                .select("X")
                .map_err(|_| MemoryError::UnsupportedRunContract)?;
            assert_eq!(&*selected, "X");
            let alias = selected.try_clone()?;
            drop(selected);
            assert!(matches!(
                metadata.protocols(["short"]),
                Err(MemoryError::NoSlot)
            ));
            let empty = metadata.reserve_close_description()?.finish("")?;
            assert!(empty.is_empty());
            assert!(matches!(
                metadata.reserve_close_description(),
                Err(MemoryError::NoSlot)
            ));
            drop(empty);
            assert!(matches!(
                metadata.reserve_close_description()?.finish("large"),
                Err(MemoryError::ValueTooLarge { .. })
            ));
            let text = metadata.reserve_close_description()?.finish("é")?;
            assert_eq!(&*text, "é");
            drop(text);
            Ok::<_, MemoryError>(alias)
        });
        let alias = result?;
        assert_eq!(allocations, 0);
        let allocations = std::thread::spawn(move || counted_test_allocations(|| drop(alias)).1)
            .join()
            .map_err(|_| "metadata retirement panicked")?;
        assert_eq!(allocations, 0);
        let (result, allocations) = counted_test_allocations(|| {
            let short = metadata.protocols(["n"])?;
            assert_eq!(short.len(), 1);
            assert!(short.iter().eq(["n"]));
            assert!(matches!(
                short.select("X"),
                Err(WebSocketProtocolError::Unoffered)
            ));
            let empty = metadata.protocols(std::iter::empty::<&str>())?;
            assert!(empty.is_empty());
            assert_eq!(empty.iter().count(), 0);
            drop(empty);
            Ok::<_, MemoryError>(())
        });
        result?;
        assert_eq!(allocations, 0);
        Ok(())
    }
}
