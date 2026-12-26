//! Thin C-ABI export of `crates/effect_html`:
//! - Bounded regional `HtmlSink` backed by `REGION_HTML` (`Buffer<'static>`) with atomic
//!   `checkpoint`/`rollback`, entity escaping, URL sanitization, and `AttrEntry` merging
//! - Concurrent out-of-order HTML5 DSD Suspense (`ShadowRootNode`, `html!`, `PreparedTokioClock`)
//!   + HTTP-streamed out-of-order DSD Suspense over `ServerState::stream_*`
//! - Datastar v1 SSE (`emit_datastar_patch_elements`, `emit_datastar_patch_raw_signals`).

use crate::abi::{MandrillEvent, MandrillEventKind, MandrillStatus};
use crate::effect_ops::parse_json_value;
use crate::ffi::{BridgeResult, map_memory_status};
use crate::memory::REGION_HTML;
use crate::runtime::{MandrillRuntimeEnv, MandrillRuntimeInner};
use crate::web::HtmlTextWriter;
use effect::memory::{Buffer, Bytes as MemBytes, MetadataLock};
use effect::{effect, effect_try_future};
use effect_html::attrs::{BoolAttr, DynamicAttr, HtmlAttr, UrlAttr, emit_attrs};
use effect_html::datastar::{
    DatastarPatchMode, emit_datastar_patch_elements, emit_datastar_patch_raw_signals,
};
use effect_html::elements::{HtmlNode, ShadowRootMode, ShadowRootNode, trusted_html};
use effect_html::error::HtmlError;
use effect_html::security::{is_safe_url, is_valid_html_attr, is_valid_html_tag, is_void_tag};
use effect_html::sink::{HtmlSink, TrustedHtml};
use effect_html::html;
use std::collections::BTreeMap;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;

#[derive(Clone)]
enum PendingAttr {
    Standard(String, String),
    Bool(String),
    Url(String, String),
}

struct PendingOpenTag {
    tag: String,
    is_void: bool,
    attrs: Vec<PendingAttr>,
}

struct LiveHtmlSink {
    buffer: Buffer<'static>,
    max_bytes: MemBytes,
    pending: Option<PendingOpenTag>,
}

struct PendingAttrList<'a>(&'a [PendingAttr]);

