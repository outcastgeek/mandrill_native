//! The ordinary encoded RPC route uses the caller-selected admission controls.
use super::*;
use crate::memory::{Bytes, MemoryError, MemoryPlan, Partition, RegionId, RunFrames};
use crate::reactivity::{
    AsyncResult, ReactiveQueryError, ReactiveQueryMemory, ReactiveQueryMemoryCapacity,
    RpcMiddlewareQueryAtom, RpcQueryAtom, RpcQueryMemory,
};
use crate::rpc::{InProcessRpcChannel, OperationId, RpcServerError, RpcUnaryServer, RpcVersion};
use crate::telemetry::counted_test_allocations;
use crate::{Exit, ParseLimits, PreparedCleanupConfig, PreparedCleanupPool};
use std::alloc::Layout;
use std::future::Future;
use std::num::NonZeroU32;
use std::pin::pin;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::task::{Context, Poll, Waker};

type Backend = RpcServerError<i64>;
type Error = RpcClientError<i64, Backend>;
type MiddlewareError = crate::rpc::RpcClientMiddlewareError<i64, Backend, i64>;
type MutationError = crate::reactivity::RpcMutationError<i64, Backend>;
type MiddlewareMutationError = crate::reactivity::RpcMiddlewareMutationError<i64, Backend, i64>;
struct InvalidationDomain;
impl crate::KeyDomain for InvalidationDomain {
    const TAG: &'static str = "funded-rpc-mutation";
}

struct Environment(
    Arc<InProcessRpcChannel<i64, i64, i64, ()>>,
    crate::Cancellation,
);
impl crate::HasCancellation for Environment {
    fn cancellation(&self) -> &crate::Cancellation {
        &self.1
    }
}
impl HasRpcChannel for Environment {
    type Channel = InProcessRpcChannel<i64, i64, i64, ()>;
    fn rpc_channel(&self) -> Arc<Self::Channel> {
        Arc::clone(&self.0)
    }
}
fn drive<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static>(
    program: &Effect<A, E, R>,
    environment: &Arc<R>,
    frames: &RunFrames,
) -> Result<Exit<A, E>, MemoryError> {
    let mut pending = pin!(program.run_with_frames(Arc::clone(environment), frames.try_clone()?));
    for _ in 0..512 {
        if let Poll::Ready(outcome) = pending
            .as_mut()
            .poll(&mut Context::from_waker(Waker::noop()))
        {
            return Ok(outcome);
        }
    }
    Err(MemoryError::Busy)
}
fn cleanup<E: Send + 'static>(
    memory: &crate::memory::PreparedMemory<'static>,
    region: RegionId,
) -> Result<PreparedCleanupConfig<E>, MemoryError> {
    Ok(PreparedCleanupConfig::new(
        PreparedCleanupPool::prepare(memory, region, 8, 2)?,
        memory.frames(region, 16, PreparedCleanupPool::<E>::frame_layout())?,
    ))
}

fn observe_query<E: Send + 'static>(
    stream: crate::Stream<AsyncResult<i64, E>, ReactiveQueryError, Environment>,
    storage: &crate::EffectConstruction<Environment, ReactiveQueryError>,
    execution: &crate::PreparedScopedExecution<ReactiveQueryError>,
) -> Result<Effect<AsyncResult<i64, E>, ReactiveQueryError, Environment>, MemoryError> {
    let execution = execution.try_clone()?;
    let selected = storage.try_clone()?;
    Ok(crate::effect_future! { exit_with_context; storage: storage,
        body: move |environment: Arc<Environment>, native: crate::NativeContext| {
            let admitted = (|| Ok::<_, MemoryError>((stream.try_clone()?, execution.try_clone()?, selected.try_clone()?)))();
            async move {
                let (stream, execution, selected) = match admitted {
                    Ok(value) => value,
                    Err(error) => return Exit::Fail(ReactiveQueryError::Memory(error)),
                };
                native.run_scoped(&execution, ReactiveQueryError::Memory, move |prepared, native| async move {
                    let scope = match crate::effect_scope! { from_prepared; scope: prepared, storage: &selected, } {
                        Ok(scope) => scope,
                        Err(error) => return Exit::Fail(ReactiveQueryError::Memory(error)),
                    };
                    let open = crate::stream! { open_in; stream: &stream, scope: scope, };
                    let reader = match native.run(open, Arc::clone(&environment)).await.into_failure() {
                        Ok(reader) => reader,
                        Err(failure) => return failure,
                    };
                    match native.run(reader.pull(), Arc::clone(&environment)).await.into_failure() {
                        Ok(crate::Chunk::One(AsyncResult::Initial)) => {},
                        Ok(_) => return Exit::Die(crate::Defect::new("expected the initial query state")),
                        Err(failure) => return failure,
                    }
                    match native.run(reader.pull(), Arc::clone(&environment)).await.into_failure() {
                        Ok(crate::Chunk::One(AsyncResult::Running { .. })) => {},
                        Ok(_) => return Exit::Die(crate::Defect::new("expected the running query state")),
                        Err(failure) => return failure,
                    }
                    match native.run(reader.pull(), environment).await.into_failure() {
                        Ok(crate::Chunk::One(settled @ AsyncResult::Settled { .. })) => {
                            Exit::Success(settled)
                        }
                        Ok(_) => Exit::Die(crate::Defect::new("expected a settled query state")),
                        Err(failure) => failure,
                    }
                }).await
            }
        },
    })
}

struct TestCounters {
    handler: Arc<AtomicUsize>,
    waiting: Arc<AtomicUsize>,
    before: Arc<AtomicUsize>,
    after: Arc<AtomicUsize>,
}

type PreparedRpcServer = (Arc<Environment>, Arc<AtomicUsize>, Arc<AtomicUsize>);

struct PreparedRpcMiddleware {
    cleanup: PreparedCleanupConfig<MiddlewareError>,
    memory: crate::rpc::RpcClientMiddlewareMemory<i64, Backend, i64, Environment>,
    middleware: crate::rpc::RpcClientMiddleware<i64, i64, i64, i64, Backend, i64, Environment>,
    after_policy: crate::EffectConstruction<Environment, i64>,
    before_calls: Arc<AtomicUsize>,
    after_calls: Arc<AtomicUsize>,
}

