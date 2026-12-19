//! Integration tests for `effect_server_web::html` and `effect_server_web::rendering` on top of
//! `effect_html`:
//! 1. `ResponseNonce` extension extraction, `builder_from_response_nonce`,
//!    `builder_from_parts_with_response_nonce`, `UiSdkCspMeta`, external `<script src=...>`,
//!    and `@inline_script`.
//! 2. `PinnedCatalog` `LocalizedCatalog` implementation: `@localized(&pinned, &bound)` HTML
//!    escaping (`<Alice & Bob>` -> `&lt;Alice &amp; Bob&gt;`), atomic rollback on `BudgetExceeded`
//!    leaving prior buffer bytes intact, and `MissingMessage::Fail` mapping to
//!    `HtmlError::Localization`.
//! 3. `PreparedHtmlWriter::render_node` and `prepared_html_node` writing directly into regional
//!    `BufferLease`s with atomic rollback on `BudgetExceeded` and zero leaked slots.

use effect::memory::{
    Buffer, Bytes, FramePool, Memory, MemoryError, MemoryPlan, MemoryPolicy, Partition, RegionId,
    RunFrames, SlotPool,
};
use effect::{
    AdmissionCapacity, Cancellation, DiagnosticCapacity, DiagnosticOverflow, Diagnostics, Effect,
    EffectConstruction, Exit, PreparedCleanupConfig, PreparedCleanupPool, PreparedScopeLimits,
    PreparedScopedExecution, SemaphoreMemory, effect, effect_from_result, effect_future,
    effect_scope, effect_sync, effect_try_future, effect_try_sync, service,
};
use effect_html::demand::{HtmlBufferPoolDemand, HtmlRenderDemand};
use effect_html::error::HtmlError;
use effect_html::sink::HtmlSink;
use effect_html::ui_sdk::UiSdkCspMeta;
use effect_html::{HtmlNode, html, measure, render_to_buffer};
use effect_server::{
    BodyPolicy, Endpoint, HostPolicy, HttpProtocols, HttpStatus, PreparedEndpointBytePools,
    PreparedHostCapacity, PreparedHostExecutionDemand, PreparedRequestControlCapacity,
    PreparedRequestStorageCapacity, PreparedRequestStoragePool, PreparedResponseHeadersPool,
    PreparedServer, Reply, Request, RequestBinding, Server, ServerError, ServerPolicy, endpoint,
    reply, router, routes, server,
};
use effect_server_web::csp::ResponseNonce;
use effect_server_web::html::{
    builder_from_parts_with_response_nonce, builder_from_response_nonce, pinned_catalog,
    pinned_catalog_with_error, response_nonce, response_nonce_with_error,
};
use effect_server_web::localization::{
    CatalogDefinition, CatalogLimits, CatalogResource, CatalogSelection, Contract, CultureId,
    CultureSet, Localization, LocalizationError, LocalizationRuntimeMemory, Message,
    MessageContract, MissingMessage, NamedArgument, PinnedCatalog,
};
use effect_server_web::rendering::{prepared_html_into, prepared_html_node};
use effect_server_web::{localization, message_arguments};
use effect_tokio::{TokioBlocking, TokioClock, TokioProviders, TokioTasks};
use http::StatusCode;
use std::alloc::Layout;
use std::error::Error;
use std::fmt;
use std::net::{Ipv4Addr, SocketAddr};
use std::num::NonZeroUsize;
use std::sync::Arc;
use std::time::Duration;

#[derive(Debug)]
enum LiveError {
    Html(HtmlError),
    Http(ServerError),
    Test(String),
}

impl fmt::Display for LiveError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Html(err) => write!(f, "html: {err}"),
            Self::Http(err) => write!(f, "http: {err}"),
            Self::Test(msg) => write!(f, "test: {msg}"),
        }
    }
}

impl Error for LiveError {}

