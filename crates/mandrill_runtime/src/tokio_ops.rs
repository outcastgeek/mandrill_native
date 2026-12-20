//! `crates/effect_tokio` clock, prepared timer, and blocking offload operations.
//!
//! Strictly enforces the Zero-Foreign-Thread-Callback invariant:
//! - Prepared timers reserve pinned native `tokio::time::Sleep` frames inside `REGION_TOKIO`
//!   via `PreparedTokioClock::reserve_sleep` and deliver `MandrillEventKind::TimerFired` onto
//!   the regional `EventRing`.
//! - Blocking file reads execute via `effect_try_blocking!` on `MandrillRuntimeEnv`'s
//!   `TokioBlocking` provider, store bounded result bytes inside `TokioOpsState`, and deliver
//!   `MandrillEventKind::BlockingOpComplete` onto `EventRing`.

use crate::abi::{MandrillEvent, MandrillEventKind, MandrillStatus};
use crate::event_ring::EventRing;
use crate::runtime::MandrillRuntimeEnv;
use chrono::Utc;
use core::time::Duration;
use effect::memory::MemoryError;
use effect::{
    Cancellation, ClockError, Defect, DefectKind, Effect, Exit, LibraryDefect, effect,
    effect_try_blocking, effect_try_future,
};
use effect_tokio::{PreparedTokioClockError, PreparedTokioSleep, RuntimeOwner};
use futures_util::future::{Either, select};
use std::collections::BTreeMap;
use std::fs::File;
use std::io::{ErrorKind, Read as _};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};

/// Standard POSIX 4 KiB OS page / `PIPE_BUF` blocking read chunk size.
const BLOCKING_IO_CHUNK_BYTES: usize = 4_096;

/// Shared result storage for completed `TokioBlocking` operations.
struct BlockingResultStore {
    /// Monotonic handle allocator (`>= 1`).
    next_id: AtomicU64,
    /// Completed pinned byte payloads keyed by `handle_id`.
    results: Mutex<BTreeMap<u64, Box<[u8]>>>,
}

impl BlockingResultStore {
    /// Create an empty blocking result store.
    const fn new() -> Self {
        Self {
            next_id: AtomicU64::new(1),
            results: Mutex::new(BTreeMap::new()),
        }
    }

    /// Insert completed bytes into pinned storage and return `(handle_id, payload_ptr, payload_len)`.
    fn insert(&self, bytes: Vec<u8>) -> (u64, *const u8, u32) {
        let mut id = self.next_id.fetch_add(1, Ordering::Relaxed);
        if id == 0 {
            id = self.next_id.fetch_add(1, Ordering::Relaxed);
        }
        let boxed = bytes.into_boxed_slice();
        let payload_len = u32::try_from(boxed.len()).unwrap_or(u32::MAX);
        let payload_ptr = if boxed.is_empty() {
            core::ptr::null()
        } else {
            boxed.as_ptr()
        };
        let mut guard = self
            .results
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        guard.insert(id, boxed);
        drop(guard);
        (id, payload_ptr, payload_len)
    }

    /// Remove and return the completed payload for `handle_id`.
    fn take(&self, handle_id: u64) -> Option<Vec<u8>> {
        let mut guard = self
            .results
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let entry = guard.remove(&handle_id).map(std::convert::Into::into);
        drop(guard);
        entry
    }

    /// Clear every retained blocking result buffer on shutdown.
    fn clear(&self) {
        let mut guard = self
            .results
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        guard.clear();
        drop(guard);
    }
}

/// `effect_tokio` operational state owned inside `MandrillRuntimeInner`.
pub struct TokioOpsState {
    /// Shared store of completed `TokioBlocking` byte buffers.
    blocking_results: Arc<BlockingResultStore>,
}

impl Default for TokioOpsState {
    fn default() -> Self {
        Self::new()
    }
}

impl TokioOpsState {
    /// Create a fresh `TokioOpsState`.
    #[must_use]
    pub(crate) fn new() -> Self {
        Self {
            blocking_results: Arc::new(BlockingResultStore::new()),
        }
    }

    /// Read elapsed monotonic nanoseconds from `MandrillRuntimeEnv`'s `PreparedTokioClock`.
    #[must_use]
    pub(crate) fn clock_now_ns(env: &MandrillRuntimeEnv) -> u64 {
        u64::try_from(env.prepared_clock.now().as_nanos()).unwrap_or(u64::MAX)
    }