struct QueryFixture {
    registry: crate::reactivity::InvalidationRegistry,
    key: crate::reactivity::InvalidationKey,
    query_keys: crate::reactivity::InvalidationKeys,
    subscription_storage: crate::EffectConstruction<Environment, crate::PubSubError>,
    query_scopes: crate::PreparedScopePool<ReactiveQueryError>,
    query_execution: crate::PreparedScopedExecution<ReactiveQueryError>,
    query_memory: ReactiveQueryMemory<i64, Error>,
    middleware_query_memory: ReactiveQueryMemory<i64, MiddlewareError>,
    query_storage: crate::EffectConstruction<Environment, ReactiveQueryError>,
}

struct RpcFixture {
    _sealed: crate::memory::Memory<'static>,
    frames: RunFrames,
    environment: Arc<Environment>,
    channel_environment: Arc<()>,
    scopes: crate::PreparedScopePool<Error>,
    execution: crate::PreparedScopedExecution<Error>,
    construction: crate::EffectConstruction<Environment, Error>,
    client_cleanup: PreparedCleanupConfig<Error>,
    client: RpcClient<i64, i64, i64, Backend>,
    call: RpcCallId,
    middleware_cleanup: PreparedCleanupConfig<MiddlewareError>,
    middleware_memory: crate::rpc::RpcClientMiddlewareMemory<i64, Backend, i64, Environment>,
    middleware: crate::rpc::RpcClientMiddleware<i64, i64, i64, i64, Backend, i64, Environment>,
    mutation_cleanup: PreparedCleanupConfig<MutationError>,
    mutation_memory: crate::reactivity::RpcMutationMemory<i64, Backend, Environment>,
    mutation: crate::reactivity::RpcMutationAtom<i64, i64, i64, Backend>,
    middleware_mutation_cleanup: PreparedCleanupConfig<MiddlewareMutationError>,
    middleware_mutation_memory: crate::reactivity::RpcMiddlewareMutationMemory<i64, Backend, i64, Environment>,
    middleware_mutation: crate::reactivity::RpcMiddlewareMutationAtom<i64, i64, i64, i64, Backend, i64, Environment>,
    queries: QueryFixture,
    counters: TestCounters,
}

fn prepare_invalidation_memory(
    memory: &crate::memory::PreparedMemory<'static>,
    region: RegionId,
    recipes: &crate::memory::FramePool<'static>,
) -> Result<crate::reactivity::InvalidationMemory, Box<dyn std::error::Error>> {
    let invalidation_cleanup = cleanup::<crate::reactivity::InvalidationError>(memory, region)?;
    crate::reactivity::InvalidationMemory::prepare(
        memory,
        region,
        crate::PubSubOptions {
            capacity: NonZeroUsize::MIN,
            overflow: crate::PubSubOverflow::DropOldest,
            replay: crate::ReplayPolicy::None,
        },
        crate::reactivity::InvalidationMemoryCapacity {
            instances: 1,
            keys: 1,
            keys_per_batch: 1,
            batches: 2,
            pending_writes: 1,
            order_waiters: 1,
            hub: crate::PubSubMemoryCapacity {
                subscriptions: 1,
                publication_waiters: 1,
                take_waiters_per_subscription: 1,
            },
            publications: crate::PubSubPublicationCapacity {
                publishers: 1,
                subscribers: 1,
                retained_values: 3,
            },
            shutdown: crate::PubSubShutdownCapacity {
                operations: 1,
                subscribers: 1,
                retired_values: 3,
            },
        },
        recipes,
        &invalidation_cleanup,
    )
    .map_err(|error| format!("invalidation memory: {error:?}").into())
}

fn prepare_rpc_server(
    memory: &crate::memory::PreparedMemory<'static>,
    region: RegionId,
    recipes: &crate::memory::FramePool<'static>,
    operation: &crate::rpc::RpcOperation<i64, i64, i64>,
    policy: RpcEnvelopePolicy,
) -> Result<PreparedRpcServer, Box<dyn std::error::Error>> {
    let handler_storage = crate::effect! {construction;pool:recipes,on_capacity:|_|-100_i64,}?;
    let handler_calls = Arc::new(AtomicUsize::new(0));
    let waiting_calls = Arc::new(AtomicUsize::new(0));
    let waiting = Arc::clone(&waiting_calls);
    let calls = Arc::clone(&handler_calls);
    let handler = crate::rpc_operation! {operation:operation.clone(),handler:move |request| {
        if request == -1 {
            let waiting = Arc::clone(&waiting);
            return crate::effect_future! {exit_with_context;storage:&handler_storage,
                body:move |_, native:crate::NativeContext| {
                    let waiting = Arc::clone(&waiting);
                    async move {
                        let Ok(cancellation) = native.try_cancelled() else {
                            return Exit::Fail(-100);
                        };
                        waiting.fetch_add(1, Ordering::SeqCst);
                        cancellation.await;
                        Exit::Interrupted
                    }
                },
            }.with_cleanup_bound(Some(0));
        }
        let calls = Arc::clone(&calls);
        crate::effect_try_sync! {once;storage:&handler_storage,body:move || {
            if request != 100 {
                calls.fetch_add(1, Ordering::SeqCst);
            }
            if request == 0 {Err(-7)} else {Ok(request+1)}
        },on_error:std::convert::identity,}
    },};
    let server_storage =
        crate::effect! {construction;pool:recipes,on_capacity:RpcServerError::Memory,}?;
    let server_cleanup = cleanup::<Backend>(memory, region)?;
    let channel = InProcessRpcChannel::new_with_storage(
        RpcUnaryServer::new(handler, policy),
        Arc::new(()),
        &server_storage,
        &server_storage,
        &server_cleanup,
    )?;
    let cancellations = crate::PreparedCancellationPool::prepare(memory, region, 1, 8)?;
    let environment = Arc::new(Environment(Arc::new(channel), cancellations.reserve()?));
    Ok((environment, handler_calls, waiting_calls))
}

