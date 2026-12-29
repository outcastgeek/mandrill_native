//! Recipe allocation provenance and callback retention across environments.
use effect::memory::{
    Bytes, FramePool, MemoryError, MemoryPlan, Partition, PreparedMemory, RegionId, RunFrames,
};
use effect::{
    DynamicRunContract, Effect, Exit, effect, effect_future, effect_prepare, effect_sync,
    effect_try_future,
};
use futures_executor::block_on;
use std::alloc::{GlobalAlloc, Layout};
use std::cell::Cell;
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};

const REGION: RegionId = RegionId::named("reserved-region-audit");
const PROCESS_BYTES: Bytes = Bytes::new(64 * 1024 * 1024);
thread_local! {
    static ALLOCATIONS: Cell<Option<usize>> = const { Cell::new(None) };
}

struct LocalCounter;

static PROCESS_ALLOCATOR: effect::memory::ProgramAllocator =
    effect::memory::ProgramAllocator::with_process_root(PROCESS_BYTES);

// SAFETY: exact allocation requests and pointers are forwarded to the process allocator.
// The const-initialized thread-local counter does not itself allocate.
unsafe impl GlobalAlloc for LocalCounter {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        count();
        // SAFETY: GlobalAlloc supplies a valid layout, forwarded unchanged.
        unsafe { PROCESS_ALLOCATOR.alloc(layout) }
    }
    unsafe fn alloc_zeroed(&self, layout: Layout) -> *mut u8 {
        count();
        // SAFETY: GlobalAlloc supplies a valid layout, forwarded unchanged.
        unsafe { PROCESS_ALLOCATOR.alloc_zeroed(layout) }
    }
    unsafe fn dealloc(&self, pointer: *mut u8, layout: Layout) {
        // SAFETY: this pointer/layout pair came from the same process allocator.
        unsafe { PROCESS_ALLOCATOR.dealloc(pointer, layout) }
    }
    unsafe fn realloc(&self, pointer: *mut u8, layout: Layout, size: usize) -> *mut u8 {
        count();
        // SAFETY: the live pointer, prior layout and new size are unchanged.
        unsafe { PROCESS_ALLOCATOR.realloc(pointer, layout, size) }
    }
}

#[global_allocator]
static ALLOCATOR: LocalCounter = LocalCounter;

/// Records an allocation event only while the current fixture is counting.
fn count() {
    let _ = ALLOCATIONS.try_with(|counter| {
        if let Some(value) = counter.get() {
            counter.set(Some(value + 1));
        }
    });
}

/// Runs the supplied action and returns its result with the observed allocation count.
fn counted<T>(action: impl FnOnce() -> T) -> (T, usize) {
    ALLOCATIONS.with(|counter| counter.set(Some(0)));
    let output = action();
    let allocations = ALLOCATIONS
        .with(|counter| counter.replace(None))
        .unwrap_or(0);
    (output, allocations)
}
struct Env {
    recipes: FramePool<'static>,
    composites: FramePool<'static>,
    callbacks: FramePool<'static>,
    value: usize,
    calls: AtomicUsize,
}

/// Prepares the default backing arena used by recipe allocation tests.
fn arena() -> Result<PreparedMemory<'static>, MemoryError> {
    arena_bytes(2 * 1024 * 1024)
}
/// Prepares a fixture arena with an explicit byte budget.
fn arena_bytes(bytes: usize) -> Result<PreparedMemory<'static>, MemoryError> {
    let bytes = Bytes::new(bytes);
    let backing = PROCESS_ALLOCATOR
        .active_region_allocator()
        .ok_or(MemoryError::MissingRuntimeStorage)?;
    MemoryPlan::new(
        bytes,
        &[Partition {
            id: REGION,
            capacity: bytes,
        }],
    )?
    .metadata(REGION)?
    .alignment(64)?
    .prepare_in(backing)
}

#[test]
/// Verify recipe arena preparation refuses backing exceeding the process budget.
fn recipe_arena_refuses_backing_larger_than_the_process_budget() {
    assert!(matches!(
        arena_bytes(PROCESS_BYTES.get()),
        Err(MemoryError::BackingAllocationFailed)
    ));
}

/// Constructs the recipe fixture's environment and its distinct work pools.
fn env(memory: &PreparedMemory<'static>, value: usize) -> Result<Env, MemoryError> {
    let layout = Layout::from_size_align(4096, 64).map_err(|_| MemoryError::InvalidLayout)?;
    Ok(Env {
        recipes: memory.frames(REGION, 1, layout)?,
        composites: memory.frames(REGION, 1, layout)?,
        callbacks: memory.frames(REGION, 1, layout)?,
        value,
        calls: AtomicUsize::new(0),
    })
}

/// Reads the fixture's value through the stored callback interface.
fn read_value(env: &Env) -> Result<usize, MemoryError> {
    env.calls.fetch_add(1, Ordering::SeqCst);
    if env.value == usize::MAX {
        return Err(MemoryError::Closed);
    }
    Ok(env.value)
}
/// Borrows the environment's recipe construction pool.
const fn recipe_pool(env: &Env) -> &FramePool<'static> {
    &env.recipes
}
/// Borrows the environment's composite recipe pool.
const fn composite_pool(env: &Env) -> &FramePool<'static> {
    &env.composites
}
/// Borrows the environment's callback capture pool.
const fn callback_pool(env: &Env) -> &FramePool<'static> {
    &env.callbacks
}
/// Passes the capacity error through unchanged to the fixture's error channel.
const fn capacity(error: MemoryError) -> MemoryError {
    error
}

#[test]
/// Verify stored cache recipe admission allocates no new storage and refunds refused reservations.
fn stored_cache_recipes_admit_without_allocating_and_refund_on_refusal() -> Result<(), MemoryError>
{
    use effect::{
        CacheAdmission, CacheCapacity, CacheConfig, CacheOptions, CacheTtl, Defect, HasClock,
        HasTaskSpawner, LibraryDefect, ScheduledTask, SharedValue, TaskSpawner, TestClock, cache,
        effect_scope,
    };

    struct CacheEnv(TestClock);
    type Storage = effect::EffectConstruction<CacheEnv, SharedValue<MemoryError>>;
    impl HasClock for CacheEnv {
        type Clock = TestClock;
        fn clock(&self) -> &TestClock {
            &self.0
        }
    }
    impl HasTaskSpawner for CacheEnv {
        type Tasks = Self;
        fn task_spawner(&self) -> &Self {
            self
        }
    }
    impl TaskSpawner for CacheEnv {
        fn spawn(&self, _: ScheduledTask) -> Result<(), Defect> {
            Err(LibraryDefect::ProviderClosed.into())
        }
    }

    let memory = arena()?;
    let layout = Layout::from_size_align(4096, 64).map_err(|_| MemoryError::InvalidLayout)?;
    let scope_recipes = memory.frames(REGION, 4, layout)?;
    let cache_recipes = memory.frames(REGION, 2, layout)?;
    let refused_recipes = memory.frames(REGION, 1, layout)?;
    let on_capacity = SharedValue::new;
    let scope_storage: Storage =
        effect! { construction; pool: &scope_recipes, on_capacity: on_capacity, }?;
    let cache_storage: Storage =
        effect! { construction; pool: &cache_recipes, on_capacity: on_capacity, }?;
    let refused_storage: Storage =
        effect! { construction; pool: &refused_recipes, on_capacity: on_capacity, }?;
    let work = memory.frames(REGION, 48, layout)?;
    let frames = RunFrames::new(work.try_clone()?, memory.frames(REGION, 12, layout)?)?;
    let cleanup = effect::PreparedCleanupConfig::new(
        effect::PreparedCleanupPool::prepare(&memory, REGION, 12, 1)?,
        memory.frames(
            REGION,
            12,
            effect::PreparedCleanupPool::<SharedValue<MemoryError>>::frame_layout(),
        )?,
    );
    let scopes = effect_scope! { prepare_pool; memory: &memory, metadata: REGION, scopes: 1,
    limits: effect::PreparedScopeLimits { finalizers: 0, segments: 0 },
    callbacks: work.try_clone()?, cleanup: cleanup, }?;
    let _sealed = memory.seal();
    let config = CacheConfig {
        equal: Arc::new(|left: &usize, right: &usize| left == right),
        ttl: None,
        capacity: CacheCapacity::NoRetention,
        cache_failure: Arc::new(|_| false),
    };
    let options = CacheOptions {
        ttl: CacheTtl::Fixed(None),
        admission: CacheAdmission::Unbounded,
    };
    let scope_owner = scopes.checkout()?;
    let scope =
        effect_scope! { from_prepared; scope: scope_owner.handle()?, storage: &scope_storage, }?;
    let load = |_: &usize| effect_sync! { body: || 5usize, };
    let cloned_scope = scope.try_clone()?;
    let (prepared, allocations) = counted(|| {
        cache! { storage: &cache_storage,
        scope: cloned_scope, config: config.clone(), options: options.clone(), load: load, }
    });
    assert_eq!(allocations, 0);
    assert_eq!(cache_recipes.active(), 2);
    drop(prepared);
    assert_eq!(cache_recipes.active(), 0);

    let (refused, allocations) = counted(|| {
        cache! { storage: &refused_storage,
        scope: scope, config: config, options: options, load: load, }
    });
    assert_eq!(allocations, 0);
    assert_eq!(refused_recipes.active(), 0);
    let outcome =
        block_on(refused.run_with_frames(Arc::new(CacheEnv(TestClock::default())), frames));
    let Exit::Fail(error) = outcome else {
        return Err(MemoryError::UnsupportedRunContract);
    };
    assert_eq!(error.with(|error| *error), Ok(MemoryError::NoSlot));
    assert_eq!(work.active(), 0);
    Ok(())
}

#[test]
/// Verify stored retry and repeat refuse before invoking attempts and reuse execution frames.
fn stored_retry_and_repeat_refuse_before_attempt_and_reuse_run_frames() -> Result<(), MemoryError> {
    use effect::{
        HasClock, Schedule, TestClock, effect_repeat, effect_retry, effect_try_sync, schedule,
    };
    use std::time::Duration;

    struct ClockEnv(TestClock);
    impl HasClock for ClockEnv {
        type Clock = TestClock;
        fn clock(&self) -> &TestClock {
            &self.0
        }
    }

    let memory = arena()?;
    let layout = Layout::from_size_align(4096, 64).map_err(|_| MemoryError::InvalidLayout)?;
    let recipes = memory.frames(REGION, 12, layout)?;
    let storage = effect! { construction; pool: &recipes, on_capacity: capacity, }?;
    let work = memory.frames(REGION, 24, layout)?;
    let run = RunFrames::new(work.try_clone()?, memory.frames(REGION, 4, layout)?)?
        .with_cancellation(&memory, REGION, 4, 4)?;
    let refused_run = RunFrames::new(
        memory.frames(REGION, 0, layout)?,
        memory.frames(REGION, 0, layout)?,
    )?;
    let _memory = memory.seal();
    let environment = Arc::new(ClockEnv(TestClock::default()));
    let calls = Arc::new(AtomicUsize::new(0));
    let attempts = Arc::clone(&calls);
    let attempt = effect_try_sync! {
        storage: &storage,
        body: move || {
            let previous = attempts.fetch_add(1, Ordering::SeqCst);
            if previous == 0 { Err(MemoryError::Closed) } else { Ok(previous) }
        },
    };
    let ordinary_retry = effect_retry! {
        program: attempt.clone(), schedule: schedule! { retries; count: 1, delay: Duration::ZERO, },
    };
    let ordinary = effect_repeat! {
        program: ordinary_retry, schedule: schedule! { retries; count: 1, delay: Duration::ZERO, },
    };
    let ((retry, repeat), construction_allocations) = counted(|| {
        let retry_schedule: Schedule<MemoryError, ()> = schedule! {
            storage: &storage, state: false,
            step: |continued, _, _, _| Ok(((), (!*continued).then_some((Duration::ZERO, true)))),
        };
        let repeat_schedule: Schedule<usize, ()> = schedule! {
            storage: &storage, state: false,
            step: |continued, _, _, _| Ok(((), (!*continued).then_some((Duration::ZERO, true)))),
        };
        let retry =
            effect_retry! { storage: &storage, program: attempt, schedule: retry_schedule, };
        let repeat = effect_repeat! { storage: &storage, program: retry.clone(), schedule: repeat_schedule, };
        (retry, repeat)
    });
    assert_eq!(construction_allocations, 0);
    let refused = block_on(retry.run_with_frames(Arc::clone(&environment), refused_run));
    assert!(matches!(refused, Exit::Fail(MemoryError::NoSlot)));
    assert_eq!(calls.load(Ordering::SeqCst), 0);

    let stored_frames = run.try_clone()?;
    let (outcome, execution_allocations) =
        counted(|| block_on(repeat.run_with_frames(Arc::clone(&environment), stored_frames)));
    assert!(
        matches!(outcome, Exit::Success(2)),
        "unexpected exit: {outcome:?}"
    );
    assert_eq!(execution_allocations, 0);
    assert_eq!(calls.load(Ordering::SeqCst), 3);
    assert_eq!(work.active(), 0);
    calls.store(0, Ordering::SeqCst);
    let (ordinary_exit, ordinary_allocations) =
        counted(|| block_on(ordinary.run_with_frames(environment, run)));
    assert!(
        matches!(ordinary_exit, Exit::Success(2)),
        "unexpected ordinary exit: {ordinary_exit:?}"
    );
    assert_eq!(calls.load(Ordering::SeqCst), 3);
    assert!(
        execution_allocations < ordinary_allocations,
        "stored={execution_allocations}, ordinary={ordinary_allocations}"
    );
    drop(ordinary);
    drop(retry);
    drop(repeat);
    assert_eq!(recipes.active(), 0);
    Ok(())
}

