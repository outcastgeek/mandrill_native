//! Bounded regional HTML byte sink, split-outlet cursor, SSE line-prefix streaming,
//! and zero-allocation escaping writers.
//!
//! Every emitted byte writes directly into a caller-owned `effect::memory::Buffer<'static>`
//! (or counts exact bytes in `Measure` mode) with sticky `HtmlError` refusal and atomic
//! `checkpoint` / `rollback`. Zero global-heap `String` or `Vec` allocations occur here.

use crate::error::HtmlError;
use crate::security::{
    contains_comment_breakout, contains_raw_text_breakout, html_entity, is_safe_url,
    is_valid_html_attr, is_valid_html_tag,
};
use effect::memory::{Buffer, Bytes};
use std::fmt;

/// Explicitly attested pre-escaped HTML markup.
///
/// Constructing `TrustedHtml::new` is the sole explicit trust boundary for emitting
/// unescaped markup into an `HtmlSink`. Interior NUL bytes are still rejected.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct TrustedHtml<'a>(&'a str);

impl<'a> TrustedHtml<'a> {
    /// Attest that `markup` is already trusted, balanced HTML (rejects NUL bytes).
    ///
    /// # Errors
    /// Returns [`HtmlError::NullByte`] if `markup` contains an interior NUL byte.
    pub fn new(markup: &'a str) -> Result<Self, HtmlError> {
        if markup.as_bytes().contains(&0) {
            return Err(HtmlError::NullByte);
        }
        Ok(Self(markup))
    }

    /// Borrow the underlying trusted HTML string slice.
    #[must_use]
    pub const fn as_str(&self) -> &'a str {
        self.0
    }
}

/// Completed measurement or write byte count from [`HtmlSink::finish`].
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct HtmlMetrics {
    /// Exact total bytes measured or written into the regional buffer.
    pub bytes: Bytes,
}

/// Completed split-tree byte counts from [`HtmlSink::finish_split`].
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct SplitMetrics {
    /// Exact byte length emitted before the single `stream_outlet()` marker.
    pub prefix_bytes: Bytes,
    /// Exact byte length emitted after the single `stream_outlet()` marker.
    pub suffix_bytes: Bytes,
}

/// Opaque rollback cursor captured via [`HtmlSink::checkpoint`].
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct SinkCheckpoint {
    prefix_len: usize,
    suffix_len: usize,
    seen_outlets: usize,
}

/// Datastar SSE line-prefix streaming mode.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SsePrefixMode {
    /// Normal HTML writing (newlines pass through untouched).
    None,
    /// Datastar `datastar-patch-elements`: each `\n` emits `\ndata: elements ` (rejects `\r`, `\0`).
    Elements,
    /// Datastar `datastar-patch-signals`: each `\n` emits `\ndata: signals ` (rejects `\r`, `\0`).
    Signals,
}

/// Internal storage mode backing an [`HtmlSink`].
enum SinkMode<'a> {
    Measure {
        bytes: usize,
        max_bytes: usize,
    },
    MeasureSplit {
        prefix_bytes: usize,
        suffix_bytes: usize,
        seen_outlets: usize,
        max_prefix_bytes: usize,
        max_suffix_bytes: usize,
    },
    Write {
        output: &'a mut Buffer<'static>,
        max_bytes: usize,
    },
    Split {
        prefix: &'a mut Buffer<'static>,
        suffix: &'a mut Buffer<'static>,
        seen_outlets: usize,
        max_prefix_bytes: usize,
        max_suffix_bytes: usize,
    },
}

/// Bounded regional HTML byte sink with sticky error refusal and transactional rollback.
pub struct HtmlSink<'a> {
    mode: SinkMode<'a>,
    sse_mode: SsePrefixMode,
    first_error: Option<HtmlError>,
}

impl<'a> HtmlSink<'a> {
    /// Create a measuring sink validating all security invariants up to `max_bytes`.
    #[must_use]
    pub const fn measuring(max_bytes: Bytes) -> Self {
        Self {
            mode: SinkMode::Measure {
                bytes: 0,
                max_bytes: max_bytes.get(),
            },
            sse_mode: SsePrefixMode::None,
            first_error: None,
        }
    }

