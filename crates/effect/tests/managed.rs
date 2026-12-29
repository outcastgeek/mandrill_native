extern crate effect as fx;
/// Prepared scope lifecycle backing used by managed resource integration tests.
pub use tasks::scope_memory;
use effect::http::*;
use effect::websocket::*;
use effect::*;
use futures_executor::block_on;
use std::cell::Cell;
use std::collections::VecDeque;
use std::num::NonZeroUsize;
use std::sync::{
    Arc, Mutex,
    atomic::{AtomicUsize, Ordering},
};
use std::time::Duration;
#[path = "support/drive.rs"]
mod drive;
#[path = "support/task_cases.rs"]
/// Independent task provider used by managed resource scenarios.
pub mod tasks;
struct Env {
    tasks: tasks::Threads,
    clock: TestClock,
    cancel: Cancellation,
}
impl Env {
    /// Create the managed fixture environment with fresh task, clock, and cancellation capabilities.
    pub fn try_default() -> Result<Self, fx::memory::MemoryError> {
        Ok(Self {
            tasks: tasks::Threads::default(),
            clock: TestClock::default(),
            cancel: Cancellation::try_new()?,
        })
    }
}

impl HasTaskSpawner for Env {
    type Tasks = tasks::Threads;
    fn task_spawner(&self) -> &tasks::Threads {
        &self.tasks
    }
}
impl HasClock for Env {
    type Clock = TestClock;
    fn clock(&self) -> &TestClock {
        &self.clock
    }
}
impl HasCancellation for Env {
    fn cancellation(&self) -> &Cancellation {
        &self.cancel
    }
}
/// Creates a fresh shared atomic counter for a resource lifecycle assertion.
fn count() -> Arc<AtomicUsize> {
    Arc::new(AtomicUsize::new(0))
}
/// Maps zero to one when constructing a fixture capacity.
const fn nz(value: usize) -> NonZeroUsize {
    NonZeroUsize::MIN.saturating_add(value.saturating_sub(1))
}
/// Clones a handle inside an effect fixture closure, unwinding on unexpected exhaustion.
fn clone_fixture<T>(result: Result<T, effect::memory::MemoryError>, label: &str) -> T {
    result.unwrap_or_else(|error| {
        std::panic::resume_unwind(Box::new(format!("{label}: {error:?}")))
    })
}
/// Caller-owned storage for the managed transport fixtures; no provider chooses a pool.
struct Funded<R, E: Send + 'static> {
    base: Arc<R>,
    recipes: effect::memory::FramePool<'static>,
    frames: effect::memory::RunFrames,
    cleanup: PreparedCleanupConfig<E>,
    response_failures: PreparedCleanupConfig<std::convert::Infallible>,
    response_memory: HttpResponseMemory,
    response_utf8: PreparedUtf8DiagnosticPool,
    request_memory: effect::HttpRequestMemory,
    socket_memory: WebSocketMemory,
    socket_execution: PreparedScopedExecution<E>,
}
impl<R, E: Send + 'static> std::ops::Deref for Funded<R, E> {
    type Target = R;
    fn deref(&self) -> &R {
        &self.base
    }
}
impl<R: HasHttpTransport, E: Send + 'static> HasHttpTransport for Funded<R, E> {
    type Transport = R::Transport;
    fn http_transport(&self) -> &Self::Transport {
        self.base.http_transport()
    }
}
impl<R: HasClock, E: Send + 'static> HasClock for Funded<R, E> {
    type Clock = R::Clock;
    fn clock(&self) -> &Self::Clock {
        self.base.clock()
    }
}
impl<R: HasCancellation, E: Send + 'static> HasCancellation for Funded<R, E> {
    fn cancellation(&self) -> &Cancellation {
        self.base.cancellation()
    }
}
/// Provisions the managed fixture with the default HTTP body-memory capacity.
fn funded<R, E: Send + 'static>(
    base: Arc<R>,
) -> Result<Arc<Funded<R, E>>, effect::memory::MemoryError> {
    funded_body(
        base,
        HttpBodyMemoryCapacity {
            retained_bodies: 4,
            body_bytes: 256,
        },
    )
}
/// Prepares HTTP response/request memories and panic diagnostics for a fixture.
fn prepare_http_memories(
    memory: &effect::memory::PreparedMemory<'static>,
    region: effect::memory::RegionId,
    body_capacity: HttpBodyMemoryCapacity,
) -> Result<
    (
        effect::PreparedPanicPool,
        effect::PreparedUtf8DiagnosticPool,
        HttpResponseMemory,
        effect::HttpRequestMemory,
    ),
    effect::memory::MemoryError,
> {
    use effect::memory::Bytes;
    let response_headers = HttpHeadersMemory::prepare(
        memory,
        region,
        HttpHeadersCapacity {
            tables: 8,
            headers: 8,
            key_bytes: 32,
            value_bytes: 128,
        },
    )?;
    let response_panics = effect::PreparedPanicPool::prepare(
        memory,
        region,
        effect::PreparedPanicConfig {
            slots: 16,
            bytes_per_message: Bytes::new(128),
            overflow: effect::PanicMessageOverflow::Utf8Prefix,
        },
    )?;
    let response_utf8 = effect::PreparedUtf8DiagnosticPool::prepare(memory, region, 8)?;
    let response_bodies = HttpBodyMemory::prepare(memory, region, body_capacity)?;
    let response_memory = HttpResponseMemory::prepare(
        memory,
        region,
        HttpResponseMemoryCapacity {
            responses: 4,
            concurrent_reads: nz(2),
            drain_listeners: 4,
            cancellation_listeners: 16,
        },
        &response_headers,
        &response_panics,
        &response_utf8,
        &response_bodies,
    )?;
    let request_memory = effect::HttpRequestMemory::prepare(
        memory,
        region,
        effect::HttpRequestMemoryCapacity {
            urls: 4,
            url_bytes: 128,
            extension_methods: 1,
            extension_method_bytes: 32,
            bodies: 4,
            body_bytes: 256,
        },
    )?;
    Ok((
        response_panics,
        response_utf8,
        response_memory,
        request_memory,
    ))
}
/// Prepares `WebSocket` storage for a managed transport fixture.
fn prepare_socket_memory(
    memory: &effect::memory::PreparedMemory<'static>,
    region: effect::memory::RegionId,
    recipes: &effect::memory::FramePool<'static>,
) -> Result<WebSocketMemory, effect::memory::MemoryError> {
    let socket_cleanup = PreparedCleanupConfig::new(
        PreparedCleanupPool::<WebSocketError>::prepare(memory, region, 16, 8)?,
        memory.frames(
            region,
            16,
            PreparedCleanupPool::<WebSocketError>::frame_layout(),
        )?,
    );
    let socket_metadata = WebSocketMetadataMemory::prepare(
        memory,
        region,
        WebSocketMetadataCapacity {
            uris: 2,
            uri_bytes: 128,
            protocol_sets: 2,
            protocols_per_set: 2,
            protocol_bytes: 32,
            close_descriptions: 4,
            close_description_bytes: 128,
        },
    )?;
    WebSocketMemory::prepare(
        memory,
        region,
        WebSocketMemoryCapacity {
            connections: 2,
            operations: nz(4),
            send_waiters: 4,
            receive_waiters: 4,
            close_waiters: 2,
            drain_listeners: 2,
            retained_messages: 4,
            message_bytes: 256,
        },
        recipes,
        &socket_cleanup,
        &socket_metadata,
    )
}
/// Provisions the managed fixture with the supplied HTTP body-memory capacity.
fn funded_body<R, E: Send + 'static>(
    base: Arc<R>,
    body_capacity: HttpBodyMemoryCapacity,
) -> Result<Arc<Funded<R, E>>, effect::memory::MemoryError> {
    use effect::memory::{Bytes, MemoryError, MemoryPlan, Partition, RegionId, RunFrames};
    let region = RegionId::named("managed-transport-storage");
    let capacity = Bytes::new(4 * 1024 * 1024);
    let memory = MemoryPlan::new(
        capacity,
        &[Partition {
            id: region,
            capacity,
        }],
    )?
    .metadata(region)?
    .alignment(64)?
    .prepare()?;
    let layout =
        std::alloc::Layout::from_size_align(5504, 64).map_err(|_| MemoryError::InvalidLayout)?;
    let frames = RunFrames::new(
        memory.frames(region, 128, layout)?,
        memory.frames(region, 64, layout)?,
    )?
    .with_cancellation(&memory, region, 4, 16)?;
    let cleanup = PreparedCleanupConfig::new(
        PreparedCleanupPool::<E>::prepare(&memory, region, 16, 8)?,
        memory.frames(region, 16, PreparedCleanupPool::<E>::frame_layout())?,
    );
    let response_failures = PreparedCleanupConfig::new(
        PreparedCleanupPool::<std::convert::Infallible>::prepare(&memory, region, 16, 8)?,
        memory.frames(
            region,
            16,
            PreparedCleanupPool::<std::convert::Infallible>::frame_layout(),
        )?,
    );
    let (response_panics, response_utf8, response_memory, request_memory) =
        prepare_http_memories(&memory, region, body_capacity)?;
    let recipes = memory.frames(region, 64, layout)?;
    let socket_memory = prepare_socket_memory(&memory, region, &recipes)?;
    let scopes = effect_scope! {prepare_pool;memory:memory,metadata:region,scopes:2,limits:PreparedScopeLimits {finalizers:1,segments:0},callbacks:memory.frames(region,16,layout)?,cleanup:cleanup.try_clone()?,panic_diagnostics:response_panics.try_clone()?,}?;
    let socket_execution = effect_scope! {prepare_execution;scopes:&scopes,frames:&frames,}?;
    let environment = Arc::new(Funded {
        base,
        recipes,
        frames,
        cleanup,
        response_failures,
        response_memory,
        response_utf8,
        request_memory,
        socket_memory,
        socket_execution,
    });
    let _sealed = memory.seal();
    Ok(environment)
}

