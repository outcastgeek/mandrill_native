use tokio::select;
extern crate effect as fx;
#[path = "../../shared/cluster_workflow_takeover.rs"]
/// Shared cluster workflow delivery scenario with an activation owner replacement.
mod cluster_workflow_takeover;
#[path = "../../capability_consumer/src/persistence_provider.rs"]
/// Consumer-authored key-value provider used by persistence cases.
mod persistence_provider;
#[path = "../../shared/provider_program.rs"]
/// Shared domain operations driven through the mixed runtimes.
mod provider_program;
#[path = "../../shared/reference_update.rs"]
/// Shared schema and dependency-cache reference-update scenario.
mod reference_update;
#[path = "../../shared/transactional_collections.rs"]
/// Shared transactional collection cases using the application's domain.
mod transactional_collections;

use effect::StoredOutcome;
use effect::cluster::{HasClusterExecutor, HasClusterMessageStore, MemoryClusterMessageStore};
use effect::eventlog::{
    EventRunOutcome, HasEventJournal, MemoryEventJournal, MemoryJournalCapacity,
};
use effect::persistence::{
    HasKeyValueStore, HasPersistedQueueStore, MemoryPersistedQueueStore, QueueStoreCapacity,
    StoredLookup,
};
use effect::transactional::{HasTransactionDomain, TransactionDomain, TxSubscriptionRef};
use effect::workflow::{HasWorkflowEngine, MemoryWorkflowEngine, WorkflowRunResult};
use effect::{
    BlockingExecutor, CpuExecutor, Defect, Exit, HasBlockingExecutor, HasCpuExecutor,
    HasTaskSpawner, LibraryDefect, ScheduledJob, ScheduledTask, TaskSpawner,
};
use effect::{
    Cancellation, Clock, ClockError, ClockFuture, ClockTick, HasClock, HasWallClock, TestWallClock,
    UtcMillis,
};
use persistence_provider::ExternalKeyValueStore;
use rayon::ThreadPool;
use std::num::NonZeroUsize;
use std::sync::{Arc, Condvar, Mutex};
use std::time::Duration;
use tokio::runtime::{Builder, Handle, Runtime};
use tokio::sync::{OwnedSemaphorePermit, Semaphore};
use tokio::task::JoinHandle;

/// Consumer-defined Tokio task provider with bounded admission and explicit join accounting.
struct TokioTasks {
    /// Host runtime on which accepted tasks are spawned.
    handle: Handle,
    /// Permits held by admitted tasks for the duration of their execution.
    admission: Arc<Semaphore>,
    /// Handles for accepted tasks collected by the fixture's join step.
    joins: Mutex<Vec<JoinHandle<()>>>,
}

impl TokioTasks {
    /// Binds a task provider with the selected capacity to the existing Tokio runtime.
    fn new(handle: Handle, capacity: NonZeroUsize) -> Self {
        Self {
            handle,
            admission: Arc::new(Semaphore::new(capacity.get())),
            joins: Mutex::new(Vec::new()),
        }
    }

    /// Drains the recorded task handles and collects Tokio join failures.
    async fn join(&self) -> Result<(), String> {
        let joins = std::mem::take(
            &mut *self
                .joins
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner),
        );
        let mut failures = Vec::new();
        for join in joins {
            if let Err(error) = join.await {
                failures.push(format!("Tokio task join: {error}"));
            }
        }
        if failures.is_empty() {
            Ok(())
        } else {
            Err(failures.join("; "))
        }
    }
}

impl TaskSpawner for TokioTasks {
    /// Claims a permit before spawning and retains the handle for the fixture to join.
    fn spawn(&self, task: ScheduledTask) -> Result<(), Defect> {
        let permit = Arc::clone(&self.admission)
            .try_acquire_owned()
            .map_err(|_| Defect::from(LibraryDefect::ProviderCapacityFull))?;
        let join = self.handle.spawn(async move {
            let _permit = permit;
            task.await;
        });
        self.joins
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .push(join);
        Ok(())
    }
}