    /// Create a split-measuring sink validating a single `stream_outlet()` split up to explicit caps.
    #[must_use]
    pub const fn measuring_split(max_prefix_bytes: Bytes, max_suffix_bytes: Bytes) -> Self {
        Self {
            mode: SinkMode::MeasureSplit {
                prefix_bytes: 0,
                suffix_bytes: 0,
                seen_outlets: 0,
                max_prefix_bytes: max_prefix_bytes.get(),
                max_suffix_bytes: max_suffix_bytes.get(),
            },
            sse_mode: SsePrefixMode::None,
            first_error: None,
        }
    }

    /// Create a writing sink targeting a consumer-owned regional [`Buffer`], capped at its capacity.
    #[must_use]
    pub fn writing(output: &'a mut Buffer<'static>) -> Self {
        let cap = output.capacity().get();
        Self {
            mode: SinkMode::Write {
                output,
                max_bytes: cap,
            },
            sse_mode: SsePrefixMode::None,
            first_error: None,
        }
    }

    /// Create a writing sink with an explicit caller byte limit (never silently widens past buffer capacity).
    #[must_use]
    pub const fn writing_capped(output: &'a mut Buffer<'static>, max_bytes: Bytes) -> Self {
        Self {
            mode: SinkMode::Write {
                output,
                max_bytes: max_bytes.get(),
            },
            sse_mode: SsePrefixMode::None,
            first_error: None,
        }
    }

    /// Create a single-pass split sink writing balanced prefix/suffix buffers around `stream_outlet()`.
    #[must_use]
    pub const fn writing_split(
        prefix: &'a mut Buffer<'static>,
        suffix: &'a mut Buffer<'static>,
        max_prefix_bytes: Bytes,
        max_suffix_bytes: Bytes,
    ) -> Self {
        Self {
            mode: SinkMode::Split {
                prefix,
                suffix,
                seen_outlets: 0,
                max_prefix_bytes: max_prefix_bytes.get(),
                max_suffix_bytes: max_suffix_bytes.get(),
            },
            sse_mode: SsePrefixMode::None,
            first_error: None,
        }
    }

    /// Whether a sticky failure has already been recorded on this sink.
    #[must_use]
    #[inline]
    pub const fn has_error(&self) -> bool {
        self.first_error.is_some()
    }

    /// Inspect the first recorded sticky error, if any.
    #[must_use]
    #[inline]
    pub const fn error(&self) -> Option<HtmlError> {
        self.first_error
    }

    /// Latch the first error and short-circuit all subsequent writes.
    #[inline]
    pub const fn record_error(&mut self, error: HtmlError) {
        if self.first_error.is_none() {
            self.first_error = Some(error);
        }
    }

    /// Capture an atomic rollback checkpoint for transactional sub-renders.
    #[must_use]
    pub const fn checkpoint(&self) -> SinkCheckpoint {
        match &self.mode {
            SinkMode::Measure { bytes, .. } => SinkCheckpoint {
                prefix_len: *bytes,
                suffix_len: 0,
                seen_outlets: 0,
            },
            SinkMode::MeasureSplit {
                prefix_bytes,
                suffix_bytes,
                seen_outlets,
                ..
            } => SinkCheckpoint {
                prefix_len: *prefix_bytes,
                suffix_len: *suffix_bytes,
                seen_outlets: *seen_outlets,
            },
            SinkMode::Write { output, .. } => SinkCheckpoint {
                prefix_len: output.len(),
                suffix_len: 0,
                seen_outlets: 0,
            },
            SinkMode::Split {
                prefix,
                suffix,
                seen_outlets,
                ..
            } => SinkCheckpoint {
                prefix_len: prefix.len(),
                suffix_len: suffix.len(),
                seen_outlets: *seen_outlets,
            },
        }
    }