#[test]
/// Verify cache shares owned non-`Clone` values and honors invalidation, expiry, and eviction.
fn cache_shares_owned_nonclone_values_then_invalidates_expires_and_evicts()
-> Result<(), fx::memory::MemoryError> {
    struct Value(Cell<usize>);
    let scope_memory = scope_memory::ScopeMemory::prepare_parallel(32, 4)?;
    let scope_storage = scope_memory.construction(|_| SharedValue::new(()))?;

    let env = Arc::new(Env::try_default()?);
    let calls = count();
    let loads = Arc::clone(&calls);
    let program: Effect<(), SharedValue<()>, Env> = effect_scope! {storage:&scope_storage,execution:&scope_memory.execution,
    body: move |scope| {
            let loads = Arc::clone(&loads);
            effect! {
                let loads = Arc::clone(&loads);
                let cache = Cache::make(clone_fixture(scope.try_clone(), "test clone"), CacheConfig { equal: Arc::new(|a: &usize,b| a==b), ttl: Some(Duration::from_secs(2)), capacity: CacheCapacity::Bounded(NonZeroUsize::MIN), cache_failure: Arc::new(|()| false) }, move |_| { let loads = Arc::clone(&loads); effect_sync! { body: move || Value(Cell::new(loads.fetch_add(1,Ordering::SeqCst))), } })?;
                let first = cache.get(1)?;
                let second = cache.get(1)?;
                assert_eq!(first.with(|value| std::ptr::from_ref(value) as usize), second.with(|value| std::ptr::from_ref(value) as usize));
                assert_eq!(first.with(|value| value.0.get()), Ok(0));
                cache.invalidate(1)?;
                let reloaded = cache.get(1)?;
                assert_eq!(reloaded.with(|value| value.0.get()), Ok(1));
                effect_future! { with_env; body: |env: Arc<Env>, _| env.clock.advance(Duration::from_secs(2)), }?;
                let expired = cache.get(1)?;
                assert_eq!(expired.with(|value| value.0.get()), Ok(2));
                cache.get(2)?;
                let evicted = cache.get(1)?;
                assert_eq!(evicted.with(|value| value.0.get()), Ok(4));
            }
        },
    };
    assert!(matches!(
        block_on(
            program.run_with_frames(Arc::clone(&env), scope_memory.frames.try_clone()?)
        ),
        Exit::Success(())
    ));
    assert_eq!(calls.load(Ordering::SeqCst), 5);
    env.tasks.finish();
    Ok(())
}
#[test]
/// Verify concurrent misses share one producer and observed cleanup does not stay retained.
fn concurrent_cache_misses_share_one_producer_and_observed_cleanup_is_not_retained()
-> Result<(), fx::memory::MemoryError> {
    let scope_memory = scope_memory::ScopeMemory::prepare_parallel(32, 4)?;
    let scope_storage = scope_memory.construction(|_| SharedValue::new(()))?;

    let parallel_authority = Arc::new((
        scope_storage.try_clone()?,
        scope_memory.execution.try_clone()?,
    ));
    let env = Arc::new(Env::try_default()?);
    let calls = count();
    let loads = Arc::clone(&calls);
    let program: Effect<(), SharedValue<()>, Env> = effect_scope! {storage:&scope_storage,execution:&scope_memory.execution,
    body: move |scope| {
            let loads = Arc::clone(&loads);
            let parallel_authority=Arc::clone(&parallel_authority);
            effect! {
                let parallel_authority=Arc::clone(&parallel_authority);
                let loads = Arc::clone(&loads);
                let cache = cache! {storage:&parallel_authority.0,scope:clone_fixture(scope.try_clone(), "test clone"),config:CacheConfig { equal: Arc::new(|a: &usize,b| a==b), ttl: None, capacity: CacheCapacity::Unbounded, cache_failure: Arc::new(|()| false) },options:CacheOptions {ttl:CacheTtl::Fixed(None),admission:CacheAdmission::Unbounded},load:move |_| { let loads = Arc::clone(&loads); effect_sync! { body: move || loads.fetch_add(1,Ordering::SeqCst), } },}?;
                let results = effect_all_concurrent! { storage:&parallel_authority.0,execution:&parallel_authority.1,concurrency: nz(4), items: (0..16).map(|_| cache.get(1)).collect(), }?;
                assert!(results.iter().all(|value| value.with(|value| *value) == Ok(0)));
            }
        },
    };
    let outcome = block_on(
        program.run_with_frames(Arc::clone(&env), scope_memory.frames.try_clone()?),
    );
    assert!(
        matches!(outcome, Exit::Success(())),
        "concurrent cache outcome: {outcome:?}; storage: {:?}; callbacks: {:?}",
        scope_memory.frames.usage(),
        scope_memory.callbacks.usage()
    );
    assert_eq!(calls.load(Ordering::SeqCst), 1);
    let cleanup: Effect<(), SharedValue<()>, Env> = effect_scope! {storage:&scope_storage,execution:&scope_memory.execution,
    body: |scope| {
            effect! {
                let cache = Cache::make(clone_fixture(scope.try_clone(), "test clone"), CacheConfig { equal: Arc::new(|a: &usize,b| a==b), ttl: None, capacity: CacheCapacity::NoRetention, cache_failure: Arc::new(|()| false) }, |_| effect_resource! {
    ensuring; program: effect_sync! { body: || (), }, release: { let __dsl_cleanup = effect_die! { defect: Defect::from(LibraryDefect::ProviderClosed), }; move |_| __dsl_cleanup.clone() },
    })?;
                let observed = effect_future! { exit_with_context; body: move |env: Arc<Env>, native: NativeContext| { let cache = clone_fixture(cache.try_clone(), "test clone"); async move { Exit::Success(native.run(cache.get(1),env).await) } }, }?;
                assert!(matches!(observed, Exit::FinalizationFailed(_)));
            }
        },
    };
    assert!(matches!(
        block_on(
            cleanup.run_with_frames(Arc::clone(&env), scope_memory.frames.try_clone()?)
        ),
        Exit::Success(())
    ));
    env.tasks.finish();
    Ok(())
}
#[test]
/// Verify rejected cache submission preserves the provider defect cause.
fn rejected_cache_submission_keeps_the_reported_provider_cause()
-> Result<(), fx::memory::MemoryError> {
    struct Reject;
    impl TaskSpawner for Reject {
        fn spawn(&self, task: ScheduledTask) -> Result<(), Defect> {
            drop(task);
            Err(Defect::from(LibraryDefect::ProviderCapacityFull))
        }
    }
    struct Rejected(TestClock, Reject);
    impl HasClock for Rejected {
        type Clock = TestClock;
        fn clock(&self) -> &TestClock {
            &self.0
        }
    }
    impl HasTaskSpawner for Rejected {
        type Tasks = Reject;
        fn task_spawner(&self) -> &Reject {
            &self.1
        }
    }
    let scope_memory = scope_memory::ScopeMemory::prepare_parallel(32, 4)?;
    let scope_storage = scope_memory.construction(|_| SharedValue::new(()))?;

    let program: Effect<(), SharedValue<()>, Rejected> = effect_scope! {storage:&scope_storage,execution:&scope_memory.execution,
    body: |scope| {
            effect! {
     bind;
     program: Cache::make(
                clone_fixture(scope.try_clone(), "test clone"),
                CacheConfig {
                    equal: Arc::new(|a: &usize, b| a == b),
                    ttl: None,
                    capacity: CacheCapacity::Unbounded,
                    cache_failure: Arc::new(|()| false),
                },
                |_| effect_sync! { body: || (), },
            ),
     body: |cache| effect_map! { program: cache.get(1), map: |_| (), },
     }
        },
    };
    assert!(
        matches!(block_on(program.run_with_frames(Arc::new(Rejected(TestClock::default(),Reject)),scope_memory.frames.try_clone()?)), Exit::Die(defect) if defect.kind() == DefectKind::Library(LibraryDefect::ProviderCapacityFull))
    );
    Ok(())
}
#[test]
/// Verify weak cache ownership avoids settled value-to-key cycles and keeps partitions separate.
fn weak_cache_never_retains_a_settled_value_to_key_cycle_and_partitions_are_separate()
-> Result<(), fx::memory::MemoryError> {
    let scope_memory = scope_memory::ScopeMemory::prepare_parallel(32, 4)?;
    let scope_storage = scope_memory.construction(|_| SharedValue::new(()))?;

    let env = Arc::new(Env::try_default()?);
    let calls = count();
    let loads = Arc::clone(&calls);
    let program: Effect<(), SharedValue<()>, Env> = effect_scope! {storage:&scope_storage,execution:&scope_memory.execution,
    body: move |scope| {
            let loads = Arc::clone(&loads);
            effect! {
                let loads = Arc::clone(&loads);
                let key = Arc::new(String::from("key"));
                let weak = Arc::downgrade(&key);
                let cache = WeakCache::make(clone_fixture(scope.try_clone(), "test clone"))?;
                let source = Arc::clone(&key);
                let first = weak_cache! { cache: cache, key: &key, load: move || { let source = Arc::clone(&source); effect_sync! { body: move || Arc::clone(&source), } }, }?;
                let loads = Arc::clone(&loads);
                let partition = weak_cache! { partition: CachePartition::Named(Arc::from("other")), cache: cache, key: &key, load: move || { let loads = Arc::clone(&loads); effect_sync! { body: move || { loads.fetch_add(1,Ordering::SeqCst); Arc::new(String::from("separate")) }, } }, }?;
                assert_eq!(partition.with(|value| value.as_str() == "separate"), Ok(true));
                drop(partition); drop(key); drop(first);
                assert!(weak.upgrade().is_none());
            }
        },
    };
    assert!(matches!(
        block_on(
            program.run_with_frames(Arc::clone(&env), scope_memory.frames.try_clone()?)
        ),
        Exit::Success(())
    ));
    assert_eq!(calls.load(Ordering::SeqCst), 1);
    env.tasks.finish();
    Ok(())
}
#[test]
/// Verify independent pool population and resource ownership across admission, validation, expiry, and disposal.
fn pool_population_is_independent_and_capacity_validation_ttl_and_disposal_own_resources()
-> Result<(), fx::memory::MemoryError> {
    struct Resource(usize);
    impl Drop for Resource {
        fn drop(&mut self) {}
    }
    let scope_memory = scope_memory::ScopeMemory::prepare(32, 4)?;
    let scope_storage = scope_memory.construction(|_| ())?;

    let env = Arc::new(Env::try_default()?);
    let created = count();
    let disposed = count();
    let gate = Latch::new();
    let creating = Arc::clone(&created);
    let disposing = Arc::clone(&disposed);
    let wait = gate.clone();
    let program: Effect<(), (), Env> = effect_scope! {storage:&scope_storage,execution:&scope_memory.execution,
    body: move |scope| {
            let creating = Arc::clone(&creating);
            let disposing = Arc::clone(&disposing);
            let wait = wait.clone();
            let create = effect! { let creating = Arc::clone(&creating); let wait = wait.clone(); let resource = effect_sync! { body: move || Resource(creating.fetch_add(1,Ordering::SeqCst)), }?; wait.await_open()?; resource };
            effect! {
                let disposing = Arc::clone(&disposing);
                let scope = clone_fixture(scope.try_clone(), "test clone");
                let pool = pool! { scope: clone_fixture(scope.try_clone(), "test clone"), capacity: PoolCapacity::Bounded(nz(2)), idle_ttl: Some(Duration::from_secs(2)), create: create.clone(), validate: |resource: &Resource| { let valid = resource.0 != usize::MAX; effect_sync! { body: move || valid, } }, dispose: move |resource| { let disposing = Arc::clone(&disposing); effect_sync! { once; body: move || { drop(resource); disposing.fetch_add(1,Ordering::SeqCst); }, } },  }?;
                pool.ensure_size(2)?;
                let idle = pool! { exists_idle; pool: pool, predicate: |_| true, }?; assert!(idle);
                let lease = pool.acquire(clone_fixture(scope.try_clone(), "test clone"))?;
                assert!(lease.with(|resource| resource.0 < 2).unwrap_or(false));
                let status = lease.release()?; assert_eq!(status, PoolEndStatus::Clean);
                assert!(lease.with(|_| ()).is_err());
                effect_future! { with_env; body: |env: Arc<Env>, _| env.clock.advance(Duration::from_secs(2)), }?;
                let replacement = pool.acquire(scope)?;
                assert!(replacement.with(|resource| resource.0 >= 2).unwrap_or(false));
                replacement.discard()?;
                pool.set_capacity(PoolCapacity::Bounded(NonZeroUsize::MIN))?;
            }
        },
    };
    let mut run = Box::pin(
        program.run_with_frames(Arc::clone(&env), scope_memory.frames.try_clone()?),
    );
    drive::until(run.as_mut(), || created.load(Ordering::SeqCst) == 2);
    assert_eq!(
        block_on(gate.open::<(), Env>().run(Arc::clone(&env))),
        Exit::Success(true)
    );
    assert_eq!(block_on(run), Exit::Success(()));
    assert_eq!(
        created.load(Ordering::SeqCst),
        disposed.load(Ordering::SeqCst)
    );
    env.tasks.finish();
    Ok(())
}