#[derive(effect::EffectEnvironment)]
#[effect_environment(
    request = request,
    tokio = &self.tokio_handle,
    server_error(error = LiveError, map = LiveError::Http),
    cancellation = self.request.cancellation(),
    clock(provider = TokioClock, get = &self.providers.clock),
    task_spawner(provider = TokioTasks, get = &self.providers.tasks),
    blocking_executor(provider = TokioBlocking, get = &self.providers.blocking),
)]
struct LiveEnv {
    tokio_handle: tokio::runtime::Handle,
    providers: Arc<TokioProviders>,
    request: Request,
}

fn nz(value: usize) -> Result<NonZeroUsize, Box<dyn Error>> {
    NonZeroUsize::new(value).ok_or_else(|| "expected positive bound".into())
}

fn empty_request() -> Result<Request, Box<dyn Error>> {
    Ok(Request::from_native(
        http::Request::new(axum::body::Body::empty()),
        Cancellation::try_new()?,
    )?)
}

fn build_runtime_and_env() -> Result<(Arc<tokio::runtime::Runtime>, Arc<LiveEnv>), Box<dyn Error>> {
    let rt = Arc::new(
        tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .enable_all()
            .build()?,
    );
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
        .map_err(|defect| defect.message().to_owned())?,
    );
    let env = Arc::new(LiveEnv {
        tokio_handle: rt.handle().clone(),
        providers,
        request: empty_request()?,
    });
    Ok((rt, env))
}

fn stop_providers(rt: &tokio::runtime::Runtime, env: &LiveEnv) -> Result<(), Box<dyn Error>> {
    rt.block_on(env.providers.tasks.stop()?.wait())?;
    rt.block_on(env.providers.blocking.stop()?.wait())?;
    Ok(())
}

fn prepare_reuse_pool(
    region: RegionId,
    slots: usize,
    each: usize,
) -> Result<(Memory<'static>, SlotPool<'static, Buffer<'static>>), Box<dyn Error>> {
    let demand = HtmlBufferPoolDemand::demand(nz(slots)?, nz(each)?)?;
    let total = demand
        .total_partition_bytes
        .checked_add(Bytes::new(64 * 1024))?;
    let prepared = MemoryPlan::new(
        total,
        &[Partition {
            id: region,
            capacity: demand.total_partition_bytes,
        }],
    )?
    .policy(MemoryPolicy::PreparedReuse)
    .prepare()?;
    let pool = prepared.buffers(region, slots, Bytes::new(each))?;
    Ok((prepared.seal(), pool))
}

#[test]
fn response_nonce_builder_ui_sdk_csp_meta_and_scripts() -> Result<(), Box<dyn Error>> {
    let request = empty_request()?;
    assert!(response_nonce(&request).is_none());
    assert_eq!(
        response_nonce_with_error(&request, || "missing-nonce").err(),
        Some("missing-nonce")
    );

    let nonce = ResponseNonce::new("AbCdEf0123456789+/==")?;
    request.insert_extension(nonce.clone());

    let found = response_nonce_with_error(&request, || "missing-nonce")?;
    assert_eq!(found.as_str(), nonce.as_str());

    let builder = builder_from_response_nonce(&found);
    let full = builder_from_parts_with_response_nonce(&found, "en-CA", "_csrf", "tok-123");
    assert_eq!(full.nonce(), nonce.as_str());
    assert_eq!(full.locale(), "en-CA");
    assert_eq!(full.csrf_field_name(), "_csrf");
    assert_eq!(full.csrf_token(), "tok-123");

    let doc = html! {
        @doctype
        html lang=(full.locale()) {
            head {
                meta charset="utf-8";
                UiSdkCspMeta nonce=(builder.nonce());
                script src="/assets/app.js" nonce=(builder.nonce()) defer;
                @inline_script(&builder, "window.__ready = true;")
            }
            body {
                form method="post" action="/save" {
                    @csrf(&full)
                    p { "Secure" }
                }
            }
        }
    };

    let measured = measure(doc, Bytes::new(4096))?;
    let demand = HtmlRenderDemand::exact_fit(measured.bytes)?;
    let region = RegionId(1);
    let total = demand.partition_bytes.checked_add(Bytes::new(64 * 1024))?;
    let memory = MemoryPlan::new(
        total,
        &[Partition {
            id: region,
            capacity: demand.partition_bytes,
        }],
    )?
    .policy(MemoryPolicy::BoundedAllocation)
    .prepare()?
    .seal();

    {
        let buf = render_to_buffer(&memory, region, doc, measured.bytes)?;
        let rendered = std::str::from_utf8(buf.as_slice())?;
        assert!(rendered.starts_with("<!DOCTYPE html><html lang=\"en-CA\">"));
        assert!(rendered.contains("<meta property=\"csp-nonce\" nonce=\"AbCdEf0123456789+/==\">"));
        assert!(rendered.contains(
            "<script src=\"/assets/app.js\" nonce=\"AbCdEf0123456789+/==\" defer></script>"
        ));
        assert!(
            rendered.contains(
                "<script nonce=\"AbCdEf0123456789+/==\">window.__ready = true;</script>"
            )
        );
        assert!(rendered.contains("<input type=\"hidden\" name=\"_csrf\" value=\"tok-123\">"));
    }
    assert_eq!(memory.usage(region)?.active_backing, Bytes::new(0));
    Ok(())
}

