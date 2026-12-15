//! Replay a ticket's recorded status timeline to the customer's phone, with native tracing.
//!
//! Supply a UTF-8 CSV with no header: `elapsed_ms,status`, in increasing time order.
//! Accepted statuses: `accepted`, `preparing`, `ready`. For example, rows
//! `0,accepted`, `400,preparing`, `800,ready` produce those three SSE updates.
//! Run: `cargo +1.100.0 run -p effect-otel --features server --example watch_order_progress -- 127.0.0.1:8080 HISTORY.csv 256 32 32 16 8 5000 inline`.
//! Read: `curl -N http://127.0.0.1:8080/orders/104/events`. The final argument
//! selects one writer (`inline`, `extracted`, or `body`) for the same route.
//! The composition root funds a bounded recipe pool. Its descriptor does not provide
//! an execution `RunFrames` budget for stored Effects; execution storage remains an
//! explicit requirement of the selected host/interpreter path.
//! The timeline is input data; this example does not prepare physical drinks.
//! Frame/cursor bytes, active spans, metric descriptors, series and drain/shutdown
//! milliseconds are positive caller-selected limits. Disconnect releases the
//! subscription. Ctrl-C drains the host and shuts down its owned native exporters.
//! Optional traceparent/baggage headers carry the caller's distributed context.

#[path = "../../effect/examples/support/program_memory.rs"]
#[allow(
    clippy::redundant_pub_crate,
    reason = "Shared example helper module included across workspace crates"
)]
/// Shared example program-memory setup and bootstrap allocation accounting.
mod program_memory;

use effect::{
    effect_from_result, effect_future, effect_scope, effect_stream_for_each, effect_try_future,
};
/// Shared cafe example environment, provider configuration, and explicit telemetry storage.
mod cafe_telemetry;
use cafe_telemetry::{CafeError, Environment as CafeEnvironment, TelemetryCapacity};
use effect::memory::{Bytes, FramePool, MemoryError, MemoryPlan, Partition, RegionId};
use effect::span;
use effect::stream;
use effect::{Effect, EffectConstruction, Exit, LogLevel, Stream, effect, effect_scope_acquire};
use effect_otel::effect_sync;
use effect_otel::effect_try_sync;
use effect_otel::server::{RequestHooks, RequestSpan};
use effect_otel::{Propagation, ProviderFactories, ShutdownPolicy, otel};
use effect_server::stream as server_stream;
use effect_server::{
    BodyPolicy, BodyWriter, Endpoint, HostPolicy, HttpProtocols, SsePolicy, SseRecord, endpoint,
    reply, router, server,
};
use std::io::Write;
use std::num::{NonZeroU64, NonZeroUsize};
use std::sync::{
    Arc,
    atomic::{AtomicUsize, Ordering},
};
use std::time::Duration;

/// This example's composition root retains its caller-funded recipe pool while
/// preserving the shared café services and request cancellation projection.
#[derive(effect_server::EffectEnvironment)]
#[effect_environment(
    tokio = self.providers.runtime.handle(),
    server_error(error = CafeError, map = CafeError::Server),
    clock(provider = effect_tokio::TokioClock, get = &self.providers.clock),
    tracer = &self.providers.tracer,
    otel = &self.providers.otel,
    cancellation = &self.providers.cancellation,
    task_spawner(provider = effect_tokio::TokioTasks, get = &self.providers.tasks),
    blocking_executor(provider = effect_tokio::TokioBlocking, get = &self.providers.blocking),
)]
/// Capability environment retaining the providers and storage used by this example or test.
struct Environment {
    /// Native provider capabilities retained together for ordered shutdown.
    providers: CafeEnvironment,
    /// Prepared construction storage retained for workflow recipes.
    recipes: Arc<FramePool<'static>>,
}
impl Environment {
    /// Construct the configured local fixture or adapter with its required retained resources.
    fn new(
        runtime: Arc<tokio::runtime::Runtime>,
        providers: effect_otel::BorrowedProviders,
        capacity: TelemetryCapacity,
        recipes: Arc<FramePool<'static>>,
        memory: &effect::memory::PreparedMemory<'static>,
        region: RegionId,
    ) -> Result<Self, String> {
        let providers =
            CafeEnvironment::new(runtime, providers, capacity, memory, region, &recipes)?;
        Ok(Self { providers, recipes })
    }

