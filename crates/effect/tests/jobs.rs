use effect::{
    effect, effect_blocking, effect_cpu, effect_future, effect_provide_some, effect_resource,
    effect_scope, effect_sync, effect_try_blocking, effect_try_cpu,
};
extern crate effect as fx;

use effect::{
    BlockingExecutor, Cancellation, CleanupFailure, CpuExecutor, Defect, DefectKind, Effect, Exit,
    HasBlockingExecutor, HasCancellation, HasCpuExecutor, HasTaskSpawner, LibraryDefect,
    PrimaryOutcome, ScheduledJob, ScheduledTask, TaskSpawner,
};
use futures_executor::block_on;
use std::cell::Cell;
use std::sync::{
    Arc, Condvar, Mutex,
    atomic::{AtomicUsize, Ordering},
};

#[path = "support/drive.rs"]
mod drive;
#[path = "support/job_cases.rs"]
mod portable;
#[path = "support/suspended.rs"]
mod suspension;
#[path = "support/task_cases.rs"]
/// Independent task and worker provider used by native job integration tests.
pub mod tasks;

#[test]
/// Verify external CPU, blocking, and async jobs compose under scoped child ownership.
fn external_cpu_blocking_and_async_workflows_compose_with_scoped_children()
-> Result<(), Box<dyn std::error::Error>> {
    block_on(portable::job_cases())?;
    Ok(())
}

#[derive(Clone, Copy)]
enum Mode {
    Queued,
    Threads,
    Reject,
    Lose,
    Panic,
}
struct Workers {
    mode: Mode,
    queued: Mutex<Vec<ScheduledJob>>,
    threads: Mutex<Vec<std::thread::JoinHandle<()>>>,
}
impl Workers {
    const fn new(mode: Mode) -> Self {
        Self {
            mode,
            queued: Mutex::new(Vec::new()),
            threads: Mutex::new(Vec::new()),
        }
    }

    fn submit_job(&self, job: ScheduledJob) -> Result<(), Defect> {
        match self.mode {
            Mode::Queued => {
                self.queued
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                    .push(job);
                Ok(())
            }
            Mode::Threads => {
                let worker = std::thread::Builder::new()
                    .spawn(move || assert!(job.run().is_ok()))
                    .map_err(|error| Defect::new(error.to_string()))?;
                self.threads
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                    .push(worker);
                Ok(())
            }
            Mode::Reject => {
                drop(job);
                Err(Defect::from(LibraryDefect::JobSubmissionRejected))
            }
            Mode::Lose => {
                drop(job);
                Ok(())
            }
            Mode::Panic => {
                drop(job);
                std::panic::resume_unwind(Box::new("intentional worker admission panic"))
            }
        }
    }

    fn take(&self) -> Result<ScheduledJob, String> {
        let job = self
            .queued
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .pop();
        job.ok_or_else(|| "fixture expected queued work".to_owned())
    }
    fn count(&self) -> usize {
        self.queued
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .len()
    }
    fn finish(&self) {
        let workers = std::mem::take(
            &mut *self
                .threads
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner),
        );
        for worker in workers {
            assert!(worker.join().is_ok());
        }
    }
}
impl CpuExecutor for Workers {
    fn submit(&self, job: ScheduledJob) -> Result<(), Defect> {
        self.submit_job(job)
    }
}
impl BlockingExecutor for Workers {
    fn submit(&self, job: ScheduledJob) -> Result<(), Defect> {
        self.submit_job(job)
    }
}
struct Environment {
    cpu: Arc<Workers>,
    blocking: Arc<Workers>,
    cancellation: Cancellation,
}
impl Environment {
    fn new(mode: Mode) -> Result<Self, effect::memory::MemoryError> {
        Ok(Self {
            cpu: Arc::new(Workers::new(mode)),
            blocking: Arc::new(Workers::new(mode)),
            cancellation: Cancellation::try_new()?,
        })
    }
    fn finish(&self) {
        self.cpu.finish();
        self.blocking.finish();
    }
    fn projection(&self) -> Self {
        Self {
            cpu: Arc::clone(&self.cpu),
            blocking: Arc::clone(&self.blocking),
            cancellation: match self.cancellation.try_clone() {
                Ok(cancellation) => cancellation,
                Err(error) => std::panic::resume_unwind(Box::new(error)),
            },
        }
    }
}
impl HasCpuExecutor for Environment {
    type Executor = Workers;
    fn cpu_executor(&self) -> &Workers {
        &self.cpu
    }
}
impl HasBlockingExecutor for Environment {
    type Executor = Workers;
    fn blocking_executor(&self) -> &Workers {
        &self.blocking
    }
}
impl HasCancellation for Environment {
    fn cancellation(&self) -> &Cancellation {
        &self.cancellation
    }
}
impl TaskSpawner for Workers {
    fn spawn(&self, task: ScheduledTask) -> Result<(), Defect> {
        let worker = std::thread::Builder::new()
            .spawn(move || block_on(task))
            .map_err(|error| Defect::new(error.to_string()))?;
        self.threads
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .push(worker);
        Ok(())
    }
}
impl HasTaskSpawner for Environment {
    type Tasks = Workers;
    fn task_spawner(&self) -> &Workers {
        &self.blocking
    }
}

