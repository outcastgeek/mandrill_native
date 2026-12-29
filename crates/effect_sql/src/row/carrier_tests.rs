//! Concrete row-read callbacks stay lazy and retain their native execution context.
#![expect(
    clippy::result_large_err,
    reason = "row carrier tests retain unboxed native RowError"
)]
use super::*;
use std::alloc::{GlobalAlloc, Layout};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::task::{Context, Poll, Waker};

thread_local! {
    static ALLOCATIONS: std::cell::Cell<Option<usize>> = const { std::cell::Cell::new(None) };
}
/// Global allocator wrapper that counts request-thread allocation calls without allocating itself.
struct Counter;
/// Increment the active thread-local allocation observation when measurement is enabled.
fn allocation() {
    let _ = ALLOCATIONS.try_with(|count| {
        if let Some(value) = count.get() {
            count.set(Some(value.saturating_add(1)));
        }
    });
}
/// Retained process memory allocator underlying allocation-counted row decoder tests.
static PROCESS_ALLOCATOR: effect::memory::ProgramAllocator =
    effect::memory::ProgramAllocator::with_process_root(effect::memory::Bytes::new(
        64 * 1024 * 1024,
    ));

// SAFETY: forwards the exact caller contracts to the process region. Counting
// uses const-initialized thread-local storage and never allocates.
unsafe impl GlobalAlloc for Counter {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        allocation();
        // SAFETY: unchanged valid incoming layout.
        unsafe { PROCESS_ALLOCATOR.alloc(layout) }
    }
    unsafe fn alloc_zeroed(&self, layout: Layout) -> *mut u8 {
        allocation();
        // SAFETY: unchanged valid incoming layout.
        unsafe { PROCESS_ALLOCATOR.alloc_zeroed(layout) }
    }
    unsafe fn realloc(&self, pointer: *mut u8, layout: Layout, size: usize) -> *mut u8 {
        allocation();
        // SAFETY: unchanged live pointer, original layout, and requested size.
        unsafe { PROCESS_ALLOCATOR.realloc(pointer, layout, size) }
    }
    unsafe fn dealloc(&self, pointer: *mut u8, layout: Layout) {
        // SAFETY: unchanged live allocation and its exact layout.
        unsafe { PROCESS_ALLOCATOR.dealloc(pointer, layout) }
    }
}
#[global_allocator]
/// Install the counting wrapper as this test binary's global allocator.
static ALLOCATOR: Counter = Counter;
/// Run a synchronous measured region and return its value plus observed global allocations.
pub fn counted<T>(run: impl FnOnce() -> T) -> (T, usize) {
    ALLOCATIONS.with(|count| count.set(Some(0)));
    let result = run();
    let count = ALLOCATIONS.with(|count| count.replace(None));
    (result, count.unwrap_or(usize::MAX))
}

#[test]
/// Check that the test allocator detects global traffic before using it to assert allocation freedom.
fn allocation_counter_observes_global_traffic() -> Result<(), std::collections::TryReserveError> {
    let (bytes, allocations) = counted(|| {
        let mut bytes = Vec::<u8>::new();
        bytes.try_reserve_exact(32)?;
        Ok::<_, std::collections::TryReserveError>(std::hint::black_box(bytes))
    });
    let mut bytes = bytes?;
    assert!(allocations > 0, "global allocator counting is inactive");
    bytes.push(7);
    assert_eq!(std::hint::black_box(&bytes).first().copied(), Some(7));
    Ok(())
}

async fn fixture(
    case: impl Fn(&RowContext<()>) + Send + Sync + 'static,
) -> Result<(), Box<dyn std::error::Error>> {
    fixture_outcome(case, false).await
}
async fn fixture_outcome(
    case: impl Fn(&RowContext<()>) + Send + Sync + 'static,
    interrupted: bool,
) -> Result<(), Box<dyn std::error::Error>> {
    fixture_instrumented(case, interrupted, None).await
}
async fn fixture_instrumented(
    case: impl Fn(&RowContext<()>) + Send + Sync + 'static,
    interrupted: bool,
    instrumentation: Option<Arc<dyn effect::PollInstrumentation>>,
) -> Result<(), Box<dyn std::error::Error>> {
    let pool = sqlx::TursoPoolOptions::new()
        .max_connections(1)
        .connect_with(sqlx::TursoConnectOptions::new())
        .await?;
    let memory = decoder_memory()?;
    let rows = memory.frames(RegionId(0), 1, Layout::new::<TursoRow>())?;
    let row = rows.reserve::<TursoRow>()?.initialize_shared(
        sqlx::query("SELECT 7 AS number, NULL AS absent")
            .fetch_one(&pool)
            .await?,
    );
    let (scope_execution, _, scope_frames) = decoder_execution_parts(&memory)?;
    let layout = Layout::from_size_align(4096, std::mem::align_of::<usize>())
        .map_err(|_| MemoryError::InvalidLayout)?;
    let scope_recipes = memory.frames(RegionId(0), 8, layout)?;
    let scope_storage =
        effect::effect! {construction;pool:&scope_recipes,on_capacity:RowError::Memory,}?;
    let case = Arc::new(case);
    let operation: Effect<(), RowError> = effect_scope! {storage:&scope_storage,execution:&scope_execution,
        body: move |scope| {
            let row = row.try_clone();
            let case = case.clone();
            effect_future! {
                exit_with_context;
                body: move |env, context| {
                    let row = row.as_ref().map_err(|error| *error).and_then(SharedFrameValue::try_clone);
                    let case = case.clone();
                    let scope = scope.try_clone();
                    async move {
                        let row = match row { Ok(row) => row, Err(error) => return Exit::Fail(RowError::Memory(error)) };
                        let scope = match scope { Ok(scope) => scope, Err(error) => return Exit::Fail(RowError::Memory(error)) };
                        case(&RowContext { row, env, context, scope: RowScope::Ordinary(scope) });
                        Exit::Success(())
                    }
                },
            }
        },
    };
    let operation = match instrumentation {
        Some(instrumentation) => {
            operation.with_poll_instrumentation(move |()| instrumentation.clone())
        }
        None => operation,
    };
    let outcome = operation.run_with_frames(Arc::new(()), scope_frames).await;
    if interrupted {
        assert!(
            matches!(outcome, Exit::Interrupted),
            "row fixture interrupted: {outcome:?}"
        );
    } else {
        assert!(
            matches!(outcome, Exit::Success(())),
            "row fixture completed: {outcome:?}"
        );
    }
    pool.close().await;
    drop(pool);
    Ok(())
}
async fn fixture_async<F, P>(case: F) -> Result<(), Box<dyn std::error::Error>>
where
    F: Fn(RowContext<()>) -> P + Send + Sync + 'static,
    P: Future<Output = ()> + Send + 'static,
{
    let pool = sqlx::TursoPoolOptions::new()
        .max_connections(1)
        .connect_with(sqlx::TursoConnectOptions::new())
        .await?;
    let memory = decoder_memory()?;
    let rows = memory.frames(RegionId(0), 1, Layout::new::<TursoRow>())?;
    let row = rows.reserve::<TursoRow>()?.initialize_shared(
        sqlx::query("SELECT 7 AS number, NULL AS absent")
            .fetch_one(&pool)
            .await?,
    );
    let (scope_execution, _, scope_frames) = decoder_execution_parts(&memory)?;
    let scope_recipes = memory.frames(
        RegionId(0),
        8,
        Layout::from_size_align(4096, std::mem::align_of::<usize>())
            .map_err(|_| MemoryError::InvalidLayout)?,
    )?;
    let scope_storage =
        effect::effect! {construction;pool:&scope_recipes,on_capacity:RowError::Memory,}?;
    let case = Arc::new(case);
    let operation: Effect<(), RowError> = effect_scope! {storage:&scope_storage,execution:&scope_execution,
        body: move |scope| {
            let row = row.try_clone();
            let case = case.clone();
            effect_future! { exit_with_context; body: move |env, context| {
                let row = row.as_ref().map_err(|error| *error).and_then(SharedFrameValue::try_clone);
                let case = case.clone();
                let scope = scope.try_clone();
                async move {
                    let row = match row { Ok(row) => row, Err(error) => return Exit::Fail(RowError::Memory(error)) };
                    let scope = match scope { Ok(scope) => scope, Err(error) => return Exit::Fail(RowError::Memory(error)) };
                    case(RowContext { row, env, context, scope: RowScope::Ordinary(scope) }).await;
                    Exit::Success(())
                }
            }, }
        },
    };
    assert!(matches!(
        operation.run_with_frames(Arc::new(()), scope_frames).await,
        Exit::Success(())
    ));
    pool.close().await;
    drop(pool);
    Ok(())
}