    /// Fallibly clone the example environment handles.
    fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            providers: self.providers.try_clone()?,
            recipes: Arc::clone(&self.recipes),
        })
    }
}
impl std::ops::Deref for Environment {
    /// Underlying resource exposed through this ownership wrapper.
    type Target = CafeEnvironment;
    /// Borrow the selected retained resource without changing its ownership state.
    fn deref(&self) -> &Self::Target {
        &self.providers
    }
}
impl std::ops::DerefMut for Environment {
    /// Borrow the wrapped cafe environment mutably without replacing its retained storage.
    fn deref_mut(&mut self) -> &mut Self::Target {
        &mut self.providers
    }
}
/// Map prepared storage refusal into the cafe example’s domain error.
const fn storage_error(error: MemoryError) -> CafeError {
    CafeError::Server(effect_server::ServerError::Memory(error))
}

/// Reusable lazy status recipe: annotate and emit only when reached, then move
/// the status into the stream. Errors and native context remain those of the caller.
fn publish_status(
    status: &'static str,
    event: &'static str,
) -> Effect<String, CafeError, Environment> {
    effect! {
        otel! { tag; key: "order.status", value: status, }?;
        otel! { event; name: event, }?;
        status.to_owned()
    }
}

/// Prepared recipe and runtime storage retained for status-update iterations.
struct UpdateMemory {
    /// Application-provided record body retained for native emission.
    body: effect::StreamBodyMemory<String, CafeError>,
    /// Retained control backing used to admit instrumentation operations.
    control: Arc<program_memory::ScopedExecution<Environment, CafeError>>,
}

/// Open subscriptions are real scope-owned registrations, not response construction counters.
fn order_updates(
    construction: Arc<EffectConstruction<Environment, CafeError>>,
    memory: Arc<UpdateMemory>,
    history: Arc<[StatusRecord]>,
    subscriptions: Arc<AtomicUsize>,
) -> Stream<String, CafeError, Environment> {
    stream! {
        open: move |scope| {
        let opened = subscriptions.clone();
        let acquired = effect_sync! {
            body {
            opened.fetch_add(1, Ordering::AcqRel);
            opened.clone()
            },
        };
        let timeline = history.clone();
        let clock_storage = construction.clone();
        let source: Stream<String, CafeError, Environment> = stream! {
            body; storage: construction.as_ref(), memory: &memory.body, body: {
            let timeline = timeline.clone();
            let clock_storage = clock_storage.clone();
            let mut previous = Duration::ZERO;
            for record in timeline.iter() {
                effect! { sleep; storage: clock_storage.as_ref(), duration: record.elapsed.saturating_sub(previous), }?;
                previous = record.elapsed;
                let status = record.status;
                let update = otel! { name: "cafe.order.recorded-status", effect: publish_status(status.label(), status.event()) }?;
                yield update;
            }
            },
        };
        let source_scope = Arc::new(scope);
        effect! {
            let source_scope = Arc::clone(&source_scope);
            let acquired = acquired.clone();
            let source = source.clone();
            let acquire_scope = effect_from_result! {
                once;
                result: source_scope.try_clone(),
                on_error: storage_error,
            }?;
            effect_scope_acquire! {
                scope: acquire_scope, acquire: acquired,
                release: |registered: Arc<AtomicUsize>| effect_sync! {
                    once; body: move || { registered.fetch_sub(1, Ordering::AcqRel); },
                },
            }?;
            let open_scope = effect_from_result! {
                once;
                result: source_scope.try_clone(),
                on_error: storage_error,
            }?;
            stream! { open_in; stream: source, scope: open_scope, }?
        }
    }, }
}

/// Inline writing uses the core pull-driven source and awaited SSE/flush boundaries.
fn watch_order(
    construction: Arc<EffectConstruction<Environment, CafeError>>,
    memory: Arc<UpdateMemory>,
    history: Arc<[StatusRecord]>,
    subscriptions: Arc<AtomicUsize>,
    sse: SsePolicy,
) -> Endpoint<CafeError, Environment> {
    endpoint! {
        let body = server_stream! {
            source: order_updates(construction.clone(), memory.clone(), history.clone(), subscriptions.clone()),
            write |update, writer| {
                let update: String = update;
                let writer: effect_server::BodyWriter<CafeError, Environment> = writer;
                // Transfer the payload once; only descriptions and sink handles are shared.
                let update_once: Effect<String, CafeError, Environment> = effect_sync! {
                    once; body { update },
                };
                otel! {
                    name: "cafe.order.update", body {
                    let writer = writer.clone();
                    let update_once = update_once.clone();
                    let update = update_once?;
                    otel! { tag; key: "order.id", value: "104", }?;
                    server_stream! {
                        sse; writer: writer,
                        record: SseRecord { event: Some("order-status".into()), id: None, retry: None, data: update },
                        policy: sse,
                    }?;
                    span! { name: "cafe.flush-status", effect: server_stream! { flush; writer: writer, } }?;
                }}?;
            }
        };
        reply! { sse(body); }
    }
}

