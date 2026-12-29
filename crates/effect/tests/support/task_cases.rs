#[path = "scope_memory.rs"]
/// Caller-selected backing shared by task and scope lifecycle scenarios.
pub mod scope_memory;
use fx::{
    BlockingExecutor, Cancellation, CpuExecutor, Defect, Effect, Exit, HasCancellation,
    HasTaskSpawner, ScheduledJob, ScheduledTask, TaskSpawner,
};
use fx::{effect, effect_map, effect_scope, effect_sync, effect_try_sync};
use std::cell::Cell;
use std::sync::{Arc, Mutex};

/// External conformance fixture: each finite child gets its own independent OS
/// worker. This is test machinery, not an unbounded production pool/default.
#[derive(Default)]
pub struct Threads {
    workers: Mutex<Vec<std::thread::JoinHandle<()>>>,
}

impl TaskSpawner for Threads {
    fn spawn(&self, task: ScheduledTask) -> Result<(), Defect> {
        let worker = std::thread::Builder::new()
            .spawn(move || futures_executor::block_on(task))
            .map_err(|error| Defect::new(error.to_string()))?;
        self.workers
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .push(worker);
        Ok(())
    }
}

impl Threads {
    fn submit_job(&self, job: ScheduledJob) -> Result<(), Defect> {
        let worker = std::thread::Builder::new()
            .spawn(move || assert!(job.run().is_ok()))
            .map_err(|error| Defect::new(error.to_string()))?;
        self.workers
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .push(worker);
        Ok(())
    }
}
impl CpuExecutor for Threads {
    fn submit(&self, job: ScheduledJob) -> Result<(), Defect> {
        self.submit_job(job)
    }
}
impl BlockingExecutor for Threads {
    fn submit(&self, job: ScheduledJob) -> Result<(), Defect> {
        self.submit_job(job)
    }
}

impl Threads {
    /// Count native worker handles accepted by this fixture provider.
    pub fn submitted(&self) -> usize {
        self.workers
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .len()
    }

    /// Count accepted workers whose native threads have finished.
    pub fn settled(&self) -> usize {
        self.workers
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .iter()
            .filter(|worker| worker.is_finished())
            .count()
    }

    /// Join all accepted worker threads and assert panic containment.
    ///
    /// # Panics
    ///
    /// Panics if a fixture worker thread panicked and escaped task panic capture.
    pub fn finish(&self) {
        let workers = std::mem::take(
            &mut *self
                .workers
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner),
        );
        for worker in workers {
            assert!(
                worker.join().is_ok(),
                "fixture worker escaped task panic capture"
            );
        }
    }
}

/// Fixture capabilities combining an independent task provider and cancellation token.
pub struct Environment {
    /// Independent task provider selected for this scenario.
    pub tasks: Threads,
    /// Cancellation token retained by this fixture environment.
    pub cancellation: Cancellation,
}
impl Environment {
    /// Create independent task and cancellation capabilities for a fresh fixture run.
    ///
    /// # Errors
    ///
    /// Returns a [`fx::memory::MemoryError`] if cancellation backing cannot be allocated.
    pub fn try_default() -> Result<Self, fx::memory::MemoryError> {
        Ok(Self {
            tasks: Threads::default(),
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
impl HasCancellation for Environment {
    fn cancellation(&self) -> &Cancellation {
        &self.cancellation
    }
}

/// Neither Clone nor Sync: these bounds must not be smuggled into observations.
#[derive(Debug, PartialEq, Eq)]
pub struct Payload(pub Cell<Marker>);
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
/// Distinguish successful, expected-error, and capacity-refusal fixture payloads.
pub enum Marker {
    /// Payload marking a successful task result.
    Value,
    /// Payload marking the expected domain error.
    Error,
    /// Payload retaining a physical storage refusal.
    Capacity(fx::memory::MemoryError),
}

#[allow(
    dead_code,
    reason = "standalone consumers supply their selected process backing"
)]
/// Run shared task scenarios using locally prepared scope backing.
///
/// # Errors
///
/// Returns a [`fx::memory::MemoryError`] if fixture memory or frames cannot be allocated.
pub async fn task_cases() -> Result<(), fx::memory::MemoryError> {
    exercise(scope_memory::ScopeMemory::prepare_parallel(8, 4)?).await?;
    Ok(())
}

#[allow(
    dead_code,
    reason = "the corresponding integration test uses its own fixture backing"
)]
/// Run shared task scenarios using the supplied process backing.
///
/// # Errors
///
/// Returns a [`fx::memory::MemoryError`] if fixture memory or frames cannot be allocated.
pub async fn task_cases_in(
    backing: &'static fx::memory::RegionAllocator<'static>,
) -> Result<(), fx::memory::MemoryError> {
    exercise(scope_memory::ScopeMemory::prepare_in(8, 4, true, backing)?).await?;
    Ok(())
}