fn prepare_rpc_middleware(
    memory: &crate::memory::PreparedMemory<'static>,
    region: RegionId,
    recipes: &crate::memory::FramePool<'static>,
    client: &RpcClient<i64, i64, i64, Backend>,
    construction: &crate::EffectConstruction<Environment, Error>,
    execution: &crate::PreparedScopedExecution<Error>,
    channel_environment: &Arc<()>,
) -> Result<PreparedRpcMiddleware, Box<dyn std::error::Error>> {
    let middleware_construction = crate::effect! {construction;pool:recipes,on_capacity:|error|MiddlewareError::Client(Error::Admission(SemaphoreError::Memory(error))),}?;
    let middleware_cleanup = cleanup::<MiddlewareError>(memory, region)?;
    let middleware_memory = crate::rpc::RpcClientMiddlewareMemory::try_new(
        &middleware_construction,
        &middleware_cleanup,
        construction,
        execution,
        Arc::clone(channel_environment),
    )?;
    let before_storage = crate::effect! {construction;pool:recipes,on_capacity:|_|-100_i64,}?;
    let after_storage = before_storage.try_clone()?;
    let after_policy = after_storage.try_clone()?;
    let before_calls = Arc::new(AtomicUsize::new(0));
    let after_calls = Arc::new(AtomicUsize::new(0));
    let before_count = Arc::clone(&before_calls);
    let after_count = Arc::clone(&after_calls);
    let callback_storage = before_storage.try_clone()?;
    let middleware = crate::rpc::RpcClientMiddleware::new(
        &callback_storage,
        client.try_clone()?,
        move |request| {
            let calls = Arc::clone(&before_count);
            crate::effect_try_sync! {once;storage:&before_storage,body:move || {
                calls.fetch_add(1,Ordering::SeqCst);
                if request < 0 {Err(-11)} else {Ok(request)}
            },on_error:std::convert::identity,}
        },
        move |response| {
            let calls = Arc::clone(&after_count);
            crate::effect_try_sync! {once;storage:&after_storage,body:move || {
                calls.fetch_add(1,Ordering::SeqCst);
                if response == 43 {Err(-12)} else {Ok(response*2)}
            },on_error:std::convert::identity,}
        },
    )?;
    Ok(PreparedRpcMiddleware {
        cleanup: middleware_cleanup,
        memory: middleware_memory,
        middleware,
        after_policy,
        before_calls,
        after_calls,
    })
}

fn prepare_query_fixture(
    memory: &crate::memory::PreparedMemory<'static>,
    region: RegionId,
    layout: Layout,
    recipes: &crate::memory::FramePool<'static>,
    frames: &RunFrames,
    identity: (
        crate::reactivity::InvalidationRegistry,
        crate::reactivity::InvalidationKey,
        crate::reactivity::InvalidationKeys,
    ),
) -> Result<QueryFixture, Box<dyn std::error::Error>> {
    let (registry, key, query_keys) = identity;
    let subscription_storage =
        crate::effect! {construction;pool:recipes,on_capacity:crate::PubSubError::Memory,}?;
    let query_cleanup = cleanup::<ReactiveQueryError>(memory, region)?;
    let query_scopes = crate::effect_scope! { prepare_pool;
        memory: memory, metadata: region, scopes: 2,
        limits: crate::PreparedScopeLimits { finalizers: 1, segments: 0 },
        callbacks: memory.frames(region, 16, layout)?, cleanup: query_cleanup.try_clone()?,
    }?;
    let query_execution =
        crate::effect_scope! { prepare_execution; scopes: &query_scopes, frames: frames, }?;
    let query_limits = ReactiveQueryMemoryCapacity {
        queries: 1,
        keys_per_query: 1,
        readers: 1,
        results: 1,
        errors: 4,
        cleanup_outcomes: 1,
        cleanup_entries: 2,
        evaluator_layout: layout,
    };
    let query_memory = ReactiveQueryMemory::prepare(
        memory,
        region,
        query_limits,
        recipes,
        &query_cleanup,
        &query_execution,
    )?;
    let middleware_query_memory = ReactiveQueryMemory::prepare(
        memory,
        region,
        query_limits,
        recipes,
        &query_cleanup,
        &query_execution,
    )?;
    let query_storage =
        crate::effect! { construction; pool: recipes, on_capacity: ReactiveQueryError::Memory, }?;
    Ok(QueryFixture {
        registry,
        key,
        query_keys,
        subscription_storage,
        query_scopes,
        query_execution,
        query_memory,
        middleware_query_memory,
        query_storage,
    })
}

struct PreparedMutations {
    mutation_cleanup: PreparedCleanupConfig<MutationError>,
    mutation_memory: crate::reactivity::RpcMutationMemory<i64, Backend, Environment>,
    mutation: crate::reactivity::RpcMutationAtom<i64, i64, i64, Backend>,
    middleware_mutation_cleanup: PreparedCleanupConfig<MiddlewareMutationError>,
    middleware_mutation_memory:
        crate::reactivity::RpcMiddlewareMutationMemory<i64, Backend, i64, Environment>,
    middleware_mutation:
        crate::reactivity::RpcMiddlewareMutationAtom<i64, i64, i64, i64, Backend, i64, Environment>,
    query_keys: crate::reactivity::InvalidationKeys,
}

struct MutationBuildContext<'a> {
    memory: &'a crate::memory::PreparedMemory<'static>,
    region: RegionId,
    recipes: &'a crate::memory::FramePool<'static>,
    client: &'a RpcClient<i64, i64, i64, Backend>,
    mw: &'a PreparedRpcMiddleware,
    registry: &'a crate::reactivity::InvalidationRegistry,
    key: &'a crate::reactivity::InvalidationKey,
    construction: &'a crate::EffectConstruction<Environment, Error>,
    execution: &'a crate::PreparedScopedExecution<Error>,
    channel_environment: &'a Arc<()>,
}