fn finish<S: RowStep<()>>(step: S, context: &RowContext<()>) -> Option<Exit<S::Output, RowError>> {
    let mut future = std::pin::pin!(step.evaluate(context));
    match future
        .as_mut()
        .poll(&mut Context::from_waker(Waker::noop()))
    {
        Poll::Ready(value) => Some(value),
        Poll::Pending => None,
    }
}

/// Drive an asynchronous row-carrier test on an explicit current-thread Tokio reactor.
fn run_async<T>(
    future: impl std::future::Future<Output = Result<T, Box<dyn std::error::Error>>>,
) -> Result<T, Box<dyn std::error::Error>> {
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()?;
    runtime.block_on(future)
}

#[test]
/// Verify that constructing native and validation steps allocates no execution carrier.
fn cold_native_read_and_inline_validation_allocate_no_carriers()
-> Result<(), Box<dyn std::error::Error>> {
    run_async(async {
        fixture(|context| {
            let (native, native_allocations) =
                counted(|| finish(crate::row! { step; native_column::<i64, ()>(0) }, context));
            assert!(matches!(native, Some(Exit::Success(7))));
            assert_eq!(native_allocations, 0);
            let (validated, validation_allocations) = counted(|| {
                finish(
                    crate::row! { step; validate::<_, _, ()>(7_i64, |value| Ok(value + 1)) },
                    context,
                )
            });
            assert!(matches!(validated, Some(Exit::Success(8))));
            assert_eq!(validation_allocations, 0);
        })
        .await
    })
}

#[test]
/// Verify that an inline read preserves the typed backing refusal without allocating a carrier.
fn inline_read_preserves_typed_real_storage_refusal_without_allocating()
-> Result<(), Box<dyn std::error::Error>> {
    run_async(async {
        use effect::memory::{Bytes, MemoryError, MemoryPlan, Partition, RegionId};
        let region = RegionId(0);
        let bytes = Bytes::new(8192);
        let memory = MemoryPlan::new(
            bytes,
            &[Partition {
                id: region,
                capacity: bytes,
            }],
        )?
        .metadata(region)?
        .prepare_in(
            PROCESS_ALLOCATOR
                .active_region_allocator()
                .ok_or(MemoryError::MissingRuntimeStorage)?,
        )?;
        let frames = memory.frames(region, 0, Layout::new::<u8>())?;
        fixture(move |context| {
            let frame_owner = frames.try_clone();
            assert!(frame_owner.is_ok());
            if let Ok(frames) = frame_owner {
                let (result, allocations) = counted(|| {
                    finish(
                        crate::row! { step; validate::<_, _, ()>(7_u8, move |value| {
                            let _reserved = frames.reserve::<u8>().map_err(RowError::Memory)?;
                            Ok(value)
                        }) },
                        context,
                    )
                });
                assert!(matches!(
                    result,
                    Some(Exit::Fail(RowError::Memory(MemoryError::NoSlot)))
                ));
                assert_eq!(allocations, 0);
            }
        })
        .await
    })
}

#[test]
/// Verify that abandonment before polling leaves refinement and validation callbacks untouched.
fn unpolled_refinement_and_validation_never_invoke_user_callbacks()
-> Result<(), Box<dyn std::error::Error>> {
    run_async(async {
        let calls = Arc::new(AtomicUsize::new(0));
        let observed = calls.clone();
        fixture(move |context| {
            let checked = calls.clone();
            let validated = calls.clone();
            let ((), allocations) = counted(|| {
                let read = crate::row! { step; refine::<_, ()>(7_u8, move |_| { checked.fetch_add(1, Ordering::Relaxed); Ok(()) }, "") };
                drop(read.evaluate(context));
                let read = crate::row! { step; validate::<_, _, ()>(7_u8, move |value| { validated.fetch_add(1, Ordering::Relaxed); Ok(value) }) };
                drop(read.evaluate(context));
            });
            assert_eq!(allocations, 0);
        }).await?;
        assert_eq!(observed.load(Ordering::Relaxed), 0);
        Ok(())
    })
}

