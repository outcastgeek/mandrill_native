//! Regional `effect_html::runtime::HtmlRuntime`, out-of-order HTML5 DSD Suspense V1/V2,
//! HTTP-streamed DSD Suspense (`Cache-Control: no-cache`), and single-tree `stream_outlet()`
//! `ProgressivePage` split rendering inside `REGION_HTML`.
//!
//! Upstream `crates/effect_html` visibility & const-generic boundaries (zero edits to `crates/effect*`):
//! - `effect_html::suspense::SuspenseBoundarySpec::run_and_offer` (`crates/effect_html/src/suspense.rs:262`)
//!   is private (`fn`), and `SuspensePage<Page, E, R, const N: usize>` (`suspense.rs:272`) +
//!   `suspense` / `suspense_with_error` (`suspense.rs:477,609`) only produce opaque
//!   `effect_server::Reply<E, R>` (whose `body` field in `crates/effect_server/src/reply.rs:808` is private).
//! - `effect_html::runtime::SuspenseLane` (`crates/effect_html/src/runtime.rs:401`) has private `queue`
//!   and no `pub fn rearm_quiescent`; `SuspenseLaneLease` (`runtime.rs:408`), `SuspenseLaneLease::queue`
//!   (`runtime.rs:415`), `SuspenseLaneLease::reset_after_scope` (`runtime.rs:421`), and
//!   `HtmlRuntime::{checkout_suspense_lane, construction, execution, timeout_construction, timeout_execution}`
//!   (`runtime.rs:679-704`) are all `pub(crate)`.
//! - `effect_html::stream::ProgressiveStep::execute` (`crates/effect_html/src/stream.rs:265`) is private,
//!   and `ProgressivePage<Prefix, E, R, const N: usize>` (`stream.rs:272`) requires compile-time `const N` +
//!   `Prefix: HtmlNode + Send + Sync + 'static` and only returns opaque `effect_server::Reply<E, R>` via
//!   `stream` / `stream_with_error` (`stream.rs:296,324`).
//!   Therefore this bridge delegates directly to all public `effect_html` surfaces (`HtmlRuntime::prepare`,
//!   `chunk_pool()`, `render_split_into_pooled_leases`, `measure_split_html`, `shadow_root`, `HtmlSink`, `html!`).

use super::{HtmlState, RegionalStr, checkout_html_temp_buffer, map_html_err};
use crate::abi::{MandrillEvent, MandrillEventKind, MandrillStatus};
use crate::event_ring::{EventRing, InFlightMeta};
use crate::ffi::{BridgeResult, RegionalVec, map_memory_status};
use crate::http_helpers::OtelTelemetryFrames;
use crate::html_abi::{
    MANDRILL_HTML_SLOT_FLAG_ERR_FALLBACK, MANDRILL_HTML_SLOT_FLAG_NONE,
    MANDRILL_HTML_SLOT_FLAG_TIMEOUT_FALLBACK, MandrillHtmlRuntimeConfig,
    MandrillHtmlSlotFaultKind, MandrillHtmlSuspenseConfig, MandrillShadowRootMode,
};
use crate::memory::REGION_HTML;
use crate::runtime::{MandrillRuntimeEnv, MandrillRuntimeInner, OpEnv};
use crate::tokio_ops::{
    await_prepared_sleep_cancellable, await_with_prepared_timeout, map_clock_err,
};
use effect::memory::{Buffer, BufferView, Bytes as MemBytes, FramePool, MemoryError, MetadataLock};
use effect::{
    Cancellation, Effect, EffectEnvironment, Exit, LogLevel, PreparedCleanupPool,
    PreparedScopeClose, effect, effect_future, effect_map, effect_try_future,
};
use effect_tracing::SinkFieldValue;
use effect_html::effect_render::{measure_split_html, render_split_into_pooled_leases};
use effect_html::elements::{HtmlNode, ShadowRootMode};
use effect_html::error::HtmlError;
use effect_html::html;
use effect_html::runtime::{HasHtmlRuntime, HtmlRuntime, HtmlRuntimeConfig, HtmlRuntimeDemand};
use effect_html::sink::{HtmlSink, TrustedHtml};
use effect_html::tags::shadow_root;
use effect_server::partition_demand::layout_envelope;
use effect_tokio::{PreparedTokioSleep, TokioClock, TokioTasks};
use std::alloc::Layout;
use std::num::NonZeroUsize;
use std::sync::Arc;
use std::sync::atomic::Ordering;
use std::time::{Duration, Instant};

const HTML_STREAM_CONTENT_TYPE: &str = "text/html; charset=utf-8";
const HTML_NO_CACHE_HEADER: (&str, &str) = ("Cache-Control", "no-cache");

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

trait HasMandrillEnv: Send + Sync + 'static {
    fn runtime_env(&self) -> &Arc<MandrillRuntimeEnv>;

    fn on_slot_start(&self) {}
}

impl HasMandrillEnv for OpEnv {
    fn runtime_env(&self) -> &Arc<MandrillRuntimeEnv> {
        &self.inner
    }
}

impl HasMandrillEnv for HtmlExecEnv {
    fn runtime_env(&self) -> &Arc<MandrillRuntimeEnv> {
        &self.inner
    }

