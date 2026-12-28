//! Thin C-ABI export of `crates/effect_html`:
//! - Real `effect_html::runtime::HtmlRuntime` in `REGION_HTML` (`HtmlRuntimeConfig`, `HtmlRuntimeDemand`,
//!   pooled regional `Buffer<'static>` chunk slots, `SuspenseLane` pool)
//! - Bounded regional `HtmlSink` backed by `REGION_HTML` with atomic `checkpoint`/`rollback`,
//!   entity escaping, checked comments, checked raw-text, script-safe LD-JSON, `LocalizedCatalog`,
//!   `ShadowRootNode`, `@ui-sdk/web` metadata/CSP meta, URL sanitization (`xlink:href` parity),
//!   and `AttrEntry` merging
//! - Regional handle tables (`RegionalHandleTable`) carved strictly from `REGION_HTML` (0 bytes until
//!   first insert, 100% drained & released in `shutdown()` before `PreparedMemory::seal()`)
//! - Concurrent out-of-order HTML5 DSD Suspense V1/V2 & HTTP-streamed Suspense (`Cache-Control: no-cache`)
//! - Single-tree `stream_outlet()` `ProgressivePage` split rendering
//! - Full Datastar v1 SSE (`patch_elements` V1/V2, `patch_signals` V1/V2, `remove_elements`).

mod streaming;

pub use streaming::{SuspenseSlotSubmit, SuspenseSlotSubmitV2, parse_slot_fault_kind};

use crate::abi::MandrillStatus;
use crate::effect_ops::parse_json_value;
use crate::event_ring::StackFmt;
use crate::ffi::{BridgeResult, RegionalHandleTable, map_memory_status};
use crate::html_abi::{
    MANDRILL_HTML_DEFAULT_CHUNK_BYTES, MandrillHtmlRuntimeConfig, MandrillHtmlRuntimeStats,
    MandrillHtmlSuspenseConfig,
};
use crate::memory::REGION_HTML;
use crate::runtime::{MandrillRuntimeEnv, MandrillRuntimeInner};
use crate::web::HtmlTextWriter;
use effect::memory::{Buffer, Bytes as MemBytes, MetadataLock, RegionAllocator};
use effect::memory_write;
use effect_html::attrs::{
    BoolAttr, DynamicAttr, HtmlAttr, NoAttrs, UrlAttr, emit_attrs, is_url_attr_name,
};
use effect_html::compose::HtmlWriter;
use effect_html::datastar::{
    DatastarPatchMode, datastar_patch_elements_lease, datastar_remove_elements_lease,
    emit_datastar_patch_elements, emit_datastar_patch_elements_with_missing,
    emit_datastar_patch_raw_signals, emit_datastar_remove_elements,
};
use effect_html::elements::{HtmlNode, VoidElement};
use effect_html::error::HtmlError;
use effect_html::html;
use effect_html::localize::LocalizedCatalog;
use effect_html::security::{
    eq_ascii_ci, is_safe_url, is_safe_url_bytes, is_valid_html_attr, is_valid_html_tag,
    is_valid_sse_single_line, is_void_tag,
};
use effect_html::sink::{HtmlSink, TrustedHtml};
use effect_html::tags;
use effect_html::ui_sdk::UiSdkCspMeta;
use std::cell::Cell;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use streaming::{
    HttpSuspenseSession, LiveHtmlRuntime, ProgressiveSession, SuspenseConfig, SuspenseSession,
    parse_bool_u32, prepare_live_html_runtime,
};

/// Canonical names of all 34 components exported by `effect_html::ui_sdk`.
const UI_SDK_COMPONENT_NAMES: [&str; 34] = [
    "UiSdkCspMeta",
    "UiButton",
    "UiLinkButton",
    "UiField",
    "UiInput",
    "UiInputGroup",
    "UiInputClear",
    "UiTextarea",
    "UiPasswordInput",
    "UiOtpInput",
    "UiCheckbox",
    "UiCheckboxField",
    "UiSelect",
    "UiSelectItem",
    "UiNumberInput",
    "UiDatePicker",
    "UiTimeInput",
    "UiTokenInput",
    "UiTabs",
    "UiTabsList",
    "UiTabsTab",
    "UiTabsPanel",
    "UiDialog",
    "UiAlertDialog",
    "UiDrawer",
    "UiCollapsible",
    "UiCarousel",
    "UiCarouselItem",
    "UiPagination",
    "UiStepper",
    "UiToolbar",
    "UiSeparator",
    "UiNavigationMenu",
    "UiNavigationMenuLink",
];

type VoidTagBuilder = (&'static str, fn() -> VoidElement<NoAttrs>);

const VOID_TAG_BUILDERS: [VoidTagBuilder; 13] = [
    ("area", tags::area),
    ("base", tags::base),
    ("br", tags::br),
    ("col", tags::col),
    ("embed", tags::embed),
    ("hr", tags::hr),
    ("img", tags::img),
    ("input", tags::input),
    ("link", tags::link),
    ("meta", tags::meta),
    ("source", tags::source),
    ("track", tags::track),
    ("wbr", tags::wbr),
];

const RAW_OR_LEGACY_OPEN_TAGS: [&str; 4] = ["script", "style", "textarea", "param"];
const RAW_CLOSE_TAGS: [&str; 4] = ["script", "style", "title", "textarea"];

fn void_tag_builder(tag: &str) -> Option<VoidElement<NoAttrs>> {
    VOID_TAG_BUILDERS
        .iter()
        .find(|(name, _)| eq_ascii_ci(tag, name))
        .map(|(_, ctor)| ctor())
}

fn raw_or_legacy_open_tag(tag: &str) -> Option<&'static str> {
    RAW_OR_LEGACY_OPEN_TAGS
        .iter()
        .copied()
        .find(|name| eq_ascii_ci(tag, name))
}

fn raw_close_tag(tag: &str) -> Option<&'static str> {
    RAW_CLOSE_TAGS
        .iter()
        .copied()
        .find(|name| eq_ascii_ci(tag, name))
}