#[test]
/// Verify that SQL `NULL` bypasses optional decoding and its future allocation.
fn optional_null_does_not_enter_the_codec_or_allocate_a_future()
-> Result<(), Box<dyn std::error::Error>> {
    run_async(async {
        let calls = Arc::new(AtomicUsize::new(0));
        let observed = calls.clone();
        let codec = CellCodec::new(codec! {
            decode: move |value: i64| {
                calls.fetch_add(1, Ordering::Relaxed);
                effect_sync! { once; body: move || value, }
            },
            encode: |value: i64| effect_sync! { once; body: move || value, },
        });
        fixture(move |context| {
            let (result, allocations) = counted(|| {
                finish(
                    crate::row! { step; optional_column(1, codec.clone()) },
                    context,
                )
            });
            assert!(matches!(result, Some(Exit::Success(None))));
            assert_eq!(allocations, 0);
        })
        .await?;
        assert_eq!(observed.load(Ordering::Relaxed), 0);
        Ok(())
    })
}

/// Future fixture that yields once before returning a value while counting polls.
struct SuspendOnce {
    /// Whether the fixture still owes its initial Pending poll.
    pending: bool,
    /// Fixture result returned after its controlled suspension.
    value: i64,
    /// Externally observable poll count for lazy execution assertions.
    polls: Arc<AtomicUsize>,
}
impl Future for SuspendOnce {
    type Output = i64;
    fn poll(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<i64> {
        let this = self.get_mut();
        this.polls.fetch_add(1, Ordering::Relaxed);
        if this.pending {
            Poll::Ready(this.value)
        } else {
            this.pending = true;
            cx.waker().wake_by_ref();
            Poll::Pending
        }
    }
}

#[test]
/// Verify that decoding begins only when polled and resumes the same pending codec future.
fn codec_read_remains_lazy_across_pending_and_resumption()
-> Result<(), Box<dyn std::error::Error>> {
    run_async(async {
        let polls = Arc::new(AtomicUsize::new(0));
        let observed = polls.clone();
        let codec = CellCodec::new(codec! {
            decode: move |value: i64| {
                let polls = polls.clone();
                effect_future! { once; body: move |_| SuspendOnce { pending: false, value, polls }, }
            },
            encode: |value: i64| effect_sync! { once; body: move || value, },
        });
        fixture_async(move |context| {
            let codec = codec.clone();
            let observed = observed.clone();
            async move {
                let read = crate::row! { step; column(0, codec) };
                let future = read.evaluate(&context);
                assert_eq!(observed.load(Ordering::Relaxed), 0);
                assert!(matches!(future.await, Exit::Success(7)));
                assert_eq!(observed.load(Ordering::Relaxed), 2);
            }
        })
        .await
    })
}

fn decoder_memory() -> Result<PreparedMemory<'static>, MemoryError> {
    use effect::memory::{Bytes, MemoryPlan, Partition};
    let bytes = Bytes::new(1024 * 1024);
    MemoryPlan::new(
        bytes,
        &[Partition {
            id: RegionId(0),
            capacity: bytes,
        }],
    )?
    .metadata(RegionId(0))?
    .prepare_in(
        PROCESS_ALLOCATOR
            .active_region_allocator()
            .ok_or(MemoryError::MissingRuntimeStorage)?,
    )
}
fn decoder_execution_parts(
    memory: &PreparedMemory<'static>,
) -> Result<
    (
        effect::PreparedScopedExecution<RowError>,
        effect::PreparedScopePool<RowError>,
        effect::memory::RunFrames,
    ),
    MemoryError,
> {
    use effect::{PreparedCleanupConfig, PreparedCleanupPool, PreparedScopeLimits};
    let region = RegionId(0);
    let cleanup = PreparedCleanupConfig::new(
        PreparedCleanupPool::prepare(memory, region, 8, 1)?,
        memory.frames(region, 16, PreparedCleanupPool::<RowError>::frame_layout())?,
    );
    let scopes = effect_scope! {
        prepare_pool; memory: memory, metadata: region, scopes: 1,
        limits: PreparedScopeLimits { finalizers: 0, segments: 0 },
        callbacks: memory.frames(region, 0, Layout::new::<()>())?, cleanup: cleanup,
    }?;
    let layout = Layout::from_size_align(5120, std::mem::align_of::<usize>())
        .map_err(|_| MemoryError::ArithmeticOverflow)?;
    let frames = effect::memory::RunFrames::new(
        memory.frames(region, 64, layout)?,
        memory.frames(region, 32, layout)?,
    )?
    .with_cancellation(memory, region, 4, 0)?;
    let execution = effect_scope! { prepare_execution; scopes: &scopes, frames: &frames, }?;
    Ok((execution, scopes, frames))
}
fn decoder_execution(
    memory: &PreparedMemory<'static>,
) -> Result<effect::PreparedScopedExecution<RowError>, MemoryError> {
    decoder_execution_parts(memory).map(|(execution, _, _)| execution)
}
fn duplicate(context: &RowContext<()>) -> Result<RowContext<()>, MemoryError> {
    Ok(RowContext {
        row: context.row.try_clone()?,
        env: context.env.clone(),
        context: context.context.clone(),
        scope: context.scope.try_clone()?,
    })
}
/// Future fixture observing cancellation only after its prepared invocation was admitted.
struct AdmittedRead {
    /// Externally observable cancellation request state.
    interrupted: Arc<AtomicUsize>,
    /// Externally observable poll count for lazy execution assertions.
    polls: Arc<AtomicUsize>,
}
impl Future for AdmittedRead {
    type Output = Result<u8, Exit<u8, RowError>>;
    fn poll(self: Pin<&mut Self>, _: &mut Context<'_>) -> Poll<Self::Output> {
        self.polls.fetch_add(1, Ordering::Relaxed);
        match self.interrupted.load(Ordering::Acquire) {
            0 => Poll::Pending,
            1 => Poll::Ready(Err(Exit::Interrupted)),
            _ => Poll::Ready(Ok(7)),
        }
    }
}

