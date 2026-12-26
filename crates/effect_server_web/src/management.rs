//! Isolated metrics-only native exporter listener under the existing Server host owner.
//!
//! Exporter exposition comes from the application's supported native Tower service,
//! not a Web text-format serializer. A separate loopback listener/router owns the
//! scrape surface; forging Host on the application listener does not reach it.

#[cfg(feature = "prometheus")]
pub use prometheus;

use crate::effect_future;
use effect::{Effect, EffectConstruction, HasCancellation, HasTaskSpawner};
use effect_server::{HasTokio, HttpProtocols, Route, ServerError, ServerHost, ServerPolicy};
use effect_server::{router, server};
use std::convert::Infallible;
use std::net::SocketAddr;
use std::num::NonZeroUsize;
use std::sync::Arc;

/// Explicit management exposure, validated against the native listener address.
#[derive(Clone, Copy)]
#[must_use]
pub struct LoopbackExposure(SocketAddr);
impl LoopbackExposure {
    /// Require actual loopback binding; port zero is allowed only when the caller
    /// deliberately requests OS allocation and observes ServerHost.address.
    ///
    /// # Errors
    /// Returns a Server configuration error if the requested bind address is not loopback.
    pub fn new(address: SocketAddr) -> Result<Self, ServerError> {
        if address.ip().is_loopback() {
            Ok(Self(address))
        } else {
            Err(ServerError::Configuration(
                "metrics listener must be loopback".into(),
            ))
        }
    }
    /// Borrow the actual selected native bind address, not a Host-header filter.
    #[must_use]
    pub const fn address(self) -> SocketAddr {
        self.0
    }
}
/// Listener selection and scrape route for an isolated management exporter.
pub struct ManagementListener<'a> {
    /// Validated loopback listener exposure.
    pub exposure: LoopbackExposure,
    /// HTTP protocols accepted by the management listener.
    pub protocols: HttpProtocols,
    /// Literal scrape route validated before registration.
    pub scrape_path: &'a str,
}

/// Build a reusable framed pass-through request environment binding in `storage`.
fn framed_passthrough_binding<E: Send + 'static, R: Send + Sync + 'static>(
    storage: &EffectConstruction<R, E>,
) -> Result<effect_server::RequestBinding<E, R>, ServerError> {
    let bind_env = effect_future! {
        with_env;
        storage: storage,
        body: |environment: Arc<R>, _| std::future::ready(environment),
    };
    let binding_storage = storage.try_clone().map_err(ServerError::Memory)?;
    Ok(server! {
        request_binding;
        body: move |_| match bind_env.try_clone_recipe() {
            Ok(effect) => effect,
            Err(error) => Effect::construction_refused(&binding_storage, error),
        },
    })
}

/// Run a separate native metrics exporter listener in the existing Effect scope.
///
/// Only the supplied scrape path is mounted; application registration descriptions
/// cannot be passed to this function. Exporter provider lifetime stays caller-owned.
///
/// # Errors
/// Returns native Server route or configuration failure if the scrape path or management listener cannot be constructed.
pub fn with_host<A, E, R, S>(
    scope_storage: &EffectConstruction<R, E>,
    scope_execution: &effect::PreparedScopedExecution<E>,
    policy: ServerPolicy<E, R>,
    listener: &ManagementListener<'static>,
    exporter: S,
    use_host: impl Fn(ServerHost) -> Effect<A, E, R> + Send + Sync + 'static,
) -> Result<Effect<A, E, R>, ServerError>
where
    A: Send + 'static,
    E: Send + 'static,
    R: HasTokio + HasCancellation + HasTaskSpawner + Send + Sync + 'static,
    S: tower::Service<
            http::Request<axum::body::Body>,
            Response = http::Response<axum::body::Body>,
            Error = Infallible,
        > + Clone
        + Send
        + Sync
        + 'static,
    S::Future: Send + 'static,
{
    let &ManagementListener {
        exposure,
        protocols,
        scrape_path,
    } = listener;
    // Reuse Server's route validation rather than introducing a management matcher.
    Route::validate_literal(scrape_path)?;
    let routes = router! {
        native: move |router| {
            let service = axum::routing::get_service(exporter.clone());
            std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                router.route(scrape_path, service)
            }))
            .map_err(|_| {
                ServerError::Configuration("native management route registration conflict".into())
            })
        }
    };
    let environment = framed_passthrough_binding(scope_storage)?;
    let server = server! {
        policy: policy,
        environment: environment,
        listen: exposure.address(),
        protocols: protocols,
        routes: routes,
    }?;
    Ok(
        server! { with_host; source: server, storage: scope_storage, execution: scope_execution, body: use_host, },
    )
}

