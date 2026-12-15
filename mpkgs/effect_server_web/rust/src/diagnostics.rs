//! Process diagnostics delegating directly to untouched
//! `crates/effect_server_web/src/diagnostics.rs` (`effect_server_web::diagnostics::process`).
//!
//! Runs strictly on consumer-budgeted regional `RunFrames` owned by `WebRuntimeHandle`
//! inside `REGION_WEB_HOST_EXT` — zero global-heap unframed `effect! { run; ... }`,
//! zero magic trampoline step caps, and zero silent overflow clamps.

use crate::abi::{WebProcessDiagnostics, WebStatus};
use crate::demand::{
    cancellation_pool_partition_demand, child_cancellation_groups_partition_demand,
    frame_pool_partition_demand, layout_envelope, slot_pool_partition_demand,
};
use crate::memory::REGION_WEB_HOST_EXT;
use core::future::Future;
use core::sync::atomic::{AtomicBool, Ordering};
use core::task::{Context, Poll, RawWaker, RawWakerVTable, Waker};
use effect::memory::{
    MemoryError, MetadataLock, PreparedMemory, RunFrames, SharedFrameValue, SlotPool,
};
use effect::{
    BlockingExecutor, Cancellation, Defect, Effect, EffectEnvironment, Exit, NativeContext,
    PollInstrumentation, PreparedPollInstrumentation, PreparedReceiver, ScheduledJob, TraceContext,
    effect,
};
use effect_server_web::PartitionDemand;
use effect_server_web::diagnostics::{Measurement, OperationTracker, RuntimeSnapshot};
use std::alloc::Layout;
use std::num::NonZeroUsize;
use std::sync::Arc;
use std::time::UNIX_EPOCH;

/// Exact simultaneous work frames per `effect_server_web::diagnostics::process` execution.
///
/// - `evaluate_frames`: `1` origin (`ParallelContextReservation`) + `2` terminal (`PreparedNestedReservation`)
/// - `Workflow::execute`: `1` `RegionStart` + `3` active `InstrumentationReservation` (`restore`, `invoke`, `tag`; `entry` drops before start)
/// - `dispatch_stored` (`effect_try_blocking!`): `1` action + `2` future (`FutureReservation`) + `1` completion.
const DIAG_WORK_FRAMES_PER_CALL: usize = 11;

/// Minimum non-aliasing cleanup frame count required by `RunFrames::new` (`diagnostics::process`
/// runs no cleanup finalizers, so one minimal frame satisfies pool disjointness).
const DIAG_CLEANUP_FRAMES: usize = 1;

/// Cancellation listener capacity per diagnostics run slot (`dispatch_stored` calls
/// `reserve_linked_cancellation()` which links a child cancellation onto the parent).
const DIAG_CANCEL_LISTENERS: usize = 1;

/// Synchronous blocking-provider adapter used solely to execute the single-shot
/// `effect_server_web::diagnostics::process` Effect across the synchronous C-ABI boundary.
#[derive(Default)]
struct InlineBlockingExecutor;

impl BlockingExecutor for InlineBlockingExecutor {
    fn submit(&self, job: ScheduledJob) -> Result<(), Defect> {
        job.run()
    }
}

/// Environment supplying `InlineBlockingExecutor` for synchronous process diagnostics.
#[derive(Default, EffectEnvironment)]
#[effect_environment(blocking_executor(provider = InlineBlockingExecutor, get = executor))]
struct InlineDiagnosticsEnv {
    executor: InlineBlockingExecutor,
}

/// Compiler-measured upper-bound mirror of `effect::job::Completion<RuntimeSnapshot, io::Error>`.
type DiagCompletionLayout =
    MetadataLock<(Option<Exit<RuntimeSnapshot, std::io::Error>>, Option<Waker>)>;

