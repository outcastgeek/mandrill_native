//! Zero-allocation packed annotation wire decoder for `effect_tracing_bridge`.
//!
//! All prepared span storage, open-addressed span indexing, native span lifecycle, and
//! prepared logging are delegated directly to `crates/effect_tracing::TracingBackend`
//! (`TracingBackend::prepare`, `TracingBackend::start_prepared_span`,
//! `TracingBackend::finish_span`, and `TracingBackend::logger_prepared`).

use core::fmt;
use core::mem::size_of;
use core::num::NonZeroUsize;
use effect::memory::MemoryError;
use mojo_effect_bridge::abi::BridgeStatus;

/// Native-word byte width used for packed annotation length prefixes.
const WORD: usize = size_of::<usize>();
/// Bounded stack-backed pair slice capacity required by `effect::Logger::emit_prepared`
/// (`annotations: &[(&str, &str)]`) without heap allocation.
pub const MAX_ANNOTATION_PAIRS: usize = 64;

/// Validated zero-copy view over packed `[key_len: usize][key][val_len: usize][val]` bytes.
#[derive(Clone, Copy)]
pub struct PackedAnnotations<'a> {
    bytes: &'a [u8],
    count: usize,
}

impl<'a> PackedAnnotations<'a> {
    /// Validate packed annotation framing, UTF-8, pair count (bounded by
    /// [`MAX_ANNOTATION_PAIRS`]), and byte budget without allocating.
    ///
    /// # Errors
    /// Returns:
    /// - `BridgeStatus::Config` if `max_pairs > MAX_ANNOTATION_PAIRS`
    /// - `BridgeStatus::MemoryTooLarge` if `bytes.len() > max_bytes`
    /// - `BridgeStatus::MemoryNoSlot` if pair count exceeds `max_pairs`
    /// - `BridgeStatus::Invalid` if framing is truncated or contains invalid UTF-8
    pub fn parse(
        bytes: &'a [u8],
        max_pairs: usize,
        max_bytes: usize,
    ) -> Result<Self, BridgeStatus> {
        if max_pairs > MAX_ANNOTATION_PAIRS {
            return Err(BridgeStatus::Config);
        }
        if bytes.len() > max_bytes {
            return Err(BridgeStatus::MemoryTooLarge);
        }
        let mut cursor = bytes;
        let mut count = 0usize;
        while !cursor.is_empty() {
            if count == max_pairs {
                return Err(BridgeStatus::MemoryNoSlot);
            }
            let _key = take_packed_str(&mut cursor).ok_or(BridgeStatus::Invalid)?;
            let _val = take_packed_str(&mut cursor).ok_or(BridgeStatus::Invalid)?;
            count += 1;
        }
        Ok(Self { bytes, count })
    }

    /// Number of validated key-value annotation pairs.
    #[must_use]
    pub const fn count(&self) -> usize {
        self.count
    }

    /// Borrow key-value pairs in packed wire order with zero allocations.
    pub fn iter(&self) -> impl Iterator<Item = (&'a str, &'a str)> {
        let mut cursor = self.bytes;
        core::iter::from_fn(move || {
            let key = take_packed_str(&mut cursor)?;
            let val = take_packed_str(&mut cursor)?;
            Some((key, val))
        })
    }

    /// Materialize borrowed key-value pairs as a contiguous slice for `Logger::emit_prepared`.
    ///
    /// Uses a fixed stack buffer bounded by [`MAX_ANNOTATION_PAIRS`] (`64`) with strictly zero
    /// global-heap allocations (`PackedAnnotations::parse` enforces
    /// `self.count <= MAX_ANNOTATION_PAIRS`).
    ///
    /// # Errors
    /// Returns `BridgeStatus::MemoryNoSlot` if more than [`MAX_ANNOTATION_PAIRS`] pairs exist.
    pub fn with_pairs<R>(
        &self,
        f: impl FnOnce(&[(&'a str, &'a str)]) -> R,
    ) -> Result<R, BridgeStatus> {
        if self.count == 0 {
            return Ok(f(&[]));
        }
        let mut stack = [("", ""); MAX_ANNOTATION_PAIRS];
        let mut written = 0usize;
        for pair in self.iter() {
            let slot = stack.get_mut(written).ok_or(BridgeStatus::MemoryNoSlot)?;
            *slot = pair;
            written += 1;
        }
        let slice = stack.get(..written).ok_or(BridgeStatus::Invalid)?;
        Ok(f(slice))
    }
}

impl fmt::Debug for PackedAnnotations<'_> {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        // Never expose potentially sensitive annotation values in debug formatting;
        // matches `crates/effect_tracing/src/prepared.rs` (`PreparedSpanStart::fmt`).
        formatter
            .debug_struct("PreparedSpanAnnotations")
            .field("annotations", &self.count)
            .finish_non_exhaustive()
    }
}

/// Consume one native-endian length-prefixed UTF-8 string from packed bytes.
fn take_packed_str<'a>(bytes: &mut &'a [u8]) -> Option<&'a str> {
    let (len_bytes, rest) = bytes.split_first_chunk::<WORD>()?;
    let len = usize::from_ne_bytes(*len_bytes);
    let (text, tail) = rest.split_at_checked(len)?;
    *bytes = tail;
    core::str::from_utf8(text).ok()
}

/// Convert validated `CTracingCapacity` spans count into `NonZeroUsize`.
///
/// # Errors
/// Returns `MemoryError::InvalidLayout` if `spans == 0`.
pub const fn nonzero_spans(spans: usize) -> Result<NonZeroUsize, MemoryError> {
    match NonZeroUsize::new(spans) {
        Some(value) => Ok(value),
        None => Err(MemoryError::InvalidLayout),
    }
}
