//! Shared caller-owned regional `effect_tokio` runtime handle.
//!
//! Shared across ASGI, `effect_sql`, `effect_otel`, `effect_server_identity`, and
//! `effect_server_web` with ZERO duplicate Tokio thread pools and ZERO HTTP dependencies.

use crate::abi::{BridgeStatus, MojoAllocatorVTable, MojoTokioConfig};
use crate::allocator::{
    VTableDropGuard, allocation_charge, allocation_overhead, plan_control_layout_in_mojo,
    plan_layout_in_mojo, prepare_partitioned_segment, regional_into_raw, regional_node_layout,
    regional_owner_in, word_allocation_overhead,
};
use core::future::Future;
use core::time::Duration;
use effect::memory::{
    Bytes, FramePool, Memory, MemoryError, MemoryPolicy, Partition, RegionAllocator, RegionId,
    RegionalOwner, RunFrames,
};
use effect::{
    AdmissionCapacity, Cancellation, Clock, ClockFuture, Defect, DiagnosticCapacity,
    DiagnosticOverflow, Diagnostics, Effect, Exit, HasCancellation, PreparedCancellationBank,
    PreparedCancellationPool, PreparedDiagnosticCapacity, PreparedDiagnostics, ProviderAdmission,
};
pub use effect_tokio::{TokioClock, TokioProviders};
use effect_tokio::RuntimeOwner;
use std::alloc::Layout;
use std::num::NonZeroUsize;
use std::sync::Arc;

pub const REGION_SHARED_TOKIO: RegionId = RegionId::named("mojo.bridge.tokio");

/// Multi-thread Tokio requires at least 2 worker threads so `block_in_place` never starves
/// concurrent I/O and timer polling on the remaining worker(s).
pub const MIN_WORKER_THREADS: u32 = 2;

fn standalone_diagnostic_capacity(
    config: &MojoTokioConfig,
) -> Result<PreparedDiagnosticCapacity, MemoryError> {
    let entries = usize::try_from(config.diag_entries)
        .ok()
        .and_then(NonZeroUsize::new)
        .ok_or(MemoryError::InvalidLayout)?;
    let messages = usize::try_from(config.diag_messages)
        .ok()
        .and_then(NonZeroUsize::new)
        .ok_or(MemoryError::InvalidLayout)?;
    let bytes_per_message = usize::try_from(config.diag_bytes_per_message)
        .ok()
        .and_then(NonZeroUsize::new)
        .ok_or(MemoryError::InvalidLayout)?;
    let snapshots = usize::try_from(config.diag_snapshots)
        .ok()
        .and_then(NonZeroUsize::new)
        .ok_or(MemoryError::InvalidLayout)?;
    Ok(PreparedDiagnosticCapacity {
        entries,
        messages,
        bytes_per_message: Bytes::new(bytes_per_message.get()),
        snapshots,
    })
}

/// Exact number of prepared cancellation listeners required on `SharedTokioHandle::cancellation`:
/// 1 per prepared timer + 1 per concurrently admitted task.
fn shared_cancel_listeners(config: &MojoTokioConfig) -> Result<usize, MemoryError> {
    let timers =
        usize::try_from(config.prepared_timers).map_err(|_| MemoryError::ArithmeticOverflow)?;
    let tasks = usize::try_from(config.task_admission_limit)
        .map_err(|_| MemoryError::ArithmeticOverflow)?;
    timers
        .checked_add(tasks)
        .ok_or(MemoryError::ArithmeticOverflow)
}

fn validate_shared_tokio_config(
    config: &MojoTokioConfig,
    alignment: usize,
) -> Result<PreparedDiagnosticCapacity, MemoryError> {
    if config.worker_threads < MIN_WORKER_THREADS
        || config.max_blocking_threads == 0
        || config.task_admission_limit == 0
        || config.blocking_admission_limit == 0
        || !alignment.is_power_of_two()
    {
        return Err(MemoryError::InvalidLayout);
    }
    standalone_diagnostic_capacity(config)
}