#[test]
/// Verify stored schedule refusal of initial or next state does not retry the transition.
fn stored_schedule_refuses_initial_and_next_state_without_retrying() -> Result<(), MemoryError> {
    use effect::{HasClock, Schedule, TestClock, effect_retry, effect_try_sync, schedule};
    use std::time::Duration;

    struct ClockEnv(TestClock);
    impl HasClock for ClockEnv {
        type Clock = TestClock;
        fn clock(&self) -> &TestClock {
            &self.0
        }
    }

    let memory = arena()?;
    let layout = Layout::from_size_align(4096, 64).map_err(|_| MemoryError::InvalidLayout)?;
    let recipes = memory.frames(REGION, 8, layout)?;
    let policies = memory.frames(REGION, 2, layout)?;
    let storage = effect! { construction; pool: &recipes, on_capacity: capacity, }?;
    let policy_storage: effect::EffectConstruction<ClockEnv, MemoryError> = effect! {
        construction; pool: &policies, on_capacity: capacity,
    }?;
    let frames = RunFrames::new(
        memory.frames(REGION, 20, layout)?,
        memory.frames(REGION, 4, layout)?,
    )?
    .with_cancellation(&memory, REGION, 2, 2)?;
    let _memory = memory.seal();
    let environment = Arc::new(ClockEnv(TestClock::default()));
    let calls = Arc::new(AtomicUsize::new(0));
    let attempts = calls.clone();
    let attempt: Effect<(), MemoryError, ClockEnv> = effect_try_sync! {
        storage: &storage,
        body: move || {
            attempts.fetch_add(1, Ordering::SeqCst);
            Err(MemoryError::Closed)
        },
    };
    let policy = || -> Schedule<MemoryError, ()> {
        schedule! {
            storage: &policy_storage, state: (),
            step: |(), _, _, _| Ok(((), Some((Duration::ZERO, ())))),
        }
    };

    let held = policies.reserve::<()>()?;
    let refused =
        effect_retry! { storage: &storage, program: attempt.clone(), schedule: policy(), };
    assert_eq!(policies.active(), 1);
    drop(held);
    let outcome = block_on(refused.run_with_frames(environment.clone(), frames.try_clone()?));
    assert!(matches!(outcome, Exit::Fail(MemoryError::NoSlot)));
    assert_eq!(calls.load(Ordering::SeqCst), 0);

    let full = effect_retry! { storage: &storage, program: attempt, schedule: policy(), };
    assert_eq!(policies.active(), 2);
    let outcome = block_on(full.run_with_frames(environment, frames));
    assert!(matches!(outcome, Exit::Fail(MemoryError::NoSlot)));
    assert_eq!(calls.load(Ordering::SeqCst), 1);
    drop(full);
    drop(refused);
    assert_eq!(policies.active(), 0);
    assert_eq!(recipes.active(), 0);
    Ok(())
}

fn assert_admitted_execution_refusal(
    construction: &Env,
    execution: &Arc<Env>,
    execution_memory: PreparedMemory<'static>,
    construction_memory: PreparedMemory<'static>,
    combined: Effect<usize, MemoryError, Env>,
) -> Result<(), MemoryError> {
    let make_description = move || match combined.clone().into_prepared_sync() {
        Ok(description) => description,
        Err((error, _)) => {
            std::panic::resume_unwind(Box::new(format!("unexpected lowering refusal: {error:?}")))
        }
    };
    let plan = effect_prepare! {
        graph;
        program: make_description(),
        contract: DynamicRunContract::GeneratedGraph { clock_ticks: 0, contexts: 8, listeners: 0, bridges: 0 },
    };
    let demand = plan.demand(1)?;
    let frames = execution_memory.frames(REGION, demand.frames_per_run, demand.frame_layout)?;
    let run = effect_prepare! {
        prepare; plan: plan, memory: execution_memory, region: REGION, capacity: 1, frames: frames,
    }?;
    let _construction_sealed = construction_memory.seal();
    let _execution_sealed = execution_memory.seal();
    let invocation = effect_prepare! { admit; run: &run, environment: Arc::clone(execution), }?;
    let output = block_on(invocation.run());
    assert!(output.with(|exit| matches!(exit, Exit::Success(58))).is_ok_and(|ok| ok));
    assert_eq!(execution.recipes.active(), 0);
    assert_eq!(execution.composites.active(), 0);
    assert_eq!(execution.callbacks.active(), 0);
    assert_eq!(construction.callbacks.active(), 0);
    assert_eq!(construction.calls.load(Ordering::SeqCst), 0);
    assert_eq!(execution.calls.load(Ordering::SeqCst), 2);
    drop(output);
    let blocked = execution.callbacks.reserve::<usize>()?;
    let invocation = effect_prepare! { admit; run: &run, environment: Arc::clone(execution), }?;
    let (output, allocations) = counted(|| block_on(invocation.run()));
    assert_eq!(allocations, 0, "admitted refusal must settle using reserved frames");
    assert!(output.with(|exit| matches!(exit, Exit::Fail(MemoryError::NoSlot))).is_ok_and(|ok| ok));
    assert_eq!(execution.calls.load(Ordering::SeqCst), 2, "refusal skips both callbacks");
    drop(output);
    drop(blocked);
    Ok(())
}

#[test]
/// Verify construction refusal is reported separately from execution in a distinct region.
fn construction_region_refusal_and_distinct_execution_region() -> Result<(), MemoryError> {
    let construction_memory = arena()?;
    let execution_memory = arena()?;
    let construction = env(&construction_memory, 11)?;
    let execution = Arc::new(env(&execution_memory, 29)?);
    let factories = AtomicUsize::new(0);
    let make_recipe = || {
        factories.fetch_add(1, Ordering::SeqCst);
        read_value as fn(&Env) -> Result<usize, MemoryError>
    };
    let (first, allocations) =
        counted(|| Effect::try_sync_in(&construction, recipe_pool, make_recipe, capacity));
    let first = first?;
    assert_eq!(allocations, 0);
    assert_eq!(factories.load(Ordering::SeqCst), 1);
    assert_eq!(construction.recipes.active(), 1);
    assert_eq!(execution.recipes.active(), 0);
    let (refused, allocations) = counted(|| {
        Effect::<usize, MemoryError, Env>::try_sync_in(
            &construction,
            recipe_pool,
            make_recipe,
            capacity,
        )
    });
    assert!(matches!(refused, Err(MemoryError::NoSlot)));
    assert_eq!(allocations, 0, "refusal must not fall back to the global allocator");
    assert_eq!(factories.load(Ordering::SeqCst), 1, "refusal must skip factory");
    let combined = match first.try_bind_reserved_sync_in(
        &construction,
        composite_pool,
        callback_pool,
        |first| {
            move |env: &Env| {
                assert_eq!(env.callbacks.active(), 1);
                env.calls.fetch_add(1, Ordering::SeqCst);
                Ok::<usize, MemoryError>(first + env.value)
            }
        },
        capacity,
        capacity,
    ) {
        Ok(effect) => effect,
        Err((error, _)) => return Err(error),
    };
    assert_eq!(construction.composites.active(), 1);
    assert_eq!(construction.callbacks.active(), 0);
    assert_eq!(execution.callbacks.active(), 0);
    assert_admitted_execution_refusal(
        &construction,
        &execution,
        execution_memory,
        construction_memory,
        combined,
    )
}

#[test]
/// Verify future callbacks share one control owner while remaining lazy until execution.
fn future_callbacks_share_one_control_without_eager_execution() -> Result<(), MemoryError> {
    let memory = arena()?;
    let layout = Layout::from_size_align(4096, 64).map_err(|_| MemoryError::InvalidLayout)?;
    let environment = Arc::new(env(&memory, 29)?);
    let storage = effect! { construction; environment: &*environment, select: |env| &env.recipes, on_capacity: |_| "capacity", }?;
    let calls = Arc::new(AtomicUsize::new(0));
    let mappings = Arc::new(AtomicUsize::new(0));
    let factory_calls = Arc::clone(&calls);
    let mapper_calls = Arc::clone(&mappings);
    let (effect, allocations) = counted(|| {
        let effect: Effect<usize, &'static str, Env> = effect_try_future! {
            with_env; storage: &storage,
            body: move |_, _| std::future::ready(if factory_calls.fetch_add(1, Ordering::SeqCst) == 0 { Ok(7) } else { Err(()) }),
            on_error: move |()| { mapper_calls.fetch_add(1, Ordering::SeqCst); "mapped" },
        };
        effect
    });
    assert_eq!(allocations, 0);
    assert_eq!(environment.recipes.active(), 1);
    assert_eq!(calls.load(Ordering::SeqCst), 0);
    let work = memory.frames(REGION, 9, layout)?;
    let frames = RunFrames::new(work.try_clone()?, memory.frames(REGION, 1, layout)?)?
        .with_cancellation(&memory, REGION, 1, 0)?;
    let _sealed = memory.seal();
    block_on(std::future::ready(()));
    let selected = frames.try_clone()?;
    let run_environment = Arc::clone(&environment);
    let (first, allocations) = counted(|| {
        let first = effect.run_with_frames(run_environment, selected);
        assert_eq!(
            calls.load(Ordering::SeqCst),
            0,
            "factory stays lazy until polling"
        );
        block_on(first)
    });
    assert!(matches!(first, Exit::Success(7)));
    assert_eq!(allocations, 0);
    let run_environment = Arc::clone(&environment);
    let (second, allocations) =
        counted(|| block_on(effect.run_with_frames(run_environment, frames)));
    assert!(matches!(second, Exit::Fail("mapped")));
    assert_eq!(allocations, 0);
    assert_eq!(calls.load(Ordering::SeqCst), 2);
    assert_eq!(mappings.load(Ordering::SeqCst), 1);
    assert_eq!(work.active(), 0);
    Ok(())
}

#[test]
/// Verify ordinary synchronous effects use supplied frames and preserve typed capacity refusal.
fn ordinary_sync_uses_supplied_execution_frames_and_typed_refusal() -> Result<(), MemoryError> {
    let memory = arena()?;
    let construction = env(&memory, 11)?;
    let execution = Arc::new(env(&memory, 29)?);
    let effect = Effect::<usize, MemoryError, Env>::try_sync_in(
        &construction,
        recipe_pool,
        || read_value as fn(&Env) -> Result<usize, MemoryError>,
        capacity,
    )?;
    let layout = Effect::<usize, MemoryError, Env>::sync_execution_layout()?;
    // The root owns an origin and two terminal frames; a leaf owns six more.
    let work = memory.frames(REGION, 9, layout)?;
    let cleanup = memory.frames(REGION, 9, layout)?;
    let frames = RunFrames::new(work.try_clone()?, cleanup.try_clone()?)?
        .with_cancellation(&memory, REGION, 1, 0)?;
    let _sealed = memory.seal();

    let abandoned = effect.run_with_frames(Arc::clone(&execution), frames.try_clone()?);
    drop(abandoned);
    assert_eq!(execution.calls.load(Ordering::SeqCst), 0);
    assert_eq!(work.active(), 0);

    // Initialize the independent executor's thread-local notification owner.
    block_on(std::future::ready(()));
    for _ in 0..2 {
        let environment = Arc::clone(&execution);
        let selected_frames = frames.try_clone()?;
        let (output, allocations) =
            counted(|| block_on(effect.run_with_frames(environment, selected_frames)));
        assert!(matches!(output, Exit::Success(29)));
        assert_eq!(
            allocations, 0,
            "ordinary construction, root, execution and settlement use supplied storage"
        );
        assert_eq!(work.active(), 0);
    }
    assert_eq!(construction.calls.load(Ordering::SeqCst), 0);
    assert_eq!(execution.calls.load(Ordering::SeqCst), 2);

    let blocked = work.reserve::<usize>()?;
    let environment = Arc::clone(&execution);
    let selected_frames = frames.try_clone()?;
    let (output, allocations) =
        counted(|| block_on(effect.run_with_frames(environment, selected_frames)));
    assert!(matches!(output, Exit::Fail(MemoryError::NoSlot)));
    assert_eq!(
        allocations, 0,
        "execution refusal must settle without further allocation"
    );
    assert_eq!(
        execution.calls.load(Ordering::SeqCst),
        2,
        "execution refusal must skip the callback"
    );
    drop(blocked);
    assert_eq!(work.active(), 0);
    assert!(matches!(
        block_on(effect.run_with_frames(execution, frames)),
        Exit::Success(29)
    ));
    Ok(())
}