struct Body {
    bytes: &'static [u8],
    reads: Arc<AtomicUsize>,
    closes: Arc<AtomicUsize>,
    fail_close: bool,
    fail_read: bool,
}
impl HttpBody for Body {
    fn read(
        &self,
        _: Cancellation,
        frames: &effect::memory::FramePool<'static>,
        mut destination: HttpBodyStorage,
    ) -> Result<TransportFuture<HttpBodyStorage, HttpBodyReadError>, effect::memory::MemoryError>
    {
        let admitted = PreparedTransportFuture::reserve(frames, std::future::ready)?;
        self.reads.fetch_add(1, Ordering::SeqCst);
        let result = self
            .bytes
            .chunks(2)
            .try_for_each(|chunk| {
                destination.append(chunk)?;
                if self.fail_read {
                    return Err(HttpBodyReadError::Defect(
                        LibraryDefect::ProviderClosed.into(),
                    ));
                }
                Ok(())
            })
            .map(|()| destination);
        Ok(admitted.bind(result))
    }
    fn abort(&self) -> Result<(), Defect> {
        Ok(())
    }
}
/// Records a body close and returns the configured close defect when requested.
async fn close_http_body(body: Arc<Body>) -> Result<(), Defect> {
    body.closes.fetch_add(1, Ordering::SeqCst);
    if body.fail_close {
        Err(Defect::from(LibraryDefect::ProviderClosed))
    } else {
        Ok(())
    }
}
struct HttpEnv {
    status: HttpStatus,
    bytes: &'static [u8],
    reads: Arc<AtomicUsize>,
    closes: Arc<AtomicUsize>,
    fail_close: bool,
    fail_read: bool,
}
impl HttpTransport for HttpEnv {
    fn send(
        &self,
        _: HttpRequest,
        _: Cancellation,
        response_storage: HttpResponseStorage,
        frames: &effect::memory::FramePool<'static>,
    ) -> Result<TransportFuture<HttpResponse, HttpTransportError>, effect::memory::MemoryError>
    {
        let closing = PreparedTransportFuture::reserve(frames, close_http_body)?;
        let status = self.status;
        let bytes = self.bytes;
        let reads = self.reads.clone();
        let closes = self.closes.clone();
        let fail_close = self.fail_close;
        let fail_read = self.fail_read;
        TransportFuture::prepare(frames, move || async move {
            let body = Arc::new(Body {
                bytes,
                reads,
                closes,
                fail_close,
                fail_read,
            });
            let closing = closing.bind(body.clone());
            HttpResponse::new(
                status,
                std::iter::empty::<(&str, &str)>(),
                OwnedHttpBody::new(body, closing),
                response_storage,
            )
            .await
        })
    }
}
impl HasHttpTransport for HttpEnv {
    type Transport = Self;
    fn http_transport(&self) -> &Self {
        self
    }
}
/// Selects the HTTP response fixture parameters for a given test case index.
const fn http_case(case: usize) -> (HttpStatus, &'static [u8], bool, bool, usize, usize) {
    match case {
        0 => (HttpStatus(200), b"b\xc3\xa9dy".as_slice(), false, false, 1, 8),
        1 => (HttpStatus(500), b"ignored".as_slice(), false, false, 1, 8),
        2 => (HttpStatus(200), b"a\xf0\x90".as_slice(), true, false, 1, 8),
        3 => (HttpStatus(200), b"body".as_slice(), false, false, 0, 8),
        4 => (HttpStatus(200), b"body".as_slice(), false, false, 1, 8),
        5 => (HttpStatus(200), b"oversized".as_slice(), false, false, 1, 4),
        6 => (HttpStatus(200), b"body".as_slice(), true, true, 1, 8),
        _ => (HttpStatus(200), b"a\xf0\x90".as_slice(), false, false, 1, 8),
    }
}
/// Verifies the outcome for a single HTTP ownership/cleanup test case.
fn assert_http_case_outcome<R>(
    case: usize,
    outcome: Exit<HttpBodyText, FetchFailure>,
    env: &Funded<HttpEnv, FetchFailure>,
    run: &R,
) -> Result<(), Box<dyn std::error::Error>>
where
    R: Fn() -> Result<Exit<HttpBodyText, FetchFailure>, effect::memory::MemoryError>,
{
    match (case, outcome) {
        (0, Exit::Success(text)) => {
            assert_eq!(text.as_str()?, "bédy");
            let alias = text.try_clone()?;
            drop(text);
            assert!(matches!(
                run()?,
                Exit::Fail(FetchFailure::Memory(effect::memory::MemoryError::NoSlot))
            ));
            drop(alias);
            assert!(matches!(run()?, Exit::Success(text) if text.as_str() == Ok("bédy")));
        }
        (1, Exit::Fail(FetchFailure::Http(HttpStatus(500))))
        | (3 | 4, Exit::Fail(FetchFailure::Memory(effect::memory::MemoryError::NoSlot)))
        | (
            5,
            Exit::Fail(FetchFailure::Memory(
                effect::memory::MemoryError::ValueTooLarge { .. },
            )),
        ) => (),
        (2 | 6, Exit::FinalizationFailed(details)) => {
            match details.primary {
                PrimaryOutcome::Failed(FetchFailure::Decode(defect)) => {
                    if case == 2 {
                        assert_eq!(
                            defect
                                .utf8_error()
                                .map(|error| (error.valid_up_to(), error.error_len())),
                            Some((1, None))
                        );
                    } else {
                        assert_eq!(
                            defect.kind(),
                            DefectKind::Library(LibraryDefect::ProviderClosed)
                        );
                    }
                }
                other @ (PrimaryOutcome::Succeeded
                | PrimaryOutcome::Failed(_)
                | PrimaryOutcome::Defected(_)
                | PrimaryOutcome::WasInterrupted) => {
                    return Err(format!("unexpected read primary: {other:?}").into());
                }
            }
            assert!(matches!(details.first, CleanupFailure::ReleaseDefect(_)));
            assert!(details.rest.is_empty());
        }
        (7, Exit::Fail(FetchFailure::Decode(defect))) => {
            assert_eq!(
                defect
                    .utf8_error()
                    .map(|error| (error.valid_up_to(), error.error_len())),
                Some((1, None))
            );
            // The returned diagnostic retains its slot until its last owner drops.
            let reservations: Vec<_> = (0..7)
                .map(|_| env.response_utf8.try_reserve())
                .collect::<Result<_, _>>()?;
            assert!(matches!(
                env.response_utf8.try_reserve(),
                Err(effect::memory::MemoryError::NoSlot)
            ));
            drop(defect);
            assert!(env.response_utf8.try_reserve().is_ok());
            drop(reservations);
            assert!(matches!(run()?, Exit::Fail(FetchFailure::Decode(_))));
        }
        (_, other) => return Err(format!("case {case}: {other:?}").into()),
    }
    Ok(())
}
#[test]
/// Verify HTTP retains ownership of rejected responses and preserves body and cleanup failures.
fn http_owns_rejected_and_invalid_responses_and_preserves_body_plus_cleanup_failure()
-> Result<(), Box<dyn std::error::Error>> {
    // One public-path suite covers read ownership, refusal and close ordering.
    for case in 0..8 {
        let (status, bytes, fail_close, fail_read, body_slots, body_bytes) = http_case(case);
        let env = funded_body::<_, FetchFailure>(
            Arc::new(HttpEnv {
                status,
                bytes,
                reads: count(),
                closes: count(),
                fail_close,
                fail_read,
            }),
            HttpBodyMemoryCapacity {
                retained_bodies: body_slots,
                body_bytes,
            },
        )?;
        let occupied: Vec<_> = if case == 4 {
            (0..8)
                .map(|_| env.response_utf8.try_reserve())
                .collect::<Result<_, _>>()?
        } else {
            Vec::new()
        };
        let request = env.request_memory.request(
            "mock://input",
            HttpMethod::Get,
            HttpHeaders::new(),
            None,
        )?;
        let storage = effect! { construction; environment: &*env, select: |env| &env.recipes, on_capacity: FetchFailure::Memory, }?;
        let program = fetch_text(
            &storage,
            &HttpResponseContext {
                cleanup: &env.cleanup,
                response_failures: &env.response_failures,
                response_memory: &env.response_memory,
            },
            &env.socket_execution,
            request,
            |status| status == HttpStatus(200),
            |error| error,
        );
        let run = || -> Result<_, effect::memory::MemoryError> {
            let before = env.closes.load(Ordering::SeqCst);
            let outcome = block_on(
                program.run_with_frames(Arc::clone(&env), env.frames.try_clone()?),
            );
            assert_eq!(
                env.closes.load(Ordering::SeqCst),
                before + 1,
                "response closed once per public read, case {case}: {outcome:?}"
            );
            Ok(outcome)
        };
        let outcome = run()?;
        assert_eq!(env.closes.load(Ordering::SeqCst), 1);
        assert_eq!(
            env.reads.load(Ordering::SeqCst),
            usize::from(!matches!(case, 1 | 3 | 4))
        );
        drop(occupied);
        assert_http_case_outcome(case, outcome, &env, &run)?;
        // Both the retained body and diagnostic quotas are reusable after outcomes drop.
        let diagnostics: Vec<_> = (0..8)
            .map(|_| env.response_utf8.try_reserve())
            .collect::<Result<_, _>>()?;
        drop(diagnostics);
        if matches!(case, 2 | 5 | 6) {
            assert!(!matches!(
                run()?,
                Exit::Fail(FetchFailure::Memory(effect::memory::MemoryError::NoSlot))
            ));
        }
    }
    Ok(())
}
struct Socket {
    frames: Mutex<VecDeque<WebSocketFrame>>,
    sent: Arc<AtomicUsize>,
    disposed: Arc<AtomicUsize>,
    aborted: Arc<AtomicUsize>,
    abort: Cancellation,
}
impl WebSocket for Socket {
    fn send(
        &self,
        _: WebSocketMessage,
        _: Cancellation,
        frames: &effect::memory::FramePool<'static>,
    ) -> Result<TransportFuture<()>, effect::memory::MemoryError> {
        let admitted = PreparedTransportFuture::reserve(frames, std::future::ready)?;
        self.sent.fetch_add(1, Ordering::SeqCst);
        Ok(admitted.bind(Ok(())))
    }
    fn receive(
        &self,
        _: NonZeroUsize,
        _: Cancellation,
        frames: &effect::memory::FramePool<'static>,
        _: WebSocketTextStorage,
    ) -> Result<TransportFuture<WebSocketFrame, WebSocketTransportError>, effect::memory::MemoryError>
    {
        let admitted = PreparedTransportFuture::reserve(frames, std::future::ready)?;
        let frame = self
            .frames
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .pop_front();
        Ok(admitted.bind(
            frame.ok_or_else(|| {
                WebSocketTransportError::Defect(LibraryDefect::ProviderClosed.into())
            }),
        ))
    }
    fn close(
        &self,
        _: Cancellation,
        frames: &effect::memory::FramePool<'static>,
    ) -> Result<TransportFuture<()>, effect::memory::MemoryError> {
        let aborted = self.abort.try_clone()?;
        TransportFuture::prepare(frames, move || async move {
            let _ = aborted.cancelled().await;
            Ok(())
        })
    }
    fn abort(&self) -> Result<(), Defect> {
        self.aborted.fetch_add(1, Ordering::SeqCst);
        let _ = self.abort.request();
        Ok(())
    }
    fn subprotocol(&self) -> Option<&str> {
        None
    }
}
/// Records disposal of the owned socket.
async fn dispose_socket(socket: Arc<Socket>) -> Result<(), Defect> {
    socket.disposed.fetch_add(1, Ordering::SeqCst);
    Ok(())
}
/// Reserves the disposal future before transferring the socket into its owned handle.
fn owned_socket(
    socket: Arc<Socket>,
    frames: &effect::memory::FramePool<'static>,
) -> Result<OwnedWebSocket, effect::memory::MemoryError> {
    let disposal = PreparedTransportFuture::reserve(frames, dispose_socket)?;
    Ok(OwnedWebSocket::new(socket.clone(), disposal.bind(socket)))
}
#[test]
/// Verify `WebSocket` fragments assemble within message bounds and close timeout awaits disposal.
fn websocket_assembles_fragments_bounds_messages_and_disposes_after_close_timeout()
-> Result<(), effect::memory::MemoryError> {
    let env = funded::<_, WebSocketError>(Arc::new(Env::try_default()?))?;
    let storage = effect! { construction; environment: &*env, select: |env| &env.recipes, on_capacity: WebSocketError::Memory, }?;
    let disposed = count();
    let sent = count();
    let aborted = count();
    let socket = Arc::new(Socket {
        frames: Mutex::new(VecDeque::from([
            WebSocketFrame::Data {
                kind: WebSocketFragmentKind::Text,
                bytes: b"he".to_vec().into(),
                end: false,
            },
            WebSocketFrame::Data {
                kind: WebSocketFragmentKind::Continuation,
                bytes: b"llo".to_vec().into(),
                end: true,
            },
        ])),
        sent: Arc::clone(&sent),
        disposed: Arc::clone(&disposed),
        aborted: Arc::clone(&aborted),
        abort: Cancellation::try_new()?,
    });
    let program = effect_socket! { storage: &storage, cleanup: &env.cleanup,memory:&env.socket_memory,execution:&env.socket_execution, limits: WebSocketLimits {
        max_message_bytes: nz(5),
        receive_buffer_bytes: nz(2),
        close_timeout: Duration::from_secs(2),
    }, acquire:effect_from_result! {once;storage:&storage,result:owned_socket(socket,&env.recipes).map_err(WebSocketError::Memory),}, body: |connection| {
        let connection = match connection.with(WebSocketConnection::try_clone) {
            Ok(Ok(connection)) => connection,
            Ok(Err(error))=>return effect_fail! {error:WebSocketError::Memory(error),},
            Err(defect) => return effect_die! { defect: defect, },
        };
        effect! {
            let checked_connection=connection.try_clone().map_err(WebSocketError::Memory);
            let connection=effect_from_result! {once;result:checked_connection,}?;
            let received = connection.receive()?;
            assert!(matches!(received,WebSocketReceive::Message(WebSocketMessage::Text(text)) if text.as_ref()=="hello"));
            let oversized = connection.send(WebSocketMessage::Text(Arc::<str>::from("too long").into())).either()?;
            assert!(matches!(oversized, Err(WebSocketError::MessageTooLarge { .. })));
        }
    }, };
    assert!(matches!(
        block_on(program.run_with_frames(Arc::clone(&env), env.frames.try_clone()?)),
        Exit::Success(())
    ));
    assert_eq!(sent.load(Ordering::SeqCst), 0);
    assert_eq!(disposed.load(Ordering::SeqCst), 1);
    let socket = Arc::new(Socket {
        frames: Mutex::new(VecDeque::new()),
        sent,
        disposed: Arc::clone(&disposed),
        aborted: Arc::clone(&aborted),
        abort: Cancellation::try_new()?,
    });
    let program = effect_socket! { storage: &storage, cleanup: &env.cleanup,memory:&env.socket_memory,execution:&env.socket_execution, limits: WebSocketLimits {
        max_message_bytes: nz(5),
        receive_buffer_bytes: nz(2),
        close_timeout: Duration::from_secs(2),
    }, acquire:effect_from_result! {once;storage:&storage,result:owned_socket(socket,&env.recipes).map_err(WebSocketError::Memory),}, body: |connection| {
        connection
            .with(WebSocketConnection::close)
            .unwrap_or_else(|_| effect_try_sync! { body: { let __dsl_error = || WebSocketError::Closed; move || Err(__dsl_error()) }, on_error: ::core::convert::identity, })
    }, };
    let mut run = Box::pin(program.run_with_frames(Arc::clone(&env), env.frames.try_clone()?));
    drive::until(run.as_mut(), || env.clock.pending() == 1);
    let (outcome, advanced) = block_on(futures_util::future::join(
        run,
        env.clock.advance(Duration::from_secs(2)),
    ));
    assert!(advanced.is_ok());
    assert!(matches!(outcome, Exit::Fail(WebSocketError::CloseTimeout)));
    assert_eq!(disposed.load(Ordering::SeqCst), 2);
    assert!(aborted.load(Ordering::SeqCst) >= 2);
    Ok(())
}