fn append_capped(
    buffer: &mut Buffer<'static>,
    max_bytes: MemBytes,
    bytes: &[u8],
) -> BridgeResult<()> {
    let next = buffer
        .len()
        .checked_add(bytes.len())
        .ok_or((MandrillStatus::MemoryUnderbudget, "HTML sink byte budget exceeded"))?;
    if next > max_bytes.get() {
        return Err((MandrillStatus::MemoryUnderbudget, "HTML sink byte budget exceeded"));
    }
    buffer
        .extend_from_slice(bytes)
        .map_err(|e| (map_memory_status(e), "HTML regional memory refused"))
}

fn write_incremental_open_tag(
    buffer: &mut Buffer<'static>,
    max_bytes: MemBytes,
    tag: &'static str,
    attrs: &PendingAttrList<'_>,
) -> BridgeResult<()> {
    let mut prefix = StackFmt::<16>::new();
    memory_write! {
        into: prefix,
        format: format_args!("<{tag}"),
    }
    .map_err(|_| (MandrillStatus::InternalDefect, "HTML open tag prefix overflow"))?;
    append_capped(buffer, max_bytes, prefix.as_str().as_bytes())?;
    let mut sink = HtmlSink::writing_capped(buffer, max_bytes);
    emit_attrs(attrs, &mut sink);
    let _ = sink.finish().map_err(map_html_err)?;
    append_capped(buffer, max_bytes, b">")
}

#[derive(Clone)]
enum PendingAttr {
    Standard(String, String),
    Bool(String),
    Url(String, String),
}

struct PendingOpenTag {
    tag: String,
    attrs: Vec<PendingAttr>,
}

struct LiveHtmlSink {
    buffer: Buffer<'static>,
    max_bytes: MemBytes,
    pending: Option<PendingOpenTag>,
    seen_outlets: usize,
    outlet_offset: Option<usize>,
}

/// Parameters for `HtmlState::sink_write_localized`.
pub struct LocalizedSinkWrite<'a> {
    pub sink_id: u64,
    pub gen_id: u64,
    pub locale: &'a str,
    pub key: &'a str,
    pub args: &'a [(&'a str, &'a str)],
}

/// Parameters for `HtmlState::datastar_patch_elements_v2`.
pub struct DatastarPatchV2Request<'a> {
    pub sink_id: u64,
    pub mode_raw: u32,
    pub use_view_transition: u32,
    pub only_if_missing: u32,
    pub selector: &'a str,
    pub event_id: &'a str,
    pub if_missing_policy: &'a str,
    pub out_cap: usize,
}

#[derive(Clone, Copy)]
struct DatastarRenderMeta {
    mode: DatastarPatchMode,
    use_vt: bool,
    has_missing: bool,
    html_len: usize,
}

struct LocalizedLookup<'a> {
    gen_id: u64,
    locale: &'a str,
    key: &'a str,
    args: &'a [(&'a str, &'a str)],
}

struct RuntimeLocalizedCatalog<'a> {
    web: &'a crate::web::WebState,
    error: &'a Cell<Option<(MandrillStatus, &'static str)>>,
}

impl LocalizedCatalog<LocalizedLookup<'_>> for RuntimeLocalizedCatalog<'_> {
    fn write_localized_escaped(&self, message: &LocalizedLookup<'_>, sink: &mut HtmlSink<'_>) {
        let cp = sink.checkpoint();
        match self.web.i18n_translate_args(
            message.gen_id,
            message.locale,
            message.key,
            message.args,
        ) {
            Ok((_, text)) => {
                sink.write_escaped_text(&text);
                if sink.has_error() {
                    sink.rollback(cp);
                }
            }
            Err(err) => {
                sink.rollback(cp);
                self.error.set(Some(err));
                sink.record_error(HtmlError::Localization);
            }
        }
    }
}

struct PendingAttrList<'a>(&'a [PendingAttr]);

impl HtmlAttr for PendingAttrList<'_> {
    fn emit_non_merged(&self, sink: &mut HtmlSink<'_>) {
        for attr in self.0 {
            match attr {
                PendingAttr::Standard(k, v) => {
                    DynamicAttr { name: k, value: v }.emit_non_merged(sink);
                }
                PendingAttr::Bool(k) => BoolAttr { name: k, enabled: true }.emit_non_merged(sink),
                PendingAttr::Url(k, v) => UrlAttr { name: k, url: v }.emit_non_merged(sink),
            }
        }
    }

    fn has_class(&self) -> bool {
        self.0.iter().any(|a| match a {
            PendingAttr::Standard(k, v) => DynamicAttr { name: k, value: v }.has_class(),
            PendingAttr::Bool(_) | PendingAttr::Url(_, _) => false,
        })
    }

    fn emit_class_parts(&self, sink: &mut HtmlSink<'_>, first: &mut bool) {
        for attr in self.0 {
            if let PendingAttr::Standard(k, v) = attr {
                DynamicAttr { name: k, value: v }.emit_class_parts(sink, first);
            }
        }
    }

    fn has_style(&self) -> bool {
        self.0.iter().any(|a| match a {
            PendingAttr::Standard(k, v) => DynamicAttr { name: k, value: v }.has_style(),
            PendingAttr::Bool(_) | PendingAttr::Url(_, _) => false,
        })
    }

    fn emit_style_parts(&self, sink: &mut HtmlSink<'_>, first: &mut bool) {
        for attr in self.0 {
            if let PendingAttr::Standard(k, v) = attr {
                DynamicAttr { name: k, value: v }.emit_style_parts(sink, first);
            }
        }
    }

    fn has_datastar_events(&self) -> bool {
        self.0.iter().any(|a| match a {
            PendingAttr::Standard(k, v) => DynamicAttr { name: k, value: v }.has_datastar_events(),
            PendingAttr::Bool(_) | PendingAttr::Url(_, _) => false,
        })
    }

    fn visit_event_names(&self, visitor: &mut dyn FnMut(&str)) {
        for attr in self.0 {
            if let PendingAttr::Standard(k, v) = attr {
                DynamicAttr { name: k, value: v }.visit_event_names(visitor);
            }
        }
    }

    fn emit_event_parts(&self, event: &str, sink: &mut HtmlSink<'_>, first: &mut bool) {
        for attr in self.0 {
            if let PendingAttr::Standard(k, v) = attr {
                DynamicAttr { name: k, value: v }.emit_event_parts(event, sink, first);
            }
        }
    }
}