fn prepare_mutations_fixture(
    ctx: &MutationBuildContext<'_>,
) -> Result<PreparedMutations, Box<dyn std::error::Error>> {
    let key_snapshots = ctx.memory.slots(ctx.region, 3, |_| {
        crate::memory::FixedVector::prepare(ctx.memory.allocator(ctx.region)?, 1)
    })?;
    let mutation = crate::reactivity::RpcMutationAtom::new(
        ctx.client.try_clone()?,
        ctx.registry.try_clone()?,
        [ctx.key.clone()],
        key_snapshots.try_checkout()?,
    )?;
    let middleware_mutation = crate::reactivity::RpcMiddlewareMutationAtom::new(
        ctx.mw.middleware.try_clone()?,
        ctx.registry.try_clone()?,
        [ctx.key.clone()],
        key_snapshots.try_checkout()?,
    )?;
    let query_keys = crate::reactivity::InvalidationKeys::from_iter_in(
        [ctx.key.clone()],
        key_snapshots.try_checkout()?,
    )?;
    let mutation_construction =
        crate::effect! {construction;pool:ctx.recipes,on_capacity:MutationError::Memory,}?;
    let mutation_cleanup = cleanup::<MutationError>(ctx.memory, ctx.region)?;
    let mutation_memory = crate::reactivity::RpcMutationMemory::try_new(
        &mutation_construction,
        &mutation_cleanup,
        ctx.construction,
        ctx.execution,
        Arc::clone(ctx.channel_environment),
    )?;
    let middleware_mutation_construction =
        crate::effect! {construction;pool:ctx.recipes,on_capacity:MiddlewareMutationError::Memory,}?;
    let middleware_mutation_cleanup = cleanup::<MiddlewareMutationError>(ctx.memory, ctx.region)?;
    let middleware_mutation_memory = crate::reactivity::RpcMiddlewareMutationMemory::try_new(
        &middleware_mutation_construction,
        &middleware_mutation_cleanup,
        &ctx.mw.memory,
        &ctx.mw.after_policy,
    )?;
    Ok(PreparedMutations {
        mutation_cleanup,
        mutation_memory,
        mutation,
        middleware_mutation_cleanup,
        middleware_mutation_memory,
        middleware_mutation,
        query_keys,
    })
}

type PreparedRpcOperation = (RpcEnvelopePolicy, crate::rpc::RpcOperation<i64, i64, i64>);

fn prepare_rpc_operation() -> Result<PreparedRpcOperation, Box<dyn std::error::Error>> {
    let limit = NonZeroUsize::new(1024).ok_or(MemoryError::InvalidLayout)?;
    let limits = ParseLimits {
        bytes: limit,
        depth: limit,
        nodes: limit,
        collection: limit,
        issues: limit,
    };
    let policy = RpcEnvelopePolicy {
        frame: crate::encoding::FramePolicy {
            maximum_payload: limit,
        },
        json: limits,
    };
    let operation = crate::rpc_operation! {
        id: OperationId::new("funded-normal-client").map_err(|error| format!("operation: {error:?}"))?,
        version: RpcVersion::new(NonZeroU32::MIN),
        request: crate::json_i64(),
        success: crate::json_i64(),
        error: crate::json_i64(),
        limits: limits,
    };
    Ok((policy, operation))
}

fn prepare_fixture_memory(
    region: RegionId,
    layout: Layout,
) -> Result<
    (
        crate::memory::PreparedMemory<'static>,
        crate::memory::FramePool<'static>,
        RunFrames,
    ),
    Box<dyn std::error::Error>,
> {
    let bytes = Bytes::new(8 * 1024 * 1024);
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
    let recipes = memory.frames(region, 128, layout)?;
    let frames = RunFrames::new(
        memory.frames(region, 192, layout)?,
        memory.frames(region, 64, layout)?,
    )?
    .with_cancellation(&memory, region, 8, 8)?;
    Ok((memory, recipes, frames))
}

fn build_rpc_fixture() -> Result<RpcFixture, Box<dyn std::error::Error>> {
    let region = RegionId(0);
    let layout = Layout::from_size_align(8192, 64)?;
    let (memory, recipes, frames) = prepare_fixture_memory(region, layout)?;
    let (policy, operation) = prepare_rpc_operation()?;
    let (environment, handler_calls, waiting_calls) =
        prepare_rpc_server(&memory, region, &recipes, &operation, policy)?;
    let construction = crate::effect! {construction;pool:&recipes,on_capacity:|error|Error::Admission(SemaphoreError::Memory(error)),}?;
    let client_cleanup = cleanup::<Error>(&memory, region)?;
    let scopes = crate::effect_scope! {prepare_pool;memory:memory,metadata:region,scopes:2,
    limits:crate::PreparedScopeLimits {finalizers:1,segments:0},callbacks:memory.frames(region,32,layout)?,
    cleanup:client_cleanup.try_clone()?,}?;
    let execution = crate::effect_scope! {prepare_execution;scopes:&scopes,frames:&frames,}?;
    let admission =
        crate::SemaphoreMemory::prepare(&memory, region, NonZeroUsize::MIN, 1, 1, &recipes)?;
    let client = RpcClient::new(operation.clone(), policy, NonZeroUsize::MIN, &admission)
        .map_err(|error| format!("client admission: {error:?}"))?;
    assert!(matches!(
        RpcClient::<_, _, _, Backend>::new_with_memory(
            operation,
            policy,
            NonZeroUsize::MIN,
            &admission
        ),
        Err(SemaphoreError::Memory(MemoryError::NoSlot))
    ));
    let call = RpcCallId::new("funded-normal-call").map_err(|error| format!("call: {error:?}"))?;
    let channel_environment = Arc::new(());
    let mw = prepare_rpc_middleware(
        &memory,
        region,
        &recipes,
        &client,
        &construction,
        &execution,
        &channel_environment,
    )?;
    let invalidation_memory = prepare_invalidation_memory(&memory, region, &recipes)?;
    let registry = crate::reactivity::InvalidationRegistry::new_with_memory(&invalidation_memory)
        .map_err(|error| format!("invalidation registry: {error:?}"))?;
    let namespace = crate::KeyNamespace::<InvalidationDomain>::new("normal-client")?;
    let key = crate::reactivity::InvalidationKey::from_stable(crate::StableKey::new(
        &namespace,
        [crate::KeySegment::Text("query".into())],
    )?);
    let mutations = prepare_mutations_fixture(&MutationBuildContext {
        memory: &memory,
        region,
        recipes: &recipes,
        client: &client,
        mw: &mw,
        registry: &registry,
        key: &key,
        construction: &construction,
        execution: &execution,
        channel_environment: &channel_environment,
    })?;
    let queries = prepare_query_fixture(
        &memory,
        region,
        layout,
        &recipes,
        &frames,
        (registry, key, mutations.query_keys),
    )?;
    Ok(RpcFixture {
        _sealed: memory.seal(),
        frames,
        environment,
        channel_environment,
        scopes,
        execution,
        construction,
        client_cleanup,
        client,
        call,
        middleware_cleanup: mw.cleanup,
        middleware_memory: mw.memory,
        middleware: mw.middleware,
        mutation_cleanup: mutations.mutation_cleanup,
        mutation_memory: mutations.mutation_memory,
        mutation: mutations.mutation,
        middleware_mutation_cleanup: mutations.middleware_mutation_cleanup,
        middleware_mutation_memory: mutations.middleware_mutation_memory,
        middleware_mutation: mutations.middleware_mutation,
        queries,
        counters: TestCounters {
            handler: handler_calls,
            waiting: waiting_calls,
            before: mw.before_calls,
            after: mw.after_calls,
        },
    })
}