#[test]
/// Verify interrupting one cache waiter preserves production and root cancellation joins cleanup.
fn cache_waiter_interruption_preserves_producer_and_root_cancellation_joins_cleanup()
-> Result<(), fx::memory::MemoryError> {
    let scope_memory = scope_memory::ScopeMemory::prepare_parallel(32, 4)?;
    let scope_storage = scope_memory.construction(|_| SharedValue::new(()))?;

    let env = Arc::new(Env::try_default()?);
    let calls = count();
    let loaded = Arc::clone(&calls);
    let started = Latch::new();
    let released = Latch::new();
    let program: Effect<(), SharedValue<()>, Env> = effect_scope! {storage:&scope_storage,execution:&scope_memory.execution,
    body: move |scope| {
            let loaded = Arc::clone(&loaded);
            let started = started.clone();
            let released = released.clone();
            effect! {
                let scope=clone_fixture(scope.try_clone(), "test clone"); let loaded=Arc::clone(&loaded); let started=started.clone(); let released=released.clone();
                let load_started=started.clone(); let load_released=released.clone();
                let cache=Cache::make(clone_fixture(scope.try_clone(), "test clone"),CacheConfig { equal:Arc::new(|a:&usize,b|a==b), ttl:None,capacity:CacheCapacity::Unbounded,cache_failure:Arc::new(|()|false) },move |_| { let loaded=Arc::clone(&loaded); let started=load_started.clone(); let released=load_released.clone(); effect! { let loaded=Arc::clone(&loaded); let started=started.clone(); let released=released.clone(); effect_sync! { body: move|| { loaded.fetch_add(1,Ordering::SeqCst); }, }?; started.open()?; released.await_open()?; 7usize } })?;
                let first=scope.fork(cache.get(1))?;
                started.await_open()?;
                let cancelled=first.interrupt()?;
                assert!(matches!(cancelled,Exit::Interrupted));
                let second=scope.fork(cache.get(1))?;
                released.open()?;
                let value=second.join()?;
                assert_eq!(value.with(|value|*value),Ok(7));
            }
        },
    };
    assert!(matches!(
        block_on(
            program.run_with_frames(Arc::clone(&env), scope_memory.frames.try_clone()?)
        ),
        Exit::Success(())
    ));
    assert_eq!(calls.load(Ordering::SeqCst), 1);
    env.tasks.finish();
    let env = Arc::new(Env::try_default()?);
    let started = count();
    let entered = Arc::clone(&started);
    let cleaned = count();
    let cleanup = Arc::clone(&cleaned);
    let program: Effect<(), SharedValue<()>, Env> = effect_scope! {storage:&scope_storage,execution:&scope_memory.execution,
    body: move |scope| {
            let entered = Arc::clone(&entered);
            let cleanup = Arc::clone(&cleanup);
            effect! {
     bind;
     program: Cache::make(
                scope,
                CacheConfig {
                    equal: Arc::new(|a: &usize, b| a == b),
                    ttl: None,
                    capacity: CacheCapacity::Unbounded,
                    cache_failure: Arc::new(|()| false),
                },
                move |_| {
                    let entered = Arc::clone(&entered);
                    let cleanup = Arc::clone(&cleanup);
                    effect_resource! {
    ensuring; program: effect_future! { body: move |cancel| {
                        entered.fetch_add(1, Ordering::SeqCst);
                        async move {
                            let _ = cancel.cancelled().await;
                        }
                    }, }, release: { let __dsl_cleanup = effect_sync! { body: move || {
                        cleanup.fetch_add(1, Ordering::SeqCst);
                    }, }; move |_| __dsl_cleanup.clone() },
    }
                },
            ),
     body: |cache| effect_map! { program: cache.get(1), map: |_| (), },
     }
        },
    };
    let mut run =
        Box::pin(program.run_cancellable_with_frames(
            Arc::clone(&env),
            scope_memory.frames.try_clone()?,
        ));
    drive::until(run.as_mut(), || started.load(Ordering::SeqCst) == 1);
    assert!(env.cancel.request());
    assert!(matches!(block_on(run), Exit::Interrupted));
    assert_eq!(cleaned.load(Ordering::SeqCst), 1);
    env.tasks.finish();
    Ok(())
}