/// Consumer-defined bounded CPU provider using a dedicated Rayon pool.
struct RayonCpu {
    /// Rayon workers that execute admitted jobs.
    pool: ThreadPool,
    /// Maximum number of CPU jobs pending across queued and running work.
    capacity: NonZeroUsize,
    /// Admission and failure state paired with the worker completion condition variable.
    state: Arc<(Mutex<CpuState>, Condvar)>,
}

#[derive(Default)]
/// Protected accounting for the fixture's Rayon jobs.
struct CpuState {
    /// Accepted jobs whose retirement has not been recorded.
    pending: usize,
    /// Defects returned by completed jobs.
    failures: Vec<Defect>,
}

impl RayonCpu {
    /// Builds a Rayon pool with selected worker count and pending capacity.
    fn new(workers: NonZeroUsize, capacity: NonZeroUsize) -> Result<Self, String> {
        Ok(Self {
            pool: rayon::ThreadPoolBuilder::new()
                .num_threads(workers.get())
                .build()
                .map_err(|error| format!("Rayon pool: {error}"))?,
            capacity,
            state: Arc::new((Mutex::new(CpuState::default()), Condvar::new())),
        })
    }

    /// Waits for accepted jobs to retire and checks the recorded defects.
    fn join(&self) {
        let (lock, changed) = &*self.state;
        let mut state = lock
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        while state.pending != 0 {
            state = changed
                .wait(state)
                .unwrap_or_else(std::sync::PoisonError::into_inner);
        }
        assert!(state.failures.is_empty(), "Rayon job failed");
    }
}

impl CpuExecutor for RayonCpu {
    /// Claims pending capacity, runs the job in Rayon, and records retirement and any defect.
    fn submit(&self, job: ScheduledJob) -> Result<(), Defect> {
        {
            let (lock, _) = &*self.state;
            let mut state = lock
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            if state.pending >= self.capacity.get() {
                return Err(LibraryDefect::ProviderCapacityFull.into());
            }
            state.pending += 1;
        }
        let state = Arc::clone(&self.state);
        self.pool.spawn(move || {
            let result = job.run();
            let (lock, changed) = &*state;
            let mut state = lock
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            if let Err(error) = result {
                state.failures.push(error);
            }
            state.pending -= 1;
            changed.notify_all();
        });
        Ok(())
    }
}

/// Consumer-defined blocking executor tied to the Tokio host.
struct TokioBlocking {
    /// Host runtime whose blocking pool runs accepted jobs.
    handle: Handle,
    /// Permits held by blocking jobs until they retire.
    admission: Arc<Semaphore>,
    /// Handles retaining both Tokio join outcomes and the blocking jobs' defects.
    joins: Mutex<Vec<JoinHandle<Result<(), Defect>>>>,
}

impl TokioBlocking {
    /// Binds a blocking executor with the selected capacity to the existing runtime.
    fn new(handle: Handle, capacity: NonZeroUsize) -> Self {
        Self {
            handle,
            admission: Arc::new(Semaphore::new(capacity.get())),
            joins: Mutex::new(Vec::new()),
        }
    }

    /// Drains blocking handles and reports provider defects and Tokio join failures separately.
    async fn join(&self) -> Result<(), String> {
        let joins = std::mem::take(
            &mut *self
                .joins
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner),
        );
        let mut failures = Vec::new();
        for join in joins {
            match join.await {
                Ok(Ok(())) => (),
                Ok(Err(error)) => failures.push(format!("Tokio blocking defect: {error:?}")),
                Err(error) => failures.push(format!("Tokio blocking join: {error}")),
            }
        }
        if failures.is_empty() {
            Ok(())
        } else {
            Err(failures.join("; "))
        }
    }
}

impl BlockingExecutor for TokioBlocking {
    /// Claims a permit before dispatching to the blocking pool and stores the join handle.
    fn submit(&self, job: ScheduledJob) -> Result<(), Defect> {
        let permit: OwnedSemaphorePermit = Arc::clone(&self.admission)
            .try_acquire_owned()
            .map_err(|_| Defect::from(LibraryDefect::ProviderCapacityFull))?;
        let join = self.handle.spawn_blocking(move || {
            let _permit = permit;
            job.run()
        });
        self.joins
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .push(join);
        Ok(())
    }
}

