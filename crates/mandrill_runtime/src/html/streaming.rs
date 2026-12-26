//! Regional `effect_html::runtime::HtmlRuntime`, out-of-order HTML5 DSD Suspense V1/V2,
//! HTTP-streamed DSD Suspense (`Cache-Control: no-cache`), and single-tree `stream_outlet()`
//! `ProgressivePage` split rendering inside `REGION_HTML`.

use super::{HtmlState, SplitSinkPayload, checkout_html_temp_buffer, map_html_err};
use crate::abi::{MandrillEvent, MandrillEventKind, MandrillStatus};
use crate::ffi::{BridgeResult, map_memory_status};
use crate::html_abi::{
    MANDRILL_HTML_SLOT_FLAG_ERR_FALLBACK, MANDRILL_HTML_SLOT_FLAG_NONE,
    MANDRILL_HTML_SLOT_FLAG_TIMEOUT_FALLBACK, MandrillHtmlRuntimeConfig,
    MandrillHtmlSlotFaultKind, MandrillHtmlSuspenseConfig, MandrillShadowRootMode,
};
use crate::memory::REGION_HTML;
use crate::runtime::{MandrillRuntimeEnv, MandrillRuntimeInner, timeout_on_clock};
use effect::memory::{Buffer, BufferView, Bytes as MemBytes, FramePool, MemoryError};
use effect::{
    Cancellation, Effect, EffectEnvironment, PreparedCleanupPool, PreparedScopeClose, effect,
    effect_try_future,
};
use effect_html::effect_render::{measure_split_html, render_split_into_pooled_leases};
use effect_html::elements::{
    HtmlNode, ShadowRootMode, ShadowRootNode, stream_outlet, trusted_html,
};
use effect_html::error::HtmlError;
use effect_html::html;
use effect_html::runtime::{HasHtmlRuntime, HtmlRuntime, HtmlRuntimeConfig, HtmlRuntimeDemand};
use effect_html::sink::{HtmlSink, TrustedHtml};
use effect_server::partition_demand::layout_envelope;
use effect_tokio::{TokioClock, TokioTasks};
use std::alloc::Layout;
use std::num::NonZeroUsize;
use std::sync::Arc;
use std::sync::atomic::Ordering;
use std::time::Duration;

/// Framed `EffectEnvironment` carrying `HtmlRuntime<HtmlError, Self>` inside `R`.
#[derive(EffectEnvironment)]
#[effect_environment(
    cancellation = cancellation,
    task_spawner(provider = TokioTasks, get = &self.inner.tasks),
    clock(provider = TokioClock, get = &self.inner.clock),
)]
pub struct HtmlExecEnv {
    cancellation: Cancellation,
    inner: Arc<MandrillRuntimeEnv>,
    html_runtime: HtmlRuntime<HtmlError, Self>,
}

impl HasHtmlRuntime<HtmlError> for HtmlExecEnv {
    fn html_runtime(&self) -> &HtmlRuntime<HtmlError, Self> {
        &self.html_runtime
    }
}

/// Prepared `effect_html::runtime::HtmlRuntime` owned inside `REGION_HTML`.
pub struct LiveHtmlRuntime {
    pub config: HtmlRuntimeConfig,
    pub demand: HtmlRuntimeDemand,
    pub runtime: HtmlRuntime<HtmlError, HtmlExecEnv>,
    pub _recipes: FramePool<'static>,
}

impl LiveHtmlRuntime {
    /// Construct a per-operation `HtmlExecEnv` cloning the prepared `HtmlRuntime` handle.
    pub fn build_exec_env(
        &self,
        cancellation: Cancellation,
        inner: Arc<MandrillRuntimeEnv>,
    ) -> BridgeResult<Arc<HtmlExecEnv>> {
        let html_runtime = self
            .runtime
            .try_clone()
            .map_err(|e| (map_memory_status(e), "HtmlRuntime clone refused"))?;
        Ok(Arc::new(HtmlExecEnv {
            cancellation,
            inner,
            html_runtime,
        }))
    }
}