impl LiveHtmlSink {
    fn as_bytes(&self) -> &[u8] {
        self.buffer.as_slice()
    }

    fn flush_pending(&mut self) -> BridgeResult<()> {
        let Some(open) = self.pending.take() else {
            return Ok(());
        };
        let cp = self.buffer.len();
        let attrs = PendingAttrList(&open.attrs);
        let res = if let Some(raw_tag) = raw_or_legacy_open_tag(&open.tag) {
            write_incremental_open_tag(&mut self.buffer, self.max_bytes, raw_tag, &attrs)
        } else {
            let mut sink = HtmlSink::writing_capped(&mut self.buffer, self.max_bytes);
            if let Some(void_el) = void_tag_builder(&open.tag) {
                void_el.attrs(attrs).render_into(&mut sink);
            } else if eq_ascii_ci(&open.tag, "title") {
                let el = tags::title().attrs(attrs);
                HtmlWriter::new(&mut sink).write_open_tag_only(&el);
            } else {
                HtmlWriter::new(&mut sink).write_custom_open_tag_only(&open.tag, &attrs);
            }
            sink.finish().map(|_| ()).map_err(map_html_err)
        };
        if res.is_err() {
            self.buffer.truncate(cp);
        }
        res
    }

    fn with_sink(&mut self, f: impl FnOnce(&mut HtmlSink<'_>)) -> BridgeResult<()> {
        self.flush_pending()?;
        let cp = self.buffer.len();
        let mut sink = HtmlSink::writing_capped(&mut self.buffer, self.max_bytes);
        f(&mut sink);
        if let Err(err) = sink.finish() {
            self.buffer.truncate(cp);
            return Err(map_html_err(err));
        }
        Ok(())
    }
}

/// Complete `effect_html` state owned by `MandrillRuntimeInner`.
pub struct HtmlState {
    env: Arc<MandrillRuntimeEnv>,
    alloc: Option<RegionAllocator<'static>>,
    live_runtime: MetadataLock<Option<LiveHtmlRuntime>>,
    sinks: RegionalHandleTable<LiveHtmlSink>,
    suspense: RegionalHandleTable<SuspenseSession>,
    http_suspense: RegionalHandleTable<HttpSuspenseSession>,
    progressive: RegionalHandleTable<ProgressiveSession>,
    next_id: AtomicU64,
}

impl HtmlState {
    #[must_use]
    pub const fn new(
        env: Arc<MandrillRuntimeEnv>,
        alloc: Option<RegionAllocator<'static>>,
    ) -> Self {
        Self {
            env,
            alloc,
            live_runtime: MetadataLock::new(None),
            sinks: RegionalHandleTable::new(),
            suspense: RegionalHandleTable::new(),
            http_suspense: RegionalHandleTable::new(),
            progressive: RegionalHandleTable::new(),
            next_id: AtomicU64::new(1),
        }
    }

    const fn html_alloc(&self) -> BridgeResult<&RegionAllocator<'static>> {
        match self.alloc.as_ref() {
            Some(alloc) => Ok(alloc),
            None => Err((MandrillStatus::SubsystemDisabled, "html partition disabled")),
        }
    }

    fn with_sink_mut<T>(
        &self,
        sink_id: u64,
        f: impl FnOnce(&mut LiveHtmlSink) -> BridgeResult<T>,
    ) -> BridgeResult<T> {
        self.sinks
            .get_mut_with(&sink_id, f)
            .unwrap_or(Err((MandrillStatus::NotFound, "HTML sink not found")))
    }

    /// Release all regional `Buffer<'static>` sinks, active streams/Suspense sessions, regional
    /// handle tables, and `HtmlRuntime` pools inside `REGION_HTML` before shutdown leak audit.
    pub fn shutdown(&self) {
        self.progressive.clear_and_release();
        self.http_suspense.drain_each(|_, sess| {
            if let Some(cancel) = sess.cancel {
                let _ = cancel.request();
            }
        });
        self.suspense.drain_each(|_, sess| {
            if let Some(cancel) = sess.cancel {
                let _ = cancel.request();
            }
            sess.slots.clear_and_release();
        });
        self.sinks.clear_and_release();
        self.live_runtime.with(|slot| {
            *slot = None;
        });
    }

    // -----------------------------------------------------------------------
    // Real `effect_html::runtime::HtmlRuntime` Configuration & Live Stats
    // -----------------------------------------------------------------------

    /// Configure (or cleanly replace) the real `HtmlRuntime` inside `REGION_HTML`.
    pub fn runtime_configure(
        &self,
        rt: &MandrillRuntimeInner,
        raw: &MandrillHtmlRuntimeConfig,
    ) -> BridgeResult<()> {
        let _ = self.html_alloc()?;
        if !self.progressive.is_empty()
            || !self.suspense.is_empty()
            || !self.http_suspense.is_empty()
        {
            return Err((
                MandrillStatus::Conflict,
                "cannot reconfigure HtmlRuntime while streams or Suspense sessions are active",
            ));
        }
        // Release any previous `HtmlRuntime` FIRST so `REGION_HTML` bytes return cleanly.
        self.live_runtime.with(|slot| {
            *slot = None;
        });
        let live = prepare_live_html_runtime(rt, raw)?;
        self.live_runtime.with(|slot| {
            *slot = Some(live);
        });
        Ok(())
    }