/// Reusable typed writer recipe: move one status into a frame, then await flush.
fn write_status(
    update: String,
    writer: BodyWriter<CafeError, Environment>,
    sse: SsePolicy,
) -> Effect<(), CafeError, Environment> {
    let frame = server_stream! {
        sse; writer: writer,
        record: SseRecord {
            event: Some("order-status".into()),
            id: None,
            retry: None,
            data: update,
        },
        policy: sse,
    };
    effect! {
        let frame = frame.clone();
        let writer = writer.clone();
        frame?;
        server_stream! { flush; writer: writer, }?;
    }
}

/// Extracted writer callback keeps the same pull, write and subscription ownership.
fn watch_notifications(
    construction: Arc<EffectConstruction<Environment, CafeError>>,
    memory: Arc<UpdateMemory>,
    history: Arc<[StatusRecord]>,
    subscriptions: Arc<AtomicUsize>,
    sse: SsePolicy,
) -> Endpoint<CafeError, Environment> {
    endpoint! {
        let body = server_stream! {
            source: order_updates(construction.clone(), memory.clone(), history.clone(), subscriptions.clone()),
            write: move |update, writer| write_status(update, writer, sse),
        };
        reply! { sse(body); }
    }
}

/// Body form runs the same scoped source; the Effect owns each awaited write/flush.
/// Core `run_for_each` releases the subscription on exhaustion or interruption.
fn watch_progress(
    construction: Arc<EffectConstruction<Environment, CafeError>>,
    memory: Arc<UpdateMemory>,
    history: Arc<[StatusRecord]>,
    subscriptions: Arc<AtomicUsize>,
    sse: SsePolicy,
) -> Endpoint<CafeError, Environment> {
    endpoint! {
        let construction = construction.clone();
        let subscriptions = subscriptions.clone();
        let history = history.clone();
        let memory = memory.clone();
        let body = server_stream! {
            body: move |writer: BodyWriter<CafeError, Environment>| {
                let updates = order_updates(construction.clone(), memory.clone(), history.clone(), subscriptions.clone());
                effect_stream_for_each! {
                    stream: updates, storage: construction.as_ref(), execution: &memory.control.execution,
                    body: move |update| write_status(update, writer.clone(), sse),
                }
            },
        };
        reply! { sse(body); }
    }
}

