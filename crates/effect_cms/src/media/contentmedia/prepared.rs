//! The selected storage for stored media decoding.

use super::{ContentMediaItem, ContentVideo, decode};
use crate::byte_text::BufferWriter;
use effect::memory::{
    Buffer, Bytes, FixedVector, MemoryError, PreparedMemory, RegionId, SlotLease, SlotPool,
};
use std::mem::{ManuallyDrop, MaybeUninit};
use std::num::NonZeroUsize;

/// Append stored media JSON to a prepared destination, rolling back on refusal.
/// # Errors
/// Returns a JSON encoding or prepared output-capacity error. On failure the original output prefix is restored.
pub fn write_content_media_json(
    items: &[ContentMediaItem],
    output: &mut Buffer<'_>,
) -> Result<(), PreparedMediaError> {
    write_json(items, output)
}

/// Append hero-video JSON with the existing HTML-safe string escapes.
/// # Errors
/// Returns a JSON encoding or prepared output-capacity error. On failure the original output prefix is restored.
pub fn write_content_video_json(
    video: &ContentVideo,
    output: &mut Buffer<'_>,
) -> Result<(), PreparedMediaError> {
    write_json(video, output)
}

/// Appends serialized media JSON and rolls back to the original length on error.
fn write_json<T: serde::Serialize + ?Sized>(
    value: &T,
    output: &mut Buffer<'_>,
) -> Result<(), PreparedMediaError> {
    let start = output.len();
    let mut rollback = std::mem::DropGuard::new(output, move |output| output.truncate(start));
    let mut writer = BufferWriter::new(&mut rollback);
    encode_json(value, &mut writer).map_err(|error| {
        writer
            .memory_error()
            .map_or(PreparedMediaError::Json(error), PreparedMediaError::Memory)
    })?;
    let _ = std::mem::DropGuard::dismiss(rollback);
    Ok(())
}

/// Writes media JSON using the HTML-safe string formatter.
pub(super) fn encode_json<T: serde::Serialize + ?Sized>(
    value: &T,
    writer: impl std::io::Write,
) -> Result<(), serde_json::Error> {
    value.serialize(&mut serde_json::Serializer::with_formatter(
        writer,
        HtmlSafeStrings,
    ))
}

/// JSON formatter that escapes characters unsafe in inline HTML script data.
struct HtmlSafeStrings;
impl serde_json::ser::Formatter for HtmlSafeStrings {
    /// Escapes HTML delimiters and Unicode line separators in unescaped string fragments.
    fn write_string_fragment<W: std::io::Write + ?Sized>(
        &mut self,
        writer: &mut W,
        text: &str,
    ) -> std::io::Result<()> {
        let mut start = 0;
        for (index, character) in text.char_indices() {
            let escape = match character {
                '<' => b"\\u003c",
                '>' => b"\\u003e",
                '&' => b"\\u0026",
                '\u{2028}' => b"\\u2028",
                '\u{2029}' => b"\\u2029",
                _ => continue,
            };
            let prefix = text
                .as_bytes()
                .get(start..index)
                .ok_or(std::io::ErrorKind::InvalidData)?;
            writer.write_all(prefix)?;
            writer.write_all(escape)?;
            start = index + character.len_utf8();
        }
        writer.write_all(
            text.as_bytes()
                .get(start..)
                .ok_or(std::io::ErrorKind::InvalidData)?,
        )
    }
}

/// Admission or decoding failure at the stored-media boundary.
#[derive(Debug)]
pub enum PreparedMediaError {
    /// A byte limit or prepared item slot could not be acquired.
    Memory(
        /// Memory refusal while admitting the serialized media record.
        MemoryError,
    ),
    /// The stored document was not accepted by the existing media decoder.
    Json(
        /// JSON decoding failure from the media adapter.
        serde_json::Error,
    ),
}