fn shared_tokio_payload_bytes(
    config: &MojoTokioConfig,
    diag_cap: PreparedDiagnosticCapacity,
    alignment: usize,
) -> Result<Bytes, MemoryError> {
    let word = word_allocation_overhead()?;
    let timers =
        usize::try_from(config.prepared_timers).map_err(|_| MemoryError::ArithmeticOverflow)?;
    let cancel_listeners = shared_cancel_listeners(config)?;

    let rt_layout = Layout::new::<tokio::runtime::Runtime>();
    let providers_layout = RegionalOwner::<TokioProviders, RegionAllocator<'static>>::layout();
    let timer_layout = timer_frame_layout()?;
    let rt_node_layout = regional_node_layout::<StandaloneTokioRuntime>();
    let shared_node_layout = regional_node_layout::<SharedTokioHandle>();

    let mut required_align = core::mem::align_of::<usize>()
        .max(rt_layout.align())
        .max(providers_layout.align())
        .max(rt_node_layout.align())
        .max(shared_node_layout.align());
    if timers > 0 {
        required_align = required_align.max(timer_layout.align());
    }
    if alignment < required_align {
        return Err(MemoryError::UnsupportedAlignment {
            requested: required_align,
            supported: alignment,
        });
    }

    // 1. Runtime frame pool (1 `tokio::runtime::Runtime`: cell slot pool + runtime frame).
    let rt_bytes = FramePool::storage_bytes(1, rt_layout)?
        .checked_add(word)?
        .checked_add(allocation_overhead(rt_layout)?)?;

    // 2. Task + blocking `ProviderAdmission::reserve(..., 1)` reservations
    // (4 regional allocations each: cell slot pool, `Inner` frame, listener pool, event state pool).
    let admission_bytes = ProviderAdmission::storage_bytes(1)?
        .checked_add(word.checked_mul(4)?)?
        .checked_mul(2)?;

    // 3. `PreparedDiagnostics` (4 control/table allocations including regional `SharedSlot<Core>`
    // + `snapshots` chunk vectors + `messages` UTF-8 byte buffers).
    let msg_layout = Layout::array::<u8>(diag_cap.bytes_per_message.get())
        .map_err(|_| MemoryError::InvalidLayout)?;
    let diag_control_allocs = 4usize
        .checked_add(diag_cap.snapshots.get())
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let diag_msg_overhead =
        allocation_overhead(msg_layout)?.checked_mul(diag_cap.messages.get())?;
    let diag_bytes = diag_cap
        .storage_bytes()?
        .checked_add(word.checked_mul(diag_control_allocs)?)?
        .checked_add(diag_msg_overhead)?;

    // 4. `RegionalOwner<TokioProviders>`.
    let providers_bytes = allocation_charge(providers_layout)?;

    // 5. Optional `timer_frames` `FramePool` (exact `TokioClock::sleep_frame_layout()`).
    let timer_bytes = if timers > 0 {
        FramePool::storage_bytes(timers, timer_layout)?
            .checked_add(word)?
            .checked_add(allocation_overhead(timer_layout)?.checked_mul(timers)?)?
    } else {
        Bytes::new(0)
    };

    // 6. `PreparedCancellationPool(1, timers + task_admission_limit)` exact partition demand.
    let cancel_bytes = PreparedCancellationBank::detached_partition_bytes(1, cancel_listeners)?;

    // 7. Regional `StandaloneTokioRuntime` handle + 1 borrowed `SharedTokioHandle` FFI node.
    let rt_node_bytes = allocation_charge(rt_node_layout)?;
    let shared_node_bytes = allocation_charge(shared_node_layout)?;

    rt_bytes
        .checked_add(admission_bytes)?
        .checked_add(diag_bytes)?
        .checked_add(providers_bytes)?
        .checked_add(timer_bytes)?
        .checked_add(cancel_bytes)?
        .checked_add(rt_node_bytes)?
        .checked_add(shared_node_bytes)
}

/// Compute the exact checked minimum physical backing `Layout` required by `StandaloneTokioRuntime`
/// inside `REGION_SHARED_TOKIO` for `config` and `alignment` (ZERO arbitrary floor or magic values).
///
/// # Errors
/// Returns `MemoryError::InvalidLayout` on invalid `config`/`alignment`, `UnsupportedAlignment`
/// if `alignment` cannot satisfy an internal regional allocation, or `ArithmeticOverflow`.
pub fn compute_shared_tokio_demand(
    config: &MojoTokioConfig,
    alignment: usize,
) -> Result<Layout, MemoryError> {
    let diag_cap = validate_shared_tokio_config(config, alignment)?;
    let payload_bytes = shared_tokio_payload_bytes(config, diag_cap, alignment)?;

    let probe_partitions = [Partition {
        id: REGION_SHARED_TOKIO,
        capacity: Bytes::new(0),
    }];
    let control_layout = plan_control_layout_in_mojo(
        alignment,
        &probe_partitions,
        REGION_SHARED_TOKIO,
        MemoryPolicy::BoundedAllocation,
    )?;
    let control_span = crate::allocator::align_up(control_layout.size(), alignment)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let total_region_bytes = Bytes::new(
        crate::allocator::align_up(
            payload_bytes
                .get()
                .checked_add(control_span)
                .ok_or(MemoryError::ArithmeticOverflow)?,
            alignment,
        )
        .ok_or(MemoryError::ArithmeticOverflow)?,
    );

    let partitions = [Partition {
        id: REGION_SHARED_TOKIO,
        capacity: total_region_bytes,
    }];
    plan_layout_in_mojo(
        total_region_bytes.get(),
        alignment,
        &partitions,
        REGION_SHARED_TOKIO,
        MemoryPolicy::BoundedAllocation,
    )
}