/// Compiler-measured upper-bound mirror of `effect::job::job_action` capture payload.
type DiagActionCaptureLayout = (
    Arc<dyn Fn(Cancellation) -> Exit<RuntimeSnapshot, std::io::Error> + Send + Sync>,
    Arc<InlineDiagnosticsEnv>,
    TraceContext,
    Option<Arc<dyn PollInstrumentation>>,
    Option<PreparedPollInstrumentation>,
    Option<SharedFrameValue<DiagCompletionLayout>>,
);

/// Compiler-measured witness future covering `effect::job::wait_for_job` and `PendingExit`
/// frame storage for `effect_server_web::diagnostics::process` (never executed).
#[allow(clippy::needless_pass_by_value)]
async fn diag_wait_witness(
    env: Arc<InlineDiagnosticsEnv>,
    _ctx: NativeContext,
) -> Exit<RuntimeSnapshot, std::io::Error> {
    let tracker = OperationTracker::new();
    let cancel: Option<Cancellation> = None;
    let submission: Result<(), Defect> = Ok(());
    let rx: Option<PreparedReceiver<Exit<RuntimeSnapshot, std::io::Error>>> = None;
    let stored: Option<SharedFrameValue<DiagCompletionLayout>> = None;
    let _ = (&env, &tracker, &submission, &stored);
    if let Some(cancel) = cancel
        && let Ok(wait) = cancel.try_cancelled()
    {
        wait.await;
    }
    if let Some(rx) = rx
        && let Ok(exit) = rx.await
    {
        return exit;
    }
    Exit::Interrupted
}

/// Exact compiler-derived work-frame layout for `diagnostics::process` under `RunFrames`.
///
/// # Errors
/// Returns `MemoryError::InvalidLayout` if any layout envelope overflows.
pub(crate) fn diag_work_frame_layout() -> Result<Layout, MemoryError> {
    let (pending, completion) =
        Effect::<RuntimeSnapshot, std::io::Error, InlineDiagnosticsEnv>::stored_exit_future_with_context_layouts(
            &diag_wait_witness,
        );
    let [owned_driver, owned_completion] =
        Effect::<RuntimeSnapshot, std::io::Error, InlineDiagnosticsEnv>::owned_run_work_layouts();
    layout_envelope(&[
        Effect::<RuntimeSnapshot, std::io::Error, InlineDiagnosticsEnv>::sync_execution_layout()?,
        owned_driver,
        owned_completion,
        pending,
        completion,
        Layout::new::<DiagCompletionLayout>(),
        Layout::new::<DiagActionCaptureLayout>(),
    ])
}

/// Exact compiler-derived cleanup-frame layout for the non-aliasing `RunFrames.cleanup` pool.
///
/// # Errors
/// Returns `MemoryError::InvalidLayout` if the layout cannot be represented.
pub(crate) fn diag_cleanup_frame_layout() -> Result<Layout, MemoryError> {
    Effect::<RuntimeSnapshot, std::io::Error, InlineDiagnosticsEnv>::sync_execution_layout()
}

/// Exact fresh-partition demand in `REGION_WEB_HOST_EXT` for `concurrency` simultaneous
/// `effect_web_diagnostics_process` calls (zero magic numbers or arbitrary cushions).
///
/// # Errors
/// Returns `MemoryError` on layout or arithmetic overflow.
pub(crate) fn diag_partition_demand(concurrency: usize) -> Result<PartitionDemand, MemoryError> {
    let Some(concurrency_nz) = NonZeroUsize::new(concurrency) else {
        return Ok(PartitionDemand::ZERO);
    };
    let work_frames = concurrency
        .checked_mul(DIAG_WORK_FRAMES_PER_CALL)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    slot_pool_partition_demand::<()>(concurrency)?
        .checked_add(frame_pool_partition_demand(
            work_frames,
            diag_work_frame_layout()?,
            0,
        )?)?
        .checked_add(frame_pool_partition_demand(
            DIAG_CLEANUP_FRAMES,
            diag_cleanup_frame_layout()?,
            0,
        )?)?
        .checked_add(cancellation_pool_partition_demand(
            concurrency,
            DIAG_CANCEL_LISTENERS,
        )?)?
        .checked_add(child_cancellation_groups_partition_demand(
            concurrency,
            DIAG_CANCEL_LISTENERS,
            concurrency_nz,
            NonZeroUsize::MIN,
        )?)
}

