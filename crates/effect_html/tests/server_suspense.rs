//! Live `effect_server` HTTP/1.1 integration tests for concurrent out-of-order HTML5 DSD Suspense
//! via compact `html! { ... @shadow(open) { ... } @boundary ... }` + `effect_html::suspense(...)`
//! backed by ONE startup-prepared `HtmlRuntime` with reusable `SuspenseLane` (`rearm_quiescent`).
//!
//! Proves over real loopback HTTP using `hyper` + `effect! { sleep; ... }` (`HasClock`):
//! 1. Out-of-order DSD arrival: fast boundary (`kpi`) arrives on the wire BEFORE slow sibling (`orders`)
//!    while closing bottom tags (`</div></body></html>`) stay open until all boundaries settle.
//! 2. Fault isolation: expected `SlotErr` invokes `err(...) =>` and `HasClock` deadline expiry invokes
//!    `timeout =>`, while healthy siblings still stream cleanly in the same HTTP 200 response.
//! 3. Reusable `SuspenseLane` (`max_concurrent_suspense == 1`): sequential requests reuse the SAME
//!    lane via `PreparedQueue::rearm_quiescent()` with 0 leaked lanes or buffers.
//! 4. Pre-commit refusal BEFORE HTTP 200 on unsafe prefix URL or exceeding `max_boundaries_per_suspense`.
//! 5. Deterministic mid-flight client disconnect: dropping the `hyper` stream mid-flight cancels
//!    in-flight boundary fibers, rearms the single lane cleanly, and a subsequent request succeeds
//!    with `suspense_lane_usage().active == 0` and `chunk_pool_usage().active == 0`.

#![cfg(feature = "server")]

mod common;

use effect::memory::{
    Bytes, Memory, MemoryPlan, MemoryPolicy, Partition, RegionId, RunFrames,
};
use effect::{
    AdmissionCapacity, DiagnosticCapacity, DiagnosticOverflow, Diagnostics, Effect,
    EffectConstruction, Exit, PreparedCleanupConfig, PreparedCleanupPool, PreparedScopeLimits,
    effect, effect_fail, effect_from_result, effect_on_interrupt, effect_scope, effect_sync,
    effect_try_future, effect_try_sync, service,
};
use effect_html::{
    HasHtmlRuntime, HtmlError, HtmlRuntime, HtmlRuntimeConfig, HtmlRuntimeDemand, html,
    suspense as html_suspense,
};
use effect_server::{
    BodyPolicy, Endpoint, HostPolicy, HttpProtocols, HttpStatus, Reply, Request, ServerError,
    ServerPolicy, endpoint, reply, router, routes, server,
};
use effect_tokio::{TokioBlocking, TokioClock, TokioProviders, TokioTasks};
use http::StatusCode;
use std::alloc::Layout;
use std::error::Error;
use std::fmt;
use std::net::{Ipv4Addr, SocketAddr};
use std::num::NonZeroUsize;
use std::sync::Arc;
use std::time::Duration;
use tokio::sync::Notify;

#[derive(Debug)]
enum AppError {
    Html(HtmlError),
    Http(ServerError),
    Test(String),
}

impl From<HtmlError> for AppError {
    fn from(err: HtmlError) -> Self {
        Self::Html(err)
    }
}

impl From<ServerError> for AppError {
    fn from(err: ServerError) -> Self {
        Self::Http(err)
    }
}

impl fmt::Display for AppError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Html(err) => write!(f, "html: {err}"),
            Self::Http(err) => write!(f, "http: {err}"),
            Self::Test(msg) => write!(f, "test: {msg}"),
        }
    }
}

impl Error for AppError {}

#[derive(Debug, Clone)]
struct SlotError(&'static str);

fn nz(n: usize) -> Result<NonZeroUsize, Box<dyn Error>> {
    NonZeroUsize::new(n).ok_or_else(|| "expected non-zero usize".into())
}

#[derive(effect::EffectEnvironment)]
#[effect_environment(
    tokio = &self.tokio_handle,
    server_error(error = AppError, map = AppError::Http),
    cancellation = &self.cancellation,
    clock(provider = TokioClock, get = &self.providers.clock),
    task_spawner(provider = TokioTasks, get = &self.providers.tasks),
    blocking_executor(provider = TokioBlocking, get = &self.providers.blocking),
)]
struct SuspenseEnv {
    tokio_handle: tokio::runtime::Handle,
    providers: Arc<TokioProviders>,
    cancellation: effect::Cancellation,
    html: HtmlRuntime<AppError, Self>,
}