    /// Restore the sink's written lengths and outlet state to `checkpoint`.
    pub fn rollback(&mut self, checkpoint: SinkCheckpoint) {
        match &mut self.mode {
            SinkMode::Measure { bytes, .. } => {
                *bytes = checkpoint.prefix_len;
            }
            SinkMode::MeasureSplit {
                prefix_bytes,
                suffix_bytes,
                seen_outlets,
                ..
            } => {
                *prefix_bytes = checkpoint.prefix_len;
                *suffix_bytes = checkpoint.suffix_len;
                *seen_outlets = checkpoint.seen_outlets;
            }
            SinkMode::Write { output, .. } => {
                output.truncate(checkpoint.prefix_len);
            }
            SinkMode::Split {
                prefix,
                suffix,
                seen_outlets,
                ..
            } => {
                prefix.truncate(checkpoint.prefix_len);
                suffix.truncate(checkpoint.suffix_len);
                *seen_outlets = checkpoint.seen_outlets;
            }
        }
    }

    /// Set the active Datastar SSE line-prefix streaming mode.
    #[inline]
    pub const fn set_sse_prefix_mode(&mut self, mode: SsePrefixMode) {
        self.sse_mode = mode;
    }

    /// Emit raw trusted protocol bytes (routing through SSE line-prefixing if enabled).
    pub(crate) fn write_raw_bytes(&mut self, bytes: &[u8]) {
        if self.first_error.is_some() || bytes.is_empty() {
            return;
        }
        match self.sse_mode {
            SsePrefixMode::None => self.append_unchecked(bytes),
            SsePrefixMode::Elements => self.write_sse_prefixed(bytes, b"\ndata: elements "),
            SsePrefixMode::Signals => self.write_sse_prefixed(bytes, b"\ndata: signals "),
        }
    }

    /// Emit a single raw trusted byte (routing through SSE line-prefixing if enabled).
    #[inline]
    pub(crate) fn write_raw_byte(&mut self, byte: u8) {
        let single = [byte];
        self.write_raw_bytes(&single);
    }

    /// Emit a static protocol string (e.g. tag delimiters `"<"`, `">"`).
    #[inline]
    pub(crate) fn write_static(&mut self, text: &'static str) {
        self.write_raw_bytes(text.as_bytes());
    }

    /// Write bytes under an active SSE line-prefix mode, rejecting CR and NUL.
    fn write_sse_prefixed(&mut self, bytes: &[u8], line_prefix: &[u8]) {
        let mut start = 0usize;
        for (idx, &b) in bytes.iter().enumerate() {
            if b == 0 {
                self.record_error(HtmlError::NullByte);
                return;
            }
            if b == b'\r' {
                self.record_error(HtmlError::InvalidSseField);
                return;
            }
            if b == b'\n' {
                if let Some(chunk) = bytes.get(start..idx)
                    && !chunk.is_empty()
                {
                    self.append_unchecked(chunk);
                }
                self.append_unchecked(line_prefix);
                start = idx + 1;
            }
        }
        if let Some(tail) = bytes.get(start..)
            && !tail.is_empty()
        {
            self.append_unchecked(tail);
        }
    }