/// Cloneable shared handle to ONE consumer-owned `effect_tokio::RuntimeOwner` + `TokioProviders`.
///
/// Created either from `AsgiRustRuntime::shared_tokio_handle()` (when running inside an ASGI
/// server) or from `StandaloneTokioRuntime::shared_handle()` (when using `effect_sql` /
/// `effect_otel` standalone without HTTP).
pub struct SharedTokioHandle {
    pub runtime: RuntimeOwner,
    pub providers: RegionalOwner<TokioProviders, RegionAllocator<'static>>,
    pub cancellation: Cancellation,
    pub diagnostics: Option<PreparedDiagnostics>,
    pub timer_frames: Option<FramePool<'static>>,
    pub blocking_admission_limit: u32,
    pub task_admission_limit: u32,
}

impl SharedTokioHandle {
    /// Clone this shared runtime handle using checked regional retention (ZERO global-heap allocs).
    ///
    /// # Errors
    /// Propagates `BridgeStatus` if regional owner limits are exceeded.
    pub fn try_clone(&self) -> Result<Self, BridgeStatus> {
        let timer_frames = match &self.timer_frames {
            Some(pool) => Some(pool.try_clone().map_err(BridgeStatus::from_memory)?),
            None => None,
        };
        Ok(Self {
            runtime: self
                .runtime
                .try_clone()
                .map_err(BridgeStatus::from_memory)?,
            providers: self
                .providers
                .try_clone()
                .map_err(BridgeStatus::from_memory)?,
            cancellation: self
                .cancellation
                .try_clone()
                .map_err(BridgeStatus::from_memory)?,
            diagnostics: self
                .diagnostics
                .as_ref()
                .map(PreparedDiagnostics::try_clone)
                .transpose()
                .map_err(BridgeStatus::from_memory)?,
            timer_frames,
            blocking_admission_limit: self.blocking_admission_limit,
            task_admission_limit: self.task_admission_limit,
        })
    }

    #[must_use]
    pub fn handle(&self) -> &tokio::runtime::Handle {
        self.runtime.handle()
    }

    /// Drive `fut` to completion safely whether already inside a Tokio worker (`block_in_place`)
    /// or outside Tokio (`runtime.block_on`), deduplicating the pattern across all sibling bridges.
    pub fn block_on_safe<F: Future>(&self, fut: F) -> F::Output {
        if let Ok(current) = tokio::runtime::Handle::try_current() {
            tokio::task::block_in_place(|| current.block_on(fut))
        } else {
            self.runtime.block_on(fut)
        }
    }

    /// Run an `Effect<A, E, R>` synchronously via `effect! { run; ... }` safely whether inside
    /// a Tokio worker (`block_in_place`) or outside Tokio (`runtime.block_on`).
    pub fn run_effect_blocking<A, E, R>(
        &self,
        program: &Effect<A, E, R>,
        environment: Arc<R>,
    ) -> Exit<A, E>
    where
        A: Send + 'static,
        E: Send + 'static,
        R: Send + Sync + 'static,
    {
        self.block_on_safe(effect::effect! {
            run;
            program: program,
            environment: environment,
        })
    }

    /// Run an `Effect<A, E, R>` synchronously using caller-prepared regional `RunFrames` via
    /// `effect! { run_with_frames; ... }` safely whether inside a Tokio worker (`block_in_place`)
    /// or outside Tokio (`runtime.block_on`).
    pub fn run_effect_blocking_with_frames<A, E, R>(
        &self,
        program: &Effect<A, E, R>,
        environment: Arc<R>,
        frames: RunFrames,
    ) -> Exit<A, E>
    where
        A: Send + 'static,
        E: Send + 'static,
        R: Send + Sync + 'static,
    {
        self.block_on_safe(effect::effect! {
            run_with_frames;
            program: program,
            environment: environment,
            frames: frames,
        })
    }