#[test]
/// Verify that admission precedes the factory and that execution returns the slot for reuse.
fn regional_program_admits_before_factory_and_reuses_pending_slot()
-> Result<(), Box<dyn std::error::Error>> {
    run_async(async {
        let memory = decoder_memory()?;
        let calls = Arc::new(AtomicUsize::new(0));
        let polls = Arc::new(AtomicUsize::new(0));
        let interrupted = Arc::new(AtomicUsize::new(0));
        let factories = calls.clone();
        let pending_polls = polls.clone();
        let cancel = interrupted.clone();
        let execution = decoder_execution(&memory)?;
        let (decoder, construction_allocations) = counted(|| {
            crate::row! {
                capacity(memory, RegionId(0), 1, execution);
                factory: move |_context| {
                    factories.fetch_add(1, Ordering::Relaxed);
                    AdmittedRead { interrupted: cancel.clone(), polls: pending_polls.clone() }
                },
            }
        });
        let decoder: RowDecoder<u8, ()> = decoder?;
        assert_eq!(construction_allocations, 0);
        let _sealed = memory.seal();
        assert_eq!(calls.load(Ordering::Relaxed), 0);
        fixture(move |context| {
            let (result, allocations) = counted(|| -> Result<(), RowError> {
                let mut first = decoder.start(duplicate(context).map_err(RowError::Memory)?)?;
                assert_eq!(calls.load(Ordering::Relaxed), 1);
                assert_eq!(polls.load(Ordering::Relaxed), 0);
                assert!(matches!(
                    decoder.start(duplicate(context).map_err(RowError::Memory)?),
                    Err(RowError::Memory(MemoryError::NoSlot))
                ));
                assert_eq!(calls.load(Ordering::Relaxed), 1);
                assert!(
                    Pin::new(&mut first)
                        .poll(&mut Context::from_waker(Waker::noop()))
                        .is_pending()
                );
                interrupted.store(1, Ordering::Release);
                assert!(matches!(
                    Pin::new(&mut first).poll(&mut Context::from_waker(Waker::noop())),
                    Poll::Ready(Exit::Interrupted)
                ));
                drop(first);
                let mut reused = decoder.start(duplicate(context).map_err(RowError::Memory)?)?;
                assert_eq!(calls.load(Ordering::Relaxed), 2);
                assert!(matches!(
                    Pin::new(&mut reused).poll(&mut Context::from_waker(Waker::noop())),
                    Poll::Ready(Exit::Interrupted)
                ));
                drop(reused);
                let previous_polls = polls.load(Ordering::Relaxed);
                drop(decoder.start(duplicate(context).map_err(RowError::Memory)?)?);
                assert_eq!(polls.load(Ordering::Relaxed), previous_polls);
                interrupted.store(2, Ordering::Release);
                let mut success = decoder.start(duplicate(context).map_err(RowError::Memory)?)?;
                assert!(matches!(
                    Pin::new(&mut success).poll(&mut Context::from_waker(Waker::noop())),
                    Poll::Ready(Exit::Success(7))
                ));
                drop(success);
                Ok(())
            });
            assert!(result.is_ok(), "regional program slot reuse: {result:?}");
            assert_eq!(allocations, 0);
        })
        .await
    })
}

#[test]
/// Verify that a captured projection uses its retained frame without allocating native execution carriers.
fn captured_projection_uses_one_checked_owner_and_no_native_carriers()
-> Result<(), Box<dyn std::error::Error>> {
    run_async(async {
        let memory = decoder_memory()?;
        let offset = 3_i64;
        let (decoder, construction_allocations) = counted(|| {
            crate::row! { project: move |row| native_column_ref::<i64>(row, "number").map(|value| value + offset), memory: memory, region: RegionId(0), }
        });
        let decoder: RowDecoder<i64, ()> = decoder?;
        assert_eq!(construction_allocations, 0);
        let alias = decoder.try_clone()?;
        drop(decoder);
        let _sealed = memory.seal();
        fixture(move |context| {
            let (result, allocations) = counted(|| alias.decode_ref(context.row.value()));
            assert_eq!(result.ok(), Some(10));
            assert_eq!(allocations, 0);
        })
        .await
    })
}

#[test]
/// Verify that validating an owned choice does not allocate a native set.
fn owned_choice_validation_does_not_build_a_native_set()
-> Result<(), Box<dyn std::error::Error>> {
    run_async(async {
        fixture(|context| {
            let choices = vec![(String::from("tea"), 7_u8), (String::from("coffee"), 8)];
            let column = String::from("drink");
            let value = String::from("tea");
            let (result, allocations) = counted(|| finish(crate::row! { step; choice_text::<u8, ()>(column, choices, value) }, context));
            assert!(matches!(result, Some(Exit::Success(7))));
            assert_eq!(allocations, 0);
            let duplicate = vec![(String::from("tea"), 7_u8), (String::from("tea"), 8)];
            let (result, allocations) = counted(|| finish(crate::row! { step; choice_text::<u8, ()>(String::new(), duplicate, String::new()) }, context));
            assert!(matches!(result, Some(Exit::Fail(RowError::InvalidDecoder))));
            assert_eq!(allocations, 0);
        }).await
    })
}

async fn native_rows<const N: usize>() -> Result<[TursoRow; N], Box<dyn std::error::Error>> {
    let before = PROCESS_ALLOCATOR.usage();
    let pool = sqlx::TursoPoolOptions::new()
        .max_connections(1)
        .connect_with(sqlx::TursoConnectOptions::new())
        .await?;
    let connected = PROCESS_ALLOCATOR.usage();
    assert!(PROCESS_ALLOCATOR.active_region_allocator().is_some());
    assert!(
        connected.allocation_calls > before.allocation_calls,
        "SQLx/Turso pool bypassed the process allocator"
    );
    let mut rows = Vec::with_capacity(N);
    let before_queries = PROCESS_ALLOCATOR.usage().allocation_calls;
    for _ in 0..N {
        rows.push(sqlx::query("SELECT 7 AS number").fetch_one(&pool).await?);
    }
    assert!(
        PROCESS_ALLOCATOR.usage().allocation_calls > before_queries,
        "SQLx/Turso execution bypassed the process allocator"
    );
    pool.close().await;
    drop(pool);
    rows.try_into()
        .map_err(|_| "native row fixture length mismatch".into())
}
fn poll_decode<A: Send + 'static>(
    decoder: &RowDecoder<A, ()>,
    row: TursoRow,
    context: &RowContext<()>,
) -> Option<Exit<A, RowError>> {
    let mut future =
        std::pin::pin!(decoder.decode(row, context.env.clone(), context.context.clone()));
    match future
        .as_mut()
        .poll(&mut Context::from_waker(Waker::noop()))
    {
        Poll::Ready(exit) => Some(exit),
        Poll::Pending => None,
    }
}

