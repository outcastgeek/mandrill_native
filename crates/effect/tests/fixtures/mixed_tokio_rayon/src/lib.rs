extern crate effect as fx;
/// Shared composition scenario used unchanged by both provider consumers.
#[cfg(test)]
#[path = "../../shared/macro_composition.rs"]
mod composition;
#[cfg(test)]
#[path = "../../../support/drive.rs"]
/// Minimal standalone future driver shared with the consumer fixtures.
mod drive;
#[cfg(test)]
#[path = "../../../support/scope_memory.rs"]
/// Prepared scoped execution selected for mixed-provider operations.
mod scope_memory;
#[cfg(test)]
#[path = "../../shared/reference_update.rs"]
/// Shared schema and cache scenario run through this provider combination.
mod reference_update;
#[cfg(test)]
/// Integration cases combining native runtime, Tokio, and Rayon capabilities.
mod tests {
    use futures_util::poll;

    use super::drive;
    use effect::*;
    use effect_rayon::RayonCpu;
    use effect_tokio::{TokioBlocking, TokioClock, TokioTasks};
    use std::num::NonZeroUsize;
    use std::sync::{
        Arc, Condvar, Mutex,
        atomic::{AtomicUsize, Ordering},
    };
    use std::time::Duration;

    #[derive(Clone)]
    /// Environment composing Tokio tasks, blocking work, time, and Rayon CPU execution.
    struct Env {
        /// Bounded Tokio task adapter.
        tasks: TokioTasks,
        /// Bounded Rayon adapter used for CPU work.
        cpu: RayonCpu,
        /// Tokio blocking adapter using the fixture runtime.
        blocking: TokioBlocking,
        /// Clock driven by the same Tokio runtime.
        clock: TokioClock,
        /// Cancellation token observed by each effect run.
        cancel: Cancellation,
    }
    impl HasTaskSpawner for Env {
        /// Uses the Tokio adapter for asynchronous task admission.
        type Tasks = TokioTasks;
        /// Returns the task adapter owned by this environment.
        fn task_spawner(&self) -> &TokioTasks {
            &self.tasks
        }
    }
    impl HasCpuExecutor for Env {
        /// Uses the Rayon adapter for CPU execution.
        type Executor = RayonCpu;
        /// Returns the CPU adapter owned by this environment.
        fn cpu_executor(&self) -> &RayonCpu {
            &self.cpu
        }
    }
    impl HasBlockingExecutor for Env {
        /// Uses the Tokio blocking adapter for blocking callbacks.
        type Executor = TokioBlocking;
        /// Returns the blocking adapter owned by this environment.
        fn blocking_executor(&self) -> &TokioBlocking {
            &self.blocking
        }
    }
    impl HasClock for Env {
        /// Uses the Tokio timer adapter for time-dependent operations.
        type Clock = TokioClock;
        /// Returns the clock tied to the fixture runtime.
        fn clock(&self) -> &TokioClock {
            &self.clock
        }
    }
    impl HasCancellation for Env {
        /// Returns the token observed by cancellable effects.
        fn cancellation(&self) -> &Cancellation {
            &self.cancel
        }
    }
    /// Makes a nonzero capacity from a fixture size.
    fn nz(value: usize) -> NonZeroUsize {
        assert!(value > 0, "positive fixture capacity");
        NonZeroUsize::MIN.saturating_add(value - 1)
    }
    /// Creates the diagnostic stream used by the vendor adapters.
    fn diagnostics() -> Diagnostics {
        Diagnostics::new(
            DiagnosticCapacity::Unbounded,
            DiagnosticOverflow::DiscardNewest,
        )
    }
    /// Prepares a Tokio host and a separately bounded Rayon pool with the requested worker count.
    fn fixture(
        cpu_workers: usize,
        cpu_capacity: usize,
    ) -> Result<(Arc<tokio::runtime::Runtime>, Arc<Env>), String> {
        let runtime = Arc::new(
            tokio::runtime::Builder::new_multi_thread()
                .worker_threads(2)
                .max_blocking_threads(2)
                .enable_all()
                .build()
                .map_err(|error| format!("fixture runtime: {error}"))?,
        );
        let pool = Arc::new(
            rayon::ThreadPoolBuilder::new()
                .num_threads(cpu_workers)
                .build()
                .map_err(|error| format!("fixture pool: {error}"))?,
        );
        let env = Arc::new(Env {
            tasks: TokioTasks::new(Arc::clone(&runtime), AdmissionCapacity::Bounded(nz(8)))
                .map_err(|error| format!("independent task provider: {error:?}"))?,
            cpu: RayonCpu::new(
                pool,
                AdmissionCapacity::Bounded(nz(cpu_capacity)),
                diagnostics(),
            ),
            blocking: TokioBlocking::new(
                Arc::clone(&runtime),
                AdmissionCapacity::Bounded(nz(2)),
                diagnostics(),
            ),
            clock: TokioClock::new(Arc::clone(&runtime)),
            cancel: Cancellation::try_new().map_err(|error| error.to_string())?,
        });
        Ok((runtime, env))
    }
    #[test]
    /// Runs the shared schema and reference-cache path on the mixed environment.
    fn reference_update_paths() -> Result<(), String> {
        let (runtime, env) = fixture(2, 4)?;
        let outcome = runtime.block_on(super::reference_update::exercise(env, super::process_backing()));
        assert!(outcome.is_ok(), "{outcome:?}");
        Ok(())
    }
    /// Execute the shared macro scenario with Tokio async/blocking and Rayon CPU providers.
    #[test]
    fn macro_composition() -> Result<(), String> {
        let (runtime, env) = fixture(2, 4)?;
        let outcome = runtime.block_on(super::composition::exercise(env, super::process_backing()));
        assert!(outcome.is_ok(), "{outcome:?}");
        Ok(())
    }
    #[derive(Default)]
    /// Native-thread barrier used to hold admitted work during cancellation tests.
    struct Gate {
        /// Counts jobs that reached the barrier.
        entered: AtomicUsize,
        /// Controls when waiting jobs may continue.
        open: Mutex<bool>,
        /// Wakes jobs after the barrier opens.
        changed: Condvar,
    }
    impl Gate {
        /// Records entry and waits until the fixture releases the blocked callback.
        fn wait(&self) {
            self.entered.fetch_add(1, Ordering::SeqCst);
            let guard = self.open.lock();
            assert!(guard.is_ok(), "gate lock poisoned");
            let mut open = guard.unwrap_or_else(std::sync::PoisonError::into_inner);
            while !*open {
                let guard = self.changed.wait(open);
                assert!(guard.is_ok(), "gate wait poisoned");
                open = guard.unwrap_or_else(std::sync::PoisonError::into_inner);
            }
        }
        /// Opens the barrier and wakes its blocked callbacks.
        fn release(&self) {
            let guard = self.open.lock();
            assert!(guard.is_ok(), "gate lock poisoned");
            *guard.unwrap_or_else(std::sync::PoisonError::into_inner) = true;
            self.changed.notify_all();
        }
    }
    #[test]
    /// Checks that async, CPU, and blocking branches resume across providers with a local CPU pool override.
    fn async_cpu_mixed_branches_and_blocking_resume_with_subtree_pool_override()
    -> Result<(), String> {
        let (runtime, env) = fixture(2, 4)?;
        let memory = super::scope_memory::ScopeMemory::<()>::prepare_in(3, 4, true, super::process_backing())
            .map_err(|error| error.to_string())?;
        let construction = memory.construction(|_| ()).map_err(|error| error.to_string())?;
        let sleep = effect! { sleep; storage: &construction, duration: Duration::ZERO, };
        let entered = Arc::new(tokio::sync::Semaphore::new(0));
        let gate = Arc::new(Gate::default());
        let ready = Arc::clone(&entered);
        let work = Arc::clone(&gate);
        let cpu: Effect<usize, (), Env> = effect_cpu! { body: move |_| {
            ready.add_permits(1);
            work.wait();
            rayon::current_num_threads()
        }, };
        let progress = Arc::new(AtomicUsize::new(0));
        let progressed = Arc::clone(&progress);
        let signal = Arc::clone(&gate);
        let io = effect! {
 bind;
 program: effect_future! { body: move |_| {
            let entered = Arc::clone(&entered);
            let signal = Arc::clone(&signal);
            let progressed = Arc::clone(&progressed);
            async move {
                let permits = entered
                    .acquire_many(2)
                    .await
                    .map_err(|error| Defect::new(format!("workers admitted: {error}")))?;
                permits.forget();
                progressed.fetch_add(1, Ordering::SeqCst);
                signal.release();
                Ok::<usize, Defect>(10usize)
            }
        }, },
 body: |result| match result {
            Ok(value) => effect_sync! { once; body: move || value, },
            Err(defect) => effect_die! { defect: defect, },
        },
 };
        let alternate = RayonCpu::new(
            Arc::new(
                rayon::ThreadPoolBuilder::new()
                    .num_threads(3)
                    .build()
                    .map_err(|error| format!("alternate pool: {error}"))?,
            ),
            AdmissionCapacity::Bounded(nz(2)),
            diagnostics(),
        );
        let projected = effect_provide_some! { program: { let __dsl_program: Effect < usize , () , Env > = effect_cpu! { body: |_| rayon::current_num_threads(), }; __dsl_program }, project: move |root: &Env| Env {
                cpu: alternate.clone(),
                ..root.clone()
            }, };
        let program: Effect<usize, (), Env> = effect_scope! {
storage: &construction, execution: &memory.execution,
body: move |scope| {
            let cpu = cpu.clone();
            let io = io.clone();
            let projected = projected.clone();
            let sleep = sleep.clone();
            effect! {
              let scope=scope.clone(); let cpu=cpu.clone(); let io=io.clone(); let projected=projected.clone();
              let sleep = sleep.clone();
              sleep.clone()?;
              let a=scope.fork(cpu.clone())?;
              let b=scope.fork(cpu.clone())?;
              let c=scope.fork(io)?;
              let left=a.join()?; let right=b.join()?; let io=c.join()?;
              assert_eq!((left,right),(2,2));
              let override_workers=projected?; assert_eq!(override_workers,3);
              let root_workers=effect_cpu! { body: |_| rayon::current_num_threads(), }?; assert_eq!(root_workers,2);
              let result=effect_blocking! { once; body: move |_| left+right+io, }?;
              sleep.clone()?;
              result
            }
        },
};
        let frames = memory.frames.try_clone().map_err(|error| error.to_string())?;
        let outcome = runtime
            .block_on(async {
                tokio::time::timeout(Duration::from_secs(10), program.run_with_frames(Arc::clone(&env), frames)).await
            })
            .map_err(|error| format!("mixed workflow settles: {error}"))?;
        assert_eq!(outcome, Exit::Success(14));
        assert_eq!(gate.entered.load(Ordering::SeqCst), 2);
        assert_eq!(progress.load(Ordering::SeqCst), 1);
        runtime.block_on(async {
            env.tasks.stop().wait().await.expect("provider drains");
            env.cpu.stop().wait().await.expect("provider drains");
            env.blocking.stop().wait().await.expect("provider drains");
        });
        Ok(())
    }
    #[test]
    /// Checks bounded Rayon admission, queued and running cancellation, and joining on shutdown.
    fn bounded_cpu_admission_queued_running_cancellation_and_shutdown_join() -> Result<(), String> {
        let (runtime, env) = fixture(1, 2)?;
        let gate = Arc::new(Gate::default());
        let running = Arc::clone(&gate);
        let first: Effect<(), (), Env> = effect_cpu! { once; body: move |_| running.wait(), };
        let mut first = Box::pin(first.run_cancellable(Arc::clone(&env)));
        drive::until(first.as_mut(), || gate.entered.load(Ordering::SeqCst) == 1);
        let second_env = Arc::new(Env {
            cancel: Cancellation::try_new().map_err(|error| error.to_string())?,
            ..env.as_ref().clone()
        });
        let called = Arc::new(AtomicUsize::new(0));
        let executed = Arc::clone(&called);
        let second: Effect<(), (), Env> = effect_cpu! { once; body: move |_| {
            executed.fetch_add(1, Ordering::SeqCst);
        }, };
        let mut second = Box::pin(second.run_cancellable(Arc::clone(&second_env)));
        drive::until(second.as_mut(), || env.cpu.active() == 2);
        let rejected: Effect<(), (), Env> = effect_cpu! { body: |_| (), };
        assert!(
            matches!(futures_executor::block_on(rejected.run(Arc::clone(&env))),Exit::Die(defect) if defect.kind()==DefectKind::Library(LibraryDefect::ProviderCapacityFull))
        );
        assert!(env.cancel.request());
        assert!(second_env.cancel.request());
        let mut drain = Box::pin(env.cpu.stop().wait());
        futures_executor::block_on(async {
            assert!(poll!(drain.as_mut()).is_pending());
        });
        gate.release();
        assert_eq!(futures_executor::block_on(first), Exit::Interrupted);
        assert_eq!(futures_executor::block_on(second), Exit::Interrupted);
        futures_executor::block_on(drain).map_err(|error| error.to_string())?;
        assert_eq!(called.load(Ordering::SeqCst), 0);
        assert_eq!(env.cpu.active(), 0);
        assert!(
            matches!(futures_executor::block_on(rejected.run(env)),Exit::Die(defect) if defect.kind()==DefectKind::Library(LibraryDefect::ProviderClosed))
        );
        drop(runtime);
        Ok(())
    }
    #[test]
    /// Checks Tokio worker independence and that native cancellation preserves cleanup outcomes.
    fn adapters_validate_independence_and_native_requests_preserve_cleanup() -> Result<(), String> {
        let single = Arc::new(
            tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .build()
                .map_err(|error| format!("single runtime: {error}"))?,
        );
        assert!(
            matches!(TokioTasks::new(single,AdmissionCapacity::Unbounded),Err(defect) if defect.kind()==DefectKind::Library(LibraryDefect::ProviderWorkersInsufficient))
        );
        let native = native_async_runtime::Cancellation::try_new().map_err(|error| error.to_string())?;
        let cancel = Cancellation::try_new().map_err(|error| error.to_string())?;
        assert!(native.request());
        let expected: Exit<(), usize> = Exit::FinalizationFailed(Finalization {
            primary: PrimaryOutcome::WasInterrupted,
            first: CleanupFailure::ReleaseFailure(7),
            rest: [CleanupFailure::ReleaseInterrupted].into_iter().collect(),
        });
        let outcome = futures_executor::block_on(effect_native_runtime::linked(
            Arc::clone(&native),
            cancel.clone(),
            async { expected },
        ));
        assert!(cancel.is_requested());
        let total = effect_native_runtime::complete(
            outcome,
            |()| 0,
            |_| 0,
            |_| 0,
            || 0,
            |details| {
                assert_eq!(details.first, CleanupFailure::ReleaseFailure(7));
                details.rest.len()
            },
        );
        assert_eq!(total, 1);
        let owner = native_async_runtime::RuntimeOwner::new(2, 4)
            .map_err(|error| format!("native owner: {error:?}"))?;
        let tasks = effect_native_runtime::NativeTasks::new(owner.handle(), diagnostics())
            .map_err(|error| format!("native adapter: {error:?}"))?;
        /// Environment exposing only the native task capability.
        struct NativeEnv(/** Task adapter tied to the explicitly owned native runtime. */ effect_native_runtime::NativeTasks);
        impl HasTaskSpawner for NativeEnv {
            /// Uses the prepared native task adapter.
            type Tasks = effect_native_runtime::NativeTasks;
            /// Returns the native adapter associated with this fixture.
            fn task_spawner(&self) -> &Self::Tasks {
                &self.0
            }
        }
        let memory = super::scope_memory::ScopeMemory::<()>::prepare_in(1, 4, true, super::process_backing())
            .map_err(|error| error.to_string())?;
        let storage = memory.construction(|_| ()).map_err(|error| error.to_string())?;
        let program: Effect<usize, (), NativeEnv> = effect_scope! {
storage: &storage, execution: &memory.execution,
body: |scope| {
            effect! {
 bind;
 program: scope
                .fork(effect_sync! { body: || 7, }),
 body: |fiber| fiber.join(),
 }
        },
};
        assert_eq!(
            owner.block_on_sync(program.run_with_frames(Arc::new(NativeEnv(tasks)), memory.frames.try_clone()
                .map_err(|error| error.to_string())?)),
            Exit::Success(7)
        );
        owner.block_on_sync(owner.stop().wait());
        Ok(())
    }
    #[test]
    /// Checks bounded work returns in input order and reused admission returns to idle.
    fn bounded_load_preserves_order_and_single_admission_reuse_has_no_retained_work()
    -> Result<(), String> {
        let (runtime, env) = fixture(2, 4)?;
        let memory = super::scope_memory::ScopeMemory::<()>::prepare_in(4, 8, true, super::process_backing())
            .map_err(|error| error.to_string())?;
        let construction = memory.construction(|error| panic!("bounded load storage refused: {error:?}"))
            .map_err(|error| error.to_string())?;
        let sleep = effect! { sleep; storage: &construction, duration: Duration::ZERO, };
        let item_storage = construction.try_clone().map_err(|error| error.to_string())?;
        let program: Effect<Vec<usize>, (), Env> = effect_for_each_concurrent! {
            storage: &construction, execution: &memory.execution, concurrency: nz(4),
            values: (0usize..256).collect::<Vec<_>>(), body: move |index: &usize| {
                let index = *index;
                let sleep = sleep.clone();
                let cpu = effect_try_cpu! {
                    once; storage: &item_storage,
                    body: move |_| Ok(std::hint::black_box(index).wrapping_add(1)),
                };
                effect! {
                    storage: &item_storage;
                    let sleep = sleep.clone();
                    let cpu = cpu.clone();
                    sleep.clone()?;
                    let value = cpu?;
                    sleep.clone()?;
                    value
                }
            },
        };
        let frames = memory.frames.try_clone().map_err(|error| error.to_string())?;
        let outcome = runtime
            .block_on(async {
                tokio::time::timeout(Duration::from_secs(10), program.run_with_frames(Arc::clone(&env), frames)).await
            })
            .map_err(|error| format!("bounded load settles: {error}"))?;
        assert_eq!(outcome, Exit::Success((1..=256).collect()));
        runtime.block_on(async {
            env.tasks.stop().wait().await.expect("provider drains");
            env.cpu.stop().wait().await.expect("provider drains");
            env.blocking.stop().wait().await.expect("provider drains");
        });
        assert_eq!(env.tasks.active(), 0);
        assert_eq!(env.cpu.active(), 0);
        assert_eq!(env.blocking.active(), 0);
        let tasks = TokioTasks::new(
            Arc::clone(&runtime),
            AdmissionCapacity::Bounded(NonZeroUsize::MIN),
        )
        .map_err(|error| format!("single admission: {error:?}"))?;
        let env = Arc::new(Env {
            tasks,
            ..env.as_ref().clone()
        });
        drop(program);
        drop((construction, memory));
        let memory = super::scope_memory::ScopeMemory::<()>::prepare_in_with_limits(
            PreparedScopeLimits { finalizers: 1, segments: 1 },
            2,
            super::process_backing(),
        ).map_err(|error| error.to_string())?;
        let construction = memory.construction(|error| panic!("single-admission loop storage refused: {error:?}"))
            .map_err(|error| error.to_string())?;
        let iteration_storage = construction.try_clone().map_err(|error| error.to_string())?;
        let iteration_execution = memory.execution.try_clone().map_err(|error| error.to_string())?;
        let program: Effect<(), (), Env> = effect! {
            storage: &construction;
            scopes: &memory.scopes;
            let iteration_execution = iteration_execution.try_clone().unwrap();
            let iteration_storage = iteration_storage.try_clone().unwrap();
            for index in 0..100 {
                let value = effect_scope! {
                    storage: &iteration_storage, execution: &iteration_execution,
                    body: move |scope| {
                        effect! {
                            bind;
                            program: scope.fork(effect_sync! { body: move || index, }),
                            body: |child| child.join(),
                        }
                    },
                }?;
                assert_eq!(value, index);
            }
        };
        assert_eq!(
            runtime.block_on(program.run_with_frames(Arc::clone(&env), memory.frames.try_clone()
                .map_err(|error| error.to_string())?)),
            Exit::Success(())
        );
        runtime.block_on(env.tasks.stop().wait()).expect("provider drains");
        assert_eq!(env.tasks.active(), 0);
        Ok(())
    }
    #[test]
    /// Checks typed failures, provider panics, and async branch failure keep distinct exits.
    fn vendor_jobs_keep_expected_errors_panics_and_async_branch_failures_distinct()
    -> Result<(), String> {
        let (runtime, env) = fixture(2, 4)?;
        let expected: Effect<usize, usize, Env> = effect_try_cpu! { body: |_| Err(7usize), on_error: |error| error, };
        assert_eq!(
            runtime.block_on(expected.run(Arc::clone(&env))),
            Exit::Fail(7)
        );
        let panic: Effect<usize, usize, Env> =
            effect_cpu! { body: |_| std::panic::resume_unwind(Box::new("intentional worker panic")), };
        assert!(
            matches!(runtime.block_on(panic.run(Arc::clone(&env))),Exit::Die(defect) if defect.kind()==DefectKind::CallbackPanic)
        );
        let branch: Effect<usize, usize, Env> =
            effect_try_future! { body: |_| async { Err::<usize, _>(11usize) }, on_error: |error| error, };
        let memory = super::scope_memory::ScopeMemory::<usize>::prepare_in(4, 4, true, super::process_backing())
            .map_err(|error| error.to_string())?;
        let construction = memory.construction(|_| usize::MAX).map_err(|error| error.to_string())?;
        let program = effect_all_concurrent! { storage: &construction, execution: &memory.execution,
            concurrency: nz(2), items: vec![effect_cpu! { body: |_| 1, }, branch], };
        assert_eq!(
            runtime.block_on(program.run_with_frames(Arc::clone(&env), memory.frames.try_clone()
                .map_err(|error| error.to_string())?)),
            Exit::Fail(11)
        );
        runtime.block_on(async {
            env.tasks.stop().wait().await.expect("provider drains");
            env.cpu.stop().wait().await.expect("provider drains");
            env.blocking.stop().wait().await.expect("provider drains");
        });
        Ok(())
    }
}

#[cfg(test)]
#[global_allocator]
/// Provides a process memory root sized for overlapping scoped tests.
static PROCESS_ALLOCATOR: effect::memory::ProgramAllocator =
    // The five 32 MiB scope plans can overlap under libtest.
    effect::memory::ProgramAllocator::with_process_root(effect::memory::Bytes::new(256 * 1024 * 1024));

#[cfg(test)]
/// Gets the active process region used to prepare scope storage.
fn process_backing() -> &'static effect::memory::RegionAllocator<'static> {
    PROCESS_ALLOCATOR.active_region_allocator().expect("libtest process memory")
}