    /// Snapshot live `HtmlRuntimeDemand`, chunk-pool, Suspense-lane, and active stream stats.
    #[must_use]
    pub fn runtime_stats(&self) -> MandrillHtmlRuntimeStats {
        let active_prog = u64::try_from(self.progressive.len()).unwrap_or(u64::MAX);
        let active_sus = u64::try_from(self.suspense.len()).unwrap_or(u64::MAX);
        let active_http = u64::try_from(self.http_suspense.len()).unwrap_or(u64::MAX);
        self.live_runtime.with(|slot| {
            slot.as_ref().map_or(
                MandrillHtmlRuntimeStats {
                    configured: 0,
                    required_alignment: 0,
                    total_partition_bytes: 0,
                    suspense_run_frames: 0,
                    chunk_pool_capacity: 0,
                    chunk_pool_active: 0,
                    chunk_pool_high_water: 0,
                    suspense_lanes_capacity: 0,
                    suspense_lanes_active: 0,
                    active_progressive_streams: active_prog,
                    active_suspense_sessions: active_sus,
                    active_http_suspense_sessions: active_http,
                },
                |live| {
                    let chunks = live.runtime.chunk_pool_usage();
                    let lanes = live.runtime.suspense_lane_usage();
                    MandrillHtmlRuntimeStats {
                        configured: 1,
                        required_alignment: u32::try_from(live.demand.required_alignment)
                            .unwrap_or(u32::MAX),
                        total_partition_bytes: u64::try_from(
                            live.demand.total_partition_bytes.get(),
                        )
                        .unwrap_or(u64::MAX),
                        suspense_run_frames: u64::try_from(live.demand.suspense_run_frames)
                            .unwrap_or(u64::MAX),
                        chunk_pool_capacity: u64::try_from(chunks.capacity).unwrap_or(u64::MAX),
                        chunk_pool_active: u64::try_from(chunks.active).unwrap_or(u64::MAX),
                        chunk_pool_high_water: u64::try_from(chunks.high_water_active)
                            .unwrap_or(u64::MAX),
                        suspense_lanes_capacity: u64::try_from(lanes.capacity).unwrap_or(u64::MAX),
                        suspense_lanes_active: u64::try_from(lanes.active).unwrap_or(u64::MAX),
                        active_progressive_streams: active_prog,
                        active_suspense_sessions: active_sus,
                        active_http_suspense_sessions: active_http,
                    }
                },
            )
        })
    }

    // -----------------------------------------------------------------------
    // Regional `HtmlSink` Operations (Zero Magic Heuristics)
    // -----------------------------------------------------------------------

    /// Allocate a regional `Buffer<'static>` in `REGION_HTML` for a new `HtmlSink`.
    ///
    /// Uses explicit `max_bytes` when `> 0`, otherwise `HtmlRuntimeConfig.max_chunk_bytes`
    /// (or explicit default `MANDRILL_HTML_DEFAULT_CHUNK_BYTES` before runtime configure).
    pub fn sink_create(&self, rt: &MandrillRuntimeInner, max_bytes: usize) -> BridgeResult<u64> {
        let alloc = self.html_alloc()?;
        let cap = if max_bytes > 0 {
            max_bytes
        } else {
            self.live_runtime.with(|slot| {
                slot.as_ref().map_or_else(
                    || usize::try_from(MANDRILL_HTML_DEFAULT_CHUNK_BYTES).unwrap_or(65_536),
                    |live| live.config.max_chunk_bytes.get(),
                )
            })
        };
        let bytes_cap = MemBytes::new(cap);
        let buffer = rt
            .memory
            .buffer(REGION_HTML, bytes_cap)
            .map_err(|e| (map_memory_status(e), "REGION_HTML buffer checkout refused"))?;
        let id = self.next_id.fetch_add(1, Ordering::Relaxed);
        let _ = self.sinks.insert_in(
            alloc,
            self.env.handle_capacity(),
            id,
            LiveHtmlSink {
                buffer,
                max_bytes: bytes_cap,
                pending: None,
                seen_outlets: 0,
                outlet_offset: None,
            },
            "HTML sink handle table full",
        )?;
        Ok(id)
    }

    pub fn sink_open_tag(&self, sink_id: u64, tag: &str, _is_void_flag: u32) -> BridgeResult<()> {
        if !is_valid_html_tag(tag) {
            return Err((MandrillStatus::ProtocolError, "invalid HTML5 tag name"));
        }
        self.with_sink_mut(sink_id, |sink| {
            sink.flush_pending()?;
            sink.pending = Some(PendingOpenTag {
                tag: tag.to_owned(),
                attrs: Vec::new(),
            });
            Ok(())
        })
    }

    pub fn sink_attr(&self, sink_id: u64, name: &str, value: &str) -> BridgeResult<()> {
        if !is_valid_html_attr(name) || value.as_bytes().contains(&0) {
            return Err((MandrillStatus::ProtocolError, "invalid HTML attribute"));
        }
        if is_url_attr_name(name) && !is_safe_url(value) {
            return Err((MandrillStatus::ProtocolError, "unsafe URL attribute rejected"));
        }
        self.with_sink_mut(sink_id, |sink| {
            let Some(open) = sink.pending.as_mut() else {
                return Err((MandrillStatus::ProtocolError, "attribute outside open tag"));
            };
            open.attrs
                .push(PendingAttr::Standard(name.to_owned(), value.to_owned()));
            Ok(())
        })
    }

    pub fn sink_bool_attr(&self, sink_id: u64, name: &str) -> BridgeResult<()> {
        if !is_valid_html_attr(name) {
            return Err((MandrillStatus::ProtocolError, "invalid boolean HTML attribute"));
        }
        self.with_sink_mut(sink_id, |sink| {
            let Some(open) = sink.pending.as_mut() else {
                return Err((MandrillStatus::ProtocolError, "bool attr outside open tag"));
            };
            open.attrs.push(PendingAttr::Bool(name.to_owned()));
            Ok(())
        })
    }

    pub fn sink_url_attr(&self, sink_id: u64, name: &str, url: &str) -> BridgeResult<()> {
        if !is_valid_html_attr(name) || url.as_bytes().contains(&0) || !is_safe_url(url) {
            return Err((MandrillStatus::ProtocolError, "unsafe URL attribute rejected"));
        }
        self.with_sink_mut(sink_id, |sink| {
            let Some(open) = sink.pending.as_mut() else {
                return Err((MandrillStatus::ProtocolError, "URL attr outside open tag"));
            };
            open.attrs
                .push(PendingAttr::Url(name.to_owned(), url.to_owned()));
            Ok(())
        })
    }

