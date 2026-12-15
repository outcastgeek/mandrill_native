//! Isolated loopback Prometheus management host (`#[cfg(feature = "prometheus")]`).
//!
//! Wraps untouched `crates/effect_server_web::management::with_prepared_prometheus_host`,
//! `LoopbackExposure`, and `PreparedMetricsOutput`, backed strictly inside the consumer's
//! dedicated `Region[WebSegment]` (`web.host_ext` + `web.prometheus_out`):
//! - Zero magic frame byte constants, zero collector-capacity heuristics, zero hardcoded
//!   body/drain/metric-name defaults.
//! - Exact execution demand from Stage 4C `prometheus_host_execution_demand` + Stage 3A
//!   `PartitionDemand` + Stage 1A `RunFrames::*cancellation_partition_bytes`.
//! - Passes `PreparedMetricsOutput` by value (zero `Arc::new(metrics_out)`).
//! - Runs startup readiness and shutdown join strictly on regional `PromControlStorage`
//!   via `SharedTokioHandle::run_effect_blocking_with_frames` (zero unframed `run_effect_blocking`).
//! - Observes both per-host cancellation and shared `tokio.cancellation` via Stage 1A
//!   `Cancellation::try_cancelled()?`.
//! - Clean teardown via `effect_drop_guard!` leaves `0` leaked bytes in `WebSegment`.

use crate::abi::{WebBoundAddr, WebPrometheusConfig, WebStatus};
use crate::demand::{
    PromHostParams, cancellation_pool_partition_demand, frame_pool_partition_demand,
    layout_envelope, oneshot_pool_partition_demand, prom_execution_partition_demand,
    prom_host_capacity,
};
use crate::memory::{REGION_WEB_HOST_EXT, REGION_WEB_PROMETHEUS_OUT};
use core::future::Future;
use core::mem::DropGuard;
use core::task::Poll;
use effect::memory::{
    Bytes, FixedIndex, FramePool, MemoryError, MetadataLock, PreparedMemory, RegionAllocator,
    RegionalOwner, RunFrames, Text,
};
use effect::{
    Cancellation, Defect, Effect, EffectConstruction, Exit, NativeContext, PanicMessageOverflow,
    PreparedCancellationPool, PreparedCleanupConfig, PreparedCleanupPool, PreparedPanicConfig,
    PreparedPanicPool, PreparedReceiver, PreparedScopedExecution, PreparedSender, effect,
    effect_drop_guard, effect_future, effect_scope, effect_sync, prepared_oneshot,
};
use effect_server::native::bytes::Bytes as NativeBytes;
use effect_server::native::http;
use effect_server::{
    BodyPolicy, BodyStatus, EffectEnvironment, HostPolicy, HttpProtocols,
    PreparedHostExecutionDemand, Reply, ServerError, ServerHost, ServerPolicy, reply, server,
};
use effect_server_web::PartitionDemand;
use effect_server_web::application::Web;
use effect_server_web::management::{
    LoopbackExposure, PreparedMetricsOutput, prometheus_host_execution_demand,
    with_prepared_prometheus_host,
};
use effect_tokio::TokioProviders;
use mojo_effect_bridge::allocator::{regional_node_layout, regional_owner_in};
use mojo_effect_bridge::tokio_runtime::SharedTokioHandle;
use std::alloc::Layout;
use std::net::{IpAddr, SocketAddr};
use std::num::NonZeroUsize;
use std::sync::{Arc, Mutex};

/// Exact recipe frames reserved inside `PromControlStorage` (1 sequential control operation).
const PROM_CONTROL_RECIPE_FRAMES: usize = 1;
/// Exact work frames reserved inside `PromControlStorage`:
/// `evaluate_frames` (`1` origin + `2` terminal) + `prepare_native` (`1` `RegionNativeStart` + `3` active `InstrumentationReservation`) + `FutureReservation` (`2`).
const PROM_CONTROL_WORK_FRAMES: usize = 9;
/// Exact non-aliasing cleanup frame count required by `RunFrames::new` in `PromControlStorage`.
const PROM_CONTROL_CLEANUP_FRAMES: usize = 1;
/// Extra recipe frames added to `prometheus_host_execution_demand`: `1` reusable `on_error` + `1` `use_host`.
const PROM_BRIDGE_EXTRA_RECIPES: usize = 2;
/// Extra work frames added to `prometheus_host_execution_demand`: `2` `FutureReservation` frames for `use_host`.
const PROM_BRIDGE_EXTRA_WORK_FRAMES: usize = 2;

/// Typed error domain for the isolated loopback Prometheus management host.
#[derive(Debug)]
pub(crate) enum PromHostError {
    /// Underlying `effect_server` listener or protocol failure.
    Server(ServerError),
    /// Regional memory admission refusal.
    Memory(MemoryError),
    /// Official `prometheus` encoder error.
    Prometheus(prometheus::Error),
}

impl core::fmt::Display for PromHostError {
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        match self {
            Self::Server(e) => write!(f, "prometheus server error: {e}"),
            Self::Memory(e) => write!(f, "prometheus memory error: {e}"),
            Self::Prometheus(e) => write!(f, "prometheus encode error: {e}"),
        }
    }
}

impl std::error::Error for PromHostError {}

/// Typed Effect environment for the isolated loopback Prometheus management host.
#[derive(EffectEnvironment)]
#[effect_environment(
    tokio = &self.runtime,
    cancellation = cancellation,
    clock(provider = effect_tokio::TokioClock, get = &self.providers.clock),
    task_spawner(provider = effect_tokio::TokioTasks, get = &self.providers.tasks),
    blocking_executor(provider = effect_tokio::TokioBlocking, get = &self.providers.blocking),
)]
struct PromHostEnv {
    runtime: tokio::runtime::Handle,
    providers: RegionalOwner<TokioProviders, RegionAllocator<'static>>,
    cancellation: Cancellation,
}

/// Zero-sized environment for sequential regional startup/shutdown control Effects.
struct PromControlEnv;

/// Validated consumer-supplied configuration for starting `WebPrometheusHost`.
#[derive(Clone, Debug)]
pub struct PromHostConfig {
    /// Validated loopback bind socket address.
    pub bind_addr: SocketAddr,
    /// Exact literal scrape route path (e.g. `"/metrics"`).
    pub scrape_path: String,
    /// Validated positive numeric capacities and drain deadline.
    pub params: PromHostParams,
}