#[derive(Debug, PartialEq, Eq)]
struct Data(Cell<usize>); // Neither Clone nor Sync.

struct DropCount(Arc<AtomicUsize>);
impl Drop for DropCount {
    fn drop(&mut self) {
        let _ = self.0.fetch_add(1, Ordering::SeqCst);
    }
}
struct Gate(Mutex<bool>, Condvar);
impl Gate {
    const fn new() -> Self {
        Self(Mutex::new(false), Condvar::new())
    }
    fn wait(&self) {
        let mut open = self
            .0
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        while !*open {
            open = self
                .1
                .wait(open)
                .unwrap_or_else(std::sync::PoisonError::into_inner);
        }
        drop(open);
    }
    fn open(&self) {
        *self
            .0
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner) = true;
        self.1.notify_all();
    }
}

#[test]
/// Verify CPU and blocking jobs transfer fresh non-`Clone`, non-`Sync` results from independent workers.
fn cpu_and_blocking_move_fresh_non_clone_non_sync_results_on_independent_workers()
-> Result<(), String> {
    let env = Arc::new(Environment::new(Mode::Threads).map_err(|error| error.to_string())?);
    let caller = std::thread::current().id();
    let program: Effect<Data, Data, Environment> = effect! {
        let data = effect_cpu! { body: move |_| {
            assert_ne!(std::thread::current().id(), caller);
            Data(Cell::new(7))
        }, }?;
        effect_blocking! { once; body: move |_| Data(Cell::new(data.0.get() * 2)), }?
    };
    for _ in 0..2 {
        assert_eq!(
            block_on(program.run(Arc::clone(&env))),
            Exit::Success(Data(Cell::new(14)))
        );
    }
    env.finish();
    Ok(())
}

#[test]
/// Verify job admission resolves the current CPU and blocking providers independently and lazily.
fn admission_resolves_the_current_cpu_and_blocking_capabilities_separately_and_lazily()
-> Result<(), String> {
    let env = Arc::new(Environment::new(Mode::Queued).map_err(|error| error.to_string())?);
    let cpu: Effect<Data, Data, Environment> = effect_cpu! { body: |_| Data(Cell::new(1)), };
    let blocking: Effect<Data, Data, Environment> =
        effect_blocking! { body: |_| Data(Cell::new(2)), };
    assert_eq!(env.cpu.count(), 0);
    assert_eq!(env.blocking.count(), 0);
    let mut first = Box::pin(cpu.run(Arc::clone(&env)));
    let mut second = Box::pin(blocking.run(Arc::clone(&env)));
    suspension::suspended(first.as_mut());
    suspension::suspended(second.as_mut());
    assert_eq!(env.cpu.count(), 1);
    assert_eq!(env.blocking.count(), 1);
    let mut job = env.cpu.take()?;
    assert!(!job.is_cancelled()); // The pending future still owns admission.
    if job.cancel_before_start().is_some() {
        return Err("pending future no longer owns admission".to_owned());
    }
    assert!(job.run().is_ok());
    assert!(env.blocking.take()?.run().is_ok());
    assert_eq!(block_on(first), Exit::Success(Data(Cell::new(1))));
    assert_eq!(block_on(second), Exit::Success(Data(Cell::new(2))));
    Ok(())
}