impl HasHtmlRuntime<AppError> for SuspenseEnv {
    fn html_runtime(&self) -> &HtmlRuntime<AppError, Self> {
        &self.html
    }
}

struct PreparedSuspenseApp {
    root_env: Arc<SuspenseEnv>,
    recipes: effect::memory::FramePool<'static>,
    slot_storage: EffectConstruction<SuspenseEnv, SlotError>,
    frames: RunFrames,
    execution: effect::PreparedScopedExecution<AppError>,
    _memory: Memory<'static>,
}

fn prepare_suspense_app(
    rt: &Arc<tokio::runtime::Runtime>,
) -> Result<PreparedSuspenseApp, Box<dyn Error>> {
    let providers = Arc::new(
        TokioProviders::new(
            rt.clone(),
            AdmissionCapacity::Bounded(nz(16)?),
            AdmissionCapacity::Bounded(nz(8)?),
            Diagnostics::new(
                DiagnosticCapacity::Bounded(nz(32)?),
                DiagnosticOverflow::DiscardOldest,
            ),
        )
        .map_err(|d| d.message().to_owned())?,
    );

    // Intentionally configure `max_concurrent_suspense: 1` to PROVE repeated sequential requests
    // and post-disconnect recovery reuse the exact same SuspenseLane via `rearm_quiescent()`!
    let html_cfg = HtmlRuntimeConfig {
        max_concurrent_streams: nz(2)?,
        max_concurrent_suspense: nz(1)?,
        max_boundaries_per_suspense: nz(3)?,
        max_prefix_bytes: nz(4096)?,
        max_suffix_bytes: nz(1024)?,
        max_chunk_bytes: nz(2048)?,
        max_sse_frame_bytes: nz(1024)?,
        panic_message_bytes: Bytes::new(256),
    };
    let recipe_layout = Layout::from_size_align(4096, 64)?;
    let html_demand = HtmlRuntimeDemand::demand::<AppError>(&html_cfg, recipe_layout)?;
    let (html_region, runtime_region) = (RegionId(1), RegionId(2));
    let runtime_cap = Bytes::new(48 * 1024 * 1024);
    let partitions = [
        Partition {
            id: html_region,
            capacity: html_demand.total_partition_bytes,
        },
        Partition {
            id: runtime_region,
            capacity: runtime_cap,
        },
    ];
    let total = Bytes::new(html_demand.total_partition_bytes.get() + runtime_cap.get() + 64 * 1024);
    let prepared = MemoryPlan::new(total, &partitions)?
        .metadata(runtime_region)?
        .alignment(64)?
        .policy(MemoryPolicy::PreparedReuse)
        .prepare()?;
    let recipes = prepared.frames(runtime_region, 256, recipe_layout)?;
    let frame_layout = Layout::from_size_align(32 * 1024, 64)?;
    let cleanup_frames_count = 256 + html_demand.suspense_run_frames;
    let frames = RunFrames::new(
        prepared.frames(runtime_region, 256, frame_layout)?,
        prepared.frames(runtime_region, cleanup_frames_count, frame_layout)?,
    )?
    .with_cancellation(&prepared, runtime_region, 32, 32)?
    .with_child_cancellation_groups(&prepared, runtime_region, 16, 16, nz(16)?, nz(16)?)?;
    let html_runtime = HtmlRuntime::<AppError, SuspenseEnv>::prepare(
        &prepared,
        html_region,
        &html_cfg,
        &recipes,
        &frames,
        |mem| AppError::Html(HtmlError::Memory(mem)),
    )?;
    let slot_storage: EffectConstruction<SuspenseEnv, SlotError> = effect! {
        construction;
        pool: &recipes,
        on_capacity: |_| SlotError("recipe capacity exhausted"),
    }?;
    let scope_cleanup = PreparedCleanupConfig::new(
        PreparedCleanupPool::<AppError>::prepare(&prepared, runtime_region, 64, 16)?,
        prepared.frames(
            runtime_region,
            64,
            PreparedCleanupPool::<AppError>::frame_layout(),
        )?,
    );
    let scope_pool = effect_scope! {
        prepare_pool;
        memory: &prepared,
        metadata: runtime_region,
        scopes: 16,
        limits: PreparedScopeLimits { finalizers: 16, segments: 0 },
        callbacks: prepared.frames(runtime_region, 128, recipe_layout)?,
        cleanup: scope_cleanup,
    }?;
    let execution = effect_scope! {
        prepare_execution;
        scopes: &scope_pool,
        frames: &frames,
    }?;
    let root_env = Arc::new(SuspenseEnv {
        tokio_handle: rt.handle().clone(),
        providers,
        cancellation: effect::Cancellation::try_new()?,
        html: html_runtime,
    });
    Ok(PreparedSuspenseApp {
        root_env,
        recipes,
        slot_storage,
        frames,
        execution,
        _memory: prepared.seal(),
    })
}