#[test]
/// Verify ordinary regional composition reuses backing and reports refusal without global storage.
fn ordinary_region_composition_reuses_and_refuses_without_global_storage() -> Result<(), MemoryError>
{
    let memory = arena()?;
    let layout = Layout::from_size_align(4096, 64).map_err(|_| MemoryError::InvalidLayout)?;
    let construction = Env {
        composites: memory.frames(REGION, 2, layout)?,
        ..env(&memory, 11)?
    };
    let execution = Arc::new(env(&memory, 29)?);
    let source = Effect::<usize, MemoryError, Env>::try_sync_in(
        &construction,
        recipe_pool,
        || read_value as fn(&Env) -> Result<usize, MemoryError>,
        capacity,
    )?;
    let factories = AtomicUsize::new(0);
    let (mapped, allocations) = counted(|| {
        source.clone().try_map_in(
            &construction,
            composite_pool,
            || {
                factories.fetch_add(1, Ordering::SeqCst);
                |value| value + 1
            },
            capacity,
        )
    });
    assert_eq!(allocations, 0);
    let mapped = match mapped {
        Ok(value) => value,
        Err((error, _)) => return Err(error),
    };
    let (flat, allocations) = counted(|| {
        source.clone().try_flat_map_in(
            &construction,
            composite_pool,
            || {
                let mapped = mapped.clone();
                move |value| {
                    assert_eq!(value, 29);
                    mapped.clone()
                }
            },
            capacity,
        )
    });
    assert_eq!(allocations, 0);
    let flat = match flat {
        Ok(value) => value,
        Err((error, _)) => return Err(error),
    };
    let (refused, allocations) = counted(|| {
        source.try_map_in(
            &construction,
            composite_pool,
            || {
                factories.fetch_add(1, Ordering::SeqCst);
                |value| value + 2
            },
            capacity,
        )
    });
    assert_eq!(allocations, 0);
    assert!(matches!(refused, Err((MemoryError::NoSlot, _))));
    assert_eq!(factories.load(Ordering::SeqCst), 1);
    drop(refused);

    let work = memory.frames(REGION, 32, layout)?;
    let frames = RunFrames::new(work.try_clone()?, memory.frames(REGION, 32, layout)?)?
        .with_cancellation(&memory, REGION, 1, 0)?;
    let _sealed = memory.seal();
    block_on(std::future::ready(()));
    for _ in 0..2 {
        let selected = frames.try_clone()?;
        let environment = Arc::clone(&execution);
        let (outcome, allocations) =
            counted(|| block_on(flat.run_with_frames(environment, selected)));
        assert!(matches!(outcome, Exit::Success(30)));
        assert_eq!(allocations, 0);
        assert_eq!(work.active(), 0);
    }
    assert_eq!(execution.calls.load(Ordering::SeqCst), 4);

    // Leave enough frames for root and outer composition but not its source.
    let mut held = Vec::new();
    for _ in 0..19 {
        held.push(work.reserve::<usize>()?);
    }
    let selected = frames.try_clone()?;
    let environment = Arc::clone(&execution);
    let (outcome, allocations) = counted(|| block_on(flat.run_with_frames(environment, selected)));
    assert!(matches!(outcome, Exit::Fail(MemoryError::NoSlot)));
    assert_eq!(allocations, 0);
    assert_eq!(execution.calls.load(Ordering::SeqCst), 4);
    drop(held);
    let ((), allocations) = counted(|| {
        drop(flat);
        drop(mapped);
    });
    assert_eq!(
        allocations, 0,
        "composite abandonment uses intrusive region destruction"
    );
    Ok(())
}

#[test]
/// Verify abandoning and destroying deep regional chains remain stack safe.
fn ordinary_region_chain_abandonment_and_destruction_are_stack_safe() -> Result<(), MemoryError> {
    const DEPTH: usize = 512;
    let memory = arena_bytes(8 * 1024 * 1024)?;
    let layout = Layout::from_size_align(1024, 64).map_err(|_| MemoryError::InvalidLayout)?;
    let environment = Arc::new(Env {
        recipes: memory.frames(REGION, 1, layout)?,
        composites: memory.frames(REGION, DEPTH, layout)?,
        callbacks: memory.frames(REGION, 1, layout)?,
        value: 7,
        calls: AtomicUsize::new(0),
    });
    let mut effect = Effect::<usize, MemoryError, Env>::try_sync_in(
        &environment,
        recipe_pool,
        || read_value as fn(&Env) -> Result<usize, MemoryError>,
        capacity,
    )?;
    for _ in 0..DEPTH {
        effect =
            match effect.try_map_in(&environment, composite_pool, || |value| value + 1, capacity) {
                Ok(next) => next,
                Err((error, _)) => return Err(error),
            };
    }
    // Six controls per composition/leaf plus the three root controls.
    let work = memory.frames(REGION, 6 * DEPTH + 9, layout)?;
    let frames = RunFrames::new(work.try_clone()?, memory.frames(REGION, 1, layout)?)?
        .with_cancellation(&memory, REGION, 1, 0)?;
    let _sealed = memory.seal();
    let selected = frames.try_clone()?;
    let run_environment = Arc::clone(&environment);
    let ((), allocations) = counted(|| {
        use std::future::Future;
        let mut run = std::pin::pin!(effect.run_with_frames(run_environment, selected));
        let mut context = std::task::Context::from_waker(std::task::Waker::noop());
        assert!(run.as_mut().poll(&mut context).is_pending());
    });
    assert_eq!(allocations, 0);
    assert_eq!(work.active(), 0);
    assert_eq!(environment.calls.load(Ordering::SeqCst), 0);

    block_on(std::future::ready(()));
    let run_environment = Arc::clone(&environment);
    let (output, allocations) =
        counted(|| block_on(effect.run_with_frames(run_environment, frames)));
    assert!(matches!(output, Exit::Success(value) if value == 7 + DEPTH));
    assert_eq!(allocations, 0);
    assert_eq!(work.active(), 0);
    let ((), allocations) = counted(|| drop(effect));
    assert_eq!(allocations, 0);
    assert_eq!(environment.recipes.active(), 0);
    assert_eq!(environment.composites.active(), 0);
    Ok(())
}

mod demo {
    /// Local callback witness used to test stored sequence name resolution.
    pub mod __private {
        use std::sync::atomic::{AtomicUsize, Ordering};
        /// Number of times the local callback witness is invoked.
        pub static CALLS: AtomicUsize = AtomicUsize::new(0);
        /// Record callback invocation and return the supplied successful value.
        pub fn success(value: usize) -> usize {
            CALLS.fetch_add(1, Ordering::SeqCst);
            value + 100
        }
    }
}

#[test]
/// Verify stored sequences preserve user callbacks, one-shot selection, and owned two-bind values.
fn stored_sequence_preserves_user_calls_once_selection_and_owned_two_bind_values()
-> Result<(), MemoryError> {
    struct Owned(usize);
    impl Owned {
        fn into_value(self) -> usize {
            self.0
        }
    }
    let memory = arena()?;
    let layout = Layout::from_size_align(4096, 64).map_err(|_| MemoryError::InvalidLayout)?;
    let environment = Arc::new(Env {
        composites: memory.frames(REGION, 16, layout)?,
        ..env(&memory, 29)?
    });
    let construction = effect! { construction; environment: &*environment, select: composite_pool, on_capacity: capacity, }?;
    let work = memory.frames(REGION, 64, layout)?;
    let frames = RunFrames::new(work.try_clone()?, memory.frames(REGION, 1, layout)?)?
        .with_cancellation(&memory, REGION, 1, 0)?;
    let exhaust = Arc::new(std::sync::atomic::AtomicBool::new(false));
    let held = Arc::new(std::sync::Mutex::new(Vec::with_capacity(work.capacity())));
    drop(
        held.lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner),
    );
    let first_calls = Arc::new(AtomicUsize::new(0));
    let second_calls = Arc::new(AtomicUsize::new(0));
    let first: Effect<Owned, MemoryError, Env> = effect_sync! {
        storage: &construction,
        body: {
            let exhaust = Arc::clone(&exhaust);
            let held = Arc::clone(&held);
            let work = work.try_clone()?;
            let calls = Arc::clone(&first_calls);
            move || {
                calls.fetch_add(1, Ordering::SeqCst);
                if exhaust.load(Ordering::SeqCst) {
                    while let Ok(frame) = work.reserve::<usize>() {
                        held.lock()
                            .unwrap_or_else(std::sync::PoisonError::into_inner)
                            .push(frame);
                    }
                }
                Owned(7)
            }
        },
    };
    let second: Effect<Owned, MemoryError, Env> = effect_sync! {
        storage: &construction,
        body: { let calls = Arc::clone(&second_calls); move || { calls.fetch_add(1, Ordering::SeqCst); Owned(11) } },
    };
    let selections = AtomicUsize::new(0);
    demo::__private::CALLS.store(0, Ordering::SeqCst);
    let sequence = effect! {
        storage: { selections.fetch_add(1, Ordering::SeqCst); &construction };
        let second = second.clone();
        let left = first.clone()?;
        let right = second.clone()?;
        left.into_value() + right.into_value() + demo::__private::success(7)
    };
    assert_eq!(selections.load(Ordering::SeqCst), 1);
    let _sealed = memory.seal();
    block_on(std::future::ready(()));
    for _ in 0..2 {
        let selected = frames.try_clone()?;
        let run_environment = Arc::clone(&environment);
        let (output, allocations) =
            counted(|| block_on(sequence.run_with_frames(run_environment, selected)));
        assert!(matches!(output, Exit::Success(125)));
        assert_eq!(allocations, 0);
        assert_eq!(work.active(), 0);
    }
    assert_eq!(selections.load(Ordering::SeqCst), 1);
    assert_eq!(demo::__private::CALLS.load(Ordering::SeqCst), 2);
    exhaust.store(true, Ordering::SeqCst);
    let run_environment = Arc::clone(&environment);
    let (output, allocations) =
        counted(|| block_on(sequence.run_with_frames(run_environment, frames)));
    assert!(matches!(output, Exit::Fail(MemoryError::NoSlot)));
    assert_eq!(allocations, 0);
    assert_eq!(first_calls.load(Ordering::SeqCst), 3);
    assert_eq!(second_calls.load(Ordering::SeqCst), 2);
    assert_eq!(demo::__private::CALLS.load(Ordering::SeqCst), 2);
    held.lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .clear();
    assert_eq!(work.active(), 0);
    Ok(())
}