#[test]
/// Verify owned callbacks move inputs once and precancellation preserves unclaimed captures.
fn owned_callbacks_consume_input_without_clone_or_sync_and_precancellation_retains_them()
-> Result<(), Box<dyn std::error::Error>> {
    let env = Arc::new(Environment::new(Mode::Threads)?);
    let _ = env.cancellation.request();
    let input = Data(Cell::new(3));
    let program: Effect<Data, Data, Environment> = effect_cpu! { once; body: move |_| input, };
    assert_eq!(block_on(program.run_cancellable(env)), Exit::Interrupted);
    let fresh = Arc::new(Environment::new(Mode::Threads)?);
    assert_eq!(
        block_on(program.run(Arc::clone(&fresh))),
        Exit::Success(Data(Cell::new(3)))
    );
    assert_eq!(
        block_on(program.run(Arc::clone(&fresh))),
        Exit::Die(Defect::from(LibraryDefect::JobCallbackConsumed))
    );
    fresh.finish();
    Ok(())
}

#[test]
/// Verify domain errors and their owned mapping execute on the selected job worker.
fn expected_errors_and_owned_error_mapping_move_on_the_selected_worker()
-> Result<(), Box<dyn std::error::Error>> {
    let env = Arc::new(Environment::new(Mode::Threads)?);
    let caller = std::thread::current().id();
    let cpu: Effect<Data, Data, Environment> = effect_try_cpu! { body: |_| Err(Data(Cell::new(5))), on_error: move |error: Data| {
        assert_ne!(std::thread::current().id(), caller);
        error
    }, };
    assert_eq!(
        block_on(cpu.run(Arc::clone(&env))),
        Exit::Fail(Data(Cell::new(5)))
    );
    assert_eq!(
        block_on(cpu.run(Arc::clone(&env))),
        Exit::Fail(Data(Cell::new(5)))
    );
    let input = Data(Cell::new(9));
    let extra = Cell::new(1); // Non-Sync capture in a single-use mapper.
    let blocking: Effect<Data, Data, Environment> = effect_try_blocking! { once; body: move |_| Err(input), on_error: move |error: Data| Data(Cell::new(error.0.get() + extra.get())), };
    assert_eq!(
        block_on(blocking.run(Arc::clone(&env))),
        Exit::Fail(Data(Cell::new(10)))
    );
    let other: Effect<Data, Data, Environment> =
        effect_try_blocking! { body: |_| Err(Data(Cell::new(6))), on_error: |error| error, };
    assert_eq!(
        block_on(other.run(Arc::clone(&env))),
        Exit::Fail(Data(Cell::new(6)))
    );
    let last: Effect<Data, Data, Environment> =
        effect_try_cpu! { once; body: |_| Err(Data(Cell::new(8))), on_error: |error| error, };
    assert_eq!(
        block_on(last.run(Arc::clone(&env))),
        Exit::Fail(Data(Cell::new(8)))
    );
    env.finish();
    Ok(())
}

