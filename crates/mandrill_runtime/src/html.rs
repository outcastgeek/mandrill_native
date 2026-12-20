//! Regional `effect_html` byte-sink handles, `SharedHtml` freezing, out-of-order HTML5
//! Declarative Shadow DOM (`DSD`) Suspense streaming coordinator, and `Datastar` v1 SSE formatting.
//!
//! Every sink buffer, Suspense suffix buffer, and DSD patch buffer is allocated strictly inside
//! [`REGION_HTML`] via `effect::memory::Memory::buffer`. All HTML escaping, attribute validation,
//! URL scheme sanitization, `<script type="application/json">` escaping, DSD rendering, and
//! Datastar SSE framing delegate 100% to `crates/effect_html`.

use crate::abi::{MandrillDatastarMode, MandrillStatus};
use crate::http::{HttpServerState, RESPONSE_FLAG_STREAM};
use crate::memory::REGION_HTML;
use effect::memory::{Buffer, Bytes, Memory, MemoryError};
use effect_html::SharedHtml;
use effect_html::attrs::{BoolAttr, DynamicAttr, UrlAttr, emit_attrs};
use effect_html::compose::HtmlWriter;
use effect_html::datastar::{
    DatastarPatchMode, emit_datastar_patch_elements, emit_datastar_patch_raw_signals,
    emit_datastar_remove_elements,
};
use effect_html::elements::{HtmlNode, ShadowRootMode, TrustedHtmlNode};
use effect_html::error::HtmlError;
use effect_html::security::{
    is_raw_text_tag, is_safe_url, is_valid_html_attr, is_valid_html_tag, is_void_tag,
};
use effect_html::sink::{HtmlSink, TrustedHtml};
use effect_html::tags::{div, shadow_root, slot};
use http::StatusCode;
use native_interop::BorrowedSlice;
use serde_json::Value;
use std::collections::{BTreeMap, BTreeSet};
use std::sync::{Mutex, PoisonError};

/// `Datastar` merge flag bit 0: emit `data: useViewTransition true`.
pub const DATASTAR_FLAG_USE_VIEW_TRANSITION: u32 = 1 << 0;
/// Mask of all recognized `Datastar` merge flags.
const DATASTAR_KNOWN_FLAGS: u32 = DATASTAR_FLAG_USE_VIEW_TRANSITION;

/// Map a regional [`MemoryError`] into a stable [`MandrillStatus`].
#[must_use]
const fn map_memory_error(err: MemoryError) -> MandrillStatus {
    match err {
        MemoryError::BudgetExceeded { .. }
        | MemoryError::Exhausted { .. }
        | MemoryError::ValueTooLarge { .. }
        | MemoryError::CapacityExceeded { .. } => MandrillStatus::MemoryUnderbudget,
        MemoryError::NoSlot | MemoryError::OwnerLimit => MandrillStatus::NoSlot,
        MemoryError::Closed => MandrillStatus::Closed,
        MemoryError::UnknownRegion(_) => MandrillStatus::SubsystemDisabled,
        MemoryError::ArithmeticOverflow
        | MemoryError::CollectionReservationFailed
        | MemoryError::Busy
        | MemoryError::InvalidUtf8Boundary
        | MemoryError::InvalidRange
        | MemoryError::MissingRuntimeStorage
        | MemoryError::UnsupportedRunContract
        | MemoryError::ConstructionAlreadyBound
        | MemoryError::ConstructionUnbound
        | MemoryError::ConstructionDuplicateKey(_)
        | MemoryError::ConstructionMissingKey(_)
        | MemoryError::ConstructionTypeMismatch(_)
        | MemoryError::ConstructionAlreadyClaimed(_)
        | MemoryError::ControlPoolAlias
        | MemoryError::InvalidLayout
        | MemoryError::DuplicateRegion(_)
        | MemoryError::BackingAllocationFailed
        | MemoryError::BackingExceedsBudget { .. }
        | MemoryError::UnsupportedAlignment { .. }
        | MemoryError::Sealed
        | MemoryError::NotSealed
        | MemoryError::PreparedOnly => MandrillStatus::InternalDefect,
    }
}

/// Map an `effect_html` [`HtmlError`] into a stable [`MandrillStatus`].
#[must_use]
const fn map_html_error(err: HtmlError) -> MandrillStatus {
    match err {
        HtmlError::Memory(mem) => map_memory_error(mem),
        HtmlError::BudgetExceeded { .. } => MandrillStatus::MemoryUnderbudget,
        HtmlError::InvalidTagName
        | HtmlError::InvalidAttributeName
        | HtmlError::UnsafeUrl
        | HtmlError::RawTextBreakout
        | HtmlError::ScriptJson { .. }
        | HtmlError::CommentBreakout
        | HtmlError::NullByte
        | HtmlError::StreamOutletCount { .. }
        | HtmlError::InvalidSseField
        | HtmlError::Format
        | HtmlError::Localization
        | HtmlError::BoundaryFinalizationFailed => MandrillStatus::ProtocolError,
    }
}

/// Map C-ABI [`MandrillDatastarMode`] exhaustively into `effect_html`'s [`DatastarPatchMode`].
#[must_use]
const fn map_datastar_mode(mode: MandrillDatastarMode) -> DatastarPatchMode {
    match mode {
        MandrillDatastarMode::Outer => DatastarPatchMode::Outer,
        MandrillDatastarMode::Inner => DatastarPatchMode::Inner,
        MandrillDatastarMode::Replace => DatastarPatchMode::Replace,
        MandrillDatastarMode::Prepend => DatastarPatchMode::Prepend,
        MandrillDatastarMode::Append => DatastarPatchMode::Append,
        MandrillDatastarMode::Before => DatastarPatchMode::Before,
        MandrillDatastarMode::After => DatastarPatchMode::After,
        MandrillDatastarMode::Remove => DatastarPatchMode::Remove,
    }
}