/// Selected working set for a stored media document.
#[derive(Clone, Copy)]
#[must_use]
pub struct MediaDecodeLimits {
    /// Maximum encoded document bytes before JSON normalization or decoding.
    pub input_bytes: NonZeroUsize,
    /// Maximum working bytes for malformed-token replacement and integer normalization.
    pub normalized_bytes: NonZeroUsize,
    /// Maximum retained media items.
    pub items: NonZeroUsize,
    /// Maximum retained video tags.
    pub video_tags: NonZeroUsize,
}

/// One leased item table. Its field payloads are bounded by the admitted document.
#[must_use]
pub struct PreparedContentMedia {
    /// Retained prepared item slots that keep every decoded record alive.
    items: SlotLease<'static, FixedVector<'static, ContentMediaItem>>,
}

impl PreparedContentMedia {
    /// Borrow the selected items in their original JSON order.
    #[must_use]
    pub fn as_slice(&self) -> &[ContentMediaItem] {
        self.items.as_slice()
    }
}

impl Drop for PreparedContentMedia {
    /// Clears initialized records before returning the prepared table slot.
    fn drop(&mut self) {
        self.items.clear();
    }
}

/// A hero video record retaining its prepared result cell.
#[must_use]
pub struct PreparedContentVideo {
    /// Result slot initialized exactly once before publishing the retained video owner.
    video: ManuallyDrop<SlotLease<'static, MaybeUninit<ContentVideo>>>,
}
impl std::ops::Deref for PreparedContentVideo {
    /// Initialized hero video borrowed from the retained result slot.
    type Target = ContentVideo;

    /// Borrows the video after publication has initialized the slot.
    fn deref(&self) -> &Self::Target {
        // SAFETY: video initializes the unique lease before publishing this owner;
        // only this owner's destructor consumes the initialized record.
        unsafe { self.video.assume_init_ref() }
    }
}
impl Drop for PreparedContentVideo {
    /// Drops the initialized video before returning the slot, including on unwind.
    fn drop(&mut self) {
        // SAFETY: this destructor takes the unique lease once. ManuallyDrop
        // prevents its field destructor from returning the same lease again.
        let video = unsafe { ManuallyDrop::take(&mut self.video) };
        // SAFETY: publication initializes the slot, and no consuming read is
        // exposed before this destructor takes the stored record.
        let value = unsafe { video.assume_init_read() };
        // Return the now-uninitialized slot even if record destruction unwinds.
        let _retire = std::mem::DropGuard::new(video, drop);
        drop(value);
    }
}

/// The selected physical working buffers and retained item tables.
pub struct PreparedMediaDecoder {
    /// Pool of temporary buffers used while normalizing input JSON.
    scratch: SlotPool<'static, Buffer<'static>>,
    /// Pool of fixed item tables retained by decoded media results.
    items: SlotPool<'static, FixedVector<'static, ContentMediaItem>>,
    /// Pool of slots that each hold one initialized video after publication.
    videos: SlotPool<'static, MaybeUninit<ContentVideo>>,
    /// Selected limits checked before decoding or growing the result.
    limits: MediaDecodeLimits,
}

impl PreparedMediaDecoder {
    /// Size the actual regional tables and normalization buffers.
    /// # Errors
    /// Returns a memory error if a table layout or combined decoder payload size overflows.
    pub fn storage_bytes(
        calls: NonZeroUsize,
        limits: MediaDecodeLimits,
    ) -> Result<Bytes, MemoryError> {
        let items = std::alloc::Layout::array::<ContentMediaItem>(limits.items.get())
            .map_err(|_| MemoryError::InvalidLayout)?;
        SlotPool::<Buffer<'static>>::storage_bytes(calls.get())?
            .checked_add(SlotPool::<MaybeUninit<ContentVideo>>::storage_bytes(
                calls.get(),
            )?)?
            .checked_add(
                SlotPool::<FixedVector<'static, ContentMediaItem>>::storage_bytes(calls.get())?,
            )?
            .checked_add(
                Bytes::new(items.size())
                    .checked_add(Bytes::new(limits.normalized_bytes.get()))?
                    .checked_mul(calls.get())?,
            )
    }