#[test]
/// Verify stored job admission refuses before capture claim and admitted jobs settle on selected workers.
fn stored_jobs_refuse_before_claiming_then_settle_on_selected_workers()
-> Result<(), Box<dyn std::error::Error>> {
    use effect::memory::{Bytes, MemoryError, MemoryPlan, Partition, RegionId, RunFrames};
    use std::alloc::Layout;

    let region = RegionId::named("stored-job-test");
    let bytes = Bytes::new(1024 * 1024);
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
    let layout = Layout::from_size_align(4096, 64)?;
    let recipes = memory.frames(region, 4, layout)?;
    let storage = effect! { construction; pool: &recipes, on_capacity: std::convert::identity, }?;
    let limited = memory.frames(region, 8, layout)?;
    let work = memory.frames(region, 24, layout)?;
    let cleanup = memory.frames(region, 2, layout)?;
    let frames = RunFrames::new(work.try_clone()?, cleanup.try_clone()?)?
        .with_cancellation(&memory, region, 2, 8)?
        .with_child_cancellation(&memory, region, 1, 8)?;
    let cancellation = frames.reserve_cancellation()?;
    let env = Arc::new(Environment {
        cancellation,
        ..Environment::new(Mode::Queued)?
    });
    let _memory = memory.seal();
    let caller = std::thread::current().id();
    for (workers, other, program) in [
        (&env.blocking, &env.cpu, {
            let input = Data(Cell::new(9));
            effect_try_blocking! { once; storage: &storage, body: move |_| {
                assert_ne!(std::thread::current().id(), caller);
                Ok::<_, MemoryError>(input)
            }, }
        }),
        (&env.cpu, &env.blocking, {
            let input = Data(Cell::new(9));
            effect_try_cpu! { once; storage: &storage, body: move |_| {
                assert_ne!(std::thread::current().id(), caller);
                Err::<Data, _>(input)
            }, on_error: move |input: Data| {
                assert_ne!(std::thread::current().id(), caller);
                assert_eq!(input.0.get(), 9);
                MemoryError::MissingRuntimeStorage
            }, }
        }),
    ] {
        let count = workers.count();
        let other_count = other.count();
        let limited_frames = RunFrames::new(limited.try_clone()?, cleanup.try_clone()?)?;
        let refused =
            block_on(program.run_cancellable_with_frames(Arc::clone(&env), limited_frames));
        assert!(matches!(refused, Exit::Fail(MemoryError::NoSlot)));
        assert_eq!(workers.count(), count);
        assert_eq!(limited.active(), 0);

        let mut future = std::pin::pin!(
            program.run_cancellable_with_frames(Arc::clone(&env), frames.try_clone()?)
        );
        suspension::suspended(future.as_mut());
        assert_eq!(workers.count(), count + 1);
        assert_eq!(other.count(), other_count);
        let job = workers.take()?;
        assert!(
            std::thread::spawn(move || assert!(job.run().is_ok()))
                .join()
                .is_ok()
        );
        let result = block_on(future.as_mut());
        if Arc::ptr_eq(workers, &env.cpu) {
            assert!(matches!(
                result,
                Exit::Fail(MemoryError::MissingRuntimeStorage)
            ));
        } else {
            assert!(matches!(result, Exit::Success(Data(value)) if value.get() == 9));
        }
        assert_eq!(work.active(), 0);
    }
    assert_eq!(recipes.active(), 0);
    Ok(())
}

#[test]
/// Verify queued cancellation retires captures before interruption without executing the callback.
fn queued_cancellation_retires_captures_before_interruption_without_starting_user_work()
-> Result<(), String> {
    let env = Arc::new(Environment::new(Mode::Queued).map_err(|error| error.to_string())?);
    let calls = Arc::new(AtomicUsize::new(0));
    let called = Arc::clone(&calls);
    let drops = Arc::new(AtomicUsize::new(0));
    let capture = DropCount(Arc::clone(&drops));
    let program: Effect<Data, Data, Environment> = effect_cpu! { once; body: move |_| {
        drop(capture);
        let _ = called.fetch_add(1, Ordering::SeqCst);
        Data(Cell::new(0))
    }, };
    let mut future = Box::pin(program.run_cancellable(Arc::clone(&env)));
    suspension::suspended(future.as_mut());
    let _ = env.cancellation.request();
    suspension::suspended(future.as_mut()); // Cancellation still awaits ownership settlement.
    let mut job = env.cpu.take()?;
    assert!(job.is_cancelled());
    assert!(matches!(job.cancel_before_start(), Some(Ok(()))));
    assert_eq!(drops.load(Ordering::SeqCst), 1);
    assert_eq!(block_on(future), Exit::Interrupted);
    assert_eq!(calls.load(Ordering::SeqCst), 0);
    Ok(())
}