/// Regional storage for a retained Suspense/Progressive closing suffix.
pub enum SuffixStorage {
    Pooled(BufferView<'static>),
    Regional(Buffer<'static>),
}

impl SuffixStorage {
    #[must_use]
    pub fn as_slice(&self) -> &[u8] {
        match self {
            Self::Pooled(view) => view.as_ref(),
            Self::Regional(buf) => buf.as_slice(),
        }
    }
}

/// Validated DSD Suspense configuration parsed fail-closed from `MandrillHtmlSuspenseConfig`.
#[derive(Clone, Copy)]
pub struct SuspenseConfig {
    pub shadow_mode: ShadowRootMode,
    pub delegates_focus: bool,
    pub clonable: bool,
    pub serializable: bool,
    pub timeout_ms: u64,
    pub max_boundaries: Option<usize>,
}

impl SuspenseConfig {
    #[must_use]
    pub const fn open_default(max_boundaries: Option<usize>) -> Self {
        Self {
            shadow_mode: ShadowRootMode::Open,
            delegates_focus: false,
            clonable: false,
            serializable: false,
            timeout_ms: 0,
            max_boundaries,
        }
    }

    pub fn from_abi(
        raw: &MandrillHtmlSuspenseConfig,
        runtime_max_boundaries: Option<usize>,
    ) -> BridgeResult<Self> {
        let shadow_mode = match raw.shadow_mode {
            v if v == MandrillShadowRootMode::Open as u32 => ShadowRootMode::Open,
            v if v == MandrillShadowRootMode::Closed as u32 => ShadowRootMode::Closed,
            _ => return Err((MandrillStatus::InvalidArg, "invalid MandrillShadowRootMode")),
        };
        let delegates_focus = parse_bool_u32(raw.delegates_focus, "delegates_focus")?;
        let clonable = parse_bool_u32(raw.clonable, "clonable")?;
        let serializable = parse_bool_u32(raw.serializable, "serializable")?;
        let explicit_max = if raw.max_boundaries == 0 {
            runtime_max_boundaries
        } else {
            let n = usize::try_from(raw.max_boundaries)
                .map_err(|_| (MandrillStatus::InvalidArg, "max_boundaries overflow"))?;
            if let Some(limit) = runtime_max_boundaries
                && n > limit
            {
                return Err((
                    MandrillStatus::MemoryUnderbudget,
                    "max_boundaries exceeds HtmlRuntimeConfig.max_boundaries_per_suspense",
                ));
            }
            Some(n)
        };
        Ok(Self {
            shadow_mode,
            delegates_focus,
            clonable,
            serializable,
            timeout_ms: raw.timeout_ms,
            max_boundaries: explicit_max,
        })
    }
}

pub struct SettledSuspenseSlot {
    pub name: String,
    pub body: String,
    pub trusted: bool,
}

pub struct SuspenseSession {
    pub config: SuspenseConfig,
    pub cancel: Option<Cancellation>,
    pub submitted: usize,
    pub slots: Vec<SettledSuspenseSlot>,
    pub fatal_status: Option<(MandrillStatus, &'static str)>,
    pub cached_html: Option<Vec<u8>>,
}

pub struct HttpSuspenseSession {
    pub suffix: SuffixStorage,
    pub remaining: u32,
    pub cancel: Option<Cancellation>,
}

pub struct ProgressiveSession {
    pub request_id: u64,
    pub suffix: SuffixStorage,
    pub first_error: Option<(MandrillStatus, &'static str)>,
    pub max_chunk_bytes: Option<usize>,
}

/// Submission parameters for an asynchronous V1 HTML5 DSD Suspense slot.
pub struct SuspenseSlotSubmit<'a> {
    pub stream_id: u64,
    pub op_id: u64,
    pub slot_index: u32,
    pub slot_name: &'a str,
    pub delay_ms: u64,
    pub body_text: &'a str,
}

/// Submission parameters for a fault-isolated V2 HTML5 DSD Suspense slot.
pub struct SuspenseSlotSubmitV2<'a> {
    pub stream_id: u64,
    pub op_id: u64,
    pub slot_index: u32,
    pub fault_kind: MandrillHtmlSlotFaultKind,
    pub delay_ms: u64,
    pub timeout_ms: u64,
    pub slot_name: &'a str,
    pub ok_markup: &'a str,
    pub err_markup: &'a str,
    pub timeout_markup: &'a str,
}

#[derive(Clone)]
struct SlotV2TaskArgs {
    stream_id: u64,
    op_id: u64,
    slot_index: u32,
    fault_kind: MandrillHtmlSlotFaultKind,
    delay_ms: u64,
    effective_timeout_ms: u64,
    slot_name: String,
    ok_markup: String,
    err_markup: String,
    timeout_markup: String,
    trace_hi: u64,
    trace_lo: u64,
}

struct SlotBodyNode<'a> {
    body: &'a str,
    trusted: bool,
}

impl HtmlNode for SlotBodyNode<'_> {
    fn render_into(&self, sink: &mut HtmlSink<'_>) {
        if self.trusted {
            match TrustedHtml::new(self.body) {
                Ok(t) => sink.write_trusted(t),
                Err(err) => sink.record_error(err),
            }
        } else {
            sink.write_escaped_text(self.body);
        }
    }
}

pub const fn parse_bool_u32(raw: u32, label: &'static str) -> BridgeResult<bool> {
    match raw {
        0 => Ok(false),
        1 => Ok(true),
        _ => Err((MandrillStatus::InvalidArg, label)),
    }
}

pub const fn parse_slot_fault_kind(raw: u32) -> BridgeResult<MandrillHtmlSlotFaultKind> {
    match raw {
        v if v == MandrillHtmlSlotFaultKind::Ok as u32 => Ok(MandrillHtmlSlotFaultKind::Ok),
        v if v == MandrillHtmlSlotFaultKind::ExpectedError as u32 => {
            Ok(MandrillHtmlSlotFaultKind::ExpectedError)
        }
        v if v == MandrillHtmlSlotFaultKind::Timeout as u32 => {
            Ok(MandrillHtmlSlotFaultKind::Timeout)
        }
        v if v == MandrillHtmlSlotFaultKind::Die as u32 => Ok(MandrillHtmlSlotFaultKind::Die),
        v if v == MandrillHtmlSlotFaultKind::MemoryError as u32 => {
            Ok(MandrillHtmlSlotFaultKind::MemoryError)
        }
        v if v == MandrillHtmlSlotFaultKind::Interrupted as u32 => {
            Ok(MandrillHtmlSlotFaultKind::Interrupted)
        }
        _ => Err((MandrillStatus::InvalidArg, "invalid MandrillHtmlSlotFaultKind")),
    }
}

fn non_zero_u32_cfg(value: u32, label: &'static str) -> BridgeResult<NonZeroUsize> {
    usize::try_from(value)
        .ok()
        .and_then(NonZeroUsize::new)
        .ok_or((MandrillStatus::InvalidConfig, label))
}

/// Convert `MandrillHtmlRuntimeConfig` into `HtmlRuntimeConfig` fail-closed (zero clamps).
pub fn parse_html_runtime_config(
    raw: &MandrillHtmlRuntimeConfig,
) -> BridgeResult<HtmlRuntimeConfig> {
    Ok(HtmlRuntimeConfig {
        max_concurrent_streams: non_zero_u32_cfg(
            raw.max_concurrent_streams,
            "max_concurrent_streams must be >= 1",
        )?,
        max_concurrent_suspense: non_zero_u32_cfg(
            raw.max_concurrent_suspense,
            "max_concurrent_suspense must be >= 1",
        )?,
        max_boundaries_per_suspense: non_zero_u32_cfg(
            raw.max_boundaries_per_suspense,
            "max_boundaries_per_suspense must be >= 1",
        )?,
        max_prefix_bytes: non_zero_u32_cfg(raw.max_prefix_bytes, "max_prefix_bytes must be >= 1")?,
        max_suffix_bytes: non_zero_u32_cfg(raw.max_suffix_bytes, "max_suffix_bytes must be >= 1")?,
        max_chunk_bytes: non_zero_u32_cfg(raw.max_chunk_bytes, "max_chunk_bytes must be >= 1")?,
        max_sse_frame_bytes: non_zero_u32_cfg(
            raw.max_sse_frame_bytes,
            "max_sse_frame_bytes must be >= 1",
        )?,
        panic_message_bytes: MemBytes::new(
            non_zero_u32_cfg(raw.panic_message_bytes, "panic_message_bytes must be >= 1")?.get(),
        ),
    })
}

fn html_callback_frame_layout() -> Result<Layout, MemoryError> {
    let sync_layout = Effect::<(), HtmlError, HtmlExecEnv>::sync_execution_layout()?;
    let scope_close = PreparedScopeClose::<(), HtmlError, HtmlExecEnv>::demand(0)?;
    let cleanup_layout = PreparedCleanupPool::<HtmlError>::frame_layout();
    let owned_run = Effect::<(), HtmlError, HtmlExecEnv>::owned_run_frame_layout();
    layout_envelope(&[
        sync_layout,
        scope_close.frame_layout,
        cleanup_layout,
        owned_run,
    ])
}