#[test]
/// Verify invalid idle replacement and pool discard preserve canonical cleanup errors.
fn pool_invalid_idle_replacement_and_discard_keep_canonical_cleanup_errors()
-> Result<(), fx::memory::MemoryError> {
    let scope_memory = scope_memory::ScopeMemory::prepare(32, 4)?;
    let scope_storage = scope_memory.construction(|_| usize::MAX)?;

    let env = Arc::new(Env::try_default()?);
    let creates = count();
    let disposals = count();
    let built = Arc::clone(&creates);
    let disposed = Arc::clone(&disposals);
    let program: Effect<(), usize, Env> = effect_scope! {storage:&scope_storage,execution:&scope_memory.execution,
    body: move |scope| {
            let built = Arc::clone(&built);
            let disposed = Arc::clone(&disposed);
            effect! {
                let scope=clone_fixture(scope.try_clone(), "test clone"); let built=Arc::clone(&built); let disposed=Arc::clone(&disposed);
                let pool=pool! { scope: clone_fixture(scope.try_clone(), "test clone"), capacity: PoolCapacity::Bounded(NonZeroUsize::MIN), idle_ttl: None, create: effect_sync! { body: move||built.fetch_add(1,Ordering::SeqCst), }, validate: |value:&usize| { let valid=*value!=0; effect_sync! { body: move||valid, } }, dispose: move |_| { let disposed=Arc::clone(&disposed); effect_sync! { body: move|| { disposed.fetch_add(1,Ordering::SeqCst); }, } },  }?;
                pool.ensure_size(1)?;
                let lease=pool.acquire(scope)?;
                assert_eq!(lease.with(|value|*value),Ok(1));
            }
        },
    };
    assert_eq!(
        block_on(
            program.run_with_frames(Arc::clone(&env), scope_memory.frames.try_clone()?)
        ),
        Exit::Success(())
    );
    assert_eq!(creates.load(Ordering::SeqCst), 2);
    assert_eq!(disposals.load(Ordering::SeqCst), 2);
    let program: Effect<(), usize, Env> = effect_scope! {storage:&scope_storage,execution:&scope_memory.execution,
    body: |scope| {
            effect! {
                let scope=clone_fixture(scope.try_clone(), "test clone");
                let pool=pool! { scope: clone_fixture(scope.try_clone(), "test clone"), capacity: PoolCapacity::Bounded(NonZeroUsize::MIN), idle_ttl: None, create: effect_sync! { body: ||(), }, validate: |()|effect_sync! { body: ||true, }, dispose: |()|effect_try_sync! { body: { let __dsl_error = ||7; move || Err(__dsl_error()) }, on_error: ::core::convert::identity, },  }?;
                let lease=pool.acquire(scope)?;
                let status=lease.discard()?;
                assert_eq!(status,PoolEndStatus::Failed);
            }
        },
    };
    assert_eq!(
        block_on(
            program.run_with_frames(Arc::clone(&env), scope_memory.frames.try_clone()?)
        ),
        Exit::FinalizationFailed(Finalization {
            primary: PrimaryOutcome::Succeeded,
            first: CleanupFailure::ReleaseFailure(7),
            rest: fx::CleanupFailures::default()
        })
    );
    env.tasks.finish();
    Ok(())
}
#[test]
/// Verify late HTTP acquisition closes its body before cancellation is published.
fn late_http_acquisition_is_closed_before_cancellation_publication()
-> Result<(), effect::memory::MemoryError> {
    struct Late(Arc<AtomicUsize>);
    impl HasHttpTransport for Late {
        type Transport = Self;
        fn http_transport(&self) -> &Self {
            self
        }
    }
    impl HttpTransport for Late {
        fn send(
            &self,
            _: HttpRequest,
            cancel: Cancellation,
            response_storage: HttpResponseStorage,
            frames: &effect::memory::FramePool<'static>,
        ) -> Result<TransportFuture<HttpResponse, HttpTransportError>, effect::memory::MemoryError>
        {
            let closing = PreparedTransportFuture::reserve(frames, close_http_body)?;
            let closes = self.0.clone();
            TransportFuture::prepare(frames, move || async move {
                let body = Arc::new(Body {
                    bytes: b"late",
                    reads: count(),
                    closes,
                    fail_close: false,
                    fail_read: false,
                });
                let closing = closing.bind(body.clone());
                let response = HttpResponse::new(
                    HttpStatus(200),
                    std::iter::empty::<(&str, &str)>(),
                    OwnedHttpBody::new(body, closing),
                    response_storage,
                )
                .await?;
                let _ = cancel.request();
                Ok(response)
            })
        }
    }
    let closes = count();
    let env = funded::<_, FetchFailure>(Arc::new(Late(Arc::clone(&closes))))?;
    let request =
        env.request_memory
            .request("mock://late", HttpMethod::Get, HttpHeaders::new(), None)?;
    let storage = effect! { construction; environment: &*env, select: |env| &env.recipes, on_capacity: FetchFailure::Memory, }?;
    let program = fetch_text(
        &storage,
        &HttpResponseContext {
            cleanup: &env.cleanup,
            response_failures: &env.response_failures,
            response_memory: &env.response_memory,
        },
        &env.socket_execution,
        request,
        |_| true,
        |error| error,
    );
    let outcome = block_on(program.run_with_frames(Arc::clone(&env), env.frames.try_clone()?));
    assert!(
        matches!(&outcome, Exit::Interrupted),
        "late acquisition outcome: {outcome:?}; frames: {:?}",
        env.frames.usage()
    );
    assert_eq!(closes.load(Ordering::SeqCst), 1);
    Ok(())
}