#[test]
/// Verify that both static and captured public projection paths decode without allocating.
fn public_projection_decode_keeps_static_and_captured_paths_allocation_free()
-> Result<(), Box<dyn std::error::Error>> {
    run_async(async {
        let fetched: [TursoRow; 2] = native_rows().await?;
        let rows = futures_util::lock::Mutex::new(Some(fetched));
        let memory = decoder_memory()?;
        let offset = 2_i64;
        let captured: RowDecoder<i64, ()> = crate::row! { project: move |row| native_column_ref::<i64>(row, "number").map(|value| value + offset), memory: memory, region: RegionId(0), }?;
        fixture(move |context| {
            let taken = rows.try_lock().and_then(|mut rows| rows.take());
            assert!(taken.is_some());
            if let Some([static_row, captured_row]) = taken {
                let plain: RowDecoder<i64, ()> =
                    crate::row! { project: |row| native_column_ref::<i64>(row, "number"), };
                let ((plain, captured), allocations) = counted(|| {
                    (
                        poll_decode(&plain, static_row, context),
                        poll_decode(&captured, captured_row, context),
                    )
                });
                assert!(matches!(plain, Some(Exit::Success(7))));
                assert!(matches!(captured, Some(Exit::Success(9))));
                assert_eq!(allocations, 0);
            }
        })
        .await
    })
}

#[test]
/// Verify that public decoding observes cancellation before invoking the projection.
fn public_projection_decode_checks_cancellation_before_callback()
-> Result<(), Box<dyn std::error::Error>> {
    run_async(async {
        let [row] = native_rows().await?;
        let row = futures_util::lock::Mutex::new(Some(row));
        let calls = Arc::new(AtomicUsize::new(0));
        let observed = calls.clone();
        let memory = decoder_memory()?;
        let decoder: RowDecoder<i64, ()> = crate::row! { project: move |row| { calls.fetch_add(1, Ordering::Relaxed); native_column_ref::<i64>(row, "number") }, memory: memory, region: RegionId(0), }?;
        fixture_outcome(
            move |context| {
                let taken = row.try_lock().and_then(|mut row| row.take());
                assert!(taken.is_some());
                if let Some(row) = taken {
                    let requested = context
                        .context
                        .cancellation()
                        .map(effect::Cancellation::request);
                    assert!(requested.is_ok(), "row cancellation capture: {requested:?}");
                    let (exit, allocations) = counted(|| poll_decode(&decoder, row, context));
                    assert!(matches!(exit, Some(Exit::Interrupted)));
                    assert_eq!(observed.load(Ordering::Relaxed), 0);
                    assert_eq!(allocations, 0);
                }
            },
            true,
        )
        .await
    })
}

#[test]
/// Verify that a retained row owner prevents reuse of the final slot until its alias retires.
fn regional_row_owner_refuses_while_an_alias_holds_the_last_slot()
-> Result<(), Box<dyn std::error::Error>> {
    run_async(async {
        let [first, blocked, replacement] = native_rows().await?;
        let memory = decoder_memory()?;
        let calls = Arc::new(AtomicUsize::new(0));
        let observed = calls.clone();
        let execution = decoder_execution(&memory)?;
        let decoder: RowDecoder<u8, ()> = crate::row! { capacity(memory, RegionId(0), 1, execution); factory: move |_context| { calls.fetch_add(1, Ordering::Relaxed); async { Ok(7) } }, }?;
        let program = decoder
            .program
            .as_ref()
            .ok_or("expected regional program")?;
        let (result, allocations) = counted(|| -> Result<(), RowError> {
            let first = program
                .own_row(first)
                .map_err(super::prepared::RowAdmissionError::into_row_error)?;
            let alias = first.try_clone().map_err(RowError::Memory)?;
            drop(first);
            assert!(matches!(
                program.own_row(blocked),
                Err(super::prepared::RowAdmissionError::Memory(
                    MemoryError::NoSlot
                ))
            ));
            assert_eq!(
                native_column_ref::<i64>(alias.value(), "number").ok(),
                Some(7)
            );
            drop(alias);
            drop(
                program
                    .own_row(replacement)
                    .map_err(super::prepared::RowAdmissionError::into_row_error)?,
            );
            Ok(())
        });
        result?;
        assert_eq!(allocations, 0);
        assert_eq!(observed.load(Ordering::Relaxed), 0);
        Ok(())
    })
}

thread_local! {
    static POLL_DEPTH: std::cell::Cell<usize> = const { std::cell::Cell::new(0) };
}
/// Instrumentation fixture marking the dynamic extent of row-future polls.
struct RowPollHook;
/// Scope guard decrementing row poll depth when instrumentation exits.
struct RowPollGuard;
impl effect::PollScope for RowPollGuard {}
impl Drop for RowPollGuard {
    fn drop(&mut self) {
        POLL_DEPTH.with(|depth| depth.set(depth.get() - 1));
    }
}
impl effect::PollInstrumentation for RowPollHook {
    fn with_scope(
        &self,
        _: &effect::TraceContext,
        poll: &mut dyn FnMut(),
    ) -> Result<(), effect::Defect> {
        POLL_DEPTH.with(|depth| depth.set(depth.get() + 1));
        let _guard = RowPollGuard;
        poll();
        Ok(())
    }
}

#[test]
/// Verify that projection decoding enters the selected instrumentation and restores the previous context.
fn public_projection_decode_enters_and_restores_selected_poll_instrumentation()
-> Result<(), Box<dyn std::error::Error>> {
    run_async(async {
        let [row] = native_rows().await?;
        let row = futures_util::lock::Mutex::new(Some(row));
        fixture_instrumented(
            move |context| {
                let taken = row.try_lock().and_then(|mut row| row.take());
                assert!(taken.is_some());
                if let Some(row) = taken {
                    let decoder: RowDecoder<usize, ()> =
                        crate::row! { project: |_| Ok(POLL_DEPTH.with(std::cell::Cell::get)), };
                    let before = POLL_DEPTH.with(std::cell::Cell::get);
                    assert!(before > 0);
                    let (result, allocations) = counted(|| poll_decode(&decoder, row, context));
                    assert!(matches!(result, Some(Exit::Success(depth)) if depth == before + 1));
                    assert_eq!(POLL_DEPTH.with(std::cell::Cell::get), before);
                    assert_eq!(allocations, 0);
                }
            },
            false,
            Some(Arc::new(RowPollHook)),
        )
        .await
    })
}