    /// Append bytes directly into the active storage destination, enforcing explicit caps.
    fn append_unchecked(&mut self, bytes: &[u8]) {
        if self.first_error.is_some() || bytes.is_empty() {
            return;
        }
        match &mut self.mode {
            SinkMode::Measure {
                bytes: count,
                max_bytes,
            } => {
                let limit = *max_bytes;
                let Some(next) = count.checked_add(bytes.len()) else {
                    self.record_error(HtmlError::budget_exceeded(usize::MAX, limit));
                    return;
                };
                if next > limit {
                    self.record_error(HtmlError::budget_exceeded(next, limit));
                    return;
                }
                *count = next;
            }
            SinkMode::MeasureSplit {
                prefix_bytes,
                suffix_bytes,
                seen_outlets,
                max_prefix_bytes,
                max_suffix_bytes,
            } => {
                let (target, limit) = if *seen_outlets == 0 {
                    (prefix_bytes, *max_prefix_bytes)
                } else {
                    (suffix_bytes, *max_suffix_bytes)
                };
                let Some(next) = target.checked_add(bytes.len()) else {
                    self.record_error(HtmlError::budget_exceeded(usize::MAX, limit));
                    return;
                };
                if next > limit {
                    self.record_error(HtmlError::budget_exceeded(next, limit));
                    return;
                }
                *target = next;
            }
            SinkMode::Write { output, max_bytes } => {
                let limit = *max_bytes;
                let Some(next) = output.len().checked_add(bytes.len()) else {
                    self.record_error(HtmlError::budget_exceeded(usize::MAX, limit));
                    return;
                };
                if next > limit {
                    self.record_error(HtmlError::budget_exceeded(next, limit));
                    return;
                }
                if let Err(err) = output.extend_from_slice(bytes) {
                    self.record_error(HtmlError::Memory(err));
                }
            }
            SinkMode::Split {
                prefix,
                suffix,
                seen_outlets,
                max_prefix_bytes,
                max_suffix_bytes,
            } => {
                let (output, limit) = if *seen_outlets == 0 {
                    (&mut **prefix, *max_prefix_bytes)
                } else {
                    (&mut **suffix, *max_suffix_bytes)
                };
                let Some(next) = output.len().checked_add(bytes.len()) else {
                    self.record_error(HtmlError::budget_exceeded(usize::MAX, limit));
                    return;
                };
                if next > limit {
                    self.record_error(HtmlError::budget_exceeded(next, limit));
                    return;
                }
                if let Err(err) = output.extend_from_slice(bytes) {
                    self.record_error(HtmlError::Memory(err));
                }
            }
        }
    }

    /// Escape untrusted text (`& < > " '`) directly into the sink, rejecting NUL bytes.
    pub fn write_escaped_text(&mut self, text: &str) {
        if self.first_error.is_some() {
            return;
        }
        let bytes = text.as_bytes();
        if bytes.contains(&0) {
            self.record_error(HtmlError::NullByte);
            return;
        }
        let Some(first) = bytes.iter().position(|&b| html_entity(b).is_some()) else {
            self.write_raw_bytes(bytes);
            return;
        };
        if let Some(prefix) = bytes.get(..first)
            && !prefix.is_empty()
        {
            self.write_raw_bytes(prefix);
        }
        let mut start = first;
        if let Some(tail) = bytes.get(first..) {
            for (offset, &byte) in tail.iter().enumerate() {
                let Some(entity) = html_entity(byte) else {
                    continue;
                };
                let idx = first + offset;
                if let Some(chunk) = bytes.get(start..idx)
                    && !chunk.is_empty()
                {
                    self.write_raw_bytes(chunk);
                }
                self.write_raw_bytes(entity);
                start = idx + 1;
            }
        }
        if let Some(suffix) = bytes.get(start..)
            && !suffix.is_empty()
        {
            self.write_raw_bytes(suffix);
        }
    }

    /// Escape an untrusted attribute value (`& < > " '`), rejecting NUL bytes.
    #[inline]
    pub fn write_escaped_attr(&mut self, value: &str) {
        self.write_escaped_text(value);
    }

    /// Format any `fmt::Display` value directly through HTML escaping (zero intermediate `String`).
    pub fn write_escaped_display(&mut self, value: &impl fmt::Display) {
        if self.first_error.is_some() {
            return;
        }
        let mut writer = HtmlEscapedFmtWriter { sink: self };
        if fmt::write(&mut writer, format_args!("{value}")).is_err() && !self.has_error() {
            self.record_error(HtmlError::Format);
        }
    }

    /// Format `fmt::Arguments` directly through HTML escaping (zero intermediate `String`).
    pub fn write_escaped_fmt(&mut self, args: fmt::Arguments<'_>) {
        if self.first_error.is_some() {
            return;
        }
        let mut writer = HtmlEscapedFmtWriter { sink: self };
        if fmt::write(&mut writer, args).is_err() && !self.has_error() {
            self.record_error(HtmlError::Format);
        }
    }