/// Prepare a real `effect_html::runtime::HtmlRuntime` inside `REGION_HTML`.
pub fn prepare_live_html_runtime(
    rt: &MandrillRuntimeInner,
    raw: &MandrillHtmlRuntimeConfig,
) -> BridgeResult<LiveHtmlRuntime> {
    if rt.config.html_bytes == 0 {
        return Err((MandrillStatus::SubsystemDisabled, "REGION_HTML not configured"));
    }
    let config = parse_html_runtime_config(raw)?;
    let map_mem = |e: MemoryError| (map_memory_status(e), "HtmlRuntime preparation refused");
    let frame_layout = html_callback_frame_layout().map_err(map_mem)?;
    let demand = HtmlRuntimeDemand::demand::<HtmlError>(&config, frame_layout).map_err(map_mem)?;
    let recipe_count = config
        .total_scopes()
        .map_err(map_mem)?
        .get()
        .saturating_add(config.total_timeout_scopes().map_err(map_mem)?.get())
        .max(2);
    let recipes = rt
        .memory
        .frames(REGION_HTML, recipe_count, frame_layout)
        .map_err(map_mem)?;
    let runtime = HtmlRuntime::<HtmlError, HtmlExecEnv>::prepare(
        &rt.memory,
        REGION_HTML,
        &config,
        &recipes,
        &rt.env.run_frames,
        HtmlError::Memory,
    )
    .map_err(map_mem)?;
    Ok(LiveHtmlRuntime {
        config,
        demand,
        runtime,
        _recipes: recipes,
    })
}

fn render_node_into_runtime_or_region(
    state: &HtmlState,
    rt: &MandrillRuntimeInner,
    node: &impl HtmlNode,
    est_bytes: usize,
) -> BridgeResult<Vec<u8>> {
    let pooled = state.live_runtime.with(|slot| {
        slot.as_ref().map(|live| {
            let cap = MemBytes::new(live.config.max_buffer_bytes().get());
            live.runtime
                .chunk_pool()
                .try_checkout()
                .map_err(HtmlError::Memory)
                .and_then(|mut lease| {
                    lease.clear();
                    let mut sink = HtmlSink::writing_capped(&mut lease, cap);
                    node.render_into(&mut sink);
                    let _ = sink.finish()?;
                    Ok(lease.as_slice().to_vec())
                })
        })
    });
    if let Some(res) = pooled {
        return res.map_err(map_html_err);
    }
    let mut buf = checkout_html_temp_buffer(rt, est_bytes)?;
    let mut sink = HtmlSink::writing(&mut buf);
    node.render_into(&mut sink);
    let _ = sink.finish().map_err(map_html_err)?;
    Ok(buf.as_slice().to_vec())
}

fn render_dsd_suspense_document(
    state: &HtmlState,
    rt: &MandrillRuntimeInner,
    cfg: &SuspenseConfig,
    slots: &[SettledSuspenseSlot],
) -> BridgeResult<Vec<u8>> {
    let est: usize = slots
        .iter()
        .map(|s| s.name.len() * 2 + s.body.len() * 2 + 128)
        .sum::<usize>()
        .saturating_add(512);
    let shadow = ShadowRootNode::new(
        cfg.shadow_mode,
        html! {
            @for s in slots {
                slot name=(s.name.as_str()) {}
            }
        },
    )
    .delegates_focus(cfg.delegates_focus)
    .clonable(cfg.clonable)
    .serializable(cfg.serializable);
    let doc = html! {
        div {
            (shadow)
            @for s in slots {
                div slot=(s.name.as_str()) {
                    (SlotBodyNode { body: s.body.as_str(), trusted: s.trusted })
                }
            }
        }
    };
    render_node_into_runtime_or_region(state, rt, &doc, est)
}

fn render_http_suspense_slot_chunk(
    state: &HtmlState,
    rt: &MandrillRuntimeInner,
    slot_name: &str,
    chunk_markup: &str,
) -> BridgeResult<Vec<u8>> {
    let trusted = TrustedHtml::new(chunk_markup).map_err(map_html_err)?;
    let est = chunk_markup
        .len()
        .saturating_add(slot_name.len())
        .saturating_add(128);
    let node = html! {
        div slot=(slot_name) { (trusted_html(trusted)) }
    };
    render_node_into_runtime_or_region(state, rt, &node, est)
}

fn store_suffix_in_region(
    state: &HtmlState,
    rt: &MandrillRuntimeInner,
    suffix_bytes: &[u8],
) -> BridgeResult<SuffixStorage> {
    let pooled = state.live_runtime.with(|slot| {
        slot.as_ref().map(|live| {
            let max_suffix = live.config.max_suffix_bytes.get();
            if suffix_bytes.len() > max_suffix {
                return Err(HtmlError::budget_exceeded(suffix_bytes.len(), max_suffix));
            }
            let mut lease = live.runtime.chunk_pool().try_checkout()?;
            lease.clear();
            lease.extend_from_slice(suffix_bytes)?;
            Ok(SuffixStorage::Pooled(BufferView::new(lease.share())))
        })
    });
    if let Some(res) = pooled {
        return res.map_err(map_html_err);
    }
    let mut buf = checkout_html_temp_buffer(rt, suffix_bytes.len())?;
    buf.extend_from_slice(suffix_bytes)
        .map_err(|e| (map_memory_status(e), "REGION_HTML suffix buffer overflow"))?;
    Ok(SuffixStorage::Regional(buf))
}