#[test]
/// Verify stored one-shot effects use one slot and retain captures until a successful claim.
fn stored_once_uses_one_slot_and_keeps_capture_until_successful_claim() -> Result<(), MemoryError> {
    struct Owned {
        value: Cell<usize>,
        drops: Arc<AtomicUsize>,
    }
    impl Drop for Owned {
        fn drop(&mut self) {
            self.drops.fetch_add(1, Ordering::SeqCst);
        }
    }
    let memory = arena()?;
    let layout = Layout::from_size_align(4096, 64).map_err(|_| MemoryError::InvalidLayout)?;
    let environment = Arc::new(env(&memory, 29)?);
    let storage = effect! { construction; environment: &*environment, select: |environment| &environment.recipes, on_capacity: capacity, }?;
    let drops = Arc::new(AtomicUsize::new(0));
    let calls = Arc::new(AtomicUsize::new(0));
    let value = Owned {
        value: Cell::new(7),
        drops: Arc::clone(&drops),
    };
    let callback_calls = Arc::clone(&calls);
    let (once, allocations) = counted(|| {
        let once: Effect<Owned, MemoryError, Env> = effect_sync! {
            once; storage: &storage, body: move || { callback_calls.fetch_add(1, Ordering::SeqCst); value },
        };
        once
    });
    assert_eq!(allocations, 0);
    assert_eq!(
        environment.recipes.active(),
        1,
        "single construction slot contains the actual once capture"
    );
    let work = memory.frames(REGION, 8, layout)?;
    let frames = RunFrames::new(work.try_clone()?, memory.frames(REGION, 1, layout)?)?
        .with_cancellation(&memory, REGION, 2, 0)?;
    let _sealed = memory.seal();
    block_on(std::future::ready(()));
    let blocked = work.reserve::<usize>()?;
    let selected = frames.try_clone()?;
    let run_environment = Arc::clone(&environment);
    let (output, allocations) =
        counted(|| block_on(once.run_with_frames(run_environment, selected)));
    assert!(matches!(output, Exit::Fail(MemoryError::NoSlot)));
    assert_eq!(allocations, 0);
    assert_eq!(calls.load(Ordering::SeqCst), 0);
    assert_eq!(drops.load(Ordering::SeqCst), 0);
    drop(blocked);
    let run_environment = Arc::clone(&environment);
    let selected = frames.try_clone()?;
    let (output, allocations) =
        counted(|| block_on(once.run_with_frames(run_environment, selected)));
    assert_eq!(allocations, 0);
    match output {
        Exit::Success(value) => assert_eq!(value.value.get(), 7),
        Exit::Fail(_)
        | Exit::Die(_)
        | Exit::Interrupted
        | Exit::FinalizationFailed(_) => return Err(MemoryError::UnsupportedRunContract),
    }
    assert_eq!(calls.load(Ordering::SeqCst), 1);
    assert_eq!(drops.load(Ordering::SeqCst), 1);
    let output = block_on(once.run_with_frames(Arc::clone(&environment), frames));
    assert!(
        matches!(output, Exit::Die(ref defect) if defect == &effect::LibraryDefect::SyncCallbackConsumed.into())
    );
    drop(once);
    assert_eq!(drops.load(Ordering::SeqCst), 1);
    assert_eq!(environment.recipes.active(), 0);
    Ok(())
}

struct PinnedFutureWitness {
    local_polls: Cell<usize>,
    polls: Arc<AtomicUsize>,
    drops: Arc<AtomicUsize>,
    value: usize,
    _cancellation: effect::Cancellation,
    _pin: std::marker::PhantomPinned,
}
impl std::future::Future for PinnedFutureWitness {
    type Output = Result<usize, MemoryError>;
    fn poll(
        self: std::pin::Pin<&mut Self>,
        cx: &mut std::task::Context<'_>,
    ) -> std::task::Poll<Self::Output> {
        let this = self.as_ref().get_ref();
        this.polls.fetch_add(1, Ordering::SeqCst);
        let prior = this.local_polls.replace(this.local_polls.get() + 1);
        if prior == 0 {
            cx.waker().wake_by_ref();
            std::task::Poll::Pending
        } else {
            std::task::Poll::Ready(Ok(this.value))
        }
    }
}
impl Drop for PinnedFutureWitness {
    fn drop(&mut self) {
        self.drops.fetch_add(1, Ordering::SeqCst);
    }
}
struct CallbackOwnerWitness {
    drops: Arc<AtomicUsize>,
    native_drops: Arc<AtomicUsize>,
    observed: Arc<AtomicUsize>,
}
impl CallbackOwnerWitness {
    fn observe(&self) {
        assert_eq!(self.drops.load(Ordering::SeqCst), 0);
    }
}
impl Drop for CallbackOwnerWitness {
    fn drop(&mut self) {
        self.observed
            .store(self.native_drops.load(Ordering::SeqCst), Ordering::SeqCst);
        self.drops.fetch_add(1, Ordering::SeqCst);
    }
}

#[test]
/// Verify stored future admission precedes polling and pinned payload destruction precedes owner release.
fn stored_future_preflights_pending_storage_and_destroys_pinned_payload_before_owner()
-> Result<(), MemoryError> {
    let memory = arena()?;
    let layout = Layout::from_size_align(4096, 64).map_err(|_| MemoryError::InvalidLayout)?;
    let environment = Arc::new(env(&memory, 29)?);
    let storage = effect! { construction; environment: &*environment, select: |env| &env.recipes, on_capacity: capacity, }?;
    let factories = Arc::new(AtomicUsize::new(0));
    let polls = Arc::new(AtomicUsize::new(0));
    let native_drops = Arc::new(AtomicUsize::new(0));
    let owner_drops = Arc::new(AtomicUsize::new(0));
    let owner_observed = Arc::new(AtomicUsize::new(0));
    let owner = CallbackOwnerWitness {
        drops: Arc::clone(&owner_drops),
        native_drops: Arc::clone(&native_drops),
        observed: Arc::clone(&owner_observed),
    };
    let future: Effect<usize, MemoryError, Env> = effect_try_future! {
        with_env; storage: &storage,
        body: {
            let factories = Arc::clone(&factories); let polls = Arc::clone(&polls); let drops = Arc::clone(&native_drops);
            move |environment: Arc<Env>, cancellation| {
                owner.observe(); factories.fetch_add(1, Ordering::SeqCst);
                PinnedFutureWitness { local_polls: Cell::new(0), polls: Arc::clone(&polls), drops: Arc::clone(&drops), value: environment.value,
                    _cancellation: cancellation, _pin: std::marker::PhantomPinned }
            }
        },
    };
    assert_eq!(environment.recipes.active(), 1);
    let work = memory.frames(REGION, 9, layout)?;
    let frames = RunFrames::new(work.try_clone()?, memory.frames(REGION, 1, layout)?)?
        .with_cancellation(&memory, REGION, 1, 0)?;
    let _sealed = memory.seal();
    block_on(std::future::ready(()));
    let blocked = work.reserve::<usize>()?;
    let selected = frames.try_clone()?;
    let run_environment = Arc::clone(&environment);
    let (output, allocations) =
        counted(|| block_on(future.run_with_frames(run_environment, selected)));
    assert!(matches!(output, Exit::Fail(MemoryError::NoSlot)));
    assert_eq!(allocations, 0);
    assert_eq!(factories.load(Ordering::SeqCst), 0);
    assert_eq!(native_drops.load(Ordering::SeqCst), 0);
    drop(blocked);
    let selected = frames.try_clone()?;
    let run_environment = Arc::clone(&environment);
    let (output, allocations) =
        counted(|| block_on(future.run_with_frames(run_environment, selected)));
    assert!(matches!(output, Exit::Success(29)));
    assert_eq!(allocations, 0);
    assert_eq!(factories.load(Ordering::SeqCst), 1);
    assert_eq!(polls.load(Ordering::SeqCst), 2);
    assert_eq!(native_drops.load(Ordering::SeqCst), 1);
    let run_environment = Arc::clone(&environment);
    let ((), allocations) = counted(|| {
        use std::future::Future;
        let mut run = std::pin::pin!(future.run_with_frames(run_environment, frames));
        let mut context = std::task::Context::from_waker(std::task::Waker::noop());
        for _ in 0..32 {
            assert!(run.as_mut().poll(&mut context).is_pending());
            if factories.load(Ordering::SeqCst) == 2 {
                break;
            }
        }
        assert_eq!(factories.load(Ordering::SeqCst), 2);
        drop(future);
        assert_eq!(
            owner_drops.load(Ordering::SeqCst),
            0,
            "pending future retains the original recipe owner"
        );
    });
    assert_eq!(allocations, 0);
    assert_eq!(native_drops.load(Ordering::SeqCst), 2);
    assert_eq!(owner_drops.load(Ordering::SeqCst), 1);
    assert_eq!(
        owner_observed.load(Ordering::SeqCst),
        2,
        "callback backing must outlive both native futures"
    );
    assert_eq!(work.active(), 0);
    assert_eq!(environment.recipes.active(), 0);
    Ok(())
}

#[test]
/// Verify stored one-shot future refusal leaves its captured input unclaimed.
fn stored_once_future_refusal_does_not_claim_capture() -> Result<(), MemoryError> {
    struct Owned {
        value: Cell<usize>,
        drops: Arc<AtomicUsize>,
    }
    impl Drop for Owned {
        fn drop(&mut self) {
            self.drops.fetch_add(1, Ordering::SeqCst);
        }
    }
    let memory = arena()?;
    let layout = Layout::from_size_align(4096, 64).map_err(|_| MemoryError::InvalidLayout)?;
    let environment = Arc::new(env(&memory, 29)?);
    let storage = effect! { construction; environment: &*environment, select: |env| &env.recipes, on_capacity: capacity, }?;
    let drops = Arc::new(AtomicUsize::new(0));
    let calls = Arc::new(AtomicUsize::new(0));
    let value = Owned {
        value: Cell::new(17),
        drops: Arc::clone(&drops),
    };
    let callback_calls = Arc::clone(&calls);
    let (once, allocations) = counted(|| {
        let once: Effect<usize, MemoryError, Env> = effect_future! {
            once; storage: &storage, body: move |_cancellation| async move {
                callback_calls.fetch_add(1, Ordering::SeqCst);
                value.value.get()
            },
        };
        once
    });
    assert_eq!(allocations, 0);
    assert_eq!(environment.recipes.active(), 1);
    let work = memory.frames(REGION, 9, layout)?;
    let frames = RunFrames::new(work.try_clone()?, memory.frames(REGION, 1, layout)?)?
        .with_cancellation(&memory, REGION, 2, 0)?;
    let _sealed = memory.seal();
    block_on(std::future::ready(()));
    let blocked = work.reserve::<usize>()?;
    let run_environment = Arc::clone(&environment);
    let selected = frames.try_clone()?;
    let (output, allocations) =
        counted(|| block_on(once.run_with_frames(run_environment, selected)));
    assert!(matches!(output, Exit::Fail(MemoryError::NoSlot)));
    assert_eq!(allocations, 0);
    assert_eq!(calls.load(Ordering::SeqCst), 0);
    assert_eq!(drops.load(Ordering::SeqCst), 0);
    drop(blocked);
    let run_environment = Arc::clone(&environment);
    let selected = frames.try_clone()?;
    let (output, allocations) =
        counted(|| block_on(once.run_with_frames(run_environment, selected)));
    assert!(matches!(output, Exit::Success(17)));
    assert_eq!(allocations, 0);
    assert_eq!(calls.load(Ordering::SeqCst), 1);
    assert_eq!(drops.load(Ordering::SeqCst), 1);
    let output = block_on(once.run_with_frames(Arc::clone(&environment), frames));
    assert!(
        matches!(output, Exit::Die(ref defect) if defect == &effect::LibraryDefect::FutureFactoryConsumed.into())
    );
    drop(once);
    assert_eq!(environment.recipes.active(), 0);
    assert_eq!(work.active(), 0);
    // Abandoning an unclaimed capture must release it exactly once.
    let value = Owned {
        value: Cell::new(23),
        drops: Arc::clone(&drops),
    };
    let ((), allocations) = counted(|| {
        let unclaimed: Effect<usize, MemoryError, Env> = effect_future! {
            once; storage: &storage, body: move |_| async move { value.value.get() },
        };
        drop(unclaimed);
    });
    assert_eq!(allocations, 0);
    assert_eq!(drops.load(Ordering::SeqCst), 2);
    Ok(())
}

#[test]
/// Verify stored context futures preserve nested exits and use the active execution region.
fn stored_context_future_preserves_nested_exit_and_uses_current_region() -> Result<(), MemoryError>
{
    let memory = arena()?;
    let layout = Layout::from_size_align(4096, 64).map_err(|_| MemoryError::InvalidLayout)?;
    let environment = Arc::new(env(&memory, 29)?);
    let storage = effect! { construction; environment: &*environment, select: |env| &env.recipes, on_capacity: capacity, }?;
    let nested_storage = effect! { construction; environment: &*environment, select: |env| &env.composites, on_capacity: capacity, }?;
    let nested: Effect<usize, MemoryError, Env> =
        effect_sync! { storage: &nested_storage, body: || 31 };
    let program: Effect<usize, MemoryError, Env> = effect_future! {
        exit_with_context; storage: &storage,
        body: move |environment, context| {
            let nested = nested.clone();
            async move { context.run(nested, environment).await }
        },
    };
    let work = memory.frames(REGION, 24, layout)?;
    let frames = RunFrames::new(work.try_clone()?, memory.frames(REGION, 1, layout)?)?
        .with_cancellation(&memory, REGION, 2, 0)?;
    let _sealed = memory.seal();
    block_on(std::future::ready(()));
    for _ in 0..2 {
        let selected = frames.try_clone()?;
        let run_environment = Arc::clone(&environment);
        let (output, allocations) =
            counted(|| block_on(program.run_with_frames(run_environment, selected)));
        assert!(matches!(output, Exit::Success(31)));
        assert_eq!(allocations, 0);
        assert_eq!(work.active(), 0);
    }
    Ok(())
}