#[test]
/// Verify running cancellation waits for callback settlement and finalization before publishing.
fn running_cancellation_waits_for_callback_and_finalization_before_publication()
-> Result<(), Box<dyn std::error::Error>> {
    let env = Arc::new(Environment::new(Mode::Threads)?);
    let entered = Cancellation::try_new()?;
    let reached = entered.try_clone()?;
    let gate = Arc::new(Gate::new());
    let blocked = Arc::clone(&gate);
    let finished = Arc::new(AtomicUsize::new(0));
    let done = Arc::clone(&finished);
    let finalized = Arc::clone(&finished);
    let program: Effect<Data, Data, Environment> = effect_resource! {
    ensuring; program: effect_blocking! { once; body: move |cancel| {
            let _ = reached.request();
            blocked.wait();
            assert!(cancel.is_requested());
            let _ = done.fetch_add(1, Ordering::SeqCst);
            Data(Cell::new(4))
        }, }, release: { let __dsl_cleanup = effect_sync! { body: move || {
            assert_eq!(finalized.load(Ordering::SeqCst), 1);
        }, }; move |_| __dsl_cleanup.clone() },
    };
    let mut future = Box::pin(program.run_cancellable(Arc::clone(&env)));
    drive::until(future.as_mut(), || entered.is_requested());
    let _ = env.cancellation.request();
    suspension::suspended(future.as_mut());
    assert_eq!(finished.load(Ordering::SeqCst), 0);
    gate.open();
    assert_eq!(block_on(future), Exit::Interrupted);
    env.finish();
    Ok(())
}

#[test]
/// Verify waiter abandonment cancels only its job and allows queued captures to retire.
fn abandoned_waiter_requests_only_its_job_token_and_queued_work_can_retire() -> Result<(), String> {
    let env = Arc::new(Environment::new(Mode::Queued).map_err(|error| error.to_string())?);
    let program: Effect<(), (), Environment> = effect_cpu! { body: |_| std::panic::resume_unwind(Box::new("fixture contract was violated")), };
    let mut future = Box::pin(program.run_cancellable(Arc::clone(&env)));
    suspension::suspended(future.as_mut());
    drop(future);
    assert!(!env.cancellation.is_requested());
    assert!(matches!(
        env.cpu.take()?.cancel_before_start(),
        Some(Ok(()))
    ));
    Ok(())
}

#[test]
/// Verify rejection, accepted-work loss, and submission panic retain distinct defect identities.
fn rejection_accepted_loss_and_submission_panic_are_distinct_defects()
-> Result<(), Box<dyn std::error::Error>> {
    for (mode, kind) in [
        (
            Mode::Reject,
            DefectKind::Library(LibraryDefect::JobSubmissionRejected),
        ),
        (
            Mode::Lose,
            DefectKind::Library(LibraryDefect::ScheduledJobDropped),
        ),
        (Mode::Panic, DefectKind::CallbackPanic),
    ] {
        let env = Arc::new(Environment::new(mode)?);
        let cpu: Effect<(), (), Environment> = effect_cpu! { body: |_| std::panic::resume_unwind(Box::new("fixture contract was violated")), };
        let blocking: Effect<(), (), Environment> = effect_blocking! { body: |_| {
            std::panic::resume_unwind(Box::new("fixture contract was violated"))
        }, };
        for outcome in [
            block_on(cpu.run(Arc::clone(&env))),
            block_on(blocking.run(Arc::clone(&env))),
        ] {
            assert!(matches!(outcome, Exit::Die(ref defect) if defect.kind() == kind));
        }
    }
    Ok(())
}

struct PanicDrop;
impl Drop for PanicDrop {
    fn drop(&mut self) {
        std::panic::resume_unwind(Box::new("intentional callback capture destruction panic"));
    }
}

