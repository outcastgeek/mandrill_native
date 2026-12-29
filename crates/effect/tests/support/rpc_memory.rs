//! Caller-owned controls for the two existing event/RPC integration scenarios.
use effect::memory::{
    Bytes, FixedVector, FramePool, MemoryError, MemoryPlan, Partition, PreparedMemory, RegionId,
    RunFrames, SlotPool,
};
use effect::reactivity::{
    InvalidationKey, InvalidationMemory, InvalidationMemoryCapacity, InvalidationRegistry,
    RpcMiddlewareMutationMemory, RpcMutationMemory,
};
use effect::rpc::{
    InProcessRpcChannel, RpcClientError, RpcClientMiddlewareError, RpcClientMiddlewareMemory,
    RpcServerError,
};
use effect::{EffectConstruction, PreparedCleanupConfig, PreparedCleanupPool, SemaphoreMemory};
use std::{alloc::Layout, num::NonZeroUsize, sync::Arc};

type Backend = RpcServerError<i64>;
type ClientEnvironment<S> = Arc<InProcessRpcChannel<i64, i64, i64, S>>;
type CallError = RpcClientError<i64, Backend>;
type MiddlewareError = RpcClientMiddlewareError<i64, Backend, &'static str>;

#[allow(
    dead_code,
    reason = "the two RPC integration fixtures exercise different callers"
)]
/// Caller-provisioned construction, execution, mutation, and invalidation storage for RPC scenarios.
pub struct RpcMemory<S: Send + Sync + 'static> {
    /// Work, cleanup, and cancellation frames used while running the fixture.
    pub frames: RunFrames,
    /// Prepared semaphore controls admitting concurrent RPC work.
    pub admission: SemaphoreMemory,
    /// Storage for RPC mutations followed by acknowledged invalidation.
    pub mutation: RpcMutationMemory<i64, Backend, ClientEnvironment<S>>,
    /// Storage for mutations routed through client middleware.
    pub middleware_mutation:
        RpcMiddlewareMutationMemory<i64, Backend, &'static str, ClientEnvironment<S>>,
    /// Construction frames for middleware callbacks.
    pub callback: EffectConstruction<ClientEnvironment<S>, &'static str>,
    /// Construction frames for server envelope handling.
    pub server: EffectConstruction<S, Backend>,
    /// Construction frames for in-process channel work.
    pub channel: EffectConstruction<(), Backend>,
    /// Prepared cleanup records for server operations.
    pub server_cleanup: PreparedCleanupConfig<Backend>,
    /// Invalidation registry shared by mutation and subscription scenarios.
    pub registry: InvalidationRegistry,
    /// Fixed key buffers used to publish invalidations.
    pub keys: SlotPool<'static, FixedVector<'static, InvalidationKey>>,
    /// Construction frames for typed application handlers.
    pub handler: EffectConstruction<S, i64>,
    /// Construction frames for subscription operations.
    pub subscription: EffectConstruction<ClientEnvironment<S>, effect::PubSubError>,
}
fn cleanup<E: Send + 'static>(
    memory: &effect::memory::PreparedMemory<'static>,
    region: RegionId,
) -> Result<PreparedCleanupConfig<E>, MemoryError> {
    Ok(PreparedCleanupConfig::new(
        PreparedCleanupPool::prepare(memory, region, 8, 2)?,
        memory.frames(region, 16, PreparedCleanupPool::<E>::frame_layout())?,
    ))
}
fn construction<R: Send + Sync + 'static, E: Send + 'static>(
    recipes: &FramePool<'static>,
    on_capacity: fn(MemoryError) -> E,
) -> Result<EffectConstruction<R, E>, MemoryError> {
    effect::effect! {construction;pool:recipes,on_capacity:on_capacity,}
}
impl<S: Send + Sync + 'static> RpcMemory<S> {
    #[allow(
        dead_code,
        reason = "the named provider binaries select process backing"
    )]
    /// Provision RPC fixture storage using the ordinary plan preparation entry point.
    pub fn prepare() -> Result<Self, Box<dyn std::error::Error>> {
        fn prepare_plan(plan: MemoryPlan<'_>) -> Result<PreparedMemory<'static>, MemoryError> {
            plan.prepare()
        }
        Self::prepare_with(prepare_plan)
    }

    /// Provision RPC fixture storage using the caller-selected plan preparation backing.
    pub fn prepare_with(
        prepare: impl FnOnce(MemoryPlan<'_>) -> Result<PreparedMemory<'static>, MemoryError>,
    ) -> Result<Self, Box<dyn std::error::Error>> {
        let region = RegionId(0);
        // Same explicit eight-MiB control fixture as the ordinary RPC unit contract.
        let bytes = Bytes::new(8 * 1024 * 1024);
        let memory = prepare(
            MemoryPlan::new(
                bytes,
                &[Partition {
                    id: region,
                    capacity: bytes,
                }],
            )?
            .metadata(region)?
            .alignment(64)?,
        )?;
        let layout = Layout::from_size_align(8192, 64).map_err(|_| MemoryError::InvalidLayout)?;
        let recipes = memory.frames(region, 128, layout)?;
        let frames = RunFrames::new(
            memory.frames(region, 192, layout)?,
            memory.frames(region, 64, layout)?,
        )?
        .with_cancellation(&memory, region, 8, 8)?
        .with_child_cancellation_groups(
            &memory,
            region,
            8,
            8,
            NonZeroUsize::MIN.saturating_add(1),
            NonZeroUsize::MIN.saturating_add(3),
        )?;
        let client = construction(&recipes, |error| {
            CallError::Admission(effect::SemaphoreError::Memory(error))
        })?;
        let client_cleanup = cleanup::<CallError>(&memory, region)?;
        let scopes = effect::effect_scope! {prepare_pool;memory:memory,metadata:region,scopes:2,
        limits:effect::PreparedScopeLimits{finalizers:1,segments:0},callbacks:memory.frames(region,32,layout)?,cleanup:client_cleanup.try_clone()?,}?;
        let execution = effect::effect_scope! {prepare_execution;scopes:&scopes,frames:&frames,}?;
        let admission =
            SemaphoreMemory::prepare(&memory, region, NonZeroUsize::MIN, 1, 1, &recipes)?;
        let mutation_construction =
            construction(&recipes, effect::reactivity::RpcMutationError::Memory)?;
        let mutation_cleanup = cleanup(&memory, region)?;
        let mutation = RpcMutationMemory::try_new(
            &mutation_construction,
            &mutation_cleanup,
            &client,
            &execution,
            Arc::new(()),
        )?;
        let middleware_construction = construction(&recipes, |error| {
            MiddlewareError::Client(CallError::Admission(effect::SemaphoreError::Memory(error)))
        })?;
        let middleware_cleanup = cleanup(&memory, region)?;
        let middleware = RpcClientMiddlewareMemory::try_new(
            &middleware_construction,
            &middleware_cleanup,
            &client,
            &execution,
            Arc::new(()),
        )?;
        let callback = construction(&recipes, |_| "middleware memory refused")?;
        let middleware_mutation_construction = construction(
            &recipes,
            effect::reactivity::RpcMiddlewareMutationError::Memory,
        )?;
        let middleware_mutation_cleanup = cleanup(&memory, region)?;
        let middleware_mutation = RpcMiddlewareMutationMemory::try_new(
            &middleware_mutation_construction,
            &middleware_mutation_cleanup,
            &middleware,
            &callback,
        )?;
        let server = construction(&recipes, RpcServerError::Memory)?;
        let channel = construction(&recipes, RpcServerError::Memory)?;
        let server_cleanup = cleanup(&memory, region)?;
        let handler = construction(&recipes, |_| -100)?;
        let subscription = construction(&recipes, effect::PubSubError::Memory)?;
        let registry = prepare_invalidation_registry(&memory, region, &recipes)?;
        let keys = memory.slots(region, 3, |_| {
            FixedVector::prepare(memory.allocator(region)?, 1)
        })?;
        let _sealed = memory.seal();
        Ok(Self {
            frames,
            admission,
            mutation,
            middleware_mutation,
            callback,
            server,
            channel,
            server_cleanup,
            registry,
            keys,
            handler,
            subscription,
        })
    }
}

fn prepare_invalidation_registry(
    memory: &PreparedMemory<'static>,
    region: RegionId,
    recipes: &FramePool<'static>,
) -> Result<InvalidationRegistry, MemoryError> {
    let invalidation_cleanup = cleanup(memory, region)?;
    let invalidation = InvalidationMemory::prepare(
        memory,
        region,
        effect::PubSubOptions {
            capacity: NonZeroUsize::MIN,
            overflow: effect::PubSubOverflow::Backpressure,
            replay: effect::ReplayPolicy::None,
        },
        InvalidationMemoryCapacity {
            instances: 1,
            keys: 1,
            keys_per_batch: 1,
            batches: 2,
            pending_writes: 1,
            order_waiters: 1,
            hub: effect::PubSubMemoryCapacity {
                subscriptions: 1,
                publication_waiters: 1,
                take_waiters_per_subscription: 1,
            },
            publications: effect::PubSubPublicationCapacity {
                publishers: 1,
                subscribers: 1,
                retained_values: 3,
            },
            shutdown: effect::PubSubShutdownCapacity {
                operations: 1,
                subscribers: 1,
                retired_values: 3,
            },
        },
        recipes,
        &invalidation_cleanup,
    )
    .map_err(|_| MemoryError::UnsupportedRunContract)?;
    InvalidationRegistry::new_with_memory(&invalidation)
        .map_err(|_| MemoryError::UnsupportedRunContract)
}