#[test]
/// Verify concurrent stored one-shot claims transfer a non-`Sync` capture exactly once.
fn stored_once_concurrent_claims_transfer_non_sync_capture_once() -> Result<(), MemoryError> {
    struct Owned {
        value: Cell<usize>,
        drops: Arc<AtomicUsize>,
    }
    impl Drop for Owned {
        fn drop(&mut self) {
            self.drops.fetch_add(1, Ordering::SeqCst);
        }
    }
    let memory = arena()?;
    let layout = Layout::from_size_align(4096, 64).map_err(|_| MemoryError::InvalidLayout)?;
    let environment = Arc::new(env(&memory, 29)?);
    let storage = effect! { construction; environment: &*environment, select: |env| &env.recipes, on_capacity: capacity, }?;
    let drops = Arc::new(AtomicUsize::new(0));
    let calls = Arc::new(AtomicUsize::new(0));
    let value = Owned {
        value: Cell::new(37),
        drops: Arc::clone(&drops),
    };
    let callback_calls = Arc::clone(&calls);
    let once: Effect<usize, MemoryError, Env> = effect_sync! {
        once; storage: &storage, body: move || {
            callback_calls.fetch_add(1, Ordering::SeqCst);
            value.value.get()
        },
    };
    let left_frames = RunFrames::new(
        memory.frames(REGION, 8, layout)?,
        memory.frames(REGION, 1, layout)?,
    )?
    .with_cancellation(&memory, REGION, 1, 0)?;
    let right_frames = RunFrames::new(
        memory.frames(REGION, 8, layout)?,
        memory.frames(REGION, 1, layout)?,
    )?
    .with_cancellation(&memory, REGION, 1, 0)?;
    let _sealed = memory.seal();
    let barrier = std::sync::Barrier::new(2);
    let left = once.clone();
    let right = once.clone();
    let left_environment = Arc::clone(&environment);
    let right_environment = Arc::clone(&environment);
    let ((left_output, left_allocations), (right_output, right_allocations)) =
        std::thread::scope(|threads| {
            let barrier = &barrier;
            let left = threads.spawn(move || {
                block_on(std::future::ready(()));
                barrier.wait();
                counted(|| block_on(left.run_with_frames(left_environment, left_frames)))
            });
            let right = threads.spawn(move || {
                block_on(std::future::ready(()));
                barrier.wait();
                counted(|| block_on(right.run_with_frames(right_environment, right_frames)))
            });
            (
                left.join().unwrap_or_else(|payload| std::panic::resume_unwind(payload)),
                right.join().unwrap_or_else(|payload| std::panic::resume_unwind(payload)),
            )
        });
    let is_success = |exit: &Exit<usize, MemoryError>| matches!(exit, Exit::Success(37));
    let is_consumed = |exit: &Exit<usize, MemoryError>| matches!(exit, Exit::Die(defect) if defect == &effect::LibraryDefect::SyncCallbackConsumed.into());
    assert!(
        (is_success(&left_output) && is_consumed(&right_output))
            || (is_consumed(&left_output) && is_success(&right_output))
    );
    assert_eq!(left_allocations, 0);
    assert_eq!(right_allocations, 0);
    assert_eq!(calls.load(Ordering::SeqCst), 1);
    assert_eq!(drops.load(Ordering::SeqCst), 1);
    drop(once);
    assert_eq!(environment.recipes.active(), 0);
    Ok(())
}

#[test]
/// Verify reusable stored future forms retain their selected typed error mapping.
fn stored_reusable_future_forms_retain_typed_error_policy() -> Result<(), MemoryError> {
    struct NativeError(Cell<usize>);
    let memory = arena()?;
    let layout = Layout::from_size_align(4096, 64).map_err(|_| MemoryError::InvalidLayout)?;
    let environment = Arc::new(env(&memory, 29)?);
    let storage = effect! { construction; environment: &*environment, select: |env| &env.recipes, on_capacity: capacity, }?;
    let error_storage = effect! { construction; environment: &*environment, select: |env| &env.composites, on_capacity: capacity, }?;
    let (success, allocations) = counted(|| {
        let program: Effect<usize, MemoryError, Env> = effect_future! {
            storage: &storage, body: |_cancel| async { 43 },
        };
        program
    });
    assert_eq!(allocations, 0);
    let (failure, allocations) = counted(|| {
        let program: Effect<usize, MemoryError, Env> = effect_try_future! {
            storage: &error_storage, body: |_cancel| async { Err(NativeError(Cell::new(43))) },
            on_error: |error| { assert_eq!(error.0.get(), 43); MemoryError::Closed },
        };
        program
    });
    assert_eq!(allocations, 0);
    let work = memory.frames(REGION, 9, layout)?;
    let frames = RunFrames::new(work.try_clone()?, memory.frames(REGION, 1, layout)?)?
        .with_cancellation(&memory, REGION, 2, 0)?;
    let _sealed = memory.seal();
    block_on(std::future::ready(()));
    for _ in 0..2 {
        let run_environment = Arc::clone(&environment);
        let selected = frames.try_clone()?;
        let (output, allocations) =
            counted(|| block_on(success.run_with_frames(run_environment, selected)));
        assert!(matches!(output, Exit::Success(43)));
        assert_eq!(allocations, 0);
        let run_environment = Arc::clone(&environment);
        let selected = frames.try_clone()?;
        let (output, allocations) =
            counted(|| block_on(failure.run_with_frames(run_environment, selected)));
        assert!(matches!(output, Exit::Fail(MemoryError::Closed)));
        assert_eq!(allocations, 0);
        assert_eq!(work.active(), 0);
    }
    Ok(())
}

#[test]
/// Verify stored failures, defects, and owned exits preserve their distinct outcome channels.
fn stored_failure_defect_and_owned_exit_keep_their_outcome_channels() -> Result<(), MemoryError> {
    let memory = arena()?;
    let layout = Layout::from_size_align(4096, 64).map_err(|_| MemoryError::InvalidLayout)?;
    let environment = Arc::new(env(&memory, 29)?);
    let storage = effect! { construction; environment: &*environment, select: |env| &env.recipes, on_capacity: capacity, }?;
    let work = memory.frames(REGION, 8, layout)?;
    let frames = RunFrames::new(work.try_clone()?, memory.frames(REGION, 1, layout)?)?
        .with_cancellation(&memory, REGION, 2, 0)?;
    let _sealed = memory.seal();
    block_on(std::future::ready(()));
    let (failure, allocations) = counted(|| {
        let failure: Effect<usize, MemoryError, Env> = effect::effect_fail! {
            storage: &storage, error: MemoryError::Closed,
        };
        failure
    });
    assert_eq!(allocations, 0);
    for _ in 0..2 {
        let selected = frames.try_clone()?;
        let run_environment = Arc::clone(&environment);
        let (output, allocations) =
            counted(|| block_on(failure.run_with_frames(run_environment, selected)));
        assert!(matches!(output, Exit::Fail(MemoryError::Closed)));
        assert_eq!(allocations, 0);
    }
    drop(failure);
    let (defect, allocations) = counted(|| {
        let defect: Effect<usize, MemoryError, Env> = effect::effect_die! {
            storage: &storage, defect: effect::LibraryDefect::MissingEffectRecipe.into(),
        };
        defect
    });
    assert_eq!(allocations, 0);
    let selected = frames.try_clone()?;
    let run_environment = Arc::clone(&environment);
    let (output, allocations) =
        counted(|| block_on(defect.run_with_frames(run_environment, selected)));
    assert!(
        matches!(output, Exit::Die(ref defect) if defect == &effect::LibraryDefect::MissingEffectRecipe.into())
    );
    assert_eq!(allocations, 0);
    drop(defect);
    let (owned, allocations) = counted(|| {
        let owned: Effect<usize, MemoryError, Env> = effect! {
            from_exit_once; storage: &storage, exit: Exit::Fail(MemoryError::Closed),
        };
        owned
    });
    assert_eq!(allocations, 0);
    let selected = frames.try_clone()?;
    let run_environment = Arc::clone(&environment);
    let (output, allocations) =
        counted(|| block_on(owned.run_with_frames(run_environment, selected)));
    assert!(matches!(output, Exit::Fail(MemoryError::Closed)));
    assert_eq!(allocations, 0);
    let output = block_on(owned.run_with_frames(Arc::clone(&environment), frames));
    assert!(
        matches!(output, Exit::Die(ref defect) if defect == &effect::LibraryDefect::WorkflowConsumed.into())
    );
    drop(owned);
    assert_eq!(environment.recipes.active(), 0);
    assert_eq!(work.active(), 0);
    Ok(())
}

#[test]
/// Verify stored while loops admit scope storage before iteration and recover after refusal.
fn stored_while_admits_scope_before_iteration_and_reuses_after_refusal() -> Result<(), MemoryError>
{
    let memory = arena()?;
    let layout = Layout::from_size_align(4096, 64).map_err(|_| MemoryError::InvalidLayout)?;
    let mut selected = env(&memory, 29)?;
    selected.recipes = memory.frames(REGION, 2, layout)?;
    let environment = Arc::new(selected);
    let storage = effect! { construction; environment: &*environment, select: |env| &env.recipes, on_capacity: capacity, }?;
    let work = memory.frames(REGION, 80, layout)?;
    let cleanup_frames = memory.frames(
        REGION,
        12,
        effect::PreparedCleanupPool::<MemoryError>::frame_layout(),
    )?;
    let cleanup = effect::PreparedCleanupConfig::new(
        effect::PreparedCleanupPool::prepare(&memory, REGION, 12, 1)?,
        cleanup_frames,
    );
    let scopes = effect::effect_scope! {
        prepare_pool; memory: &memory, metadata: REGION, scopes: 1,
        limits: effect::PreparedScopeLimits { finalizers: 0, segments: 2 },
        callbacks: work.try_clone()?, cleanup: cleanup,
    }?;
    let calls = Arc::new(AtomicUsize::new(0));
    let observed_calls = Arc::clone(&calls);
    let (program, allocations) = counted(|| {
        let program: Effect<usize, MemoryError, Env> = effect! {
            storage: &storage;
            scopes: &scopes;
            let calls = Arc::clone(&calls);
            let mut iteration = 0;
            while iteration < 3 {
                calls.fetch_add(1, Ordering::SeqCst);
                iteration += 1;
            }
            iteration
        };
        program
    });
    assert_eq!(allocations, 0);
    let controls: Effect<usize, MemoryError, Env> = effect! {
        storage: &storage;
        scopes: &scopes;
        let mut count = 0;
        'outer: loop {
            count += 1;
            if count == 1 { continue 'outer; }
            if count == 3 { break 'outer; }
        }
        return count;
    };
    let frames = RunFrames::new(work.try_clone()?, memory.frames(REGION, 32, layout)?)?
        .with_cancellation(&memory, REGION, 4, 0)?;
    let _sealed = memory.seal();
    block_on(std::future::ready(()));
    let cold_environment = Arc::clone(&environment);
    let cold_frames = frames.try_clone()?;
    let (cold_output, cold_allocations) =
        counted(|| block_on(program.run_with_frames(cold_environment, cold_frames)));
    assert!(matches!(cold_output, Exit::Success(3)));
    assert_eq!(
        cold_allocations, 0,
        "cold scope admission and checkpoint cleanup"
    );
    assert_eq!(scopes.active(), 0);
    observed_calls.store(0, Ordering::SeqCst);
    let blocked = scopes.checkout()?;
    let run_environment = Arc::clone(&environment);
    let selected = frames.try_clone()?;
    let (output, allocations) =
        counted(|| block_on(program.run_with_frames(run_environment, selected)));
    assert!(matches!(output, Exit::Fail(MemoryError::NoSlot)));
    assert_eq!(allocations, 0);
    assert_eq!(observed_calls.load(Ordering::SeqCst), 0);
    drop(blocked);
    for _ in 0..2 {
        let run_environment = Arc::clone(&environment);
        let selected = frames.try_clone()?;
        let (output, allocations) =
            counted(|| block_on(program.run_with_frames(run_environment, selected)));
        assert!(matches!(output, Exit::Success(3)));
        assert_eq!(allocations, 0);
        assert_eq!(scopes.active(), 0);
        assert_eq!(work.active(), 0);
    }
    assert_eq!(observed_calls.load(Ordering::SeqCst), 6);
    let run_environment = Arc::clone(&environment);
    let selected = frames.try_clone()?;
    let (output, allocations) =
        counted(|| block_on(controls.run_with_frames(run_environment, selected)));
    assert!(matches!(output, Exit::Success(3)));
    assert_eq!(allocations, 0);
    assert_eq!(scopes.active(), 0);
    assert_eq!(work.active(), 0);
    Ok(())
}

struct CancelLoopEnv {
    recipes: FramePool<'static>,
    cancellation: effect::Cancellation,
}
impl effect::HasCancellation for CancelLoopEnv {
    fn cancellation(&self) -> &effect::Cancellation {
        &self.cancellation
    }
}

#[derive(Clone, Copy)]
struct CancelLoopProbe<'a> {
    target: usize,
    signal: Option<&'a effect::Cancellation>,
    expected_released: usize,
}

