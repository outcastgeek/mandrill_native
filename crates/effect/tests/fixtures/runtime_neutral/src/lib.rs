#[cfg(test)]
#[path = "../../../support/portable_cases.rs"]
/// Portable workflows reused without a runtime-specific effect adapter.
mod portable;

#[cfg(test)]
#[path = "../../../support/task_cases.rs"]
/// Independent task-provider cases and their thread-backed fixture.
mod tasks;

#[cfg(test)]
#[path = "../../../support/parallel_cases.rs"]
/// Parallel operations checked with regional execution storage.
mod parallel;

#[cfg(test)]
#[path = "../../../support/synchronization_cases.rs"]
/// Synchronization cases using owned state and shared outcomes.
mod synchronization;

#[cfg(test)]
#[path = "../../../support/queue_cases.rs"]
/// Queue rendezvous and buffered drain cases.
mod queue;

#[cfg(test)]
#[path = "../../../support/job_cases.rs"]
/// Composition cases for CPU, blocking, and async jobs.
mod jobs;

#[test]
/// Checks that the standalone provider moves non-cloneable task outcomes.
fn external_task_provider_owns_non_clone_outcomes() -> Result<(), Box<dyn std::error::Error>> {
    futures_executor::block_on(tasks::task_cases_in(process_backing()))?;
    Ok(())
}

#[test]
/// Checks the shared workflows on an independent executor and confirms the run future is sendable.
fn same_workflows_on_independent_executor() -> Result<(), fx::memory::MemoryError> {
    portable::assert_send_future(portable::workflow().run(std::sync::Arc::new(
        portable::Environment {
            offset: 1,
            ..portable::Environment::try_default()?
        },
    )));
    futures_executor::block_on(portable::portable_cases(process_backing()))?;
    Ok(())
}

#[test]
/// Checks that parallel composition shares inputs and transfers owned outcomes.
fn parallel_operations_share_inputs_and_move_outcomes() -> Result<(), Box<dyn std::error::Error>> {
    futures_executor::block_on(parallel::parallel_cases_in(process_backing()))?;
    Ok(())
}

#[test]
/// Checks shared observations of synchronization state whose payloads need no clone.
fn synchronization_uses_non_clone_state_and_shared_outcomes() -> Result<(), Box<dyn std::error::Error>> {
    futures_executor::block_on(synchronization::synchronization_cases_in(process_backing()))?;
    Ok(())
}

#[test]
/// Checks owned messages move through both scoped rendezvous and drain.
fn queues_move_payloads_through_scoped_rendezvous_and_buffer_drain() -> Result<(), Box<dyn std::error::Error>> {
    futures_executor::block_on(queue::queue_cases_in(process_backing()))?;
    Ok(())
}

#[test]
/// Exercises all three job capabilities through a single standalone environment.
fn cpu_blocking_and_async_operations_share_one_environment() -> Result<(), Box<dyn std::error::Error>> {
    futures_executor::block_on(jobs::job_cases_in(process_backing()))?;
    Ok(())
}

#[cfg(test)]
#[path = "../../shared/reference_update.rs"]
/// Shared schema and dependency-cache caller used by multiple consumer fixtures.
mod reference_update;
#[test]
/// Runs the shared reference-update caller on the standalone environment.
fn reference_update_with_renamed_dependency() {
    /// Supplies the shared scenario's clock and task capabilities.
    struct Env {
        /// Independent thread-backed task provider.
        tasks: tasks::Threads,
        /// Controlled clock for the scenario's time-dependent operations.
        clock: fx::TestClock,
    }
    impl fx::HasTaskSpawner for Env {
        /// Uses the independent test task provider.
        type Tasks = tasks::Threads;
        /// Returns the provider whose workers the fixture joins.
        fn task_spawner(&self) -> &Self::Tasks {
            &self.tasks
        }
    }
    impl fx::HasClock for Env {
        /// Uses the deterministic fixture clock.
        type Clock = fx::TestClock;
        /// Returns the clock retained by this environment.
        fn clock(&self) -> &Self::Clock {
            &self.clock
        }
    }
    let env = std::sync::Arc::new(Env {
        tasks: tasks::Threads::default(),
        clock: fx::TestClock::default(),
    });
    let outcome =
        futures_executor::block_on(reference_update::exercise(std::sync::Arc::clone(&env), process_backing()));
    env.tasks.finish();
    assert!(outcome.is_ok(), "{outcome:?}");
}

/// Shared composition scenario consumes the renamed dependency and independent providers.
#[cfg(test)]
#[path = "../../shared/macro_composition.rs"]
mod composition;

/// Run the same macros with independent async, CPU and blocking thread providers.
#[test]
fn macro_composition() {
    /// One explicit environment selects all fixture runtime capabilities.
    struct Env {
        /// Existing thread provider, shared as the async/CPU/blocking authority.
        tasks: tasks::Threads,
        /// Existing controllable monotonic clock.
        clock: fx::TestClock,
    }
    impl fx::HasTaskSpawner for Env {
        /// Existing independent task provider type.
        type Tasks = tasks::Threads;
        /// Borrow the same selected provider.
        fn task_spawner(&self) -> &Self::Tasks {
            &self.tasks
        }
    }
    impl fx::HasCpuExecutor for Env {
        /// Existing independent job provider type.
        type Executor = tasks::Threads;
        /// Borrow the same selected provider.
        fn cpu_executor(&self) -> &Self::Executor {
            &self.tasks
        }
    }
    impl fx::HasBlockingExecutor for Env {
        /// Existing independent blocking job provider type.
        type Executor = tasks::Threads;
        /// Borrow the same selected provider.
        fn blocking_executor(&self) -> &Self::Executor {
            &self.tasks
        }
    }
    impl fx::HasClock for Env {
        /// Existing test clock type.
        type Clock = fx::TestClock;
        /// Borrow the explicit clock capability.
        fn clock(&self) -> &Self::Clock {
            &self.clock
        }
    }
    let env = std::sync::Arc::new(Env {
        tasks: tasks::Threads::default(),
        clock: fx::TestClock::default(),
    });
    let outcome = futures_executor::block_on(composition::exercise(std::sync::Arc::clone(&env), process_backing()));
    env.tasks.finish();
    assert!(outcome.is_ok(), "{outcome:?}");
}

#[cfg(test)]
#[global_allocator]
/// Provides the process root for concurrently running scope fixtures.
static PROCESS_ALLOCATOR: fx::memory::ProgramAllocator =
    // Libtest can run six 32 MiB scope plans concurrently.
    fx::memory::ProgramAllocator::with_process_root(fx::memory::Bytes::new(256 * 1024 * 1024));

#[cfg(test)]
/// Gets the active region used to prepare each scenario's memory.
fn process_backing() -> &'static fx::memory::RegionAllocator<'static> {
    PROCESS_ALLOCATOR.active_region_allocator().expect("libtest process memory")
}