    pub fn sink_text(&self, sink_id: u64, text: &str) -> BridgeResult<()> {
        self.with_sink_mut(sink_id, |sink| {
            sink.with_sink(|s| html! { (text) }.render_into(s))
        })
    }

    pub fn sink_trusted(&self, sink_id: u64, markup: &str) -> BridgeResult<()> {
        let trusted = TrustedHtml::new(markup).map_err(map_html_err)?;
        self.with_sink_mut(sink_id, |sink| {
            sink.with_sink(|s| html! { @trusted(trusted) }.render_into(s))
        })
    }

    pub fn sink_raw_script_json(&self, sink_id: u64, json: &[u8]) -> BridgeResult<()> {
        self.with_sink_mut(sink_id, |sink| {
            sink.with_sink(|s| s.write_escaped_script_json_bytes(json))
        })
    }

    /// Emit a checked HTML5 comment (`<!-- ... -->`), rejecting breakout sequences via `effect_html`.
    pub fn sink_write_comment(&self, sink_id: u64, body: &str) -> BridgeResult<()> {
        self.with_sink_mut(sink_id, |sink| {
            sink.with_sink(|s| html! { @comment(body) }.render_into(s))
        })
    }

    /// Emit checked raw-text content for `tag`, rejecting `</tag` breakout via `effect_html`.
    pub fn sink_write_raw_text(&self, sink_id: u64, tag: &str, body: &str) -> BridgeResult<()> {
        if !is_valid_html_tag(tag) {
            return Err((MandrillStatus::ProtocolError, "invalid raw-text HTML tag name"));
        }
        self.with_sink_mut(sink_id, |sink| {
            sink.with_sink(|s| s.write_raw_text_checked(tag, body))
        })
    }

    /// Emit a breakout-safe `<script type="application/ld+json">...</script>` node via `html!`.
    pub fn sink_write_ld_json(&self, sink_id: u64, json: &[u8]) -> BridgeResult<()> {
        let json_str = std::str::from_utf8(json)
            .map_err(|_| (MandrillStatus::InvalidArg, "LD-JSON must be valid UTF-8"))?;
        let _validated = parse_json_value(json_str, 64)
            .map_err(|_| (MandrillStatus::ProtocolError, "invalid LD-JSON payload"))?;
        self.with_sink_mut(sink_id, |sink| {
            sink.with_sink(|s| html! { @ld_json(json_str) }.render_into(s))
        })
    }

    /// Render a Declarative Shadow DOM `<template shadowrootmode="...">` into `sink_id`.
    pub fn sink_write_shadow_root(
        &self,
        sink_id: u64,
        raw_cfg: &MandrillHtmlSuspenseConfig,
        inner_sink_id: u64,
    ) -> BridgeResult<()> {
        if sink_id == inner_sink_id {
            return Err((
                MandrillStatus::InvalidArg,
                "shadow root inner_sink_id aliases sink_id",
            ));
        }
        let cfg = SuspenseConfig::from_abi(raw_cfg, None)?;
        let inner_sink = self.take_sink(inner_sink_id)?;
        let inner_str = std::str::from_utf8(inner_sink.as_bytes())
            .map_err(|_| (MandrillStatus::ProtocolError, "non-UTF-8 shadow root markup"))?;
        let inner_trusted = TrustedHtml::new(inner_str).map_err(map_html_err)?;
        let shadow = tags::shadow_root(cfg.shadow_mode, html! { @trusted(inner_trusted) })
            .delegates_focus(cfg.delegates_focus)
            .clonable(cfg.clonable)
            .serializable(cfg.serializable);
        self.with_sink_mut(sink_id, |sink| {
            sink.with_sink(|s| html! { (shadow) }.render_into(s))
        })
    }