#[test]
/// Verify capture destruction failures preserve the primary outcome and cleanup failures.
fn lost_or_cancelled_capture_destruction_failure_preserves_primary_and_cleanup()
-> Result<(), String> {
    for mode in [Mode::Queued, Mode::Lose, Mode::Reject] {
        let env = Arc::new(Environment::new(mode).map_err(|error| error.to_string())?);
        let capture = PanicDrop;
        let program: Effect<(), (), Environment> =
            effect_cpu! { once; body: move |_| drop(capture), };
        let result = match mode {
            Mode::Queued => {
                let mut future = Box::pin(program.run_cancellable(Arc::clone(&env)));
                suspension::suspended(future.as_mut());
                let _ = env.cancellation.request();
                assert!(env.cpu.take()?.run().is_ok());
                block_on(future)
            }
            Mode::Lose | Mode::Reject => block_on(program.run(Arc::clone(&env))),
            Mode::Threads | Mode::Panic => {
                return Err("unexpected fixture provider mode".to_owned());
            }
        };
        match result {
            Exit::FinalizationFailed(details) => {
                assert!(
                    matches!(details.first, CleanupFailure::ReleaseDefect(ref defect) if defect.kind() == DefectKind::CallbackPanic)
                );
                assert!(details.rest.is_empty());
                match mode {
                    Mode::Queued => {
                        assert!(matches!(details.primary, PrimaryOutcome::WasInterrupted));
                    }
                    Mode::Lose => assert!(
                        matches!(details.primary, PrimaryOutcome::Defected(ref defect) if defect.kind() == DefectKind::Library(LibraryDefect::ScheduledJobDropped))
                    ),
                    Mode::Reject => assert!(
                        matches!(details.primary, PrimaryOutcome::Defected(ref defect) if defect.kind() == DefectKind::Library(LibraryDefect::JobSubmissionRejected))
                    ),
                    Mode::Threads | Mode::Panic => {
                        return Err("unexpected fixture provider mode".to_owned());
                    }
                }
            }
            Exit::Success(()) | Exit::Fail(()) | Exit::Die(_) | Exit::Interrupted => {
                return Err("fixture expected cleanup failure".to_owned());
            }
        }
    }
    Ok(())
}

#[test]
/// Verify callback and error-mapper panics settle as defects within their worker.
fn callback_and_error_mapper_panics_settle_without_escaping_worker_threads()
-> Result<(), Box<dyn std::error::Error>> {
    let env = Arc::new(Environment::new(Mode::Threads)?);
    let cpu: Effect<(), (), Environment> = effect_cpu! { body: |_| std::panic::resume_unwind(Box::new("intentional CPU callback panic")), };
    let blocking: Effect<(), (), Environment> = effect_try_blocking! { body: |_| Err(()), on_error: |()| std::panic::resume_unwind(Box::new("intentional mapping panic")), };
    for result in [
        block_on(cpu.run(Arc::clone(&env))),
        block_on(blocking.run(Arc::clone(&env))),
    ] {
        assert!(
            matches!(result, Exit::Die(ref defect) if defect.kind() == DefectKind::CallbackPanic)
        );
    }
    env.finish();
    Ok(())
}

#[test]
/// Verify projected CPU capability retains the active cancellation token.
fn projected_cpu_provider_preserves_active_cancellation_instead_of_replacing_it()
-> Result<(), String> {
    let root = Arc::new(Environment::new(Mode::Queued).map_err(|error| error.to_string())?);
    let subtree = Arc::new(Environment::new(Mode::Queued).map_err(|error| error.to_string())?);
    let _ = subtree.cancellation.request(); // Must not override the root run's active token.
    let program: Effect<Data, Data, Environment> = effect_cpu! { body: |cancel| {
        assert!(!cancel.is_requested());
        Data(Cell::new(2))
    }, };
    let subtree_provider = Arc::clone(&subtree);
    let provided = effect_provide_some! { program: program, project: move |_: &Environment| subtree_provider.projection(), };
    let mut future = Box::pin(provided.run_cancellable(Arc::clone(&root)));
    suspension::suspended(future.as_mut());
    assert_eq!(root.cpu.count(), 0);
    assert_eq!(subtree.cpu.count(), 1);
    let job = subtree.cpu.take()?;
    assert!(!job.is_cancelled());
    assert!(job.run().is_ok());
    assert_eq!(block_on(future), Exit::Success(Data(Cell::new(2))));
    let projected = Arc::clone(&subtree);
    let interrupted: Effect<(), (), Environment> = effect_cpu! { body: |_| std::panic::resume_unwind(Box::new("fixture contract was violated")), };
    let interrupted = effect_provide_some! { program: interrupted, project: move |_: &Environment| projected.projection(), };
    let mut future = Box::pin(interrupted.run_cancellable(Arc::clone(&root)));
    suspension::suspended(future.as_mut());
    let _ = root.cancellation.request();
    assert!(matches!(
        subtree.cpu.take()?.cancel_before_start(),
        Some(Ok(()))
    ));
    assert_eq!(block_on(future), Exit::Interrupted);
    Ok(())
}

