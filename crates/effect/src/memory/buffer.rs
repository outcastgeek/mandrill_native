use super::{
    Allocation, Bytes, Memory, MemoryError, PreparedMemory, RegionId, SharedSlot, SlotLease,
    SlotPool,
};
use std::alloc::Layout;
use std::fmt;
use std::io::{self, Read};

/// Fixed-capacity initialized bytes. Append checks capacity before copying and
/// never grows backing or allocates a temporary String/Vec.
pub struct Buffer<'a> {
    /// Owned physical allocation retaining its original region allocator.
    allocation: Allocation<'a>,
    /// Initialized byte length or full backing charge represented by this record.
    length: usize,
}
impl<'a> Buffer<'a> {
    /// Initialize zeroed allocator traffic counters or the selected bounded buffer state.
    pub(super) const fn new(allocation: Allocation<'a>) -> Self {
        Self {
            allocation,
            length: 0,
        }
    }
    #[must_use]
    /// Return the length of the initialized visible byte prefix.
    pub const fn len(&self) -> usize {
        self.length
    }
    #[must_use]
    /// Report whether the visible byte prefix is empty.
    pub const fn is_empty(&self) -> bool {
        self.length == 0
    }
    #[must_use]
    /// Return the fixed byte capacity of the retained backing.
    pub fn capacity(&self) -> Bytes {
        Bytes::new(self.allocation.len())
    }
    #[must_use]
    /// Borrow only the initialized visible byte prefix.
    pub fn as_slice(&self) -> &[u8] {
        self.allocation.split_at(self.length).0
    }
    #[must_use]
    /// Mutably borrow only the initialized visible byte prefix.
    pub fn as_mut_slice(&mut self) -> &mut [u8] {
        self.allocation.split_at_mut(self.length).0
    }
    /// Reset the visible length while retaining the same backing allocation.
    pub const fn clear(&mut self) {
        self.length = 0;
    }
    /// Clear visible length and erase the full retained backing, for secret data.
    pub fn clear_zeroed(&mut self) {
        self.allocation.fill(0);
        self.length = 0;
    }
    ///
    /// # Errors
    /// Returns arithmetic overflow or `MemoryError::ValueTooLarge` if the complete append cannot fit; the existing bytes stay unchanged.
    pub fn extend_from_slice(&mut self, input: &[u8]) -> Result<(), MemoryError> {
        let end = self
            .length
            .checked_add(input.len())
            .ok_or(MemoryError::ArithmeticOverflow)?;
        let available = self.allocation.len();
        let destination = self.allocation.get_mut(self.length..end).ok_or_else(|| {
            MemoryError::ValueTooLarge {
                requested: Bytes::new(end),
                capacity: Bytes::new(available),
            }
        })?;
        destination.copy_from_slice(input);
        self.length = end;
        Ok(())
    }
    /// Perform at most one read directly into unused backing, without growing
    /// the buffer. `limit` bounds this call, not the final length. A zero
    /// window returns zero without touching the reader, so it does not prove
    /// EOF. Errors leave the visible prefix unchanged.
    ///
    /// # Errors
    /// Returns the reader error or invalid-data error if the reader reports more bytes than the supplied append window.
    pub fn read_append(&mut self, reader: &mut impl Read, limit: usize) -> io::Result<usize> {
        let (_, spare) = self.allocation.split_at_mut(self.length);
        let window_len = spare.len().min(limit);
        if window_len == 0 {
            return Ok(0);
        }
        let (window, _) = spare.split_at_mut(window_len);
        // A safe Read implementation may inspect its destination. Never
        // expose a previous lease's bytes through this interface.
        window.fill(0);
        let count = reader.read(window)?;
        if count > window_len {
            return Err(io::ErrorKind::InvalidData.into());
        }
        self.length += count;
        Ok(count)
    }
    /// Shorten the visible prefix to at most `length` bytes without growing it.
    pub fn truncate(&mut self, length: usize) {
        self.length = self.length.min(length);
    }
}