    /// Prepare the reusable document workspaces and their item slots.
    /// # Errors
    /// Returns a memory error if the layout or selected region cannot provide the decoder tables and normalization buffers.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        calls: NonZeroUsize,
        limits: MediaDecodeLimits,
    ) -> Result<Self, MemoryError> {
        Self::storage_bytes(calls, limits)?;
        Ok(Self {
            scratch: memory.buffers(
                region,
                calls.get(),
                Bytes::new(limits.normalized_bytes.get()),
            )?,
            items: memory.slots(region, calls.get(), |_| {
                FixedVector::prepare(memory.allocator(region)?, limits.items.get())
            })?,
            videos: memory.slots(region, calls.get(), |_| Ok(MaybeUninit::uninit()))?,
            limits,
        })
    }

    /// Decode retained items after admitting the full item table and scratch.
    /// # Errors
    /// Returns a media error for input limits, unavailable prepared slots, normalization capacity or invalid stored JSON.
    pub fn items(&self, raw: &[u8]) -> Result<Option<PreparedContentMedia>, PreparedMediaError> {
        self.check_input(raw)?;
        if crate::validation::trim_unicode_whitespace(raw).is_empty() {
            return Ok(None);
        }
        let mut result = PreparedContentMedia {
            items: self
                .items
                .try_checkout()
                .map_err(PreparedMediaError::Memory)?,
        };
        let mut scratch = self
            .scratch
            .try_checkout()
            .map_err(PreparedMediaError::Memory)?;
        let document = Self::document(raw, &mut scratch)?;
        let present = decode::fixed_items(document, &mut result.items)?;
        Ok(present.then_some(result))
    }

    /// Decode the existing hero-video shape using a bounded document workspace.
    /// # Errors
    /// Returns a media error for input limits, unavailable prepared slots, normalization capacity or invalid stored JSON.
    pub fn video(
        &self,
        raw: Option<&[u8]>,
    ) -> Result<Option<PreparedContentVideo>, PreparedMediaError> {
        let Some(raw) = raw else { return Ok(None) };
        self.check_input(raw)?;
        if crate::validation::trim_unicode_whitespace(raw).is_empty() {
            return Ok(None);
        }
        let mut scratch = self
            .scratch
            .try_checkout()
            .map_err(PreparedMediaError::Memory)?;
        let mut result = self
            .videos
            .try_checkout()
            .map_err(PreparedMediaError::Memory)?;
        let document = Self::document(raw, &mut scratch)?;
        result.write(decode::bounded_video_document(
            document,
            self.limits.video_tags.get(),
        )?);
        Ok(Some(PreparedContentVideo {
            video: ManuallyDrop::new(result),
        }))
    }

    /// Rejects encoded documents larger than the configured input bound.
    const fn check_input(&self, raw: &[u8]) -> Result<(), PreparedMediaError> {
        if raw.len() > self.limits.input_bytes.get() {
            return Err(PreparedMediaError::Memory(MemoryError::ValueTooLarge {
                requested: Bytes::new(raw.len()),
                capacity: Bytes::new(self.limits.input_bytes.get()),
            }));
        }
        Ok(())
    }

    /// Returns normalized input from scratch, or raw input so Serde reports malformed syntax.
    fn document<'a>(
        raw: &'a [u8],
        scratch: &'a mut Buffer<'static>,
    ) -> Result<&'a [u8], PreparedMediaError> {
        scratch.clear();
        if crate::json_text::write_normalized_json(raw, true, |bytes| {
            scratch.extend_from_slice(bytes)
        })
        .map_err(PreparedMediaError::Memory)?
        {
            Ok(scratch.as_slice())
        } else {
            // Malformed string syntax still takes the original serde error path.
            Ok(raw)
        }
    }
}