    /// Read current wall-clock UTC time as signed Unix epoch milliseconds.
    #[must_use]
    pub(crate) fn clock_utc_ms() -> i64 {
        Utc::now().timestamp_millis()
    }

    /// Reserve a pinned regional timer frame on `PreparedTokioClock` and schedule a cancellable
    /// `Effect` task on `rt_owner` that pushes `MandrillEventKind::TimerFired` onto `EventRing`.
    ///
    /// Returns `MandrillStatus::NoSlot` synchronously if all `tokio_timers` frames are occupied,
    /// or `MandrillStatus::Cancelled` if root cancellation has already been requested.
    pub(crate) fn submit_timer(
        env: &Arc<MandrillRuntimeEnv>,
        rt_owner: &RuntimeOwner,
        op_id: u64,
        delay_ms: u64,
    ) -> MandrillStatus {
        if env.cancellation.is_requested() {
            return MandrillStatus::Cancelled;
        }
        let prepared_sleep = match env
            .prepared_clock
            .reserve_sleep(Duration::from_millis(delay_ms))
        {
            Ok(sleep) => sleep,
            Err(err) => return map_clock_error(&err),
        };
        let queue = match env.event_ring.try_clone_queue() {
            Ok(q) => q,
            Err(err) => {
                drop(prepared_sleep);
                return map_memory_error(err);
            }
        };

        let env_clone = Arc::clone(env);
        let timer_effect: Effect<(), MandrillStatus, MandrillRuntimeEnv> = effect_try_future! {
            once;
            body: move |cancel| async move {
                await_prepared_sleep(prepared_sleep, cancel).await
            },
        };

        env.spawn_tracked(rt_owner, async move {
            let outcome = effect! {
                run_cancellable;
                program: timer_effect,
                environment: env_clone,
            }
            .await;

            let status = match outcome {
                Exit::Success(()) => MandrillStatus::Ok,
                Exit::Fail(status) => status,
                Exit::Interrupted => MandrillStatus::Cancelled,
                Exit::Die(defect) => map_defect_status(&defect),
                Exit::FinalizationFailed(_) => MandrillStatus::InternalDefect,
            };

            let event = MandrillEvent {
                kind: MandrillEventKind::TimerFired as u32,
                status: status.as_i32(),
                op_id,
                resource_id: 0,
                aux_id: 0,
                flags: 0,
                payload_len: 0,
                payload_ptr: core::ptr::null(),
                trace_id_hi: 0,
                trace_id_lo: 0,
            };
            let _ = EventRing::push_async(queue, event).await;
        })
    }

    /// Offload a bounded file read through `TokioBlocking` (`effect_try_blocking!`), store its
    /// bytes under a handle inside `TokioOpsState`, and deliver `MandrillEventKind::BlockingOpComplete`
    /// onto `EventRing` (zero Tokio -> SBCL callbacks).
    ///
    /// Rejects empty `path` or `max_bytes == 0` with `MandrillStatus::InvalidArg`.
    pub(crate) fn submit_blocking_file_read(
        &self,
        env: &Arc<MandrillRuntimeEnv>,
        rt_owner: &RuntimeOwner,
        op_id: u64,
        path: &str,
        max_bytes: usize,
    ) -> MandrillStatus {
        if path.is_empty() || max_bytes == 0 {
            return MandrillStatus::InvalidArg;
        }
        if env.cancellation.is_requested() {
            return MandrillStatus::Cancelled;
        }
        let queue = match env.event_ring.try_clone_queue() {
            Ok(q) => q,
            Err(err) => return map_memory_error(err),
        };

        let path_owned = PathBuf::from(path);
        let store = Arc::clone(&self.blocking_results);
        let env_clone = Arc::clone(env);

        let read_effect: Effect<Vec<u8>, MandrillStatus, MandrillRuntimeEnv> =
            effect_try_blocking! {
                once;
                body: move |cancel| read_file_bounded(&path_owned, max_bytes, &cancel),
            };

        env.spawn_tracked(rt_owner, async move {
            let outcome = effect! {
                run_cancellable;
                program: read_effect,
                environment: env_clone,
            }
            .await;

            let (event, stored_handle) = match outcome {
                Exit::Success(bytes) => {
                    let (handle_id, payload_ptr, payload_len) = store.insert(bytes);
                    (
                        MandrillEvent {
                            kind: MandrillEventKind::BlockingOpComplete as u32,
                            status: MandrillStatus::Ok.as_i32(),
                            op_id,
                            resource_id: handle_id,
                            aux_id: 0,
                            flags: 0,
                            payload_len,
                            payload_ptr,
                            trace_id_hi: 0,
                            trace_id_lo: 0,
                        },
                        Some(handle_id),
                    )
                }
                Exit::Fail(status) => (blocking_error_event(op_id, status), None),
                Exit::Interrupted => (blocking_error_event(op_id, MandrillStatus::Cancelled), None),
                Exit::Die(defect) => {
                    (blocking_error_event(op_id, map_defect_status(&defect)), None)
                }
                Exit::FinalizationFailed(_) => (
                    blocking_error_event(op_id, MandrillStatus::InternalDefect),
                    None,
                ),
            };

            let pushed = EventRing::push_async(queue, event).await;
            if pushed != MandrillStatus::Ok
                && let Some(handle_id) = stored_handle
            {
                let _ = store.take(handle_id);
            }
        })
    }