fn verify_queries_and_cleanup(fixture: &RpcFixture) -> Result<(), Box<dyn std::error::Error>> {
    let q = &fixture.queries;
    let unfunded_registry = crate::reactivity::InvalidationRegistry::new(crate::PubSubOptions {
        capacity: NonZeroUsize::MIN,
        overflow: crate::PubSubOverflow::DropOldest,
        replay: crate::ReplayPolicy::None,
    })
    .map_err(|error| format!("ordinary registry: {error:?}"))?;
    let unfunded_eval = Arc::new(AtomicUsize::new(0));
    let unfunded_dep = Arc::new(AtomicUsize::new(0));
    let eval_calls = Arc::clone(&unfunded_eval);
    let dep_calls = Arc::clone(&unfunded_dep);
    let evaluator = move || -> Effect<i64, Error, Environment> {
        eval_calls.fetch_add(1, Ordering::SeqCst);
        crate::effect_die! { defect: crate::Defect::new("unfunded query called its evaluator"), }
    };
    let (refused, allocations) = counted_test_allocations(|| {
        crate::reactive_query! {
            registry: unfunded_registry,
            dependencies: std::iter::once(q.key.clone()).inspect(|_| {
                dep_calls.fetch_add(1, Ordering::SeqCst);
            }),
            evaluate: evaluator,
            memory: &q.query_memory,
        }
    });
    assert!(matches!(
        refused,
        Err(ReactiveQueryError::Memory(
            MemoryError::MissingRuntimeStorage
        ))
    ));
    assert_eq!(allocations, 0);
    assert_eq!(unfunded_eval.load(Ordering::SeqCst), 0);
    assert_eq!(unfunded_dep.load(Ordering::SeqCst), 0);

    let requests = Arc::new(AtomicUsize::new(0));
    let make_query = || {
        let requests = Arc::clone(&requests);
        let query_call = fixture.call.clone();
        RpcQueryAtom::new(
            q.registry.try_clone().map_err(ReactiveQueryError::Memory)?,
            [q.key.clone()],
            fixture.client.try_clone().map_err(ReactiveQueryError::Memory)?,
            move || {
                requests.fetch_add(1, Ordering::SeqCst);
                100
            },
            move || query_call.clone(),
            BTreeMap::new,
            RpcQueryMemory::try_new(
                &q.query_memory,
                &fixture.construction,
                &fixture.execution,
                Arc::clone(&fixture.channel_environment),
            )
            .map_err(ReactiveQueryError::Memory)?,
        )
    };
    let query = make_query().map_err(|error| format!("RPC query: {error:?}"))?;
    assert!(matches!(
        make_query(),
        Err(ReactiveQueryError::Memory(MemoryError::NoSlot))
    ));
    assert_eq!(requests.load(Ordering::SeqCst), 0);
    for expected in 1..=2 {
        let program = observe_query(query.stream(), &q.query_storage, &q.query_execution)?;
        let settled = drive(&program, &fixture.environment, &fixture.frames)?;
        let Exit::Success(AsyncResult::Settled {
            outcome: Exit::Success(value),
            ..
        }) = settled
        else {
            return Err(format!(
                "settled query pull failed: {:?}",
                settled.into_failure::<()>().err()
            )
            .into());
        };
        assert_eq!(
            value
                .with(|value| *value)
                .map_err(|error| format!("query value: {error:?}"))?,
            101
        );
        assert_eq!(requests.load(Ordering::SeqCst), expected);
        assert_eq!(q.query_scopes.active(), 0);
        if expected == 1 {
            let refused = observe_query(query.stream(), &q.query_storage, &q.query_execution)?;
            assert!(matches!(
                drive(&refused, &fixture.environment, &fixture.frames)?,
                Exit::Fail(ReactiveQueryError::Memory(MemoryError::NoSlot))
            ));
            assert_eq!(requests.load(Ordering::SeqCst), 1);
            assert_eq!(q.query_scopes.active(), 0);
        }
        drop(value);
    }
    drop(query);
    drop(make_query().map_err(|error| format!("RPC query reuse: {error:?}"))?);
    verify_failed_query_cleanup(fixture)
}