#[test]
/// Verify that a panicking projection becomes a defect and restores the prior instrumentation.
fn public_projection_panic_is_a_defect_and_restores_poll_instrumentation()
-> Result<(), Box<dyn std::error::Error>> {
    run_async(async {
        let [row] = native_rows().await?;
        let row = futures_util::lock::Mutex::new(Some(row));
        fixture_instrumented(
            move |context| {
                let taken = row.try_lock().and_then(|mut row| row.take());
                assert!(taken.is_some());
                if let Some(row) = taken {
                    let decoder: RowDecoder<u8, ()> = crate::row! {
                        project: |_| std::panic::resume_unwind(Box::new("projection defect fixture")),
                    };
                    let before = POLL_DEPTH.with(std::cell::Cell::get);
                    assert!(matches!(
                        poll_decode(&decoder, row, context),
                        Some(Exit::Die(_))
                    ));
                    assert_eq!(POLL_DEPTH.with(std::cell::Cell::get), before);
                }
            },
            false,
            Some(Arc::new(RowPollHook)),
        )
        .await
    })
}

async fn selected_context() -> Result<NativeContext, Box<dyn std::error::Error>> {
    let operation: Effect<NativeContext, RowError> = effect_future! {
        exit_with_context; body: |_, context| async move { Exit::Success(context) },
    };
    match operation.run(Arc::new(())).await {
        Exit::Success(context) => Ok(context),
        Exit::Fail(_) | Exit::Die(_) | Exit::Interrupted | Exit::FinalizationFailed(_) => {
            Err("native context fixture did not succeed".into())
        }
    }
}
fn drive_decode<A: Send + 'static, R: Send + Sync + 'static>(
    decoder: &RowDecoder<A, R>,
    row: TursoRow,
    env: Arc<R>,
    context: NativeContext,
) -> Option<Exit<A, RowError>> {
    let mut future = std::pin::pin!(decoder.decode(row, env, context));
    // These fixtures contain no external wait. Bound cooperative interpreter
    // resumption so a regression cannot hang the test process.
    for _ in 0..64 {
        if let Poll::Ready(exit) = future
            .as_mut()
            .poll(&mut Context::from_waker(Waker::noop()))
        {
            return Some(exit);
        }
    }
    None
}

#[test]
/// Verify that constructing public program decoding does not allocate before polling.
fn public_program_decode_is_cold_allocation_free() -> Result<(), Box<dyn std::error::Error>> {
    run_async(async {
        let [row] = native_rows().await?;
        let context = selected_context().await?;
        let env = Arc::new(());
        let memory = decoder_memory()?;
        let execution = decoder_execution(&memory)?;
        let decoder: RowDecoder<u8, ()> =
            crate::row! { capacity(memory, RegionId(0), 1, execution); 7_u8 }?;
        let _sealed = memory.seal();
        let (result, allocations) = counted(|| drive_decode(&decoder, row, env, context));
        assert!(matches!(result, Some(Exit::Success(7))));
        assert_eq!(allocations, 0);
        Ok(())
    })
}

#[test]
/// Verify that rejecting scope admission retires the row, leaves the factory unused and permits reuse.
fn public_program_scope_refusal_releases_row_before_factory_and_then_reuses()
-> Result<(), Box<dyn std::error::Error>> {
    run_async(async {
        let [refused_row, probe_row, success_row] = native_rows().await?;
        let context = selected_context().await?;
        let next_context = context.clone();
        let env = Arc::new(());
        let next_env = env.clone();
        let memory = decoder_memory()?;
        let (execution, scopes, _) = decoder_execution_parts(&memory)?;
        let calls = Arc::new(AtomicUsize::new(0));
        let observed = calls.clone();
        let decoder: RowDecoder<u8, ()> = crate::row! { capacity(memory, RegionId(0), 1, execution); factory: move |_context| { calls.fetch_add(1, Ordering::Relaxed); async { Ok(7) } }, }?;
        let _sealed = memory.seal();
        let held = scopes.checkout()?;
        let (refused, refusal_allocations) =
            counted(|| drive_decode(&decoder, refused_row, env, context));
        assert!(matches!(
            refused,
            Some(Exit::Fail(RowError::Memory(MemoryError::NoSlot)))
        ));
        assert_eq!(observed.load(Ordering::Relaxed), 0);
        assert_eq!(refusal_allocations, 0);
        let program = decoder
            .program
            .as_ref()
            .ok_or("expected regional program")?;
        let (probe, owner_allocations) = counted(|| program.own_row(probe_row));
        drop(probe.map_err(super::prepared::RowAdmissionError::into_row_error)?);
        assert_eq!(owner_allocations, 0);
        drop(held);
        let (success, success_allocations) =
            counted(|| drive_decode(&decoder, success_row, next_env, next_context));
        assert!(matches!(success, Some(Exit::Success(7))));
        assert_eq!(observed.load(Ordering::Relaxed), 1);
        assert_eq!(success_allocations, 0);
        assert_eq!(scopes.active(), 0);
        Ok(())
    })
}

/// Prepared resource recipes and counters used to verify row-scope cleanup and escaped resources.
struct ResourceRowEnvironment {
    /// Prepared resource recipe frames used inside scoped row decoding.
    recipes: effect::memory::FramePool<'static>,
    /// Test-selected resource acquisition and cleanup scenario.
    mode: AtomicUsize,
    /// Measured global allocation count recorded during the request path.
    request_allocations: AtomicUsize,
    // This synchronous handoff uses the same allocation-free try_lock path as
    // the regional decoder's output slot. A cold platform std Mutex can allocate
    // its native control state on first lock during measured abandonment.
    /// Allocation-free handoff retaining resources that escape the row scope.
    escaped: futures_util::lock::Mutex<Option<effect::ResourceValue<u8>>>,
}
/// Exercise the ordinary `ResourceBinding` `RowStep` and public decode boundary;
/// cleanup futures and retained `ResourceValue` aliases use the caller's regions.
#[test]
fn ordinary_resource_public_decode_refuses_before_acquire_retries_and_finalizes_once()
-> Result<(), Box<dyn std::error::Error>> {
    run_async(async {
        assert_eq!(resource_public_decode_fixture(true).await?, 0);
        Ok(())
    })
}
#[test]
/// Verify that public decoding preserves resource cleanup when ordinary cancellation is inherited.
fn inherited_ordinary_cancellation_resource_public_decode_preserves_cleanup()
-> Result<(), Box<dyn std::error::Error>> {
    run_async(async {
        let _ordinary_source_allocations = resource_public_decode_fixture(false).await?;
        Ok(())
    })
}
/// Handles returned by the resource-row public decode fixture.
type ResourceDecodeHandles = (effect::ResourceValue<u8>, effect::ResourceValue<u8>);