#[cfg(feature = "prometheus")]
use effect::memory::{
    Buffer, BufferLease, BufferView, Bytes, ErasedSharedFrame, FramePool, MemoryError,
    PreparedMemory, RegionId, SlotPool,
};
#[cfg(feature = "prometheus")]
use std::alloc::Layout;

/// Independent response owners for the isolated operational metrics listener.
#[cfg(feature = "prometheus")]
pub struct PreparedMetricsOutput<E> {
    /// Prepared finite encoded metric response destinations.
    buffers: SlotPool<'static, Buffer<'static>>,
    /// Exact per-buffer encoded byte capacity provisioned at preparation time.
    buffer_capacity: usize,
    /// Retained prepared frame owning the capacity-error callback.
    mapper: ErasedSharedFrame,
    /// Pointer to the exact mapper callback retained by the private frame.
    errors: std::ptr::NonNull<dyn Fn(MemoryError) -> E + Send + Sync>,
}

// SAFETY: the pointer refers only to an immutable Send + Sync callback whose
// exact stable regional payload is retained by this private owner.
#[cfg(feature = "prometheus")]
unsafe impl<E> Send for PreparedMetricsOutput<E> {}
#[cfg(feature = "prometheus")]
unsafe impl<E> Sync for PreparedMetricsOutput<E> {}

#[cfg(feature = "prometheus")]
impl<E> PreparedMetricsOutput<E> {
    /// Checked encoded-output bytes, physical pool metadata, and the capacity mapper.
    ///
    /// # Errors
    /// Returns a layout or arithmetic error if the combined storage demand cannot be represented.
    pub fn storage_bytes<F>(
        scrapes: usize,
        output_bytes: Bytes,
        _mapper: &F,
    ) -> Result<Bytes, MemoryError>
    where
        F: Fn(MemoryError) -> E + Send + Sync + 'static,
    {
        SlotPool::<Buffer<'static>>::storage_bytes(scrapes)?
            .checked_add(output_bytes.checked_mul(scrapes)?)?
            .checked_add(FramePool::storage_bytes(1, Layout::new::<F>())?)
    }

    /// Exact fresh-partition demand for [`Self::prepare`], including every
    /// internal `RegionAllocator` header and alignment charge.
    ///
    /// # Errors
    /// Returns a layout or arithmetic error if the partition demand cannot be represented.
    pub fn partition_demand<F>(
        scrapes: usize,
        output_bytes: Bytes,
        _mapper: &F,
    ) -> Result<crate::PartitionDemand, MemoryError>
    where
        F: Fn(MemoryError) -> E + Send + Sync + 'static,
    {
        crate::buffer_pool_partition_demand(scrapes, output_bytes)?
            .checked_add(crate::frame_pool_partition_demand(1, Layout::new::<F>())?)
    }

    /// Prepare actual response owners and the capacity mapper before any gather runs.
    ///
    /// # Errors
    /// Returns a memory refusal if the selected region cannot back the output buffers or mapper frame.
    pub fn prepare<F>(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        scrapes: usize,
        output_bytes: Bytes,
        errors: F,
    ) -> Result<Self, MemoryError>
    where
        F: Fn(MemoryError) -> E + Send + Sync + 'static,
    {
        Self::storage_bytes(scrapes, output_bytes, &errors)?;
        let frames = memory.frames(region, 1, Layout::new::<F>())?;
        let mapper = frames.reserve()?.initialize_shared(errors);
        let errors =
            std::ptr::NonNull::from(mapper.value() as &(dyn Fn(MemoryError) -> E + Send + Sync));
        Ok(Self {
            buffers: memory.buffers(region, scrapes, output_bytes)?,
            buffer_capacity: output_bytes.get(),
            mapper: mapper.into_erased(),
            errors,
        })
    }

    /// Return the exact per-buffer encoded byte capacity provisioned for this output pool.
    #[must_use]
    pub const fn buffer_capacity(&self) -> usize {
        self.buffer_capacity
    }