/// Regional execution storage prepared once inside `WebRuntimeHandle` for synchronous
/// `effect_web_diagnostics_process` sampling (zero per-call heap allocations).
pub(crate) struct DiagExecutionStorage {
    permits: SlotPool<'static, ()>,
    frames: RunFrames,
    env: Arc<InlineDiagnosticsEnv>,
    tracker: OperationTracker,
}

impl DiagExecutionStorage {
    /// Prepare regional diagnostics `RunFrames` inside `REGION_WEB_HOST_EXT` for `concurrency`
    /// simultaneous process diagnostics calls.
    ///
    /// # Errors
    /// Propagates `MemoryError` if `REGION_WEB_HOST_EXT` lacks space or `concurrency == 0`.
    pub(crate) fn prepare(
        memory: &PreparedMemory<'static>,
        concurrency: usize,
    ) -> Result<Self, MemoryError> {
        let concurrency_nz = NonZeroUsize::new(concurrency).ok_or(MemoryError::InvalidLayout)?;
        let work_frames = concurrency
            .checked_mul(DIAG_WORK_FRAMES_PER_CALL)
            .ok_or(MemoryError::ArithmeticOverflow)?;
        let permits = memory.slots(REGION_WEB_HOST_EXT, concurrency, |_| Ok(()))?;
        let work = memory.frames(REGION_WEB_HOST_EXT, work_frames, diag_work_frame_layout()?)?;
        let cleanup = memory.frames(
            REGION_WEB_HOST_EXT,
            DIAG_CLEANUP_FRAMES,
            diag_cleanup_frame_layout()?,
        )?;
        let frames = RunFrames::new(work, cleanup)?
            .with_cancellation(
                memory,
                REGION_WEB_HOST_EXT,
                concurrency,
                DIAG_CANCEL_LISTENERS,
            )?
            .with_child_cancellation_groups(
                memory,
                REGION_WEB_HOST_EXT,
                concurrency,
                DIAG_CANCEL_LISTENERS,
                concurrency_nz,
                NonZeroUsize::MIN,
            )?;
        Ok(Self {
            permits,
            frames,
            env: Arc::new(InlineDiagnosticsEnv::default()),
            tracker: OperationTracker::new(),
        })
    }

    /// Sample process CPU time and peak resident bytes on this regional execution storage.
    ///
    /// # Errors
    /// Returns `WebStatus::Memory*` if regional slots are exhausted, `WebStatus::NativeIo` on OS
    /// diagnostics failure or timestamp/CPU conversion overflow, or `WebStatus::Defect` on
    /// unexpected Effect exit.
    pub(crate) fn sample(&self) -> Result<WebProcessDiagnostics, WebStatus> {
        let _permit = self
            .permits
            .try_checkout()
            .map_err(WebStatus::from_memory)?;
        let frames = self.frames.try_clone().map_err(WebStatus::from_memory)?;
        let tracker = self.tracker.try_clone().map_err(WebStatus::from_memory)?;
        let program = effect_server_web::diagnostics::process::<InlineDiagnosticsEnv>(tracker);
        poll_inline_diagnostics(&program, Arc::clone(&self.env), frames)
    }
}