fn error_reply(err: &AppError) -> Effect<Reply<AppError, SuspenseEnv>, AppError, SuspenseEnv> {
    let status = match err {
        AppError::Html(
            HtmlError::UnsafeUrl
            | HtmlError::BudgetExceeded { .. }
            | HtmlError::StreamOutletCount { .. },
        ) => StatusCode::UNPROCESSABLE_ENTITY,
        AppError::Html(_) | AppError::Http(_) | AppError::Test(_) => {
            StatusCode::INTERNAL_SERVER_ERROR
        }
    };
    let body = err.to_string();
    effect_try_sync! {
        once;
        body: move || {
            let status = HttpStatus::new(status)?;
            Ok(reply! { status: status, text(body); })
        },
        on_error: AppError::Http,
    }
}

fn server_policy() -> ServerPolicy<AppError, SuspenseEnv> {
    server! {
        policy;
        body_policy: BodyPolicy {
            frames: NonZeroUsize::new(8).unwrap_or(NonZeroUsize::MIN),
            chunk_bytes: NonZeroUsize::new(8192).unwrap_or(NonZeroUsize::MIN),
        },
        host_policy: HostPolicy {
            drain: Duration::from_secs(2),
        },
        native_error: AppError::Http,
        on_error: |err| error_reply(&err),
    }
}

fn request_binding() -> effect_server::RequestBinding<AppError, SuspenseEnv> {
    server! {
        request_binding;
        body: |request: Request| {
            effect! {
                bind;
                program: service! {
                    env: move |root: &SuspenseEnv| -> Result<Arc<SuspenseEnv>, AppError> {
                        let cancel = request
                            .cancellation()
                            .try_clone()
                            .map_err(|mem| AppError::Html(HtmlError::Memory(mem)))?;
                        let html = root
                            .html
                            .try_clone()
                            .map_err(|mem| AppError::Html(HtmlError::Memory(mem)))?;
                        Ok(Arc::new(SuspenseEnv {
                            tokio_handle: root.tokio_handle.clone(),
                            providers: root.providers.clone(),
                            cancellation: cancel,
                            html,
                        }))
                    },
                },
                body: |res| effect_from_result! { once; result: res, },
            }
        },
    }
}

fn delayed_value<T: Clone + Send + Sync + 'static>(
    storage: &EffectConstruction<SuspenseEnv, SlotError>,
    delay: Duration,
    value: T,
) -> Effect<T, SlotError, SuspenseEnv> {
    let sleep = effect! { sleep; storage: storage, duration: delay, };
    effect! {
        bind;
        program: sleep,
        body: move |()| {
            let value = value.clone();
            effect_sync! { body: move || value.clone(), }
        },
    }
}

fn build_disconnect_endpoint(
    slot_storage: &EffectConstruction<SuspenseEnv, SlotError>,
    slow_started: &Arc<Notify>,
    slow_interrupted: &Arc<Notify>,
) -> Endpoint<AppError, SuspenseEnv> {
    let slow_started_ep = slow_started.clone();
    let slow_interrupted_ep = slow_interrupted.clone();
    let long_sleep = effect! {
        sleep;
        storage: slot_storage,
        duration: Duration::from_secs(30),
    };
    let cancel_probe_load: Effect<&'static str, SlotError, SuspenseEnv> = effect_on_interrupt! {
        program: effect! {
            bind;
            program: effect_sync! {
                body: move || {
                    slow_started_ep.notify_one();
                },
            },
            body: move |()| {
                let long_sleep = long_sleep.clone();
                effect! {
                    bind;
                    program: long_sleep,
                    body: |()| effect_sync! { body: || "too late", },
                }
            },
        },
        finalizer: effect_sync! {
            body: move || {
                slow_interrupted_ep.notify_one();
            },
        },
    };
    endpoint! {
        let cancel_probe_load = cancel_probe_load.clone();
        html_suspense(html! {
            @doctype
            html lang="en" {
                head { meta charset="utf-8"; title { "Disconnect" } }
                body {
                    div.dashboard {
                        @shadow(open) { slot name="slow" { p { "Waiting..." } } }
                        @boundary slot="slow" load=(cancel_probe_load) {
                            ok(v) => p { (v) }
                            err(_) => p { "err" }
                        }
                    }
                }
            }
        })
    }
}