    /// Release a completed blocking result handle and free its stored bytes.
    pub(crate) fn release_blocking_result(&self, handle_id: u64) -> MandrillStatus {
        if self.blocking_results.take(handle_id).is_some() {
            MandrillStatus::Ok
        } else {
            MandrillStatus::NotFound
        }
    }

    /// Deterministically drop all retained blocking result buffers during runtime teardown.
    pub(crate) fn clear_all(&self) {
        self.blocking_results.clear();
    }
}

/// Drive a reserved `PreparedTokioSleep` racing cooperatively against `cancel`.
async fn await_prepared_sleep(
    prepared_sleep: PreparedTokioSleep,
    cancel: Cancellation,
) -> Result<(), MandrillStatus> {
    if cancel.is_requested() {
        drop(prepared_sleep);
        return Err(MandrillStatus::Cancelled);
    }
    let outcome = {
        let cancel_fut = core::pin::pin!(cancel.cancelled());
        let sleep_fut = core::pin::pin!(prepared_sleep);
        match select(cancel_fut, sleep_fut).await {
            Either::Left((_cancelled, _sleep)) => Err(MandrillStatus::Cancelled),
            Either::Right((Ok(_tick), _cancel_wait)) => Ok(()),
            Either::Right((Err(err), _cancel_wait)) => Err(map_clock_error(&err)),
        }
    };
    if outcome.is_ok() && cancel.is_requested() {
        return Err(MandrillStatus::Cancelled);
    }
    outcome
}

/// Read a file on a `TokioBlocking` worker strictly within `max_bytes` and cooperative `cancel`.
fn read_file_bounded(
    path: &Path,
    max_bytes: usize,
    cancel: &Cancellation,
) -> Result<Vec<u8>, MandrillStatus> {
    if cancel.is_requested() {
        return Err(MandrillStatus::Cancelled);
    }
    let mut file = File::open(path).map_err(|err| map_io_error_kind(err.kind()))?;
    if let Ok(meta) = file.metadata()
        && meta.is_file()
        && meta.len() > u64::try_from(max_bytes).unwrap_or(u64::MAX)
    {
        return Err(MandrillStatus::MemoryUnderbudget);
    }

    let mut out = Vec::new();
    let mut chunk = [0_u8; BLOCKING_IO_CHUNK_BYTES];
    loop {
        if cancel.is_requested() {
            return Err(MandrillStatus::Cancelled);
        }
        let remaining = max_bytes
            .checked_sub(out.len())
            .ok_or(MandrillStatus::MemoryUnderbudget)?;
        let want = if remaining == 0 {
            1
        } else if remaining < chunk.len() {
            remaining
        } else {
            chunk.len()
        };
        let Some(dest) = chunk.get_mut(..want) else {
            return Err(MandrillStatus::InternalDefect);
        };
        let n = file
            .read(dest)
            .map_err(|err| map_io_error_kind(err.kind()))?;
        if n == 0 {
            break;
        }
        if remaining == 0 {
            return Err(MandrillStatus::MemoryUnderbudget);
        }
        let Some(read_bytes) = chunk.get(..n) else {
            return Err(MandrillStatus::InternalDefect);
        };
        out.try_reserve(n)
            .map_err(|_| MandrillStatus::MemoryUnderbudget)?;
        out.extend_from_slice(read_bytes);
    }
    Ok(out)
}