/// Caller-selected writer form; only one endpoint is mounted in each run.
#[derive(Clone, Copy)]
enum WriterMode {
    /// Write each update in the stream callback.
    Inline,
    /// Reuse the extracted typed frame writer.
    Extracted,
    /// The body Effect owns traversal and its writes.
    Body,
}
/// One actual recorded state and its elapsed timestamp.
struct StatusRecord {
    /// Time since this ticket's recorded acceptance.
    elapsed: Duration,
    /// State reported by the stored timeline.
    status: Status,
}
/// Stored vocabulary, separate from the runtime or tracing configuration.
#[derive(Clone, Copy)]
enum Status {
    /// Counter accepted the ticket.
    Accepted,
    /// Preparation started.
    Preparing,
    /// Cups reached pickup.
    Ready,
}
impl Status {
    /// Customer-facing status value in the SSE record.
    const fn label(self) -> &'static str {
        match self {
            Self::Accepted => "accepted",
            Self::Preparing => "preparing",
            Self::Ready => "ready",
        }
    }
    /// Native span event describes the supplied recorded phase.
    const fn event(self) -> &'static str {
        match self {
            Self::Accepted => "order.accepted",
            Self::Preparing => "barista.started",
            Self::Ready => "pickup.ready",
        }
    }
}
/// Reject malformed or reordered input before creating request subscriptions.
fn read_history(path: &str) -> Result<Arc<[StatusRecord]>, Box<dyn std::error::Error>> {
    let csv = std::fs::read_to_string(path)?;
    let mut history = Vec::<StatusRecord>::new();
    for line in csv.lines() {
        let (elapsed, status) = line.split_once(',').ok_or("expected elapsed_ms,status")?;
        let elapsed = Duration::from_millis(elapsed.parse()?);
        let status = match status {
            "accepted" => Status::Accepted,
            "preparing" => Status::Preparing,
            "ready" => Status::Ready,
            _ => return Err("unknown recorded status".into()),
        };
        if history
            .last()
            .is_some_and(|previous| previous.elapsed > elapsed)
        {
            return Err("recorded times must not go backwards".into());
        }
        history.push(StatusRecord { elapsed, status });
    }
    if history.is_empty() {
        return Err("provide at least one recorded status".into());
    }
    Ok(history.into())
}
/// Byte allowance selected for the example’s prepared construction region.
const RECIPE_REGION_BYTES: usize = 8 * 1024 * 1024;
/// Number of construction frames available to one example workflow.
const RECIPE_FRAME_SLOTS: usize = 128;
/// Maximum byte payload of one prepared construction frame.
const RECIPE_FRAME_BYTES: usize = 8192;
/// Required alignment of the example’s prepared construction frames.
const RECIPE_FRAME_ALIGNMENT: usize = 64;