fn verify_failed_query_cleanup(fixture: &RpcFixture) -> Result<(), Box<dyn std::error::Error>> {
    let q = &fixture.queries;
    let failed_evaluations = Arc::new(AtomicUsize::new(0));
    let evaluator_calls = Arc::clone(&failed_evaluations);
    let evaluator_storage = fixture.construction.try_clone()?;
    let evaluator_cleanup = fixture.client_cleanup.try_clone()?;
    let evaluate = move || -> Effect<i64, Error, Environment> {
        evaluator_calls.fetch_add(1, Ordering::SeqCst);
        match evaluator_cleanup.reserve_failures() {
            Ok(mut rest) => {
                rest.push(crate::CleanupFailure::ReleaseFailure(Error::Domain(-9)));
                let outcome = Exit::FinalizationFailed(crate::Finalization {
                    primary: crate::PrimaryOutcome::Failed(Error::Domain(-7)),
                    first: crate::CleanupFailure::ReleaseFailure(Error::Domain(-8)),
                    rest,
                });
                crate::effect! { from_exit_once; storage: &evaluator_storage, exit: outcome, }
            }
            Err(error) => Effect::construction_refused(&evaluator_storage, error),
        }
    };
    let failed_query = crate::reactive_query! {
        registry: q.registry.try_clone()?, dependencies: [q.key.clone()], memory: &q.query_memory,
        evaluate: evaluate,
    }
    .map_err(|error| format!("failing query: {error:?}"))?;
    for expected in 1..=2 {
        let program = observe_query(failed_query.stream(), &q.query_storage, &q.query_execution)?;
        let Exit::Success(AsyncResult::Settled {
            outcome: Exit::FinalizationFailed(details),
            ..
        }) = drive(&program, &fixture.environment, &fixture.frames)?
        else {
            return Err("expected a settled primary and cleanup failure".into());
        };
        let crate::PrimaryOutcome::Failed(primary) = details.primary else {
            return Err("expected the primary domain error".into());
        };
        let crate::CleanupFailure::ReleaseFailure(first) = details.first else {
            return Err("expected the first cleanup error".into());
        };
        let [crate::CleanupFailure::ReleaseFailure(later)] = details.rest.as_slice() else {
            return Err("expected the later cleanup error".into());
        };
        assert!(
            primary
                .with(|error| matches!(error, Error::Domain(-7)))
                .map_err(|error| format!("primary error: {error:?}"))?
        );
        assert!(
            first
                .with(|error| matches!(error, Error::Domain(-8)))
                .map_err(|error| format!("first cleanup error: {error:?}"))?
        );
        assert!(
            later
                .with(|error| matches!(error, Error::Domain(-9)))
                .map_err(|error| format!("later cleanup error: {error:?}"))?
        );
        drop(details.rest);
        drop(first);
        if expected == 1 {
            let refused =
                observe_query(failed_query.stream(), &q.query_storage, &q.query_execution)?;
            assert!(matches!(
                drive(&refused, &fixture.environment, &fixture.frames)?,
                Exit::Fail(ReactiveQueryError::Memory(MemoryError::NoSlot))
            ));
            assert_eq!(failed_evaluations.load(Ordering::SeqCst), 1);
        }
        drop(primary);
        assert_eq!(failed_evaluations.load(Ordering::SeqCst), expected);
        assert_eq!(q.query_scopes.active(), 0);
    }
    Ok(())
}

fn assert_client_available(fixture: &RpcFixture, expected: usize) -> Result<(), Box<dyn std::error::Error>> {
    assert!(matches!(
        drive(
            &fixture.client.admission.available(),
            &fixture.environment,
            &fixture.frames
        )?,
        Exit::Success(value) if value == expected
    ));
    Ok(())
}

fn verify_client_calls(fixture: &RpcFixture) -> Result<(), Box<dyn std::error::Error>> {
    let c = &fixture.counters;
    let held = (0..8)
        .map(|_| fixture.client_cleanup.reserve_failures())
        .collect::<Result<Vec<_>, _>>()?;
    let (refused, refusal_allocations) = counted_test_allocations(|| {
        let program = fixture.client.call(
            &fixture.construction,
            &fixture.execution,
            Arc::clone(&fixture.channel_environment),
            41,
            fixture.call.clone(),
            BTreeMap::new(),
        );
        let outcome = drive(
            &program.try_clone_recipe()?,
            &fixture.environment,
            &fixture.frames,
        )?;
        Ok::<_, MemoryError>((program, outcome))
    });
    let (program, refused) = refused?;
    assert!(matches!(
        refused,
        Exit::Fail(Error::Admission(SemaphoreError::Memory(
            MemoryError::NoSlot
        )))
    ));
    assert_eq!(c.handler.load(Ordering::SeqCst), 0);
    assert_eq!(refusal_allocations, 0);
    drop(held);
    let (success, _success_allocations) =
        counted_test_allocations(|| drive(&program, &fixture.environment, &fixture.frames));
    assert!(matches!(success?, Exit::Success(42)));
    assert_eq!(c.handler.load(Ordering::SeqCst), 1);
    assert_client_available(fixture, 1)?;
    let domain = drive(
        &fixture.client.call(
            &fixture.construction,
            &fixture.execution,
            Arc::clone(&fixture.channel_environment),
            0,
            fixture.call.clone(),
            BTreeMap::new(),
        ),
        &fixture.environment,
        &fixture.frames,
    )?;
    assert!(matches!(domain, Exit::Fail(Error::Domain(-7))));
    assert_eq!(c.handler.load(Ordering::SeqCst), 2);
    assert_client_available(fixture, 1)
}

fn verify_middleware_calls(fixture: &RpcFixture) -> Result<(), Box<dyn std::error::Error>> {
    let c = &fixture.counters;
    let held_middleware = (0..8)
        .map(|_| fixture.middleware_cleanup.reserve_failures())
        .collect::<Result<Vec<_>, _>>()?;
    let (refused, middleware_refusal_allocations) = counted_test_allocations(|| {
        let program = fixture.middleware.call(
            &fixture.middleware_memory,
            41,
            fixture.call.clone(),
            BTreeMap::new(),
        );
        let outcome = drive(
            &program.try_clone_recipe()?,
            &fixture.environment,
            &fixture.frames,
        )?;
        Ok::<_, MemoryError>((program, outcome))
    });
    let (program, refused) = refused?;
    assert!(matches!(
        refused,
        Exit::Fail(MiddlewareError::Client(Error::Admission(
            SemaphoreError::Memory(MemoryError::NoSlot)
        )))
    ));
    assert_eq!(c.before.load(Ordering::SeqCst), 0);
    assert_eq!(c.after.load(Ordering::SeqCst), 0);
    assert_eq!(c.handler.load(Ordering::SeqCst), 2);
    assert_eq!(middleware_refusal_allocations, 0);
    drop(held_middleware);
    let (success, _middleware_success_allocations) =
        counted_test_allocations(|| drive(&program, &fixture.environment, &fixture.frames));
    assert!(matches!(success?, Exit::Success(84)));
    assert_eq!(c.before.load(Ordering::SeqCst), 1);
    assert_eq!(c.after.load(Ordering::SeqCst), 1);
    assert_eq!(c.handler.load(Ordering::SeqCst), 3);
    assert!(matches!(
        drive(
            &fixture.middleware.call(
                &fixture.middleware_memory,
                -1,
                fixture.call.clone(),
                BTreeMap::new()
            ),
            &fixture.environment,
            &fixture.frames
        )?,
        Exit::Fail(MiddlewareError::Before(-11))
    ));
    assert_eq!(c.handler.load(Ordering::SeqCst), 3);
    assert_eq!(c.after.load(Ordering::SeqCst), 1);
    assert!(matches!(
        drive(
            &fixture.middleware.call(
                &fixture.middleware_memory,
                42,
                fixture.call.clone(),
                BTreeMap::new()
            ),
            &fixture.environment,
            &fixture.frames
        )?,
        Exit::Fail(MiddlewareError::After(-12))
    ));
    assert_eq!(c.handler.load(Ordering::SeqCst), 4);
    assert_client_available(fixture, 1)?;
    assert!(matches!(
        drive(
            &fixture.middleware.call(
                &fixture.middleware_memory,
                0,
                fixture.call.clone(),
                BTreeMap::new()
            ),
            &fixture.environment,
            &fixture.frames
        )?,
        Exit::Fail(MiddlewareError::Client(Error::Domain(-7)))
    ));
    assert_eq!(c.before.load(Ordering::SeqCst), 4);
    assert_eq!(c.after.load(Ordering::SeqCst), 2);
    assert_eq!(c.handler.load(Ordering::SeqCst), 5);
    assert_client_available(fixture, 1)
}

