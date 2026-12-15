use super::tasks::Threads;
use fx::effect;
use fx::{
    Cancellation, Effect, Exit, HasBlockingExecutor, HasCancellation, HasCpuExecutor,
    HasTaskSpawner,
};
use fx::{effect_blocking, effect_cpu, effect_future, effect_scope, effect_try_cpu};
use std::{cell::Cell, sync::Arc};

#[path = "scope_memory.rs"]
#[allow(
    dead_code,
    reason = "the job fixtures use only part of the shared scope memory helper"
)]
/// Caller-selected scope backing shared by job composition scenarios.
pub mod scope_memory;

struct Environment {
    tasks: Threads,
    cpu: Threads,
    blocking: Threads,
    cancellation: Cancellation,
}
impl Environment {
    /// Create fresh runtime capabilities for the shared native job scenarios.
    pub fn try_default() -> Result<Self, fx::memory::MemoryError> {
        Ok(Self {
            tasks: Threads::default(),
            cpu: Threads::default(),
            blocking: Threads::default(),
            cancellation: Cancellation::try_new()?,
        })
    }
}

impl HasTaskSpawner for Environment {
    type Tasks = Threads;
    fn task_spawner(&self) -> &Threads {
        &self.tasks
    }
}
impl HasCpuExecutor for Environment {
    type Executor = Threads;
    fn cpu_executor(&self) -> &Threads {
        &self.cpu
    }
}
impl HasBlockingExecutor for Environment {
    type Executor = Threads;
    fn blocking_executor(&self) -> &Threads {
        &self.blocking
    }
}
impl HasCancellation for Environment {
    fn cancellation(&self) -> &Cancellation {
        &self.cancellation
    }
}
#[derive(Debug, PartialEq, Eq)]
struct Data(Cell<usize>); // Neither Clone nor Sync.

#[allow(
    dead_code,
    reason = "standalone consumers supply their selected process backing"
)]
/// Run shared CPU, blocking, and async job scenarios using local fixture backing.
pub async fn job_cases() -> Result<(), fx::memory::MemoryError> {
    exercise(scope_memory::ScopeMemory::<Data>::prepare_parallel(1, 2).unwrap()).await?;
    Ok(())
}

#[allow(
    dead_code,
    reason = "the corresponding integration test uses its own fixture backing"
)]
/// Run shared CPU, blocking, and async job scenarios in supplied process backing.
pub async fn job_cases_in(
    backing: &'static fx::memory::RegionAllocator<'static>,
) -> Result<(), fx::memory::MemoryError> {
    exercise(scope_memory::ScopeMemory::<Data>::prepare_in(1, 2, true, backing).unwrap()).await?;
    Ok(())
}

async fn exercise(memory: scope_memory::ScopeMemory<Data>) -> Result<(), fx::memory::MemoryError> {
    let env = Arc::new(Environment::try_default()?);
    let storage = memory
        .construction(|error| panic!("job scope storage refused: {error:?}"))
        .unwrap();
    let workflow: Effect<Data, Data, Environment> = effect_scope! {
    storage: &storage, execution: &memory.execution,
    body: |scope| {
            effect! {
                let scope = scope.try_clone().expect("test clone");
                let fetched = effect_future! { body: |_| async { Data(Cell::new(3)) }, }?;
                let parsed = effect_cpu! { once; body: move |cancel| {
                    assert!(!cancel.is_requested());
                    fetched
                }, }?;
                let local = scope.fork(effect_cpu! { once; body: move |_| Data(Cell::new(parsed.0.get())), })?;
                let remote = effect_future! { body: |_| async { Data(Cell::new(2)) }, }?;
                let scored = local.join()?;
                let saved = effect_blocking! { once; body: move |_| Data(Cell::new(scored.0.get() + remote.0.get())), }?;
                let result = saved.0.get();
                effect_future! { body: move |_| async move { Data(Cell::new(result)) }, }?
            }
        },
    };
    for _ in 0..2 {
        assert_eq!(
            workflow
                .run_cancellable_with_frames(Arc::clone(&env), memory.frames.try_clone().unwrap())
                .await,
            Exit::Success(Data(Cell::new(5)))
        );
    }
    let failure: Effect<Data, Data, Environment> =
        effect_try_cpu! { once; body: |_| Err(Data(Cell::new(7))), on_error: |error| error, };
    assert_eq!(
        failure.run(Arc::clone(&env)).await,
        Exit::Fail(Data(Cell::new(7)))
    );
    // Two complete workflows: two CPU jobs, one blocking job and one child
    // each. The final expected-error operation adds one more CPU job.
    assert_eq!(env.cpu.submitted(), 5);
    assert_eq!(env.blocking.submitted(), 2);
    assert_eq!(env.tasks.submitted(), 2);
    env.tasks.finish();
    env.cpu.finish();
    env.blocking.finish();
    Ok(())
}