#[test]
/// Verify abandoned pool scope invalidates leases, closes admission, and supports recovery drain.
fn abandoned_pool_scope_invalidates_lease_closes_admission_and_recovery_drains_resource()
-> Result<(), Box<dyn std::error::Error>> {
    let scope_memory = scope_memory::ScopeMemory::prepare(32, 4)?;
    let scope_storage = scope_memory.construction(|_| ())?;

    let env = Arc::new(Env::try_default()?);
    let released = count();
    let disposed = Arc::clone(&released);
    let slot = Arc::new(Mutex::new(None::<(Pool<usize, ()>, PoolLease<usize, ()>)>));
    let exposed = Arc::clone(&slot);
    let program: Effect<(), (), Env> = effect_scope! {storage:&scope_storage,execution:&scope_memory.execution,
    body: move |scope| {
            let exposed = Arc::clone(&exposed);
            let disposed = Arc::clone(&disposed);
            effect! {
                let scope=clone_fixture(scope.try_clone(), "test clone"); let exposed=Arc::clone(&exposed); let disposed=Arc::clone(&disposed);
                let pool=pool! { scope: clone_fixture(scope.try_clone(), "test clone"), capacity: PoolCapacity::Bounded(NonZeroUsize::MIN), idle_ttl: None, create: effect_sync! { body: ||7usize, }, validate: |_|effect_sync! { body: ||true, }, dispose: move |_| { let disposed=Arc::clone(&disposed); effect_sync! { body: move|| { disposed.fetch_add(1,Ordering::SeqCst); }, } },  }?;
                let lease=pool.acquire(scope)?;
                *exposed.lock().unwrap_or_else(std::sync::PoisonError::into_inner)=Some((pool,lease));
                effect_future! { body: |_|std::future::pending::<()>(), }?;
            }
        },
    };
    let mut run = Box::pin(
        program.run_with_frames(Arc::clone(&env), scope_memory.frames.try_clone()?),
    );
    drive::until(run.as_mut(), || {
        slot.lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .is_some()
    });
    drop(run);
    let stored = slot
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .take();
    let (pool, lease) = stored.ok_or("scope did not expose its managed handle")?;
    assert!(lease.with(|value| *value).is_err());
    assert_eq!(released.load(Ordering::SeqCst), 0);
    assert_eq!(
        block_on(pool.shutdown::<Env>().run(Arc::clone(&env))),
        Exit::Success(PoolEndStatus::Failed)
    );
    assert_eq!(released.load(Ordering::SeqCst), 1);
    env.tasks.finish();
    Ok(())
}
#[test]
/// Verify abandoned cache owners and live weak associations reject new work and can be drained.
fn abandoned_cache_and_live_weak_association_reject_new_work_and_can_be_drained()
-> Result<(), Box<dyn std::error::Error>> {
    let scope_memory = scope_memory::ScopeMemory::prepare_parallel(32, 4)?;
    let scope_storage = scope_memory.construction(|_| SharedValue::new(()))?;

    let env = Arc::new(Env::try_default()?);
    let slot = Arc::new(Mutex::new(None::<Cache<usize, usize, ()>>));
    let exposed = Arc::clone(&slot);
    let program: Effect<(), SharedValue<()>, Env> = effect_scope! {storage:&scope_storage,execution:&scope_memory.execution,
    body: move |scope| {
            let exposed = Arc::clone(&exposed);
            effect! {
     bind;
     program: Cache::make(
                scope,
                CacheConfig {
                    equal: Arc::new(|a: &usize, b| a == b),
                    ttl: None,
                    capacity: CacheCapacity::Unbounded,
                    cache_failure: Arc::new(|()| false),
                },
                |_| effect_sync! { body: || 7usize, },
            ),
     body: move |cache| {
                *exposed
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner) = Some(cache);
                effect_future! { body: |_| std::future::pending::<()>(), }
            },
     }
        },
    };
    let mut run = Box::pin(
        program.run_with_frames(Arc::clone(&env), scope_memory.frames.try_clone()?),
    );
    drive::until(run.as_mut(), || {
        slot.lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .is_some()
    });
    drop(run);
    let stored = slot
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .take();
    let cache = stored.ok_or("scope did not expose its managed handle")?;
    assert!(
        matches!(block_on(cache.get::<Env>(1).run(Arc::clone(&env))),Exit::Die(defect) if defect.kind()==DefectKind::Library(LibraryDefect::CacheClosed))
    );
    assert!(matches!(
        block_on(cache.shutdown::<Env>().run(Arc::clone(&env))),
        Exit::Success(PoolEndStatus::Failed)
    ));
    let slot = Arc::new(Mutex::new(
        None::<(
            WeakCache<String, usize, ()>,
            Arc<String>,
            WeakCacheValue<String, usize, ()>,
        )>,
    ));
    let exposed = Arc::clone(&slot);
    let program: Effect<(), SharedValue<()>, Env> = effect_scope! {storage:&scope_storage,execution:&scope_memory.execution,
    body: move |scope| {
            let exposed = Arc::clone(&exposed);
            effect! {
                let scope=clone_fixture(scope.try_clone(), "test clone"); let exposed=Arc::clone(&exposed);
                let cache=WeakCache::make(scope)?;
                let key=Arc::new(String::from("live"));
                let value=weak_cache! { cache: cache, key: &key, load: ||effect_sync! { body: ||7usize, }, }?;
                *exposed.lock().unwrap_or_else(std::sync::PoisonError::into_inner)=Some((cache,key,value));
                effect_future! { body: |_|std::future::pending::<()>(), }?;
            }
        },
    };
    let mut run = Box::pin(
        program.run_with_frames(Arc::clone(&env), scope_memory.frames.try_clone()?),
    );
    drive::until(run.as_mut(), || {
        slot.lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .is_some()
    });
    drop(run);
    let stored = slot
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .take();
    let (cache, key, _value) = stored.ok_or("scope did not expose its managed handle")?;
    assert!(
        matches!(block_on(weak_cache! { cache: cache, key: &key, load: ||effect_sync! { body: ||9usize, }, }.run(Arc::clone(&env))),Exit::Die(defect) if defect.kind()==DefectKind::Library(LibraryDefect::CacheClosed))
    );
    assert!(matches!(
        block_on(cache.shutdown::<Env>().run(Arc::clone(&env))),
        Exit::Success(PoolEndStatus::Failed)
    ));
    env.tasks.finish();
    Ok(())
}
#[test]
/// Verify dependency cache retention sets and dependency fences control cached visibility.
fn dependency_cache_observes_retention_sets_and_fences_dependencies()
-> Result<(), fx::memory::MemoryError> {
    let scope_memory = scope_memory::ScopeMemory::prepare_parallel(32, 4)?;
    let scope_storage = scope_memory
        .construction(|error| SharedValue::new(DependencyCacheError::Memory(error)))?;

    let env = Arc::new(Env::try_default()?);
    let loads = count();
    let witness = Arc::clone(&loads);
    let program: Effect<(), SharedValue<DependencyCacheError<()>>, Env> = effect_scope! {storage:&scope_storage,execution:&scope_memory.execution,
    body: move |scope| {
                let loads = Arc::clone(&loads);
                effect! {
                    let loads=Arc::clone(&loads);
                    let cache=dependency_cache! { scope: clone_fixture(scope.try_clone(), "test clone"), policy: DependencyCachePolicy{retention:nz(2),maximum_active:nz(1),maximum_dependencies:nz(1),key_equal:Arc::new(|left:&usize,right|left==right),dependency_equal:Arc::new(|left:&usize,right|left==right),cache_failure:Arc::new(|()|false),ttl:CacheTtl::Fixed(None)}, load: move |key|{let key=*key;let loads=Arc::clone(&loads);effect_sync! { body: move ||{loads.fetch_add(1,Ordering::SeqCst);(key,vec![key])}, }}, }?;
                    let observed=cache.get_observed(1)?;assert_eq!(observed.observation,CacheObservation::Loaded);
                    let observed=cache.get_observed(1)?;assert_eq!(observed.observation,CacheObservation::Retained);
                    cache.set(1,7,vec![2])?;let value=cache.try_get(1)?;assert_eq!(value.as_ref().map(|value|value.with(|value|*value)),Some(Ok(7)));
                    cache.invalidate_dependency(2)?;let missing=cache.try_get(1)?;assert!(missing.is_none());
                    let observed=cache.get_observed(1)?;assert_eq!(observed.observation,CacheObservation::Loaded);
                    cache.clear()?;let missing=cache.try_get(1)?;assert!(missing.is_none());
                }
            },
    };
    assert!(matches!(
        block_on(program.run_with_frames(env, scope_memory.frames.try_clone()?)),
        Exit::Success(())
    ));
    assert_eq!(witness.load(Ordering::SeqCst), 2);
    Ok(())
}
#[test]
/// Verify dynamic TTL failure settles the cache operation while preserving cleanup.
fn dynamic_cache_ttl_failure_settles_and_preserves_cleanup() -> Result<(), fx::memory::MemoryError>
{
    let scope_memory = scope_memory::ScopeMemory::prepare_parallel(32, 4)?;
    let scope_storage = scope_memory.construction(|_| SharedValue::new(()))?;

    let env = Arc::new(Env::try_default()?);
    let program: Effect<(), SharedValue<()>, Env> = effect_scope! {storage:&scope_storage,execution:&scope_memory.execution,
    body: |scope| {
            effect! {
     bind;
     program: cache! { scope: scope, config: CacheConfig {
                    equal: Arc::new(|left: &usize, right| left == right),
                    ttl: None,
                    capacity: CacheCapacity::Bounded(NonZeroUsize::MIN),
                    cache_failure: Arc::new(|()| false),
                }, options: CacheOptions {
                    ttl: CacheTtl::Outcome(Arc::new(|_| {
                        Err(Defect::from(LibraryDefect::ClockDeadlineOverflow))
                    })),
                    admission: CacheAdmission::Unbounded,
                }, load: |_| effect_sync! { body: { let __dsl_value = 1usize; move || __dsl_value }, }, },
     body: |cache| effect_map! { program: cache.get(1), map: |_| (), },
     }
        },
    };
    assert!(matches!(
        block_on(program.run_with_frames(env, scope_memory.frames.try_clone()?)),
        Exit::FinalizationFailed(_)
    ));
    Ok(())
}