/// Application environment combining Tokio and Rayon providers with domain storage.
struct MixedEnvironment {
    /// Regional recipe frames selected for construction of timer effects.
    timer_recipes: effect::memory::FramePool<'static>,
    /// Bounded task provider using the Tokio host.
    tasks: TokioTasks,
    /// Dedicated Rayon pool with its own CPU admission limit.
    cpu: RayonCpu,
    /// Blocking job provider using Tokio's blocking pool.
    blocking: TokioBlocking,
    /// In-memory journal shared across event and replica operations.
    journal: Arc<MemoryEventJournal>,
    /// In-memory workflow engine shared across workflow calls.
    engine: Arc<MemoryWorkflowEngine>,
    /// Consumer-authored key-value store used by persistence effects.
    store: Arc<ExternalKeyValueStore>,
    /// In-memory queue store used by persisted delivery cases.
    queue: Arc<MemoryPersistedQueueStore>,
    /// Domain shared by transactional collections and subscriptions.
    transaction_domain: Arc<TransactionDomain>,
    /// Prepared state shared by cluster delivery and activation operations.
    cluster_store: Arc<MemoryClusterMessageStore>,
    /// Shared executor that sends cluster reply work through Rayon.
    cluster_executor: Arc<provider_program::CpuClusterExecutor<MixedEnvironment>>,
    /// Controlled wall clock used by activation and expiration checks.
    wall_clock: TestWallClock,
    /// Monotonic clock coupled to the Tokio host.
    monotonic_clock: TokioClock,
}

/// Monotonic time capability backed by the existing Tokio timer.
struct TokioClock {
    /// Reference instant from which fixture time is measured.
    started: tokio::time::Instant,
}

impl Clock for TokioClock {
    /// Reads elapsed monotonic time since construction.
    fn now(&self) -> Duration {
        self.started.elapsed()
    }

    /// Reserves a clock future in the supplied frames and waits for elapsed time or cancellation.
    fn sleep(&self, duration: Duration, cancellation: Cancellation, frames: Option<&effect::memory::FramePool<'static>>) -> Result<ClockFuture, effect::memory::MemoryError> {
        ClockFuture::in_frames(frames.ok_or(effect::memory::MemoryError::MissingRuntimeStorage)?, async move {
            select! {
                _ = tokio::time::sleep(duration) => Ok(ClockTick::elapsed()),
                _ = cancellation.cancelled() => Err(ClockError::Interrupted),
            }
        })
    }
}

impl HasClock for MixedEnvironment {
    /// Uses the clock based on Tokio's timer.
    type Clock = TokioClock;
    /// Returns the monotonic clock selected by this fixture.
    fn clock(&self) -> &Self::Clock {
        &self.monotonic_clock
    }
}

/// Checked entity activation uses the consumer's existing ownership store.
impl effect::cluster::HasClusterActivationStore for MixedEnvironment {
    /// The existing message store supplies checked activation ownership.
    type Store = MemoryClusterMessageStore;
    /// Share the same authority used by this consumer's cluster operations.
    fn cluster_activation_store(&self) -> Arc<Self::Store> {
        Arc::clone(&self.cluster_store)
    }
}

impl HasClusterMessageStore for MixedEnvironment {
    /// Uses the in-memory cluster message store.
    type Store = MemoryClusterMessageStore;
    /// Shares the cluster store used by acceptance and execution.
    fn cluster_message_store(&self) -> Arc<Self::Store> {
        Arc::clone(&self.cluster_store)
    }
}

impl HasClusterExecutor for MixedEnvironment {
    /// Uses the executor forwarding cluster replies to the CPU capability.
    type Executor = provider_program::CpuClusterExecutor<Self>;
    /// Shares the cluster executor selected by the mixed environment.
    fn cluster_executor(&self) -> Arc<Self::Executor> {
        Arc::clone(&self.cluster_executor)
    }
}