    /// Render a localized message directly into `sink_id` via `effect_html::localize::LocalizedCatalog`.
    pub fn sink_write_localized(
        &self,
        rt: &MandrillRuntimeInner,
        req: &LocalizedSinkWrite<'_>,
    ) -> BridgeResult<()> {
        let cat_err: Cell<Option<(MandrillStatus, &'static str)>> = Cell::new(None);
        let catalog = RuntimeLocalizedCatalog {
            web: &rt.web,
            error: &cat_err,
        };
        let lookup = LocalizedLookup {
            gen_id: req.gen_id,
            locale: req.locale,
            key: req.key,
            args: req.args,
        };
        let res = self.with_sink_mut(req.sink_id, |sink| {
            sink.with_sink(|s| html! { @localized(&catalog, &lookup) }.render_into(s))
        });
        if let Some(err) = cat_err.get() {
            return Err(err);
        }
        res
    }

    /// Render `effect_html::ui_sdk::UiSdkCspMeta` directly into `sink_id`.
    pub fn sink_write_ui_sdk_csp_meta(
        &self,
        sink_id: u64,
        nonce: Option<&str>,
    ) -> BridgeResult<()> {
        let opt_nonce = nonce.filter(|n| !n.is_empty());
        self.with_sink_mut(sink_id, |sink| {
            sink.with_sink(|s| match opt_nonce {
                Some(n) => html! { UiSdkCspMeta nonce=(n); }.render_into(s),
                None => html! { UiSdkCspMeta; }.render_into(s),
            })
        })
    }

    /// Mark the single balanced `stream_outlet()` point on `sink_id` for `ProgressivePage` split rendering.
    pub fn sink_stream_outlet(&self, sink_id: u64) -> BridgeResult<()> {
        self.with_sink_mut(sink_id, |sink| {
            sink.flush_pending()?;
            sink.seen_outlets = sink.seen_outlets.saturating_add(1);
            if sink.seen_outlets == 1 {
                sink.outlet_offset = Some(sink.buffer.len());
                Ok(())
            } else {
                Err((
                    MandrillStatus::ProtocolError,
                    "duplicate stream_outlet marker in progressive shell sink",
                ))
            }
        })
    }

    pub fn sink_close_tag(&self, sink_id: u64, tag: &str) -> BridgeResult<()> {
        if !is_valid_html_tag(tag) {
            return Err((MandrillStatus::ProtocolError, "invalid closing HTML tag name"));
        }
        self.with_sink_mut(sink_id, |sink| {
            sink.flush_pending()?;
            if is_void_tag(tag) {
                return Ok(());
            }
            sink.with_sink(|s| {
                let mut writer = HtmlWriter::new(s);
                if let Some(static_tag) = raw_close_tag(tag) {
                    writer.write_close_tag_only(static_tag);
                } else {
                    writer.write_custom_close_tag_only(tag);
                }
            })
        })
    }

    pub fn sink_checkpoint(&self, sink_id: u64) -> BridgeResult<u64> {
        self.with_sink_mut(sink_id, |sink| {
            sink.flush_pending()?;
            u64::try_from(sink.buffer.len())
                .map_err(|_| (MandrillStatus::InternalDefect, "checkpoint overflow"))
        })
    }

    pub fn sink_rollback(&self, sink_id: u64, cp: u64) -> BridgeResult<()> {
        let pos = usize::try_from(cp)
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid checkpoint offset"))?;
        self.with_sink_mut(sink_id, |sink| {
            if pos > sink.buffer.len() {
                return Err((MandrillStatus::InvalidArg, "checkpoint past sink length"));
            }
            sink.pending = None;
            sink.buffer.truncate(pos);
            if let Some(off) = sink.outlet_offset
                && pos < off
            {
                sink.outlet_offset = None;
                sink.seen_outlets = 0;
            }
            Ok(())
        })
    }

    /// Non-destructive two-phase finish: retains `sink_id` on `out_cap` underbudget, consumes on fit.
    pub fn sink_finish(&self, sink_id: u64, out_cap: usize) -> BridgeResult<(Vec<u8>, bool)> {
        let (bytes, fits) = self.with_sink_mut(sink_id, |sink| {
            sink.flush_pending()?;
            if sink.seen_outlets > 0 {
                return Err((
                    MandrillStatus::ProtocolError,
                    "split stream_outlet sink must be finalized via progressive_begin",
                ));
            }
            let bytes = sink.buffer.as_slice().to_vec();
            let fits = out_cap >= bytes.len();
            Ok((bytes, fits))
        })?;
        if fits {
            let _ = self.sinks.remove(&sink_id);
        }
        Ok((bytes, fits))
    }

    /// Consume `sink_id` unconditionally, returning its regional `Buffer<'static>` owner (zero heap copy).
    fn take_sink(&self, sink_id: u64) -> BridgeResult<LiveHtmlSink> {
        let mut sink = self
            .sinks
            .remove(&sink_id)
            .ok_or((MandrillStatus::NotFound, "HTML sink not found"))?;
        sink.flush_pending()?;
        if sink.seen_outlets > 0 {
            return Err((
                MandrillStatus::ProtocolError,
                "unexpected stream_outlet marker inside non-split HTML sink",
            ));
        }
        Ok(sink)
    }

    /// Consume a shell sink and enforce `seen_outlets == 1` for single-tree progressive streaming.
    fn take_split_sink(&self, sink_id: u64) -> BridgeResult<(LiveHtmlSink, usize)> {
        let mut sink = self
            .sinks
            .remove(&sink_id)
            .ok_or((MandrillStatus::NotFound, "HTML shell sink not found"))?;
        sink.flush_pending()?;
        if sink.seen_outlets != 1 {
            return Err((
                MandrillStatus::ProtocolError,
                "progressive shell requires exactly one stream_outlet marker",
            ));
        }
        let Some(off) = sink.outlet_offset else {
            return Err((
                MandrillStatus::ProtocolError,
                "progressive shell missing stream_outlet offset",
            ));
        };
        Ok((sink, off))
    }

    pub fn sink_release(&self, sink_id: u64) -> BridgeResult<()> {
        if self.sinks.remove(&sink_id).is_some() {
            Ok(())
        } else {
            Err((MandrillStatus::NotFound, "HTML sink not found"))
        }
    }

    // -----------------------------------------------------------------------
    // Datastar v1 SSE (`effect_html::datastar`) — V1 + V2 Full Surface
    // -----------------------------------------------------------------------

    /// Format a Datastar v1 `datastar-patch-elements` SSE frame directly via `effect_html::datastar`.
    /// Non-destructive two-phase sizing: keeps `sink_id` alive when `out_cap` is too small.
    pub fn datastar_patch_elements(
        &self,
        rt: &MandrillRuntimeInner,
        selector: &str,
        mode_raw: u32,
        sink_id: u64,
        out_cap: usize,
    ) -> BridgeResult<(Vec<u8>, bool)> {
        self.datastar_patch_elements_v2(
            rt,
            &DatastarPatchV2Request {
                sink_id,
                mode_raw,
                use_view_transition: 0,
                only_if_missing: 0,
                selector,
                event_id: "",
                if_missing_policy: "",
                out_cap,
            },
        )
    }

    /// Full configurable Datastar v1 `datastar-patch-elements` SSE frame (`use_view_transition`,
    /// `event_id`, `only_if_missing` / `if_missing_policy`). Non-destructive two-phase sizing.
    pub fn datastar_patch_elements_v2(
        &self,
        rt: &MandrillRuntimeInner,
        req: &DatastarPatchV2Request<'_>,
    ) -> BridgeResult<(Vec<u8>, bool)> {
        let mode = parse_datastar_mode(req.mode_raw)?;
        let use_vt = parse_bool_u32(req.use_view_transition, "use_view_transition")?;
        let only_missing = parse_bool_u32(req.only_if_missing, "only_if_missing")?;
        if !is_valid_sse_single_line(req.selector.as_bytes())
            || !is_valid_sse_single_line(req.event_id.as_bytes())
            || !is_valid_sse_single_line(req.if_missing_policy.as_bytes())
        {
            return Err((MandrillStatus::ProtocolError, "invalid Datastar SSE field"));
        }
        let has_missing = only_missing || !req.if_missing_policy.is_empty();
        if use_vt && has_missing {
            return Err((
                MandrillStatus::InvalidArg,
                "use_view_transition and if_missing cannot be combined in effect_html::datastar",
            ));
        }
        let frame = self.with_sink_mut(req.sink_id, |sink| {
            sink.flush_pending()?;
            let html_bytes = sink.as_bytes();
            let html_str = std::str::from_utf8(html_bytes)
                .map_err(|_| (MandrillStatus::ProtocolError, "non-UTF-8 Datastar HTML"))?;
            let trusted = TrustedHtml::new(html_str).map_err(map_html_err)?;
            let node = html! { @trusted(trusted) };
            let meta = DatastarRenderMeta {
                mode,
                use_vt,
                has_missing,
                html_len: html_bytes.len(),
            };
            self.render_datastar_elements_frame(rt, req, meta, &node)
        })?;
        let fits = req.out_cap >= frame.len();
        if fits {
            let _ = self.sinks.remove(&req.sink_id);
        }
        Ok((frame, fits))
    }

    fn render_datastar_elements_leased(
        &self,
        rt: &MandrillRuntimeInner,
        selector: Option<&str>,
        event_id: Option<&str>,
        meta: DatastarRenderMeta,
        node: &impl HtmlNode,
    ) -> BridgeResult<Vec<u8>> {
        let pooled = self.live_runtime.with(|slot| {
            slot.as_ref().map(|live| {
                let cap = MemBytes::new(live.config.max_sse_frame_bytes.get());
                datastar_patch_elements_lease(
                    live.runtime.chunk_pool(),
                    selector,
                    meta.mode,
                    meta.use_vt,
                    event_id,
                    node,
                    cap,
                )
                .map(|v| v.as_ref().to_vec())
            })
        });
        pooled.map_or_else(
            || {
                self.render_sse_frame(rt, meta.html_len, selector.map_or(0, str::len), |s| {
                    emit_datastar_patch_elements(s, selector, meta.mode, meta.use_vt, event_id, node);
                })
            },
            |res| res.map_err(map_html_err),
        )
    }

    fn render_datastar_elements_frame(
        &self,
        rt: &MandrillRuntimeInner,
        req: &DatastarPatchV2Request<'_>,
        meta: DatastarRenderMeta,
        node: &impl HtmlNode,
    ) -> BridgeResult<Vec<u8>> {
        let sel_opt = (!req.selector.is_empty()).then_some(req.selector);
        let eid_opt = (!req.event_id.is_empty()).then_some(req.event_id);
        if meta.has_missing {
            let mode_opt = (meta.mode != DatastarPatchMode::Outer).then_some(meta.mode.as_str());
            let missing_policy = if req.if_missing_policy.is_empty() {
                Some("true")
            } else {
                Some(req.if_missing_policy)
            };
            return self.render_sse_frame(rt, meta.html_len, req.selector.len(), |s| {
                emit_datastar_patch_elements_with_missing(
                    s,
                    sel_opt,
                    mode_opt,
                    missing_policy,
                    eid_opt,
                    node,
                );
            });
        }
        self.render_datastar_elements_leased(rt, sel_opt, eid_opt, meta, node)
    }

    /// Format a Datastar v1 `datastar-patch-elements` SSE frame from raw trusted HTML
    /// strictly via `effect_html::datastar::emit_datastar_patch_elements` inside `REGION_HTML`.
    pub fn datastar_patch_elements_raw(
        rt: &MandrillRuntimeInner,
        selector: Option<&str>,
        mode: DatastarPatchMode,
        html_str: &str,
    ) -> BridgeResult<Vec<u8>> {
        let trusted = TrustedHtml::new(html_str).map_err(map_html_err)?;
        let node = html! { @trusted(trusted) };
        let meta = DatastarRenderMeta {
            mode,
            use_vt: false,
            has_missing: false,
            html_len: html_str.len(),
        };
        rt.html
            .render_datastar_elements_leased(rt, selector, None, meta, &node)
    }

    /// Format a Datastar v1 `datastar-patch-signals` SSE frame directly via `effect_html::datastar`.
    pub fn datastar_patch_signals(
        rt: &MandrillRuntimeInner,
        json_bytes: &[u8],
    ) -> BridgeResult<Vec<u8>> {
        Self::datastar_patch_signals_v2(rt, json_bytes, 0, "")
    }

    /// Full configurable Datastar v1 `datastar-patch-signals` SSE frame (`only_if_missing`, `event_id`).
    pub fn datastar_patch_signals_v2(
        rt: &MandrillRuntimeInner,
        json_bytes: &[u8],
        only_if_missing: u32,
        event_id: &str,
    ) -> BridgeResult<Vec<u8>> {
        let only_missing = parse_bool_u32(only_if_missing, "only_if_missing")?;
        if !is_valid_sse_single_line(event_id.as_bytes()) {
            return Err((MandrillStatus::ProtocolError, "invalid Datastar event_id"));
        }
        let json_str = std::str::from_utf8(json_bytes)
            .map_err(|_| (MandrillStatus::InvalidArg, "Datastar signals must be UTF-8 JSON"))?;
        let _validated = parse_json_value(json_str, 64)
            .map_err(|_| (MandrillStatus::ProtocolError, "invalid Datastar signals JSON"))?;
        let eid_opt = (!event_id.is_empty()).then_some(event_id);
        rt.html
            .render_sse_frame(rt, json_bytes.len(), event_id.len(), |s| {
                emit_datastar_patch_raw_signals(s, json_str, only_missing, eid_opt);
            })
    }

    /// Format a Datastar v1 element-removal SSE frame (`mode remove` + `selector` + optional `event_id`).
    pub fn datastar_remove_elements(
        &self,
        rt: &MandrillRuntimeInner,
        selector: &str,
        event_id: &str,
    ) -> BridgeResult<Vec<u8>> {
        if selector.is_empty()
            || !is_valid_sse_single_line(selector.as_bytes())
            || !is_valid_sse_single_line(event_id.as_bytes())
        {
            return Err((
                MandrillStatus::ProtocolError,
                "invalid Datastar remove selector/event_id",
            ));
        }
        let eid_opt = (!event_id.is_empty()).then_some(event_id);
        let pooled = self.live_runtime.with(|slot| {
            slot.as_ref().map(|live| {
                let cap = MemBytes::new(live.config.max_sse_frame_bytes.get());
                datastar_remove_elements_lease(live.runtime.chunk_pool(), selector, eid_opt, cap)
                    .map(|v| v.as_ref().to_vec())
            })
        });
        if let Some(res) = pooled {
            return res.map_err(map_html_err);
        }
        self.render_sse_frame(rt, selector.len(), event_id.len(), |s| {
            emit_datastar_remove_elements(s, selector, eid_opt);
        })
    }

    fn render_sse_frame(
        &self,
        rt: &MandrillRuntimeInner,
        payload_len: usize,
        meta_len: usize,
        emit: impl FnOnce(&mut HtmlSink<'_>),
    ) -> BridgeResult<Vec<u8>> {
        let mut emit_opt = Some(emit);
        let pooled = self.live_runtime.with(|slot| {
            slot.as_ref().map(|live| {
                let cap = MemBytes::new(live.config.max_sse_frame_bytes.get());
                live.runtime
                    .chunk_pool()
                    .try_checkout()
                    .map_err(HtmlError::Memory)
                    .and_then(|mut lease| {
                        lease.clear();
                        let mut sse_sink = HtmlSink::writing_capped(&mut lease, cap);
                        if let Some(f) = emit_opt.take() {
                            f(&mut sse_sink);
                        }
                        let _ = sse_sink.finish()?;
                        Ok(lease.as_slice().to_vec())
                    })
            })
        });
        if let Some(res) = pooled {
            return res.map_err(map_html_err);
        }
        let est = payload_len
            .saturating_mul(2)
            .saturating_add(meta_len)
            .saturating_add(256);
        let mut buf = checkout_html_temp_buffer(rt, est)?;
        let mut sse_sink = HtmlSink::writing(&mut buf);
        if let Some(f) = emit_opt.take() {
            f(&mut sse_sink);
        }
        let _ = sse_sink.finish().map_err(map_html_err)?;
        Ok(buf.as_slice().to_vec())
    }
}

impl HtmlTextWriter for HtmlState {
    fn write_escaped_text(&self, sink_id: u64, text: &str) -> BridgeResult<()> {
        self.sink_text(sink_id, text)
    }
}

/// Stateless URL scheme safety predicate directly exposing `effect_html::security::is_safe_url_bytes`.
#[must_use]
pub fn check_safe_url_bytes(url: &[u8]) -> bool {
    is_safe_url_bytes(url)
}

/// Stateless URL attribute name predicate directly exposing `effect_html::attrs::is_url_attr_name`
/// (covering `href`, `src`, `action`, `formaction`, `xlink:href`, `poster`, `cite`).
#[must_use]
pub const fn check_is_url_attr_name(name: &str) -> bool {
    is_url_attr_name(name)
}

/// Return the canonical component name for index `0..34` in `effect_html::ui_sdk`.
#[must_use]
pub fn ui_sdk_component_name(index: u32) -> Option<&'static str> {
    let idx = usize::try_from(index).ok()?;
    UI_SDK_COMPONENT_NAMES.get(idx).copied()
}

fn checkout_html_temp_buffer(
    rt: &MandrillRuntimeInner,
    bytes: usize,
) -> BridgeResult<Buffer<'static>> {
    let cap = MemBytes::new(bytes.max(512));
    rt.memory
        .buffer(REGION_HTML, cap)
        .map_err(|e| (map_memory_status(e), "REGION_HTML temp buffer checkout refused"))
}

