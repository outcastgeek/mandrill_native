//! Non-blocking async Identity operations driven on `SharedTokioHandle` and `MojoWakeSlot`.
//!
//! - Regional `IdentityOpSlot` (`RegionalOwner`) and regional `IdentityResultBuf` / `IdentityOpHandle`
//!   FFI pointers residing strictly inside `REGION_ID_META` (ZERO global-heap `Box` / `Arc` handles).
//! - 0% idle CPU wakeups, cancellation safety, zero duplicate Tokio runtimes, and automatic
//!   `zeroize::Zeroize` scrubbing on drop for sensitive result buffers.

use crate::abi::{IdentityOpOutcome, IdentityStatus};
use crate::memory::REGION_ID_META;
use crate::service::{IdentityBridgeInner, IdentityEffectEnv, IdentityStatusOrError};
use core::mem::DropGuard;
use effect::memory::{
    Buffer, MemoryError, MetadataLock, PreparedMemory, RegionAllocator, RegionalOwner,
};
use effect::{Effect, effect_drop_guard};
use mojo_effect_bridge::abi::{MojoSlice, MojoWakeFn};
use mojo_effect_bridge::allocator::{regional_from_raw, regional_into_raw, regional_owner_in};
use mojo_effect_bridge::wake::{MojoWakeSlot, MojoWaker};
use std::alloc::Layout;
use std::ffi::c_void;
use std::future::Future;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use zeroize::Zeroize;

/// Single field entry inside `IdentityResultBuf`, supporting both caller-owned byte buffers and
/// zero-copy regional `Buffer<'static>` allocations formatted via `effect::memory_write!`.
pub enum ResultField {
    Owned(Vec<u8>),
    Regional(Buffer<'static>),
}

impl ResultField {
    #[must_use]
    pub const fn empty() -> Self {
        Self::Owned(Vec::new())
    }

    #[must_use]
    pub const fn owned(bytes: Vec<u8>) -> Self {
        Self::Owned(bytes)
    }

    #[must_use]
    pub const fn regional(buffer: Buffer<'static>) -> Self {
        Self::Regional(buffer)
    }

    #[must_use]
    pub fn as_slice(&self) -> &[u8] {
        match self {
            Self::Owned(buf) => buf.as_slice(),
            Self::Regional(buf) => buf.as_slice(),
        }
    }

    fn scrub(&mut self) {
        match self {
            Self::Owned(buf) => buf.zeroize(),
            Self::Regional(buf) => buf.clear_zeroed(),
        }
    }
}

/// Opaque result buffer carrying up to 4 UTF-8 / byte fields returned by an Identity workflow.
///
/// Marked `sensitive = true` zeroes every field on `Drop` (via `zeroize::Zeroize` for owned byte
/// fields and `Buffer::clear_zeroed` for regional `Text`/`Buffer` fields) so returned tokens,
/// recovery codes, TOTP secrets, or cookies are scrubbed from memory immediately on release.
pub struct IdentityResultBuf {
    fields: [ResultField; 4],
    sensitive: bool,
}

impl IdentityResultBuf {
    #[must_use]
    pub fn new(fields: [Vec<u8>; 4], sensitive: bool) -> Self {
        let [f0, f1, f2, f3] = fields;
        Self {
            fields: [
                ResultField::Owned(f0),
                ResultField::Owned(f1),
                ResultField::Owned(f2),
                ResultField::Owned(f3),
            ],
            sensitive,
        }
    }

    #[must_use]
    pub const fn from_fields(fields: [ResultField; 4], sensitive: bool) -> Self {
        Self { fields, sensitive }
    }

    #[must_use]
    pub const fn single(value: Vec<u8>, sensitive: bool) -> Self {
        Self::from_fields(
            [
                ResultField::Owned(value),
                ResultField::empty(),
                ResultField::empty(),
                ResultField::empty(),
            ],
            sensitive,
        )
    }

    #[must_use]
    pub const fn single_field(value: ResultField, sensitive: bool) -> Self {
        Self::from_fields(
            [
                value,
                ResultField::empty(),
                ResultField::empty(),
                ResultField::empty(),
            ],
            sensitive,
        )
    }

    #[must_use]
    pub const fn pair(first: Vec<u8>, second: Vec<u8>, sensitive: bool) -> Self {
        Self::from_fields(
            [
                ResultField::Owned(first),
                ResultField::Owned(second),
                ResultField::empty(),
                ResultField::empty(),
            ],
            sensitive,
        )
    }