/// A finite native host remains owned until Ctrl-C, then joins requests and SDK cleanup.
#[allow(
    clippy::too_many_lines,
    reason = "End-to-end composition root example kept inline for readability"
)]
fn main() -> Result<(), Box<dyn std::error::Error>> {
    let backing = program_memory::initialize(64 * 1024 * 1024)?;
    let mut args = std::env::args().skip(1);
    let address: std::net::SocketAddr =
        args.next().ok_or("provide the listener address")?.parse()?;
    let history = read_history(&args.next().ok_or("provide recorded history CSV")?)?;
    let sse = SsePolicy {
        frame_bytes: args
            .next()
            .ok_or("provide maximum SSE frame bytes")?
            .parse()?,
        cursor_bytes: args
            .next()
            .ok_or("provide maximum SSE cursor bytes")?
            .parse()?,
    };
    let capacity = TelemetryCapacity {
        active_spans: args
            .next()
            .ok_or("provide maximum active span slots")?
            .parse()?,
        metric_descriptors: args
            .next()
            .ok_or("provide maximum metric descriptors")?
            .parse()?,
        series_per_descriptor: args
            .next()
            .ok_or("provide maximum label sets per descriptor")?
            .parse()?,
    };
    let drain_millis: NonZeroU64 = args
        .next()
        .ok_or("provide positive host-drain/SDK-shutdown milliseconds")?
        .parse()?;
    let drain = Duration::from_millis(drain_millis.get());
    let writer = match args.next().as_deref() {
        Some("inline") => WriterMode::Inline,
        Some("extracted") => WriterMode::Extracted,
        Some("body") => WriterMode::Body,
        _ => return Err("choose inline, extracted or body writer".into()),
    };
    if args.next().is_some() {
        return Err("unexpected argument".into());
    }
    let region = RegionId::named("watch-order-progress-recipes");
    let region_bytes = Bytes::new(RECIPE_REGION_BYTES);
    let memory = Arc::new(
        MemoryPlan::new(
            region_bytes,
            &[Partition {
                id: region,
                capacity: region_bytes,
            }],
        )?
        .metadata(region)?
        .alignment(RECIPE_FRAME_ALIGNMENT)?
        .prepare_in(backing)?,
    );
    let recipe_layout =
        std::alloc::Layout::from_size_align(RECIPE_FRAME_BYTES, RECIPE_FRAME_ALIGNMENT)?;
    let recipes = Arc::new(memory.frames(region, RECIPE_FRAME_SLOTS, recipe_layout)?);
    let control = Arc::new(program_memory::scoped(
        backing,
        "watch-order-execution",
        storage_error,
    )?);
    let cleanup = effect::PreparedCleanupConfig::new(
        effect::PreparedCleanupPool::<CafeError>::prepare(&memory, region, 48, 16)?,
        memory.frames(
            region,
            48,
            effect::PreparedCleanupPool::<CafeError>::frame_layout(),
        )?,
    );
    let panics = effect::PreparedPanicPool::prepare(
        &memory,
        region,
        effect::PreparedPanicConfig {
            slots: 32,
            bytes_per_message: Bytes::new(256),
            overflow: effect::PanicMessageOverflow::Utf8Prefix,
        },
    )?;
    let stream_layout = std::alloc::Layout::from_size_align(32768, 64)?;
    let update_memory = Arc::new(UpdateMemory {
        body: effect::StreamBodyMemory::prepare(
            &memory,
            region,
            NonZeroUsize::MIN.saturating_add(3),
            stream_layout,
            &cleanup,
            &control.scopes,
            &panics,
        )?,
        control: control.clone(),
    });
    let shutdown = ShutdownPolicy::new(drain, true)?;
    // Two workers are required by the selected independent-child task provider.
    let runtime = Arc::new(
        tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .enable_all()
            .build()?,
    );
    let traces = opentelemetry_sdk::trace::InMemorySpanExporter::default();
    let logs = opentelemetry_sdk::logs::InMemoryLogExporter::default();
    let metrics = opentelemetry_sdk::metrics::InMemoryMetricExporter::default();
    let factories = ProviderFactories::new(
        effect::AdmissionCapacity::Unbounded,
        move |builder| Ok(builder.with_simple_exporter(traces.clone()).build()),
        move |builder| {
            Ok(builder
                .with_reader(
                    opentelemetry_sdk::metrics::PeriodicReader::builder(metrics.clone()).build(),
                )
                .build())
        },
        move |builder| Ok(builder.with_simple_exporter(logs.clone()).build()),
    );
    // Initial host services are borrowed originals. Owned providers are acquired
    // below before serving; this bootstrap does not shut down any host service.
    let bootstrap_traces = opentelemetry_sdk::trace::SdkTracerProvider::builder().build();
    let bootstrap_metrics = opentelemetry_sdk::metrics::SdkMeterProvider::builder().build();
    let bootstrap_logs = opentelemetry_sdk::logs::SdkLoggerProvider::builder().build();
    let root = Arc::new(Environment::new(
        runtime.clone(),
        effect_otel::BorrowedProviders::new(
            &bootstrap_traces,
            &bootstrap_metrics,
            &bootstrap_logs,
        )?,
        capacity,
        recipes.clone(),
        &memory,
        region,
    )?);
    let subscriptions = Arc::new(AtomicUsize::new(0));
    let watched = subscriptions.clone();
    let provider_runtime = runtime.clone();
    let native_control = control.clone();
    let program: Effect<(), CafeError, Environment> = effect_scope! {
        storage: &control.storage, execution: &control.execution,
        body: move |scope| {
            let update_memory = update_memory.clone();
            let native_control = native_control.clone();
            let memory = memory.clone();
            let factories = factories.clone();
            let provider_runtime = provider_runtime.clone();
            let recipes = recipes.clone();
            let watched = watched.clone();
            let history = history.clone();
            let scope = Arc::new(scope);
            effect! {
            let update_memory = update_memory.clone();
            let native_control = native_control.clone();
            let memory = memory.clone();
            let factories = factories.clone();
            let provider_runtime = provider_runtime.clone();
            let recipes = recipes.clone();
            let watched = watched.clone(); let history = history.clone();
            let acquire_scope = effect_from_result! {
                once;
                result: scope.try_clone(),
                on_error: storage_error,
            }?;
            let owned = otel! {
                acquire; scope: acquire_scope, factories: factories, shutdown: shutdown, on_error: CafeError::Lifecycle,
            }?;
            let providers = effect_try_sync! {
                once;
                on_error |error| { CafeError::Otel(error) },
                body {
                    owned
                        .with(effect_otel::OwnedProviders::borrowed)
                        .map_err(effect_otel::NativeError::Native)?
                        .map_err(effect_otel::NativeError::Memory)
                },
            }?;
            let environment = effect_from_result! {
                once;
                result: Environment::new(provider_runtime, providers, capacity, recipes, &memory, region),
                on_error: |error| CafeError::Otel(effect_otel::NativeError::Native(effect::Defect::new(error))),
            }?;
            let environment = Arc::new(environment);
            let selected = environment.clone();
            let construction = effect_from_result! {
                once;
                result: effect! { construction; environment: environment.as_ref(), select: |env| env.recipes.as_ref(), on_capacity: storage_error, },
                on_error: storage_error,
            }?;
            let construction = Arc::new(construction);
            let history = history.clone();
            let events = match writer {
                WriterMode::Inline => watch_order(construction.clone(), update_memory, history, watched, sse),
                WriterMode::Extracted => watch_notifications(construction.clone(), update_memory, history, watched, sse),
                WriterMode::Body => watch_progress(construction.clone(), update_memory, history, watched, sse),
            };
            let routes = router! { get("/orders/104/events", events); };
            // Each source awaits its writer, so one pending frame slot is sufficient;
            // the caller's encoded-frame limit also bounds each native body chunk.
            let policy = server! {
                policy;
                body_policy: BodyPolicy { frames: NonZeroUsize::MIN, chunk_bytes: sse.frame_bytes },
                host_policy: HostPolicy { drain },
                native_error: CafeError::Server,
                on_error: |_| effect_sync! { body: || reply! { text("Order tracking failed".into()); }, },
            };
            let server = effect_from_result! {
                once;
                result: server! {
                        policy: policy,
                        environment: move |request: effect_server::Request| {
                            let projected = selected.try_clone().and_then(|mut projected| {
                                projected.cancellation = request.cancellation().try_clone()?;
                                Ok(Arc::new(projected))
                            });
                            effect_from_result! {
                                once;
                                result: projected,
                                on_error: storage_error,
                            }
                        },
                        listen: address,
                        protocols: HttpProtocols::Http1,
                        routes: routes,
                },
                on_error: CafeError::Server,
            }?;
            let propagation = effect_from_result! {once; result: Propagation::new(environment.recipes.as_ref(), opentelemetry::propagation::TextMapCompositePropagator::new(vec![Box::new(opentelemetry_sdk::propagation::TraceContextPropagator::new()), Box::new(opentelemetry_sdk::propagation::BaggagePropagator::new())])), on_error: storage_error, }?;
            let hooks = effect_from_result! {
                once; result: RequestHooks::new(
                construction.as_ref(),
                |_| RequestSpan { name: Arc::from("cafe.watch-order"), attributes: vec![] },
                |summary: effect_otel::server::RequestObservation| otel! {
                    log; level: LogLevel::Info,
                    message: format!("order stream {:?}; cleanup_failed={}", summary.body, summary.cleanup_failed),
                },
                CafeError::Otel,
            ), on_error: storage_error, }?;
            let server = effect_from_result! {once; result: otel! { install_request_hooks; hooks: hooks, server: server, propagation: propagation, }, on_error: storage_error, }?;
            // Explicit typed R handoff: host/request polls use the acquired native bridge.
            effect_future! {
                exit_with_context;
                body: move |_, context| {
                    let server = server.try_clone();
                    let environment = environment.clone();
                    let native_control = native_control.clone();
                    async move {
                        let server = match server {
                            Ok(server) => server,
                            Err(error) => return Exit::Fail(storage_error(error)),
                        };
                        let host = server! {
                            with_host; source: server, storage: &native_control.storage, execution: &native_control.execution,
                            body: |_| effect_try_future! {
                                with_env;
                                body: |_, _| async { tokio::signal::ctrl_c().await },
                                on_error: |error| CafeError::Server(effect_server::ServerError::Io(error)),
                            },
                        };
                        effect! { run_in_context; context: context, program: host, environment: environment, }.await
                    }
                },
            }?;
            }
        },
    };
    let exit = runtime.block_on(program.run_with_frames(root.clone(), control.frames.try_clone()?));
    runtime.block_on(root.tasks.stop()?.wait())?;
    runtime.block_on(root.blocking.stop()?.wait())?;
    bootstrap_logs.shutdown()?;
    bootstrap_traces.shutdown()?;
    bootstrap_metrics.shutdown()?;
    match exit {
        Exit::Success(()) => {
            assert_eq!(subscriptions.load(Ordering::Acquire), 0);
            writeln!(
                std::io::stdout().lock(),
                "Order timeline host closed; all subscriptions released."
            )?;
            Ok(())
        }
        other
        @ (Exit::Fail(_) | Exit::Die(_) | Exit::Interrupted | Exit::FinalizationFailed(_)) => {
            Err(format!(
                "order host exited: {other:?}; active subscriptions={}",
                subscriptions.load(Ordering::Acquire)
            )
            .into())
        }
    }
}
