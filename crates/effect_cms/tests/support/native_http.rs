//! Real native transport for CMS Reply producers; all tasks are joined and drained.
use effect::memory::{Bytes, MemoryError, MemoryPlan, Partition, RegionId, RunFrames};
use effect::{
    AdmissionCapacity, Cancellation, DiagnosticCapacity, DiagnosticOverflow, Diagnostics, Effect,
    Exit, HasClock, HasLogger, HasTaskSpawner, LogLevel, Logger, effect_from_result, effect_sync,
    effect_try_future, effect_try_sync, service,
};
use effect_server::{
    BodyPolicy, HasTokio, HostPolicy, HttpProtocols, Reply, Request, RequestEnv, ServerError,
    endpoint, registered, router, server,
};
use effect_tokio::{TokioClock, TokioTasks};
use http_body_util::BodyExt;
use std::{num::NonZeroUsize, sync::Arc, time::Duration};
/// Owns the native runtime, task spawner, clock and logger used by the test host.
pub struct TransportServices {
    runtime: Arc<tokio::runtime::Runtime>,
    tasks: TokioTasks,
    clock: TokioClock,
    logger: Logger,
}
impl HasTaskSpawner for TransportServices {
    type Tasks = TokioTasks;
    fn task_spawner(&self) -> &TokioTasks {
        &self.tasks
    }
}
impl HasClock for TransportServices {
    type Clock = TokioClock;
    fn clock(&self) -> &TokioClock {
        &self.clock
    }
}
impl HasTokio for TransportServices {
    fn tokio(&self) -> &tokio::runtime::Handle {
        self.runtime.handle()
    }
}
impl HasLogger for TransportServices {
    fn logger(&self) -> &Logger {
        &self.logger
    }
}
/// Request environment supplied by the native transport fixture.
pub type Env = RequestEnv<TransportServices>;
/// Request callback exercised through the fixture's real HTTP transport.
pub type Handler<E> = Arc<dyn Fn(&Request) -> Effect<Reply<E, Env>, E, Env> + Send + Sync>;
/// HTTP response published by the fixture after the body is collected.
pub struct Response {
    /// Status code received from the native host.
    pub status: http::StatusCode,
    /// Headers received from the native host.
    pub headers: http::HeaderMap,
    /// Response body collected by the client fixture.
    pub body: String,
}

/// Owns the prepared construction, scope and work storage for transport tests.
pub struct TransportStorage<R, E: Send + 'static> {
    /// Construction storage used by the fixture's effect recipes.
    pub construction: effect::EffectConstruction<R, E>,
    /// Scope pool used by the fixture's transport effects.
    pub scopes: effect::PreparedScopePool<E>,
    /// Work frames used for transport execution.
    pub frames: RunFrames,
}

impl<R: Send + Sync + 'static, E: Send + 'static> TransportStorage<R, E> {
    /// Prepares transport storage with the fixture's standard scope and frame limits.
    ///
    /// # Errors
    /// Returns a memory error if the prepared storage cannot be reserved.
    pub fn prepare(on_capacity: fn(MemoryError) -> E) -> Result<Self, MemoryError> {
        // Two target deadlines and their collector coexist in the protected
        // HTTP reply producer. Their checked scope/continuation admission uses
        // cleanup frames while the original 8/4 checkpoint policy stays intact.
        Self::prepare_limits(
            on_capacity,
            effect::PreparedScopeLimits {
                finalizers: 8,
                segments: 4,
            },
            448,
            Bytes::new(12 * 1024 * 1024),
        )
    }

    fn prepare_host(on_capacity: fn(MemoryError) -> E) -> Result<Self, MemoryError> {
        // Native host/request owners do not detach checkpoint suffixes. Their
        // cleanup coexists; translation handlers retain their separate limits.
        // POST form and request/response cleanup can overlap the host drain;
        // its original 224- and 288-frame reserves saturated in one request.
        Self::prepare_limits(
            on_capacity,
            effect::PreparedScopeLimits {
                finalizers: 8,
                segments: 0,
            },
            384,
            Bytes::new(12 * 1024 * 1024),
        )
    }