impl PromHostConfig {
    /// Parse and strictly validate C-ABI `WebPrometheusConfig` (zero defaults or clamps).
    ///
    /// # Errors
    /// Returns `WebStatus::Invalid` for null/non-UTF-8 slices or `WebStatus::Configuration`
    /// if any capacity/timeout is zero or the socket address is malformed.
    ///
    /// # Safety
    /// `raw.bind_addr` and `raw.scrape_path` must point to readable bytes for the duration of this call.
    pub unsafe fn from_abi(raw: &WebPrometheusConfig) -> Result<Self, WebStatus> {
        // SAFETY: caller guarantees `bind_addr` slice bytes are readable.
        let addr_bytes = unsafe { raw.bind_addr.as_bytes() }.ok_or(WebStatus::Invalid)?;
        // SAFETY: caller guarantees `scrape_path` slice bytes are readable.
        let path_bytes = unsafe { raw.scrape_path.as_bytes() }.ok_or(WebStatus::Invalid)?;
        let addr_str = core::str::from_utf8(addr_bytes).map_err(|_| WebStatus::Invalid)?;
        let path_str = core::str::from_utf8(path_bytes).map_err(|_| WebStatus::Invalid)?;
        let bind_addr = addr_str
            .parse::<SocketAddr>()
            .map_err(|_| WebStatus::Configuration)?;
        let params = PromHostParams::from_prometheus_config(raw)?;
        Ok(Self {
            bind_addr,
            scrape_path: path_str.to_owned(),
            params,
        })
    }
}