    /// Run a cancellable `Effect<A, E, R>` synchronously using caller-prepared regional
    /// `RunFrames` via `effect! { run_cancellable_with_frames; ... }`.
    pub fn run_effect_cancellable_blocking_with_frames<A, E, R>(
        &self,
        program: &Effect<A, E, R>,
        environment: Arc<R>,
        frames: RunFrames,
    ) -> Exit<A, E>
    where
        A: Send + 'static,
        E: Send + 'static,
        R: HasCancellation + Send + Sync + 'static,
    {
        self.block_on_safe(effect::effect! {
            run_cancellable_with_frames;
            program: program,
            environment: environment,
            frames: frames,
        })
    }

    /// Reserve a region-backed cancellable Tokio sleep via `effect_tokio::TokioClock::sleep`.
    ///
    /// # Errors
    /// Returns `MemoryError::MissingRuntimeStorage` if `prepared_timers == 0`, or the
    /// regional frame/cancellation refusal error.
    pub fn sleep(
        &self,
        duration: Duration,
        cancellation: Cancellation,
    ) -> Result<ClockFuture, MemoryError> {
        self.providers
            .clock
            .sleep(duration, cancellation, self.timer_frames.as_ref())
    }
}

/// Exact frame layout for `TokioClock::sleep` frames, supplied directly by
/// `effect_tokio::TokioClock::sleep_frame_layout()`.
///
/// # Errors
/// Infallible (`Result` retained for bridge callers).
pub const fn timer_frame_layout() -> Result<Layout, MemoryError> {
    Ok(effect_tokio::TokioClock::sleep_frame_layout())
}

/// Standalone caller-owned regional `effect_tokio` runtime for non-HTTP Mojo consumers
/// (`mpkgs/effect_sql`, `mpkgs/effect_otel`, `mpkgs/effect_tracing`).
pub struct StandaloneTokioRuntime {
    pub memory: Memory<'static>,
    pub shared: SharedTokioHandle,
    signal_task: Option<tokio::task::JoinHandle<()>>,
}

impl StandaloneTokioRuntime {
    /// Exact checked minimum physical bytes required for `REGION_SHARED_TOKIO` given `config`
    /// and `alignment`.
    ///
    /// # Errors
    /// Propagates `MemoryError` on invalid configuration or arithmetic overflow.
    pub fn min_segment_bytes(
        config: &MojoTokioConfig,
        alignment: usize,
    ) -> Result<usize, MemoryError> {
        Ok(compute_shared_tokio_demand(config, alignment)?.size())
    }

    /// Create a standalone regional `effect_tokio` runtime inside consumer's dedicated Mojo segment
    /// and place the opaque runtime handle directly inside the consumer's region (zero `Box::new`).
    ///
    /// # Errors
    /// Returns `BridgeStatus` on invalid config, segment refusal, or runtime startup failure.
    pub fn create_raw(
        vtable: MojoAllocatorVTable,
        segment_bytes: usize,
        alignment: usize,
        config: MojoTokioConfig,
    ) -> Result<*mut Self, BridgeStatus> {
        let guard = VTableDropGuard::new(vtable);
        let (memory, runtime) = Self::prepare_parts(guard, segment_bytes, alignment, config)?;
        let handle_alloc = memory
            .allocator(REGION_SHARED_TOKIO)
            .map_err(BridgeStatus::from_memory)?;
        let raw = regional_into_raw(runtime, handle_alloc, REGION_SHARED_TOKIO)
            .map_err(BridgeStatus::from_memory)?;
        Ok(raw.cast::<Self>())
    }

    /// Create a standalone regional `effect_tokio` runtime directly (used by Rust tests).
    ///
    /// # Errors
    /// Returns `BridgeStatus` on invalid config, segment refusal, or runtime startup failure.
    pub fn create(
        vtable: MojoAllocatorVTable,
        segment_bytes: usize,
        alignment: usize,
        config: MojoTokioConfig,
    ) -> Result<Self, BridgeStatus> {
        let guard = VTableDropGuard::new(vtable);
        let (_, runtime) = Self::prepare_parts(guard, segment_bytes, alignment, config)?;
        Ok(runtime)
    }