    #[must_use]
    pub fn field_slice(&self, index: usize) -> MojoSlice {
        self.fields.get(index).map_or_else(MojoSlice::empty, |buf| {
            MojoSlice::from_bytes(buf.as_slice())
        })
    }

    /// Place this result buffer directly inside `REGION_ID_META` via `regional_into_raw`
    /// (zero global-heap `Box::new`).
    ///
    /// # Errors
    /// Propagates `MemoryError` if `REGION_ID_META` cannot accommodate `RegionalNode<Self>`.
    pub fn into_regional_raw(
        self,
        memory: &PreparedMemory<'static>,
    ) -> Result<*mut c_void, MemoryError> {
        let alloc = memory.allocator(REGION_ID_META)?;
        regional_into_raw(self, alloc, REGION_ID_META)
    }
}

impl Drop for IdentityResultBuf {
    fn drop(&mut self) {
        if self.sensitive {
            for buf in &mut self.fields {
                buf.scrub();
            }
        }
    }
}

/// Regional shared completion state for one in-flight `IdentityOpHandle`.
pub struct IdentityOpSlot {
    done: AtomicBool,
    cancelled: AtomicBool,
    outcome: MetadataLock<Option<IdentityOpOutcome>>,
    waker: MojoWakeSlot,
}

/// Exact `RegionalOwner` layout for `IdentityOpSlot` (used by `demand.rs`).
#[must_use]
pub const fn op_slot_owner_layout() -> Layout {
    RegionalOwner::<IdentityOpSlot, RegionAllocator<'static>>::layout()
}

/// Guard keeping `_bridge` alive strictly after `slot` drops inside the spawned Tokio task.
struct TaskOpGuard {
    slot: RegionalOwner<IdentityOpSlot, RegionAllocator<'static>>,
    _bridge: Arc<IdentityBridgeInner>,
}

/// Inner fields for `IdentityOpHandle` guarded by `effect_drop_guard!`.
///
/// Field drop order drops `join` -> `slot` -> `_bridge`, guaranteeing the regional `IdentityOpSlot`
/// returns to `REGION_ID_META` strictly before `_bridge` can drop `PreparedMemory`.
struct IdentityOpInner {
    join: MetadataLock<Option<tokio::task::JoinHandle<()>>>,
    slot: RegionalOwner<IdentityOpSlot, RegionAllocator<'static>>,
    _bridge: Arc<IdentityBridgeInner>,
}

fn cleanup_identity_op(inner: IdentityOpInner) {
    let IdentityOpInner {
        join,
        slot,
        _bridge: bridge,
    } = inner;
    slot.cancelled.store(true, Ordering::Release);
    slot.waker.clear();
    let join_handle = join.with(Option::take);
    if let Some(handle) = join_handle {
        handle.abort();
    }
    // If an uncollected regional `IdentityResultBuf` remained in the slot, free & zeroize it cleanly.
    let leftover = slot.outcome.with(Option::take);
    if let Some(outcome) = leftover
        && !outcome.result_handle.is_null()
    {
        // SAFETY: `result_handle` was created by `IdentityResultBuf::into_regional_raw` and never taken.
        drop(unsafe { regional_from_raw::<IdentityResultBuf>(outcome.result_handle) });
    }
    // Drop explicitly in order: `join` -> `slot` -> `bridge`.
    drop(join);
    drop(slot);
    drop(bridge);
}

/// Non-blocking handle for an in-flight Identity workflow executing on `SharedTokioHandle`.
///
/// Backed by `effect_drop_guard!` (ZERO manual `impl Drop`) so cancellation, task abort,
/// uncollected regional `IdentityResultBuf` zeroization, and regional `IdentityOpSlot` reclamation
/// always execute strictly before `_bridge` drops `PreparedMemory`.
pub struct IdentityOpHandle {
    inner: DropGuard<IdentityOpInner, fn(IdentityOpInner)>,
}

impl IdentityOpHandle {
    /// Spawn a lazy `Effect<IdentityOpOutcome, IdentityStatusOrError, IdentityEffectEnv>` on
    /// `bridge.tokio.runtime`, executing it ONCE on consumer's regional `RunFrames` via
    /// `effect! { run_cancellable_with_frames; ... }` and notifying `wake_ctx` upon settlement.
    ///
    /// # Errors
    /// Returns `IdentityStatus` if `REGION_ID_META` cannot admit `IdentityOpSlot`.
    pub fn spawn_effect(
        bridge: &Arc<IdentityBridgeInner>,
        wake_ctx: *mut c_void,
        wake_fn: Option<MojoWakeFn>,
        program: Effect<IdentityOpOutcome, IdentityStatusOrError, IdentityEffectEnv>,
    ) -> Result<Self, IdentityStatus> {
        let task_bridge = Arc::clone(bridge);
        Self::spawn(bridge, wake_ctx, wake_fn, async move {
            task_bridge.run_identity_effect(program).await
        })
    }