// ---------------------------------------------------------------------------
// LocalizedCatalog integration with PinnedCatalog + atomic rollback
// ---------------------------------------------------------------------------

struct GreetingCat;
struct WelcomeMsg;
struct MissingMsg;

impl MessageContract for WelcomeMsg {
    type Catalogue = GreetingCat;
    type Arguments = NamedArgument<String, ()>;
    const CATALOGUE: &'static str = "greeting";
    const KEY: &'static str = "welcome";
    const FIELDS: &'static [&'static str] = &["name"];
}

impl MessageContract for MissingMsg {
    type Catalogue = GreetingCat;
    type Arguments = ();
    const CATALOGUE: &'static str = "greeting";
    const KEY: &'static str = "absent";
    const FIELDS: &'static [&'static str] = &[];
}

struct LocalizationFixture {
    _memory: Memory<'static>,
    frames: RunFrames,
    execution: PreparedScopedExecution<LocalizationError>,
    services: LocalizationRuntimeMemory<GreetingCat>,
    startup: EffectConstruction<LiveEnv, LocalizationError>,
}

fn prepare_localization_fixture() -> Result<LocalizationFixture, Box<dyn Error>> {
    const REGION: RegionId = RegionId(201);
    let capacity = Bytes::new(32 * 1024 * 1024);
    let prepared = MemoryPlan::new(
        capacity,
        &[Partition {
            id: REGION,
            capacity,
        }],
    )?
    .metadata(REGION)?
    .alignment(64)?
    .prepare()?;
    let layout = Layout::from_size_align(32 * 1024, 64)?;
    let recipes = prepared.frames(REGION, 96, layout)?;
    let work = prepared.frames(REGION, 256, layout)?;
    let cleanup_work = prepared.frames(REGION, 64, layout)?;
    let frames = RunFrames::new(work, cleanup_work)?.with_cancellation(&prepared, REGION, 8, 8)?;
    let cleanup = PreparedCleanupConfig::new(
        PreparedCleanupPool::<LocalizationError>::prepare(&prepared, REGION, 16, 8)?,
        prepared.frames(
            REGION,
            16,
            PreparedCleanupPool::<LocalizationError>::frame_layout(),
        )?,
    );
    let scopes = effect_scope! {
        prepare_pool;
        memory: &prepared,
        metadata: REGION,
        scopes: 3,
        limits: PreparedScopeLimits { finalizers: 1, segments: 0 },
        callbacks: prepared.frames(REGION, 16, layout)?,
        cleanup: cleanup,
    }?;
    let execution = effect_scope! { prepare_execution; scopes: &scopes, frames: &frames, }?;
    let gates = SemaphoreMemory::prepare(&prepared, REGION, NonZeroUsize::MIN, 4, 1, &recipes)?;
    let services = LocalizationRuntimeMemory::<GreetingCat>::prepare(
        &prepared, REGION, 1, 4, &gates, &recipes, &execution,
    )?;
    let startup = effect! {
        construction;
        pool: &recipes,
        on_capacity: LocalizationError::Memory,
    }?;
    Ok(LocalizationFixture {
        _memory: prepared.seal(),
        frames,
        execution,
        services,
        startup,
    })
}