fn split_shell_with_effect_html(
    state: &HtmlState,
    rt: &MandrillRuntimeInner,
    payload: &SplitSinkPayload,
) -> BridgeResult<(SuffixStorage, SuffixStorage)> {
    let prefix_str = std::str::from_utf8(&payload.prefix)
        .map_err(|_| (MandrillStatus::ProtocolError, "non-UTF-8 progressive prefix"))?;
    let suffix_str = std::str::from_utf8(&payload.suffix)
        .map_err(|_| (MandrillStatus::ProtocolError, "non-UTF-8 progressive suffix"))?;
    let prefix_t = TrustedHtml::new(prefix_str).map_err(map_html_err)?;
    let suffix_t = TrustedHtml::new(suffix_str).map_err(map_html_err)?;
    let split_node = (
        trusted_html(prefix_t),
        stream_outlet(),
        trusted_html(suffix_t),
    );
    let pooled = state.live_runtime.with(|slot| {
        slot.as_ref().map(|live| {
            let max_prefix = MemBytes::new(live.config.max_prefix_bytes.get());
            let max_suffix = MemBytes::new(live.config.max_suffix_bytes.get());
            render_split_into_pooled_leases(
                live.runtime.chunk_pool(),
                &split_node,
                max_prefix,
                max_suffix,
            )
            .map(|s| (SuffixStorage::Pooled(s.prefix), SuffixStorage::Pooled(s.suffix)))
        })
    });
    if let Some(res) = pooled {
        return res.map_err(map_html_err);
    }
    let max_prefix = MemBytes::new(payload.prefix.len().max(1));
    let max_suffix = MemBytes::new(payload.suffix.len().max(1));
    let metrics =
        measure_split_html(&split_node, max_prefix, max_suffix).map_err(map_html_err)?;
    let mut prefix_buf = rt
        .memory
        .buffer(REGION_HTML, MemBytes::new(metrics.prefix_bytes.get().max(1)))
        .map_err(|e| (map_memory_status(e), "REGION_HTML prefix buffer refused"))?;
    let mut suffix_buf = rt
        .memory
        .buffer(REGION_HTML, MemBytes::new(metrics.suffix_bytes.get().max(1)))
        .map_err(|e| (map_memory_status(e), "REGION_HTML suffix buffer refused"))?;
    let mut sink = HtmlSink::writing_split(
        &mut prefix_buf,
        &mut suffix_buf,
        metrics.prefix_bytes,
        metrics.suffix_bytes,
    );
    split_node.render_into(&mut sink);
    let _ = sink.finish_split().map_err(map_html_err)?;
    Ok((
        SuffixStorage::Regional(prefix_buf),
        SuffixStorage::Regional(suffix_buf),
    ))
}

enum SlotWaitStatus {
    Ready,
    TimedOut,
    Fatal(MandrillStatus, &'static str),
}

enum SlotV2Outcome {
    Settled {
        name: String,
        body: String,
        trusted: bool,
        event_flags: u32,
    },
    Fatal(MandrillStatus, &'static str),
}

async fn wait_slot_v2_delay(
    env: &MandrillRuntimeEnv,
    cancel: &Cancellation,
    delay_ms: u64,
    effective_timeout_ms: u64,
) -> SlotWaitStatus {
    if cancel.is_requested() {
        return SlotWaitStatus::Fatal(MandrillStatus::Cancelled, "Suspense slot cancelled");
    }
    if delay_ms == 0 {
        return SlotWaitStatus::Ready;
    }
    let Ok(race_cancel) = cancel.try_clone() else {
        return SlotWaitStatus::Fatal(
            MandrillStatus::MemoryUnderbudget,
            "Suspense cancellation clone refused",
        );
    };
    let sleep_dur = Duration::from_millis(delay_ms);
    if effective_timeout_ms == 0 {
        return match timeout_on_clock(
            &env.prepared_clock,
            sleep_dur,
            race_cancel,
            core::future::pending::<()>(),
        )
        .await
        {
            Ok(()) | Err(MandrillStatus::Timeout) => SlotWaitStatus::Ready,
            Err(st) => SlotWaitStatus::Fatal(st, "Suspense slot interrupted"),
        };
    }
    let Ok(sleep_fut) = env.prepared_clock.reserve_sleep(sleep_dur) else {
        return SlotWaitStatus::Fatal(MandrillStatus::NoSlot, "Suspense timer slot exhausted");
    };
    match timeout_on_clock(
        &env.prepared_clock,
        Duration::from_millis(effective_timeout_ms),
        race_cancel,
        sleep_fut,
    )
    .await
    {
        Ok(_) => SlotWaitStatus::Ready,
        Err(MandrillStatus::Timeout) => SlotWaitStatus::TimedOut,
        Err(st) => SlotWaitStatus::Fatal(st, "Suspense slot interrupted"),
    }
}

async fn evaluate_slot_v2(
    env: &MandrillRuntimeEnv,
    cancel: &Cancellation,
    args: &SlotV2TaskArgs,
) -> SlotV2Outcome {
    match wait_slot_v2_delay(env, cancel, args.delay_ms, args.effective_timeout_ms).await {
        SlotWaitStatus::Ready => {}
        SlotWaitStatus::TimedOut => {
            return SlotV2Outcome::Settled {
                name: args.slot_name.clone(),
                body: args.timeout_markup.clone(),
                trusted: true,
                event_flags: MANDRILL_HTML_SLOT_FLAG_TIMEOUT_FALLBACK,
            };
        }
        SlotWaitStatus::Fatal(st, msg) => return SlotV2Outcome::Fatal(st, msg),
    }
    match args.fault_kind {
        MandrillHtmlSlotFaultKind::Ok => SlotV2Outcome::Settled {
            name: args.slot_name.clone(),
            body: args.ok_markup.clone(),
            trusted: true,
            event_flags: MANDRILL_HTML_SLOT_FLAG_NONE,
        },
        MandrillHtmlSlotFaultKind::ExpectedError => SlotV2Outcome::Settled {
            name: args.slot_name.clone(),
            body: args.err_markup.clone(),
            trusted: true,
            event_flags: MANDRILL_HTML_SLOT_FLAG_ERR_FALLBACK,
        },
        MandrillHtmlSlotFaultKind::Timeout => SlotV2Outcome::Settled {
            name: args.slot_name.clone(),
            body: args.timeout_markup.clone(),
            trusted: true,
            event_flags: MANDRILL_HTML_SLOT_FLAG_TIMEOUT_FALLBACK,
        },
        MandrillHtmlSlotFaultKind::Die => {
            SlotV2Outcome::Fatal(MandrillStatus::InternalDefect, "Suspense boundary defect")
        }
        MandrillHtmlSlotFaultKind::MemoryError => SlotV2Outcome::Fatal(
            MandrillStatus::MemoryUnderbudget,
            "Suspense boundary memory refusal",
        ),
        MandrillHtmlSlotFaultKind::Interrupted => {
            SlotV2Outcome::Fatal(MandrillStatus::Cancelled, "Suspense boundary interrupted")
        }
    }
}

async fn apply_slot_v2_outcome(
    html_state: &HtmlState,
    args: &SlotV2TaskArgs,
    outcome: SlotV2Outcome,
) {
    let (status, flags) = match outcome {
        SlotV2Outcome::Settled {
            name,
            body,
            trusted,
            event_flags,
        } => {
            html_state.suspense.with(|m| {
                if let Some(sess) = m.get_mut(&args.stream_id)
                    && sess.fatal_status.is_none()
                {
                    sess.slots.push(SettledSuspenseSlot {
                        name,
                        body,
                        trusted,
                    });
                }
            });
            (MandrillStatus::Ok, event_flags)
        }
        SlotV2Outcome::Fatal(st, msg) => {
            let cancel_to_fire = html_state.suspense.with(|m| {
                m.get_mut(&args.stream_id).and_then(|sess| {
                    if sess.fatal_status.is_none() {
                        sess.fatal_status = Some((st, msg));
                    }
                    sess.slots.clear();
                    sess.cached_html = None;
                    sess.cancel.as_ref().and_then(|c| c.try_clone().ok())
                })
            });
            if let Some(cancel) = cancel_to_fire {
                let _ = cancel.request();
            }
            (st, MANDRILL_HTML_SLOT_FLAG_NONE)
        }
    };
    let _ = html_state
        .env
        .event_ring
        .push_async(MandrillEvent {
            kind: MandrillEventKind::HtmlSuspenseSlotReady as u32,
            status: status.as_i32(),
            op_id: args.op_id,
            resource_id: args.stream_id,
            aux_id: u64::from(args.slot_index),
            flags,
            trace_id_hi: args.trace_hi,
            trace_id_lo: args.trace_lo,
            ..MandrillEvent::empty()
        })
        .await;
}

impl HtmlState {
    fn runtime_suspense_limits(&self) -> (Option<usize>, Option<usize>) {
        self.live_runtime.with(|slot| {
            slot.as_ref().map_or((None, None), |live| {
                (
                    Some(live.config.max_concurrent_suspense.get()),
                    Some(live.config.max_boundaries_per_suspense.get()),
                )
            })
        })
    }