    /// Retain another handle to this prepared metrics output pool without allocating.
    ///
    /// # Errors
    /// Returns `MemoryError::OwnerLimit` if the regional pool or mapper owner count is exhausted.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            buffers: self.buffers.try_clone()?,
            buffer_capacity: self.buffer_capacity,
            mapper: self.mapper.try_clone()?,
            errors: self.errors,
        })
    }

    /// Invoke the selected mapper while its private prepared callback frame remains retained.
    fn capacity_error(&self, error: MemoryError) -> E {
        // SAFETY: preparation pairs this exact callback pointer with the private
        // retained mapper frame; `self.mapper` keeps that stable payload live for the call.
        let errors = unsafe { self.errors.as_ref() };
        errors(error)
    }

    /// Synchronously encode `registry` into a bounded regional `BufferView<'static>` checked out
    /// from this `PreparedMetricsOutput` pool using the official `prometheus::TextEncoder`.
    ///
    /// # Errors
    /// Returns mapped capacity or encoder errors without allocating outside the prepared buffer.
    pub fn encode_registry(
        &self,
        registry: &prometheus::Registry,
        maximum_bytes: NonZeroUsize,
        errors: impl Fn(prometheus::Error) -> E,
    ) -> Result<(BufferView<'static>, http::HeaderValue), E> {
        use prometheus::Encoder;
        if maximum_bytes.get() > self.buffer_capacity {
            return Err(self.capacity_error(MemoryError::ValueTooLarge {
                requested: Bytes::new(maximum_bytes.get()),
                capacity: Bytes::new(self.buffer_capacity),
            }));
        }
        let mut lease = self
            .buffers
            .try_checkout()
            .map_err(|err| self.capacity_error(err))?;
        lease.clear();
        let mut output = BoundedMetrics {
            maximum: maximum_bytes.get(),
            bytes: MetricsBytes::Prepared(lease),
            failure: None,
        };
        let encoder = prometheus::TextEncoder::new();
        let families = registry.gather();
        if let Err(error) = encoder.encode(&families, &mut output) {
            let failure = output.failure;
            drop(output);
            if let Some(mem_err) = failure {
                return Err(self.capacity_error(mem_err));
            }
            return Err(errors(error));
        }
        let media = http::HeaderValue::from_str(encoder.format_type())
            .map_err(|error| errors(prometheus::Error::Msg(error.to_string())))?;
        match output.bytes {
            MetricsBytes::Prepared(buffer) => Ok((BufferView::new(buffer.share()), media)),
            MetricsBytes::Ordinary(_) => Err(self.capacity_error(MemoryError::UnsupportedRunContract)),
        }
    }
}

/// Exact upfront host execution demand for [`with_prometheus_host`] and
/// [`with_prepared_prometheus_host`].
///
/// Combines [`effect_server::PreparedServer::host_execution_demand`] with the
/// exact scrape-endpoint and pass-through request-binding recipe/work layouts.
///
/// # Errors
/// Returns a layout or arithmetic error if any execution demand cannot be represented.
#[cfg(feature = "prometheus")]
pub fn prometheus_host_execution_demand<A, E, R, F>(
    capacity: effect_server::PreparedHostCapacity,
    controls: effect_server::PreparedRequestControlCapacity,
    observers: usize,
) -> Result<effect_server::PreparedHostExecutionDemand, MemoryError>
where
    A: Send + 'static,
    E: Send + 'static,
    R: HasTokio + HasCancellation + HasTaskSpawner + Send + Sync + 'static,
    F: Fn(prometheus::Error) -> E + Send + Sync + 'static,
{
    let mut demand = effect_server::PreparedServer::<E, R>::host_execution_demand::<A>(
        capacity, controls, observers,
    )?;
    // Two reusable recipes retained for host lifetime: pass-through request binding + metrics render.
    let render_capture = Layout::new::<(
        prometheus::Registry,
        std::num::NonZeroUsize,
        Option<PreparedMetricsOutput<E>>,
        F,
        fn(MemoryError) -> E,
    )>();
    demand.recipe_frames = demand
        .recipe_frames
        .checked_add(2)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    demand.recipe_frame_layout =
        crate::layout_envelope(&[demand.recipe_frame_layout, render_capture])?;
    demand.work_frame_layout = crate::layout_envelope(&[
        demand.work_frame_layout,
        Effect::<Arc<R>, E, R>::sync_execution_layout()?,
        Effect::<effect_server::Reply<E, R>, E, R>::sync_execution_layout()?,
    ])?;
    Ok(demand)
}