    /// Validate a URL with [`is_safe_url`] before escaping and writing its attribute value.
    pub fn write_sanitized_url(&mut self, url: &str) {
        if self.first_error.is_some() {
            return;
        }
        if url.as_bytes().contains(&0) {
            self.record_error(HtmlError::NullByte);
            return;
        }
        if !is_safe_url(url) {
            self.record_error(HtmlError::UnsafeUrl);
            return;
        }
        self.write_escaped_attr(url);
    }

    /// Validate and write a raw tag name into `<tag` or `</tag>`.
    pub(crate) fn write_validated_tag_name(&mut self, tag: &str) {
        if self.first_error.is_some() {
            return;
        }
        if !is_valid_html_tag(tag) {
            self.record_error(HtmlError::InvalidTagName);
            return;
        }
        self.write_raw_bytes(tag.as_bytes());
    }

    /// Validate and write a raw attribute name into ` name="..."`.
    pub(crate) fn write_validated_attr_name(&mut self, name: &str) {
        if self.first_error.is_some() {
            return;
        }
        if !is_valid_html_attr(name) {
            self.record_error(HtmlError::InvalidAttributeName);
            return;
        }
        self.write_raw_bytes(name.as_bytes());
    }

    /// Emit raw-text content inside `<script>` / `<style>` after checking for closing-tag breakout.
    pub fn write_raw_text_checked(&mut self, tag_name: &str, body: &str) {
        if self.first_error.is_some() {
            return;
        }
        let bytes = body.as_bytes();
        if bytes.contains(&0) {
            self.record_error(HtmlError::NullByte);
            return;
        }
        if contains_raw_text_breakout(tag_name, bytes) {
            self.record_error(HtmlError::RawTextBreakout);
            return;
        }
        self.write_raw_bytes(bytes);
    }

    /// Emit an HTML comment `<!-- ... -->` after checking for comment breakout sequences.
    pub fn write_comment_checked(&mut self, body: &str) {
        if self.first_error.is_some() {
            return;
        }
        let bytes = body.as_bytes();
        if bytes.contains(&0) {
            self.record_error(HtmlError::NullByte);
            return;
        }
        if contains_comment_breakout(bytes) {
            self.record_error(HtmlError::CommentBreakout);
            return;
        }
        self.write_static("<!--");
        self.write_raw_bytes(bytes);
        self.write_static("-->");
    }

    /// Emit JSON bytes inside `<script type="application/json">`, escaping `<`, `>`, `&`,
    /// U+2028 (`\xE2\x80\xA8`), and U+2029 (`\xE2\x80\xA9`) on the fly without intermediate allocation.
    pub fn write_escaped_script_json_bytes(&mut self, bytes: &[u8]) {
        if self.first_error.is_some() || bytes.is_empty() {
            return;
        }
        let mut start = 0usize;
        let mut i = 0usize;
        while let Some(&b) = bytes.get(i) {
            if b == 0 {
                self.record_error(HtmlError::NullByte);
                return;
            }
            let escape: Option<(&'static [u8], usize)> = match b {
                b'<' => Some((b"\\u003c", 1)),
                b'>' => Some((b"\\u003e", 1)),
                b'&' => Some((b"\\u0026", 1)),
                0xE2 if bytes.get(i + 1) == Some(&0x80) && bytes.get(i + 2) == Some(&0xA8) => {
                    Some((b"\\u2028", 3))
                }
                0xE2 if bytes.get(i + 1) == Some(&0x80) && bytes.get(i + 2) == Some(&0xA9) => {
                    Some((b"\\u2029", 3))
                }
                _ => None,
            };
            if let Some((replacement, advance)) = escape {
                if let Some(chunk) = bytes.get(start..i)
                    && !chunk.is_empty()
                {
                    self.write_raw_bytes(chunk);
                }
                self.write_raw_bytes(replacement);
                i += advance;
                start = i;
            } else {
                i += 1;
            }
        }
        if let Some(tail) = bytes.get(start..)
            && !tail.is_empty()
        {
            self.write_raw_bytes(tail);
        }
    }