#[test]
/// Verify closing a scope cancels and joins its running CPU child job.
fn scope_closure_cancels_and_joins_a_running_cpu_job_through_its_child()
-> Result<(), Box<dyn std::error::Error>> {
    let env = Arc::new(Environment::new(Mode::Threads)?);
    let gate = Arc::new(Gate::new());
    let blocked = Arc::clone(&gate);
    let entered = Cancellation::try_new()?;
    let tokens = Arc::new(Mutex::new(None::<Cancellation>));
    let recorded = Arc::clone(&tokens);
    let memory = portable::scope_memory::ScopeMemory::<Data>::prepare_parallel(1, 2)?;
    let storage = memory.construction(|_| Data(Cell::new(0)))?;
    let program: Effect<(), Data, Environment> = effect_scope! {
    storage: &storage, execution: &memory.execution,
    body: move |scope| {
            let blocked = Arc::clone(&blocked);
            let reached = entered.try_clone();
            let entered = entered.try_clone();
            let recorded = Arc::clone(&recorded);
            effect! {
     bind;
     program: scope
                .fork(effect_cpu! { once; body: move |cancel| {
                    *recorded
                        .lock()
                        .unwrap_or_else(std::sync::PoisonError::into_inner) = cancel.try_clone().ok();
                    if let Ok(reached) = reached {
                        let _ = reached.request();
                    }
                    blocked.wait();
                    assert!(cancel.is_requested());
                    Data(Cell::new(5))
                }, }),
     body: move |_| {
                    let entered = entered.as_ref().ok().and_then(|token| token.try_clone().ok());
                    effect_future! { body: move |_| {
                        let entered = entered.as_ref().and_then(|token| token.try_clone().ok());
                        async move {
                            if let Some(entered) = entered {
                                let _ = entered.cancelled().await;
                            }
                        }
                    }, }
                },
     }
        },
    };
    let mut future = Box::pin(program.run_with_frames(Arc::clone(&env), memory.frames.try_clone()?));
    drive::until(future.as_mut(), || {
        tokens
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .as_ref()
            .is_some_and(Cancellation::is_requested)
    });
    suspension::suspended(future.as_mut());
    gate.open();
    assert_eq!(block_on(future), Exit::Success(()));
    env.finish();
    Ok(())
}

#[test]
/// Verify accepted running work retains its environment after waiter abandonment.
fn accepted_running_work_retains_environment_after_its_waiter_is_abandoned()
-> Result<(), Box<dyn std::error::Error>> {
    let env = Arc::new(Environment::new(Mode::Threads)?);
    let weak = Arc::downgrade(&env);
    let observed = weak.clone();
    let workers = Arc::clone(&env.cpu);
    let gate = Arc::new(Gate::new());
    let blocked = Arc::clone(&gate);
    let entered = Cancellation::try_new()?;
    let reached = entered.try_clone()?;
    let program: Effect<Data, Data, Environment> = effect_cpu! { once; body: move |cancel| {
        let _ = reached.request();
        blocked.wait();
        assert!(cancel.is_requested());
        assert!(observed.upgrade().is_some());
        Data(Cell::new(7))
    }, };
    let mut future = Box::pin(program.run_cancellable(Arc::clone(&env)));
    drive::until(future.as_mut(), || entered.is_requested());
    drop(future);
    drop(env);
    drop(program);
    assert!(weak.upgrade().is_some());
    gate.open();
    workers.finish();
    assert!(weak.upgrade().is_none());
    Ok(())
}