    fn prepare_parts(
        guard: VTableDropGuard,
        segment_bytes: usize,
        alignment: usize,
        config: MojoTokioConfig,
    ) -> Result<(Memory<'static>, Self), BridgeStatus> {
        if config.worker_threads < MIN_WORKER_THREADS
            || config.max_blocking_threads == 0
            || config.task_admission_limit == 0
            || config.blocking_admission_limit == 0
            || config.diag_entries == 0
            || config.diag_messages == 0
            || config.diag_bytes_per_message == 0
            || config.diag_snapshots == 0
            || !alignment.is_power_of_two()
        {
            return Err(BridgeStatus::Config);
        }
        let min_bytes = Self::min_segment_bytes(&config, alignment).map_err(|err| {
            if err == MemoryError::InvalidLayout {
                BridgeStatus::Config
            } else {
                BridgeStatus::from_memory(err)
            }
        })?;
        if segment_bytes < min_bytes {
            return Err(BridgeStatus::MemoryBudget);
        }
        let vt = guard.disarm();
        let partitions = [Partition {
            id: REGION_SHARED_TOKIO,
            capacity: Bytes::new(segment_bytes),
        }];
        let memory = prepare_partitioned_segment(
            vt,
            segment_bytes,
            alignment,
            &partitions,
            REGION_SHARED_TOKIO,
            MemoryPolicy::BoundedAllocation,
        )
        .map_err(BridgeStatus::from_memory)?;

        let rt_frame = memory
            .frames(
                REGION_SHARED_TOKIO,
                1,
                Layout::new::<tokio::runtime::Runtime>(),
            )
            .and_then(|pool| pool.reserve())
            .map_err(BridgeStatus::from_memory)?;
        let workers = usize::try_from(config.worker_threads).map_err(|_| BridgeStatus::Config)?;
        let max_blocking =
            usize::try_from(config.max_blocking_threads).map_err(|_| BridgeStatus::Config)?;
        let raw_rt = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(workers)
            .max_blocking_threads(max_blocking)
            .enable_all()
            .build()
            .map_err(|_| BridgeStatus::Defect)?;
        let runtime = RuntimeOwner::Regional(rt_frame.initialize_shared(raw_rt));

        let (providers, prepared_diagnostics) = Self::prepare_providers(&memory, &runtime, config)?;

        let timer_count =
            usize::try_from(config.prepared_timers).map_err(|_| BridgeStatus::Config)?;
        let timer_frames = if timer_count > 0 {
            let layout = timer_frame_layout().map_err(BridgeStatus::from_memory)?;
            Some(
                memory
                    .frames(REGION_SHARED_TOKIO, timer_count, layout)
                    .map_err(BridgeStatus::from_memory)?,
            )
        } else {
            None
        };

        let cancel_listeners =
            shared_cancel_listeners(&config).map_err(BridgeStatus::from_memory)?;
        let cancel_pool =
            PreparedCancellationPool::prepare(&memory, REGION_SHARED_TOKIO, 1, cancel_listeners)
                .map_err(BridgeStatus::from_memory)?;
        let cancellation = cancel_pool.reserve().map_err(BridgeStatus::from_memory)?;

        let signal_task = if config.install_os_signal_cancel != 0 {
            let cancel_sig = cancellation
                .try_clone()
                .map_err(BridgeStatus::from_memory)?;
            Some(spawn_os_signal_canceller(&runtime, cancel_sig))
        } else {
            None
        };

        let _ = regional_node_layout::<Self>();
        let sealed = memory.seal();
        let mem_handle = sealed.try_clone().map_err(BridgeStatus::from_memory)?;

        Ok((
            mem_handle,
            Self {
                memory: sealed,
                shared: SharedTokioHandle {
                    runtime,
                    providers,
                    cancellation,
                    diagnostics: Some(prepared_diagnostics),
                    timer_frames,
                    blocking_admission_limit: config.blocking_admission_limit,
                    task_admission_limit: config.task_admission_limit,
                },
                signal_task,
            },
        ))
    }