fn build_resource_binding(
    storage: &effect::EffectConstruction<ResourceRowEnvironment, RowError>,
    acquired: &Arc<AtomicUsize>,
    released: &Arc<AtomicUsize>,
) -> effect::ResourceBinding<u8, RowError, ResourceRowEnvironment> {
    let acquire_count = acquired.clone();
    let release_count = released.clone();
    let acquire = effect::effect_sync! {
        storage: storage,
        body: move || {
            acquire_count.fetch_add(1, Ordering::Relaxed);
            7_u8
        }
    };
    effect::effect_resource! {
        binding_future;
        storage: storage,
        acquire: acquire,
        release: move |_, primary, _env, native| {
            assert!(matches!(primary, effect::PrimaryOutcomeRef::Succeeded));
            assert!(native.cancellation().is_ok_and(|c| !c.is_requested()));
            let release_count = release_count.clone();
            let mut suspended = false;
            std::future::poll_fn(move |context| {
                assert!(native.cancellation().is_ok_and(|c| !c.is_requested()));
                if suspended {
                    release_count.fetch_add(1, Ordering::Relaxed);
                    Poll::Ready(Exit::Success(()))
                } else {
                    suspended = true;
                    context.waker().wake_by_ref();
                    Poll::Pending
                }
            })
        },
    }
}

async fn choose_resource_native_context(
    prepared_cancellation: bool,
    context_run: &Effect<NativeContext, RowError, ResourceRowEnvironment>,
    env: &Arc<ResourceRowEnvironment>,
    frames: &effect::memory::RunFrames,
    label: &'static str,
) -> Result<NativeContext, Box<dyn std::error::Error>> {
    if prepared_cancellation {
        match context_run
            .run_with_frames(env.clone(), frames.try_clone()?)
            .await
        {
            Exit::Success(native) => Ok(native),
            Exit::Fail(_) | Exit::Die(_) | Exit::Interrupted | Exit::FinalizationFailed(_) => {
                Err(label.into())
            }
        }
    } else {
        selected_context().await
    }
}

fn verify_resource_refusal_and_success(
    decoder: &RowDecoder<ResourceDecodeHandles, ResourceRowEnvironment>,
    callbacks: &effect::memory::FramePool<'static>,
    (refused_row, success_row): (TursoRow, TursoRow),
    env: &Arc<ResourceRowEnvironment>,
    native: &NativeContext,
    (acquired, released): (&AtomicUsize, &AtomicUsize),
) -> Result<(), Box<dyn std::error::Error>> {
    let held = callbacks.reserve::<usize>()?;
    let (refused, allocations) =
        counted(|| drive_decode(decoder, refused_row, env.clone(), native.clone()));
    assert!(matches!(
        refused,
        Some(Exit::Fail(RowError::Memory(MemoryError::NoSlot)))
    ));
    assert_eq!(allocations, 0);
    assert_eq!(acquired.load(Ordering::Relaxed), 0);
    assert_eq!(released.load(Ordering::Relaxed), 0);
    drop(held);
    let (success, allocations) =
        counted(|| drive_decode(decoder, success_row, env.clone(), native.clone()));
    assert_eq!(allocations, 0);
    let Some(Exit::Success((value, alias))) = success else {
        return Err("ordinary resource row did not succeed".into());
    };
    let ((first, second), alias_allocations) = counted(|| {
        let first = value.with(|value| *value);
        let second = alias.with(|value| *value);
        drop((value, alias));
        (first, second)
    });
    assert_eq!(first, Err(effect::LibraryDefect::ResourceScopeEnded.into()));
    assert_eq!(second, Err(effect::LibraryDefect::ResourceScopeEnded.into()));
    assert_eq!(alias_allocations, 0);
    assert_eq!(acquired.load(Ordering::Relaxed), 1);
    assert_eq!(released.load(Ordering::Relaxed), 1);
    Ok(())
}

fn verify_resource_abandonment(
    decoder: &RowDecoder<ResourceDecodeHandles, ResourceRowEnvironment>,
    abandoned_row: TursoRow,
    env: &Arc<ResourceRowEnvironment>,
    fresh_native: NativeContext,
    acquired: &AtomicUsize,
    released: &AtomicUsize,
) -> Result<effect::ResourceValue<u8>, Box<dyn std::error::Error>> {
    env.mode.store(3, Ordering::Relaxed);
    let (pending, allocations) = counted(|| {
        let mut pending = std::pin::pin!(decoder.decode(abandoned_row, env.clone(), fresh_native));
        let mut observed = false;
        for _ in 0..64 {
            assert!(
                pending
                    .as_mut()
                    .poll(&mut Context::from_waker(Waker::noop()))
                    .is_pending()
            );
            if env.escaped.try_lock().is_some_and(|guard| guard.is_some()) {
                observed = true;
                break;
            }
        }
        observed
    });
    assert!(pending);
    assert_eq!(allocations, 0);
    let escaped = env
        .escaped
        .try_lock()
        .ok_or("exclusive abandonment transfer")?
        .take()
        .ok_or("abandonment observer not published")?;
    assert_eq!(
        escaped.with(|value| *value),
        Err(effect::LibraryDefect::ResourceScopeEnded.into())
    );
    assert_eq!(acquired.load(Ordering::Relaxed), 4);
    assert_eq!(released.load(Ordering::Relaxed), 3);
    Ok(escaped)
}