impl HtmlAttr for PendingAttrList<'_> {
    fn emit_non_merged(&self, sink: &mut HtmlSink<'_>) {
        for attr in self.0 {
            match attr {
                PendingAttr::Standard(k, v) => DynamicAttr { name: k, value: v }.emit_non_merged(sink),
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
    fn flush_pending(&mut self) -> BridgeResult<()> {
        let Some(open) = self.pending.take() else {
            return Ok(());
        };
        let mut sink = HtmlSink::writing_capped(&mut self.buffer, self.max_bytes);
        let lt = TrustedHtml::new("<").map_err(map_html_err)?;
        let tag_t = TrustedHtml::new(&open.tag).map_err(map_html_err)?;
        let gt = TrustedHtml::new(">").map_err(map_html_err)?;
        sink.write_trusted(lt);
        sink.write_trusted(tag_t);
        emit_attrs(&PendingAttrList(&open.attrs), &mut sink);
        sink.write_trusted(gt);
        let _ = sink.finish().map_err(map_html_err)?;
        let _ = open.is_void;
        Ok(())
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

struct SettledSuspenseSlot {
    name: String,
    body: String,
}

struct SuspenseSession {
    slots: Vec<SettledSuspenseSlot>,
    cached_html: Option<Vec<u8>>,
}

struct HttpSuspenseSession {
    suffix: Vec<u8>,
    remaining: u32,
}

/// Complete `effect_html` state owned by `MandrillRuntimeInner`.
pub struct HtmlState {
    env: Arc<MandrillRuntimeEnv>,
    sinks: MetadataLock<BTreeMap<u64, LiveHtmlSink>>,
    suspense: MetadataLock<BTreeMap<u64, SuspenseSession>>,
    http_suspense: MetadataLock<BTreeMap<u64, HttpSuspenseSession>>,
    next_id: AtomicU64,
}

/// Submission parameters for an asynchronous HTML5 DSD Suspense slot.
pub struct SuspenseSlotSubmit<'a> {
    pub stream_id: u64,
    pub op_id: u64,
    pub slot_index: u32,
    pub slot_name: &'a str,
    pub delay_ms: u64,
    pub body_text: &'a str,
}

impl HtmlState {
    #[must_use]
    pub const fn new(env: Arc<MandrillRuntimeEnv>) -> Self {
        Self {
            env,
            sinks: MetadataLock::new(BTreeMap::new()),
            suspense: MetadataLock::new(BTreeMap::new()),
            http_suspense: MetadataLock::new(BTreeMap::new()),
            next_id: AtomicU64::new(1),
        }
    }

    /// Release all regional `Buffer<'static>` sinks and active Suspense sessions before leak audit.
    pub fn shutdown(&self) {
        self.http_suspense.with(BTreeMap::clear);
        self.suspense.with(BTreeMap::clear);
        self.sinks.with(BTreeMap::clear);
    }

    /// Allocate a regional `Buffer<'static>` in `REGION_HTML` for a new streaming `HtmlSink`.
    pub fn sink_create(&self, rt: &MandrillRuntimeInner, max_bytes: usize) -> BridgeResult<u64> {
        let cap = if max_bytes > 0 {
            max_bytes
        } else {
            let region_cap = rt.config.html_bytes;
            if region_cap == 0 {
                return Err((MandrillStatus::SubsystemDisabled, "REGION_HTML not configured"));
            }
            if region_cap < 4096 {
                return Err((MandrillStatus::MemoryUnderbudget, "REGION_HTML underbudget"));
            }
            let eighth = usize::try_from(region_cap / 8).unwrap_or(256 * 1024);
            match eighth {
                ..4096 => 4096,
                262_145.. => 256 * 1024,
                n => n,
            }
        };
        let bytes_cap = MemBytes::new(cap);
        let buffer = rt
            .memory
            .buffer(REGION_HTML, bytes_cap)
            .map_err(|e| (map_memory_status(e), "REGION_HTML buffer checkout refused"))?;
        let id = self.next_id.fetch_add(1, Ordering::Relaxed);
        self.sinks.with(|m| {
            let _ = m.insert(
                id,
                LiveHtmlSink {
                    buffer,
                    max_bytes: bytes_cap,
                    pending: None,
                },
            );
        });
        Ok(id)
    }

    pub fn sink_open_tag(&self, sink_id: u64, tag: &str, is_void_flag: u32) -> BridgeResult<()> {
        if !is_valid_html_tag(tag) {
            return Err((MandrillStatus::ProtocolError, "invalid HTML5 tag name"));
        }
        self.sinks.with(|m| {
            let sink = m
                .get_mut(&sink_id)
                .ok_or((MandrillStatus::NotFound, "HTML sink not found"))?;
            sink.flush_pending()?;
            sink.pending = Some(PendingOpenTag {
                tag: tag.to_owned(),
                is_void: is_void_flag != 0 || is_void_tag(tag),
                attrs: Vec::new(),
            });
            Ok(())
        })
    }

    pub fn sink_attr(&self, sink_id: u64, name: &str, value: &str) -> BridgeResult<()> {
        if !is_valid_html_attr(name) || value.as_bytes().contains(&0) {
            return Err((MandrillStatus::ProtocolError, "invalid HTML attribute"));
        }
        self.sinks.with(|m| {
            let sink = m
                .get_mut(&sink_id)
                .ok_or((MandrillStatus::NotFound, "HTML sink not found"))?;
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
        self.sinks.with(|m| {
            let sink = m
                .get_mut(&sink_id)
                .ok_or((MandrillStatus::NotFound, "HTML sink not found"))?;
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
        self.sinks.with(|m| {
            let sink = m
                .get_mut(&sink_id)
                .ok_or((MandrillStatus::NotFound, "HTML sink not found"))?;
            let Some(open) = sink.pending.as_mut() else {
                return Err((MandrillStatus::ProtocolError, "URL attr outside open tag"));
            };
            open.attrs
                .push(PendingAttr::Url(name.to_owned(), url.to_owned()));
            Ok(())
        })
    }

    pub fn sink_text(&self, sink_id: u64, text: &str) -> BridgeResult<()> {
        self.sinks.with(|m| {
            let sink = m
                .get_mut(&sink_id)
                .ok_or((MandrillStatus::NotFound, "HTML sink not found"))?;
            sink.with_sink(|s| s.write_escaped_text(text))
        })
    }

    pub fn sink_trusted(&self, sink_id: u64, markup: &str) -> BridgeResult<()> {
        let trusted = TrustedHtml::new(markup).map_err(map_html_err)?;
        self.sinks.with(|m| {
            let sink = m
                .get_mut(&sink_id)
                .ok_or((MandrillStatus::NotFound, "HTML sink not found"))?;
            sink.with_sink(|s| s.write_trusted(trusted))
        })
    }

    pub fn sink_raw_script_json(&self, sink_id: u64, json: &[u8]) -> BridgeResult<()> {
        self.sinks.with(|m| {
            let sink = m
                .get_mut(&sink_id)
                .ok_or((MandrillStatus::NotFound, "HTML sink not found"))?;
            sink.with_sink(|s| s.write_escaped_script_json_bytes(json))
        })
    }

    pub fn sink_close_tag(&self, sink_id: u64, tag: &str) -> BridgeResult<()> {
        if !is_valid_html_tag(tag) {
            return Err((MandrillStatus::ProtocolError, "invalid closing HTML tag name"));
        }
        self.sinks.with(|m| {
            let sink = m
                .get_mut(&sink_id)
                .ok_or((MandrillStatus::NotFound, "HTML sink not found"))?;
            sink.flush_pending()?;
            if is_void_tag(tag) {
                return Ok(());
            }
            let open_close = TrustedHtml::new("</").map_err(map_html_err)?;
            let tag_t = TrustedHtml::new(tag).map_err(map_html_err)?;
            let gt = TrustedHtml::new(">").map_err(map_html_err)?;
            sink.with_sink(|s| {
                s.write_trusted(open_close);
                s.write_trusted(tag_t);
                s.write_trusted(gt);
            })
        })
    }

    pub fn sink_checkpoint(&self, sink_id: u64) -> BridgeResult<u64> {
        self.sinks.with(|m| {
            let sink = m
                .get_mut(&sink_id)
                .ok_or((MandrillStatus::NotFound, "HTML sink not found"))?;
            sink.flush_pending()?;
            u64::try_from(sink.buffer.len())
                .map_err(|_| (MandrillStatus::InternalDefect, "checkpoint overflow"))
        })
    }

    pub fn sink_rollback(&self, sink_id: u64, cp: u64) -> BridgeResult<()> {
        let pos = usize::try_from(cp)
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid checkpoint offset"))?;
        self.sinks.with(|m| {
            let sink = m
                .get_mut(&sink_id)
                .ok_or((MandrillStatus::NotFound, "HTML sink not found"))?;
            if pos > sink.buffer.len() {
                return Err((MandrillStatus::InvalidArg, "checkpoint past sink length"));
            }
            sink.pending = None;
            sink.buffer.truncate(pos);
            Ok(())
        })
    }

    /// Non-destructive two-phase finish: retains `sink_id` on `out_cap` underbudget, consumes on fit.
    pub fn sink_finish(&self, sink_id: u64, out_cap: usize) -> BridgeResult<(Vec<u8>, bool)> {
        self.sinks.with(|m| {
            let sink = m
                .get_mut(&sink_id)
                .ok_or((MandrillStatus::NotFound, "HTML sink not found"))?;
            sink.flush_pending()?;
            let bytes = sink.buffer.as_slice().to_vec();
            let fits = out_cap >= bytes.len();
            if fits {
                let _ = m.remove(&sink_id);
            }
            Ok((bytes, fits))
        })
    }

    /// Consume `sink_id` unconditionally and return its rendered bytes.
    fn take_sink_bytes(&self, sink_id: u64) -> BridgeResult<Vec<u8>> {
        self.sinks.with(|m| {
            let mut sink = m
                .remove(&sink_id)
                .ok_or((MandrillStatus::NotFound, "HTML sink not found"))?;
            sink.flush_pending()?;
            Ok(sink.buffer.as_slice().to_vec())
        })
    }

    pub fn sink_release(&self, sink_id: u64) -> BridgeResult<()> {
        let existed = self.sinks.with(|m| m.remove(&sink_id).is_some());
        if existed {
            Ok(())
        } else {
            Err((MandrillStatus::NotFound, "HTML sink not found"))
        }
    }

    // -----------------------------------------------------------------------
    // Out-of-Order HTML5 DSD Suspense (`effect_html` + `PreparedTokioClock`)
    // -----------------------------------------------------------------------

    pub fn suspense_begin(&self, boundary_count: u32) -> BridgeResult<u64> {
        let cap = usize::try_from(boundary_count)
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid boundary_count"))?;
        let id = self.next_id.fetch_add(1, Ordering::Relaxed);
        self.suspense.with(|m| {
            let _ = m.insert(
                id,
                SuspenseSession {
                    slots: Vec::with_capacity(cap),
                    cached_html: None,
                },
            );
        });
        Ok(id)
    }

    pub fn suspense_submit_slot(
        self: &Arc<Self>,
        req: &SuspenseSlotSubmit<'_>,
    ) -> BridgeResult<()> {
        let SuspenseSlotSubmit {
            stream_id,
            op_id,
            slot_index,
            slot_name,
            delay_ms,
            body_text,
        } = *req;
        if slot_name.is_empty() {
            return Err((MandrillStatus::InvalidArg, "empty Suspense slot_name"));
        }
        let exists = self.suspense.with(|m| m.contains_key(&stream_id));
        if !exists {
            return Err((MandrillStatus::NotFound, "Suspense stream not found"));
        }
        let html_state = Arc::clone(self);
        let name = slot_name.to_owned();
        let body = body_text.to_owned();
        let sleep_res = if delay_ms > 0 {
            Some(
                self.env
                    .prepared_clock
                    .reserve_sleep(Duration::from_millis(delay_ms))
                    .map_err(|_| (MandrillStatus::NoSlot, "Suspense timer slot exhausted"))?,
            )
        } else {
            None
        };
        let env = Arc::clone(&self.env);
        let frames = self
            .env
            .run_frames
            .try_clone()
            .map_err(|e| (map_memory_status(e), "RunFrames clone refused"))?;
        let (trace_hi, trace_lo, span_id) = self.env.current_trace_ids();
        let prog = effect_try_future! {
            once;
            body: move |_cancel| async move {
                if let Some(sleep) = sleep_res {
                    let _ = sleep.await;
                }
                html_state.suspense.with(|m| {
                    if let Some(sess) = m.get_mut(&stream_id) {
                        sess.slots.push(SettledSuspenseSlot { name, body });
                    }
                });
                let _ = html_state
                    .env
                    .event_ring
                    .push_async(MandrillEvent {
                        kind: MandrillEventKind::HtmlSuspenseSlotReady as u32,
                        status: MandrillStatus::Ok.as_i32(),
                        op_id,
                        resource_id: stream_id,
                        aux_id: u64::from(slot_index),
                        trace_id_hi: trace_hi,
                        trace_id_lo: trace_lo,
                        ..MandrillEvent::empty()
                    })
                    .await;
                Ok::<(), MandrillStatus>(())
            },
            on_error: core::convert::identity,
        };
        self.env.spawn_tracked_async_op_with_trace(
            crate::event_ring::InFlightMeta {
                op_id,
                subsystem: "html",
                label: "suspense_slot",
                resource_id: stream_id,
                trace_id_hi: trace_hi,
                trace_id_lo: trace_lo,
                span_id,
            },
            async move {
                let _ = effect! {
                    run_with_frames;
                    program: prog,
                    environment: env,
                    frames: frames,
                }
                .await;
            },
        )
    }

    /// Render settled DSD Suspense slots via `effect_html::html!` + `ShadowRootNode` (two-phase).
    pub fn suspense_finish(
        &self,
        rt: &MandrillRuntimeInner,
        stream_id: u64,
        out_cap: usize,
    ) -> BridgeResult<(Vec<u8>, bool)> {
        self.suspense.with(|m| {
            let sess = m
                .get_mut(&stream_id)
                .ok_or((MandrillStatus::NotFound, "Suspense stream not found"))?;
            let rendered = if let Some(cached) = &sess.cached_html {
                cached.clone()
            } else {
                let bytes = render_dsd_suspense_document(rt, &sess.slots)?;
                sess.cached_html = Some(bytes.clone());
                bytes
            };
            let fits = out_cap >= rendered.len();
            if fits {
                let _ = m.remove(&stream_id);
            }
            Ok((rendered, fits))
        })
    }

    // -----------------------------------------------------------------------
    // HTTP-Streamed Out-of-Order HTML5 DSD Suspense
    // -----------------------------------------------------------------------

    pub fn http_suspense_begin(
        &self,
        rt: &MandrillRuntimeInner,
        request_id: u64,
        prefix_sink_id: u64,
        suffix_sink_id: u64,
        boundary_count: u32,
    ) -> BridgeResult<()> {
        let prefix = self.take_sink_bytes(prefix_sink_id)?;
        let suffix = self.take_sink_bytes(suffix_sink_id)?;
        rt.server.stream_begin(
            request_id,
            200,
            0,
            Vec::new(),
            String::from("text/html; charset=utf-8"),
        )?;
        if !prefix.is_empty() {
            rt.server.stream_push_chunk(request_id, &prefix)?;
        }
        if boundary_count == 0 {
            if !suffix.is_empty() {
                rt.server.stream_push_chunk(request_id, &suffix)?;
            }
            rt.server.stream_finish(request_id)?;
            return Ok(());
        }
        self.http_suspense.with(|m| {
            let _ = m.insert(
                request_id,
                HttpSuspenseSession {
                    suffix,
                    remaining: boundary_count,
                },
            );
        });
        Ok(())
    }

    pub fn http_suspense_resolve_slot(
        &self,
        rt: &MandrillRuntimeInner,
        request_id: u64,
        slot_name: &str,
        chunk_sink_id: u64,
    ) -> BridgeResult<bool> {
        if slot_name.is_empty() {
            return Err((MandrillStatus::InvalidArg, "empty slot_name"));
        }
        let chunk_bytes = self.take_sink_bytes(chunk_sink_id)?;
        let chunk_str = std::str::from_utf8(&chunk_bytes)
            .map_err(|_| (MandrillStatus::ProtocolError, "non-UTF-8 Suspense slot chunk"))?;
        let wrapped = render_http_suspense_slot_chunk(rt, slot_name, chunk_str)?;
        rt.server.stream_push_chunk(request_id, &wrapped)?;

        let maybe_suffix = self.http_suspense.with(|m| {
            let sess = m
                .get_mut(&request_id)
                .ok_or((MandrillStatus::NotFound, "HTTP Suspense session not found"))?;
            sess.remaining = sess.remaining.saturating_sub(1);
            if sess.remaining == 0 {
                let done = m.remove(&request_id);
                Ok(done.map(|s| s.suffix))
            } else {
                Ok(None)
            }
        })?;
        if let Some(suffix) = maybe_suffix {
            if !suffix.is_empty() {
                rt.server.stream_push_chunk(request_id, &suffix)?;
            }
            rt.server.stream_finish(request_id)?;
            return Ok(true);
        }
        Ok(false)
    }

    pub fn http_suspense_abort(&self, rt: &MandrillRuntimeInner, request_id: u64) {
        let existed = self
            .http_suspense
            .with(|m| m.remove(&request_id).is_some());
        if existed {
            let _ = rt.server.stream_finish(request_id);
        }
    }

    // -----------------------------------------------------------------------
    // Datastar v1 SSE (`effect_html::datastar`)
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
        let mode = parse_datastar_mode(mode_raw)?;
        let sel_opt = (!selector.is_empty()).then_some(selector);
        let html_bytes = self.sinks.with(|m| {
            let sink = m
                .get_mut(&sink_id)
                .ok_or((MandrillStatus::NotFound, "HTML sink not found"))?;
            sink.flush_pending()?;
            Ok(sink.buffer.as_slice().to_vec())
        })?;
        let html_str = std::str::from_utf8(&html_bytes)
            .map_err(|_| (MandrillStatus::ProtocolError, "non-UTF-8 Datastar HTML"))?;
        let trusted = TrustedHtml::new(html_str).map_err(map_html_err)?;
        let node = trusted_html(trusted);

        let est = html_bytes
            .len()
            .saturating_mul(2)
            .saturating_add(selector.len())
            .saturating_add(256);
        let mut buf = checkout_html_temp_buffer(rt, est)?;
        let mut sse_sink = HtmlSink::writing(&mut buf);
        emit_datastar_patch_elements(&mut sse_sink, sel_opt, mode, false, None, &node);
        let _ = sse_sink.finish().map_err(map_html_err)?;
        let frame = buf.as_slice().to_vec();
        let fits = out_cap >= frame.len();
        if fits {
            self.sinks.with(|m| {
                let _ = m.remove(&sink_id);
            });
        }
        Ok((frame, fits))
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
        let node = trusted_html(trusted);
        let est = html_str
            .len()
            .saturating_mul(2)
            .saturating_add(selector.map_or(0, str::len))
            .saturating_add(256);
        let mut buf = checkout_html_temp_buffer(rt, est)?;
        let mut sse_sink = HtmlSink::writing(&mut buf);
        emit_datastar_patch_elements(&mut sse_sink, selector, mode, false, None, &node);
        let _ = sse_sink.finish().map_err(map_html_err)?;
        Ok(buf.as_slice().to_vec())
    }

    /// Format a Datastar v1 `datastar-patch-signals` SSE frame directly via `effect_html::datastar`.
    pub fn datastar_patch_signals(
        rt: &MandrillRuntimeInner,
        json_bytes: &[u8],
    ) -> BridgeResult<Vec<u8>> {
        let json_str = std::str::from_utf8(json_bytes)
            .map_err(|_| (MandrillStatus::InvalidArg, "Datastar signals must be UTF-8 JSON"))?;
        let _validated = parse_json_value(json_str, 64)
            .map_err(|_| (MandrillStatus::ProtocolError, "invalid Datastar signals JSON"))?;
        let est = json_bytes.len().saturating_mul(2).saturating_add(128);
        let mut buf = checkout_html_temp_buffer(rt, est)?;
        let mut sse_sink = HtmlSink::writing(&mut buf);
        emit_datastar_patch_raw_signals(&mut sse_sink, json_str, false, None);
        let _ = sse_sink.finish().map_err(map_html_err)?;
        Ok(buf.as_slice().to_vec())
    }
}

impl HtmlTextWriter for HtmlState {
    fn write_escaped_text(&self, sink_id: u64, text: &str) -> BridgeResult<()> {
        self.sink_text(sink_id, text)
    }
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

fn render_dsd_suspense_document(
    rt: &MandrillRuntimeInner,
    slots: &[SettledSuspenseSlot],
) -> BridgeResult<Vec<u8>> {
    let est: usize = slots
        .iter()
        .map(|s| s.name.len() * 2 + s.body.len() * 2 + 128)
        .sum::<usize>()
        .saturating_add(512);
    let mut buf = checkout_html_temp_buffer(rt, est)?;
    let mut sink = HtmlSink::writing(&mut buf);
    let shadow = ShadowRootNode::new(
        ShadowRootMode::Open,
        html! {
            @for s in slots {
                slot name=(s.name.as_str()) {}
            }
        },
    );
    let doc = html! {
        div {
            (shadow)
            @for s in slots {
                div slot=(s.name.as_str()) { (s.body.as_str()) }
            }
        }
    };
    doc.render_into(&mut sink);
    let _ = sink.finish().map_err(map_html_err)?;
    Ok(buf.as_slice().to_vec())
}

fn render_http_suspense_slot_chunk(
    rt: &MandrillRuntimeInner,
    slot_name: &str,
    chunk_markup: &str,
) -> BridgeResult<Vec<u8>> {
    let trusted = TrustedHtml::new(chunk_markup).map_err(map_html_err)?;
    let est = chunk_markup.len().saturating_add(slot_name.len()).saturating_add(128);
    let mut buf = checkout_html_temp_buffer(rt, est)?;
    let mut sink = HtmlSink::writing(&mut buf);
    let node = html! {
        div slot=(slot_name) { (trusted_html(trusted)) }
    };
    node.render_into(&mut sink);
    let _ = sink.finish().map_err(map_html_err)?;
    Ok(buf.as_slice().to_vec())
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