impl HasWallClock for MixedEnvironment {
    /// Uses the fixture's controlled wall clock.
    type Clock = TestWallClock;
    /// Returns the clock used for durable timestamps and lease checks.
    fn wall_clock(&self) -> &Self::Clock {
        &self.wall_clock
    }
}

impl HasTransactionDomain for MixedEnvironment {
    /// Shares the active domain used by transactional operations.
    fn transaction_domain(&self) -> Arc<TransactionDomain> {
        Arc::clone(&self.transaction_domain)
    }
}

impl HasKeyValueStore for MixedEnvironment {
    /// Uses the application-authored key-value provider.
    type Store = ExternalKeyValueStore;
    /// Shares the bounded store used by persistence operations.
    fn key_value_store(&self) -> Arc<Self::Store> {
        Arc::clone(&self.store)
    }
}

impl HasPersistedQueueStore for MixedEnvironment {
    /// Uses the in-memory persisted queue provider.
    type Store = MemoryPersistedQueueStore;
    /// Shares the queue used by enqueue and delivery.
    fn persisted_queue_store(&self) -> Arc<Self::Store> {
        Arc::clone(&self.queue)
    }
}

impl HasEventJournal for MixedEnvironment {
    /// Uses the in-memory event journal.
    type Journal = MemoryEventJournal;
    /// Shares the journal across event append and replication.
    fn event_journal(&self) -> Arc<Self::Journal> {
        Arc::clone(&self.journal)
    }
}

impl HasWorkflowEngine for MixedEnvironment {
    /// Uses the in-memory workflow engine.
    type Engine = MemoryWorkflowEngine;
    /// Shares the workflow engine across registration and execution.
    fn workflow_engine(&self) -> Arc<Self::Engine> {
        Arc::clone(&self.engine)
    }
}

impl HasTaskSpawner for MixedEnvironment {
    /// Uses the consumer-authored adapter over Tokio task spawning.
    type Tasks = TokioTasks;
    /// Returns the bounded asynchronous task provider.
    fn task_spawner(&self) -> &Self::Tasks {
        &self.tasks
    }
}

impl HasCpuExecutor for MixedEnvironment {
    /// Uses the consumer-authored adapter over Rayon.
    type Executor = RayonCpu;
    /// Returns the dedicated CPU executor.
    fn cpu_executor(&self) -> &Self::Executor {
        &self.cpu
    }
}

impl HasBlockingExecutor for MixedEnvironment {
    /// Uses the consumer-authored adapter over Tokio's blocking pool.
    type Executor = TokioBlocking;
    /// Returns the bounded blocking executor.
    fn blocking_executor(&self) -> &Self::Executor {
        &self.blocking
    }
}

/// Creates a two-worker Tokio host with its timer enabled.
fn runtime() -> Result<Runtime, std::io::Error> {
    Builder::new_multi_thread()
        .worker_threads(2)
        .enable_time()
        .build()
}

