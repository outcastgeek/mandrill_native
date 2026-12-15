//! Request capability wiring for the finite order lookup; business endpoints stay in the example.
use super::{CafeError, CustomerId, cafe_telemetry};
use cafe_telemetry::TelemetryCapacity;
use effect::{Cancellation, ParsePolicy};
use effect_otel::BorrowedProviders;
use effect_server::{EffectEnvironment, Request};
use std::{num::NonZeroUsize, sync::Arc};
/// Caller-owned Tokio I/O and scheduling capabilities beside application request state.
#[derive(EffectEnvironment)]
#[effect_environment(
    request = request,
    tokio = self.telemetry.runtime.handle(),
    server_error(error = CafeError, map = CafeError::Http),
    cancellation = cancellation,
    clock(provider = effect_tokio::TokioClock, get = &self.telemetry.clock),
    task_spawner(provider = effect_tokio::TokioTasks, get = &self.telemetry.tasks),
    blocking_executor(provider = effect_tokio::TokioBlocking, get = &self.telemetry.blocking),
    tracer = effect::HasTracer::tracer(&self.telemetry),
    otel = effect_otel::HasOtel::otel(&self.telemetry),
)]
pub struct Cafe {
    /// Explicit backing selected by the test-imported café's native fixtures.
    pub recipes: Arc<effect::memory::FramePool<'static>>,
    pub host_execution: Arc<effect::PreparedScopedExecution<CafeError>>,
    pub host_frames: Arc<effect::memory::RunFrames>,
    /// Existing café provider composition, shared by root and request projections.
    pub(super) telemetry: cafe_telemetry::Environment,
    /// Caller-supplied JSON budget and explicit record parse policy.
    pub(super) json: ParsePolicy,
    /// Each selected request has its own cancellation source.
    pub(super) cancellation: Cancellation,
    /// Actual body/metadata owner for this execution.
    pub(super) request: Request,
    /// Trusted result of the explicit local demonstration policy.
    pub(super) customer: Option<CustomerId>,
}
/// Root capability state uses caller-owned providers and explicit telemetry/JSON storage bounds.
#[cfg(test)]
#[allow(clippy::redundant_closure_for_method_calls)]
pub fn environment(
    runtime: Arc<tokio::runtime::Runtime>,
    providers: BorrowedProviders,
    json: ParsePolicy,
    capacity: TelemetryCapacity,
) -> Result<Arc<Cafe>, String> {
    environment_with(runtime, providers, json, capacity, |plan| plan.prepare())
}

pub fn environment_with(
    runtime: Arc<tokio::runtime::Runtime>,
    providers: BorrowedProviders,
    json: ParsePolicy,
    capacity: TelemetryCapacity,
    allocate: impl FnOnce(
        effect::memory::MemoryPlan<'_>,
    ) -> Result<
        effect::memory::PreparedMemory<'static>,
        effect::memory::MemoryError,
    >,
) -> Result<Arc<Cafe>, String> {
    let (recipes, telemetry, host_execution, host_frames) = {
        use effect::memory::{Bytes, MemoryPlan, Partition, RegionId};
        let region = RegionId::named("cafe-test-recipes");
        let bytes = Bytes::new(4 * 1024 * 1024);
        let memory = MemoryPlan::new(
            bytes,
            &[Partition {
                id: region,
                capacity: bytes,
            }],
        )
        .and_then(|memory| memory.metadata(region))
        .and_then(|memory| memory.alignment(64))
        .and_then(allocate)
        .map_err(|error| format!("café fixture recipe storage: {error:?}"))?;
        let layout =
            std::alloc::Layout::from_size_align(8192, 64).map_err(|error| error.to_string())?;
        let recipes = Arc::new(
            memory
                .frames(region, 64, layout)
                .map_err(|error| error.to_string())?,
        );
        let telemetry = cafe_telemetry::Environment::new(
            runtime, providers, capacity, &memory, region, &recipes,
        )?;
        let frames = effect::memory::RunFrames::new(
            memory
                .frames(
                    region,
                    128,
                    std::alloc::Layout::from_size_align(5504, 64)
                        .map_err(|error| error.to_string())?,
                )
                .map_err(|error| error.to_string())?,
            memory
                .frames(
                    region,
                    384,
                    std::alloc::Layout::from_size_align(5504, 64)
                        .map_err(|error| error.to_string())?,
                )
                .map_err(|error| error.to_string())?,
        )
        .and_then(|frames| frames.with_cancellation(&memory, region, 16, 16))
        .and_then(|frames| frames.with_child_cancellation(&memory, region, 4, 16))
        .map_err(|error| error.to_string())?;
        let scopes = effect::effect_scope! {
            prepare_pool;
            memory: &memory, metadata: region, scopes: 8,
            limits: effect::PreparedScopeLimits { finalizers: 16, segments: 0 },
            panic_diagnostics: effect::PreparedPanicPool::prepare(&memory, region, effect::PreparedPanicConfig {
                slots: 64, bytes_per_message: Bytes::new(256), overflow: effect::PanicMessageOverflow::Utf8Prefix,
            }).map_err(|error| error.to_string())?,
            callbacks: memory.frames(region, 128, std::alloc::Layout::from_size_align(1024, 64).map_err(|error| error.to_string())?).map_err(|error| error.to_string())?,
            cleanup: effect::PreparedCleanupConfig::new(
                effect::PreparedCleanupPool::prepare(&memory, region, 64, 16).map_err(|error| error.to_string())?,
                memory.frames(region, 64, effect::PreparedCleanupPool::<CafeError>::frame_layout()).map_err(|error| error.to_string())?,
            ),
        }.map_err(|error| error.to_string())?;
        let execution =
            effect::effect_scope! { prepare_execution; scopes: &scopes, frames: &frames, }
                .map_err(|error| error.to_string())?;
        let _sealed = memory.seal();
        (recipes, telemetry, Arc::new(execution), Arc::new(frames))
    };
    let cancellation = Cancellation::try_new().map_err(|error| error.to_string())?;
    Ok(Arc::new(Cafe {
        recipes,
        host_execution,
        host_frames,
        telemetry,
        json,
        request: Request::from_native(
            http::Request::new(axum::body::Body::empty()),
            cancellation
                .try_clone()
                .map_err(|error| error.to_string())?,
        )
        .map_err(|error| error.to_string())?,
        cancellation,
        customer: None,
    }))
}
/// The caller selects JSON bytes; structural bounds describe this record's three scalar fields.
pub const fn order_policy(bytes: NonZeroUsize) -> ParsePolicy {
    ParsePolicy {
        limits: effect::ParseLimits {
            bytes,
            depth: NonZeroUsize::MIN.saturating_add(1),
            nodes: NonZeroUsize::MIN.saturating_add(3),
            collection: NonZeroUsize::MIN.saturating_add(2),
            issues: NonZeroUsize::MIN,
        },
        errors: effect::SchemaErrorMode::First,
        unknown_fields: effect::UnknownFields::Reject,
        duplicate_fields: effect::DuplicateFields::Reject,
    }
}
/// Drain the reused scheduling providers before the caller shuts down its native SDK originals.
pub async fn drain_providers(root: &Cafe) -> Result<(), effect::memory::MemoryError> {
    let tasks = root.telemetry.tasks.stop()?;
    let blocking = root.telemetry.blocking.stop()?;
    let tasks = tasks.wait().await;
    let blocking = blocking.wait().await;
    tasks.and(blocking)
}