/// Host the supported native Prometheus registry/encoder on a separate loopback listener.
///
/// The registry belongs to the caller's native `OTel` Prometheus reader or native
/// Prometheus collectors; Web installs no global registry/provider/exporter.
/// Encoding uses the official library and a caller-bounded native byte sink.
/// `exporter` pairs the caller-owned registry with its maximum encoded response size.
///
/// # Errors
/// Returns native Server route, configuration, or memory failure if the host cannot be constructed.
#[cfg(feature = "prometheus")]
#[allow(clippy::too_many_arguments)]
pub fn with_prometheus_host<A, E, R>(
    scope_storage: &EffectConstruction<R, E>,
    scope_execution: &effect::PreparedScopedExecution<E>,
    policy: ServerPolicy<E, R>,
    exposure: LoopbackExposure,
    protocols: HttpProtocols,
    scrape_path: &str,
    exporter: (prometheus::Registry, std::num::NonZeroUsize),
    errors: impl Fn(prometheus::Error) -> E + Send + Sync + 'static,
    use_host: impl Fn(ServerHost) -> Effect<A, E, R> + Send + Sync + 'static,
) -> Result<Effect<A, E, R>, ServerError>
where
    A: Send + 'static,
    E: Send + 'static,
    R: HasTokio + HasCancellation + HasTaskSpawner + Send + Sync + 'static,
{
    let (registry, maximum_bytes) = exporter;
    prometheus_host(
        scope_storage,
        scope_execution,
        policy,
        exposure,
        protocols,
        scrape_path,
        (registry, maximum_bytes, None),
        errors,
        use_host,
    )
}

/// Host the same native exporter with its encoded response leased from an
/// independent prepared operational region. Native registry gather is unchanged.
///
/// # Errors
/// Returns `ServerError::Memory(MemoryError::ValueTooLarge { .. })` at startup if
/// `exporter.1` exceeds `output.buffer_capacity()`, or native Server route,
/// configuration, or memory failure if the host cannot be constructed.
#[cfg(feature = "prometheus")]
#[allow(clippy::too_many_arguments)]
pub fn with_prepared_prometheus_host<A, E, R>(
    scope_storage: &EffectConstruction<R, E>,
    scope_execution: &effect::PreparedScopedExecution<E>,
    policy: ServerPolicy<E, R>,
    exposure: LoopbackExposure,
    protocols: HttpProtocols,
    scrape_path: &str,
    exporter: (
        prometheus::Registry,
        std::num::NonZeroUsize,
        PreparedMetricsOutput<E>,
    ),
    errors: impl Fn(prometheus::Error) -> E + Send + Sync + 'static,
    use_host: impl Fn(ServerHost) -> Effect<A, E, R> + Send + Sync + 'static,
) -> Result<Effect<A, E, R>, ServerError>
where
    A: Send + 'static,
    E: Send + 'static,
    R: HasTokio + HasCancellation + HasTaskSpawner + Send + Sync + 'static,
{
    let (registry, maximum_bytes, output) = exporter;
    prometheus_host(
        scope_storage,
        scope_execution,
        policy,
        exposure,
        protocols,
        scrape_path,
        (registry, maximum_bytes, Some(output)),
        errors,
        use_host,
    )
}