#[test]
/// Verify bounded cache refusal precedes dispatch and retired owners restore admission.
fn bounded_cache_admission_rejects_before_dispatch_and_recovers_after_retirement()
-> Result<(), fx::memory::MemoryError> {
    let scope_memory = scope_memory::ScopeMemory::prepare_parallel(32, 4)?;
    let scope_storage = scope_memory
        .construction(|_| SharedValue::new("scope capacity"))?;

    let env = Arc::new(Env::try_default()?);
    let calls = count();
    let loaded = Arc::clone(&calls);
    let started = Latch::new();
    let released = Latch::new();
    let program: Effect<(), SharedValue<&'static str>, Env> = effect_scope! {storage:&scope_storage,execution:&scope_memory.execution,
    body: move |scope| {
            let loaded = Arc::clone(&loaded);
            let started = started.clone();
            let released = released.clone();
            effect! {
                let scope=clone_fixture(scope.try_clone(), "test clone");let loaded=Arc::clone(&loaded);let started=started.clone();let released=released.clone();
                let load_started=started.clone();let load_released=released.clone();
                let cache=cache! { scope: clone_fixture(scope.try_clone(), "test clone"), config: CacheConfig{equal:Arc::new(|a:&usize,b|a==b),ttl:None,capacity:CacheCapacity::NoRetention,cache_failure:Arc::new(|_|false)}, options: CacheOptions{ttl:CacheTtl::Fixed(None),admission:CacheAdmission::Bounded{maximum:nz(1),capacity_error:Arc::new(||"full")}}, load: move |_|{let loaded=Arc::clone(&loaded);let started=load_started.clone();let released=load_released.clone();effect!{let loaded=Arc::clone(&loaded);let started=started.clone();let released=released.clone();effect_sync! { body: move||{loaded.fetch_add(1,Ordering::SeqCst);}, }?;started.open()?;released.await_open()?;7usize}}, }?;
                let first=scope.fork(cache.get_observed(1))?;started.await_open()?;
                let denied=cache.get_observed(2).either()?;assert!(matches!(denied,Err(error) if error.with(|error|*error)==Ok("full")));
                released.open()?;let observed=first.join()?;assert_eq!(observed.observation,CacheObservation::Loaded);
                let observed=cache.get_observed(2)?;assert_eq!(observed.observation,CacheObservation::Loaded);
            }
        },
    };
    assert!(matches!(
        block_on(
            program.run_with_frames(Arc::clone(&env), scope_memory.frames.try_clone()?)
        ),
        Exit::Success(())
    ));
    assert_eq!(calls.load(Ordering::SeqCst), 2);
    env.tasks.finish();
    Ok(())
}

