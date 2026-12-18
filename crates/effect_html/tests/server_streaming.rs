//! Live `effect_server` HTTP/1.1 integration tests proving:
//! 1. Finite zero-copy HTML replies via `effect_html::reply(html! { ... })?` directly into
//!    `Request::take_prepared_output_buffer()` (`PreparedEndpointBytePools::output_only`) on a
//!    `PreparedServer`, including content negotiation (`representations!`) and pre-commit refusal.
//! 2. Top-down progressive streaming via `effect_html::stream(html! { ... @flush ... @for_stream ... })`
//!    and `@await`, proving via `hyper` incremental frames that bottom closing tags stay OPEN on
//!    the wire until 100% of inner chunks flush.
//! 3. Datastar v1 SSE running directly inside `effect_server`'s own `reply! { sse(stream! { ... }) }`
//!    and `stream! { source: ..., writer: ... }` via `DatastarSse::new(writer)`.
//! 4. Under `feature = "web"`: `ResponseNonce`, `PinnedCatalog` + `@localized`, and
//!    `write_into_prepared_writer` interop.

#![cfg(feature = "server")]

mod common;

use effect::memory::{
    Buffer, Bytes, Memory, MemoryPlan, Partition, RegionId, RunFrames, SlotPool,
};
use effect::{
    AdmissionCapacity, DiagnosticCapacity, DiagnosticOverflow, Diagnostics, Effect, Exit,
    PreparedCleanupConfig, PreparedCleanupPool, PreparedScopeLimits, Stream, effect,
    effect_from_result, effect_scope, effect_sync, effect_try_future, effect_try_sync, service,
    stream as core_stream,
};
use effect_html::{
    DatastarPatchMode, DatastarSse, HasHtmlRuntime, HtmlAttrs, HtmlError, HtmlNode, HtmlRef,
    HtmlRuntime, HtmlRuntimeConfig, HtmlRuntimeDemand, html, html_component, reply as html_reply,
    stream as html_stream,
};
use effect_server::{
    BodyPolicy, Endpoint, HostPolicy, HttpProtocols, HttpStatus, PreparedEndpointBytePools,
    PreparedHostCapacity, PreparedHostExecutionDemand, PreparedRequestControlCapacity,
    PreparedRequestStorageCapacity, PreparedRequestStoragePool, PreparedResponseHeadersPool,
    PreparedServer, Reply, Request, Server, ServerError, ServerPolicy, endpoint, reply, router,
    routes, server, stream as server_stream,
};
use effect_tokio::{TokioBlocking, TokioClock, TokioProviders, TokioTasks};
use http::{HeaderValue, StatusCode};
use serde::Serialize;
use std::alloc::Layout;
use std::error::Error;
use std::fmt;
use std::net::{Ipv4Addr, SocketAddr};
use std::num::NonZeroUsize;
use std::sync::Arc;
use std::time::Duration;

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

fn nz(n: usize) -> Result<NonZeroUsize, Box<dyn Error>> {
    NonZeroUsize::new(n).ok_or_else(|| "expected non-zero usize".into())
}

// ---------------------------------------------------------------------------
// Reusable inline components (compiled ONCE via non-generic HtmlAttrs / HtmlRef)
// ---------------------------------------------------------------------------

#[html_component]
fn AppShell<'a>(
    title: &'a str,
    #[attrs] attrs: HtmlAttrs<'a>,
    children: HtmlRef<'a>,
) -> impl HtmlNode + 'a {
    html! {
        @doctype
        html lang="en" {
            head {
                meta charset="utf-8";
                title { (title) }
                link rel="stylesheet" href="/app.css";
            }
            body ..attrs {
                main.container { (children) }
            }
        }
    }
}

#[html_component]
fn Card<'a>(
    heading: &'a str,
    #[attrs] attrs: HtmlAttrs<'a>,
    children: HtmlRef<'a>,
) -> impl HtmlNode + 'a {
    html! {
        section.card ..attrs {
            h2 { (heading) }
            div.card-body { (children) }
        }
    }
}

// ---------------------------------------------------------------------------
// Application Environment (configured ONCE at startup composition root)
// ---------------------------------------------------------------------------

#[derive(effect::EffectEnvironment)]
#[effect_environment(
    request = request,
    tokio = &self.tokio_handle,
    server_error(error = AppError, map = AppError::Http),
    cancellation = self.request.cancellation(),
    clock(provider = TokioClock, get = &self.providers.clock),
    task_spawner(provider = TokioTasks, get = &self.providers.tasks),
    blocking_executor(provider = TokioBlocking, get = &self.providers.blocking),
)]
struct AppEnv {
    tokio_handle: tokio::runtime::Handle,
    providers: Arc<TokioProviders>,
    request: Request,
    html: HtmlRuntime<AppError, Self>,
}