async fn exercise(
    scope_memory: scope_memory::ScopeMemory<Payload>,
) -> Result<(), fx::memory::MemoryError> {
    let scope_storage =
        scope_memory.construction(|error| Payload(Cell::new(Marker::Capacity(error))))?;
    let env = Arc::new(Environment::try_default()?);
    let owned: Effect<Payload, Payload, Environment> = effect_scope! {storage:&scope_storage,execution:&scope_memory.execution,
    body: |scope| {
            effect! {
     bind;
     program: scope
                .fork(effect_sync! { body: || Payload(Cell::new(Marker::Value)), }),
     body: |fiber| fiber.join(),
     }
        },
    };
    for _ in 0..2 {
        // Two executions verify fresh outcomes, not copies of a stored payload.
        assert_eq!(
            owned
                .run_with_frames(Arc::clone(&env), scope_memory.frames.try_clone()?)
                .await,
            Exit::Success(Payload(Cell::new(Marker::Value)))
        );
    }
    let shared: Effect<(), Payload, Environment> = effect_scope! {storage:&scope_storage,execution:&scope_memory.execution,
    body: |scope| {
            effect! {
     bind;
     program: scope
                .fork({ let __dsl_program: Effect < () , Payload , Environment > = effect_try_sync! { body: { let __dsl_error = || {
                    Payload(Cell::new(Marker::Error))
                }; move || Err(__dsl_error()) }, on_error: ::core::convert::identity, }; __dsl_program }),
     body: |fiber| match fiber.try_clone() {
                    Ok(repeated) => effect! {
                        bind;
                        program: fiber.await_exit_shared(),
                        body: move |first| {
                            effect_map! { program: repeated.await_exit_shared(), map: move |second| {
                                let first_address = first.with(|exit| match exit {
                                    Exit::Fail(error) => Some(std::ptr::from_ref(error)),
                                    Exit::Success(())
                                    | Exit::Die(_)
                                    | Exit::Interrupted
                                    | Exit::FinalizationFailed(_) => None,
                                });
                                let second_address = second.with(|exit| match exit {
                                    Exit::Fail(error) => Some(std::ptr::from_ref(error)),
                                    Exit::Success(())
                                    | Exit::Die(_)
                                    | Exit::Interrupted
                                    | Exit::FinalizationFailed(_) => None,
                                });
                                assert!(matches!(first_address, Ok(Some(_))));
                                assert_eq!(first_address, second_address);
                            }, }
                        },
                    },
                    Err(error) => effect_try_sync! {
                        body: {
                            let __dsl_error = move || Payload(Cell::new(Marker::Capacity(error)));
                            move || Err(__dsl_error())
                        },
                        on_error: ::core::convert::identity,
                    },
                },
     }
        },
    };
    // Observed expected failure is handled here, not reported again at close.
    assert_eq!(
        shared
            .run_with_frames(Arc::clone(&env), scope_memory.frames.try_clone()?)
            .await,
        Exit::Success(())
    );
    // Two owned runs and one shared workflow each submit exactly one child.
    assert_eq!(env.tasks.submitted(), 3);
    env.tasks.finish();
    assert_eq!(env.tasks.settled(), 0); // The explicit drain retains no worker handles.
    Ok(())
}