    fn runtime_stream_limit(&self) -> (Option<usize>, Option<usize>) {
        self.live_runtime.with(|slot| {
            slot.as_ref().map_or((None, None), |live| {
                (
                    Some(live.config.max_concurrent_streams.get()),
                    Some(live.config.max_chunk_bytes.get()),
                )
            })
        })
    }

    fn validate_http_suspense_precommit(
        &self,
        boundary_count: u32,
        raw_cfg: &MandrillHtmlSuspenseConfig,
        prefix: &[u8],
        suffix: &[u8],
    ) -> BridgeResult<()> {
        let (max_conc, max_bounds) = self.runtime_suspense_limits();
        let cfg = SuspenseConfig::from_abi(raw_cfg, max_bounds)?;
        let count_usize = usize::try_from(boundary_count)
            .map_err(|_| (MandrillStatus::InvalidArg, "boundary_count overflow"))?;
        if let Some(limit) = cfg.max_boundaries
            && count_usize > limit
        {
            return Err((
                MandrillStatus::MemoryUnderbudget,
                "boundary_count exceeds Suspense max_boundaries",
            ));
        }
        if let Some(limit) = max_conc {
            let active = self.http_suspense.with(|m| m.len());
            if active >= limit {
                return Err((MandrillStatus::NoSlot, "max_concurrent_suspense reached"));
            }
        }
        let prefix_str = std::str::from_utf8(prefix)
            .map_err(|_| (MandrillStatus::ProtocolError, "non-UTF-8 Suspense prefix"))?;
        let suffix_str = std::str::from_utf8(suffix)
            .map_err(|_| (MandrillStatus::ProtocolError, "non-UTF-8 Suspense suffix"))?;
        let _ = TrustedHtml::new(prefix_str).map_err(map_html_err)?;
        let _ = TrustedHtml::new(suffix_str).map_err(map_html_err)?;
        self.live_runtime.with(|slot| {
            if let Some(live) = slot.as_ref() {
                if prefix.len() > live.config.max_prefix_bytes.get() {
                    return Err((
                        MandrillStatus::MemoryUnderbudget,
                        "Suspense prefix exceeds max_prefix_bytes",
                    ));
                }
                if suffix.len() > live.config.max_suffix_bytes.get() {
                    return Err((
                        MandrillStatus::MemoryUnderbudget,
                        "Suspense suffix exceeds max_suffix_bytes",
                    ));
                }
            }
            Ok(())
        })
    }

    // -----------------------------------------------------------------------
    // Out-of-Order HTML5 DSD Suspense V1 & V2
    // -----------------------------------------------------------------------

    pub fn suspense_begin(&self, boundary_count: u32) -> BridgeResult<u64> {
        let cap = usize::try_from(boundary_count)
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid boundary_count"))?;
        let (max_conc, max_bounds) = self.runtime_suspense_limits();
        if let Some(limit) = max_bounds
            && cap > limit
        {
            return Err((
                MandrillStatus::MemoryUnderbudget,
                "boundary_count exceeds HtmlRuntimeConfig.max_boundaries_per_suspense",
            ));
        }
        let id = self.next_id.fetch_add(1, Ordering::Relaxed);
        self.suspense.with(|m| {
            if let Some(limit) = max_conc
                && m.len() >= limit
            {
                return Err((MandrillStatus::NoSlot, "max_concurrent_suspense reached"));
            }
            let max_b = if cap > 0 { Some(cap) } else { max_bounds };
            let _ = m.insert(
                id,
                SuspenseSession {
                    config: SuspenseConfig::open_default(max_b),
                    cancel: None,
                    submitted: 0,
                    slots: Vec::with_capacity(cap),
                    fatal_status: None,
                    cached_html: None,
                },
            );
            Ok(())
        })?;
        Ok(id)
    }

    pub fn suspense_begin_v2(&self, raw_cfg: &MandrillHtmlSuspenseConfig) -> BridgeResult<u64> {
        let (max_conc, max_bounds) = self.runtime_suspense_limits();
        let cfg = SuspenseConfig::from_abi(raw_cfg, max_bounds)?;
        let cancel = self
            .env
            .op_cancel_pool
            .reserve()
            .map_err(|e| (map_memory_status(e), "Suspense cancellation pool exhausted"))?;
        let id = self.next_id.fetch_add(1, Ordering::Relaxed);
        self.suspense.with(|m| {
            if let Some(limit) = max_conc
                && m.len() >= limit
            {
                return Err((MandrillStatus::NoSlot, "max_concurrent_suspense reached"));
            }
            let _ = m.insert(
                id,
                SuspenseSession {
                    config: cfg,
                    cancel: Some(cancel),
                    submitted: 0,
                    slots: Vec::with_capacity(cfg.max_boundaries.unwrap_or(0)),
                    fatal_status: None,
                    cached_html: None,
                },
            );
            Ok(())
        })?;
        Ok(id)
    }