/// Polls a cancellable stored loop until the iteration count reaches `target` and verifies teardown.
fn drive_cancel_loop_iteration(
    program: &Effect<usize, MemoryError, CancelLoopEnv>,
    environment: Arc<CancelLoopEnv>,
    frames: RunFrames,
    iterations: &AtomicUsize,
    released: &AtomicUsize,
    probe: CancelLoopProbe<'_>,
) {
    let (output, allocations) = counted(|| {
        let mut running = std::pin::pin!(program.run_cancellable_with_frames(environment, frames));
        let waker = futures_util::task::noop_waker();
        let mut context = std::task::Context::from_waker(&waker);
        while iterations.load(Ordering::SeqCst) < probe.target {
            let progress = std::future::Future::poll(running.as_mut(), &mut context);
            assert!(
                progress.is_pending(),
                "loop ended before iteration {}: {progress:?}",
                probe.target
            );
        }
        probe.signal.map(|signal| {
            assert_eq!(released.load(Ordering::SeqCst), probe.expected_released);
            assert!(signal.request());
            block_on(running)
        })
    });
    assert_eq!(allocations, 0);
    if let Some(output) = output {
        assert!(matches!(output, Exit::Interrupted));
    }
}

struct CancelLoopFixture {
    program: Effect<usize, MemoryError, CancelLoopEnv>,
    environment: Arc<CancelLoopEnv>,
    cancellations: effect::PreparedCancellationPool,
    signal: effect::Cancellation,
    frames: RunFrames,
    work: effect::memory::FramePool<'static>,
    cleanup_work: effect::memory::FramePool<'static>,
    scopes: effect::PreparedScopePool<MemoryError>,
    iterations: Arc<AtomicUsize>,
    released: Arc<AtomicUsize>,
    _sealed: effect::memory::Memory<'static>,
}

fn prepare_cancel_loop_fixture() -> Result<CancelLoopFixture, MemoryError> {
    let memory = arena_bytes(4 * 1024 * 1024)?;
    let layout = Layout::from_size_align(8192, 64).map_err(|_| MemoryError::InvalidLayout)?;
    let cancellations = effect::PreparedCancellationPool::prepare(&memory, REGION, 3, 2)?;
    let cancellation = cancellations.reserve()?;
    let signal = cancellation.try_clone()?;
    let environment = Arc::new(CancelLoopEnv {
        recipes: memory.frames(REGION, 8, layout)?,
        cancellation,
    });
    let storage = effect! { construction; environment: &*environment, select: |env| &env.recipes, on_capacity: capacity, }?;
    let acquire: Effect<usize, MemoryError, CancelLoopEnv> =
        effect_sync! { storage: &storage, body: || 7 };
    let released = Arc::new(AtomicUsize::new(0));
    let release_calls = Arc::clone(&released);
    let plan = effect::effect_resource! {
        plan_future; acquire: acquire,
        release: move |value, _primary, _environment, _context| {
            let calls = Arc::clone(&release_calls);
            async move { calls.fetch_add(value, Ordering::SeqCst); Exit::Success(()) }
        }, on_capacity: capacity,
    };
    let binding = effect::effect_resource! { prepare_future; plan: plan, memory: &memory, metadata: REGION, resources: 1 }?;
    let iterations = Arc::new(AtomicUsize::new(0));
    let pending_iterations = Arc::clone(&iterations);
    let pending: Effect<usize, MemoryError, CancelLoopEnv> = effect_try_future! {
        storage: &storage, body: move |cancellation| {
            let iterations = Arc::clone(&pending_iterations);
            async move {
                let wait = cancellation.reserve_prepared_wait_owned()?;
                iterations.fetch_add(1, Ordering::SeqCst);
                wait.wait().await;
                Ok(1)
            }
        },
    };
    let work = memory.frames(REGION, 128, layout)?;
    let cleanup_work = memory.frames(REGION, 64, layout)?;
    let cleanup = effect::PreparedCleanupConfig::new(
        effect::PreparedCleanupPool::prepare(&memory, REGION, 16, 2)?,
        memory.frames(
            REGION,
            16,
            effect::PreparedCleanupPool::<MemoryError>::frame_layout(),
        )?,
    );
    let scopes = effect::effect_scope! {
        prepare_pool; memory: &memory, metadata: REGION, scopes: 1,
        limits: effect::PreparedScopeLimits { finalizers: 1, segments: 3 }, callbacks: work.try_clone()?, cleanup: cleanup,
    }?;
    let program: Effect<usize, MemoryError, CancelLoopEnv> = effect! {
        storage: &storage;
        scopes: &scopes;
        let binding = binding.try_clone().unwrap_or_else(|error| {
            std::panic::resume_unwind(Box::new(format!("binding retention: {error}")))
        });
        let pending = pending.clone();
        let _resource = binding?;
        let mut iteration = 0;
        while iteration < 1 { pending.clone()?; iteration += 1; }
        iteration
    };
    let frames = RunFrames::new(work.try_clone()?, cleanup_work.try_clone()?)?
        .with_cancellation(&memory, REGION, 8, 2)?;
    Ok(CancelLoopFixture {
        program, environment, cancellations, signal, frames, work, cleanup_work,
        scopes, iterations, released, _sealed: memory.seal(),
    })
}

#[test]
/// Verify stored loop cancellation awaits exactly one prepared finalizer.
fn stored_loop_cancellation_awaits_one_prepared_finalizer() -> Result<(), MemoryError> {
    let f = prepare_cancel_loop_fixture()?;
    block_on(std::future::ready(()));
    let selected = f.frames.try_clone()?;
    let run_environment = Arc::clone(&f.environment);
    let ((), unpolled_allocations) =
        counted(|| drop(f.program.run_cancellable_with_frames(run_environment, selected)));
    assert_eq!(unpolled_allocations, 0);
    assert_eq!(f.iterations.load(Ordering::SeqCst), 0);
    assert_eq!(f.scopes.active(), 0);
    drive_cancel_loop_iteration(&f.program, Arc::clone(&f.environment), f.frames.try_clone()?, &f.iterations, &f.released, CancelLoopProbe { target: 1, signal: Some(&f.signal), expected_released: 0 });
    assert_eq!(f.released.load(Ordering::SeqCst), 7);
    assert_eq!(f.iterations.load(Ordering::SeqCst), 1);
    assert_eq!(f.scopes.active(), 0);
    assert_eq!(f.work.active(), 0);
    assert_eq!(f.cleanup_work.active(), 0);
    let abandoned_environment = Arc::new(CancelLoopEnv {
        recipes: f.environment.recipes.try_clone()?,
        cancellation: f.cancellations.reserve()?,
    });
    drive_cancel_loop_iteration(&f.program, abandoned_environment, f.frames.try_clone()?, &f.iterations, &f.released, CancelLoopProbe { target: 2, signal: None, expected_released: 7 });
    assert_eq!(f.released.load(Ordering::SeqCst), 7);
    assert_eq!(f.scopes.active(), 0);
    assert_eq!(f.work.active(), 0);
    let reused_cancellation = f.cancellations.reserve()?;
    let reused_signal = reused_cancellation.try_clone()?;
    let reused_environment = Arc::new(CancelLoopEnv {
        recipes: f.environment.recipes.try_clone()?,
        cancellation: reused_cancellation,
    });
    drive_cancel_loop_iteration(&f.program, reused_environment, f.frames, &f.iterations, &f.released, CancelLoopProbe { target: 3, signal: Some(&reused_signal), expected_released: 7 });
    assert_eq!(f.released.load(Ordering::SeqCst), 14);
    assert_eq!(f.scopes.active(), 0);
    assert_eq!(f.work.active(), 0);
    assert_eq!(f.cleanup_work.active(), 0);
    Ok(())
}

struct SelectedClock {
    inner: effect::TestClock,
    sleeping: std::sync::atomic::AtomicBool,
}
impl effect::Clock for SelectedClock {
    fn now(&self) -> std::time::Duration {
        self.inner.now()
    }
    fn sleep(
        &self,
        duration: std::time::Duration,
        cancellation: effect::Cancellation,
        frames: Option<&FramePool<'static>>,
    ) -> Result<effect::ClockFuture, MemoryError> {
        let wait = self.inner.sleep(duration, cancellation, frames)?;
        self.sleeping.store(true, Ordering::SeqCst);
        Ok(wait)
    }
}
struct SelectedClockEnv {
    recipes: FramePool<'static>,
    clock: SelectedClock,
    gated: AtomicUsize,
}
impl effect::HasClock for SelectedClockEnv {
    type Clock = SelectedClock;
    fn clock(&self) -> &SelectedClock {
        &self.clock
    }
}

#[test]
/// Verify stored loop binding retains virtual clock acknowledgement through its continuation.
fn stored_loop_bind_does_not_acknowledge_virtual_tick_before_continuation()
-> Result<(), MemoryError> {
    use effect::TestClock;
    use std::future::Future;
    use std::pin::pin;
    use std::sync::atomic::AtomicBool;
    use std::task::{Context, Poll};
    use std::time::Duration;
    let memory = arena()?;
    let layout = Layout::from_size_align(8192, 64).map_err(|_| MemoryError::InvalidLayout)?;
    let environment = Arc::new(SelectedClockEnv {
        recipes: memory.frames(REGION, 8, layout)?,
        clock: SelectedClock {
            inner: TestClock::default(),
            sleeping: AtomicBool::new(false),
        },
        gated: AtomicUsize::new(0),
    });
    let storage = effect::effect! { construction; environment: &*environment, select: |env| &env.recipes, on_capacity: std::convert::identity, }?;
    let sleep: Effect<(), MemoryError, SelectedClockEnv> =
        effect! { sleep; storage: &storage, duration: Duration::from_secs(1), };
    let gate: Effect<(), MemoryError, SelectedClockEnv> = effect::service! {
        storage: &storage, env: |env: &SelectedClockEnv| { env.gated.fetch_add(1, Ordering::SeqCst); },
    };
    let work = memory.frames(REGION, 80, layout)?;
    let cleanup = effect::PreparedCleanupConfig::new(
        effect::PreparedCleanupPool::prepare(&memory, REGION, 12, 1)?,
        memory.frames(
            REGION,
            12,
            effect::PreparedCleanupPool::<MemoryError>::frame_layout(),
        )?,
    );
    let scopes = effect::effect_scope! { prepare_pool; memory: &memory, metadata: REGION, scopes: 1, limits: effect::PreparedScopeLimits { finalizers: 0, segments: 3 }, callbacks: work.try_clone()?, cleanup: cleanup, }?;
    let program: Effect<usize, MemoryError, SelectedClockEnv> = effect::effect! {
        storage: &storage;
        scopes: &scopes;
        let sleep = sleep.clone();
        let gate = gate.clone();
        let mut iteration = 0;
        while iteration < 2 {
            if iteration == 0 { sleep.clone()?; }
            gate.clone()?;
            iteration += 1;
        }
        iteration
    };
    let frames = RunFrames::new(work.try_clone()?, memory.frames(REGION, 32, layout)?)?
        .with_cancellation(&memory, REGION, 4, 1)?;
    let _sealed = memory.seal();
    let mut running = pin!(program.run_with_frames(Arc::clone(&environment), frames));
    let waker = futures_util::task::noop_waker();
    let mut context = Context::from_waker(&waker);
    while !environment.clock.sleeping.load(Ordering::SeqCst) {
        let progress = running.as_mut().poll(&mut context);
        assert!(
            progress.is_pending(),
            "loop ended before entering its sleep: {progress:?}"
        );
    }
    let mut advancing = pin!(environment.clock.inner.advance(Duration::from_secs(1)));
    assert!(advancing.as_mut().poll(&mut context).is_pending());
    while environment.gated.load(Ordering::SeqCst) < 2 {
        assert!(running.as_mut().poll(&mut context).is_pending());
    }
    assert!(
        advancing.as_mut().poll(&mut context).is_pending(),
        "a bind owns a continuing interpreter, not clock acknowledgment"
    );
    assert!(matches!(block_on(running), Exit::Success(2)));
    assert!(matches!(
        advancing.as_mut().poll(&mut context),
        Poll::Ready(Ok(()))
    ));
    assert_eq!(scopes.active(), 0);
    assert_eq!(work.active(), 0);
    Ok(())
}