fn build_greeting_localization() -> Result<Localization<GreetingCat, LiveEnv>, Box<dyn Error>> {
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
    let definition = CatalogDefinition::<GreetingCat, LiveEnv>::new(
        "greeting",
        limits,
        vec![resource],
        vec![Contract::of::<WelcomeMsg>(), Contract::of::<MissingMsg>()],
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

fn pin_greeting_catalog(
    rt: &tokio::runtime::Runtime,
    env: &Arc<LiveEnv>,
    fixture: &LocalizationFixture,
    request: &Request,
) -> Result<PinnedCatalog<GreetingCat>, Box<dyn Error>> {
    let loc = build_greeting_localization()?;
    let req = request.try_clone()?;
    let outer = fixture.startup.try_clone()?;
    let startup = fixture.startup.try_clone()?;
    let services = fixture.services.try_clone()?;
    let program = effect_scope! {
        storage: &outer,
        execution: &fixture.execution,
        body: move |scope| {
            let req = req.try_clone();
            effect! {
                bind;
                program: loc.scoped(scope, std::convert::identity, &services, &startup),
                body: move |catalog| {
                    let req = req.as_ref().map_err(|err| *err).and_then(Request::try_clone);
                    effect_future! {
                        exit_with_context;
                        body: move |environment: Arc<LiveEnv>, context| {
                            let catalog = catalog.try_clone().map_err(LocalizationError::Memory);
                            let req = req
                                .as_ref()
                                .map_err(|err| *err)
                                .and_then(Request::try_clone)
                                .map_err(LocalizationError::Memory);
                            async move {
                                let catalog = match catalog {
                                    Ok(c) => c,
                                    Err(err) => return Exit::Fail(err),
                                };
                                let req = match req {
                                    Ok(r) => r,
                                    Err(err) => return Exit::Fail(err),
                                };
                                context.run(catalog.for_request(req), environment).await
                            }
                        },
                    }
                },
            }
        },
    };
    let outcome = rt.block_on(program.run_with_frames(env.clone(), fixture.frames.try_clone()?));
    match outcome {
        Exit::Success(pinned) => Ok(pinned),
        Exit::Fail(err) => Err(Box::new(err)),
        Exit::Die(defect) => Err(format!("localization defect: {}", defect.message()).into()),
        Exit::Interrupted => Err("localization interrupted".into()),
        Exit::FinalizationFailed(fin) => Err(format!("localization finalization: {fin:?}").into()),
    }
}

#[test]
fn pinned_catalog_localized_escaping_and_budget_exceeded_rollback() -> Result<(), Box<dyn Error>> {
    let (rt, env) = build_runtime_and_env()?;
    let fixture = prepare_localization_fixture()?;
    let request = empty_request()?;
    assert!(pinned_catalog::<GreetingCat>(&request).is_none());
    assert_eq!(
        pinned_catalog_with_error::<GreetingCat, _>(&request, || "missing-catalog").err(),
        Some("missing-catalog")
    );

    let pinned = pin_greeting_catalog(&rt, &env, &fixture, &request)?;
    request.insert_extension(pinned);
    let extracted = pinned_catalog_with_error::<GreetingCat, _>(&request, || "missing-catalog")?;
    let extracted_ref = &extracted;

    let bound = message_arguments! {
        message: Message::<WelcomeMsg>::new(),
        field("name", String::from("<Alice & Bob>"));
    }?;
    let bound_ref = &bound;
    let missing_bound = message_arguments! {
        message: Message::<MissingMsg>::new(),
    }?;
    let missing_bound_ref = &missing_bound;

    // 1. Escaped rendering via `@localized(extracted_ref, bound_ref)`.
    let heading = html! { h1 { @localized(extracted_ref, bound_ref) } };
    let measured = measure(heading, Bytes::new(256))?;
    let heading_demand = HtmlRenderDemand::exact_fit(measured.bytes)?;
    let missing_demand = HtmlRenderDemand::exact_fit(Bytes::new(32))?;
    let region = RegionId(202);
    let mem_cap = Bytes::new(
        heading_demand
            .partition_bytes
            .get()
            .max(missing_demand.partition_bytes.get()),
    );
    let total = mem_cap.checked_add(Bytes::new(64 * 1024))?;
    let html_memory = MemoryPlan::new(
        total,
        &[Partition {
            id: region,
            capacity: mem_cap,
        }],
    )?
    .policy(MemoryPolicy::BoundedAllocation)
    .prepare()?
    .seal();

    let rendered_buf = render_to_buffer(&html_memory, region, heading, measured.bytes)?;
    assert_eq!(
        std::str::from_utf8(rendered_buf.as_slice())?,
        "<h1>Hello &lt;Alice &amp; Bob&gt;!</h1>"
    );
    drop(rendered_buf);

    // 2. Atomic rollback on `BudgetExceeded`: `"keep:"` (5B) + `"Hello "` (6B) fit in 14B,
    //    then `"&lt;Alice &amp; Bob&gt;!"` overflows; `effect_drop_guard!` rolls back `"Hello "`,
    //    leaving `"keep:"` completely intact.
    let mut small = html_memory.buffer(region, Bytes::new(14))?;
    let mut sink = HtmlSink::writing(&mut small);
    sink.write_escaped_text("keep:");
    let localized_node = html! { @localized(extracted_ref, bound_ref) };
    localized_node.render_into(&mut sink);
    assert!(matches!(sink.finish(), Err(HtmlError::BudgetExceeded { .. })));
    assert_eq!(small.as_slice(), b"keep:");
    drop(small);

    // 3. Missing key under `MissingMessage::Fail` maps to `HtmlError::Localization` and preserves prefix.
    let mut missing_buf = html_memory.buffer(region, Bytes::new(32))?;
    let mut missing_sink = HtmlSink::writing(&mut missing_buf);
    missing_sink.write_escaped_text("keep:");
    let missing_node = html! { @localized(extracted_ref, missing_bound_ref) };
    missing_node.render_into(&mut missing_sink);
    assert_eq!(missing_sink.finish(), Err(HtmlError::Localization));
    assert_eq!(missing_buf.as_slice(), b"keep:");
    drop(missing_buf);

    assert_eq!(html_memory.usage(region)?.active_backing, Bytes::new(0));
    stop_providers(&rt, &env)?;
    Ok(())
}

// ---------------------------------------------------------------------------
// PreparedHtmlWriter::render_node & prepared_html_node regional lease tests
// ---------------------------------------------------------------------------

#[test]
fn prepared_html_writer_render_node_and_budget_exceeded_rollback() -> Result<(), Box<dyn Error>> {
    // 1. Success path writing directly into a regional BufferLease.
    let (_mem, pool) = prepare_reuse_pool(RegionId(301), 2, 256)?;
    {
        let lease = pool.try_checkout()?;
        let reply = prepared_html_into::<_, LiveError, ()>(
            lease,
            "<Ada & Bob>",
            |name, writer| {
                writer.write_text("prefix:").map_err(LiveError::Http)?;
                writer
                    .render_node(&html! { p data-kind="ok" { "Hi " (name) } })
                    .map_err(LiveError::Html)
            },
            LiveError::Http,
        )?;
        let finite = reply.into_finite(nz(256)?)?;
        assert_eq!(finite.status, StatusCode::OK);
        assert_eq!(
            finite
                .headers
                .get(http::header::CONTENT_TYPE)
                .and_then(|v| v.to_str().ok()),
            Some("text/html; charset=utf-8")
        );
        assert_eq!(
            finite.bytes.as_ref(),
            b"prefix:<p data-kind=\"ok\">Hi &lt;Ada &amp; Bob&gt;</p>"
        );
    }
    assert_eq!(pool.usage().active, 0);

    // 2. BudgetExceeded rollback preserves prior buffer bytes cleanly.
    let (_small_mem, small_pool) = prepare_reuse_pool(RegionId(302), 2, 16)?;
    {
        let lease = small_pool.try_checkout()?;
        let reply = prepared_html_into::<_, LiveError, ()>(
            lease,
            (),
            |(), writer| {
                writer.write_text("keep:").map_err(LiveError::Http)?;
                let overflow =
                    writer.render_node(&html! { p { "this payload exceeds sixteen bytes" } });
                assert!(matches!(overflow, Err(HtmlError::BudgetExceeded { .. })));
                Ok(())
            },
            LiveError::Http,
        )?;
        let finite = reply.into_finite(nz(16)?)?;
        assert_eq!(finite.bytes.as_ref(), b"keep:");
    }
    assert_eq!(small_pool.usage().active, 0);
    Ok(())
}

// ---------------------------------------------------------------------------
// Live PreparedServer test for `prepared_html_node` (success + BudgetExceeded)
// ---------------------------------------------------------------------------

struct PreparedLiveApp {
    root_env: Arc<LiveEnv>,
    output_pool: SlotPool<'static, Buffer<'static>>,
    recipes: FramePool<'static>,
    frames: RunFrames,
    execution: PreparedScopedExecution<LiveError>,
    prepared_server: PreparedServer<LiveError, LiveEnv>,
    _memory: Memory<'static>,
}

fn error_reply(err: &LiveError) -> Effect<Reply<LiveError, LiveEnv>, LiveError, LiveEnv> {
    let (status, body) = if matches!(err, LiveError::Html(HtmlError::BudgetExceeded { .. })) {
        (
            StatusCode::UNPROCESSABLE_ENTITY,
            String::from("budget-exceeded"),
        )
    } else {
        (StatusCode::INTERNAL_SERVER_ERROR, err.to_string())
    };
    effect_try_sync! {
        once;
        body: move || {
            let status = HttpStatus::new(status)?;
            Ok(reply! { status: status, text(body); })
        },
        on_error: LiveError::Http,
    }
}

fn live_server_policy() -> Result<ServerPolicy<LiveError, LiveEnv>, Box<dyn Error>> {
    Ok(server! {
        policy;
        body_policy: BodyPolicy {
            frames: nz(8)?,
            chunk_bytes: nz(4096)?,
        },
        host_policy: HostPolicy {
            drain: Duration::from_secs(2),
        },
        native_error: LiveError::Http,
        on_error: |err| error_reply(&err),
    })
}

fn live_request_binding() -> RequestBinding<LiveError, LiveEnv> {
    server! {
        request_binding;
        body: |request: Request| {
            effect! {
                bind;
                program: service! {
                    env: move |root: &LiveEnv| -> Result<Arc<LiveEnv>, LiveError> {
                        let req = request
                            .try_clone()
                            .map_err(|mem| LiveError::Html(HtmlError::Memory(mem)))?;
                        Ok(Arc::new(LiveEnv {
                            tokio_handle: root.tokio_handle.clone(),
                            providers: root.providers.clone(),
                            request: req,
                        }))
                    },
                },
                body: |res| effect_from_result! { once; result: res, },
            }
        },
    }
}

fn configure_live_server(
    srv: Server<LiveError, LiveEnv>,
    prepared: &effect::memory::PreparedMemory<'static>,
    runtime_region: RegionId,
    byte_pools: Arc<PreparedEndpointBytePools>,
) -> Result<PreparedServer<LiveError, LiveEnv>, Box<dyn Error>> {
    let host_cap = PreparedHostCapacity {
        connections: 16,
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
        PreparedServer::<LiveError, LiveEnv>::result_frame_layout::<()>(),
    )?;
    let host_cleanup = PreparedCleanupConfig::new(
        PreparedCleanupPool::<LiveError>::prepare_with_return_listeners(
            prepared,
            runtime_region,
            64,
            8,
            1,
        )?,
        prepared.frames_with_return_listeners(
            runtime_region,
            64,
            PreparedCleanupPool::<LiveError>::frame_layout(),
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
            requests: 16,
            snapshots: 64,
        },
    )?;
    let resp_headers = Arc::new(PreparedResponseHeadersPool::prepare(
        prepared,
        runtime_region,
        16,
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

fn prepare_live_app(
    root_env: Arc<LiveEnv>,
    srv: Server<LiveError, LiveEnv>,
) -> Result<PreparedLiveApp, Box<dyn Error>> {
    let output_slots = nz(4)?;
    let output_bytes = nz(64)?;
    let output_demand = HtmlBufferPoolDemand::demand(output_slots, output_bytes)?;
    let (output_region, runtime_region) = (RegionId(401), RegionId(402));
    let runtime_cap = Bytes::new(48 * 1024 * 1024);
    let total = output_demand
        .total_partition_bytes
        .checked_add(runtime_cap)?
        .checked_add(Bytes::new(64 * 1024))?;
    let prepared = MemoryPlan::new(
        total,
        &[
            Partition {
                id: output_region,
                capacity: output_demand.total_partition_bytes,
            },
            Partition {
                id: runtime_region,
                capacity: runtime_cap,
            },
        ],
    )?
    .metadata(runtime_region)?
    .alignment(64)?
    .prepare()?;

    let recipe_layout = Layout::from_size_align(4096, 64)?;
    let recipes = prepared.frames(runtime_region, 256, recipe_layout)?;
    let frame_layout = Layout::from_size_align(32 * 1024, 64)?;
    let frames = RunFrames::new(
        prepared.frames(runtime_region, 256, frame_layout)?,
        prepared.frames(runtime_region, 256, frame_layout)?,
    )?
    .with_cancellation(&prepared, runtime_region, 64, 64)?
    .with_child_cancellation_groups(&prepared, runtime_region, 32, 32, nz(16)?, nz(16)?)?;
    let output_pool = prepared.buffers(
        output_region,
        output_slots.get(),
        Bytes::new(output_bytes.get()),
    )?;
    let byte_pools = Arc::new(PreparedEndpointBytePools::output_only(
        output_pool.try_clone()?,
    ));
    let scope_cleanup = PreparedCleanupConfig::new(
        PreparedCleanupPool::<LiveError>::prepare(&prepared, runtime_region, 64, 16)?,
        prepared.frames(
            runtime_region,
            64,
            PreparedCleanupPool::<LiveError>::frame_layout(),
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
    let prepared_server = configure_live_server(srv, &prepared, runtime_region, byte_pools)?;

    Ok(PreparedLiveApp {
        root_env,
        output_pool,
        recipes,
        frames,
        execution,
        prepared_server,
        _memory: prepared.seal(),
    })
}

struct RawHttpResponse {
    status_line: String,
    headers: String,
    body: String,
}

async fn http_get(
    addr: SocketAddr,
    path: &str,
) -> Result<RawHttpResponse, Box<dyn Error + Send + Sync>> {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    let exchange = async {
        let mut stream = tokio::net::TcpStream::connect(addr).await?;
        let request =
            format!("GET {path} HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n");
        stream.write_all(request.as_bytes()).await?;
        let mut raw = Vec::new();
        stream.read_to_end(&mut raw).await?;
        let split = raw
            .windows(4)
            .position(|window| window == b"\r\n\r\n")
            .ok_or("missing HTTP header terminator")?;
        let head_bytes = raw.get(..split).ok_or("header slice out of bounds")?;
        let body_bytes = raw.get(split + 4..).ok_or("body slice out of bounds")?;
        let head = std::str::from_utf8(head_bytes)?;
        let body = std::str::from_utf8(body_bytes)?.to_owned();
        let (status_line, headers) = head.split_once("\r\n").ok_or("missing HTTP status line")?;
        Ok::<RawHttpResponse, Box<dyn Error + Send + Sync>>(RawHttpResponse {
            status_line: status_line.to_owned(),
            headers: headers.to_ascii_lowercase(),
            body,
        })
    };
    tokio::time::timeout(Duration::from_secs(5), exchange)
        .await
        .map_err(|_| "HTTP request timed out")?
}

fn build_live_node_server() -> Result<Server<LiveError, LiveEnv>, Box<dyn Error>> {
    let ok_ep: Endpoint<LiveError, LiveEnv> = endpoint! {
        let request = server! { request; }?;
        effect_try_sync! {
            once;
            body: move || {
                prepared_html_node(
                    &request,
                    "<Alice & Bob>",
                    |name| Ok(html! { p { "Hi " (name) } }),
                    LiveError::Html,
                    LiveError::Http,
                )
            },
        }?
    };
    let overflow_ep: Endpoint<LiveError, LiveEnv> = endpoint! {
        let request = server! { request; }?;
        effect_try_sync! {
            once;
            body: move || {
                prepared_html_node(
                    &request,
                    (),
                    |()| {
                        Ok(html! {
                            p { "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789" }
                        })
                    },
                    LiveError::Html,
                    LiveError::Http,
                )
            },
        }?
    };
    let r = router! {
        get("/ok", ok_ep);
        get("/overflow", overflow_ep);
    };
    let mounted = routes! { include(r); };
    let policy = live_server_policy()?;
    Ok(server! {
        policy: policy,
        environment: live_request_binding(),
        listen: SocketAddr::from((Ipv4Addr::LOCALHOST, 0)),
        protocols: HttpProtocols::Http1,
        routes: mounted,
    }?)
}

async fn assert_live_node_endpoints(addr: SocketAddr) -> Result<(), Box<dyn Error + Send + Sync>> {
    let ok_resp = http_get(addr, "/ok").await?;
    assert!(
        ok_resp.status_line.starts_with("HTTP/1.1 200"),
        "unexpected status: {} (body: {})",
        ok_resp.status_line,
        ok_resp.body
    );
    assert!(
        ok_resp
            .headers
            .contains("content-type: text/html; charset=utf-8"),
        "missing html content-type: {}",
        ok_resp.headers
    );
    assert_eq!(ok_resp.body, "<p>Hi &lt;Alice &amp; Bob&gt;</p>");

    let over_resp = http_get(addr, "/overflow").await?;
    assert!(
        over_resp.status_line.starts_with("HTTP/1.1 422"),
        "expected 422 on BudgetExceeded, got: {}",
        over_resp.status_line
    );
    assert_eq!(over_resp.body, "budget-exceeded");
    Ok(())
}

#[test]
fn prepared_html_node_renders_into_regional_lease_and_rolls_back_on_budget_exceeded()
-> Result<(), Box<dyn Error>> {
    // 1. Bare Request without a prepared output buffer reports UnsupportedRunContract.
    let bare = empty_request()?;
    let missing_buf = prepared_html_node::<_, _, LiveError, ()>(
        &bare,
        (),
        |()| Ok(html! { p { "hello" } }),
        LiveError::Html,
        LiveError::Http,
    );
    assert!(matches!(
        missing_buf,
        Err(LiveError::Http(ServerError::Memory(
            MemoryError::UnsupportedRunContract
        )))
    ));

    // 2. Live PreparedServer with 64-byte regional output leases proves success + BudgetExceeded rollback.
    let (rt, env) = build_runtime_and_env()?;
    let srv = build_live_node_server()?;
    let app = prepare_live_app(env.clone(), srv)?;
    let construction = effect! {
        construction;
        pool: &app.recipes,
        on_capacity: |mem| LiveError::Html(HtmlError::Memory(mem)),
    }?;
    let scenario = server! {
        with_host;
        source: app.prepared_server,
        storage: &construction,
        execution: &app.execution,
        body: |host| {
            effect_try_future! {
                once;
                body: move |_| assert_live_node_endpoints(host.address),
                on_error: |err| LiveError::Test(err.to_string()),
            }
        },
    };
    let exit = rt.block_on(scenario?.run_with_frames(app.root_env.clone(), app.frames.try_clone()?));
    match exit {
        Exit::Success(res) => {
            assert!(
                matches!(&*res, Exit::Success(())),
                "prepared_html_node live host body failed: {:?}",
                *res
            );
        }
        Exit::Fail(never) => match never {},
        Exit::Die(defect) => return Err(format!("live host defect: {defect:?}").into()),
        Exit::Interrupted => return Err("live host interrupted".into()),
        Exit::FinalizationFailed(fin) => {
            return Err(format!("live host finalization failed: {fin:?}").into());
        }
    }
    assert_eq!(app.output_pool.usage().active, 0);
    assert_eq!(app.frames.usage().work.active, 0);
    stop_providers(&rt, &env)?;
    Ok(())
}