/// Snapshot captured by [`HtmlEngineState::sink_checkpoint`] for transactional rollback.
#[derive(Clone, Copy, Debug)]
struct SinkSavedState {
    len: usize,
    open_tag_pending: bool,
}

/// Active regional [`Buffer<'static>`]-backed HTML sink handle inside [`REGION_HTML`].
struct SinkEntry {
    buffer: Buffer<'static>,
    max_bytes: usize,
    first_error: Option<HtmlError>,
    open_tag_pending: bool,
    next_checkpoint_id: u64,
    checkpoints: BTreeMap<u64, SinkSavedState>,
}

impl SinkEntry {
    /// Execute a sink write operation directly through `effect_html::sink::HtmlSink::writing_capped`,
    /// latching any sticky [`HtmlError`] recorded by `HtmlSink`.
    fn run_sink<T>(&mut self, op: impl FnOnce(&mut HtmlSink<'_>) -> T) -> Result<T, MandrillStatus> {
        if let Some(err) = self.first_error {
            return Err(map_html_error(err));
        }
        let mut sink = HtmlSink::writing_capped(&mut self.buffer, Bytes::new(self.max_bytes));
        let output = op(&mut sink);
        if let Some(err) = sink.error() {
            self.first_error = Some(err);
            return Err(map_html_error(err));
        }
        Ok(output)
    }

    /// Execute an atomic sink write operation, rolling back written bytes on any [`HtmlError`].
    fn run_sink_atomic(
        &mut self,
        op: impl FnOnce(&mut HtmlSink<'_>),
    ) -> Result<(), MandrillStatus> {
        if let Some(err) = self.first_error {
            return Err(map_html_error(err));
        }
        let mut sink = HtmlSink::writing_capped(&mut self.buffer, Bytes::new(self.max_bytes));
        let cp = sink.checkpoint();
        op(&mut sink);
        if let Some(err) = sink.error() {
            sink.rollback(cp);
            self.first_error = Some(err);
            return Err(map_html_error(err));
        }
        Ok(())
    }

    /// Validate that this sink is clean (no sticky error, no unfinished open tag) and valid `UTF-8`.
    fn validated_utf8(&self) -> Result<&str, MandrillStatus> {
        if let Some(err) = self.first_error {
            return Err(map_html_error(err));
        }
        if self.open_tag_pending {
            return Err(MandrillStatus::ProtocolError);
        }
        std::str::from_utf8(self.buffer.as_slice()).map_err(|_| MandrillStatus::ProtocolError)
    }
}

/// Active out-of-order HTML5 Declarative Shadow DOM (`DSD`) Suspense streaming session.
struct ActiveSuspense {
    /// Balanced closing suffix retained in [`REGION_HTML`] until all boundaries settle.
    suffix: Buffer<'static>,
    /// Count of pending Suspense boundaries remaining before flushing `suffix`.
    remaining_boundaries: u32,
    /// Slot names already resolved on this request (guards against duplicate slot resolution).
    resolved_slots: BTreeSet<String>,
}

/// Synchronized state owned inside [`HtmlEngineState`].
struct HtmlEngineInner {
    next_sink_id: u64,
    sinks: BTreeMap<u64, SinkEntry>,
    next_shared_id: u64,
    shared_handles: BTreeMap<u64, SharedHtml>,
    active_suspense: BTreeMap<u64, ActiveSuspense>,
}

/// Regional `effect_html` engine funded strictly by [`REGION_HTML`].
///
/// Manages regional [`HtmlSink`] handles, frozen [`SharedHtml`] overrides for `effect_cms`,
/// out-of-order HTML5 `DSD` Suspense sessions, and `Datastar` v1 SSE event formatting.
pub struct HtmlEngineState {
    memory: Memory<'static>,
    inner: Mutex<HtmlEngineInner>,
}

impl HtmlEngineState {
    /// Construct a new [`HtmlEngineState`] funded by [`REGION_HTML`].
    #[must_use]
    pub(crate) const fn new(memory: Memory<'static>) -> Self {
        Self {
            memory,
            inner: Mutex::new(HtmlEngineInner {
                next_sink_id: 1,
                sinks: BTreeMap::new(),
                next_shared_id: 1,
                shared_handles: BTreeMap::new(),
                active_suspense: BTreeMap::new(),
            }),
        }
    }

    /// Acquire a fresh [`Buffer<'static>`]-backed [`HtmlSink`] handle inside [`REGION_HTML`].
    pub(crate) fn sink_acquire(&self, max_bytes: usize) -> Result<u64, MandrillStatus> {
        if max_bytes == 0 {
            return Err(MandrillStatus::InvalidArg);
        }
        let buffer = self
            .memory
            .buffer(REGION_HTML, Bytes::new(max_bytes))
            .map_err(map_memory_error)?;

        let mut guard = self.inner.lock().unwrap_or_else(PoisonError::into_inner);
        let id = guard.next_sink_id;
        guard.next_sink_id = guard
            .next_sink_id
            .checked_add(1)
            .ok_or(MandrillStatus::InternalDefect)?;
        guard.sinks.insert(
            id,
            SinkEntry {
                buffer,
                max_bytes,
                first_error: None,
                open_tag_pending: false,
                next_checkpoint_id: 1,
                checkpoints: BTreeMap::new(),
            },
        );
        drop(guard);
        Ok(id)
    }

    /// Release a regional [`HtmlSink`] handle, returning 100% of its backing bytes to [`REGION_HTML`].
    pub(crate) fn sink_release(&self, sink_id: u64) -> Result<(), MandrillStatus> {
        let removed = {
            let mut guard = self.inner.lock().unwrap_or_else(PoisonError::into_inner);
            guard.sinks.remove(&sink_id)
        };
        if removed.is_some() {
            Ok(())
        } else {
            Err(MandrillStatus::NotFound)
        }
    }

    /// Emit explicitly attested trusted HTML markup via [`TrustedHtml::new`] -> [`HtmlSink::write_trusted`].
    pub(crate) fn sink_write_trusted(
        &self,
        sink_id: u64,
        markup: &str,
    ) -> Result<(), MandrillStatus> {
        let trusted = TrustedHtml::new(markup).map_err(map_html_error)?;
        let mut guard = self.inner.lock().unwrap_or_else(PoisonError::into_inner);
        let entry = guard.sinks.get_mut(&sink_id).ok_or(MandrillStatus::NotFound)?;
        if entry.open_tag_pending {
            return Err(MandrillStatus::ProtocolError);
        }
        let res = entry.run_sink(|sink| sink.write_trusted(trusted));
        drop(guard);
        res
    }

    /// Begin an opening HTML5/SVG/Custom-Element start tag (`<tag`), validating via
    /// `effect_html::security::is_valid_html_tag`.
    pub(crate) fn sink_open_tag(&self, sink_id: u64, tag: &str) -> Result<(), MandrillStatus> {
        let mut guard = self.inner.lock().unwrap_or_else(PoisonError::into_inner);
        let entry = guard.sinks.get_mut(&sink_id).ok_or(MandrillStatus::NotFound)?;
        if entry.open_tag_pending {
            return Err(MandrillStatus::ProtocolError);
        }
        if !is_valid_html_tag(tag) {
            let _ = entry.run_sink(|sink| sink.record_error(HtmlError::InvalidTagName));
            return Err(MandrillStatus::ProtocolError);
        }
        let open_delim = TrustedHtml::new("<").map_err(map_html_error)?;
        let validated_tag = TrustedHtml::new(tag).map_err(map_html_error)?;
        let res = entry.run_sink(|sink| {
            sink.write_trusted(open_delim);
            sink.write_trusted(validated_tag);
        });
        if res.is_ok() {
            entry.open_tag_pending = true;
        }
        drop(guard);
        res
    }

    /// Emit a validated, escaped `name="val"` attribute onto the currently open start tag,
    /// delegating 100% to `effect_html::attrs::emit_attrs` (`DynamicAttr`).
    pub(crate) fn sink_write_attr_escaped(
        &self,
        sink_id: u64,
        name: &str,
        val: &str,
    ) -> Result<(), MandrillStatus> {
        let mut guard = self.inner.lock().unwrap_or_else(PoisonError::into_inner);
        let entry = guard.sinks.get_mut(&sink_id).ok_or(MandrillStatus::NotFound)?;
        if !entry.open_tag_pending {
            return Err(MandrillStatus::ProtocolError);
        }
        let attr = DynamicAttr { name, value: val };
        let res = entry.run_sink(|sink| emit_attrs(&attr, sink));
        drop(guard);
        res
    }

    /// Emit a validated HTML5 boolean attribute onto the currently open start tag,
    /// delegating 100% to `effect_html::attrs::emit_attrs` (`BoolAttr`).
    pub(crate) fn sink_write_bool_attr(
        &self,
        sink_id: u64,
        name: &str,
    ) -> Result<(), MandrillStatus> {
        let mut guard = self.inner.lock().unwrap_or_else(PoisonError::into_inner);
        let entry = guard.sinks.get_mut(&sink_id).ok_or(MandrillStatus::NotFound)?;
        if !entry.open_tag_pending {
            return Err(MandrillStatus::ProtocolError);
        }
        let attr = BoolAttr {
            name,
            enabled: true,
        };
        let res = entry.run_sink(|sink| emit_attrs(&attr, sink));
        drop(guard);
        res
    }

    /// Emit a URL-sanitized `name="url"` attribute onto the currently open start tag,
    /// delegating 100% to `effect_html::attrs::emit_attrs` (`UrlAttr` / `is_safe_url`).
    pub(crate) fn sink_write_safe_url_attr(
        &self,
        sink_id: u64,
        name: &str,
        url: &str,
    ) -> Result<(), MandrillStatus> {
        if !is_valid_html_attr(name) || !is_safe_url(url) {
            return Err(MandrillStatus::ProtocolError);
        }
        let mut guard = self.inner.lock().unwrap_or_else(PoisonError::into_inner);
        let entry = guard.sinks.get_mut(&sink_id).ok_or(MandrillStatus::NotFound)?;
        if !entry.open_tag_pending {
            return Err(MandrillStatus::ProtocolError);
        }
        let attr = UrlAttr { name, url };
        let res = entry.run_sink_atomic(|sink| emit_attrs(&attr, sink));
        drop(guard);
        res
    }

    /// Close a pending start tag (`>`) if one is open so callers can seamlessly transition
    /// from attributes to child content, nested tags, closing tags, or finalization.
    pub(crate) fn sink_close_pending_open_tag(&self, sink_id: u64) -> Result<(), MandrillStatus> {
        let close_delim = TrustedHtml::new(">").map_err(map_html_error)?;
        let mut guard = self.inner.lock().unwrap_or_else(PoisonError::into_inner);
        let entry = guard.sinks.get_mut(&sink_id).ok_or(MandrillStatus::NotFound)?;
        if !entry.open_tag_pending {
            return Ok(());
        }
        let res = entry.run_sink(|sink| sink.write_trusted(close_delim));
        if res.is_ok() {
            entry.open_tag_pending = false;
        }
        drop(guard);
        res
    }

    /// Finish the currently open start tag (`>` or `/>`).
    pub(crate) fn sink_finish_open_tag(
        &self,
        sink_id: u64,
        self_closing: bool,
    ) -> Result<(), MandrillStatus> {
        let close_delim =
            TrustedHtml::new(if self_closing { "/>" } else { ">" }).map_err(map_html_error)?;
        let mut guard = self.inner.lock().unwrap_or_else(PoisonError::into_inner);
        let entry = guard.sinks.get_mut(&sink_id).ok_or(MandrillStatus::NotFound)?;
        if !entry.open_tag_pending {
            return Err(MandrillStatus::ProtocolError);
        }
        let res = entry.run_sink(|sink| sink.write_trusted(close_delim));
        if res.is_ok() {
            entry.open_tag_pending = false;
        }
        drop(guard);
        res
    }

    /// Emit a validated closing tag (`</tag>`), rejecting void or malformed tag names.
    pub(crate) fn sink_close_tag(&self, sink_id: u64, tag: &str) -> Result<(), MandrillStatus> {
        let open_close = TrustedHtml::new("</").map_err(map_html_error)?;
        let end_delim = TrustedHtml::new(">").map_err(map_html_error)?;
        let mut guard = self.inner.lock().unwrap_or_else(PoisonError::into_inner);
        let entry = guard.sinks.get_mut(&sink_id).ok_or(MandrillStatus::NotFound)?;
        if entry.open_tag_pending {
            return Err(MandrillStatus::ProtocolError);
        }
        if !is_valid_html_tag(tag) || is_void_tag(tag) {
            let _ = entry.run_sink(|sink| sink.record_error(HtmlError::InvalidTagName));
            return Err(MandrillStatus::ProtocolError);
        }
        let validated_tag = TrustedHtml::new(tag).map_err(map_html_error)?;
        let res = entry.run_sink(|sink| {
            sink.write_trusted(open_close);
            sink.write_trusted(validated_tag);
            sink.write_trusted(end_delim);
        });
        drop(guard);
        res
    }

    /// Escape untrusted text (`& < > " '`) directly into [`HtmlSink::write_escaped_text`].
    pub(crate) fn sink_write_text_escaped(
        &self,
        sink_id: u64,
        text: &str,
    ) -> Result<(), MandrillStatus> {
        let mut guard = self.inner.lock().unwrap_or_else(PoisonError::into_inner);
        let entry = guard.sinks.get_mut(&sink_id).ok_or(MandrillStatus::NotFound)?;
        if entry.open_tag_pending {
            return Err(MandrillStatus::ProtocolError);
        }
        let res = entry.run_sink(|sink| sink.write_escaped_text(text));
        drop(guard);
        res
    }

    /// Escape JSON bytes for `<script type="application/json">` directly via
    /// [`HtmlSink::write_escaped_script_json_bytes`].
    pub(crate) fn sink_write_raw_script_json(
        &self,
        sink_id: u64,
        json_bytes: &[u8],
    ) -> Result<(), MandrillStatus> {
        let mut guard = self.inner.lock().unwrap_or_else(PoisonError::into_inner);
        let entry = guard.sinks.get_mut(&sink_id).ok_or(MandrillStatus::NotFound)?;
        if entry.open_tag_pending {
            return Err(MandrillStatus::ProtocolError);
        }
        let res = entry.run_sink(|sink| sink.write_escaped_script_json_bytes(json_bytes));
        drop(guard);
        res
    }

    /// Measure and render standalone Declarative Shadow DOM Suspense slots directly via
    /// `effect_html` (`HtmlWriter`, `div`, `shadow_root`, `slot`) into an exact-fit regional
    /// `Buffer<'static>` inside [`REGION_HTML`].
    ///
    /// Returns `Ok(Err(needed_bytes))` without allocating from [`REGION_HTML`] when `needed_bytes > out_cap`,
    /// enabling non-destructive two-phase sizing.
    pub(crate) fn render_standalone_suspense(
        &self,
        entries: &[(String, String)],
        out_cap: usize,
    ) -> Result<Result<Buffer<'static>, usize>, MandrillStatus> {
        let mut measure = HtmlSink::measuring(Bytes::new(usize::MAX));
        render_standalone_suspense_into(&mut measure, entries);
        let metrics = measure.finish().map_err(map_html_error)?;
        let needed = metrics.bytes.get();
        if needed > out_cap {
            return Ok(Err(needed));
        }
        let mut buf = self
            .memory
            .buffer(REGION_HTML, metrics.bytes)
            .map_err(map_memory_error)?;
        let mut sink = HtmlSink::writing_capped(&mut buf, metrics.bytes);
        render_standalone_suspense_into(&mut sink, entries);
        let _ = sink.finish().map_err(map_html_error)?;
        Ok(Ok(buf))
    }

    /// Execute a callback with direct `&mut HtmlSink<'_>` access (used for localized text writes).
    pub(crate) fn with_sink_mut<T>(
        &self,
        sink_id: u64,
        f: impl FnOnce(&mut HtmlSink<'_>) -> Result<T, MandrillStatus>,
    ) -> Result<T, MandrillStatus> {
        let mut guard = self.inner.lock().unwrap_or_else(PoisonError::into_inner);
        let entry = guard.sinks.get_mut(&sink_id).ok_or(MandrillStatus::NotFound)?;
        if entry.open_tag_pending {
            return Err(MandrillStatus::ProtocolError);
        }
        if let Some(err) = entry.first_error {
            return Err(map_html_error(err));
        }
        let mut sink = HtmlSink::writing_capped(&mut entry.buffer, Bytes::new(entry.max_bytes));
        let result = f(&mut sink);
        if let Some(err) = sink.error() {
            entry.first_error = Some(err);
            return Err(map_html_error(err));
        }
        drop(guard);
        result
    }

    /// Capture a transactional rollback checkpoint on `sink_id`.
    pub(crate) fn sink_checkpoint(&self, sink_id: u64) -> Result<u64, MandrillStatus> {
        let mut guard = self.inner.lock().unwrap_or_else(PoisonError::into_inner);
        let entry = guard.sinks.get_mut(&sink_id).ok_or(MandrillStatus::NotFound)?;
        if let Some(err) = entry.first_error {
            return Err(map_html_error(err));
        }
        let cp = entry.next_checkpoint_id;
        entry.next_checkpoint_id = entry
            .next_checkpoint_id
            .checked_add(1)
            .ok_or(MandrillStatus::InternalDefect)?;
        let saved = SinkSavedState {
            len: entry.buffer.len(),
            open_tag_pending: entry.open_tag_pending,
        };
        entry.checkpoints.insert(cp, saved);
        drop(guard);
        Ok(cp)
    }

    /// Restore `sink_id` to an earlier checkpoint `cp`, discarding all bytes written since `cp`.
    pub(crate) fn sink_rollback(&self, sink_id: u64, cp: u64) -> Result<(), MandrillStatus> {
        let mut guard = self.inner.lock().unwrap_or_else(PoisonError::into_inner);
        let entry = guard.sinks.get_mut(&sink_id).ok_or(MandrillStatus::NotFound)?;
        let saved = *entry.checkpoints.get(&cp).ok_or(MandrillStatus::InvalidArg)?;
        if saved.len > entry.buffer.len() {
            return Err(MandrillStatus::InvalidArg);
        }
        entry.buffer.truncate(saved.len);
        entry.open_tag_pending = saved.open_tag_pending;
        entry.first_error = None;
        entry.checkpoints.retain(|&id, _| id <= cp);
        drop(guard);
        Ok(())
    }

    /// Borrow the rendered bytes of `sink_id` inside [`REGION_HTML`] after validating `!has_error()`.
    pub(crate) fn sink_bytes(&self, sink_id: u64) -> Result<BorrowedSlice<u8>, MandrillStatus> {
        let guard = self.inner.lock().unwrap_or_else(PoisonError::into_inner);
        let result = match guard.sinks.get(&sink_id) {
            None => Err(MandrillStatus::NotFound),
            Some(entry) if entry.first_error.is_some() => Err(entry
                .first_error
                .map_or(MandrillStatus::ProtocolError, map_html_error)),
            Some(entry) if entry.open_tag_pending => Err(MandrillStatus::ProtocolError),
            Some(entry) => Ok(BorrowedSlice::from_slice(entry.buffer.as_slice())),
        };
        drop(guard);
        result
    }

    /// Freeze `sink_id` into an owned `effect_html::SharedHtml` handle usable by `effect_cms`
    /// (`ResourcePageRendererOptions` layout/page/widget overrides).
    pub(crate) fn sink_freeze_shared(&self, sink_id: u64) -> Result<u64, MandrillStatus> {
        let mut guard = self.inner.lock().unwrap_or_else(PoisonError::into_inner);
        let entry = guard.sinks.get(&sink_id).ok_or(MandrillStatus::NotFound)?;
        let html_str = entry.validated_utf8()?;
        let trusted = TrustedHtml::new(html_str).map_err(map_html_error)?;
        let shared = SharedHtml::trusted(trusted);
        let shared_id = guard.next_shared_id;
        guard.next_shared_id = guard
            .next_shared_id
            .checked_add(1)
            .ok_or(MandrillStatus::InternalDefect)?;
        guard.shared_handles.insert(shared_id, shared);
        drop(guard);
        Ok(shared_id)
    }

    /// Retrieve a cloned [`SharedHtml`] handle by ID.
    #[must_use]
    pub(crate) fn shared_html_get(&self, id: u64) -> Option<SharedHtml> {
        let guard = self.inner.lock().unwrap_or_else(PoisonError::into_inner);
        guard.shared_handles.get(&id).cloned()
    }

    /// Release a frozen [`SharedHtml`] handle by ID.
    pub(crate) fn shared_html_release(&self, id: u64) -> Result<(), MandrillStatus> {
        let removed = {
            let mut guard = self.inner.lock().unwrap_or_else(PoisonError::into_inner);
            guard.shared_handles.remove(&id)
        };
        if removed.is_some() {
            Ok(())
        } else {
            Err(MandrillStatus::NotFound)
        }
    }

    /// Begin an out-of-order HTML5 Declarative Shadow DOM (`DSD`) Suspense streaming response.
    ///
    /// Validates balanced `prefix + suffix` HTML tags, immediately flushes `prefix` over
    /// [`HttpServerState`], and retains `suffix` in [`REGION_HTML`] until all `boundary_count`
    /// slots settle via [`Self::suspense_resolve_slot`].
    pub(crate) fn suspense_begin(
        &self,
        http: &HttpServerState,
        req_id: u64,
        prefix_sink_id: u64,
        suffix_sink_id: u64,
        boundary_count: u32,
    ) -> Result<(), MandrillStatus> {
        if prefix_sink_id == suffix_sink_id {
            return Err(MandrillStatus::InvalidArg);
        }

        let (prefix_str, suffix_str) = {
            let guard = self.inner.lock().unwrap_or_else(PoisonError::into_inner);
            let pair = if guard.active_suspense.contains_key(&req_id) {
                Err(MandrillStatus::Conflict)
            } else {
                guard
                    .sinks
                    .get(&prefix_sink_id)
                    .ok_or(MandrillStatus::NotFound)
                    .and_then(SinkEntry::validated_utf8)
                    .and_then(|prefix| {
                        guard
                            .sinks
                            .get(&suffix_sink_id)
                            .ok_or(MandrillStatus::NotFound)
                            .and_then(SinkEntry::validated_utf8)
                            .map(|suffix| (prefix.to_owned(), suffix.to_owned()))
                    })
            };
            drop(guard);
            pair?
        };
        validate_balanced_prefix_suffix(&prefix_str, &suffix_str)?;
        let (prefix_bytes, suffix_bytes) = (prefix_str.into_bytes(), suffix_str.into_bytes());

        let mut suffix_buf = self
            .memory
            .buffer(REGION_HTML, Bytes::new(suffix_bytes.len()))
            .map_err(map_memory_error)?;
        if !suffix_bytes.is_empty() {
            suffix_buf
                .extend_from_slice(&suffix_bytes)
                .map_err(map_memory_error)?;
        }

        if !http.is_streaming(req_id) {
            http.stream_begin_parts(
                req_id,
                StatusCode::OK.as_u16(),
                RESPONSE_FLAG_STREAM,
                "text/html; charset=utf-8",
                &[("cache-control", "no-cache")],
            )?;
        }

        http.stream_push_chunk(req_id, &prefix_bytes)?;

        if boundary_count == 0 {
            if !suffix_buf.is_empty() {
                http.stream_push_chunk(req_id, suffix_buf.as_slice())?;
            }
            http.stream_finish(req_id)?;
            drop(suffix_buf);
            return Ok(());
        }

        let mut guard = self.inner.lock().unwrap_or_else(PoisonError::into_inner);
        if guard.active_suspense.contains_key(&req_id) {
            return Err(MandrillStatus::Conflict);
        }
        guard.active_suspense.insert(
            req_id,
            ActiveSuspense {
                suffix: suffix_buf,
                remaining_boundaries: boundary_count,
                resolved_slots: BTreeSet::new(),
            },
        );
        drop(guard);
        Ok(())
    }

    /// Resolve one out-of-order HTML5 `DSD` Suspense slot, streaming a typed `<div slot="...">`
    /// patch chunk rendered via `effect_html::sink::HtmlSink`.
    ///
    /// Automatically flushes the retained closing suffix and finishes the HTTP stream once all
    /// boundaries settle, returning `Ok(true)` when finished and `Ok(false)` while more remain.
    pub(crate) fn suspense_resolve_slot(
        &self,
        http: &HttpServerState,
        req_id: u64,
        slot_name: &str,
        chunk_sink_id: u64,
    ) -> Result<bool, MandrillStatus> {
        if slot_name.is_empty() || slot_name.bytes().any(|b| matches!(b, 0 | b'\r' | b'\n')) {
            return Err(MandrillStatus::InvalidArg);
        }

        let chunk_html = {
            let guard = self.inner.lock().unwrap_or_else(PoisonError::into_inner);
            let session = guard
                .active_suspense
                .get(&req_id)
                .ok_or(MandrillStatus::NotFound)?;
            if session.resolved_slots.contains(slot_name) {
                return Err(MandrillStatus::Conflict);
            }
            guard
                .sinks
                .get(&chunk_sink_id)
                .ok_or(MandrillStatus::NotFound)?
                .validated_utf8()?
                .to_owned()
        };

        let trusted = TrustedHtml::new(&chunk_html).map_err(map_html_error)?;
        let patch_node = div()
            .attr(DynamicAttr {
                name: "slot",
                value: slot_name,
            })
            .children(TrustedHtmlNode(trusted));

        let mut measure = HtmlSink::measuring(Bytes::new(usize::MAX));
        patch_node.render_into(&mut measure);
        let metrics = measure.finish().map_err(map_html_error)?;

        let mut patch_buf = self
            .memory
            .buffer(REGION_HTML, metrics.bytes)
            .map_err(map_memory_error)?;
        let mut sink = HtmlSink::writing_capped(&mut patch_buf, metrics.bytes);
        patch_node.render_into(&mut sink);
        let _ = sink.finish().map_err(map_html_error)?;

        http.stream_push_chunk(req_id, patch_buf.as_slice())?;
        drop(patch_buf);

        let completed_suffix = {
            let mut guard = self.inner.lock().unwrap_or_else(PoisonError::into_inner);
            let session = guard
                .active_suspense
                .get_mut(&req_id)
                .ok_or(MandrillStatus::NotFound)?;
            if !session.resolved_slots.insert(slot_name.to_owned()) {
                return Err(MandrillStatus::Conflict);
            }
            session.remaining_boundaries = session.remaining_boundaries.saturating_sub(1);
            if session.remaining_boundaries == 0 {
                guard.active_suspense.remove(&req_id).map(|done| done.suffix)
            } else {
                None
            }
        };

        if let Some(suffix_buf) = completed_suffix {
            if !suffix_buf.is_empty() {
                http.stream_push_chunk(req_id, suffix_buf.as_slice())?;
            }
            http.stream_finish(req_id)?;
            drop(suffix_buf);
            return Ok(true);
        }

        Ok(false)
    }

    /// Abort an in-flight Suspense session (e.g., on client disconnect), releasing its suffix buffer.
    pub(crate) fn suspense_abort(&self, req_id: u64) {
        let removed = {
            let mut guard = self.inner.lock().unwrap_or_else(PoisonError::into_inner);
            guard.active_suspense.remove(&req_id)
        };
        drop(removed);
    }

    /// Measure and render a `Datastar` v1 `datastar-patch-elements` SSE frame into an exact-fit
    /// regional `Buffer<'static>` inside [`REGION_HTML`].
    ///
    /// Returns `Ok(Err(needed_bytes))` without consuming `html_sink_id` or allocating from
    /// [`REGION_HTML`] when `needed_bytes > out_cap`.
    pub(crate) fn datastar_render_patch_elements(
        &self,
        mode: MandrillDatastarMode,
        selector: Option<&str>,
        merge_flags: u32,
        html_sink_id: u64,
        out_cap: usize,
    ) -> Result<Result<Buffer<'static>, usize>, MandrillStatus> {
        if (merge_flags & !DATASTAR_KNOWN_FLAGS) != 0 {
            return Err(MandrillStatus::InvalidArg);
        }
        let patch_mode = map_datastar_mode(mode);
        let use_view_transition = (merge_flags & DATASTAR_FLAG_USE_VIEW_TRANSITION) != 0;

        if patch_mode == DatastarPatchMode::Remove {
            let Some(sel) = selector.filter(|s| !s.is_empty()) else {
                return Err(MandrillStatus::InvalidArg);
            };
            let mut measure = HtmlSink::measuring(Bytes::new(usize::MAX));
            emit_datastar_remove_elements(&mut measure, sel, None);
            let metrics = measure.finish().map_err(map_html_error)?;
            let needed = metrics.bytes.get();
            if needed > out_cap {
                return Ok(Err(needed));
            }
            let mut buf = self
                .memory
                .buffer(REGION_HTML, metrics.bytes)
                .map_err(map_memory_error)?;
            let mut sink = HtmlSink::writing_capped(&mut buf, metrics.bytes);
            emit_datastar_remove_elements(&mut sink, sel, None);
            let _ = sink.finish().map_err(map_html_error)?;
            return Ok(Ok(buf));
        }

        let html_str = {
            let guard = self.inner.lock().unwrap_or_else(PoisonError::into_inner);
            let res = guard
                .sinks
                .get(&html_sink_id)
                .ok_or(MandrillStatus::NotFound)
                .and_then(|entry| entry.validated_utf8().map(ToOwned::to_owned));
            drop(guard);
            res?
        };
        let trusted = TrustedHtml::new(&html_str).map_err(map_html_error)?;
        let node = TrustedHtmlNode(trusted);

        let mut measure = HtmlSink::measuring(Bytes::new(usize::MAX));
        emit_datastar_patch_elements(
            &mut measure,
            selector,
            patch_mode,
            use_view_transition,
            None,
            &node,
        );
        let metrics = measure.finish().map_err(map_html_error)?;
        let needed = metrics.bytes.get();
        if needed > out_cap {
            return Ok(Err(needed));
        }
        let mut buf = self
            .memory
            .buffer(REGION_HTML, metrics.bytes)
            .map_err(map_memory_error)?;
        let mut sink = HtmlSink::writing_capped(&mut buf, metrics.bytes);
        emit_datastar_patch_elements(
            &mut sink,
            selector,
            patch_mode,
            use_view_transition,
            None,
            &node,
        );
        let _ = sink.finish().map_err(map_html_error)?;
        Ok(Ok(buf))
    }

    /// Measure and render a `Datastar` v1 `datastar-patch-signals` SSE frame into an exact-fit
    /// regional `Buffer<'static>` inside [`REGION_HTML`].
    ///
    /// Returns `Ok(Err(needed_bytes))` without allocating from [`REGION_HTML`] when `needed_bytes > out_cap`.
    pub(crate) fn datastar_render_patch_signals(
        &self,
        json_bytes: &[u8],
        only_if_missing: bool,
        out_cap: usize,
    ) -> Result<Result<Buffer<'static>, usize>, MandrillStatus> {
        if json_bytes.is_empty() {
            return Err(MandrillStatus::InvalidArg);
        }
        let json_str = std::str::from_utf8(json_bytes).map_err(|_| MandrillStatus::ProtocolError)?;
        let _parsed: Value =
            serde_json::from_slice(json_bytes).map_err(|_| MandrillStatus::ProtocolError)?;

        let mut measure = HtmlSink::measuring(Bytes::new(usize::MAX));
        emit_datastar_patch_raw_signals(&mut measure, json_str, only_if_missing, None);
        let metrics = measure.finish().map_err(map_html_error)?;
        let needed = metrics.bytes.get();
        if needed > out_cap {
            return Ok(Err(needed));
        }
        let mut buf = self
            .memory
            .buffer(REGION_HTML, metrics.bytes)
            .map_err(map_memory_error)?;
        let mut sink = HtmlSink::writing_capped(&mut buf, metrics.bytes);
        emit_datastar_patch_raw_signals(&mut sink, json_str, only_if_missing, None);
        let _ = sink.finish().map_err(map_html_error)?;
        Ok(Ok(buf))
    }