/// Runs the shared provider campaign on Tokio and Rayon, drains accepted work, and writes the requested report.
fn main() -> Result<(), String> {
    let mut arguments = std::env::args_os().skip(1);
    if let Some(flag) = arguments.next() {
        assert_eq!(flag, "--campaign-config", "unknown consumer argument");
        let path = arguments.next().ok_or("campaign configuration path")?;
        assert!(arguments.next().is_none(), "unexpected consumer argument");
        std::fs::read(path).map_err(|error| format!("campaign configuration: {error}"))?;
    }
    let runtime = runtime().map_err(|error| format!("Tokio runtime: {error}"))?;
    let handle = runtime.handle().clone();
    let capacity = NonZeroUsize::MIN.saturating_add(1);
    let backing = PROCESS_ALLOCATOR
        .active_region_allocator()
        .ok_or("process memory was not activated")?;
    let (timer_memory, timer_recipes, timer_frames) =
        provider_program::timer_storage(backing).map_err(|error| format!("timer storage: {error:?}"))?;
    let environment = Arc::new(MixedEnvironment {
        timer_recipes,
        tasks: TokioTasks::new(handle.clone(), capacity),
        cpu: RayonCpu::new(capacity, capacity)?,
        blocking: TokioBlocking::new(handle, capacity),
        journal: Arc::new(MemoryEventJournal::new(MemoryJournalCapacity {
            streams: NonZeroUsize::MIN.saturating_add(2),
            entries_per_stream: NonZeroUsize::MIN,
            tombstones_per_stream: NonZeroUsize::MIN,
        })),
        engine: Arc::new(MemoryWorkflowEngine::new()),
        store: Arc::new(ExternalKeyValueStore::new(NonZeroUsize::MIN)),
        queue: Arc::new(MemoryPersistedQueueStore::new(QueueStoreCapacity::Bounded(
            NonZeroUsize::MIN,
        ))),
        transaction_domain: Arc::new(TransactionDomain::new(NonZeroUsize::MIN.saturating_add(11))),
        cluster_store: provider_program::cluster_store(&timer_memory, effect::memory::RegionId::named("provider-timer"))
            .map_err(|error| format!("cluster store preparation: {error:?}"))?,
        cluster_executor: Arc::new(provider_program::CpuClusterExecutor::new()),
        wall_clock: TestWallClock::new(UtcMillis::new(1)),
        monotonic_clock: TokioClock {
            started: tokio::time::Instant::now(),
        },
    });
    let reference_outcome = runtime.block_on(reference_update::exercise(Arc::clone(&environment), backing));
    assert!(reference_outcome.is_ok(), "{reference_outcome:?}");
    let (program, frames) = provider_program::run::<MixedEnvironment>(backing)?;
    let outcome = runtime.block_on(program.run_with_frames(Arc::clone(&environment), frames));
    drop(program);
    assert!(matches!(outcome, Exit::Success(42)));
    let (cancel, frames) = provider_program::cancel_and_join::<MixedEnvironment>(backing)?;
    let cancelled = runtime.block_on(cancel.run_with_frames(Arc::clone(&environment), frames));
    drop(cancel);
    assert!(matches!(cancelled, Exit::Success(true)));
    let limits = provider_program::rpc_limits();
    let frame = provider_program::rpc_frame();
    let response = runtime.block_on(
        provider_program::rpc_cpu::<MixedEnvironment>(limits, frame).run(Arc::clone(&environment)),
    );
    let Exit::Success(response) = response else {
        return Err("mixed RPC CPU dispatch failed".into());
    };
    let response_check = provider_program::assert_rpc_response(response, limits, frame);
    assert!(response_check.is_ok(), "{response_check:?}");
    let event = runtime.block_on(
        provider_program::event_cpu::<MixedEnvironment>(provider_program::event_limits())
            .run(Arc::clone(&environment)),
    );
    assert!(matches!(
        event,
        Exit::Success(EventRunOutcome::Committed { result: Ok(42), .. })
    ));
    runtime.block_on(provider_program::rpc_event_notification_loss(Arc::clone(&environment), backing))?;
    assert!(
        runtime.block_on(provider_program::replica_observer_restart(Arc::clone(
            &environment
        )))
    );
    let (workflow, workflow_frames) = provider_program::workflow_cpu::<MixedEnvironment>(backing)?;
    let workflow_outcome = runtime.block_on(workflow.run_with_frames(Arc::clone(&environment), workflow_frames));
    drop(workflow);
    assert!(matches!(
        workflow_outcome,
        Exit::Success(WorkflowRunResult::Completed(Ok(42)))
    ));
    assert!(
        runtime.block_on(provider_program::queue_workflow_race(Arc::clone(
            &environment
        )))
    );
    let schema = runtime
        .block_on(provider_program::schema_cpu::<MixedEnvironment>().run(Arc::clone(&environment)));
    assert!(matches!(schema, Exit::Success(42)));
    let reactivity = runtime.block_on(
        provider_program::reactivity_cpu::<MixedEnvironment>().run(Arc::clone(&environment)),
    );
    assert!(matches!(reactivity, Exit::Success(true)));
    let persistence = runtime.block_on(
        provider_program::persistence_cpu::<MixedEnvironment>().run(Arc::clone(&environment)),
    );
    assert!(matches!(
        persistence,
        Exit::Success(StoredLookup::Found {
            outcome: StoredOutcome::Success(42),
            ..
        })
    ));
    let reference = environment
        .transaction_domain
        .reference(41_i64)
        .map_err(|error| format!("transaction fixture reference: {error:?}"))?;
    let transaction = runtime.block_on(
        provider_program::transaction_cpu::<MixedEnvironment>(reference)
            .run(Arc::clone(&environment)),
    );
    assert!(matches!(transaction, Exit::Success(42)));
    let source = TxSubscriptionRef::new(&environment.transaction_domain, 41_i64)
        .map_err(|error| format!("transactional reactive fixture source: {error:?}"))?;
    let reactive = runtime.block_on(
        provider_program::transactional_reactive::<MixedEnvironment>(source)
            .run(Arc::clone(&environment)),
    );
    assert!(matches!(reactive, Exit::Success(true)));
    let source = TxSubscriptionRef::new(&environment.transaction_domain, 41_i64)
        .map_err(|error| format!("notification loss fixture source: {error:?}"))?;
    let notification = runtime.block_on(
        provider_program::notification_loss_after_commit::<MixedEnvironment>(source)
            .run(Arc::clone(&environment)),
    );
    assert!(matches!(notification, Exit::Success(true)));
    assert!(runtime.block_on(transactional_collections::run(Arc::clone(&environment))));
    let claim = runtime.block_on(
        provider_program::cluster_prepare(Arc::clone(&environment.cluster_store)).run(Arc::new(())),
    );
    let Exit::Success(claim) = claim else {
        return Err("cluster fixture setup failed".into());
    };
    let (cluster, cluster_frames) = provider_program::cluster_cpu::<MixedEnvironment>(claim, backing)?;
    let deliveries = runtime.block_on(cluster.run_with_frames(Arc::clone(&environment), cluster_frames));
    drop(cluster);
    let Exit::Success(deliveries) = deliveries else {
        return Err("cluster fixture dispatch failed".into());
    };
    assert!(provider_program::completed_cluster_run(&deliveries));
    runtime.block_on(provider_program::entity_macro(Arc::clone(&environment), backing))?;
    assert!(runtime.block_on(cluster_workflow_takeover::run(Arc::clone(&environment), backing)));
    let elapsed = runtime.block_on(
        provider_program::monotonic_timer::<MixedEnvironment>(&effect::effect! { construction;
                environment: &*environment, select: |env: &MixedEnvironment| &env.timer_recipes, on_capacity: std::convert::identity,
            }.map_err(|error| format!("timer construction: {error:?}"))?, Duration::from_millis(1))
            .run_with_frames(Arc::clone(&environment), timer_frames),
    );
    assert!(matches!(elapsed, Exit::Success(duration) if !duration.is_zero()));
    let tasks = runtime.block_on(environment.tasks.join());
    environment.cpu.join();
    let blocking = runtime.block_on(environment.blocking.join());
    tasks?;
    blocking?;
    if let Some(path) = std::env::var_os("EFFECT_CAMPAIGN_REPORT") {
        std::fs::write(
            path,
            r#"{"campaign":"consumer_mixed","families":{"schema":1,"persistence":1,"rpc":1,"reactivity":1,"cluster":1,"workflow":1,"eventlog":1,"transaction":1},"bridges":{"INT01":1,"INT02":1,"INT03":1,"INT04":1,"INT05":1}}"#,
        )
        .map_err(|error| format!("consumer coverage report: {error}"))?;
    }
    Ok(())
}

#[global_allocator]
/// Provides the process root from which the mixed fixtures prepare regional storage.
static PROCESS_ALLOCATOR: effect::memory::ProgramAllocator =
    effect::memory::ProgramAllocator::with_process_root(effect::memory::Bytes::new(64 * 1024 * 1024));