    fn prepare_limits(
        on_capacity: fn(MemoryError) -> E,
        limits: effect::PreparedScopeLimits,
        cleanup_frames: usize,
        bytes: Bytes,
    ) -> Result<Self, MemoryError> {
        let region = RegionId::named("cms-native-http-test");
        let memory = MemoryPlan::new(
            bytes,
            &[Partition {
                id: region,
                capacity: bytes,
            }],
        )?
        .metadata(region)?
        .alignment(64)?
        .prepare()?;
        let layout = std::alloc::Layout::from_size_align(16384, 64)
            .map_err(|_| MemoryError::InvalidLayout)?;
        let recipes = memory.frames(region, 64, layout)?;
        let frames = RunFrames::new(
            memory.frames(region, 160, layout)?,
            memory.frames(region, cleanup_frames, layout)?,
        )?
        .with_cancellation(&memory, region, 16, 16)?
        .with_child_cancellation_groups(
            &memory,
            region,
            16,
            16,
            NonZeroUsize::MIN.saturating_add(3),
            NonZeroUsize::MIN.saturating_add(3),
        )?;
        let scopes = effect::effect_scope! { prepare_pool;
            memory: &memory, metadata: region, scopes: 8,
            limits: limits,
            callbacks: memory.frames(region, 64, std::alloc::Layout::from_size_align(1024, 64).map_err(|_| MemoryError::InvalidLayout)?)?,
            cleanup: effect::PreparedCleanupConfig::new(
                effect::PreparedCleanupPool::prepare(&memory, region, 32, 8)?,
                memory.frames(region, 32, effect::PreparedCleanupPool::<E>::frame_layout())?,
            ),
            panic_diagnostics: effect::PreparedPanicPool::prepare(&memory, region, effect::PreparedPanicConfig {
                slots: 32, bytes_per_message: Bytes::new(256), overflow: effect::PanicMessageOverflow::Utf8Prefix,
            })?,
        }?;
        let construction =
            effect::effect! { construction; pool: &recipes, on_capacity: on_capacity, }?;
        let _sealed = memory.seal();
        Ok(Self {
            construction,
            scopes,
            frames,
        })
    }

    /// Admits scoped execution from this fixture's prepared scope and frame pools.
    ///
    /// # Errors
    /// Returns the corresponding memory admission error.
    pub fn execution(&self) -> Result<effect::PreparedScopedExecution<E>, MemoryError> {
        effect::effect_scope! { prepare_execution; scopes: &self.scopes, frames: &self.frames, }
    }
}

/// Delivers a GET request to the fixture host at the root URL.
///
/// # Errors
/// Describes transport, handler or shutdown failures.
pub fn deliver<E: std::fmt::Debug + Send + 'static>(
    handler: Handler<E>,
    native_error: Arc<dyn Fn(ServerError) -> E + Send + Sync>,
    on_capacity: fn(MemoryError) -> E,
) -> Result<Response, String> {
    deliver_at(
        handler,
        native_error,
        on_capacity,
        http::Method::GET,
        "/".into(),
        String::new(),
        None,
    )
}
/// Builds the shared native runtime, task spawner, clock, and logger for one fixture call.
fn transport_services() -> Result<
    (
        Arc<tokio::runtime::Runtime>,
        TokioTasks,
        Arc<TransportServices>,
    ),
    String,
> {
    let runtime = Arc::new(
        tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .enable_all()
            .build()
            .map_err(|error| error.to_string())?,
    );
    let tasks = TokioTasks::new(
        runtime.clone(),
        AdmissionCapacity::Bounded(NonZeroUsize::MIN.saturating_add(31)),
    )
    .map_err(|error| format!("{error:?}"))?;
    let diagnostics = Diagnostics::new(
        DiagnosticCapacity::Bounded(NonZeroUsize::MIN.saturating_add(15)),
        DiagnosticOverflow::DiscardOldest,
    );
    let services = Arc::new(TransportServices {
        runtime: runtime.clone(),
        tasks: tasks.try_clone().map_err(|error| error.to_string())?,
        clock: TokioClock::new(runtime.clone()),
        logger: Logger::new(
            LogLevel::Debug,
            diagnostics,
            |values| Ok(values.clone()),
            |_| Ok(()),
        ),
    });
    Ok((runtime, tasks, services))
}

fn test_server<E: std::fmt::Debug + Send + 'static>(
    services: &Arc<TransportServices>,
    handler: Handler<E>,
    native_error: &Arc<dyn Fn(ServerError) -> E + Send + Sync>,
    method: http::Method,
    uri: &str,
    capture: Option<effect_server::Route<String>>,
) -> Result<effect_server::Server<E, Env>, String> {
    let services = services.clone();
    let binding_error = native_error.clone();
    let binding = server! {
        request_binding;
        body: move |request: Request| {
            let services = services.clone();
            let binding_error = binding_error.clone();
            effect_try_sync! {
                body: move || {
                    let request = request
                        .try_clone()
                        .map_err(|error| binding_error(ServerError::Memory(error)))?;
                    Ok(Arc::new(RequestEnv {
                        services: services.clone(),
                        request,
                    }))
                },
            }
        },
    };
    let methods = effect_server::HttpMethodSet::new(vec![method]).map_err(|e| e.to_string())?;
    let endpoint_error = native_error.clone();
    let endpoint = endpoint! {
        let handler = handler.clone();
        let endpoint_error = endpoint_error.clone();
        let request = service! {
            env: move |env: &Env| {
                env.request
                    .try_clone()
                    .map_err(|error| endpoint_error(ServerError::Memory(error)))
            },
        }?;
        let request = effect_from_result! { once; result: request, }?;
        handler(&request)?
    };
    let path = uri.split('?').next().unwrap_or("/");
    let routes = match capture {
        Some(route) => router! {methods(methods,route,move |_:String|endpoint.clone())},
        None => router! {methods(methods,path,registered!{endpoint(endpoint)})},
    }
    .map_err(|e| format!("{e:?}"))?;
    let policy_error = native_error.clone();
    let policy = server! {policy;body_policy:BodyPolicy{frames:NonZeroUsize::MIN.saturating_add(7),chunk_bytes:NonZeroUsize::MIN.saturating_add(16383)},host_policy:HostPolicy{drain:Duration::from_secs(3)},native_error:move|e|policy_error(e),on_error:|error|{
        let message = format!("native error: {error:?}");
        effect_sync!{once;body:move||effect_server::reply!{text(message)}}
    }};
    server! {policy:policy,environment:binding,listen:std::net::SocketAddr::from(([127,0,0,1],0)),protocols:HttpProtocols::Http1,routes:routes}
        .map_err(|e| format!("{e:?}"))
}