    pub fn suspense_submit_slot(
        self: &Arc<Self>,
        req: &SuspenseSlotSubmit<'_>,
    ) -> BridgeResult<()> {
        if req.slot_name.is_empty() {
            return Err((MandrillStatus::InvalidArg, "empty Suspense slot_name"));
        }
        if !self.suspense.with(|m| m.contains_key(&req.stream_id)) {
            return Err((MandrillStatus::NotFound, "Suspense stream not found"));
        }
        let sleep_res = if req.delay_ms > 0 {
            Some(
                self.env
                    .prepared_clock
                    .reserve_sleep(Duration::from_millis(req.delay_ms))
                    .map_err(|_| (MandrillStatus::NoSlot, "Suspense timer slot exhausted"))?,
            )
        } else {
            None
        };
        let frames = self
            .env
            .run_frames
            .try_clone()
            .map_err(|e| (map_memory_status(e), "RunFrames clone refused"))?;
        let (trace_hi, trace_lo, span_id) = self.env.current_trace_ids();
        let html_state = Arc::clone(self);
        let env = Arc::clone(&self.env);
        let (stream_id, op_id, slot_index) = (req.stream_id, req.op_id, req.slot_index);
        let (name, body) = (req.slot_name.to_owned(), req.body_text.to_owned());
        let prog = effect_try_future! {
            once;
            body: move |_cancel| async move {
                if let Some(sleep) = sleep_res {
                    let _ = sleep.await;
                }
                html_state.suspense.with(|m| {
                    if let Some(sess) = m.get_mut(&stream_id) {
                        sess.slots.push(SettledSuspenseSlot { name, body, trusted: false });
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

    pub fn suspense_submit_slot_v2(
        self: &Arc<Self>,
        req: &SuspenseSlotSubmitV2<'_>,
    ) -> BridgeResult<()> {
        if req.slot_name.is_empty() {
            return Err((MandrillStatus::InvalidArg, "empty Suspense slot_name"));
        }
        let _ = TrustedHtml::new(req.ok_markup).map_err(map_html_err)?;
        let _ = TrustedHtml::new(req.err_markup).map_err(map_html_err)?;
        let _ = TrustedHtml::new(req.timeout_markup).map_err(map_html_err)?;
        let (session_timeout_ms, session_cancel) = self.suspense.with(|m| {
            let sess = m
                .get_mut(&req.stream_id)
                .ok_or((MandrillStatus::NotFound, "Suspense stream not found"))?;
            if let Some(fatal) = sess.fatal_status {
                return Err(fatal);
            }
            if let Some(max_b) = sess.config.max_boundaries
                && sess.submitted >= max_b
            {
                return Err((
                    MandrillStatus::MemoryUnderbudget,
                    "Suspense slot count exceeds max_boundaries",
                ));
            }
            sess.submitted = sess.submitted.saturating_add(1);
            let cloned_cancel = match &sess.cancel {
                Some(c) => Some(
                    c.try_clone()
                        .map_err(|e| (map_memory_status(e), "Suspense cancel clone refused"))?,
                ),
                None => None,
            };
            Ok((sess.config.timeout_ms, cloned_cancel))
        })?;
        let effective_timeout_ms = if req.timeout_ms > 0 {
            req.timeout_ms
        } else {
            session_timeout_ms
        };
        let slot_cancel = match session_cancel {
            Some(c) => c,
            None => self
                .env
                .cancellation
                .try_clone()
                .map_err(|e| (map_memory_status(e), "Cancellation clone refused"))?,
        };
        let (trace_hi, trace_lo, span_id) = self.env.current_trace_ids();
        let args = SlotV2TaskArgs {
            stream_id: req.stream_id,
            op_id: req.op_id,
            slot_index: req.slot_index,
            fault_kind: req.fault_kind,
            delay_ms: req.delay_ms,
            effective_timeout_ms,
            slot_name: req.slot_name.to_owned(),
            ok_markup: req.ok_markup.to_owned(),
            err_markup: req.err_markup.to_owned(),
            timeout_markup: req.timeout_markup.to_owned(),
            trace_hi,
            trace_lo,
        };
        let exec_env_opt = self.live_runtime.with(|slot| {
            slot.as_ref()
                .map(|live| {
                    let c = slot_cancel
                        .try_clone()
                        .map_err(|e| (map_memory_status(e), "HtmlExecEnv cancel clone refused"))?;
                    live.build_exec_env(c, Arc::clone(&self.env))
                })
                .transpose()
        })?;
        self.spawn_slot_v2_task(args, slot_cancel, exec_env_opt, span_id)
    }

    fn spawn_slot_v2_task(
        self: &Arc<Self>,
        args: SlotV2TaskArgs,
        slot_cancel: Cancellation,
        exec_env_opt: Option<Arc<HtmlExecEnv>>,
        span_id: u64,
    ) -> BridgeResult<()> {
        let html_state = Arc::clone(self);
        let env = Arc::clone(&self.env);
        let meta = crate::event_ring::InFlightMeta {
            op_id: args.op_id,
            subsystem: "html",
            label: "suspense_slot_v2",
            resource_id: args.stream_id,
            trace_id_hi: args.trace_hi,
            trace_id_lo: args.trace_lo,
            span_id,
        };
        if let Some(exec_env) = exec_env_opt {
            let frames = self
                .env
                .run_frames
                .try_clone()
                .map_err(|e| (map_memory_status(e), "RunFrames clone refused"))?;
            let prog: Effect<(), MandrillStatus, HtmlExecEnv> = effect_try_future! {
                with_env;
                body: move |exec: Arc<HtmlExecEnv>, cancel| {
                    let html_state = Arc::clone(&html_state);
                    let args_inner = args.clone();
                    async move {
                        let _ = exec.html_runtime().chunk_pool_usage();
                        let outcome =
                            evaluate_slot_v2(&exec.inner, &cancel, &args_inner).await;
                        apply_slot_v2_outcome(&html_state, &args_inner, outcome).await;
                        Ok::<(), MandrillStatus>(())
                    }
                },
                on_error: core::convert::identity,
            };
            self.env.spawn_tracked_async_op_with_trace(meta, async move {
                let _ = effect! {
                    run_cancellable_with_frames;
                    program: prog,
                    environment: exec_env,
                    frames: frames,
                }
                .await;
            })
        } else {
            let prog = effect_try_future! {
                once;
                body: move |cancel| async move {
                    let outcome = evaluate_slot_v2(&env, &cancel, &args).await;
                    apply_slot_v2_outcome(&html_state, &args, outcome).await;
                    Ok::<(), MandrillStatus>(())
                },
                on_error: core::convert::identity,
            };
            let runner_env = Arc::clone(&self.env);
            self.env.spawn_tracked_async_op_with_trace(meta, async move {
                let _ = runner_env.run_cancellable_framed(slot_cancel, prog).await;
            })
        }
    }

    pub fn suspense_abort(&self, stream_id: u64) {
        let removed = self.suspense.with(|m| m.remove(&stream_id));
        if let Some(sess) = removed
            && let Some(cancel) = sess.cancel
        {
            let _ = cancel.request();
        }
    }

    /// Render settled DSD Suspense slots via `effect_html::html!` + `ShadowRootNode` (two-phase).
    pub fn suspense_finish(
        &self,
        rt: &MandrillRuntimeInner,
        stream_id: u64,
        out_cap: usize,
    ) -> BridgeResult<(Vec<u8>, bool)> {
        enum FinishPlan {
            Fatal((MandrillStatus, &'static str)),
            Cached(Vec<u8>),
            Render {
                config: SuspenseConfig,
                slots: Vec<(String, String, bool)>,
            },
        }
        let plan = self.suspense.with(|m| {
            let fatal = m
                .get(&stream_id)
                .ok_or((MandrillStatus::NotFound, "Suspense stream not found"))?
                .fatal_status;
            if let Some(err) = fatal {
                let _ = m.remove(&stream_id);
                return Ok(FinishPlan::Fatal(err));
            }
            let sess = m
                .get(&stream_id)
                .ok_or((MandrillStatus::NotFound, "Suspense stream not found"))?;
            if let Some(cached) = &sess.cached_html {
                return Ok(FinishPlan::Cached(cached.clone()));
            }
            let slots = sess
                .slots
                .iter()
                .map(|s| (s.name.clone(), s.body.clone(), s.trusted))
                .collect();
            Ok(FinishPlan::Render {
                config: sess.config,
                slots,
            })
        })?;
        let rendered = match plan {
            FinishPlan::Fatal(err) => return Err(err),
            FinishPlan::Cached(bytes) => bytes,
            FinishPlan::Render { config, slots } => {
                let settled: Vec<SettledSuspenseSlot> = slots
                    .into_iter()
                    .map(|(name, body, trusted)| SettledSuspenseSlot {
                        name,
                        body,
                        trusted,
                    })
                    .collect();
                let bytes = render_dsd_suspense_document(self, rt, &config, &settled)?;
                self.suspense.with(|m| {
                    if let Some(sess) = m.get_mut(&stream_id) {
                        sess.cached_html = Some(bytes.clone());
                    }
                });
                bytes
            }
        };
        let fits = out_cap >= rendered.len();
        if fits {
            self.suspense.with(|m| {
                let _ = m.remove(&stream_id);
            });
        }
        Ok((rendered, fits))
    }

    // -----------------------------------------------------------------------
    // HTTP-Streamed Out-of-Order HTML5 DSD Suspense (`Cache-Control: no-cache`)
    // -----------------------------------------------------------------------

    pub fn http_suspense_begin(
        &self,
        rt: &MandrillRuntimeInner,
        request_id: u64,
        prefix_sink_id: u64,
        suffix_sink_id: u64,
        boundary_count: u32,
    ) -> BridgeResult<()> {
        let default_cfg = MandrillHtmlSuspenseConfig::defaults();
        self.http_suspense_begin_v2(
            rt,
            request_id,
            prefix_sink_id,
            suffix_sink_id,
            boundary_count,
            &default_cfg,
        )
    }

    pub fn http_suspense_begin_v2(
        &self,
        rt: &MandrillRuntimeInner,
        request_id: u64,
        prefix_sink_id: u64,
        suffix_sink_id: u64,
        boundary_count: u32,
        raw_cfg: &MandrillHtmlSuspenseConfig,
    ) -> BridgeResult<()> {
        let prefix = self.take_sink_bytes(prefix_sink_id)?;
        let suffix = self.take_sink_bytes(suffix_sink_id)?;
        self.validate_http_suspense_precommit(boundary_count, raw_cfg, &prefix, &suffix)?;
        let stored_suffix = store_suffix_in_region(self, rt, &suffix)?;
        let cancel = self.env.op_cancel_pool.reserve().ok();
        rt.server.stream_begin(
            request_id,
            200,
            0,
            vec![(String::from("Cache-Control"), String::from("no-cache"))],
            String::from("text/html; charset=utf-8"),
        )?;
        if !prefix.is_empty() {
            rt.server.stream_push_chunk(request_id, &prefix)?;
        }
        if boundary_count == 0 {
            if !stored_suffix.as_slice().is_empty() {
                rt.server
                    .stream_push_chunk(request_id, stored_suffix.as_slice())?;
            }
            rt.server.stream_finish(request_id)?;
            return Ok(());
        }
        self.http_suspense.with(|m| {
            let _ = m.insert(
                request_id,
                HttpSuspenseSession {
                    suffix: stored_suffix,
                    remaining: boundary_count,
                    cancel,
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
        self.http_suspense_resolve_slot_v2(
            rt,
            request_id,
            slot_name,
            chunk_sink_id,
            MandrillHtmlSlotFaultKind::Ok,
        )
    }

    pub fn http_suspense_resolve_slot_v2(
        &self,
        rt: &MandrillRuntimeInner,
        request_id: u64,
        slot_name: &str,
        chunk_sink_id: u64,
        fault_kind: MandrillHtmlSlotFaultKind,
    ) -> BridgeResult<bool> {
        if slot_name.is_empty() {
            return Err((MandrillStatus::InvalidArg, "empty slot_name"));
        }
        let fatal_abort = match fault_kind {
            MandrillHtmlSlotFaultKind::Die => Some((
                MandrillStatus::InternalDefect,
                "HTTP Suspense boundary defect aborted stream",
            )),
            MandrillHtmlSlotFaultKind::MemoryError => Some((
                MandrillStatus::MemoryUnderbudget,
                "HTTP Suspense boundary memory refusal aborted stream",
            )),
            MandrillHtmlSlotFaultKind::Interrupted => Some((
                MandrillStatus::Cancelled,
                "HTTP Suspense boundary interrupted aborted stream",
            )),
            MandrillHtmlSlotFaultKind::Ok
            | MandrillHtmlSlotFaultKind::ExpectedError
            | MandrillHtmlSlotFaultKind::Timeout => None,
        };
        if let Some(err) = fatal_abort {
            if chunk_sink_id != 0 {
                let _ = self.sink_release(chunk_sink_id);
            }
            self.http_suspense_abort(rt, request_id);
            return Err(err);
        }
        let chunk_bytes = self.take_sink_bytes(chunk_sink_id)?;
        let chunk_str = std::str::from_utf8(&chunk_bytes)
            .map_err(|_| (MandrillStatus::ProtocolError, "non-UTF-8 Suspense slot chunk"))?;
        let wrapped = render_http_suspense_slot_chunk(self, rt, slot_name, chunk_str)?;
        if let Err(err) = rt.server.stream_push_chunk(request_id, &wrapped) {
            self.http_suspense_abort(rt, request_id);
            return Err(err);
        }
        let maybe_done = self.http_suspense.with(|m| {
            let sess = m
                .get_mut(&request_id)
                .ok_or((MandrillStatus::NotFound, "HTTP Suspense session not found"))?;
            sess.remaining = sess.remaining.saturating_sub(1);
            if sess.remaining == 0 {
                Ok(m.remove(&request_id))
            } else {
                Ok(None)
            }
        })?;
        if let Some(done) = maybe_done {
            if !done.suffix.as_slice().is_empty() {
                rt.server
                    .stream_push_chunk(request_id, done.suffix.as_slice())?;
            }
            rt.server.stream_finish(request_id)?;
            return Ok(true);
        }
        Ok(false)
    }

    pub fn http_suspense_abort(&self, rt: &MandrillRuntimeInner, request_id: u64) {
        let removed = self.http_suspense.with(|m| m.remove(&request_id));
        if let Some(sess) = removed {
            if let Some(cancel) = sess.cancel {
                let _ = cancel.request();
            }
            drop(sess.suffix);
            let _ = rt.server.stream_finish(request_id);
        }
    }

    // -----------------------------------------------------------------------
    // Single-Tree `ProgressivePage` & `stream_outlet()` Streaming
    // -----------------------------------------------------------------------

    pub fn progressive_begin(
        &self,
        rt: &MandrillRuntimeInner,
        request_id: u64,
        shell_sink_id: u64,
    ) -> BridgeResult<u64> {
        let (max_streams, max_chunk_bytes) = self.runtime_stream_limit();
        if let Some(limit) = max_streams {
            let active = self.progressive.with(|m| m.len());
            if active >= limit {
                return Err((MandrillStatus::NoSlot, "max_concurrent_streams reached"));
            }
        }
        let split_payload = self.take_split_sink_payload(shell_sink_id)?;
        let (prefix_store, suffix_store) = split_shell_with_effect_html(self, rt, &split_payload)?;
        rt.server.stream_begin(
            request_id,
            200,
            0,
            vec![(String::from("Cache-Control"), String::from("no-cache"))],
            String::from("text/html; charset=utf-8"),
        )?;
        if !prefix_store.as_slice().is_empty()
            && let Err(err) = rt
                .server
                .stream_push_chunk(request_id, prefix_store.as_slice())
        {
            let _ = rt.server.stream_finish(request_id);
            return Err(err);
        }
        let stream_id = self.next_id.fetch_add(1, Ordering::Relaxed);
        self.progressive.with(|m| {
            let _ = m.insert(
                stream_id,
                ProgressiveSession {
                    request_id,
                    suffix: suffix_store,
                    first_error: None,
                    max_chunk_bytes,
                },
            );
        });
        Ok(stream_id)
    }

    pub fn progressive_emit_outlet(
        &self,
        rt: &MandrillRuntimeInner,
        stream_id: u64,
        chunk_sink_id: u64,
    ) -> BridgeResult<()> {
        let (request_id, sticky, max_chunk_bytes) = self.progressive.with(|m| {
            let sess = m
                .get(&stream_id)
                .ok_or((MandrillStatus::NotFound, "Progressive stream not found"))?;
            Ok((sess.request_id, sess.first_error, sess.max_chunk_bytes))
        })?;
        if let Some(err) = sticky {
            let _ = self.sink_release(chunk_sink_id);
            return Err(err);
        }
        let chunk_bytes = match self.take_sink_bytes(chunk_sink_id) {
            Ok(b) => b,
            Err(err) => {
                self.latch_progressive_error(stream_id, err);
                return Err(err);
            }
        };
        if let Some(limit) = max_chunk_bytes
            && chunk_bytes.len() > limit
        {
            let err = (
                MandrillStatus::MemoryUnderbudget,
                "Progressive chunk exceeds max_chunk_bytes",
            );
            self.latch_progressive_error(stream_id, err);
            return Err(err);
        }
        let rendered = match self.render_progressive_chunk(rt, &chunk_bytes) {
            Ok(bytes) => bytes,
            Err(err) => {
                self.latch_progressive_error(stream_id, err);
                return Err(err);
            }
        };
        if !rendered.is_empty()
            && let Err(err) = rt.server.stream_push_chunk(request_id, &rendered)
        {
            self.latch_progressive_error(stream_id, err);
            return Err(err);
        }
        Ok(())
    }

    fn render_progressive_chunk(
        &self,
        rt: &MandrillRuntimeInner,
        chunk_bytes: &[u8],
    ) -> BridgeResult<Vec<u8>> {
        let chunk_str = std::str::from_utf8(chunk_bytes)
            .map_err(|_| (MandrillStatus::ProtocolError, "non-UTF-8 progressive outlet chunk"))?;
        let trusted = TrustedHtml::new(chunk_str).map_err(map_html_err)?;
        let node = trusted_html(trusted);
        render_node_into_runtime_or_region(self, rt, &node, chunk_bytes.len())
    }

    pub fn progressive_finish(
        &self,
        rt: &MandrillRuntimeInner,
        stream_id: u64,
    ) -> BridgeResult<()> {
        let sess = self
            .progressive
            .with(|m| m.remove(&stream_id))
            .ok_or((MandrillStatus::NotFound, "Progressive stream not found"))?;
        if let Some(err) = sess.first_error {
            let _ = rt.server.stream_finish(sess.request_id);
            return Err(err);
        }
        if !sess.suffix.as_slice().is_empty() {
            rt.server
                .stream_push_chunk(sess.request_id, sess.suffix.as_slice())?;
        }
        rt.server.stream_finish(sess.request_id)
    }

    pub fn progressive_abort(&self, rt: &MandrillRuntimeInner, stream_id: u64) {
        if let Some(sess) = self.progressive.with(|m| m.remove(&stream_id)) {
            drop(sess.suffix);
            let _ = rt.server.stream_finish(sess.request_id);
        }
    }

    fn latch_progressive_error(&self, stream_id: u64, err: (MandrillStatus, &'static str)) {
        self.progressive.with(|m| {
            if let Some(sess) = m.get_mut(&stream_id)
                && sess.first_error.is_none()
            {
                sess.first_error = Some(err);
            }
        });
    }
}