    /// Emit pre-attested [`TrustedHtml`] markup without re-escaping.
    pub fn write_trusted(&mut self, trusted: TrustedHtml<'_>) {
        if self.first_error.is_some() {
            return;
        }
        let bytes = trusted.as_str().as_bytes();
        if bytes.contains(&0) {
            self.record_error(HtmlError::NullByte);
            return;
        }
        self.write_raw_bytes(bytes);
    }

    /// Mark the single `stream_outlet()` split point in a balanced single-tree page.
    pub const fn mark_stream_outlet(&mut self) {
        if self.first_error.is_some() {
            return;
        }
        match &mut self.mode {
            SinkMode::MeasureSplit { seen_outlets, .. } | SinkMode::Split { seen_outlets, .. } => {
                *seen_outlets = seen_outlets.saturating_add(1);
                let found = *seen_outlets;
                if found > 1 {
                    self.record_error(HtmlError::StreamOutletCount { found });
                }
            }
            SinkMode::Measure { .. } | SinkMode::Write { .. } => {
                self.record_error(HtmlError::StreamOutletCount { found: 1 });
            }
        }
    }

    /// Finalize a non-split measuring or writing sink and return exact written/measured bytes.
    ///
    /// # Errors
    /// Returns the first sticky [`HtmlError`] recorded during emission.
    pub const fn finish(self) -> Result<HtmlMetrics, HtmlError> {
        if let Some(err) = self.first_error {
            return Err(err);
        }
        match self.mode {
            SinkMode::Measure { bytes, .. } => Ok(HtmlMetrics {
                bytes: Bytes::new(bytes),
            }),
            SinkMode::Write { output, .. } => Ok(HtmlMetrics {
                bytes: Bytes::new(output.len()),
            }),
            SinkMode::MeasureSplit { seen_outlets, .. } | SinkMode::Split { seen_outlets, .. } => {
                Err(HtmlError::StreamOutletCount {
                    found: seen_outlets,
                })
            }
        }
    }

    /// Finalize a split measuring or writing sink, enforcing `seen_outlets == 1`.
    ///
    /// # Errors
    /// Returns the first sticky [`HtmlError`] or [`HtmlError::StreamOutletCount`] if `seen_outlets != 1`.
    pub const fn finish_split(self) -> Result<SplitMetrics, HtmlError> {
        if let Some(err) = self.first_error {
            return Err(err);
        }
        match self.mode {
            SinkMode::MeasureSplit {
                prefix_bytes,
                suffix_bytes,
                seen_outlets,
                ..
            } => {
                if seen_outlets != 1 {
                    return Err(HtmlError::StreamOutletCount {
                        found: seen_outlets,
                    });
                }
                Ok(SplitMetrics {
                    prefix_bytes: Bytes::new(prefix_bytes),
                    suffix_bytes: Bytes::new(suffix_bytes),
                })
            }
            SinkMode::Split {
                prefix,
                suffix,
                seen_outlets,
                ..
            } => {
                if seen_outlets != 1 {
                    return Err(HtmlError::StreamOutletCount {
                        found: seen_outlets,
                    });
                }
                Ok(SplitMetrics {
                    prefix_bytes: Bytes::new(prefix.len()),
                    suffix_bytes: Bytes::new(suffix.len()),
                })
            }
            SinkMode::Measure { .. } | SinkMode::Write { .. } => {
                Err(HtmlError::StreamOutletCount { found: 0 })
            }
        }
    }
}

/// `core::fmt::Write` adapter routing formatted output directly through [`HtmlSink::write_escaped_text`].
pub struct HtmlEscapedFmtWriter<'writer, 'sink> {
    sink: &'writer mut HtmlSink<'sink>,
}

impl fmt::Write for HtmlEscapedFmtWriter<'_, '_> {
    fn write_str(&mut self, s: &str) -> fmt::Result {
        if self.sink.has_error() {
            return Err(fmt::Error);
        }
        self.sink.write_escaped_text(s);
        if self.sink.has_error() {
            Err(fmt::Error)
        } else {
            Ok(())
        }
    }
}