fn build_dashboard_and_fault_endpoints(
    slot_storage: &EffectConstruction<SuspenseEnv, SlotError>,
) -> (Endpoint<AppError, SuspenseEnv>, Endpoint<AppError, SuspenseEnv>) {
    let load_orders = delayed_value(
        slot_storage,
        Duration::from_millis(130),
        vec!["Espresso", "Macchiato"],
    );
    let load_kpi = delayed_value(slot_storage, Duration::from_millis(15), "$4,920");
    let load_alerts = delayed_value(
        slot_storage,
        Duration::from_millis(45),
        vec!["Low oat milk"],
    );

    let dashboard_ep: Endpoint<AppError, SuspenseEnv> = endpoint! {
        let load_orders = load_orders.clone();
        let load_kpi = load_kpi.clone();
        let load_alerts = load_alerts.clone();
        html_suspense(html! {
            @doctype
            html lang="en" {
                head { meta charset="utf-8"; title { "Café Dashboard" } }
                body {
                    div.dashboard {
                        @shadow(open) {
                            slot name="orders" { p { "Loading orders..." } }
                            slot name="kpi" { p { "Loading KPI..." } }
                            slot name="alerts" { p { "Loading alerts..." } }
                        }
                        @boundary slot="orders" load=(load_orders) {
                            ok(orders) => ul { @for o in &orders { li { (*o) } } }
                            err(_) => p.fallback { "Orders temporarily unavailable" }
                        }
                        @boundary slot="kpi" load=(load_kpi) timeout=(Duration::from_millis(250)) {
                            ok(kpi) => strong { (kpi) }
                            timeout => span.fallback { "KPI timed out" }
                            err(_) => span.fallback { "KPI unavailable" }
                        }
                        @boundary slot="alerts" load=(load_alerts) {
                            ok(alerts) => ul { @for a in &alerts { li { (*a) } } }
                            err(_) => span.fallback { "No alerts" }
                        }
                    }
                }
            }
        })
    };

    let ok_slot = delayed_value(slot_storage, Duration::from_millis(10), "Healthy KPI");
    let err_slot: Effect<&'static str, SlotError, SuspenseEnv> = effect_fail! {
        error: SlotError("db unavailable"),
    };
    let slow_timeout_slot = delayed_value(slot_storage, Duration::from_secs(5), "Never arrives");
    let fault_ep: Endpoint<AppError, SuspenseEnv> = endpoint! {
        let ok_slot = ok_slot.clone();
        let err_slot = err_slot.clone();
        let slow_timeout_slot = slow_timeout_slot.clone();
        html_suspense(html! {
            @doctype
            html lang="en" {
                head { meta charset="utf-8"; title { "Fault Isolation" } }
                body {
                    div.dashboard {
                        @shadow(open) {
                            slot name="ok" { span { "loading ok" } }
                            slot name="err" { span { "loading err" } }
                            slot name="to" { span { "loading to" } }
                        }
                        @boundary slot="ok" load=(ok_slot) {
                            ok(v) => strong { (v) }
                            err(_) => span { "bad" }
                        }
                        @boundary slot="err" load=(err_slot) {
                            ok(v) => strong { (v) }
                            err(e) => span.err-fallback { "Fallback: " (e.0) }
                        }
                        @boundary slot="to" load=(slow_timeout_slot) timeout=(Duration::from_millis(60)) {
                            ok(v) => strong { (v) }
                            timeout => span.timeout-fallback { "Timed out cleanly" }
                            err(_) => span { "err" }
                        }
                    }
                }
            }
        })
    };
    (dashboard_ep, fault_ep)
}