    fn prepare_providers(
        memory: &effect::memory::PreparedMemory<'static>,
        runtime: &RuntimeOwner,
        config: MojoTokioConfig,
    ) -> Result<
        (
            RegionalOwner<TokioProviders, RegionAllocator<'static>>,
            PreparedDiagnostics,
        ),
        BridgeStatus,
    > {
        let task_cap = AdmissionCapacity::Bounded(
            NonZeroUsize::new(
                usize::try_from(config.task_admission_limit).map_err(|_| BridgeStatus::Config)?,
            )
            .ok_or(BridgeStatus::Config)?,
        );
        let blocking_cap = AdmissionCapacity::Bounded(
            NonZeroUsize::new(
                usize::try_from(config.blocking_admission_limit)
                    .map_err(|_| BridgeStatus::Config)?,
            )
            .ok_or(BridgeStatus::Config)?,
        );
        let task_adm = ProviderAdmission::reserve(memory, REGION_SHARED_TOKIO, 1)
            .map_err(BridgeStatus::from_memory)?
            .initialize(task_cap);
        let blocking_adm = ProviderAdmission::reserve(memory, REGION_SHARED_TOKIO, 1)
            .map_err(BridgeStatus::from_memory)?
            .initialize(blocking_cap);

        let diag_cap =
            standalone_diagnostic_capacity(&config).map_err(BridgeStatus::from_memory)?;
        let diag_entries = diag_cap.entries;
        let prepared_diagnostics = PreparedDiagnostics::prepare(
            memory,
            REGION_SHARED_TOKIO,
            diag_cap,
            DiagnosticOverflow::DiscardOldest,
        )
        .map_err(BridgeStatus::from_memory)?;
        // `crates/effect::Diagnostics` has no prepared-backed constructor and
        // `TokioProviders::with_admissions` in `crates/effect_tokio` requires `Diagnostics`.
        let providers_raw = TokioProviders::with_admissions(
            runtime.try_clone().map_err(BridgeStatus::from_memory)?,
            task_adm,
            blocking_adm,
            Diagnostics::new(
                DiagnosticCapacity::Bounded(diag_entries),
                DiagnosticOverflow::DiscardOldest,
            ),
        )
        .map_err(|_: Defect| BridgeStatus::Defect)?;
        let providers = regional_owner_in(
            providers_raw,
            memory
                .allocator(REGION_SHARED_TOKIO)
                .map_err(BridgeStatus::from_memory)?,
        )
        .map_err(BridgeStatus::from_memory)?;
        Ok((providers, prepared_diagnostics))
    }

    /// Stop task and blocking admission and await settlement using the regional `ProviderDrain`
    /// notification slots prepared in `REGION_SHARED_TOKIO` (zero global-heap allocations).
    pub fn drain_providers(&mut self) {
        if let Some(task) = self.signal_task.take() {
            task.abort();
        }
        let task_drain = self.shared.providers.tasks.stop().ok();
        let blocking_drain = self.shared.providers.blocking.stop().ok();
        self.shared.block_on_safe(async {
            if let Some(drain) = task_drain {
                let _ = drain.wait().await;
            }
            if let Some(drain) = blocking_drain {
                let _ = drain.wait().await;
            }
        });
    }
}

impl Drop for StandaloneTokioRuntime {
    fn drop(&mut self) {
        self.drain_providers();
    }
}

async fn await_os_signal() {
    #[cfg(unix)]
    {
        let mut sigterm =
            tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate()).ok();
        let mut ctrl_c = core::pin::pin!(tokio::signal::ctrl_c());
        core::future::poll_fn(|cx| {
            if ctrl_c.as_mut().poll(cx).is_ready() {
                return core::task::Poll::Ready(());
            }
            if let Some(ref mut term) = sigterm
                && term.poll_recv(cx).is_ready()
            {
                return core::task::Poll::Ready(());
            }
            core::task::Poll::Pending
        })
        .await;
    }
    #[cfg(not(unix))]
    {
        let _ = tokio::signal::ctrl_c().await;
    }
}

/// Build the Effect program that awaits `SIGINT` / `SIGTERM` and triggers `cancellation`.
pub fn os_signal_cancellation_effect(cancellation: Cancellation) -> Effect<(), (), ()> {
    let await_signal: Effect<(), (), ()> = effect::effect_future! {
        once;
        body: |_| await_os_signal(),
    };
    let cancel_step: Effect<(), (), ()> = effect::effect_sync! {
        once;
        body: move || {
            let _ = cancellation.request();
        },
    };
    effect::effect! {
        bind;
        program: await_signal,
        body: move |()| cancel_step.clone(),
    }
}

/// Spawn a lightweight OS signal listener (`SIGINT` / `SIGTERM`) triggering `cancellation`.
///
/// Runs directly on the caller's Tokio runtime without unframed global-heap `Effect` / `Arc` /
/// `Cancellation::try_new()` allocations.
#[must_use]
pub fn spawn_os_signal_canceller(
    runtime: &RuntimeOwner,
    cancellation: Cancellation,
) -> tokio::task::JoinHandle<()> {
    runtime.spawn(async move {
        await_os_signal().await;
        let _ = cancellation.request();
    })
}