#[test]
/// Verify stored exit operators preserve outcome channels and admit before their predecessor runs.
fn stored_exit_operators_preserve_channels_and_admit_before_predecessor() -> Result<(), MemoryError>
{
    let memory = arena()?;
    let layout = Layout::from_size_align(4096, 64).map_err(|_| MemoryError::InvalidLayout)?;
    let mut environment = env(&memory, 29)?;
    environment.recipes = memory.frames(REGION, 12, layout)?;
    let environment = Arc::new(environment);
    let storage = effect! { construction; environment: &*environment, select: |env| &env.recipes, on_capacity: capacity, }?;
    let work = memory.frames(REGION, 24, layout)?;
    let frames = RunFrames::new(work.try_clone()?, memory.frames(REGION, 1, layout)?)?
        .with_cancellation(&memory, REGION, 2, 0)?;
    let _sealed = memory.seal();
    block_on(std::future::ready(()));
    let (program, allocations) = counted(|| {
        let failure: Effect<usize, MemoryError, Env> =
            effect::effect_fail! { storage: &storage, error: MemoryError::Closed, };
        effect! { either; storage: &storage, program: failure, }
    });
    assert_eq!(allocations, 0);
    for _ in 0..2 {
        let selected = frames.try_clone()?;
        let env = Arc::clone(&environment);
        let (outcome, allocations) = counted(|| block_on(program.run_with_frames(env, selected)));
        assert!(matches!(outcome, Exit::Success(Err(MemoryError::Closed))));
        assert_eq!(allocations, 0);
    }
    drop(program);
    let recovered: Effect<usize, MemoryError, Env> =
        effect_sync! { storage: &storage, body: || 53 };
    let program = effect::effect_recover! {
        storage: &storage,
        program: effect::effect_fail! { storage: &storage, error: MemoryError::Closed, },
        recover: move |_error| recovered.clone(),
    };
    let selected = frames.try_clone()?;
    let (outcome, allocations) =
        counted(|| block_on(program.run_with_frames(Arc::clone(&environment), selected)));
    assert!(matches!(outcome, Exit::Success(53)));
    assert_eq!(allocations, 0);
    drop(program);
    for recover in [false, true] {
        let source: Effect<usize, MemoryError, Env> = effect! { from_exit_once; storage: &storage,
            exit: Exit::FinalizationFailed(effect::Finalization {
                primary: effect::PrimaryOutcome::Failed(MemoryError::Closed),
                first: effect::CleanupFailure::ReleaseFailure(MemoryError::InvalidLayout),
                rest: effect::CleanupFailures::default(),
            }),
        };
        let selected = frames.try_clone()?;
        if recover {
            let observed = Arc::clone(&environment);
            let fallback: Effect<usize, MemoryError, Env> =
                effect_sync! { storage: &storage, body: || 99 };
            let program = effect::effect_recover! { storage: &storage, program: source, recover: move |_| {
                observed.calls.fetch_add(1, Ordering::SeqCst);
                fallback.clone()
            }, };
            let outcome = block_on(program.run_with_frames(Arc::clone(&environment), selected));
            assert!(matches!(
                outcome,
                Exit::FinalizationFailed(effect::Finalization {
                    primary: effect::PrimaryOutcome::Failed(MemoryError::Closed),
                    first: effect::CleanupFailure::ReleaseFailure(MemoryError::InvalidLayout),
                    ..
                })
            ));
            assert_eq!(environment.calls.load(Ordering::SeqCst), 0);
        } else {
            let program = effect! { either; storage: &storage, program: source, };
            let outcome = block_on(program.run_with_frames(Arc::clone(&environment), selected));
            assert!(matches!(
                outcome,
                Exit::FinalizationFailed(effect::Finalization {
                    primary: effect::PrimaryOutcome::Failed(MemoryError::Closed),
                    first: effect::CleanupFailure::ReleaseFailure(MemoryError::InvalidLayout),
                    ..
                })
            ));
        }
    }
    let source: Effect<usize, MemoryError, Env> = effect::service! {
        storage: &storage, env: |env: &Env| { env.calls.fetch_add(1, Ordering::SeqCst); 17 },
    };
    let program = effect! { either; storage: &storage, program: source, };
    // Leave native entry storage available while denying the full exit continuation.
    let hold = (0..18)
        .map(|_| work.reserve::<[u8; 1]>())
        .collect::<Result<Vec<_>, _>>()?;
    let outcome = block_on(program.run_with_frames(Arc::clone(&environment), frames));
    assert!(matches!(outcome, Exit::Fail(_)));
    assert_eq!(environment.calls.load(Ordering::SeqCst), 0);
    drop(hold);
    Ok(())
}

#[test]
/// Verify stored exit folding evaluates a deep failure chain without recursive stack growth.
fn stored_exit_fold_trampolines_deep_failure_chain() -> Result<(), MemoryError> {
    let memory = arena_bytes(8 * 1024 * 1024)?;
    let layout = Layout::from_size_align(4096, 64).map_err(|_| MemoryError::InvalidLayout)?;
    let mut environment = env(&memory, 0)?;
    environment.recipes = memory.frames(REGION, 260, layout)?;
    let environment = Arc::new(environment);
    let storage = effect! { construction; environment: &*environment, select: |env| &env.recipes, on_capacity: capacity, }?;
    let work = memory.frames(REGION, 1440, layout)?;
    let frames = RunFrames::new(work.try_clone()?, memory.frames(REGION, 1, layout)?)?
        .with_cancellation(&memory, REGION, 2, 0)?;
    let failure: Effect<usize, MemoryError, Env> =
        effect::effect_fail! { storage: &storage, error: MemoryError::Closed, };
    let _sealed = memory.seal();
    let (program, allocations) = counted(|| {
        let mut program = failure.clone();
        for _ in 0..256 {
            let failure = failure.clone();
            program = effect::effect_recover! { storage: &storage, program: program, recover: move |_| failure.clone(), };
        }
        program
    });
    assert_eq!(allocations, 0);
    let (outcome, allocations) = counted(|| {
        static WOKEN: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);
        /// Creates another raw waker handle to the same static fixture signal.
        unsafe fn clone_wake(pointer: *const ()) -> std::task::RawWaker {
            std::task::RawWaker::new(pointer, &WAKE_TABLE)
        }
        /// Marks the fixture's static wake signal with release ordering.
        unsafe fn wake(pointer: *const ()) {
            // SAFETY: every vtable pointer denotes the same static atomic signal.
            unsafe { &*pointer.cast::<std::sync::atomic::AtomicBool>() }
                .store(true, Ordering::Release);
        }
        /// Drops a handle without releasing the backing because the signal is static.
        unsafe fn drop_wake(_: *const ()) {}
        static WAKE_TABLE: std::task::RawWakerVTable =
            std::task::RawWakerVTable::new(clone_wake, wake, wake, drop_wake);
        // SAFETY: cloned wakers retain a static signal, need no heap owner, and
        // may wake from any thread. Dropping a waker never releases static bytes.
        let waker = unsafe {
            std::task::Waker::from_raw(std::task::RawWaker::new(
                std::ptr::from_ref(&WOKEN).cast(),
                &WAKE_TABLE,
            ))
        };
        let mut future = std::pin::pin!(program.run_with_frames(Arc::clone(&environment), frames));
        let mut context = std::task::Context::from_waker(&waker);
        // The interpreter deliberately yields its step budget. Drive only
        // signaled cooperative yields, bounded for this finite 256-link graph.
        for _ in 0..4096 {
            WOKEN.store(false, Ordering::Release);
            if let ready @ std::task::Poll::Ready(_) =
                std::future::Future::poll(future.as_mut(), &mut context)
            {
                return ready;
            }
            assert!(
                WOKEN.swap(false, Ordering::Acquire),
                "synchronous interpreter returned Pending without scheduling its next poll"
            );
        }
        std::task::Poll::Pending
    });
    assert!(
        matches!(
            &outcome,
            std::task::Poll::Ready(Exit::Fail(MemoryError::Closed))
        ),
        "unexpected cooperative result: {outcome:?}"
    );
    assert_eq!(allocations, 0);
    assert_eq!(work.active(), 0);
    Ok(())
}

#[test]
/// Verify clock observation requires regional storage and preserves capacity refusal detail.
fn clock_now_requires_regional_storage_and_preserves_capacity_detail() -> Result<(), MemoryError> {
    struct ClockEnv {
        recipes: FramePool<'static>,
        clock: effect::TestClock,
    }
    impl effect::HasClock for ClockEnv {
        type Clock = effect::TestClock;
        fn clock(&self) -> &Self::Clock {
            &self.clock
        }
    }
    let memory = arena()?;
    let layout = Layout::from_size_align(4096, 64).map_err(|_| MemoryError::InvalidLayout)?;
    let environment = Arc::new(ClockEnv {
        recipes: memory.frames(REGION, 1, layout)?,
        clock: effect::TestClock::default(),
    });
    let storage = effect! { construction; environment: &*environment, select: |env: &ClockEnv| &env.recipes, on_capacity: capacity, }?;
    let frames = RunFrames::new(
        memory.frames(REGION, 8, layout)?,
        memory.frames(REGION, 1, layout)?,
    )?
    .with_cancellation(&memory, REGION, 2, 0)?;
    let _sealed = memory.seal();
    block_on(std::future::ready(()));
    let ((now, refused), allocations) = counted(|| {
        let now: Effect<std::time::Duration, MemoryError, ClockEnv> =
            effect! { clock_now; storage: &storage, };
        let refused: Effect<std::time::Duration, MemoryError, ClockEnv> =
            effect! { clock_now; storage: &storage, };
        (now, refused)
    });
    assert_eq!(allocations, 0);
    assert_eq!(environment.recipes.active(), 1);
    let expected_refusal = environment
        .recipes
        .reserve::<()>()
        .err()
        .ok_or(MemoryError::InvalidLayout)?;
    assert_eq!(expected_refusal, MemoryError::NoSlot);
    let selected = frames.try_clone()?;
    let (outcome, allocations) =
        counted(|| block_on(now.run_with_frames(Arc::clone(&environment), selected)));
    assert!(matches!(outcome, Exit::Success(std::time::Duration::ZERO)));
    assert_eq!(allocations, 0);
    let (outcome, allocations) =
        counted(|| block_on(refused.run_with_frames(Arc::clone(&environment), frames)));
    assert!(
        matches!(&outcome, Exit::Fail(error) if *error == expected_refusal),
        "expected exact construction refusal {expected_refusal:?}, received {outcome:?}"
    );
    assert_eq!(allocations, 0);
    Ok(())
}

#[derive(Debug, PartialEq, Eq)]
enum MappedError {
    Value(usize),
    Capacity(MemoryError),
}

struct MappingTestPools<'a> {
    environment: &'a Arc<Env>,
    source_storage: &'a effect::EffectConstruction<Env, usize>,
    target_storage: &'a effect::EffectConstruction<Env, MappedError>,
    source_cleanup: &'a effect::PreparedCleanupConfig<usize>,
    target_cleanup: &'a effect::PreparedCleanupConfig<MappedError>,
    small_cleanup: &'a effect::PreparedCleanupConfig<MappedError>,
    scopes: &'a effect::PreparedScopePool<usize>,
    source_frames: &'a FramePool<'static>,
    target_frames: &'a FramePool<'static>,
    work: &'a FramePool<'static>,
    frames: &'a RunFrames,
}

fn build_finalization_source(
    source_storage: &effect::EffectConstruction<Env, usize>,
    source_cleanup: &effect::PreparedCleanupConfig<usize>,
    overflow: bool,
) -> Result<Effect<usize, usize, Env>, MemoryError> {
    let mut rest = source_cleanup.reserve_failures()?;
    rest.push(effect::CleanupFailure::ReleaseFailure(30));
    rest.push(effect::CleanupFailure::ReleaseFailure(40));
    if overflow {
        rest.push(effect::CleanupFailure::ReleaseFailure(50));
    }
    Ok(effect! {
        from_exit_once; storage: source_storage,
        exit: Exit::FinalizationFailed(effect::Finalization {
            primary: effect::PrimaryOutcome::Failed(10),
            first: effect::CleanupFailure::ReleaseFailure(20),
            rest,
        }),
    })
}