/// UTF-8 writer.
///
/// Only validated UTF-8 enters visible storage; overflow never truncates an
/// input string into apparent success. `fmt::Write` reports `fmt::Error`;
/// `try_push_str` retains the typed memory error for application error mapping.
pub struct Text<'a> {
    /// Retained byte backing charged to the selected memory region.
    bytes: Buffer<'a>,
}

/// A checked formatting failure, distinguishing unavailable bytes from the
/// formatter's own refusal.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum TextFormatError {
    /// The actual fixed buffer could not accept an append.
    Memory(#[doc = "Original typed refusal retained by this failure."] MemoryError),
    /// The formatter returned an error independently of the buffer.
    Formatter(#[doc = "Original typed refusal retained by this failure."] fmt::Error),
}

impl<'a> Text<'a> {
    /// Validate visible bytes and move their exact allocation into text. On
    /// failure the original bytes and UTF-8 offsets remain available together.
    ///
    /// # Errors
    /// Returns the UTF-8 error together with the original buffer when its initialized bytes are invalid UTF-8.
    pub fn try_from_buffer(bytes: Buffer<'a>) -> Result<Self, (std::str::Utf8Error, Buffer<'a>)> {
        match std::str::from_utf8(bytes.as_slice()) {
            Ok(_) => Ok(Self { bytes }),
            Err(error) => Err((error, bytes)),
        }
    }
    /// Return the same backing for a subsequent unique bounded read.
    #[must_use]
    pub fn into_buffer(self) -> Buffer<'a> {
        self.bytes
    }
    #[must_use]
    /// Reuse the buffer backing as empty text, discarding its unvalidated visible prefix.
    pub const fn new(bytes: Buffer<'a>) -> Self {
        // Buffer may already contain arbitrary bytes. Reuse its capacity, not its
        // unvalidated visible contents; no allocator-erasing conversion occurs.
        let mut bytes = bytes;
        bytes.clear();
        Self { bytes }
    }
    #[must_use]
    /// Borrow the visible bytes as validated UTF-8 text.
    pub fn as_str(&self) -> &str {
        // SAFETY: construction validates complete bytes or starts empty; only str
        // inputs are appended, and truncation checks a UTF-8 boundary.
        unsafe { std::str::from_utf8_unchecked(self.bytes.as_slice()) }
    }
    #[must_use]
    /// Return the fixed byte capacity of the retained backing.
    pub fn capacity(&self) -> Bytes {
        self.bytes.capacity()
    }
    /// Reset the visible length while retaining the same backing allocation.
    pub const fn clear(&mut self) {
        self.bytes.clear();
    }
    ///
    /// # Errors
    /// Returns the actual byte-capacity or arithmetic refusal before appending text.
    pub fn try_push_str(&mut self, input: &str) -> Result<(), MemoryError> {
        self.bytes.extend_from_slice(input.as_bytes())
    }
    /// Append a complete format operation. An error or unwind restores the
    /// original visible text. Even a formatter that ignores a failed write
    /// cannot publish truncated output as success.
    ///
    /// # Errors
    /// Returns the first byte-capacity refusal or formatter error; failed formatting is rolled back.
    pub fn try_write_fmt(&mut self, arguments: fmt::Arguments<'_>) -> Result<(), TextFormatError> {
        let mut writer = CheckedFormat {
            original_length: self.bytes.len(),
            text: self,
            refusal: None,
        };
        let result = fmt::write(&mut writer, arguments);
        if let Some(error) = writer.refusal {
            return Err(TextFormatError::Memory(error));
        }
        result.map_err(TextFormatError::Formatter)?;
        writer.original_length = writer.text.bytes.len();
        Ok(())
    }
    /// Replace text from a caller-proved prefix without another capacity check.
    ///
    /// # Safety
    /// `input.len()` must not exceed this buffer's capacity.
    pub(crate) unsafe fn replace_prevalidated(&mut self, input: &str) {
        // SAFETY: the caller proves the range fits this uniquely owned buffer.
        let destination = unsafe { self.bytes.allocation.get_unchecked_mut(..input.len()) };
        destination.copy_from_slice(input.as_bytes());
        self.bytes.length = input.len();
    }
    ///
    /// # Errors
    /// Returns `MemoryError::InvalidUtf8Boundary` if the selected length splits a UTF-8 code point.
    /// Shorten the visible prefix to at most `length` bytes without growing it.
    pub fn truncate(&mut self, length: usize) -> Result<(), MemoryError> {
        let end = length.min(self.bytes.len());
        if !self.as_str().is_char_boundary(end) {
            return Err(MemoryError::InvalidUtf8Boundary);
        }
        self.bytes.truncate(end);
        Ok(())
    }
}