/// Asserts that concurrent cache observations share a single load and `set` fences the active generation.
fn assert_observed_cache_sharing(
    env: &Arc<Env>,
    cache: &Cache<usize, usize, ()>,
    loads: &Arc<AtomicUsize>,
    comparisons: &Arc<AtomicUsize>,
    released: &Latch,
) -> Result<(), String> {
    let first = cache.get_observed(1);
    let mut first = Box::pin(first.run(Arc::clone(env)));
    drive::until(first.as_mut(), || loads.load(Ordering::SeqCst) == 1);
    comparisons.store(0, Ordering::SeqCst);
    let second = cache.get_observed(1);
    let mut second = Box::pin(second.run(Arc::clone(env)));
    drive::until(second.as_mut(), || comparisons.load(Ordering::SeqCst) > 0);
    assert!(matches!(
        block_on(released.open::<(), Env>().run(Arc::clone(env))),
        Exit::Success(true)
    ));
    let Exit::Success(first) = block_on(first) else {
        return Err(String::from("first cache observation must load"));
    };
    let Exit::Success(second) = block_on(second) else {
        return Err(String::from("second cache observation must share the load"));
    };
    assert_eq!(first.observation, CacheObservation::Loaded);
    assert_eq!(second.observation, CacheObservation::Shared);
    assert!(
        matches!(block_on(cache.get_observed(1).run(Arc::clone(env))),Exit::Success(value) if value.observation==CacheObservation::Retained)
    );
    // A fresh blocked producer is replaced, joined, and cannot publish over set.
    let third = cache.get_observed(2);
    let mut third = Box::pin(third.run(Arc::clone(env)));
    drive::until(third.as_mut(), || loads.load(Ordering::SeqCst) == 2);
    assert!(matches!(
        block_on(cache.set(2, 99).run(Arc::clone(env))),
        Exit::Success(())
    ));
    assert!(!matches!(block_on(third), Exit::Success(_)));
    assert!(
        matches!(block_on(cache.get_observed(2).run(Arc::clone(env))),Exit::Success(value) if value.value.with(|value|*value)==Ok(99))
    );
    Ok(())
}

#[test]
/// Verify cache observation distinguishes shared loading and explicit set fences the active generation.
fn cache_observation_distinguishes_shared_loading_and_set_fences_active_generation()
-> Result<(), Box<dyn std::error::Error>> {
    let scope_memory = scope_memory::ScopeMemory::prepare_parallel(32, 4)?;
    let scope_storage = scope_memory.construction(|_| SharedValue::new(()))?;

    let env = Arc::new(Env::try_default()?);
    let slot = Arc::new(Mutex::new(None::<Cache<usize, usize, ()>>));
    let exposed = Arc::clone(&slot);
    let loads = count();
    let entered = Arc::clone(&loads);
    let comparisons = count();
    let matched = Arc::clone(&comparisons);
    let released = Latch::new();
    let load_release = released.clone();
    let blocked_release = Latch::new();
    let program: Effect<(), SharedValue<()>, Env> = effect_scope! {storage:&scope_storage,execution:&scope_memory.execution,
    body: move |scope| {
            let exposed = Arc::clone(&exposed);
            let entered = Arc::clone(&entered);
            let matched = Arc::clone(&matched);
            let load_release = load_release.clone();
            let blocked_release = blocked_release.clone();
            effect! {
     bind;
     program: Cache::make(
                scope,
                CacheConfig {
                    equal: Arc::new(move |left: &usize, right| {
                        matched.fetch_add(1, Ordering::SeqCst);
                        left == right
                    }),
                    ttl: None,
                    capacity: CacheCapacity::Unbounded,
                    cache_failure: Arc::new(|()| false),
                },
                move |key| {
                    let key = *key;
                    let entered = Arc::clone(&entered);
                    let released = if key == 2 {
                        blocked_release.clone()
                    } else {
                        load_release.clone()
                    };
                    effect_map! { program: { let __dsl_left_program = effect_sync! { body: move || {
                        entered.fetch_add(1, Ordering::SeqCst);
                    }, }; let __dsl_right_program = released.await_open(); effect! { let __dsl_right_program = __dsl_right_program.clone(); let __dsl_left_program = __dsl_left_program.clone(); let __dsl_left = __dsl_left_program?; let __dsl_right = __dsl_right_program?; (__dsl_left, __dsl_right) } }, map: move |_| key, }
                },
            ),
     body: move |cache| {
                match exposed.lock() {
                    Ok(mut slot) => *slot = Some(cache),
                    Err(error) => return effect_die! { defect: Defect::new(error.to_string()), },
                }
                effect_future! { body: |_| std::future::pending::<()>(), }
            },
     }
        },
    };
    let mut program = Box::pin(
        program.run_with_frames(Arc::clone(&env), scope_memory.frames.try_clone()?),
    );
    drive::until(program.as_mut(), || {
        slot.lock().map_or(true, |slot| slot.is_some())
    });
    let cache = slot
        .lock()
        .map_err(|error| format!("cache slot: {error}"))?
        .take()
        .ok_or("missing exposed cache")?;
    assert_observed_cache_sharing(&env, &cache, &loads, &comparisons, &released)?;
    drop(program);
    assert!(matches!(
        block_on(cache.shutdown::<Env>().run(Arc::clone(&env))),
        Exit::Success(_)
    ));
    env.tasks.finish();
    Ok(())
}