async fn assert_suspense_scenarios(
    addr: SocketAddr,
    slow_started: Arc<Notify>,
    slow_interrupted: Arc<Notify>,
) -> Result<(), Box<dyn Error + Send + Sync>> {
    let (status, _, frames) = common::get_frames(addr, "/dashboard")
        .await
        .map_err(|e| format!("GET /dashboard failed: {e}"))?;
    assert_eq!(status, StatusCode::OK, "/dashboard frames: {frames:?}");
    assert!(
        frames.len() >= 4,
        "expected prefix + 3 out-of-order chunks + suffix, got {frames:?}"
    );
    let prefix_frame = frames.first().map_or("", String::as_str);
    assert!(prefix_frame.contains("<template shadowrootmode=\"open\">"));
    assert!(
        !prefix_frame.contains("</div></body></html>"),
        "suffix closed early!"
    );

    let wire = frames.concat();
    let kpi_pos = wire
        .find("<strong slot=\"kpi\">$4,920</strong>")
        .ok_or("missing kpi")?;
    let alerts_pos = wire
        .find("<ul slot=\"alerts\"><li>Low oat milk</li></ul>")
        .ok_or("missing alerts")?;
    let orders_pos = wire
        .find("<ul slot=\"orders\"><li>Espresso</li><li>Macchiato</li></ul>")
        .ok_or("missing orders")?;
    let close_pos = wire
        .rfind("</div></body></html>")
        .ok_or("missing balanced suffix")?;

    assert!(kpi_pos < alerts_pos, "expected fast kpi before alerts; wire:\n{wire}");
    assert!(alerts_pos < orders_pos, "expected alerts before slow orders; wire:\n{wire}");
    assert!(orders_pos < close_pos, "expected closing suffix strictly last; wire:\n{wire}");

    let fault = common::get_full(addr, "/fault")
        .await
        .map_err(|e| format!("GET /fault failed: {e}"))?;
    assert_eq!(fault.status, StatusCode::OK);
    assert!(fault.body.contains("<strong slot=\"ok\">Healthy KPI</strong>"));
    assert!(fault.body.contains("<span slot=\"err\" class=\"err-fallback\">Fallback: db unavailable</span>"));
    assert!(fault.body.contains("<span slot=\"to\" class=\"timeout-fallback\">Timed out cleanly</span>"));
    assert!(fault.body.ends_with("</div></body></html>"));

    let bad_prefix = common::get_full(addr, "/bad-prefix")
        .await
        .map_err(|e| format!("GET /bad-prefix failed: {e}"))?;
    assert_eq!(bad_prefix.status, StatusCode::UNPROCESSABLE_ENTITY);
    let too_many = common::get_full(addr, "/too-many")
        .await
        .map_err(|e| format!("GET /too-many failed: {e}"))?;
    assert_eq!(too_many.status, StatusCode::UNPROCESSABLE_ENTITY);

    let mut stream = common::open_get(addr, "/disconnect", &[])
        .await
        .map_err(|e| format!("OPEN /disconnect failed: {e}"))?;
    assert_eq!(stream.status, StatusCode::OK);
    let first = stream
        .next_data_frame(Duration::from_secs(2))
        .await
        .map_err(|e| format!("READ /disconnect prefix failed: {e}"))?
        .ok_or("expected DSD prefix frame before disconnect")?;
    assert!(first.contains("<template shadowrootmode=\"open\">"));
    tokio::time::timeout(Duration::from_secs(2), slow_started.notified())
        .await
        .map_err(|_| "slow boundary did not start in time")?;
    stream.disconnect();
    tokio::time::timeout(Duration::from_secs(3), slow_interrupted.notified())
        .await
        .map_err(|_| "timed out waiting for boundary fiber interruption after disconnect")?;

    let after_disconnect = common::get_full(addr, "/dashboard")
        .await
        .map_err(|e| format!("GET /dashboard after disconnect failed: {e}"))?;
    assert_eq!(after_disconnect.status, StatusCode::OK);
    assert!(after_disconnect.body.contains("<strong slot=\"kpi\">$4,920</strong>"));
    assert!(after_disconnect.body.ends_with("</div></body></html>"));
    Ok(())
}

fn assert_suspense_host_exit(exit: &Exit<(), AppError>) -> Result<(), Box<dyn Error>> {
    match exit {
        Exit::Success(()) => Ok(()),
        Exit::FinalizationFailed(fin) => {
            if !matches!(fin.primary, effect::PrimaryOutcome::Succeeded) {
                return Err(format!("suspense primary scenario failed: {exit:?}").into());
            }
            let is_expected_disconnect_release = |cf: &effect::CleanupFailure<AppError>| {
                matches!(
                    cf,
                    effect::CleanupFailure::ReleaseInterrupted
                        | effect::CleanupFailure::ReleaseFailure(AppError::Http(
                            ServerError::Transport(_)
                        ))
                )
            };
            if is_expected_disconnect_release(&fin.first)
                && fin.rest.as_slice().iter().all(is_expected_disconnect_release)
            {
                Ok(())
            } else {
                Err(format!("unexpected release failure during suspense teardown: {exit:?}").into())
            }
        }
        Exit::Fail(_) | Exit::Die(_) | Exit::Interrupted => {
            Err(format!("suspense test exit: {exit:?}").into())
        }
    }
}