/// Transactional text formatter retaining the original length and first refusal for rollback.
struct CheckedFormat<'text, 'storage> {
    /// Bounded text builder receiving the current checked formatting transaction.
    text: &'text mut Text<'storage>,
    /// Text length restored if checked formatting fails.
    original_length: usize,
    /// First checked-formatting storage failure retained for rollback.
    refusal: Option<MemoryError>,
}

impl fmt::Write for CheckedFormat<'_, '_> {
    /// Append formatted text through checked storage, retaining the first refusal for transactional rollback.
    fn write_str(&mut self, input: &str) -> fmt::Result {
        if self.refusal.is_some() {
            return Err(fmt::Error);
        }
        self.text.try_push_str(input).map_err(|error| {
            self.refusal = Some(error);
            fmt::Error
        })
    }
}

impl Drop for CheckedFormat<'_, '_> {
    /// Release this capability’s ownership, completing its guarded retirement before backing can be reused.
    fn drop(&mut self) {
        // Every prior and current append ended at a UTF-8 boundary.
        self.text.bytes.truncate(self.original_length);
    }
}

impl fmt::Write for Text<'_> {
    /// Append formatted text through checked storage, retaining the first refusal for transactional rollback.
    fn write_str(&mut self, input: &str) -> fmt::Result {
        self.try_push_str(input).map_err(|_| fmt::Error)
    }
}

impl<T: fmt::Write> fmt::Write for SlotLease<'_, T> {
    /// Append formatted text through checked storage, retaining the first refusal for transactional rollback.
    fn write_str(&mut self, input: &str) -> fmt::Result {
        (**self).write_str(input)
    }
}

/// Exclusive checkout retaining a prepared byte buffer cell.
pub type BufferLease<'a> = SlotLease<'a, Buffer<'a>>;
/// Exclusive checkout retaining a prepared UTF-8 text cell.
pub type TextLease<'a> = SlotLease<'a, Text<'a>>;
/// Shared ownership of a byte buffer and its physical backing.
pub type SharedBuffer<'a> = SharedSlot<'a, Buffer<'a>>;

/// A retained immutable byte view. Every slice holds the complete pool/backing
/// owner, not a byte-count-only claim that could release another view's storage.
pub struct BufferView<'a> {
    /// Retained ownership capability keeping control and backing live.
    owner: SharedBuffer<'a>,
    /// Original free-block start offset saved in the allocation’s inaccessible header.
    start: usize,
    /// Exclusive end offset of the retained initialized byte range.
    end: usize,
}
impl<'a> BufferView<'a> {
    #[must_use]
    /// Retain a view covering the complete currently visible buffer prefix.
    pub fn new(owner: SharedBuffer<'a>) -> Self {
        let end = owner.len();
        Self {
            owner,
            start: 0,
            end,
        }
    }
    ///
    /// # Errors
    /// Returns invalid-range refusal or owner-limit refusal before publishing the slice.
    pub fn slice(&self, range: std::ops::Range<usize>) -> Result<Self, MemoryError> {
        if range.start > range.end || range.end > self.end - self.start {
            return Err(MemoryError::InvalidRange);
        }
        Ok(Self {
            owner: self.owner.try_clone()?,
            start: self.start + range.start,
            end: self.start + range.end,
        })
    }
    ///
    /// # Errors
    /// Returns `MemoryError::OwnerLimit` if the existing owner cannot be retained.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            owner: self.owner.try_clone()?,
            start: self.start,
            end: self.end,
        })
    }
}
impl AsRef<[u8]> for BufferView<'_> {
    /// Borrow the live object addressed by the privately retained pointer.
    fn as_ref(&self) -> &[u8] {
        self.owner
            .as_slice()
            .split_at(self.start)
            .1
            .split_at(self.end - self.start)
            .0
    }
}