    /// Release all live regional sinks, frozen [`SharedHtml`] handles, and Suspense sessions
    /// so teardown audits zero leaked bytes in [`REGION_HTML`].
    pub(crate) fn clear_all(&self) {
        let mut guard = self.inner.lock().unwrap_or_else(PoisonError::into_inner);
        guard.sinks.clear();
        guard.shared_handles.clear();
        guard.active_suspense.clear();
    }
}

/// Typed `effect_html` node emitting `<slot name="...">` placeholders inside a DSD shadow root.
struct StandaloneSuspenseSlots<'a>(&'a [(String, String)]);

impl HtmlNode for StandaloneSuspenseSlots<'_> {
    fn render_into(&self, sink: &mut HtmlSink<'_>) {
        for (slot_name, _) in self.0 {
            slot()
                .attr(DynamicAttr {
                    name: "name",
                    value: slot_name.as_str(),
                })
                .render_into(sink);
        }
    }
}

/// Render standalone DSD Suspense slots into `sink` strictly through `effect_html`'s typed DSL.
fn render_standalone_suspense_into(sink: &mut HtmlSink<'_>, entries: &[(String, String)]) {
    let mut writer = HtmlWriter::new(sink);
    writer.open(div(), |w| {
        let sr = shadow_root(ShadowRootMode::Open, StandaloneSuspenseSlots(entries));
        w.emit(&sr);
        for (slot_name, body_text) in entries {
            let patch = div()
                .attr(DynamicAttr {
                    name: "slot",
                    value: slot_name.as_str(),
                })
                .text(body_text.as_str());
            w.emit(&patch);
        }
    });
}