fn verify_client_and_middleware(fixture: &RpcFixture) -> Result<(), Box<dyn std::error::Error>> {
    verify_client_calls(fixture)?;
    verify_middleware_calls(fixture)
}

fn verify_rpc_mutation(
    fixture: &RpcFixture,
    subscription: &crate::Subscription<crate::reactivity::InvalidationBatch>,
) -> Result<(), Box<dyn std::error::Error>> {
    let q = &fixture.queries;
    let c = &fixture.counters;
    let held_mutation = (0..8)
        .map(|_| fixture.mutation_cleanup.reserve_failures())
        .collect::<Result<Vec<_>, _>>()?;
    let (refused, mutation_refusal_allocations) = counted_test_allocations(|| {
        let program = fixture.mutation.execute(
            &fixture.mutation_memory,
            41,
            fixture.call.clone(),
            BTreeMap::new(),
        );
        let outcome = drive(
            &program.try_clone_recipe()?,
            &fixture.environment,
            &fixture.frames,
        )?;
        Ok::<_, MemoryError>((program, outcome))
    });
    let (program, refused) = refused?;
    assert!(matches!(
        refused,
        Exit::Fail(MutationError::Memory(MemoryError::NoSlot))
    ));
    assert_eq!(c.handler.load(Ordering::SeqCst), 5);
    assert_eq!(mutation_refusal_allocations, 0);
    assert!(matches!(
        drive(
            &q.registry.revision_of(q.query_keys.try_clone()?),
            &fixture.environment,
            &fixture.frames
        )?,
        Exit::Success(None)
    ));
    drop(held_mutation);
    let (success, _mutation_success_allocations) =
        counted_test_allocations(|| drive(&program, &fixture.environment, &fixture.frames));
    assert!(matches!(success?, Exit::Success(42)));
    assert_eq!(c.handler.load(Ordering::SeqCst), 6);
    assert!(matches!(
        drive(
            &q.registry.revision_of(q.query_keys.try_clone()?),
            &fixture.environment,
            &fixture.frames
        )?,
        Exit::Success(Some(revision)) if revision.get() == 1
    ));
    let event = drive(
        &subscription.take_with_storage(&q.subscription_storage),
        &fixture.environment,
        &fixture.frames,
    )?;
    assert!(matches!(
        &event,
        Exit::Success(crate::SubscriptionEvent::Item(batch))
            if batch.revision.get() == 1 && batch.keys.as_ref() == std::slice::from_ref(&q.key)
    ));
    drop(event);
    assert!(matches!(
        drive(
            &fixture.mutation.execute(
                &fixture.mutation_memory,
                0,
                fixture.call.clone(),
                BTreeMap::new()
            ),
            &fixture.environment,
            &fixture.frames
        )?,
        Exit::Fail(MutationError::Client(Error::Domain(-7)))
    ));
    assert_eq!(c.handler.load(Ordering::SeqCst), 7);
    assert!(matches!(
        drive(
            &q.registry.revision_of(q.query_keys.try_clone()?),
            &fixture.environment,
            &fixture.frames
        )?,
        Exit::Success(Some(revision)) if revision.get() == 1
    ));
    Ok(())
}

fn verify_middleware_mutation(
    fixture: &RpcFixture,
    subscription: &crate::Subscription<crate::reactivity::InvalidationBatch>,
) -> Result<(), Box<dyn std::error::Error>> {
    let q = &fixture.queries;
    let c = &fixture.counters;
    let held_mutation = (0..8)
        .map(|_| fixture.middleware_mutation_cleanup.reserve_failures())
        .collect::<Result<Vec<_>, _>>()?;
    let (refused, middleware_mutation_refusal_allocations) = counted_test_allocations(|| {
        let program = fixture.middleware_mutation.execute(
            &fixture.middleware_mutation_memory,
            42,
            fixture.call.clone(),
            BTreeMap::new(),
        );
        let outcome = drive(
            &program.try_clone_recipe()?,
            &fixture.environment,
            &fixture.frames,
        )?;
        Ok::<_, MemoryError>((program, outcome))
    });
    let (program, refused) = refused?;
    assert!(matches!(
        refused,
        Exit::Fail(MiddlewareMutationError::Memory(MemoryError::NoSlot))
    ));
    assert_eq!(c.handler.load(Ordering::SeqCst), 7);
    assert_eq!(c.before.load(Ordering::SeqCst), 4);
    assert_eq!(c.after.load(Ordering::SeqCst), 2);
    assert_eq!(middleware_mutation_refusal_allocations, 0);
    drop(held_mutation);
    assert!(matches!(
        drive(&program, &fixture.environment, &fixture.frames)?,
        Exit::Fail(MiddlewareMutationError::CommittedWithMiddlewareFailure(-12))
    ));
    assert_eq!(c.handler.load(Ordering::SeqCst), 8);
    assert_eq!(c.after.load(Ordering::SeqCst), 3);
    assert!(matches!(
        drive(
            &q.registry.revision_of(q.query_keys.try_clone()?),
            &fixture.environment,
            &fixture.frames
        )?,
        Exit::Success(Some(revision)) if revision.get() == 2
    ));
    let event = drive(
        &subscription.take_with_storage(&q.subscription_storage),
        &fixture.environment,
        &fixture.frames,
    )?;
    assert!(matches!(
        &event,
        Exit::Success(crate::SubscriptionEvent::Item(batch)) if batch.revision.get() == 2
    ));
    drop(event);
    Ok(())
}