/// Construct an error `BlockingOpComplete` event with zero resource handle.
const fn blocking_error_event(op_id: u64, status: MandrillStatus) -> MandrillEvent {
    MandrillEvent {
        kind: MandrillEventKind::BlockingOpComplete as u32,
        status: status.as_i32(),
        op_id,
        resource_id: 0,
        aux_id: 0,
        flags: 0,
        payload_len: 0,
        payload_ptr: core::ptr::null(),
        trace_id_hi: 0,
        trace_id_lo: 0,
    }
}

/// Map `std::io::ErrorKind` without wildcard enum match arms.
fn map_io_error_kind(kind: ErrorKind) -> MandrillStatus {
    if kind == ErrorKind::NotFound {
        MandrillStatus::NotFound
    } else if kind == ErrorKind::PermissionDenied {
        MandrillStatus::Forbidden
    } else if kind == ErrorKind::InvalidInput {
        MandrillStatus::InvalidArg
    } else if kind == ErrorKind::TimedOut {
        MandrillStatus::Timeout
    } else {
        MandrillStatus::IoError
    }
}

/// Map an `Effect` defect (including provider admission saturation or shutdown) to `MandrillStatus`.
fn map_defect_status(defect: &Defect) -> MandrillStatus {
    let kind = defect.kind();
    if kind == DefectKind::Library(LibraryDefect::ProviderCapacityFull) {
        MandrillStatus::NoSlot
    } else if kind == DefectKind::Library(LibraryDefect::ProviderClosed) {
        MandrillStatus::Closed
    } else if let Some(mem_err) = defect.memory_error() {
        map_memory_error(mem_err)
    } else {
        MandrillStatus::InternalDefect
    }
}

/// Exhaustively map `PreparedTokioClockError` into a stable `MandrillStatus`.
const fn map_clock_error(err: &PreparedTokioClockError) -> MandrillStatus {
    match err {
        PreparedTokioClockError::Clock(ClockError::Interrupted) => MandrillStatus::Cancelled,
        PreparedTokioClockError::Clock(ClockError::Overflow) => MandrillStatus::InvalidArg,
        PreparedTokioClockError::Clock(ClockError::Defect(_)) => MandrillStatus::InternalDefect,
        PreparedTokioClockError::Memory(mem_err) => map_memory_error(*mem_err),
    }
}

/// Exhaustively map `effect::memory::MemoryError` into a stable `MandrillStatus`.
const fn map_memory_error(err: MemoryError) -> MandrillStatus {
    match err {
        MemoryError::BudgetExceeded { .. }
        | MemoryError::Exhausted { .. }
        | MemoryError::ValueTooLarge { .. }
        | MemoryError::BackingAllocationFailed
        | MemoryError::BackingExceedsBudget { .. }
        | MemoryError::CollectionReservationFailed => MandrillStatus::MemoryUnderbudget,
        MemoryError::NoSlot | MemoryError::OwnerLimit | MemoryError::CapacityExceeded { .. } => {
            MandrillStatus::NoSlot
        }
        MemoryError::Closed => MandrillStatus::Closed,
        MemoryError::InvalidLayout
        | MemoryError::InvalidRange
        | MemoryError::InvalidUtf8Boundary
        | MemoryError::ArithmeticOverflow => MandrillStatus::InvalidArg,
        MemoryError::Busy => MandrillStatus::Conflict,
        MemoryError::MissingRuntimeStorage
        | MemoryError::UnsupportedRunContract
        | MemoryError::ConstructionAlreadyBound
        | MemoryError::ConstructionUnbound
        | MemoryError::ConstructionDuplicateKey(_)
        | MemoryError::ConstructionMissingKey(_)
        | MemoryError::ConstructionTypeMismatch(_)
        | MemoryError::ConstructionAlreadyClaimed(_)
        | MemoryError::ControlPoolAlias
        | MemoryError::DuplicateRegion(_)
        | MemoryError::UnknownRegion(_)
        | MemoryError::UnsupportedAlignment { .. }
        | MemoryError::Sealed
        | MemoryError::NotSealed
        | MemoryError::PreparedOnly => MandrillStatus::InternalDefect,
    }
}