fn verify_cleanup_tail_overflow_cases(pools: &MappingTestPools<'_>) -> Result<(), MemoryError> {
    for overflow in [false, true] {
        let source = build_finalization_source(pools.source_storage, pools.source_cleanup, overflow)?;
        let observed = Arc::clone(pools.environment);
        let refused = effect::effect_map_error! {
            storage: pools.target_storage, cleanup: pools.small_cleanup, program: source.clone(),
            map: move |value| { observed.calls.fetch_add(1, Ordering::SeqCst); MappedError::Value(value) },
        };
        assert!(matches!(
            block_on(refused.run_with_frames(Arc::clone(pools.environment), pools.frames.try_clone()?)),
            Exit::Fail(MappedError::Capacity(MemoryError::ValueTooLarge { .. }))
        ));
        assert_eq!(pools.environment.calls.load(Ordering::SeqCst), 0);
        let mapped = effect::effect_map_error! {
            storage: pools.target_storage, cleanup: pools.target_cleanup, program: source, map: MappedError::Value,
        };
        let selected = pools.frames.try_clone()?;
        let (outcome, allocations) =
            counted(|| block_on(mapped.run_with_frames(Arc::clone(pools.environment), selected)));
        assert_eq!(allocations, 0);
        let Exit::FinalizationFailed(details) = outcome else {
            return Err(MemoryError::UnsupportedRunContract);
        };
        assert_eq!(details.primary, effect::PrimaryOutcome::Failed(MappedError::Value(10)));
        assert_eq!(details.first, effect::CleanupFailure::ReleaseFailure(MappedError::Value(20)));
        assert_eq!(
            details.rest.iter().take(2).collect::<Vec<_>>(),
            vec![
                &effect::CleanupFailure::ReleaseFailure(MappedError::Value(30)),
                &effect::CleanupFailure::ReleaseFailure(MappedError::Value(40))
            ]
        );
        assert_eq!(details.rest.len(), if overflow { 3 } else { 2 });
        if overflow {
            assert!(
                matches!(details.rest.iter().last(), Some(effect::CleanupFailure::ReleaseDefect(defect)) if matches!(defect.kind(), effect::DefectKind::Library(effect::LibraryDefect::CleanupOverflow { omitted: 1, saturated: false })))
            );
        }
        drop(details);
        drop(mapped);
        assert_eq!(pools.source_frames.active(), 0);
        assert_eq!(pools.target_frames.active(), 0);
        assert_eq!(pools.work.active(), 0);
    }
    Ok(())
}

fn verify_cleanup_tail_admission_and_panic(pools: &MappingTestPools<'_>) -> Result<(), MemoryError> {
    let observed = Arc::clone(pools.environment);
    let source: Effect<usize, usize, Env> = effect_sync! {
        storage: pools.source_storage,
        body: move || { observed.calls.fetch_add(1, Ordering::SeqCst); 1 }
    };
    let program = effect::effect_map_error! {
        storage: pools.target_storage, cleanup: pools.target_cleanup, program: source, map: MappedError::Value,
    };
    let hold = pools.target_cleanup.reserve_failures()?;
    let outcome = block_on(program.run_with_frames(Arc::clone(pools.environment), pools.frames.try_clone()?));
    assert!(matches!(outcome, Exit::Fail(MappedError::Capacity(_))));
    assert_eq!(pools.environment.calls.load(Ordering::SeqCst), 0);
    drop(hold);
    let outcome = block_on(program.run_with_frames(Arc::clone(pools.environment), pools.frames.try_clone()?));
    assert!(matches!(outcome, Exit::Success(1)));
    assert_eq!(pools.environment.calls.load(Ordering::SeqCst), 1);
    assert_eq!(pools.target_frames.active(), 0);
    drop(program);
    let source = build_finalization_source(pools.source_storage, pools.source_cleanup, false)?;
    let program = effect::effect_map_error! {
        storage: pools.target_storage, cleanup: pools.target_cleanup, program: source,
        map: |value| {
            if value == 40 { std::panic::resume_unwind(Box::new(40_usize)); }
            MappedError::Value(value)
        },
    };
    assert!(matches!(
        block_on(program.run_with_frames(Arc::clone(pools.environment), pools.frames.try_clone()?)),
        Exit::Die(_)
    ));
    drop(program);
    assert_eq!(pools.source_frames.active(), 0);
    assert_eq!(pools.target_frames.active(), 0);
    assert_eq!(pools.work.active(), 0);
    Ok(())
}

fn verify_cleanup_tail_scoped_and_contextual(pools: &MappingTestPools<'_>) -> Result<(), MemoryError> {
    drop(pools.target_cleanup.reserve_failures()?);
    let source = build_finalization_source(pools.source_storage, pools.source_cleanup, false)?;
    let scoped_source = effect! {
        storage: pools.source_storage; scopes: pools.scopes;
        let source = source.clone(); source?
    };
    let mapped = effect::effect_map_error! {
        storage: pools.target_storage, cleanup: pools.target_cleanup, program: scoped_source, map: MappedError::Value,
    };
    let selected = pools.frames.try_clone()?;
    let (outcome, allocations) =
        counted(|| block_on(mapped.run_with_frames(Arc::clone(pools.environment), selected)));
    assert_eq!(allocations, 0);
    assert!(matches!(&outcome, Exit::FinalizationFailed(details) if details.rest.len() == 2));
    drop(outcome);
    drop(mapped);
    assert_eq!(pools.scopes.active(), 0);
    assert_eq!(pools.source_frames.active(), 0);
    assert_eq!(pools.target_frames.active(), 0);
    assert_eq!(pools.work.active(), 0);
    let observed = Arc::clone(pools.environment);
    let source: Effect<usize, usize, Env> = effect_future! {
        exit_with_context; storage: pools.source_storage, body: move |_environment, _native| {
            let observed = Arc::clone(&observed);
            async move { observed.calls.fetch_add(1, Ordering::SeqCst); Exit::Success(7) }
        },
    };
    let program = effect::effect_map_error! {
        storage: pools.target_storage, cleanup: pools.target_cleanup, program: source.clone(), map: MappedError::Value,
    };
    assert!(matches!(
        block_on(program.run_with_frames(Arc::clone(pools.environment), pools.frames.try_clone()?)),
        Exit::Fail(MappedError::Capacity(MemoryError::UnsupportedRunContract))
    ));
    assert_eq!(pools.environment.calls.load(Ordering::SeqCst), 1);
    let legacy = effect::effect_map_error! { program: source, map: MappedError::Value, };
    assert!(matches!(
        block_on(legacy.run_with_frames(Arc::clone(pools.environment), pools.frames.try_clone()?)),
        Exit::Success(7)
    ));
    assert_eq!(pools.environment.calls.load(Ordering::SeqCst), 2);
    assert_eq!(pools.target_frames.active(), 0);
    assert_eq!(pools.work.active(), 0);
    Ok(())
}

#[test]
/// Verify stored error mapping admits the complete cleanup tail before invoking its source.
fn stored_error_mapping_admits_full_cleanup_tail_before_source() -> Result<(), MemoryError> {
    /// Maps source capacity refusal to the sentinel expected by this mapping fixture.
    const fn source_capacity(_: MemoryError) -> usize {
        usize::MAX
    }
    let memory = arena()?;
    let layout = Layout::from_size_align(4096, 64).map_err(|_| MemoryError::InvalidLayout)?;
    let mut environment = env(&memory, 0)?;
    environment.recipes = memory.frames(REGION, 16, layout)?;
    let environment = Arc::new(environment);
    let source_storage = effect! { construction; environment: &*environment, select: |env| &env.recipes, on_capacity: source_capacity, }?;
    let target_storage = effect! { construction; environment: &*environment, select: |env| &env.recipes, on_capacity: MappedError::Capacity, }?;
    let work = memory.frames(REGION, 96, layout)?;
    let frames = RunFrames::new(work.try_clone()?, memory.frames(REGION, 1, layout)?)?
        .with_cancellation(&memory, REGION, 2, 0)?;
    let source_frames = memory.frames(
        REGION,
        1,
        effect::PreparedCleanupPool::<usize>::frame_layout(),
    )?;
    let source_cleanup = effect::PreparedCleanupConfig::new(
        effect::PreparedCleanupPool::prepare(&memory, REGION, 1, 2)?,
        source_frames.try_clone()?,
    );
    let target_frames = memory.frames(
        REGION,
        1,
        effect::PreparedCleanupPool::<MappedError>::frame_layout(),
    )?;
    let target_cleanup = effect::PreparedCleanupConfig::new(
        effect::PreparedCleanupPool::prepare(&memory, REGION, 1, 2)?,
        target_frames.try_clone()?,
    );
    let small_cleanup = effect::PreparedCleanupConfig::new(
        effect::PreparedCleanupPool::prepare(&memory, REGION, 1, 1)?,
        memory.frames(
            REGION,
            1,
            effect::PreparedCleanupPool::<MappedError>::frame_layout(),
        )?,
    );
    let scope_cleanup = effect::PreparedCleanupConfig::new(
        effect::PreparedCleanupPool::prepare(&memory, REGION, 4, 2)?,
        memory.frames(
            REGION,
            4,
            effect::PreparedCleanupPool::<usize>::frame_layout(),
        )?,
    );
    let scopes = effect::effect_scope! { prepare_pool; memory: &memory, metadata: REGION, scopes: 1,
        limits: effect::PreparedScopeLimits { finalizers: 0, segments: 1 }, callbacks: work.try_clone()?, cleanup: scope_cleanup,
    }?;
    let _sealed = memory.seal();
    block_on(std::future::ready(()));
    let pools = MappingTestPools {
        environment: &environment,
        source_storage: &source_storage,
        target_storage: &target_storage,
        source_cleanup: &source_cleanup,
        target_cleanup: &target_cleanup,
        small_cleanup: &small_cleanup,
        scopes: &scopes,
        source_frames: &source_frames,
        target_frames: &target_frames,
        work: &work,
        frames: &frames,
    };
    verify_cleanup_tail_overflow_cases(&pools)?;
    verify_cleanup_tail_admission_and_panic(&pools)?;
    verify_cleanup_tail_scoped_and_contextual(&pools)?;
    Ok(())
}

#[test]
/// Verify explicit pool construction retains selected backing without requiring an environment value.
fn explicit_pool_construction_retains_selected_storage_without_an_environment_value()
-> Result<(), MemoryError> {
    let construction = arena()?;
    let execution = arena()?;
    let layout = Layout::from_size_align(4096, 64).map_err(|_| MemoryError::InvalidLayout)?;
    let recipes = construction.frames(REGION, 1, layout)?;
    let storage: effect::EffectConstruction<Env, MemoryError> = effect! {
        construction; pool: &recipes, on_capacity: capacity,
    }?;
    let environment = Arc::new(env(&execution, 37)?);
    let frames = RunFrames::new(
        execution.frames(REGION, 8, layout)?,
        execution.frames(REGION, 1, layout)?,
    )?
    .with_cancellation(&execution, REGION, 2, 0)?;
    let ((selected, refused), allocations) = counted(|| {
        let selected: Effect<usize, MemoryError, Env> = effect::service! {
            storage: &storage, env: |environment: &Env| environment.value,
        };
        let refused: Effect<usize, MemoryError, Env> = effect_sync! {
            storage: &storage, body: || 99,
        };
        (selected, refused)
    });
    assert_eq!(allocations, 0);
    assert_eq!(recipes.active(), 1);
    assert_eq!(
        environment.recipes.active(),
        0,
        "pool selection must not consult an R pool implicitly"
    );
    drop(storage);
    drop(recipes);
    let _construction = construction.seal();
    let _execution = execution.seal();
    let selected_frames = frames.try_clone()?;
    block_on(std::future::ready(()));
    let (outcome, allocations) =
        counted(|| block_on(selected.run_with_frames(Arc::clone(&environment), selected_frames)));
    assert!(
        matches!(outcome, Exit::Success(37)),
        "selected pool result: {outcome:?}"
    );
    assert_eq!(allocations, 0);
    let (outcome, allocations) =
        counted(|| block_on(refused.run_with_frames(Arc::clone(&environment), frames)));
    assert!(
        matches!(outcome, Exit::Fail(MemoryError::NoSlot)),
        "selected pool refusal: {outcome:?}"
    );
    assert_eq!(allocations, 0);
    Ok(())
}