/// Regional UTF-8 metric name stored inside `REGION_WEB_HOST_EXT` (zero global-heap `String`).
struct RegionalMetricName(Text<'static>);

impl RegionalMetricName {
    /// Allocate and copy `name` strictly inside `REGION_WEB_HOST_EXT`.
    fn from_region(memory: &PreparedMemory<'static>, name: &str) -> Result<Self, MemoryError> {
        let mut text = memory.text(REGION_WEB_HOST_EXT, Bytes::new(name.len()))?;
        text.try_push_str(name)?;
        Ok(Self(text))
    }

    /// Borrow the stored UTF-8 metric name.
    fn as_str(&self) -> &str {
        self.0.as_str()
    }
}

impl PartialEq for RegionalMetricName {
    fn eq(&self, other: &Self) -> bool {
        self.as_str() == other.as_str()
    }
}

impl Eq for RegionalMetricName {}

/// Bounded regional collector tables for counters, gauges, and histograms.
struct MetricCollectors {
    counters: FixedIndex<'static, RegionalMetricName, prometheus::IntCounter>,
    gauges: FixedIndex<'static, RegionalMetricName, prometheus::Gauge>,
    histograms: FixedIndex<'static, RegionalMetricName, prometheus::Histogram>,
}

impl MetricCollectors {
    /// Prepare all three bounded regional `FixedIndex` tables in `REGION_WEB_HOST_EXT`.
    fn prepare(memory: &PreparedMemory<'static>, capacity: usize) -> Result<Self, MemoryError> {
        Ok(Self {
            counters: FixedIndex::prepare(memory.allocator(REGION_WEB_HOST_EXT)?, capacity)?,
            gauges: FixedIndex::prepare(memory.allocator(REGION_WEB_HOST_EXT)?, capacity)?,
            histograms: FixedIndex::prepare(memory.allocator(REGION_WEB_HOST_EXT)?, capacity)?,
        })
    }
}

/// Single-assignment startup readiness sender slot guarded by a non-poisoning `MetadataLock`.
type ReadySlot = MetadataLock<Option<PreparedSender<Result<SocketAddr, WebStatus>>>>;

/// Owned state consumed once by the `with_prepared_prometheus_host` `use_host` callback.
struct UseHostState {
    host: ServerHost,
    ready_slot: RegionalOwner<ReadySlot, RegionAllocator<'static>>,
    stop: Cancellation,
    host_stop: Cancellation,
}

/// Wait until either per-host `stop` or shared `host_stop` cancellation fires (zero `tokio::select!`).
///
/// Registers both prepared observers upfront via Stage 1A `Cancellation::try_cancelled()?`
/// and propagates `stop.request()` when `host_stop` fires first so in-flight scrapes drain cleanly.
async fn wait_for_shutdown_signal(
    stop: &Cancellation,
    host_stop: &Cancellation,
) -> Result<(), MemoryError> {
    let mut stop_fut = core::pin::pin!(stop.try_cancelled()?);
    let mut host_stop_fut = core::pin::pin!(host_stop.try_cancelled()?);
    core::future::poll_fn(|cx| {
        if stop_fut.as_mut().poll(cx).is_ready() || host_stop_fut.as_mut().poll(cx).is_ready() {
            Poll::Ready(())
        } else {
            Poll::Pending
        }
    })
    .await;
    let _ = stop.request();
    Ok(())
}

/// Drive the Prometheus `ServerHost` lifecycle inside `use_host`: publish bound address, wait for
/// shutdown cancellation, stop accepting, and await graceful drain.
async fn run_prom_use_host(state: Option<UseHostState>) -> Exit<(), PromHostError> {
    let Some(state) = state else {
        return Exit::Die(Defect::new("prometheus use_host already consumed"));
    };
    let addr = state.host.address;
    if let Some(tx) = state.ready_slot.with(Option::take) {
        let _ = tx.send(Ok(addr));
    }
    let wait_res = wait_for_shutdown_signal(&state.stop, &state.host_stop).await;
    state.host.stop();
    state.host.drained().await;
    match wait_res {
        Ok(()) => Exit::Success(()),
        Err(err) => Exit::Fail(PromHostError::Memory(err)),
    }
}

/// Compiler-derived `(recipe_layout, [pending_layout, completion_layout])` for `run_prom_use_host`.
fn use_host_layouts() -> (Layout, [Layout; 2]) {
    fn measure<P>(_: fn(Option<UseHostState>) -> P) -> (Layout, [Layout; 2])
    where
        P: Future<Output = Exit<(), PromHostError>> + Send + 'static,
    {
        #[allow(clippy::empty_loop, clippy::needless_pass_by_value)]
        const fn witness<Fut>(_: Arc<PromHostEnv>, _: NativeContext) -> Fut
        where
            Fut: Future<Output = Exit<(), PromHostError>> + Send + 'static,
        {
            loop {}
        }
        let recipe = Layout::new::<(
            MetadataLock<Option<UseHostState>>,
            fn(MemoryError) -> PromHostError,
        )>();
        let layouts: [Layout; 2] =
            Effect::<(), PromHostError, PromHostEnv>::stored_exit_future_with_context_layouts(
                &(witness::<P> as fn(Arc<PromHostEnv>, NativeContext) -> P),
            )
            .into();
        (recipe, layouts)
    }
    measure(run_prom_use_host)
}

/// Await startup bind address from `prepared_oneshot` inside a framed regional control Effect.
async fn await_ready_future(
    rx: Option<PreparedReceiver<Result<SocketAddr, WebStatus>>>,
) -> Exit<SocketAddr, WebStatus> {
    let Some(rx) = rx else {
        return Exit::Die(Defect::new("prometheus ready receiver already consumed"));
    };
    match rx.await {
        Ok(Ok(addr)) => Exit::Success(addr),
        Ok(Err(st)) => Exit::Fail(st),
        Err(_) => Exit::Fail(WebStatus::PrometheusFailed),
    }
}

/// Await background Prometheus host task settlement inside a framed regional control Effect.
async fn join_task_future(handle: Option<tokio::task::JoinHandle<()>>) -> Exit<(), WebStatus> {
    let Some(handle) = handle else {
        return Exit::Success(());
    };
    let _ = handle.await;
    Exit::Success(())
}

/// Compiler-derived `(recipe_layout, work_layout, cleanup_layout)` for `PromControlStorage`.
fn prom_control_layouts() -> Result<(Layout, Layout, Layout), MemoryError> {
    #[allow(clippy::type_complexity)]
    fn measure_ready<P>(
        _: fn(Option<PreparedReceiver<Result<SocketAddr, WebStatus>>>) -> P,
    ) -> [Layout; 2]
    where
        P: Future<Output = Exit<SocketAddr, WebStatus>> + Send + 'static,
    {
        #[allow(clippy::empty_loop, clippy::needless_pass_by_value)]
        const fn witness<Fut>(_: Arc<PromControlEnv>, _: NativeContext) -> Fut
        where
            Fut: Future<Output = Exit<SocketAddr, WebStatus>> + Send + 'static,
        {
            loop {}
        }
        Effect::<SocketAddr, WebStatus, PromControlEnv>::stored_exit_future_with_context_layouts(
            &(witness::<P> as fn(Arc<PromControlEnv>, NativeContext) -> P),
        )
        .into()
    }
    fn measure_join<P>(_: fn(Option<tokio::task::JoinHandle<()>>) -> P) -> [Layout; 2]
    where
        P: Future<Output = Exit<(), WebStatus>> + Send + 'static,
    {
        #[allow(clippy::empty_loop, clippy::needless_pass_by_value)]
        const fn witness<Fut>(_: Arc<PromControlEnv>, _: NativeContext) -> Fut
        where
            Fut: Future<Output = Exit<(), WebStatus>> + Send + 'static,
        {
            loop {}
        }
        Effect::<(), WebStatus, PromControlEnv>::stored_exit_future_with_context_layouts(
            &(witness::<P> as fn(Arc<PromControlEnv>, NativeContext) -> P),
        )
        .into()
    }
    let [ready_p, ready_c] = measure_ready(await_ready_future);
    let [join_p, join_c] = measure_join(join_task_future);
    let recipe = layout_envelope(&[
        Layout::new::<(
            MetadataLock<Option<PreparedReceiver<Result<SocketAddr, WebStatus>>>>,
            fn(MemoryError) -> WebStatus,
        )>(),
        Layout::new::<(
            MetadataLock<Option<tokio::task::JoinHandle<()>>>,
            fn(MemoryError) -> WebStatus,
        )>(),
    ])?;
    let work = layout_envelope(&[
        ready_p,
        ready_c,
        join_p,
        join_c,
        Effect::<SocketAddr, WebStatus, PromControlEnv>::sync_execution_layout()?,
        Effect::<(), WebStatus, PromControlEnv>::sync_execution_layout()?,
    ])?;
    let cleanup = Effect::<(), WebStatus, PromControlEnv>::sync_execution_layout()?;
    Ok((recipe, work, cleanup))
}

/// Exact fresh-partition demand in `REGION_WEB_HOST_EXT` for `PromControlStorage`.
fn prom_control_partition_demand() -> Result<PartitionDemand, MemoryError> {
    let (recipe, work, cleanup) = prom_control_layouts()?;
    frame_pool_partition_demand(PROM_CONTROL_RECIPE_FRAMES, recipe, 0)?
        .checked_add(frame_pool_partition_demand(
            PROM_CONTROL_WORK_FRAMES,
            work,
            0,
        )?)?
        .checked_add(frame_pool_partition_demand(
            PROM_CONTROL_CLEANUP_FRAMES,
            cleanup,
            0,
        )?)?
        .checked_add(cancellation_pool_partition_demand(1, 0)?)
}

/// Regional sequential control storage for startup readiness and shutdown task join.
struct PromControlStorage {
    construction: EffectConstruction<PromControlEnv, WebStatus>,
    frames: RunFrames,
    env: Arc<PromControlEnv>,
    _recipes: FramePool<'static>,
}

impl PromControlStorage {
    /// Prepare regional control storage inside `REGION_WEB_HOST_EXT`.
    fn prepare(memory: &PreparedMemory<'static>) -> Result<Self, MemoryError> {
        let (recipe_layout, work_layout, cleanup_layout) = prom_control_layouts()?;
        let recipes = memory.frames(
            REGION_WEB_HOST_EXT,
            PROM_CONTROL_RECIPE_FRAMES,
            recipe_layout,
        )?;
        let construction = effect! {
            construction;
            pool: &recipes,
            on_capacity: WebStatus::from_memory,
        }?;
        let work = memory.frames(REGION_WEB_HOST_EXT, PROM_CONTROL_WORK_FRAMES, work_layout)?;
        let cleanup = memory.frames(
            REGION_WEB_HOST_EXT,
            PROM_CONTROL_CLEANUP_FRAMES,
            cleanup_layout,
        )?;
        let frames =
            RunFrames::new(work, cleanup)?.with_cancellation(memory, REGION_WEB_HOST_EXT, 1, 0)?;
        Ok(Self {
            construction,
            frames,
            env: Arc::new(PromControlEnv),
            _recipes: recipes,
        })
    }

    /// Await startup bind result on regional `RunFrames`.
    fn await_ready(
        &self,
        tokio: &SharedTokioHandle,
        rx: PreparedReceiver<Result<SocketAddr, WebStatus>>,
    ) -> Result<SocketAddr, WebStatus> {
        let frames = self.frames.try_clone().map_err(WebStatus::from_memory)?;
        let rx_slot = MetadataLock::new(Some(rx));
        let eff: Effect<SocketAddr, WebStatus, PromControlEnv> = effect_future! {
            exit_with_context;
            storage: &self.construction,
            body: move |_env: Arc<PromControlEnv>, _ctx: NativeContext| {
                await_ready_future(rx_slot.with(Option::take))
            },
        };
        match tokio.run_effect_blocking_with_frames(&eff, Arc::clone(&self.env), frames) {
            Exit::Success(addr) => Ok(addr),
            Exit::Fail(st) => Err(st),
            Exit::Die(_) | Exit::Interrupted | Exit::FinalizationFailed(_) => {
                Err(WebStatus::Defect)
            }
        }
    }

    /// Join the spawned background server task on regional `RunFrames`.
    fn join_task(&self, tokio: &SharedTokioHandle, handle: tokio::task::JoinHandle<()>) {
        let Ok(frames) = self.frames.try_clone() else {
            return;
        };
        let handle_slot = MetadataLock::new(Some(handle));
        let eff: Effect<(), WebStatus, PromControlEnv> = effect_future! {
            exit_with_context;
            storage: &self.construction,
            body: move |_env: Arc<PromControlEnv>, _ctx: NativeContext| {
                join_task_future(handle_slot.with(Option::take))
            },
        };
        let _ = tokio.run_effect_blocking_with_frames(&eff, Arc::clone(&self.env), frames);
    }
}

/// Exact `PreparedHostExecutionDemand` for the Prometheus host computed directly from
/// Stage 4C `prometheus_host_execution_demand` enveloped with our `on_error` and `use_host` layouts.
fn prom_host_exec_demand(scrapes: usize) -> Result<PreparedHostExecutionDemand, MemoryError> {
    let (host_cap, ctrl_cap) = prom_host_capacity(scrapes)?;
    let mut demand = prometheus_host_execution_demand::<
        (),
        PromHostError,
        PromHostEnv,
        fn(prometheus::Error) -> PromHostError,
    >(host_cap, ctrl_cap, 0)?;
    let web_hooks = Web::<(), PromHostError, PromHostEnv>::prepared_hook_demand()?;
    let (use_host_recipe, [use_host_pending, use_host_completion]) = use_host_layouts();
    let on_error_recipe = Layout::new::<(BodyStatus, fn(MemoryError) -> PromHostError)>();
    demand.recipe_frames = demand
        .recipe_frames
        .checked_add(PROM_BRIDGE_EXTRA_RECIPES)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    demand.work_frames = demand
        .work_frames
        .checked_add(PROM_BRIDGE_EXTRA_WORK_FRAMES)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    demand.recipe_frame_layout = layout_envelope(&[
        demand.recipe_frame_layout,
        web_hooks.recipe_frame_layout,
        use_host_recipe,
        on_error_recipe,
    ])?;
    demand.work_frame_layout = layout_envelope(&[
        demand.work_frame_layout,
        web_hooks.work_frame_layout,
        use_host_pending,
        use_host_completion,
    ])?;
    demand.cleanup_run_frame_layout =
        layout_envelope(&[demand.cleanup_run_frame_layout, demand.work_frame_layout])?;
    Ok(demand)
}

/// Exact fresh-partition demand in `REGION_WEB_HOST_EXT` for one `WebPrometheusHost`.
///
/// Accounts for `PromExecutionStorage`, `PromControlStorage`, `PreparedOneshotPool`,
/// `PreparedCancellationPool`, and bounded regional `FixedIndex` collector tables.
///
/// # Errors
/// Propagates `MemoryError` on layout or arithmetic overflow.
pub(crate) fn prom_host_ext_partition_demand(
    params: PromHostParams,
) -> Result<PartitionDemand, MemoryError> {
    let exec_demand = prom_host_exec_demand(params.max_scrapes.get())?;
    let exec_bytes = prom_execution_partition_demand::<PromHostError>(
        &exec_demand,
        Bytes::new(params.panic_message_bytes.get()),
    )?;
    let control_demand = prom_control_partition_demand()?;
    let host_cancel_listeners = exec_demand
        .cancellation_listeners_per_slot
        .checked_add(1)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let host_cancel = cancellation_pool_partition_demand(1, host_cancel_listeners)?;
    let oneshot = oneshot_pool_partition_demand::<Result<SocketAddr, WebStatus>>(1)?;
    let ready_slot = PartitionDemand::for_layout(RegionalOwner::<
        ReadySlot,
        RegionAllocator<'static>,
    >::layout())?;
    let host_node = PartitionDemand::for_layout(regional_node_layout::<WebPrometheusHost>())?;

    let cap = params.collector_capacity.get();
    let counter_idx = Layout::array::<(RegionalMetricName, prometheus::IntCounter)>(cap)
        .map_err(|_| MemoryError::InvalidLayout)?;
    let gauge_idx = Layout::array::<(RegionalMetricName, prometheus::Gauge)>(cap)
        .map_err(|_| MemoryError::InvalidLayout)?;
    let hist_idx = Layout::array::<(RegionalMetricName, prometheus::Histogram)>(cap)
        .map_err(|_| MemoryError::InvalidLayout)?;
    let name_buf = Layout::array::<u8>(params.max_metric_name_bytes.get())
        .map_err(|_| MemoryError::InvalidLayout)?;
    let total_name_slots = cap.checked_mul(3).ok_or(MemoryError::ArithmeticOverflow)?;
    let collectors = PartitionDemand::for_layout(counter_idx)?
        .checked_add(PartitionDemand::for_layout(gauge_idx)?)?
        .checked_add(PartitionDemand::for_layout(hist_idx)?)?
        .checked_add(PartitionDemand::for_repeated_layout(
            name_buf,
            total_name_slots,
        )?)?;

    exec_bytes
        .checked_add(control_demand)?
        .checked_add(host_cancel)?
        .checked_add(oneshot)?
        .checked_add(ready_slot)?
        .checked_add(host_node)?
        .checked_add(collectors)
}

/// Prepared Effect scope/frame storage for the isolated loopback Prometheus host inside `web.host_ext`.
struct PromExecutionStorage {
    construction: EffectConstruction<PromHostEnv, PromHostError>,
    execution: PreparedScopedExecution<PromHostError>,
    frames: RunFrames,
    cancellation_listeners_per_slot: usize,
    _recipes: FramePool<'static>,
    _scopes: effect::PreparedScopePool<PromHostError>,
}

impl PromExecutionStorage {
    /// Prepare every regional execution pool strictly from `prom_host_exec_demand`.
    fn prepare(
        memory: &PreparedMemory<'static>,
        params: PromHostParams,
    ) -> Result<Self, MemoryError> {
        let demand = prom_host_exec_demand(params.max_scrapes.get())?;
        let recipes = memory.frames(
            REGION_WEB_HOST_EXT,
            demand.recipe_frames,
            demand.recipe_frame_layout,
        )?;
        let construction = effect! {
            construction;
            pool: &recipes,
            on_capacity: PromHostError::Memory,
        }?;
        let work_frames = memory.frames(
            REGION_WEB_HOST_EXT,
            demand.work_frames,
            demand.work_frame_layout,
        )?;
        let cleanup_run_frames = memory.frames(
            REGION_WEB_HOST_EXT,
            demand.cleanup_run_frames,
            demand.cleanup_run_frame_layout,
        )?;
        let parent_groups = NonZeroUsize::new(demand.child_cancellation_groups)
            .ok_or(MemoryError::InvalidLayout)?;
        let links_per_parent = NonZeroUsize::new(demand.child_cancellation_links_per_group)
            .ok_or(MemoryError::InvalidLayout)?;
        let frames = RunFrames::new(work_frames, cleanup_run_frames)?
            .with_cancellation(
                memory,
                REGION_WEB_HOST_EXT,
                demand.detached_cancellation_slots,
                demand.cancellation_listeners_per_slot,
            )?
            .with_child_cancellation_groups(
                memory,
                REGION_WEB_HOST_EXT,
                demand.child_cancellation_nodes,
                demand.cancellation_listeners_per_slot,
                parent_groups,
                links_per_parent,
            )?;
        let panic_pool = PreparedPanicPool::prepare(
            memory,
            REGION_WEB_HOST_EXT,
            PreparedPanicConfig {
                slots: demand.panic_slots,
                bytes_per_message: Bytes::new(params.panic_message_bytes.get()),
                overflow: PanicMessageOverflow::Utf8Prefix,
            },
        )?;
        let callbacks = memory.frames(
            REGION_WEB_HOST_EXT,
            demand.scope_callback_frames,
            demand.scope_callback_frame_layout,
        )?;
        let cleanup_pool = PreparedCleanupPool::<PromHostError>::prepare_with_return_listeners(
            memory,
            REGION_WEB_HOST_EXT,
            demand.cleanup_buffers,
            demand.cleanup_entries_per_buffer,
            demand.cleanup_return_listeners,
        )?;
        let cleanup_frames = memory.frames_with_return_listeners(
            REGION_WEB_HOST_EXT,
            demand.cleanup_buffers,
            demand.cleanup_frame_layout,
            demand.cleanup_return_listeners,
        )?;
        let scope_cleanup = PreparedCleanupConfig::new(cleanup_pool, cleanup_frames);
        let scopes = effect_scope! {
            prepare_pool;
            memory: memory,
            metadata: REGION_WEB_HOST_EXT,
            scopes: demand.scopes,
            limits: demand.scope_limits,
            panic_diagnostics: panic_pool,
            callbacks: callbacks,
            cleanup: scope_cleanup,
        }?;
        let execution = effect_scope! {
            prepare_execution;
            scopes: &scopes,
            frames: &frames,
        }?;
        let host_cancel_listeners = demand
            .cancellation_listeners_per_slot
            .checked_add(1)
            .ok_or(MemoryError::ArithmeticOverflow)?;
        Ok(Self {
            construction,
            execution,
            frames,
            cancellation_listeners_per_slot: host_cancel_listeners,
            _recipes: recipes,
            _scopes: scopes,
        })
    }
}

/// Build the framed `ServerPolicy` for the isolated Prometheus host using explicit consumer bounds.
fn build_prom_server_policy(
    storage: &EffectConstruction<PromHostEnv, PromHostError>,
    params: PromHostParams,
) -> Result<ServerPolicy<PromHostError, PromHostEnv>, WebStatus> {
    let body_policy = BodyPolicy {
        frames: params.body_frames,
        chunk_bytes: params.body_chunk_bytes,
    };
    let host_policy = HostPolicy {
        drain: params.host_drain_timeout,
    };
    let unavailable_status =
        BodyStatus::new(http::StatusCode::SERVICE_UNAVAILABLE).map_err(|_| WebStatus::Defect)?;
    let error_recipe: Effect<Reply<PromHostError, PromHostEnv>, PromHostError, PromHostEnv> = effect_sync! {
        storage: storage,
        body: move || {
            let source = reply! {
                bytes(
                    NativeBytes::from_static(b"metrics unavailable"),
                    http::HeaderValue::from_static("text/plain; charset=utf-8"),
                )
            };
            reply! {
                status(unavailable_status);
                header(
                    http::header::CACHE_CONTROL,
                    http::HeaderValue::from_static("no-store"),
                );
                source(source);
            }
        },
    };
    let on_error_storage = storage.try_clone().map_err(WebStatus::from_memory)?;
    Ok(server! {
        policy;
        body_policy: body_policy,
        host_policy: host_policy,
        native_error: PromHostError::Server,
        on_error: move |_err: PromHostError| match error_recipe.try_clone_recipe() {
            Ok(eff) => eff,
            Err(err) => Effect::construction_refused(&on_error_storage, err),
        },
    })
}

/// Owned Prometheus host task, control frames, and cancellation state guarded by `effect_drop_guard!`.
struct PromHostLifecycle {
    cancellation: Cancellation,
    tokio: SharedTokioHandle,
    control: PromControlStorage,
    task: MetadataLock<Option<tokio::task::JoinHandle<()>>>,
}

impl PromHostLifecycle {
    /// Request shutdown and join the background host task on regional `PromControlStorage`.
    fn stop_blocking(&self) {
        let _ = self.cancellation.request();
        if let Some(handle) = self.task.with(Option::take) {
            self.control.join_task(&self.tokio, handle);
        }
    }
}

/// Drop-guard callback stopping and joining `PromHostLifecycle`.
#[allow(clippy::needless_pass_by_value)]
fn stop_prom_lifecycle(lifecycle: PromHostLifecycle) {
    lifecycle.stop_blocking();
}

/// Live isolated loopback Prometheus management host.
///
/// Field drop order ensures `lifecycle` (`effect_drop_guard!`) stops and joins the background
/// server task — releasing `PreparedMetricsOutput`, `PromExecutionStorage`, `PromControlStorage`,
/// and `cancellation` — BEFORE `collectors` and `memory` drop, leaving `0` leaked bytes.
pub struct WebPrometheusHost {
    lifecycle: DropGuard<PromHostLifecycle, fn(PromHostLifecycle)>,
    registry: prometheus::Registry,
    collectors: Mutex<MetricCollectors>,
    max_metric_name_bytes: usize,
    bound_addr: SocketAddr,
    // Keep `PreparedMemory` alive until after `lifecycle` and `collectors` drop.
    memory: Arc<PreparedMemory<'static>>,
}

/// Project a `SocketAddr` into C-ABI `WebBoundAddr`.
fn socket_addr_to_abi(addr: SocketAddr) -> WebBoundAddr {
    match addr.ip() {
        IpAddr::V4(v4) => {
            let [a, b, c, d] = v4.octets();
            let ip_bytes = [a, b, c, d, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0];
            WebBoundAddr {
                ip_bytes,
                port: addr.port(),
                is_ipv6: 0,
                pad0: 0,
            }
        }
        IpAddr::V6(v6) => WebBoundAddr {
            ip_bytes: v6.octets(),
            port: addr.port(),
            is_ipv6: 1,
            pad0: 0,
        },
    }
}

/// Spawn the background Prometheus host task and return its `JoinHandle`.
fn spawn_prom_host_task(
    tokio: &SharedTokioHandle,
    exec_storage: PromExecutionStorage,
    host_effect: Effect<(), PromHostError, PromHostEnv>,
    env: Arc<PromHostEnv>,
    ready_slot: RegionalOwner<ReadySlot, RegionAllocator<'static>>,
) -> Result<tokio::task::JoinHandle<()>, WebStatus> {
    let run_frames = exec_storage
        .frames
        .try_clone()
        .map_err(WebStatus::from_memory)?;
    Ok(tokio.runtime.spawn(async move {
        // Keep `exec_storage` alive strictly inside the task until `host_effect` completes.
        let _keep_storage = exec_storage;
        let exit = effect! {
            run_with_frames;
            program: host_effect,
            environment: env,
            frames: run_frames,
        }
        .await;
        if let Some(tx) = ready_slot.with(Option::take) {
            let status = match exit {
                Exit::Success(()) => WebStatus::PrometheusFailed,
                Exit::Fail(PromHostError::Memory(m)) => WebStatus::from_memory(m),
                Exit::Fail(PromHostError::Server(_) | PromHostError::Prometheus(_)) => {
                    WebStatus::PrometheusFailed
                }
                Exit::Die(_) | Exit::Interrupted | Exit::FinalizationFailed(_) => WebStatus::Defect,
            };
            let _ = tx.send(Err(status));
        }
    }))
}

/// Regional startup handles prepared before assembling `with_prepared_prometheus_host`.
struct PromStartHandles {
    ready_slot: RegionalOwner<ReadySlot, RegionAllocator<'static>>,
    ready_for_use: RegionalOwner<ReadySlot, RegionAllocator<'static>>,
    ready_rx: PreparedReceiver<Result<SocketAddr, WebStatus>>,
    cancellation: Cancellation,
    cancel_wait: Cancellation,
    host_cancel: Cancellation,
    env: Arc<PromHostEnv>,
}

/// Prepare regional oneshot, per-host cancellation, and `PromHostEnv` inside `REGION_WEB_HOST_EXT`.
fn prepare_prom_start_handles(
    memory: &PreparedMemory<'static>,
    tokio: &SharedTokioHandle,
    host_cancel_listeners: usize,
) -> Result<PromStartHandles, WebStatus> {
    let (ready_tx, ready_rx) =
        prepared_oneshot::<Result<SocketAddr, WebStatus>>(memory, REGION_WEB_HOST_EXT)
            .map_err(WebStatus::from_memory)?;
    let ready_slot = regional_owner_in(
        MetadataLock::new(Some(ready_tx)),
        memory
            .allocator(REGION_WEB_HOST_EXT)
            .map_err(WebStatus::from_memory)?,
    )
    .map_err(WebStatus::from_memory)?;
    let ready_for_use = ready_slot.try_clone().map_err(WebStatus::from_memory)?;
    let cancel_pool =
        PreparedCancellationPool::prepare(memory, REGION_WEB_HOST_EXT, 1, host_cancel_listeners)
            .map_err(WebStatus::from_memory)?;
    let cancellation = cancel_pool.reserve().map_err(WebStatus::from_memory)?;
    let cancel_wait = cancellation.try_clone().map_err(WebStatus::from_memory)?;
    let host_cancel = tokio
        .cancellation
        .try_clone()
        .map_err(WebStatus::from_memory)?;
    let env = Arc::new(PromHostEnv {
        runtime: tokio.runtime.handle().clone(),
        providers: tokio
            .providers
            .try_clone()
            .map_err(WebStatus::from_memory)?,
        cancellation: cancellation.try_clone().map_err(WebStatus::from_memory)?,
    });
    Ok(PromStartHandles {
        ready_slot,
        ready_for_use,
        ready_rx,
        cancellation,
        cancel_wait,
        host_cancel,
        env,
    })
}

impl WebPrometheusHost {
    /// Start an isolated loopback Prometheus scrape host backed by `memory` (`WebSegment`).
    ///
    /// # Errors
    /// Returns `WebStatus::Configuration` for non-loopback addresses or invalid scrape paths,
    /// `WebStatus::Memory*` if `web.host_ext` or `web.prometheus_out` lacks capacity, or
    /// `WebStatus::PrometheusFailed` if binding fails.
    pub fn start(
        memory: Arc<PreparedMemory<'static>>,
        tokio: SharedTokioHandle,
        config: &PromHostConfig,
    ) -> Result<Self, WebStatus> {
        let exposure =
            LoopbackExposure::new(config.bind_addr).map_err(|_| WebStatus::Configuration)?;
        let params = config.params;
        let metrics_out = PreparedMetricsOutput::<PromHostError>::prepare(
            &memory,
            REGION_WEB_PROMETHEUS_OUT,
            params.max_scrapes.get(),
            Bytes::new(params.max_output_bytes.get()),
            PromHostError::Memory as fn(MemoryError) -> PromHostError,
        )
        .map_err(WebStatus::from_memory)?;
        let exec_storage =
            PromExecutionStorage::prepare(&memory, params).map_err(WebStatus::from_memory)?;
        let control = PromControlStorage::prepare(&memory).map_err(WebStatus::from_memory)?;
        let collectors = MetricCollectors::prepare(&memory, params.collector_capacity.get())
            .map_err(WebStatus::from_memory)?;
        let registry = prometheus::Registry::new();
        let policy = build_prom_server_policy(&exec_storage.construction, params)?;
        let host_cancel_listeners = exec_storage
            .cancellation_listeners_per_slot
            .checked_add(1)
            .ok_or(WebStatus::MemoryBudget)?;
        let handles = prepare_prom_start_handles(&memory, &tokio, host_cancel_listeners)?;
        let use_host_storage = exec_storage
            .construction
            .try_clone()
            .map_err(WebStatus::from_memory)?;
        let ready_for_use = handles.ready_for_use;
        let cancel_wait = handles.cancel_wait;
        let host_cancel = handles.host_cancel;

        let host_effect: Effect<(), PromHostError, PromHostEnv> = with_prepared_prometheus_host(
            &exec_storage.construction,
            &exec_storage.execution,
            policy,
            exposure,
            HttpProtocols::Http1,
            &config.scrape_path,
            (registry.clone(), params.max_output_bytes, metrics_out),
            PromHostError::Prometheus,
            move |host: ServerHost| {
                let state = match (
                    ready_for_use.try_clone(),
                    cancel_wait.try_clone(),
                    host_cancel.try_clone(),
                ) {
                    (Ok(ready), Ok(stop), Ok(host_stop)) => Some(UseHostState {
                        host,
                        ready_slot: ready,
                        stop,
                        host_stop,
                    }),
                    (Err(err), _, _) | (_, Err(err), _) | (_, _, Err(err)) => {
                        return Effect::construction_refused(&use_host_storage, err);
                    }
                };
                let slot = MetadataLock::new(state);
                effect_future! {
                    exit_with_context;
                    storage: &use_host_storage,
                    body: move |_env: Arc<PromHostEnv>, _ctx: NativeContext| {
                        run_prom_use_host(slot.with(Option::take))
                    },
                }
            },
        )
        .map_err(|_| WebStatus::Configuration)?;

        let task_handle = spawn_prom_host_task(
            &tokio,
            exec_storage,
            host_effect,
            handles.env,
            handles.ready_slot,
        )?;
        let lifecycle = effect_drop_guard! {
            value: PromHostLifecycle {
                cancellation: handles.cancellation,
                tokio,
                control,
                task: MetadataLock::new(Some(task_handle)),
            },
            cleanup: stop_prom_lifecycle as fn(PromHostLifecycle),
        };
        let bound_addr = lifecycle
            .control
            .await_ready(&lifecycle.tokio, handles.ready_rx)?;
        Ok(Self {
            lifecycle,
            registry,
            collectors: Mutex::new(collectors),
            max_metric_name_bytes: params.max_metric_name_bytes.get(),
            bound_addr,
            memory,
        })
    }

    /// Return the actual bound loopback socket address.
    #[must_use]
    pub const fn bound_addr(&self) -> SocketAddr {
        self.bound_addr
    }

    /// Project the bound loopback address into C-ABI `WebBoundAddr`.
    #[must_use]
    pub fn bound_addr_abi(&self) -> WebBoundAddr {
        socket_addr_to_abi(self.bound_addr)
    }

    /// Validate metric name/help and enforce consumer's explicit `max_metric_name_bytes` ceiling.
    fn validate_metric_name(&self, name: &str, help: &str) -> Result<(), WebStatus> {
        if name.is_empty() || help.is_empty() {
            return Err(WebStatus::Invalid);
        }
        if name.len() > self.max_metric_name_bytes {
            return Err(WebStatus::MemoryTooLarge);
        }
        Ok(())
    }

    /// Acquire the collector table mutex without panicking on poison.
    fn lock_collectors(&self) -> std::sync::MutexGuard<'_, MetricCollectors> {
        match self.collectors.lock() {
            Ok(guard) => guard,
            Err(poison) => poison.into_inner(),
        }
    }

    /// Increment (registering on first use) an integer counter on the isolated registry.
    ///
    /// # Errors
    /// Returns `WebStatus::Invalid` for empty name/help, `WebStatus::MemoryTooLarge` if `name`
    /// exceeds `max_metric_name_bytes`, `WebStatus::PrometheusFailed` on registration error, or
    /// `WebStatus::MemoryNoSlot` / `WebStatus::MemoryBudget` if the bounded regional table is full.
    pub fn inc_counter(&self, name: &str, help: &str, delta: u64) -> Result<(), WebStatus> {
        self.validate_metric_name(name, help)?;
        let mut guard = self.lock_collectors();
        if let Some((_, counter)) = guard
            .counters
            .entries()
            .iter()
            .find(|(k, _)| k.as_str() == name)
        {
            counter.inc_by(delta);
            return Ok(());
        }
        if guard.counters.len() >= guard.counters.capacity() {
            return Err(WebStatus::MemoryNoSlot);
        }
        let key =
            RegionalMetricName::from_region(&self.memory, name).map_err(WebStatus::from_memory)?;
        let counter =
            prometheus::IntCounter::new(name, help).map_err(|_| WebStatus::PrometheusFailed)?;
        self.registry
            .register(Box::new(counter.clone()))
            .map_err(|_| WebStatus::PrometheusFailed)?;
        counter.inc_by(delta);
        guard
            .counters
            .insert(key, counter)
            .map_err(|_| WebStatus::MemoryNoSlot)?;
        Ok(())
    }

    /// Set (registering on first use) a floating-point gauge on the isolated registry.
    ///
    /// # Errors
    /// Returns `WebStatus::Invalid` for empty name/help, `WebStatus::MemoryTooLarge` if `name`
    /// exceeds `max_metric_name_bytes`, `WebStatus::PrometheusFailed` on registration error, or
    /// `WebStatus::MemoryNoSlot` / `WebStatus::MemoryBudget` if the bounded regional table is full.
    pub fn set_gauge(&self, name: &str, help: &str, value: f64) -> Result<(), WebStatus> {
        self.validate_metric_name(name, help)?;
        let mut guard = self.lock_collectors();
        if let Some((_, gauge)) = guard
            .gauges
            .entries()
            .iter()
            .find(|(k, _)| k.as_str() == name)
        {
            gauge.set(value);
            return Ok(());
        }
        if guard.gauges.len() >= guard.gauges.capacity() {
            return Err(WebStatus::MemoryNoSlot);
        }
        let key =
            RegionalMetricName::from_region(&self.memory, name).map_err(WebStatus::from_memory)?;
        let gauge = prometheus::Gauge::new(name, help).map_err(|_| WebStatus::PrometheusFailed)?;
        self.registry
            .register(Box::new(gauge.clone()))
            .map_err(|_| WebStatus::PrometheusFailed)?;
        gauge.set(value);
        guard
            .gauges
            .insert(key, gauge)
            .map_err(|_| WebStatus::MemoryNoSlot)?;
        Ok(())
    }

    /// Observe (registering on first use) a floating-point histogram sample on the isolated registry.
    ///
    /// # Errors
    /// Returns `WebStatus::Invalid` for empty name/help, `WebStatus::MemoryTooLarge` if `name`
    /// exceeds `max_metric_name_bytes`, `WebStatus::PrometheusFailed` on registration error, or
    /// `WebStatus::MemoryNoSlot` / `WebStatus::MemoryBudget` if the bounded regional table is full.
    pub fn observe_histogram(&self, name: &str, help: &str, value: f64) -> Result<(), WebStatus> {
        self.validate_metric_name(name, help)?;
        let mut guard = self.lock_collectors();
        if let Some((_, hist)) = guard
            .histograms
            .entries()
            .iter()
            .find(|(k, _)| k.as_str() == name)
        {
            hist.observe(value);
            return Ok(());
        }
        if guard.histograms.len() >= guard.histograms.capacity() {
            return Err(WebStatus::MemoryNoSlot);
        }
        let key =
            RegionalMetricName::from_region(&self.memory, name).map_err(WebStatus::from_memory)?;
        let opts = prometheus::HistogramOpts::new(name, help);
        let hist =
            prometheus::Histogram::with_opts(opts).map_err(|_| WebStatus::PrometheusFailed)?;
        self.registry
            .register(Box::new(hist.clone()))
            .map_err(|_| WebStatus::PrometheusFailed)?;
        hist.observe(value);
        guard
            .histograms
            .insert(key, hist)
            .map_err(|_| WebStatus::MemoryNoSlot)?;
        Ok(())
    }

    /// Request graceful shutdown and join the loopback Prometheus server task (idempotent).
    pub fn stop_blocking(&self) {
        self.lifecycle.stop_blocking();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use effect::memory::{MemoryPlan, MemoryPolicy, Partition};
    use std::time::Duration;

    #[test]
    fn test_prometheus_shutdown_signal_observes_host_cancellation()
    -> Result<(), Box<dyn std::error::Error>> {
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()?;
        let cancel_demand = cancellation_pool_partition_demand(4, 2)?;
        let probe = [Partition {
            id: REGION_WEB_HOST_EXT,
            capacity: Bytes::new(0),
        }];
        let ctrl_layout = MemoryPlan::new(Bytes::new(0), &probe)?
            .metadata(REGION_WEB_HOST_EXT)?
            .control_layout_in::<std::alloc::Global>()?;
        let align = if cancel_demand.alignment > ctrl_layout.align() {
            cancel_demand.alignment
        } else {
            ctrl_layout.align()
        };
        let ctrl_padded = Layout::from_size_align(ctrl_layout.size(), align)?
            .pad_to_align()
            .size();
        let raw_total = ctrl_padded
            .checked_add(cancel_demand.bytes.get())
            .ok_or(MemoryError::ArithmeticOverflow)?;
        let total = Bytes::new(
            Layout::from_size_align(raw_total, align)?
                .pad_to_align()
                .size(),
        );
        let partitions = [Partition {
            id: REGION_WEB_HOST_EXT,
            capacity: total,
        }];
        let mem = effect::memory! {
            plan;
            total: total,
            partitions: &partitions,
            metadata: REGION_WEB_HOST_EXT,
            policy: MemoryPolicy::BoundedAllocation,
        }?
        .alignment(align)?
        .prepare_in(std::alloc::Global)?;
        let pool = PreparedCancellationPool::prepare(&mem, REGION_WEB_HOST_EXT, 4, 2)?;
        let timeout = Duration::from_secs(2);

        // 1. Cancelling `host_stop` (`tokio.cancellation`) wakes the waiter and propagates `stop`.
        {
            let stop = pool.reserve()?;
            let host_stop = pool.reserve()?;
            let local_wait = stop.try_clone()?;
            let runtime_wait = host_stop.try_clone()?;
            rt.block_on(async move {
                let handle = tokio::spawn(async move {
                    wait_for_shutdown_signal(&local_wait, &runtime_wait).await
                });
                tokio::task::yield_now().await;
                assert!(!stop.is_requested());
                let _ = host_stop.request();
                tokio::time::timeout(timeout, handle).await???;
                assert!(stop.is_requested());
                Ok::<(), Box<dyn std::error::Error>>(())
            })?;
        }

        // 2. Cancelling `stop` wakes the waiter without cancelling `host_stop`.
        {
            let stop = pool.reserve()?;
            let host_stop = pool.reserve()?;
            let local_wait = stop.try_clone()?;
            let runtime_wait = host_stop.try_clone()?;
            rt.block_on(async move {
                let handle = tokio::spawn(async move {
                    wait_for_shutdown_signal(&local_wait, &runtime_wait).await
                });
                tokio::task::yield_now().await;
                let _ = stop.request();
                tokio::time::timeout(timeout, handle).await???;
                assert!(!host_stop.is_requested());
                Ok::<(), Box<dyn std::error::Error>>(())
            })?;
        }
        Ok(())
    }
}