/// Exercise the same native host with a real method, form body and optional typed ID capture.
///
/// # Errors
/// Describes runtime setup, server configuration, HTTP transport, or provider drain failures.
pub fn deliver_at<E: std::fmt::Debug + Send + 'static>(
    handler: Handler<E>,
    native_error: Arc<dyn Fn(ServerError) -> E + Send + Sync>,
    on_capacity: fn(MemoryError) -> E,
    method: http::Method,
    uri: String,
    body: String,
    capture: Option<effect_server::Route<String>>,
) -> Result<Response, String> {
    let (runtime, tasks, services) = transport_services()?;
    let initial = Request::from_native(
        http::Request::new(effect_server::native::axum::body::Body::empty()),
        Cancellation::try_new().map_err(|error| error.to_string())?,
    )
    .map_err(|error| error.to_string())?;
    let environment = Arc::new(RequestEnv {
        services: services.clone(),
        request: initial,
    });
    let server = test_server(
        &services,
        handler,
        &native_error,
        method.clone(),
        &uri,
        capture,
    )?;
    let storage = TransportStorage::prepare_host(on_capacity).map_err(|error| error.to_string())?;
    let execution = storage.execution().map_err(|error| error.to_string())?;
    let program = server! {with_host;source:server,storage:&storage.construction,execution:&execution,body:move|host|{
        let native_error=native_error.clone();let method=method.clone();let uri=uri.clone();let body=body.clone();
        effect_try_future!{once;body:move |_|async move{
            let stream=tokio::net::TcpStream::connect(host.address).await.map_err(|e|ServerError::Invalid(e.to_string()))?;
            let (mut client,connection)=hyper::client::conn::http1::handshake(hyper_util::rt::TokioIo::new(stream)).await.map_err(|e|ServerError::Invalid(e.to_string()))?;
            let driver=tokio::spawn(connection);
            let request=http::Request::builder().method(method).uri(format!("http://{}{uri}",host.address)).header(http::header::CONTENT_TYPE,"application/x-www-form-urlencoded").body(http_body_util::Full::new(effect_server::native::bytes::Bytes::from(body))).map_err(|e|ServerError::Invalid(e.to_string()))?;
            let response=client.send_request(request).await.map_err(|e|ServerError::Invalid(e.to_string()))?;
            let status=response.status();let headers=response.headers().clone();
            let bytes=response.into_body().collect().await.map_err(|e|ServerError::Invalid(e.to_string()))?.to_bytes();
            drop(client);driver.await.map_err(|e|ServerError::Invalid(e.to_string()))?.map_err(|e|ServerError::Invalid(e.to_string()))?;
            host.stop();host.drained().await;
            Ok(Response{status,headers,body:String::from_utf8(bytes.to_vec()).map_err(|e|ServerError::Invalid(e.to_string()))?})
        },on_error:move |error|native_error(error)}
    }};
    let exit = runtime.block_on(
        program.run_with_frames(
            environment,
            storage
                .frames
                .try_clone()
                .map_err(|error| error.to_string())?,
        ),
    );
    let drain = tasks
        .stop()
        .map_err(|error| format!("provider stop failed: {error:?}"))?;
    runtime
        .block_on(drain.wait())
        .map_err(|error| format!("provider drain failed: {error:?}"))?;
    let result = match exit {
        Exit::Success(response) => Ok(response),
        Exit::Fail(error) => Err(format!("HTTP effect failed: {error:?}")),
        Exit::Die(d) => Err(format!("HTTP defect: {d:?}")),
        Exit::Interrupted => Err("HTTP interrupted".into()),
        Exit::FinalizationFailed(f) => Err(format!("HTTP cleanup: {f:?}")),
    };
    result.map_err(|message| {
        format!(
            "{message}; fixture runtime: {:?}; active scopes: {}",
            storage.frames.usage(),
            storage.scopes.active()
        )
    })
}