#[test]
/// Verify an unobserved result destructor panic returns to the provider without escaping the worker.
fn an_unobserved_result_destructor_unwind_is_returned_to_the_provider_without_escaping_worker()
-> Result<(), String> {
    let env = Arc::new(Environment::new(Mode::Queued).map_err(|error| error.to_string())?);
    let gate = Arc::new(Gate::new());
    let blocked = Arc::clone(&gate);
    let entered = Cancellation::try_new().map_err(|error| error.to_string())?;
    let reached = entered.try_clone().map_err(|error| error.to_string())?;
    let program: Effect<PanicDrop, (), Environment> = effect_cpu! { once; body: move |_| {
        let _ = reached.request();
        blocked.wait();
        PanicDrop
    }, };
    let mut future = Box::pin(program.run(Arc::clone(&env)));
    suspension::suspended(future.as_mut());
    let job = env.cpu.take()?;
    let worker = std::thread::spawn(move || job.run());
    // The explicit entry signal proves the callback started before abandonment.
    let _ = block_on(entered.cancelled());
    drop(future);
    gate.open();
    assert!(
        matches!(worker.join(), Ok(Err(ref defect)) if defect.kind() == DefectKind::CallbackPanic)
    );
    Ok(())
}

struct PanicWake;
impl std::task::Wake for PanicWake {
    fn wake(self: Arc<Self>) {
        std::panic::resume_unwind(Box::new("intentional worker completion wake panic"))
    }

    fn wake_by_ref(self: &Arc<Self>) {
        std::panic::resume_unwind(Box::new("intentional worker completion wake panic"))
    }
}

#[test]
/// Verify notification panic preserves committed completion and stays contained during job retirement.
fn notification_unwind_keeps_committed_completion_and_does_not_escape_job_drop()
-> Result<(), String> {
    use std::future::Future;
    for run in [true, false] {
        // Exercise both executed work and accepted ownership loss.
        let env = Arc::new(Environment::new(Mode::Queued).map_err(|error| error.to_string())?);
        let program: Effect<Data, Data, Environment> =
            effect_cpu! { body: |_| Data(Cell::new(2)), };
        let mut future = Box::pin(program.run(Arc::clone(&env)));
        suspension::suspended(future.as_mut());
        let waker = std::task::Waker::from(Arc::new(PanicWake));
        let mut context = std::task::Context::from_waker(&waker);
        assert!(future.as_mut().poll(&mut context).is_pending());
        let job = env.cpu.take()?;
        if run {
            assert!(
                matches!(job.run(), Err(ref defect) if defect.kind() == DefectKind::CallbackPanic)
            );
            assert_eq!(block_on(future), Exit::Success(Data(Cell::new(2))));
        } else {
            drop(job);
            assert_eq!(
                block_on(future),
                Exit::Die(Defect::from(LibraryDefect::ScheduledJobDropped))
            );
        }
    }
    Ok(())
}

struct BrokenAccess;
impl HasCpuExecutor for BrokenAccess {
    type Executor = Workers;

    fn cpu_executor(&self) -> &Workers {
        std::panic::resume_unwind(Box::new("intentional CPU accessor panic"))
    }
}
impl HasBlockingExecutor for BrokenAccess {
    type Executor = Workers;

    fn blocking_executor(&self) -> &Workers {
        std::panic::resume_unwind(Box::new("intentional blocking accessor panic"))
    }
}

#[test]
/// Verify accessor panic retires unstarted captures and reports a defect without invoking user jobs.
fn accessor_panics_drop_unstarted_captures_and_settle_as_defects_without_calling_user_jobs() {
    let drops = Arc::new(AtomicUsize::new(0));
    let calls = Arc::new(AtomicUsize::new(0));
    let first = DropCount(Arc::clone(&drops));
    let called = Arc::clone(&calls);
    let cpu: Effect<(), (), BrokenAccess> = effect_cpu! { once; body: move |_| {
        drop(first);
        let _ = called.fetch_add(1, Ordering::SeqCst);
    }, };
    let second = DropCount(Arc::clone(&drops));
    let called = Arc::clone(&calls);
    let blocking: Effect<(), (), BrokenAccess> = effect_blocking! { once; body: move |_| {
        drop(second);
        let _ = called.fetch_add(1, Ordering::SeqCst);
    }, };
    for result in [
        block_on(cpu.run(Arc::new(BrokenAccess))),
        block_on(blocking.run(Arc::new(BrokenAccess))),
    ] {
        assert!(
            matches!(result, Exit::Die(ref defect) if defect.kind() == DefectKind::CallbackPanic)
        );
    }
    assert_eq!(drops.load(Ordering::SeqCst), 2); // One capture per submitted operation.
    assert_eq!(calls.load(Ordering::SeqCst), 0);
}