    /// Spawn `fut` on `bridge.tokio.runtime` with regional `IdentityOpSlot` in `REGION_ID_META`
    /// and notify `wake_ctx` via `wake_fn` upon settlement.
    ///
    /// # Errors
    /// Returns `IdentityStatus` if `REGION_ID_META` cannot admit `IdentityOpSlot`.
    pub fn spawn<F>(
        bridge: &Arc<IdentityBridgeInner>,
        wake_ctx: *mut c_void,
        wake_fn: Option<MojoWakeFn>,
        fut: F,
    ) -> Result<Self, IdentityStatus>
    where
        F: Future<Output = IdentityOpOutcome> + Send + 'static,
    {
        let waker = MojoWakeSlot::new();
        if let Some(f) = wake_fn {
            waker.set(MojoWaker::new(wake_ctx, f));
        }
        let alloc = bridge
            .memory
            .allocator(REGION_ID_META)
            .map_err(IdentityStatus::from_memory)?;
        let slot = regional_owner_in(
            IdentityOpSlot {
                done: AtomicBool::new(false),
                cancelled: AtomicBool::new(false),
                outcome: MetadataLock::new(None),
                waker,
            },
            alloc,
        )
        .map_err(IdentityStatus::from_memory)?;
        let task_guard = TaskOpGuard {
            slot: slot.try_clone().map_err(IdentityStatus::from_memory)?,
            _bridge: Arc::clone(bridge),
        };
        let join = bridge.tokio.runtime.spawn(async move {
            let outcome = fut.await;
            if task_guard.slot.cancelled.load(Ordering::Acquire) {
                if !outcome.result_handle.is_null() {
                    // SAFETY: `result_handle` was allocated via `IdentityResultBuf::into_regional_raw`.
                    drop(unsafe { regional_from_raw::<IdentityResultBuf>(outcome.result_handle) });
                }
                return;
            }
            let discarded = task_guard.slot.outcome.with(|cell| {
                if cell.is_none() {
                    *cell = Some(outcome);
                    None
                } else {
                    Some(outcome)
                }
            });
            if let Some(unused) = discarded {
                if !unused.result_handle.is_null() {
                    // SAFETY: `result_handle` was allocated via `IdentityResultBuf::into_regional_raw`.
                    drop(unsafe { regional_from_raw::<IdentityResultBuf>(unused.result_handle) });
                }
                return;
            }
            task_guard.slot.done.store(true, Ordering::Release);
            task_guard.slot.waker.notify();
        });
        let inner = effect_drop_guard! {
            value: IdentityOpInner {
                join: MetadataLock::new(Some(join)),
                slot,
                _bridge: Arc::clone(bridge),
            },
            cleanup: cleanup_identity_op as fn(IdentityOpInner),
        };
        Ok(Self { inner })
    }

    /// Poll completion without blocking. Returns `None` while pending, `Some(outcome)` once ready.
    pub fn poll(&self) -> Option<IdentityOpOutcome> {
        if !self.inner.slot.done.load(Ordering::Acquire) {
            return None;
        }
        self.inner.slot.outcome.with(Option::take)
    }

    /// Cancel the in-flight operation if not yet finished.
    pub fn cancel(&self) {
        self.inner.slot.cancelled.store(true, Ordering::Release);
        let join = self.inner.join.with(Option::take);
        if let Some(handle) = join {
            handle.abort();
        }
        let wrote_cancel = self.inner.slot.outcome.with(|cell| {
            if cell.is_none() {
                *cell = Some(IdentityOpOutcome::err(IdentityStatus::Cancelled, 499));
                true
            } else {
                false
            }
        });
        if wrote_cancel {
            self.inner.slot.done.store(true, Ordering::Release);
            self.inner.slot.waker.notify();
        }
    }
}