#[test]
fn out_of_order_dsd_suspense_fault_isolation_lane_reuse_and_disconnect_cancellation()
-> Result<(), Box<dyn Error>> {
    let rt = Arc::new(
        tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .enable_all()
            .build()?,
    );
    let app = prepare_suspense_app(&rt)?;
    let (dashboard_ep, fault_ep) = build_dashboard_and_fault_endpoints(&app.slot_storage);

    let ok_b = delayed_value(&app.slot_storage, Duration::from_millis(5), "x");
    let bad_prefix_ep: Endpoint<AppError, SuspenseEnv> = endpoint! {
        let ok_b = ok_b.clone();
        html_suspense(html! {
            div {
                a href="javascript:alert(1)" { "bad" }
                @boundary slot="s" load=(ok_b) { ok(v) => p { (v) } err(_) => p { "e" } }
            }
        })
    };
    let b1 = delayed_value(&app.slot_storage, Duration::from_millis(5), "1");
    let b2 = delayed_value(&app.slot_storage, Duration::from_millis(5), "2");
    let b3 = delayed_value(&app.slot_storage, Duration::from_millis(5), "3");
    let b4 = delayed_value(&app.slot_storage, Duration::from_millis(5), "4");
    let too_many_ep: Endpoint<AppError, SuspenseEnv> = endpoint! {
        let b1 = b1.clone();
        let b2 = b2.clone();
        let b3 = b3.clone();
        let b4 = b4.clone();
        html_suspense(html! {
            div {
                @boundary slot="b1" load=(b1) { ok(v) => p { (v) } err(_) => p { "e" } }
                @boundary slot="b2" load=(b2) { ok(v) => p { (v) } err(_) => p { "e" } }
                @boundary slot="b3" load=(b3) { ok(v) => p { (v) } err(_) => p { "e" } }
                @boundary slot="b4" load=(b4) { ok(v) => p { (v) } err(_) => p { "e" } }
            }
        })
    };

    let slow_started = Arc::new(Notify::new());
    let slow_interrupted = Arc::new(Notify::new());
    let disconnect_ep =
        build_disconnect_endpoint(&app.slot_storage, &slow_started, &slow_interrupted);

    let router = router! {
        get("/dashboard", dashboard_ep);
        get("/fault", fault_ep);
        get("/bad-prefix", bad_prefix_ep);
        get("/too-many", too_many_ep);
        get("/disconnect", disconnect_ep);
    };
    let mounted = routes! { include(router); };
    let srv = server! {
        policy: server_policy(),
        environment: request_binding(),
        listen: SocketAddr::from((Ipv4Addr::LOCALHOST, 0)),
        protocols: HttpProtocols::Http1,
        routes: mounted,
    }?;
    let construction = effect! {
        construction;
        pool: &app.recipes,
        on_capacity: |mem| AppError::Html(HtmlError::Memory(mem)),
    }?;
    let scenario = server! {
        with_host;
        source: srv,
        storage: &construction,
        execution: &app.execution,
        body: move |host| {
            let slow_started = slow_started.clone();
            let slow_interrupted = slow_interrupted.clone();
            effect_try_future! {
                once;
                body: move |_| assert_suspense_scenarios(host.address, slow_started, slow_interrupted),
                on_error: |e| AppError::Test(e.to_string()),
            }
        },
    };

    let exit = rt.block_on(scenario.run_with_frames(app.root_env.clone(), app.frames.try_clone()?));
    assert_suspense_host_exit(&exit)?;
    assert_eq!(app.root_env.html.suspense_lane_usage().active, 0, "suspense lane leaked");
    assert_eq!(app.root_env.html.chunk_pool_usage().active, 0, "suspense chunk pool leaked");
    assert_eq!(app.frames.usage().work.active, 0, "work frames leaked");
    assert_eq!(app.frames.usage().cleanup.active, 0, "cleanup frames leaked");
    Ok(())
}