/// Validate that `prefix` + `suffix` form a structurally balanced HTML5 split with no unclosed
/// or mismatched container elements and no interior NUL bytes.
fn validate_balanced_prefix_suffix(prefix: &str, suffix: &str) -> Result<(), MandrillStatus> {
    if prefix.is_empty() || prefix.as_bytes().contains(&0) || suffix.as_bytes().contains(&0) {
        return Err(MandrillStatus::ProtocolError);
    }
    let mut stack: Vec<String> = Vec::new();
    let mut raw_text_tag: Option<String> = None;
    scan_html_tags(prefix, &mut stack, &mut raw_text_tag)?;
    scan_html_tags(suffix, &mut stack, &mut raw_text_tag)?;
    if !stack.is_empty() || raw_text_tag.is_some() {
        return Err(MandrillStatus::ProtocolError);
    }
    Ok(())
}

/// Find the end index (just after `>`) of an HTML tag starting at `start` (`<`), respecting quotes.
fn find_tag_end(bytes: &[u8], start: usize) -> Option<(usize, bool)> {
    let mut i = start.checked_add(1)?;
    let mut quote: Option<u8> = None;
    while let Some(&b) = bytes.get(i) {
        match quote {
            Some(q) => {
                if b == q {
                    quote = None;
                }
            }
            None => {
                if b == b'"' || b == b'\'' {
                    quote = Some(b);
                } else if b == b'>' {
                    let self_closing = i > start + 1 && bytes.get(i - 1) == Some(&b'/');
                    return Some((i + 1, self_closing));
                }
            }
        }
        i += 1;
    }
    None
}