fn verify_mutations_and_cancellation(
    fixture: &RpcFixture,
) -> Result<(), Box<dyn std::error::Error>> {
    let q = &fixture.queries;
    let subscription = match drive(&q.registry.subscribe(), &fixture.environment, &fixture.frames)?
    {
        Exit::Success(subscription) => subscription,
        Exit::Fail(error) => return Err(format!("mutation subscription: {error:?}").into()),
        Exit::Die(_) | Exit::Interrupted | Exit::FinalizationFailed(_) => {
            return Err("mutation subscription did not succeed".into());
        }
    };
    verify_rpc_mutation(fixture, &subscription)?;
    verify_middleware_mutation(fixture, &subscription)?;
    subscription.close_now();
    drop(subscription);
    verify_middleware_query_and_cancellation(fixture)
}

fn verify_middleware_query_and_shutdown(
    fixture: &RpcFixture,
) -> Result<(), Box<dyn std::error::Error>> {
    let q = &fixture.queries;
    let c = &fixture.counters;
    let query_call = fixture.call.clone();
    let middleware_query = RpcMiddlewareQueryAtom::new(
        q.registry.try_clone()?,
        [q.key.clone()],
        fixture.middleware.try_clone()?,
        crate::reactivity::RpcMiddlewareQueryRequest {
            request: || 100,
            call: move || query_call.clone(),
            metadata: BTreeMap::new,
        },
        &q.middleware_query_memory,
        fixture.middleware_memory.try_clone()?,
    )
    .map_err(|error| format!("RPC middleware query: {error:?}"))?;
    let program = observe_query(
        middleware_query.stream(),
        &q.query_storage,
        &q.query_execution,
    )?;
    let settled = drive(&program, &fixture.environment, &fixture.frames)?;
    let Exit::Success(AsyncResult::Settled {
        outcome: Exit::Success(value),
        ..
    }) = settled
    else {
        return Err("expected a successful middleware query value".into());
    };
    assert_eq!(
        value
            .with(|value| *value)
            .map_err(|error| format!("middleware query value: {error:?}"))?,
        202
    );
    assert_eq!(q.query_scopes.active(), 0);
    assert_eq!(c.after.load(Ordering::SeqCst), 4);
    assert!(matches!(
        drive(
            &q.registry.shutdown(crate::PubSubShutdown::Discard),
            &fixture.environment,
            &fixture.frames
        )?,
        Exit::Success(true)
    ));
    assert!(matches!(
        drive(
            &fixture.middleware_mutation.execute(
                &fixture.middleware_mutation_memory,
                41,
                fixture.call.clone(),
                BTreeMap::new()
            ),
            &fixture.environment,
            &fixture.frames
        )?,
        Exit::Fail(MiddlewareMutationError::CommittedWithoutInvalidation(
            crate::reactivity::InvalidationError::PubSub(crate::PubSubError::Shutdown)
        ))
    ));
    assert_eq!(c.handler.load(Ordering::SeqCst), 9);
    assert_eq!(c.after.load(Ordering::SeqCst), 4);
    assert!(matches!(
        drive(
            &q.registry.revision_of(q.query_keys.try_clone()?),
            &fixture.environment,
            &fixture.frames
        )?,
        Exit::Success(Some(revision)) if revision.get() == 2
    ));
    assert_client_available(fixture, 1)
}

fn verify_client_cancellation_and_retry(
    fixture: &RpcFixture,
) -> Result<(), Box<dyn std::error::Error>> {
    let c = &fixture.counters;
    let interrupted = fixture.client.call(
        &fixture.construction,
        &fixture.execution,
        Arc::clone(&fixture.channel_environment),
        -1,
        fixture.call.clone(),
        BTreeMap::new(),
    );
    {
        let mut pending = pin!(interrupted.run_cancellable_with_frames(
            Arc::clone(&fixture.environment),
            fixture.frames.try_clone()?,
        ));
        let mut context = Context::from_waker(Waker::noop());
        for _ in 0..512 {
            assert!(pending.as_mut().poll(&mut context).is_pending());
            if c.waiting.load(Ordering::SeqCst) == 1 {
                break;
            }
        }
        assert_eq!(c.waiting.load(Ordering::SeqCst), 1);
        assert_client_available(fixture, 0)?;
        assert!(fixture.environment.1.request());
        let exit = (0..512).find_map(|_| match pending.as_mut().poll(&mut context) {
            Poll::Pending => None,
            Poll::Ready(exit) => Some(exit),
        });
        assert!(matches!(exit, Some(Exit::Interrupted)), "{exit:?}");
        assert_client_available(fixture, 1)?;
        assert_eq!(fixture.scopes.active(), 0);
    }
    let retry = fixture.client.call_with_storage(
        &fixture.construction,
        &fixture.execution,
        Arc::clone(&fixture.channel_environment),
        41,
        fixture.call.clone(),
        BTreeMap::new(),
    );
    assert!(matches!(
        drive(&retry, &fixture.environment, &fixture.frames)?,
        Exit::Success(42)
    ));
    assert_eq!(c.handler.load(Ordering::SeqCst), 10);
    Ok(())
}

fn verify_middleware_query_and_cancellation(
    fixture: &RpcFixture,
) -> Result<(), Box<dyn std::error::Error>> {
    verify_middleware_query_and_shutdown(fixture)?;
    verify_client_cancellation_and_retry(fixture)
}

#[test]
fn ordinary_encoded_rpc_refuses_before_handler_then_retries_and_preserves_domain_reply()
-> Result<(), Box<dyn std::error::Error>> {
    let fixture = build_rpc_fixture()?;
    verify_queries_and_cleanup(&fixture)?;
    verify_client_and_middleware(&fixture)?;
    verify_mutations_and_cancellation(&fixture)?;
    Ok(())
}