/// Project an `effect_server_web::diagnostics::RuntimeSnapshot` into C-ABI `WebProcessDiagnostics`.
fn project_snapshot(snapshot: &RuntimeSnapshot) -> Result<WebProcessDiagnostics, WebStatus> {
    let elapsed = snapshot
        .at
        .duration_since(UNIX_EPOCH)
        .map_err(|_| WebStatus::NativeIo)?;
    let unix_timestamp_ms = u64::try_from(elapsed.as_millis()).map_err(|_| WebStatus::NativeIo)?;

    // Untouched `effect_server_web::diagnostics::RuntimeSnapshot` reports combined
    // user + system process CPU time in `snapshot.cpu` (`Measurement<Duration>`).
    // Placing total CPU microseconds in `user_cpu_micros` with `system_cpu_micros = 0`
    // preserves the 56-byte C-ABI struct and keeps Mojo's `total_cpu_micros()` exact.
    let (user_cpu_micros, cpu_available) = match snapshot.cpu {
        Measurement::Available(cpu) => (
            u64::try_from(cpu.as_micros()).map_err(|_| WebStatus::NativeIo)?,
            1,
        ),
        Measurement::Unavailable(_) => (0, 0),
    };

    let (peak_resident_bytes, rss_available) = match snapshot.peak_resident_bytes {
        Measurement::Available(bytes) => (bytes, 1),
        Measurement::Unavailable(_) => (0, 0),
    };

    Ok(WebProcessDiagnostics {
        user_cpu_micros,
        system_cpu_micros: 0,
        peak_resident_bytes,
        voluntary_ctx_switches: 0,
        involuntary_ctx_switches: 0,
        unix_timestamp_ms,
        process_id: snapshot.process_id,
        cpu_available,
        rss_available,
        pad0: [0; 2],
    })
}

/// Clone a stack-borrowed progress-flag `RawWaker`.
unsafe fn flag_waker_clone(ptr: *const ()) -> RawWaker {
    RawWaker::new(ptr, &FLAG_WAKER_VTABLE)
}

/// Set the stack-borrowed progress flag when the Effect trampoline self-wakes.
unsafe fn flag_waker_wake(ptr: *const ()) {
    if !ptr.is_null() {
        // SAFETY: `ptr` points to the stack-pinned `AtomicBool` inside `poll_inline_diagnostics`,
        // which strictly outlives the pinned Effect future and every cloned `Waker`.
        unsafe { &*ptr.cast::<AtomicBool>() }.store(true, Ordering::Release);
    }
}

/// No-op drop for stack-borrowed progress-flag `RawWaker`.
const unsafe fn flag_waker_drop(_ptr: *const ()) {}

/// Static `RawWakerVTable` driving zero-allocation synchronous trampoline polling.
static FLAG_WAKER_VTABLE: RawWakerVTable = RawWakerVTable::new(
    flag_waker_clone,
    flag_waker_wake,
    flag_waker_wake,
    flag_waker_drop,
);

/// Drive a single-shot synchronous `diagnostics::process` Effect framed in regional `RunFrames`
/// without any arbitrary step-cap constant or global-heap waker allocation.
fn poll_inline_diagnostics(
    program: &Effect<RuntimeSnapshot, std::io::Error, InlineDiagnosticsEnv>,
    env: Arc<InlineDiagnosticsEnv>,
    frames: RunFrames,
) -> Result<WebProcessDiagnostics, WebStatus> {
    // Declared before `fut` and `waker` so LIFO drop order guarantees `woken` outlives both.
    let woken = AtomicBool::new(false);
    // SAFETY: `FLAG_WAKER_VTABLE` only reads/writes `woken` while this stack frame is active,
    // and `fut` + `waker` drop strictly before `woken`.
    let waker = unsafe {
        Waker::from_raw(RawWaker::new(
            core::ptr::from_ref(&woken).cast::<()>(),
            &FLAG_WAKER_VTABLE,
        ))
    };
    let mut cx = Context::from_waker(&waker);
    let mut fut = core::pin::pin!(effect! {
        run_with_frames;
        program: program,
        environment: env,
        frames: frames,
    });

    loop {
        woken.store(false, Ordering::Release);
        match fut.as_mut().poll(&mut cx) {
            Poll::Ready(Exit::Success(snapshot)) => return project_snapshot(&snapshot),
            Poll::Ready(Exit::Fail(_)) => return Err(WebStatus::NativeIo),
            Poll::Ready(Exit::Die(_) | Exit::Interrupted | Exit::FinalizationFailed(_)) => {
                return Err(WebStatus::Defect);
            }
            Poll::Pending => {
                if !woken.load(Ordering::Acquire) {
                    return Err(WebStatus::Defect);
                }
            }
        }
    }
}