#[cfg(feature = "prometheus")]
/// Build the loopback scrape host using the caller registry, finite byte ceiling
/// and optional prepared output pool. Native collection and encoding remain provider-owned.
#[allow(clippy::too_many_arguments)]
fn prometheus_host<A, E, R>(
    scope_storage: &EffectConstruction<R, E>,
    scope_execution: &effect::PreparedScopedExecution<E>,
    policy: ServerPolicy<E, R>,
    exposure: LoopbackExposure,
    protocols: HttpProtocols,
    scrape_path: &str,
    exporter: (
        prometheus::Registry,
        std::num::NonZeroUsize,
        Option<PreparedMetricsOutput<E>>,
    ),
    errors: impl Fn(prometheus::Error) -> E + Send + Sync + 'static,
    use_host: impl Fn(ServerHost) -> Effect<A, E, R> + Send + Sync + 'static,
) -> Result<Effect<A, E, R>, ServerError>
where
    A: Send + 'static,
    E: Send + 'static,
    R: HasTokio + HasCancellation + HasTaskSpawner + Send + Sync + 'static,
{
    use crate::effect_try_sync;
    use effect_server::{endpoint, registered, reply};
    use prometheus::Encoder;
    let (registry, maximum_bytes, storage) = exporter;
    if let Some(prepared) = &storage
        && maximum_bytes.get() > prepared.buffer_capacity()
    {
        return Err(ServerError::Memory(MemoryError::ValueTooLarge {
            requested: Bytes::new(maximum_bytes.get()),
            capacity: Bytes::new(prepared.buffer_capacity()),
        }));
    }
    let render = effect_try_sync! {
        storage: scope_storage,
        body: move || {
            let bytes = match &storage {
                Some(storage) => {
                    let mut output = storage.buffers.checkout().map_err(|error| storage.capacity_error(error))?;
                    output.clear();
                    MetricsBytes::Prepared(output)
                }
                None => MetricsBytes::Ordinary(Vec::new()),
            };
            let mut output = BoundedMetrics { maximum: maximum_bytes.get(), bytes, failure: None };
            let encoder = prometheus::TextEncoder::new();
            let families = registry.gather();
            if let Err(error) = encoder.encode(&families, &mut output) {
                let failure = output.failure;
                drop(output);
                if let Some((storage, failure)) = storage.as_ref().zip(failure) {
                    return Err(storage.capacity_error(failure));
                }
                return Err(errors(error));
            }
            let media = http::HeaderValue::from_str(encoder.format_type())
                .map_err(|error| errors(prometheus::Error::Msg(error.to_string())))?;
            let source = match output.bytes {
                MetricsBytes::Prepared(buffer) => reply! { lease(BufferView::new(buffer.share()), media) },
                MetricsBytes::Ordinary(bytes) => reply! { bytes(bytes::Bytes::from(bytes), media) },
            };
            Ok(reply! {
                header(http::header::CACHE_CONTROL, http::HeaderValue::from_static("no-store")),
                source(source),
            })
        },
        on_error: ::core::convert::identity,
    };
    let routes = router! {
        get(scrape_path, registered! {
            endpoint(endpoint! { effect(render) }),
        }),
    }?;
    let environment = framed_passthrough_binding(scope_storage)?;
    let server = server! {
        policy: policy,
        environment: environment,
        listen: exposure.address(),
        protocols: protocols,
        routes: routes,
    }?;
    Ok(
        server! { with_host; source: server, storage: scope_storage, execution: scope_execution, body: use_host, },
    )
}
#[cfg(feature = "prometheus")]
/// Finite metric encoding destination selected as ordinary bytes or an admitted buffer.
enum MetricsBytes {
    Ordinary(Vec<u8>),
    Prepared(BufferLease<'static>),
}

/// Finite native encoding sink. The official encoder supplies every wire rule.
#[cfg(feature = "prometheus")]
struct BoundedMetrics {
    /// Maximum complete encoded metric response byte count.
    maximum: usize,
    /// Selected ordinary or prepared finite metric output destination.
    bytes: MetricsBytes,
    /// Original prepared destination refusal retained alongside encoder I/O failure.
    failure: Option<MemoryError>,
}
#[cfg(feature = "prometheus")]
impl std::io::Write for BoundedMetrics {
    /// Append the complete encoder chunk only within the configured byte ceiling.
    /// Prepared backing failures retain their original `MemoryError` for later mapping.
    fn write(&mut self, bytes: &[u8]) -> std::io::Result<usize> {
        let used = match &self.bytes {
            MetricsBytes::Ordinary(bytes) => bytes.len(),
            MetricsBytes::Prepared(buffer) => buffer.len(),
        };
        if used
            .checked_add(bytes.len())
            .is_none_or(|length| length > self.maximum)
        {
            return Err(std::io::Error::other("metrics encoded byte bound"));
        }
        match &mut self.bytes {
            MetricsBytes::Ordinary(output) => output.extend_from_slice(bytes),
            MetricsBytes::Prepared(output) => {
                if let Err(error) = output.extend_from_slice(bytes) {
                    self.failure = Some(error);
                    return Err(std::io::ErrorKind::WriteZero.into());
                }
            }
        }
        Ok(bytes.len())
    }

    /// Complete without extra work because encoding writes directly into memory.
    fn flush(&mut self) -> std::io::Result<()> {
        Ok(())
    }
}