const fn parse_datastar_mode(raw: u32) -> BridgeResult<DatastarPatchMode> {
    match raw {
        0 => Ok(DatastarPatchMode::Outer),
        1 => Ok(DatastarPatchMode::Inner),
        2 => Ok(DatastarPatchMode::Replace),
        3 => Ok(DatastarPatchMode::Prepend),
        4 => Ok(DatastarPatchMode::Append),
        5 => Ok(DatastarPatchMode::Before),
        6 => Ok(DatastarPatchMode::After),
        7 => Ok(DatastarPatchMode::Remove),
        _ => Err((MandrillStatus::InvalidArg, "invalid MandrillDatastarMode")),
    }
}

const fn map_html_err(err: HtmlError) -> (MandrillStatus, &'static str) {
    match err {
        HtmlError::Memory(mem) => (map_memory_status(mem), "HTML regional memory refused"),
        HtmlError::BudgetExceeded { .. } => {
            (MandrillStatus::MemoryUnderbudget, "HTML sink byte budget exceeded")
        }
        HtmlError::UnsafeUrl => (MandrillStatus::ProtocolError, "unsafe URL rejected"),
        HtmlError::InvalidTagName => (MandrillStatus::ProtocolError, "invalid HTML tag name"),
        HtmlError::InvalidAttributeName => {
            (MandrillStatus::ProtocolError, "invalid HTML attribute name")
        }
        HtmlError::NullByte => (MandrillStatus::ProtocolError, "NUL byte in HTML"),
        HtmlError::RawTextBreakout => (MandrillStatus::ProtocolError, "raw text breakout rejected"),
        HtmlError::CommentBreakout => (MandrillStatus::ProtocolError, "HTML comment breakout"),
        HtmlError::InvalidSseField => (MandrillStatus::ProtocolError, "invalid Datastar SSE field"),
        HtmlError::StreamOutletCount { .. } => {
            (MandrillStatus::ProtocolError, "invalid stream_outlet count")
        }
        HtmlError::ScriptJson { .. } => {
            (MandrillStatus::ProtocolError, "HTML script JSON serialization failed")
        }
        HtmlError::Format
        | HtmlError::Localization
        | HtmlError::BoundaryFinalizationFailed => {
            (MandrillStatus::InternalDefect, "HTML formatting or boundary error")
        }
    }
}