    fn on_slot_start(&self) {
        let _ = self.html_runtime().chunk_pool_usage();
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

/// Regional storage for rendered HTML slices and retained Suspense/Progressive closing suffixes.
pub enum RegionalHtmlBytes {
    Pooled(BufferView<'static>),
    Regional(Buffer<'static>),
}

impl RegionalHtmlBytes {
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
    pub name: RegionalStr,
    pub body: RegionalStr,
    pub trusted: bool,
}

pub struct SuspenseSession {
    pub config: SuspenseConfig,
    pub cancel: Option<Cancellation>,
    pub submitted: usize,
    pub slot_capacity: usize,
    pub slots: RegionalVec<SettledSuspenseSlot>,
    pub fatal_status: Option<(MandrillStatus, &'static str)>,
    pub cached_html: Option<RegionalHtmlBytes>,
}

pub struct HttpSuspenseSession {
    pub suffix: RegionalHtmlBytes,
    pub remaining: u32,
    pub cancel: Option<Cancellation>,
}

pub struct ProgressiveSession {
    pub request_id: u64,
    pub suffix: RegionalHtmlBytes,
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

#[derive(Clone, Copy)]
struct SlotEventMeta {
    stream_id: u64,
    op_id: u64,
    slot_index: u32,
    trace_hi: u64,
    trace_lo: u64,
}

struct SlotV2TaskArgs {
    meta: SlotEventMeta,
    fault_kind: MandrillHtmlSlotFaultKind,
    delay_ms: u64,
    effective_timeout_ms: u64,
    slot_name: RegionalStr,
    ok_markup: RegionalStr,
    err_markup: RegionalStr,
    timeout_markup: RegionalStr,
}

struct SlotBodyNode<'a> {
    body: &'a str,
    trusted: bool,
}

impl HtmlNode for SlotBodyNode<'_> {
    fn render_into(&self, sink: &mut HtmlSink<'_>) {
        if self.trusted {
            match TrustedHtml::new(self.body) {
                Ok(t) => html! { @trusted(t) }.render_into(sink),
                Err(err) => sink.record_error(err),
            }
        } else {
            html! { (self.body) }.render_into(sink);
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

fn validate_trusted_markup(markup: &str) -> BridgeResult<()> {
    let trusted = TrustedHtml::new(markup).map_err(map_html_err)?;
    let _ = effect_html::measure(html! { @trusted(trusted) }, MemBytes::new(markup.len()))
        .map_err(map_html_err)?;
    Ok(())
}

fn start_html_stream_with_prefix(
    rt: &MandrillRuntimeInner,
    request_id: u64,
    prefix: &[u8],
) -> BridgeResult<()> {
    rt.server.stream_begin(
        request_id,
        200,
        0,
        vec![(
            HTML_NO_CACHE_HEADER.0.to_owned(),
            HTML_NO_CACHE_HEADER.1.to_owned(),
        )],
        HTML_STREAM_CONTENT_TYPE.to_owned(),
    )?;
    if !prefix.is_empty()
        && let Err(err) = rt.server.stream_push_chunk(request_id, prefix)
    {
        let _ = rt.server.stream_finish(request_id);
        return Err(err);
    }
    Ok(())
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
        return Err((MandrillStatus::SubsystemDisabled, "html partition disabled"));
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
) -> BridgeResult<RegionalHtmlBytes> {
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
                    Ok(RegionalHtmlBytes::Pooled(BufferView::new(lease.share())))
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
    Ok(RegionalHtmlBytes::Regional(buf))
}

fn render_dsd_suspense_document(
    state: &HtmlState,
    rt: &MandrillRuntimeInner,
    cfg: &SuspenseConfig,
    slots: &[SettledSuspenseSlot],
) -> BridgeResult<RegionalHtmlBytes> {
    let est: usize = slots
        .iter()
        .map(|s| s.name.len() * 2 + s.body.len() * 2 + 128)
        .sum::<usize>()
        .saturating_add(512);
    let shadow = shadow_root(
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
) -> BridgeResult<RegionalHtmlBytes> {
    let trusted = TrustedHtml::new(chunk_markup).map_err(map_html_err)?;
    let est = chunk_markup
        .len()
        .saturating_add(slot_name.len())
        .saturating_add(128);
    let node = html! {
        div slot=(slot_name) { @trusted(trusted) }
    };
    render_node_into_runtime_or_region(state, rt, &node, est)
}

fn store_suffix_in_region(
    state: &HtmlState,
    rt: &MandrillRuntimeInner,
    suffix_bytes: &[u8],
) -> BridgeResult<RegionalHtmlBytes> {
    let pooled = state.live_runtime.with(|slot| {
        slot.as_ref().map(|live| {
            let max_suffix = live.config.max_suffix_bytes.get();
            if suffix_bytes.len() > max_suffix {
                return Err(HtmlError::budget_exceeded(suffix_bytes.len(), max_suffix));
            }
            let mut lease = live.runtime.chunk_pool().try_checkout()?;
            lease.clear();
            lease.extend_from_slice(suffix_bytes)?;
            Ok(RegionalHtmlBytes::Pooled(BufferView::new(lease.share())))
        })
    });
    if let Some(res) = pooled {
        return res.map_err(map_html_err);
    }
    let mut buf = checkout_html_temp_buffer(rt, suffix_bytes.len())?;
    buf.extend_from_slice(suffix_bytes)
        .map_err(|e| (map_memory_status(e), "REGION_HTML suffix buffer overflow"))?;
    Ok(RegionalHtmlBytes::Regional(buf))
}

fn split_shell_with_effect_html(
    state: &HtmlState,
    rt: &MandrillRuntimeInner,
    prefix: &[u8],
    suffix: &[u8],
) -> BridgeResult<(RegionalHtmlBytes, RegionalHtmlBytes)> {
    let prefix_str = std::str::from_utf8(prefix)
        .map_err(|_| (MandrillStatus::ProtocolError, "non-UTF-8 progressive prefix"))?;
    let suffix_str = std::str::from_utf8(suffix)
        .map_err(|_| (MandrillStatus::ProtocolError, "non-UTF-8 progressive suffix"))?;
    let prefix_t = TrustedHtml::new(prefix_str).map_err(map_html_err)?;
    let suffix_t = TrustedHtml::new(suffix_str).map_err(map_html_err)?;
    let split_node = html! {
        @trusted(prefix_t)
        @outlet
        @trusted(suffix_t)
    };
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
            .map(|s| {
                (
                    RegionalHtmlBytes::Pooled(s.prefix),
                    RegionalHtmlBytes::Pooled(s.suffix),
                )
            })
        })
    });
    if let Some(res) = pooled {
        return res.map_err(map_html_err);
    }
    let max_prefix = MemBytes::new(prefix.len().max(1));
    let max_suffix = MemBytes::new(suffix.len().max(1));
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
        RegionalHtmlBytes::Regional(prefix_buf),
        RegionalHtmlBytes::Regional(suffix_buf),
    ))
}

#[derive(Clone, Copy)]
enum SlotWaitStatus {
    Ready,
    TimedOut,
    Fatal(MandrillStatus, &'static str),
}

enum SlotV2Outcome {
    Settled {
        name: RegionalStr,
        body: RegionalStr,
        trusted: bool,
        event_flags: u32,
    },
    Fatal(MandrillStatus, &'static str),
}

fn slot_v1_delay_effect(
    sleep_res: Option<PreparedTokioSleep>,
) -> Effect<(), MandrillStatus, OpEnv> {
    effect_try_future! {
        once;
        body: move |cancel: Cancellation| async move {
            if let Some(sleep) = sleep_res {
                let st = await_prepared_sleep_cancellable(sleep, &cancel).await;
                if st != MandrillStatus::Ok {
                    return Err(st);
                }
            }
            Ok(())
        },
    }
}

fn slot_v2_delay_effect<R: HasMandrillEnv>(
    delay_ms: u64,
    effective_timeout_ms: u64,
) -> Effect<SlotWaitStatus, MandrillStatus, R> {
    effect_future! {
        with_env;
        body: move |env: Arc<R>, cancel: Cancellation| async move {
            env.on_slot_start();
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
            let clock = &env.runtime_env().prepared_clock;
            let Ok(sleep) = clock.reserve_sleep(Duration::from_millis(delay_ms)) else {
                return SlotWaitStatus::Fatal(
                    MandrillStatus::NoSlot,
                    "Suspense timer slot exhausted",
                );
            };
            if effective_timeout_ms == 0 {
                let st = await_prepared_sleep_cancellable(sleep, &race_cancel).await;
                return if st == MandrillStatus::Ok {
                    SlotWaitStatus::Ready
                } else {
                    SlotWaitStatus::Fatal(st, "Suspense slot interrupted")
                };
            }
            let Ok(timeout_sleep) =
                clock.reserve_sleep(Duration::from_millis(effective_timeout_ms))
            else {
                return SlotWaitStatus::Fatal(
                    MandrillStatus::NoSlot,
                    "Suspense timer slot exhausted",
                );
            };
            match await_with_prepared_timeout(sleep, timeout_sleep, race_cancel).await {
                Ok(Ok(_)) => {
                    if cancel.is_requested() {
                        SlotWaitStatus::Fatal(MandrillStatus::Cancelled, "Suspense slot cancelled")
                    } else {
                        SlotWaitStatus::Ready
                    }
                }
                Ok(Err(err)) => {
                    SlotWaitStatus::Fatal(map_clock_err(&err), "Suspense slot interrupted")
                }
                Err(st) => {
                    if st == MandrillStatus::Timeout {
                        SlotWaitStatus::TimedOut
                    } else {
                        SlotWaitStatus::Fatal(st, "Suspense slot interrupted")
                    }
                }
            }
        },
    }
}

fn resolve_slot_v2_outcome(args: SlotV2TaskArgs, wait: SlotWaitStatus) -> SlotV2Outcome {
    match wait {
        SlotWaitStatus::Ready => {}
        SlotWaitStatus::TimedOut => {
            return SlotV2Outcome::Settled {
                name: args.slot_name,
                body: args.timeout_markup,
                trusted: true,
                event_flags: MANDRILL_HTML_SLOT_FLAG_TIMEOUT_FALLBACK,
            };
        }
        SlotWaitStatus::Fatal(st, msg) => return SlotV2Outcome::Fatal(st, msg),
    }
    match args.fault_kind {
        MandrillHtmlSlotFaultKind::Ok => SlotV2Outcome::Settled {
            name: args.slot_name,
            body: args.ok_markup,
            trusted: true,
            event_flags: MANDRILL_HTML_SLOT_FLAG_NONE,
        },
        MandrillHtmlSlotFaultKind::ExpectedError => SlotV2Outcome::Settled {
            name: args.slot_name,
            body: args.err_markup,
            trusted: true,
            event_flags: MANDRILL_HTML_SLOT_FLAG_ERR_FALLBACK,
        },
        MandrillHtmlSlotFaultKind::Timeout => SlotV2Outcome::Settled {
            name: args.slot_name,
            body: args.timeout_markup,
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

fn build_slot_v2_effect<R: HasMandrillEnv>(
    args: SlotV2TaskArgs,
) -> Effect<SlotV2Outcome, MandrillStatus, R> {
    let delay_eff = slot_v2_delay_effect::<R>(args.delay_ms, args.effective_timeout_ms);
    let owned = MetadataLock::new(Some(args));
    effect_map! {
        program: delay_eff,
        map: move |wait| {
            owned.with(Option::take).map_or(
                SlotV2Outcome::Fatal(MandrillStatus::InternalDefect, "Suspense slot consumed"),
                |task_args| resolve_slot_v2_outcome(task_args, wait),
            )
        },
    }
}

fn map_slot_v2_exit(
    outcome: Result<Exit<SlotV2Outcome, MandrillStatus>, MemoryError>,
) -> SlotV2Outcome {
    match outcome {
        Ok(Exit::Success(res)) => res,
        Ok(Exit::Fail(st)) => SlotV2Outcome::Fatal(st, "Suspense slot failed"),
        Ok(Exit::Interrupted) => {
            SlotV2Outcome::Fatal(MandrillStatus::Cancelled, "Suspense slot cancelled")
        }
        Ok(Exit::Die(_) | Exit::FinalizationFailed(_)) => {
            SlotV2Outcome::Fatal(MandrillStatus::InternalDefect, "Suspense slot defect")
        }
        Err(mem) => SlotV2Outcome::Fatal(map_memory_status(mem), "Suspense run frames refused"),
    }
}

fn abort_suspense_session_fatal(
    html_state: &HtmlState,
    stream_id: u64,
    status: MandrillStatus,
    msg: &'static str,
) {
    let cancel_to_fire = html_state
        .suspense
        .get_mut_with(&stream_id, |sess| {
            if sess.fatal_status.is_none() {
                sess.fatal_status = Some((status, msg));
            }
            sess.slots.clear_and_release();
            sess.cached_html = None;
            sess.cancel.as_ref().and_then(|c| c.try_clone().ok())
        })
        .flatten();
    if let Some(cancel) = cancel_to_fire {
        let _ = cancel.request();
    }
}

fn slot_ready_event(
    meta: SlotEventMeta,
    status: MandrillStatus,
    flags: u32,
) -> MandrillEvent {
    MandrillEvent {
        kind: MandrillEventKind::HtmlSuspenseSlotReady as u32,
        status: status.as_i32(),
        op_id: meta.op_id,
        resource_id: meta.stream_id,
        aux_id: u64::from(meta.slot_index),
        flags,
        trace_id_hi: meta.trace_hi,
        trace_id_lo: meta.trace_lo,
        ..MandrillEvent::empty()
    }
}

fn push_settled_slot(
    html_state: &HtmlState,
    stream_id: u64,
    slot: SettledSuspenseSlot,
    skip_if_fatal: bool,
) -> BridgeResult<()> {
    let alloc = html_state.html_alloc()?;
    html_state
        .suspense
        .get_mut_with(&stream_id, |sess| {
            if skip_if_fatal && sess.fatal_status.is_some() {
                return Ok(());
            }
            sess.slots.push_in(
                alloc,
                sess.slot_capacity,
                slot,
                "Suspense settled slot table full",
            )
        })
        .unwrap_or(Ok(()))
}

fn apply_slot_v1_exit(
    html_state: &HtmlState,
    meta: SlotEventMeta,
    name: RegionalStr,
    body: RegionalStr,
    outcome: &Result<Exit<(), MandrillStatus>, MemoryError>,
) -> MandrillEvent {
    let status = match outcome {
        Ok(Exit::Success(())) => {
            let slot = SettledSuspenseSlot {
                name,
                body,
                trusted: false,
            };
            match push_settled_slot(html_state, meta.stream_id, slot, false) {
                Ok(()) => MandrillStatus::Ok,
                Err((st, _)) => st,
            }
        }
        Ok(Exit::Fail(st)) => *st,
        Ok(Exit::Interrupted) => MandrillStatus::Cancelled,
        Ok(Exit::Die(_) | Exit::FinalizationFailed(_)) => MandrillStatus::InternalDefect,
        Err(mem) => map_memory_status(*mem),
    };
    slot_ready_event(meta, status, MANDRILL_HTML_SLOT_FLAG_NONE)
}

fn emit_suspense_v2_telemetry(
    html_state: &HtmlState,
    slot_name: &str,
    budget_ms: u64,
    dur_ms: f64,
    outcome: &SlotV2Outcome,
) {
    match outcome {
        SlotV2Outcome::Settled { event_flags, .. } => {
            if *event_flags == MANDRILL_HTML_SLOT_FLAG_TIMEOUT_FALLBACK {
                let budget_i64 = i64::try_from(budget_ms).unwrap_or(i64::MAX);
                html_state.env.otel_emit_borrowed(
                    LogLevel::Warn,
                    "effect_html::suspense",
                    "html.suspense.timeout",
                    &[
                        ("slot", SinkFieldValue::Str(slot_name)),
                        ("budget_ms", SinkFieldValue::I64(budget_i64)),
                        ("dur_ms", SinkFieldValue::F64(dur_ms)),
                        ("fallback_emitted", SinkFieldValue::Bool(true)),
                    ],
                );
                OtelTelemetryFrames::record_counter(
                    &html_state.env,
                    "html_suspense_outcomes_total",
                    1,
                    &[("outcome", "timeout")],
                );
            } else if *event_flags == MANDRILL_HTML_SLOT_FLAG_ERR_FALLBACK {
                html_state.env.otel_emit_borrowed(
                    LogLevel::Error,
                    "effect_html::suspense",
                    "html.suspense.slot_failed",
                    &[
                        ("slot", SinkFieldValue::Str(slot_name)),
                        ("err_class", SinkFieldValue::Str("expected_error")),
                    ],
                );
                OtelTelemetryFrames::record_counter(
                    &html_state.env,
                    "html_suspense_outcomes_total",
                    1,
                    &[("outcome", "error_fallback")],
                );
            } else {
                OtelTelemetryFrames::record_counter(
                    &html_state.env,
                    "html_suspense_outcomes_total",
                    1,
                    &[("outcome", "ok")],
                );
            }
        }
        SlotV2Outcome::Fatal(st, _) => {
            let err_class = if matches!(*st, MandrillStatus::Cancelled) {
                "cancelled"
            } else if matches!(*st, MandrillStatus::MemoryUnderbudget | MandrillStatus::NoSlot) {
                "memory"
            } else if matches!(*st, MandrillStatus::Timeout) {
                "timeout"
            } else {
                "defect"
            };
            html_state.env.otel_emit_borrowed(
                LogLevel::Error,
                "effect_html::suspense",
                "html.suspense.slot_failed",
                &[
                    ("slot", SinkFieldValue::Str(slot_name)),
                    ("err_class", SinkFieldValue::Str(err_class)),
                ],
            );
            OtelTelemetryFrames::record_counter(
                &html_state.env,
                "html_suspense_outcomes_total",
                1,
                &[("outcome", "failed")],
            );
        }
    }
}

fn emit_shell_flushed_telemetry(html_state: &HtmlState, bytes: usize, cap: usize, dur_ms: f64) {
    let bytes_i64 = i64::try_from(bytes).unwrap_or(i64::MAX);
    let cap_i64 = i64::try_from(cap).unwrap_or(i64::MAX);
    html_state.env.otel_emit_borrowed(
        LogLevel::Debug,
        "effect_html::stream",
        "html.stream.shell_flushed",
        &[
            ("bytes", SinkFieldValue::I64(bytes_i64)),
            ("cap", SinkFieldValue::I64(cap_i64)),
            ("dur_ms", SinkFieldValue::F64(dur_ms)),
        ],
    );
}

fn apply_slot_v2_state(
    html_state: &HtmlState,
    meta: SlotEventMeta,
    slot_name: &str,
    budget_ms: u64,
    dur_ms: f64,
    outcome: SlotV2Outcome,
) -> MandrillEvent {
    emit_suspense_v2_telemetry(html_state, slot_name, budget_ms, dur_ms, &outcome);
    let (status, flags) = match outcome {
        SlotV2Outcome::Settled {
            name,
            body,
            trusted,
            event_flags,
        } => {
            let slot = SettledSuspenseSlot {
                name,
                body,
                trusted,
            };
            match push_settled_slot(html_state, meta.stream_id, slot, true) {
                Ok(()) => (MandrillStatus::Ok, event_flags),
                Err((st, msg)) => {
                    abort_suspense_session_fatal(html_state, meta.stream_id, st, msg);
                    (st, MANDRILL_HTML_SLOT_FLAG_NONE)
                }
            }
        }
        SlotV2Outcome::Fatal(st, msg) => {
            abort_suspense_session_fatal(html_state, meta.stream_id, st, msg);
            (st, MANDRILL_HTML_SLOT_FLAG_NONE)
        }
    };
    slot_ready_event(meta, status, flags)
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
        if let Some(limit) = max_conc
            && self.http_suspense.len() >= limit
        {
            return Err((MandrillStatus::NoSlot, "max_concurrent_suspense reached"));
        }
        let prefix_str = std::str::from_utf8(prefix)
            .map_err(|_| (MandrillStatus::ProtocolError, "non-UTF-8 Suspense prefix"))?;
        let suffix_str = std::str::from_utf8(suffix)
            .map_err(|_| (MandrillStatus::ProtocolError, "non-UTF-8 Suspense suffix"))?;
        let prefix_t = TrustedHtml::new(prefix_str).map_err(map_html_err)?;
        let suffix_t = TrustedHtml::new(suffix_str).map_err(map_html_err)?;
        let (max_prefix, max_suffix) = self.live_runtime.with(|slot| {
            slot.as_ref().map_or_else(
                || (MemBytes::new(prefix.len()), MemBytes::new(suffix.len())),
                |live| {
                    (
                        MemBytes::new(live.config.max_prefix_bytes.get()),
                        MemBytes::new(live.config.max_suffix_bytes.get()),
                    )
                },
            )
        });
        let split_node = html! {
            @trusted(prefix_t)
            @outlet
            @trusted(suffix_t)
        };
        let _ = measure_split_html(&split_node, max_prefix, max_suffix).map_err(map_html_err)?;
        Ok(())
    }

    // -----------------------------------------------------------------------
    // Out-of-Order HTML5 DSD Suspense V1 & V2
    // -----------------------------------------------------------------------

    fn insert_suspense_session(
        &self,
        max_conc: Option<usize>,
        config: SuspenseConfig,
        cancel: Option<Cancellation>,
    ) -> BridgeResult<u64> {
        let alloc = self.html_alloc()?;
        if let Some(limit) = max_conc
            && self.suspense.len() >= limit
        {
            return Err((MandrillStatus::NoSlot, "max_concurrent_suspense reached"));
        }
        let slot_capacity = config
            .max_boundaries
            .unwrap_or_else(|| self.env.handle_capacity());
        let id = self.next_id.fetch_add(1, Ordering::Relaxed);
        let _ = self.suspense.insert_in(
            alloc,
            self.env.handle_capacity(),
            id,
            SuspenseSession {
                config,
                cancel,
                submitted: 0,
                slot_capacity,
                slots: RegionalVec::new(),
                fatal_status: None,
                cached_html: None,
            },
            "Suspense session handle table full",
        )?;
        Ok(id)
    }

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
        let max_b = if cap > 0 { Some(cap) } else { max_bounds };
        self.insert_suspense_session(max_conc, SuspenseConfig::open_default(max_b), None)
    }

    pub fn suspense_begin_v2(&self, raw_cfg: &MandrillHtmlSuspenseConfig) -> BridgeResult<u64> {
        let _ = self.html_alloc()?;
        let (max_conc, max_bounds) = self.runtime_suspense_limits();
        let cfg = SuspenseConfig::from_abi(raw_cfg, max_bounds)?;
        if let Some(limit) = max_conc
            && self.suspense.len() >= limit
        {
            return Err((MandrillStatus::NoSlot, "max_concurrent_suspense reached"));
        }
        let cancel = self
            .env
            .op_cancel_pool
            .reserve()
            .map_err(|e| (map_memory_status(e), "Suspense cancellation pool exhausted"))?;
        self.insert_suspense_session(max_conc, cfg, Some(cancel))
    }

    pub fn suspense_submit_slot(
        self: &Arc<Self>,
        req: &SuspenseSlotSubmit<'_>,
    ) -> BridgeResult<()> {
        if req.slot_name.is_empty() {
            return Err((MandrillStatus::InvalidArg, "empty Suspense slot_name"));
        }
        if !self.suspense.contains_key(&req.stream_id) {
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
        let cancel = self
            .env
            .cancellation
            .try_clone()
            .map_err(|e| (map_memory_status(e), "Cancellation clone refused"))?;
        let (trace_hi, trace_lo, span_id) = crate::otel::call_trace_triplet();
        let meta = SlotEventMeta {
            stream_id: req.stream_id,
            op_id: req.op_id,
            slot_index: req.slot_index,
            trace_hi,
            trace_lo,
        };
        let delay_eff = slot_v1_delay_effect(sleep_res);
        let html_state = Arc::clone(self);
        let runner_env = Arc::clone(&self.env);
        let alloc = self.html_alloc()?;
        let name = RegionalStr::from_str(alloc, req.slot_name)?;
        let body = RegionalStr::from_str(alloc, req.body_text)?;
        self.env.spawn_tracked_async_op_with_trace(
            InFlightMeta {
                op_id: req.op_id,
                subsystem: "html",
                label: "suspense_slot",
                resource_id: req.stream_id,
                trace_id_hi: trace_hi,
                trace_id_lo: trace_lo,
                span_id,
            },
            async move {
                let outcome = runner_env.run_cancellable_framed(cancel, delay_eff).await;
                let event = apply_slot_v1_exit(&html_state, meta, name, body, &outcome);
                let _ = runner_env.run_framed(EventRing::push_effect(event)).await;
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
        validate_trusted_markup(req.ok_markup)?;
        validate_trusted_markup(req.err_markup)?;
        validate_trusted_markup(req.timeout_markup)?;
        let (session_timeout_ms, session_cancel) = self
            .suspense
            .get_mut_with(&req.stream_id, |sess| {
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
            })
            .ok_or((MandrillStatus::NotFound, "Suspense stream not found"))??;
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
        let (trace_hi, trace_lo, span_id) = crate::otel::call_trace_triplet();
        let alloc = self.html_alloc()?;
        let args = SlotV2TaskArgs {
            meta: SlotEventMeta {
                stream_id: req.stream_id,
                op_id: req.op_id,
                slot_index: req.slot_index,
                trace_hi,
                trace_lo,
            },
            fault_kind: req.fault_kind,
            delay_ms: req.delay_ms,
            effective_timeout_ms,
            slot_name: RegionalStr::from_str(alloc, req.slot_name)?,
            ok_markup: RegionalStr::from_str(alloc, req.ok_markup)?,
            err_markup: RegionalStr::from_str(alloc, req.err_markup)?,
            timeout_markup: RegionalStr::from_str(alloc, req.timeout_markup)?,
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
        let runner_env = Arc::clone(&self.env);
        let event_meta = args.meta;
        let slot_label = args.slot_name.as_str().to_owned();
        let budget_ms = args.effective_timeout_ms;
        let inflight = InFlightMeta {
            op_id: event_meta.op_id,
            subsystem: "html",
            label: "suspense_slot_v2",
            resource_id: event_meta.stream_id,
            trace_id_hi: event_meta.trace_hi,
            trace_id_lo: event_meta.trace_lo,
            span_id,
        };
        if let Some(exec_env) = exec_env_opt {
            let frames = self
                .env
                .run_frames
                .try_clone()
                .map_err(|e| (map_memory_status(e), "RunFrames clone refused"))?;
            let prog = build_slot_v2_effect::<HtmlExecEnv>(args);
            self.env.spawn_tracked_async_op_with_trace(inflight, async move {
                let started = Instant::now();
                let exit = effect! {
                    run_cancellable_with_frames;
                    program: prog,
                    environment: exec_env,
                    frames: frames,
                }
                .await;
                let dur_ms = started.elapsed().as_secs_f64() * 1000.0;
                let event = apply_slot_v2_state(
                    &html_state,
                    event_meta,
                    &slot_label,
                    budget_ms,
                    dur_ms,
                    map_slot_v2_exit(Ok(exit)),
                );
                let _ = runner_env.run_framed(EventRing::push_effect(event)).await;
            })
        } else {
            let prog = build_slot_v2_effect::<OpEnv>(args);
            self.env.spawn_tracked_async_op_with_trace(inflight, async move {
                let started = Instant::now();
                let outcome = runner_env.run_cancellable_framed(slot_cancel, prog).await;
                let dur_ms = started.elapsed().as_secs_f64() * 1000.0;
                let event = apply_slot_v2_state(
                    &html_state,
                    event_meta,
                    &slot_label,
                    budget_ms,
                    dur_ms,
                    map_slot_v2_exit(outcome),
                );
                let _ = runner_env.run_framed(EventRing::push_effect(event)).await;
            })
        }
    }

    pub fn suspense_abort(&self, stream_id: u64) {
        if let Some(sess) = self.suspense.remove(&stream_id) {
            if let Some(cancel) = sess.cancel {
                let _ = cancel.request();
            }
            sess.slots.clear_and_release();
            drop(sess.cached_html);
        }
    }

    /// Render settled DSD Suspense slots via `effect_html::html!` + `shadow_root` directly into
    /// caller output callback (two-phase, zero intermediate heap `Vec<u8>`).
    pub fn suspense_finish_write(
        &self,
        rt: &MandrillRuntimeInner,
        stream_id: u64,
        out_cap: usize,
        write: impl FnOnce(&[u8]) -> Result<(), MandrillStatus>,
    ) -> BridgeResult<()> {
        enum FinishOutcome {
            Fatal((MandrillStatus, &'static str)),
            Ready(Result<(), MandrillStatus>, bool),
        }
        let mut write_opt = Some(write);
        let outcome = self
            .suspense
            .get_mut_with(&stream_id, |sess| {
                if let Some(err) = sess.fatal_status {
                    return Ok(FinishOutcome::Fatal(err));
                }
                if sess.cached_html.is_none() {
                    let rendered = sess.slots.with_slice(|slots| {
                        render_dsd_suspense_document(self, rt, &sess.config, slots)
                    })?;
                    sess.cached_html = Some(rendered);
                }
                let slice = sess
                    .cached_html
                    .as_ref()
                    .map_or(&[][..], RegionalHtmlBytes::as_slice);
                let fits = out_cap >= slice.len();
                let res = write_opt
                    .take()
                    .map_or(Err(MandrillStatus::InternalDefect), |f| f(slice));
                Ok(FinishOutcome::Ready(res, fits))
            })
            .ok_or((MandrillStatus::NotFound, "Suspense stream not found"))??;
        match outcome {
            FinishOutcome::Fatal(err) => {
                let _ = self.suspense.remove(&stream_id);
                Err(err)
            }
            FinishOutcome::Ready(write_res, fits) => {
                if fits && write_res.is_ok() {
                    let _ = self.suspense.remove(&stream_id);
                }
                if matches!(write_res, Err(MandrillStatus::InvalidArg)) {
                    return Err((MandrillStatus::InvalidArg, "Suspense output write failed"));
                }
                if !fits {
                    return Err((MandrillStatus::MemoryUnderbudget, "Suspense output underbudget"));
                }
                write_res.map_err(|st| (st, "Suspense output write failed"))
            }
        }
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
        let started = Instant::now();
        let alloc = self.html_alloc()?;
        let prefix_sink = self.take_sink(prefix_sink_id)?;
        let suffix_sink = self.take_sink(suffix_sink_id)?;
        let prefix = prefix_sink.as_bytes();
        let prefix_len = prefix.len();
        let prefix_cap = prefix_sink.max_bytes.get();
        let suffix = suffix_sink.as_bytes();
        self.validate_http_suspense_precommit(boundary_count, raw_cfg, prefix, suffix)?;
        let stored_suffix = store_suffix_in_region(self, rt, suffix)?;
        drop(suffix_sink);
        let cancel = self.env.op_cancel_pool.reserve().ok();
        start_html_stream_with_prefix(rt, request_id, prefix)?;
        drop(prefix_sink);
        emit_shell_flushed_telemetry(self, prefix_len, prefix_cap, started.elapsed().as_secs_f64() * 1000.0);
        if boundary_count == 0 {
            if !stored_suffix.as_slice().is_empty() {
                rt.server
                    .stream_push_chunk(request_id, stored_suffix.as_slice())?;
            }
            rt.server.stream_finish(request_id)?;
            return Ok(());
        }
        if let Err(err) = self.http_suspense.insert_in(
            alloc,
            self.env.handle_capacity(),
            request_id,
            HttpSuspenseSession {
                suffix: stored_suffix,
                remaining: boundary_count,
                cancel,
            },
            "HTTP Suspense session handle table full",
        ) {
            let _ = rt.server.stream_finish(request_id);
            return Err(err);
        }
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
        let chunk_sink = self.take_sink(chunk_sink_id)?;
        let chunk_str = std::str::from_utf8(chunk_sink.as_bytes())
            .map_err(|_| (MandrillStatus::ProtocolError, "non-UTF-8 Suspense slot chunk"))?;
        let wrapped = render_http_suspense_slot_chunk(self, rt, slot_name, chunk_str)?;
        drop(chunk_sink);
        if let Err(err) = rt.server.stream_push_chunk(request_id, wrapped.as_slice()) {
            self.http_suspense_abort(rt, request_id);
            return Err(err);
        }
        drop(wrapped);
        let is_last = self
            .http_suspense
            .get_mut_with(&request_id, |sess| {
                sess.remaining = sess.remaining.saturating_sub(1);
                sess.remaining == 0
            })
            .ok_or((MandrillStatus::NotFound, "HTTP Suspense session not found"))?;
        if is_last && let Some(done) = self.http_suspense.remove(&request_id) {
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
        if let Some(sess) = self.http_suspense.remove(&request_id) {
            if let Some(cancel) = sess.cancel {
                let _ = cancel.request();
            }
            drop(sess.suffix);
            let _ = rt.server.stream_finish(request_id);
            rt.server.drain_synthetic_request(request_id);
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
        let alloc = self.html_alloc()?;
        let (max_streams, max_chunk_bytes) = self.runtime_stream_limit();
        if let Some(limit) = max_streams
            && self.progressive.len() >= limit
        {
            return Err((MandrillStatus::NoSlot, "max_concurrent_streams reached"));
        }
        let started = Instant::now();
        let (shell_sink, outlet_offset) = self.take_split_sink(shell_sink_id)?;
        let shell_cap = shell_sink.max_bytes.get();
        let slice = shell_sink.as_bytes();
        let prefix = slice
            .get(..outlet_offset)
            .ok_or((MandrillStatus::InternalDefect, "split outlet prefix out of bounds"))?;
        let suffix = slice
            .get(outlet_offset..)
            .ok_or((MandrillStatus::InternalDefect, "split outlet suffix out of bounds"))?;
        let (prefix_store, suffix_store) = split_shell_with_effect_html(self, rt, prefix, suffix)?;
        let prefix_len = prefix_store.as_slice().len();
        drop(shell_sink);
        start_html_stream_with_prefix(rt, request_id, prefix_store.as_slice())?;
        drop(prefix_store);
        emit_shell_flushed_telemetry(self, prefix_len, shell_cap, started.elapsed().as_secs_f64() * 1000.0);
        let stream_id = self.next_id.fetch_add(1, Ordering::Relaxed);
        if let Err(err) = self.progressive.insert_in(
            alloc,
            self.env.handle_capacity(),
            stream_id,
            ProgressiveSession {
                request_id,
                suffix: suffix_store,
                first_error: None,
                max_chunk_bytes,
            },
            "Progressive stream handle table full",
        ) {
            let _ = rt.server.stream_finish(request_id);
            return Err(err);
        }
        Ok(stream_id)
    }

    pub fn progressive_emit_outlet(
        &self,
        rt: &MandrillRuntimeInner,
        stream_id: u64,
        chunk_sink_id: u64,
    ) -> BridgeResult<()> {
        let (request_id, sticky, max_chunk_bytes) = self
            .progressive
            .get_with(&stream_id, |sess| {
                (sess.request_id, sess.first_error, sess.max_chunk_bytes)
            })
            .ok_or((MandrillStatus::NotFound, "Progressive stream not found"))?;
        if let Some(err) = sticky {
            let _ = self.sink_release(chunk_sink_id);
            return Err(err);
        }
        let chunk_sink = match self.take_sink(chunk_sink_id) {
            Ok(s) => s,
            Err(err) => {
                self.latch_progressive_error(stream_id, err);
                return Err(err);
            }
        };
        let chunk_bytes = chunk_sink.as_bytes();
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
        let rendered = match self.render_progressive_chunk(rt, chunk_bytes) {
            Ok(bytes) => bytes,
            Err(err) => {
                self.latch_progressive_error(stream_id, err);
                return Err(err);
            }
        };
        drop(chunk_sink);
        if !rendered.as_slice().is_empty()
            && let Err(err) = rt.server.stream_push_chunk(request_id, rendered.as_slice())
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
    ) -> BridgeResult<RegionalHtmlBytes> {
        let chunk_str = std::str::from_utf8(chunk_bytes)
            .map_err(|_| (MandrillStatus::ProtocolError, "non-UTF-8 progressive outlet chunk"))?;
        let trusted = TrustedHtml::new(chunk_str).map_err(map_html_err)?;
        let node = html! { @trusted(trusted) };
        render_node_into_runtime_or_region(self, rt, &node, chunk_bytes.len())
    }

    pub fn progressive_finish(
        &self,
        rt: &MandrillRuntimeInner,
        stream_id: u64,
    ) -> BridgeResult<()> {
        let sess = self
            .progressive
            .remove(&stream_id)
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
        if let Some(sess) = self.progressive.remove(&stream_id) {
            drop(sess.suffix);
            let _ = rt.server.stream_finish(sess.request_id);
            rt.server.drain_synthetic_request(sess.request_id);
        }
    }

    fn latch_progressive_error(&self, stream_id: u64, err: (MandrillStatus, &'static str)) {
        let _ = self.progressive.get_mut_with(&stream_id, |sess| {
            if sess.first_error.is_none() {
                sess.first_error = Some(err);
            }
        });
    }
}