impl HasHtmlRuntime<AppError> for AppEnv {
    fn html_runtime(&self) -> &HtmlRuntime<AppError, Self> {
        &self.html
    }
}

struct PreparedApp {
    root_env: Arc<AppEnv>,
    output_pool: SlotPool<'static, Buffer<'static>>,
    recipes: effect::memory::FramePool<'static>,
    frames: RunFrames,
    execution: effect::PreparedScopedExecution<AppError>,
    prepared_server: PreparedServer<AppError, AppEnv>,
    _memory: Memory<'static>,
}

fn error_reply(err: &AppError) -> Effect<Reply<AppError, AppEnv>, AppError, AppEnv> {
    let status = match err {
        AppError::Html(HtmlError::UnsafeUrl | HtmlError::StreamOutletCount { .. }) => {
            StatusCode::UNPROCESSABLE_ENTITY
        }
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

fn server_policy() -> ServerPolicy<AppError, AppEnv> {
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

fn request_binding() -> effect_server::RequestBinding<AppError, AppEnv> {
    server! {
        request_binding;
        body: |request: Request| {
            effect! {
                bind;
                program: service! {
                    env: move |root: &AppEnv| -> Result<Arc<AppEnv>, AppError> {
                        let req = request
                            .try_clone()
                            .map_err(|mem| AppError::Html(HtmlError::Memory(mem)))?;
                        let html = root
                            .html
                            .try_clone()
                            .map_err(|mem| AppError::Html(HtmlError::Memory(mem)))?;
                        Ok(Arc::new(AppEnv {
                            tokio_handle: root.tokio_handle.clone(),
                            providers: root.providers.clone(),
                            request: req,
                            html,
                        }))
                    },
                },
                body: |res| effect_from_result! { once; result: res, },
            }
        },
    }
}

fn configure_prepared_server(
    srv: Server<AppError, AppEnv>,
    prepared: &effect::memory::PreparedMemory<'static>,
    runtime_region: RegionId,
    byte_pools: Arc<PreparedEndpointBytePools>,
) -> Result<PreparedServer<AppError, AppEnv>, Box<dyn Error>> {
    let host_cap = PreparedHostCapacity {
        connections: 8,
        requests_per_connection: 4,
        children_per_connection: 8,
        terminal_origins: 16,
    };
    let request_controls = PreparedRequestControlCapacity {
        inner_responses: 2,
        classification_receivers: 3,
        classification_versions: 3,
        selection_receivers: 2,
        selection_versions: 2,
        body_records: PreparedHostExecutionDemand::BODY_RECORDS_PER_REQUEST,
        body_listeners: 2,
    };
    let result_frames = prepared.frames(
        runtime_region,
        1,
        PreparedServer::<AppError, AppEnv>::result_frame_layout::<()>(),
    )?;
    let host_cleanup = PreparedCleanupConfig::new(
        PreparedCleanupPool::<AppError>::prepare_with_return_listeners(
            prepared,
            runtime_region,
            32,
            8,
            1,
        )?,
        prepared.frames_with_return_listeners(
            runtime_region,
            32,
            PreparedCleanupPool::<AppError>::frame_layout(),
            1,
        )?,
    );
    let prepared_srv = server! {
        source: srv,
        memory: prepared,
        region: runtime_region,
        capacity: host_cap,
        result_frames: result_frames,
        cleanup: host_cleanup,
        request_controls: request_controls,
    }?;
    let req_storage = PreparedRequestStoragePool::prepare(
        prepared,
        runtime_region,
        PreparedRequestStorageCapacity {
            requests: 8,
            snapshots: 64,
        },
    )?;
    let resp_headers = Arc::new(PreparedResponseHeadersPool::prepare(
        prepared,
        runtime_region,
        8,
    )?);
    let prepared_srv = server! {
        prepared_configure;
        source: prepared_srv,
        request_storage(req_storage),
    }?;
    let prepared_srv = server! {
        prepared_configure;
        source: prepared_srv,
        response_headers_pool(resp_headers),
    };
    Ok(server! {
        prepared_configure;
        source: prepared_srv,
        request_byte_pools(byte_pools),
    }?)
}

fn default_html_config() -> Result<HtmlRuntimeConfig, Box<dyn Error>> {
    Ok(HtmlRuntimeConfig {
        max_concurrent_streams: nz(4)?,
        max_concurrent_suspense: nz(2)?,
        max_boundaries_per_suspense: nz(4)?,
        max_prefix_bytes: nz(4096)?,
        max_suffix_bytes: nz(1024)?,
        max_chunk_bytes: nz(2048)?,
        max_sse_frame_bytes: nz(2048)?,
        panic_message_bytes: Bytes::new(256),
    })
}

fn prepare_app(
    rt: &Arc<tokio::runtime::Runtime>,
    srv: Server<AppError, AppEnv>,
) -> Result<PreparedApp, Box<dyn Error>> {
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
    let html_cfg = default_html_config()?;
    let recipe_layout = Layout::from_size_align(4096, 64)?;
    let html_demand = HtmlRuntimeDemand::demand::<AppError>(&html_cfg, recipe_layout)?;
    let (html_region, output_region, runtime_region) = (RegionId(1), RegionId(2), RegionId(3));
    let (output_cap, runtime_cap) = (Bytes::new(256 * 1024), Bytes::new(48 * 1024 * 1024));
    let partitions = [
        Partition {
            id: html_region,
            capacity: html_demand.total_partition_bytes,
        },
        Partition {
            id: output_region,
            capacity: output_cap,
        },
        Partition {
            id: runtime_region,
            capacity: runtime_cap,
        },
    ];
    let total = Bytes::new(
        html_demand.total_partition_bytes.get() + output_cap.get() + runtime_cap.get() + 64 * 1024,
    );
    let prepared = MemoryPlan::new(total, &partitions)?
        .metadata(runtime_region)?
        .alignment(64)?
        .prepare()?;
    let recipes = prepared.frames(runtime_region, 256, recipe_layout)?;
    let frame_layout = Layout::from_size_align(32 * 1024, 64)?;
    let frames = RunFrames::new(
        prepared.frames(runtime_region, 256, frame_layout)?,
        prepared.frames(runtime_region, 256, frame_layout)?,
    )?
    .with_cancellation(&prepared, runtime_region, 32, 32)?
    .with_child_cancellation_groups(&prepared, runtime_region, 16, 16, nz(16)?, nz(16)?)?;
    let html_runtime = HtmlRuntime::<AppError, AppEnv>::prepare(
        &prepared,
        html_region,
        &html_cfg,
        &recipes,
        &frames,
        |mem| AppError::Html(HtmlError::Memory(mem)),
    )?;
    let output_pool = prepared.buffers(output_region, 8, Bytes::new(8 * 1024))?;
    let byte_pools = Arc::new(PreparedEndpointBytePools::output_only(
        output_pool.try_clone()?,
    ));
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
    let execution = effect_scope! { prepare_execution; scopes: &scope_pool, frames: &frames, }?;
    let prepared_server = configure_prepared_server(srv, &prepared, runtime_region, byte_pools)?;
    let root_request = Request::from_native(
        http::Request::new(effect_server::native::axum::body::Body::empty()),
        effect::Cancellation::try_new()?,
    )?;
    let root_env = Arc::new(AppEnv {
        tokio_handle: rt.handle().clone(),
        providers,
        request: root_request,
        html: html_runtime,
    });
    Ok(PreparedApp {
        root_env,
        output_pool,
        recipes,
        frames,
        execution,
        prepared_server,
        _memory: prepared.seal(),
    })
}

#[derive(Clone, Serialize)]
struct OrderSummary {
    id: u32,
    title: String,
    status: String,
}

#[derive(Clone)]
struct CatalogRow {
    name: &'static str,
    price: &'static str,
}

#[derive(Clone)]
struct MonthlyReport {
    revenue: &'static str,
    count: u32,
}

#[derive(Serialize)]
struct LiveSignals {
    count: u32,
    ready: bool,
}

struct OrderEvent {
    id: String,
    customer: String,
    drink: String,
}

fn catalog_rows() -> Stream<CatalogRow, AppError, AppEnv> {
    core_stream! {
        iterable: || [
            CatalogRow { name: "Espresso", price: "$3.50" },
            CatalogRow { name: "Cortado <Oat>", price: "$4.75" },
            CatalogRow { name: "Matcha", price: "$5.25" },
        ]
        .into_iter(),
    }
}

fn subscribe_order_events() -> Stream<OrderEvent, AppError, AppEnv> {
    core_stream! {
        iterable: || [
            OrderEvent {
                id: "ord-1".to_owned(),
                customer: "Ada".to_owned(),
                drink: "Flat White".to_owned(),
            },
            OrderEvent {
                id: "ord-2".to_owned(),
                customer: "Linus".to_owned(),
                drink: "Americano".to_owned(),
            },
        ]
        .into_iter(),
    }
}

fn compute_monthly_report() -> Effect<MonthlyReport, AppError, AppEnv> {
    effect_sync! {
        body: || MonthlyReport {
            revenue: "$12,480",
            count: 342,
        },
    }
}

fn build_sse_endpoints() -> (Endpoint<AppError, AppEnv>, Endpoint<AppError, AppEnv>) {
    let updates_ep: Endpoint<AppError, AppEnv> = endpoint! {
        reply! {
            sse(server_stream! {
                body |writer| {
                    let sse = DatastarSse::new(writer);
                    sse.patch_elements(
                        "#feed",
                        DatastarPatchMode::Inner,
                        Some("ev-1"),
                        html! { div { "Line1\nLine2" } },
                    )?;
                    sse.patch_signals(LiveSignals { count: 2, ready: true }, true, Some("ev-2"))?;
                    sse.remove_elements("#stale", Some("ev-3"))?;
                }
            });
        }
    };

    let live_feed_ep: Endpoint<AppError, AppEnv> = endpoint! {
        reply! {
            sse(server_stream! {
                source: subscribe_order_events(),
                write: |ev: OrderEvent, writer| {
                    let id = ev.id;
                    let customer = ev.customer;
                    let drink = ev.drink;
                    DatastarSse::new(writer).patch_elements(
                        "#orders",
                        DatastarPatchMode::Append,
                        Some(id),
                        html! { li { strong { (customer) } " — " (drink) } },
                    )
                },
            });
        }
    };
    (updates_ep, live_feed_ep)
}

fn build_streaming_server() -> Result<Server<AppError, AppEnv>, Box<dyn Error>> {
    let home_ep: Endpoint<AppError, AppEnv> = endpoint! {
        html_reply(html! {
            AppShell title="Home" {
                Card.hero heading="Zero-Copy Regional HTML" {
                    p { "Rendered straight into PreparedEndpointBytePools" }
                }
            }
        })?
    };

    let order_ep: Endpoint<AppError, AppEnv> = endpoint! {
        let order = OrderSummary {
            id: 42,
            title: "Pour Over <Single Origin>".to_owned(),
            status: "Brewing".to_owned(),
        };
        let page = html_reply(html! {
            AppShell title=(&order.title) {
                Card heading=(&order.title) {
                    p { "Order #" (order.id) " — " (order.status) }
                }
            }
        })?;
        reply! {
            status: HttpStatus::Ok,
            header(http::header::CACHE_CONTROL, HeaderValue::from_static("private, no-store"));
            content_language(HeaderValue::from_static("en-US"));
            source(page);
        }
    };

    let bad_url_ep: Endpoint<AppError, AppEnv> = endpoint! {
        html_reply(html! { a href="javascript:alert(1)" { "bad" } })?
    };

    let catalog_ep: Endpoint<AppError, AppEnv> = endpoint! {
        reply! {
            content_language(HeaderValue::from_static("en-US"));
            vary(HeaderValue::from_static("Accept-Language"));
            source(html_stream(html! {
                @doctype
                html lang="en" {
                    head {
                        meta charset="utf-8";
                        title { "Live Catalog" }
                        link rel="stylesheet" href="/app.css";
                    }
                    @flush
                    body {
                        header { h1 { "Product Catalog" } }
                        ul.rows {
                            li { "Featured item (immediate)" }
                            @flush
                            @for_stream row in catalog_rows() {
                                li.row { strong { (row.name) } " — " (row.price) }
                            }
                        }
                        footer { "End of catalog" }
                    }
                }
            }));
        }
    };

    let report_ep: Endpoint<AppError, AppEnv> = endpoint! {
        html_stream(html! {
            @doctype
            html lang="en" {
                head { meta charset="utf-8"; title { "Monthly Report" } }
                @flush
                body {
                    h1 { "Monthly Report" }
                    main {
                        @await report = compute_monthly_report() {
                            Card heading="Summary" {
                                p { "Revenue: " (report.revenue) }
                                p { "Orders: " (report.count) }
                            }
                        }
                    }
                }
            }
        })
    };

    let (updates_ep, live_feed_ep) = build_sse_endpoints();
    let router = router! {
        get("/home", home_ep);
        get("/order", order_ep);
        get("/bad-url", bad_url_ep);
        get("/catalog", catalog_ep);
        get("/report", report_ep);
        get("/sse/updates", updates_ep);
        get("/sse/live", live_feed_ep);
    };
    let mounted = routes! { include(router); };
    Ok(server! {
        policy: server_policy(),
        environment: request_binding(),
        listen: SocketAddr::from((Ipv4Addr::LOCALHOST, 0)),
        protocols: HttpProtocols::Http1,
        routes: mounted,
    }?)
}

async fn assert_streaming_endpoints(addr: SocketAddr) -> Result<(), Box<dyn Error + Send + Sync>> {
    let home = common::get_full(addr, "/home").await?;
    assert_eq!(home.status, StatusCode::OK, "/home body: {}", home.body);
    assert_eq!(
        home.headers
            .get(http::header::CONTENT_TYPE)
            .and_then(|v| v.to_str().ok()),
        Some("text/html; charset=utf-8")
    );
    assert!(home.body.starts_with("<!DOCTYPE html><html lang=\"en\">"));
    assert!(
        home.body
            .contains("<section class=\"card hero\"><h2>Zero-Copy Regional HTML</h2>")
    );
    assert!(home.body.ends_with("</html>"));

    let order_html = common::get_full(addr, "/order").await?;
    assert_eq!(order_html.status, StatusCode::OK);
    assert_eq!(
        order_html
            .headers
            .get(http::header::CACHE_CONTROL)
            .and_then(|v| v.to_str().ok()),
        Some("private, no-store")
    );
    assert_eq!(
        order_html
            .headers
            .get(http::header::CONTENT_LANGUAGE)
            .and_then(|v| v.to_str().ok()),
        Some("en-US")
    );
    assert!(order_html.body.contains("Pour Over &lt;Single Origin&gt;"));
    assert!(order_html.body.contains("<p>Order #42 — Brewing</p>"));

    let bad = common::get_full(addr, "/bad-url").await?;
    assert_eq!(bad.status, StatusCode::UNPROCESSABLE_ENTITY);

    let (cat_status, cat_headers, cat_frames) = common::get_frames(addr, "/catalog").await?;
    assert_eq!(cat_status, StatusCode::OK);
    assert_eq!(
        cat_headers
            .get(http::header::CONTENT_LANGUAGE)
            .and_then(|v| v.to_str().ok()),
        Some("en-US")
    );
    assert_eq!(
        cat_headers
            .get(http::header::VARY)
            .and_then(|v| v.to_str().ok()),
        Some("Accept-Language")
    );
    assert!(
        cat_frames.len() >= 4,
        "expected multiple incremental progressive frames, got {}: {cat_frames:?}",
        cat_frames.len()
    );
    let first_frame = cat_frames.first().map_or("", String::as_str);
    assert!(first_frame.starts_with("<!DOCTYPE html><html lang=\"en\"><head>"));
    assert!(
        !first_frame.contains("</body>") && !first_frame.contains("</html>"),
        "bottom closing tags closed prematurely in frame 0: {first_frame}"
    );
    let last_frame = cat_frames.last().map_or("", String::as_str);
    assert!(
        last_frame.ends_with("</ul><footer>End of catalog</footer></body></html>"),
        "expected balanced LIFO closing tags in final frame, got: {last_frame}"
    );
    let cat_full = cat_frames.concat();
    assert!(cat_full.contains("<li class=\"row\"><strong>Espresso</strong> — $3.50</li>"));
    assert!(cat_full.contains("<li class=\"row\"><strong>Cortado &lt;Oat&gt;</strong> — $4.75</li>"));
    assert!(cat_full.contains("<li class=\"row\"><strong>Matcha</strong> — $5.25</li>"));

    let (rep_status, _, rep_frames) = common::get_frames(addr, "/report").await?;
    assert_eq!(rep_status, StatusCode::OK);
    assert!(
        rep_frames.len() >= 2,
        "expected incremental @await frames: {rep_frames:?}"
    );
    let rep_full = rep_frames.concat();
    assert!(rep_full.contains("<section class=\"card\"><h2>Summary</h2>"));
    assert!(rep_full.contains("<p>Revenue: $12,480</p><p>Orders: 342</p>"));
    assert!(rep_full.ends_with("</main></body></html>"));

    let sse = common::get_full(addr, "/sse/updates").await?;
    assert_eq!(sse.status, StatusCode::OK);
    assert!(sse.body.contains("event: datastar-patch-elements\nid: ev-1\ndata: selector #feed\ndata: mode inner\ndata: elements <div>Line1\ndata: elements Line2</div>\n\n"));
    assert!(sse.body.contains("event: datastar-patch-signals\nid: ev-2\ndata: onlyIfMissing true\ndata: signals {\"count\":2,\"ready\":true}\n\n"));
    assert!(sse.body.contains("event: datastar-patch-elements\nid: ev-3\ndata: mode remove\ndata: selector #stale\n\n"));

    let live = common::get_full(addr, "/sse/live").await?;
    assert_eq!(live.status, StatusCode::OK);
    assert!(live.body.contains("id: ord-1\ndata: selector #orders\ndata: mode append\ndata: elements <li><strong>Ada</strong> — Flat White</li>\n\n"));
    assert!(live.body.contains("id: ord-2\ndata: selector #orders\ndata: mode append\ndata: elements <li><strong>Linus</strong> — Americano</li>\n\n"));
    Ok(())
}

#[test]
fn finite_progressive_stream_and_datastar_sse_over_live_hyper_http() -> Result<(), Box<dyn Error>> {
    let rt = Arc::new(
        tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .enable_all()
            .build()?,
    );
    let srv = build_streaming_server()?;
    let app = prepare_app(&rt, srv)?;
    let construction = effect! {
        construction;
        pool: &app.recipes,
        on_capacity: |mem| AppError::Html(HtmlError::Memory(mem)),
    }?;

    let scenario = server! {
        with_host;
        source: app.prepared_server,
        storage: &construction,
        execution: &app.execution,
        body: |host| {
            effect_try_future! {
                once;
                body: move |_| assert_streaming_endpoints(host.address),
                on_error: |e| AppError::Test(e.to_string()),
            }
        },
    };

    let exit = rt.block_on(scenario?.run_with_frames(app.root_env.clone(), app.frames.try_clone()?));
    match exit {
        Exit::Success(res) => {
            assert!(
                matches!(&*res, Exit::Success(())),
                "streaming host body failed: {:?}",
                *res
            );
        }
        Exit::Fail(never) => match never {},
        Exit::Die(defect) => return Err(format!("streaming host defect: {defect:?}").into()),
        Exit::Interrupted => return Err("streaming host interrupted".into()),
        Exit::FinalizationFailed(fin) => {
            return Err(format!("streaming host finalization failed: {fin:?}").into());
        }
    }
    assert_eq!(app.output_pool.usage().active, 0, "finite output buffer pool leaked");
    assert_eq!(app.root_env.html.chunk_pool_usage().active, 0, "streaming chunk pool leaked");
    assert_eq!(app.frames.usage().work.active, 0, "work frames leaked");
    Ok(())
}

#[cfg(feature = "web")]
mod web_integration {
    use super::*;
    use effect::SemaphoreMemory;
    use effect::memory::MemoryPolicy;
    use effect::{EffectConstruction, PreparedScopedExecution, effect_map_error};
    use effect_html::builder::HtmlBuilder;
    use effect_html::sink::HtmlSink;
    use effect_html::web as html_web;
    use effect_server_web::csp::ResponseNonce;
    use effect_server_web::localization::{
        CatalogDefinition, CatalogLimits, CatalogResource, CatalogSelection, Contract, CultureId,
        CultureSet, Localization, LocalizationError, LocalizationRuntimeMemory, Message,
        MessageContract, MissingMessage, NamedArgument,
    };
    use effect_server_web::{localization, message_arguments};
    use std::sync::atomic::{AtomicBool, Ordering};

    struct GreetingCat;
    struct WelcomeMsg;

    impl MessageContract for WelcomeMsg {
        type Catalogue = GreetingCat;
        type Arguments = NamedArgument<String, ()>;
        const CATALOGUE: &'static str = "greeting";
        const KEY: &'static str = "welcome";
        const FIELDS: &'static [&'static str] = &["name"];
    }

    fn assert_nonce_and_external_script() -> Result<(), Box<dyn Error>> {
        let nonce = ResponseNonce::new("AbCdEf0123456789+/==")?;
        let nonce_str = nonce.as_str();
        let builder = HtmlBuilder::from_response_nonce(&nonce);
        let region = RegionId(1);
        let mem = MemoryPlan::new(
            Bytes::new(32 * 1024),
            &[Partition {
                id: region,
                capacity: Bytes::new(16 * 1024),
            }],
        )?
        .policy(MemoryPolicy::BoundedAllocation)
        .prepare()?
        .seal();
        let buf = effect_html::render_to_buffer(
            &mem,
            region,
            html! {
                @doctype
                html lang="en" {
                    head {
                        meta charset="utf-8";
                        meta name="csp-nonce" content=(nonce_str);
                        script src="/app.js" nonce=(nonce_str) defer;
                        @inline_script(&builder, "window.__ready = true;")
                    }
                    body { p { "Secure" } }
                }
            },
            Bytes::new(4096),
        )?;
        let rendered = std::str::from_utf8(buf.as_slice())?;
        assert!(rendered.contains("<meta name=\"csp-nonce\" content=\"AbCdEf0123456789+/==\">"));
        assert!(rendered.contains("<script src=\"/app.js\" nonce=\"AbCdEf0123456789+/==\" defer></script>"));
        assert!(rendered.contains("<script nonce=\"AbCdEf0123456789+/==\">window.__ready = true;</script>"));
        Ok(())
    }

    struct LocalizationBundle {
        loc: Localization<GreetingCat, AppEnv>,
        services: LocalizationRuntimeMemory<GreetingCat>,
        startup: EffectConstruction<AppEnv, LocalizationError>,
        exec: PreparedScopedExecution<LocalizationError>,
    }

    struct PreparedLocalization {
        state: Arc<LocalizationBundle>,
        _memory: Memory<'static>,
    }

    fn build_greeting_localization() -> Result<Localization<GreetingCat, AppEnv>, Box<dyn Error>> {
        let en = CultureId::new("en")?;
        let selected = en.clone();
        let limits = CatalogLimits {
            bytes: nz(512)?,
            depth: nz(4)?,
            keys: nz(8)?,
            key_bytes: nz(64)?,
            value_bytes: nz(128)?,
            message_bytes: nz(128)?,
        };
        let resource = CatalogResource {
            identity: Arc::from("greeting"),
            culture: en.clone(),
            load: Arc::new(|| {
                effect_sync! {
                    body: || bytes::Bytes::from_static(br#"{"welcome":"Hello {name}!"}"#),
                }
            }),
        };
        let definition = CatalogDefinition::<GreetingCat, AppEnv>::new(
            "greeting",
            limits,
            vec![resource],
            vec![Contract::of::<WelcomeMsg>()],
        )?;
        let cultures = CultureSet::new(vec![en.clone()], Vec::new(), en)?;
        Ok(localization! {
            catalogue: definition,
            cultures: cultures,
            select_by: move |_| {
                let selected = selected.clone();
                effect_sync! {
                    body: move || CatalogSelection {
                        ui: selected.clone(),
                        formatting: selected.clone(),
                        vary: Arc::from([]),
                    },
                }
            },
            missing: MissingMessage::Fail,
        }?)
    }

    fn prepare_localization() -> Result<PreparedLocalization, Box<dyn Error>> {
        let loc = build_greeting_localization()?;
        let loc_region = RegionId(9);
        let loc_bytes = Bytes::new(16 * 1024 * 1024);
        let loc_prepared = MemoryPlan::new(
            loc_bytes,
            &[Partition {
                id: loc_region,
                capacity: loc_bytes,
            }],
        )?
        .metadata(loc_region)?
        .alignment(64)?
        .prepare()?;
        let loc_layout = Layout::from_size_align(32768, 64)?;
        let loc_recipes = loc_prepared.frames(loc_region, 96, loc_layout)?;
        let loc_frames = RunFrames::new(
            loc_prepared.frames(loc_region, 128, loc_layout)?,
            loc_prepared.frames(loc_region, 64, loc_layout)?,
        )?
        .with_cancellation(&loc_prepared, loc_region, 8, 8)?;
        let loc_cleanup = PreparedCleanupConfig::new(
            PreparedCleanupPool::<LocalizationError>::prepare(&loc_prepared, loc_region, 16, 8)?,
            loc_prepared.frames(
                loc_region,
                16,
                PreparedCleanupPool::<LocalizationError>::frame_layout(),
            )?,
        );
        let loc_scopes = effect_scope! {
            prepare_pool;
            memory: &loc_prepared,
            metadata: loc_region,
            scopes: 4,
            limits: PreparedScopeLimits { finalizers: 4, segments: 0 },
            callbacks: loc_prepared.frames(loc_region, 16, loc_layout)?,
            cleanup: loc_cleanup,
        }?;
        let exec: PreparedScopedExecution<LocalizationError> =
            effect_scope! { prepare_execution; scopes: &loc_scopes, frames: &loc_frames, }?;
        let gates = SemaphoreMemory::prepare(
            &loc_prepared,
            loc_region,
            NonZeroUsize::MIN,
            4,
            1,
            &loc_recipes,
        )?;
        let services = LocalizationRuntimeMemory::<GreetingCat>::prepare(
            &loc_prepared,
            loc_region,
            1,
            4,
            &gates,
            &loc_recipes,
            &exec,
        )?;
        let startup: EffectConstruction<AppEnv, LocalizationError> = effect! {
            construction;
            pool: &loc_recipes,
            on_capacity: LocalizationError::Memory,
        }?;
        Ok(PreparedLocalization {
            state: Arc::new(LocalizationBundle {
                loc,
                services,
                startup,
                exec,
            }),
            _memory: loc_prepared.seal(),
        })
    }

    fn build_localized_endpoint(
        loc_arc: Arc<LocalizationBundle>,
        rollback_flag: Arc<AtomicBool>,
    ) -> Endpoint<AppError, AppEnv> {
        endpoint! {
            let loc_arc = loc_arc.clone();
            let rollback_flag = rollback_flag.clone();
            let req = effect_server::server! { request; }?;
            let pinned = {
                let loc = loc_arc
                    .loc
                    .try_clone()
                    .map_err(|e| AppError::Html(HtmlError::Memory(e)));
                let services = loc_arc
                    .services
                    .try_clone()
                    .map_err(|e| AppError::Html(HtmlError::Memory(e)));
                let startup_c = loc_arc
                    .startup
                    .try_clone()
                    .map_err(|e| AppError::Html(HtmlError::Memory(e)));
                match (loc, services, startup_c) {
                    (Ok(loc), Ok(services), Ok(startup_c)) => {
                        let scoped_pin = effect_scope! {
                            storage: &loc_arc.startup,
                            execution: &loc_arc.exec,
                            body: move |scope| {
                                let req = req.try_clone();
                                effect! {
                                    bind;
                                    program: loc.scoped(scope, |e| e, &services, &startup_c),
                                    body: move |catalog| match req.as_ref().map_err(|e| *e).and_then(Request::try_clone) {
                                        Ok(r) => catalog.for_request(r),
                                        Err(e) => effect_from_result! { once; result: Err(LocalizationError::Memory(e)), },
                                    },
                                }
                            },
                        };
                        effect_map_error! {
                            program: scoped_pin,
                            map: |e: LocalizationError| AppError::Test(format!("localization: {e}")),
                        }
                    }
                    (Err(e), _, _) | (_, Err(e), _) | (_, _, Err(e)) => {
                        effect_from_result! { once; result: Err(e), }
                    }
                }
            }?;
            let bound = effect_try_sync! {
                once;
                body: move || {
                    let bound = message_arguments! {
                        message: Message::<WelcomeMsg>::new(),
                        field("name", String::from("<Alice & Bob>"));
                    }
                    .map_err(|e| AppError::Test(format!("bind: {e}")))?;

                    let r = RegionId(1);
                    let m = MemoryPlan::new(
                        Bytes::new(8192),
                        &[Partition { id: r, capacity: Bytes::new(4096) }],
                    )
                    .map_err(|e| AppError::Html(HtmlError::Memory(e)))?
                    .policy(MemoryPolicy::BoundedAllocation)
                    .prepare()
                    .map_err(|e| AppError::Html(HtmlError::Memory(e)))?
                    .seal();
                    let mut small = m.buffer(r, Bytes::new(14)).map_err(|e| AppError::Html(HtmlError::Memory(e)))?;
                    let mut sink = HtmlSink::writing(&mut small);
                    sink.write_escaped_text("keep:");
                    sink.write_localized_message(&pinned, &bound);
                    assert!(matches!(sink.finish(), Err(HtmlError::BudgetExceeded { .. })));
                    assert_eq!(small.as_slice(), b"keep:");
                    rollback_flag.store(true, Ordering::Release);
                    Ok((pinned, bound))
                },
            }?;
            let (pinned, bound) = bound;
            html_reply(html! {
                h1 { @localized(&pinned, &bound) }
            })?
        }
    }

    #[test]
    fn web_feature_binds_response_nonce_external_script_and_localized_rollback()
    -> Result<(), Box<dyn Error>> {
        let rt = Arc::new(
            tokio::runtime::Builder::new_multi_thread()
                .worker_threads(2)
                .enable_all()
                .build()?,
        );
        assert_nonce_and_external_script()?;
        let prepared_loc = prepare_localization()?;
        let rollback_ok = Arc::new(AtomicBool::new(false));
        let loc_ep = build_localized_endpoint(prepared_loc.state, rollback_ok.clone());

        let writer_fn: fn(
            &mut effect_server_web::rendering::PreparedHtmlWriter<'_>,
            &effect_html::elements::EmptyNode,
        ) -> Result<(), HtmlError> = html_web::write_into_prepared_writer;
        assert!(writer_fn as usize != 0);

        let router = router! { get("/localized", loc_ep); };
        let mounted = routes! { include(router); };
        let srv = server! {
            policy: server_policy(),
            environment: request_binding(),
            listen: SocketAddr::from((Ipv4Addr::LOCALHOST, 0)),
            protocols: HttpProtocols::Http1,
            routes: mounted,
        }?;
        let app = prepare_app(&rt, srv)?;
        let construction = effect! {
            construction;
            pool: &app.recipes,
            on_capacity: |mem| AppError::Html(HtmlError::Memory(mem)),
        }?;
        let run = server! {
            with_host;
            source: app.prepared_server,
            storage: &construction,
            execution: &app.execution,
            body: |host| {
                effect_try_future! {
                    once;
                    body: move |_| async move {
                        let resp = common::get_full(host.address, "/localized").await?;
                        assert_eq!(resp.status, StatusCode::OK, "/localized body: {}", resp.body);
                        assert_eq!(resp.body, "<h1>Hello &lt;Alice &amp; Bob&gt;!</h1>");
                        Ok::<(), Box<dyn Error + Send + Sync>>(())
                    },
                    on_error: |e| AppError::Test(e.to_string()),
                }
            },
        };
        let exit = rt.block_on(run?.run_with_frames(app.root_env.clone(), app.frames.try_clone()?));
        match exit {
            Exit::Success(res) => {
                assert!(
                    matches!(&*res, Exit::Success(())),
                    "web host body failed: {:?}",
                    *res
                );
            }
            Exit::Fail(never) => match never {},
            Exit::Die(defect) => return Err(format!("web host defect: {defect:?}").into()),
            Exit::Interrupted => return Err("web host interrupted".into()),
            Exit::FinalizationFailed(fin) => {
                return Err(format!("web host finalization failed: {fin:?}").into());
            }
        }
        assert!(rollback_ok.load(Ordering::Acquire));
        assert_eq!(app.output_pool.usage().active, 0);
        Ok(())
    }
}