/// Find the byte offset after the closing `</tag>` for an active raw-text element.
fn advance_past_raw_text_close(bytes: &[u8], start: usize, tag: &str) -> Option<usize> {
    let tag_bytes = tag.as_bytes();
    let mut i = start;
    while let Some(&b) = bytes.get(i) {
        if b == b'<'
            && bytes.get(i + 1) == Some(&b'/')
            && let Some(cand) = bytes.get(i + 2..i + 2 + tag_bytes.len())
            && cand.eq_ignore_ascii_case(tag_bytes)
        {
            let after_name = i + 2 + tag_bytes.len();
            let boundary_ok = bytes
                .get(after_name)
                .is_some_and(|c| matches!(c, b'>' | b' ' | b'\t' | b'\r' | b'\n'));
            if boundary_ok && let Some((end, _)) = find_tag_end(bytes, i) {
                return Some(end);
            }
        }
        i += 1;
    }
    None
}

/// Scan HTML5 markup updating the open-element `stack` and active `raw_text_tag`.
fn scan_html_tags(
    html: &str,
    stack: &mut Vec<String>,
    raw_text_tag: &mut Option<String>,
) -> Result<(), MandrillStatus> {
    let bytes = html.as_bytes();
    let mut i = 0_usize;

    while i < bytes.len() {
        if let Some(active_raw) = raw_text_tag.as_deref() {
            let Some(next_i) = advance_past_raw_text_close(bytes, i, active_raw) else {
                return Ok(());
            };
            let popped = stack.pop().ok_or(MandrillStatus::ProtocolError)?;
            if !popped.eq_ignore_ascii_case(active_raw) {
                return Err(MandrillStatus::ProtocolError);
            }
            *raw_text_tag = None;
            i = next_i;
            continue;
        }

        let Some(&b) = bytes.get(i) else {
            break;
        };
        if b != b'<' {
            i += 1;
            continue;
        }

        if bytes.get(i..i + 4) == Some(b"<!--") {
            let rest = html.get(i + 4..).ok_or(MandrillStatus::ProtocolError)?;
            let rel_end = rest.find("-->").ok_or(MandrillStatus::ProtocolError)?;
            i = i + 4 + rel_end + 3;
            continue;
        }

        if bytes.get(i + 1) == Some(&b'!') {
            let (end, _) = find_tag_end(bytes, i).ok_or(MandrillStatus::ProtocolError)?;
            i = end;
            continue;
        }

        let is_close = bytes.get(i + 1) == Some(&b'/');
        let name_start = if is_close { i + 2 } else { i + 1 };
        let (tag_end, self_closing) =
            find_tag_end(bytes, i).ok_or(MandrillStatus::ProtocolError)?;
        let mut name_end = name_start;
        while let Some(&ch) = bytes.get(name_end) {
            if ch.is_ascii_alphanumeric() || ch == b'-' {
                name_end += 1;
            } else {
                break;
            }
        }
        let tag_name = html
            .get(name_start..name_end)
            .ok_or(MandrillStatus::ProtocolError)?;
        if !is_valid_html_tag(tag_name) {
            return Err(MandrillStatus::ProtocolError);
        }

        if is_close {
            let popped = stack.pop().ok_or(MandrillStatus::ProtocolError)?;
            if !popped.eq_ignore_ascii_case(tag_name) {
                return Err(MandrillStatus::ProtocolError);
            }
        } else if !self_closing && !is_void_tag(tag_name) {
            let lower = tag_name.to_ascii_lowercase();
            if is_raw_text_tag(&lower) {
                *raw_text_tag = Some(lower.clone());
            }
            stack.push(lower);
        }

        i = tag_end;
    }

    Ok(())
}