// SAFETY contract for both private shims: SlotPool installs the matching T and
// holds its metadata lock with a live slot. Only region charge metadata changes.
/// Update retained accounting on the exact Buffer payload installed for this pool.
///
/// # Safety
/// The pointer must identify the exact initialized payload type for which this tracking shim was installed; its owning lease must remain live.
unsafe fn track_buffer(pointer: std::ptr::NonNull<u8>, retained: bool) {
    // SAFETY: matching concrete Buffer pool; backing lives in this value.
    unsafe {
        pointer
            .cast::<Buffer<'_>>()
            .as_ref()
            .allocation
            .set_retained(retained);
    };
}
/// Update retained accounting on the exact Text payload installed for this pool.
///
/// # Safety
/// The pointer must identify the exact initialized payload type for which this tracking shim was installed; its owning lease must remain live.
unsafe fn track_text(pointer: std::ptr::NonNull<u8>, retained: bool) {
    // SAFETY: matching concrete Text pool; backing lives in this value.
    unsafe {
        pointer
            .cast::<Text<'_>>()
            .as_ref()
            .bytes
            .allocation
            .set_retained(retained);
    };
}

impl<'a> PreparedMemory<'a> {
    ///
    /// # Errors
    /// Returns the actual layout, arithmetic, region-selection, allocation, or ownership refusal while preparing the selected backing.
    pub fn buffer(&self, region: RegionId, capacity: Bytes) -> Result<Buffer<'a>, MemoryError> {
        let layout = Layout::array::<u8>(capacity.get()).map_err(|_| MemoryError::InvalidLayout)?;
        self.allocate(region, layout).map(Buffer::new)
    }
    ///
    /// # Errors
    /// Returns the actual layout, arithmetic, region-selection, allocation, or ownership refusal while preparing the selected backing.
    pub fn text(&self, region: RegionId, capacity: Bytes) -> Result<Text<'a>, MemoryError> {
        self.buffer(region, capacity).map(Text::new)
    }
    ///
    /// # Errors
    /// Returns the actual layout, arithmetic, region-selection, allocation, or ownership refusal while preparing the selected backing.
    pub fn buffers(
        &self,
        region: RegionId,
        count: usize,
        capacity: Bytes,
    ) -> Result<SlotPool<'a, Buffer<'a>>, MemoryError> {
        SlotPool::prepare_tracked(
            self,
            region,
            count,
            |_| self.buffer(region, capacity),
            track_buffer,
        )
    }
    ///
    /// # Errors
    /// Returns the actual layout, arithmetic, region-selection, allocation, or ownership refusal while preparing the selected backing.
    pub fn texts(
        &self,
        region: RegionId,
        count: usize,
        capacity: Bytes,
    ) -> Result<SlotPool<'a, Text<'a>>, MemoryError> {
        SlotPool::prepare_tracked(
            self,
            region,
            count,
            |_| self.text(region, capacity),
            track_text,
        )
    }
}

impl<'a> Memory<'a> {
    /// Allocate a fixed buffer from the sealed bounded-allocation region.
    ///
    /// # Errors
    /// Returns an invalid-layout, policy, capacity, or owner-limit refusal while allocating the selected buffer.
    pub fn buffer(&self, region: RegionId, capacity: Bytes) -> Result<Buffer<'a>, MemoryError> {
        let layout = Layout::array::<u8>(capacity.get()).map_err(|_| MemoryError::InvalidLayout)?;
        self.allocate(region, layout).map(Buffer::new)
    }

    /// Allocate fixed UTF-8 storage using the selected execution policy.
    ///
    /// # Errors
    /// Returns the actual buffer layout, policy, capacity, or ownership refusal.
    pub fn text(&self, region: RegionId, capacity: Bytes) -> Result<Text<'a>, MemoryError> {
        self.buffer(region, capacity).map(Text::new)
    }
}