fn build_resource_row_decoder(
    memory: &effect::memory::PreparedMemory<'static>,
    region: RegionId,
    execution: &effect::PreparedScopedExecution<RowError>,
    binding: effect::ResourceBinding<u8, RowError, ResourceRowEnvironment>,
) -> Result<RowDecoder<ResourceDecodeHandles, ResourceRowEnvironment>, effect::memory::MemoryError> {
    crate::row! {capacity(memory,region,1,execution);factory:move |context:RowContext<ResourceRowEnvironment>| {
        let binding=binding.clone();
        async move {
            let value=match context.bind(binding).await {
                std::ops::ControlFlow::Continue(value)=>value,
                std::ops::ControlFlow::Break(failure)=>return Err(failure),
            };
            let alias=value.try_clone().map_err(|error|Exit::Fail(RowError::Memory(error)))?;
            match context.env.mode.load(Ordering::Relaxed) {
                1=>Err(Exit::Fail(RowError::InvalidDecoder)),
                2=> {
                    let before=ALLOCATIONS.with(std::cell::Cell::get).unwrap_or(0);
                    let cancellation=context.context.cancellation().map_err(|error|Exit::Fail(RowError::Memory(error)))?;
                    let _requested=cancellation.request();
                    let after=ALLOCATIONS.with(std::cell::Cell::get).unwrap_or(0);
                    context.env.request_allocations.store(after.saturating_sub(before),Ordering::Relaxed);
                    Err(Exit::Interrupted)
                },
                3=> {
                    let Some(mut guard) = context.env.escaped.try_lock() else {
                        return Err(Exit::Fail(RowError::Memory(MemoryError::Busy)));
                    };
                    *guard=Some(alias);
                    drop(guard);
                    std::future::pending::<Result<ResourceDecodeHandles,Exit<ResourceDecodeHandles,RowError>>>().await
                },
                _=>Ok((value,alias)),
            }
        }
    },}
}

async fn resource_public_decode_fixture(
    prepared_cancellation: bool,
) -> Result<usize, Box<dyn std::error::Error>> {
    use effect::{PreparedCleanupConfig, PreparedCleanupPool, PreparedScopeLimits};
    let [refused_row, success_row, failure_row, cancelled_row, abandoned_row] =
        native_rows().await?;
    let memory = decoder_memory()?;
    let region = RegionId(0);
    let layout = Layout::from_size_align(4096, 8)?;
    let env = Arc::new(ResourceRowEnvironment {
        recipes: memory.frames(region, 8, layout)?,
        mode: AtomicUsize::new(0),
        request_allocations: AtomicUsize::new(0),
        escaped: futures_util::lock::Mutex::new(None),
    });
    let storage: effect::EffectConstruction<ResourceRowEnvironment, RowError> = effect::effect! {construction;environment: &*env,select: |env|&env.recipes,on_capacity: RowError::Memory,}?;
    let acquired = Arc::new(AtomicUsize::new(0));
    let released = Arc::new(AtomicUsize::new(0));
    let (binding, construction_allocations) =
        counted(|| build_resource_binding(&storage, &acquired, &released));
    assert_eq!(construction_allocations, 0);
    let callbacks = memory.frames(region, 2, layout)?;
    let cleanup = PreparedCleanupConfig::new(
        PreparedCleanupPool::prepare(&memory, region, 12, 1)?,
        memory.frames(region, 16, PreparedCleanupPool::<RowError>::frame_layout())?,
    );
    let scopes = effect::effect_scope! {prepare_pool;memory: memory,metadata: region,scopes: 1,
        limits: PreparedScopeLimits {finalizers: 1,segments: 0},callbacks: callbacks.try_clone()?,cleanup: cleanup,
    }?;
    let frames = effect::memory::RunFrames::new(
        memory.frames(region, 64, layout)?,
        memory.frames(region, 32, layout)?,
    )?
    .with_cancellation(&memory, region, 4, 1)?;
    let execution = effect::effect_scope! {prepare_execution;scopes: &scopes,frames: &frames,}?;
    let context_run: Effect<NativeContext, RowError, ResourceRowEnvironment> = effect::effect_future! {
        exit_with_context; storage: &storage,
        body: |_,native| async move {Exit::Success(native)},
    };
    let native = choose_resource_native_context(
        prepared_cancellation,
        &context_run,
        &env,
        &frames,
        "regional native context did not start",
    )
    .await?;
    if prepared_cancellation {
        drop(native.cancellation()?.reserve_prepared_wait_owned()?);
    } else {
        assert!(matches!(
            native.cancellation()?.reserve_prepared_wait_owned(),
            Err(MemoryError::MissingRuntimeStorage)
        ));
    }
    let decoder = build_resource_row_decoder(&memory, region, &execution, binding)?;
    let sealed = memory.seal();
    verify_resource_refusal_and_success(
        &decoder, &callbacks, (refused_row, success_row), &env, &native, (&acquired, &released),
    )?;
    env.mode.store(1, Ordering::Relaxed);
    let (failure, allocations) =
        counted(|| drive_decode(&decoder, failure_row, env.clone(), native.clone()));
    assert!(matches!(failure, Some(Exit::Fail(RowError::InvalidDecoder))));
    assert_eq!(allocations, 0);
    assert_eq!(released.load(Ordering::Relaxed), 2);
    env.mode.store(2, Ordering::Relaxed);
    let (cancelled, cancellation_allocations) =
        counted(|| drive_decode(&decoder, cancelled_row, env.clone(), native));
    assert!(matches!(cancelled, Some(Exit::Interrupted)));
    let request_allocations = env.request_allocations.load(Ordering::Relaxed);
    if prepared_cancellation {
        assert_eq!(cancellation_allocations, 0, "explicit cancellation request allocated {request_allocations} times");
    }
    assert_eq!(cancellation_allocations, request_allocations);
    assert_eq!(acquired.load(Ordering::Relaxed), 3);
    assert_eq!(released.load(Ordering::Relaxed), 3);
    let fresh_native = choose_resource_native_context(
        prepared_cancellation,
        &context_run,
        &env,
        &frames,
        "regional abandonment context did not start",
    )
    .await?;
    let escaped = verify_resource_abandonment(
        &decoder, abandoned_row, &env, fresh_native, &acquired, &released,
    )?;
    assert_eq!(scopes.active(), 0);
    let ((), final_drop_allocations) = counted(|| {
        drop((decoder, context_run, storage, scopes, frames, callbacks, env, escaped, sealed));
    });
    assert_eq!(final_drop_allocations, 0);
    Ok(cancellation_allocations)
}
