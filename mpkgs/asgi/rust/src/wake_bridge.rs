//! Lock-safe cross-runtime wake bridge between Mojo `ReturnWaker` and Rust `std::task::Waker`.
//!
//! No wake callback is ever invoked while holding a mutex lock, and an atomic `woken`
//! flag prevents lost wakeups between a Mojo poll returning `Pending` and Rust storing
//! its `Context::waker()`.

use crate::abi::AsgiWakeFn;
use std::ffi::c_void;
use std::sync::Mutex;
use std::sync::atomic::{AtomicBool, Ordering};
use std::task::Waker;

/// Bridge allowing Mojo's `ReturnWaker` to wake a parked Rust `Future` (`MojoEffectFuture`
/// or `run_mojo_effect_blocking`) with 0% idle CPU.
pub struct WakeBridge {
    waker: Mutex<Option<Waker>>,
    woken: AtomicBool,
}

impl WakeBridge {
    #[must_use]
    pub const fn new() -> Self {
        Self {
            waker: Mutex::new(None),
            woken: AtomicBool::new(false),
        }
    }

    /// Store the latest Rust `Waker`. Returns `true` if Mojo already signaled a wakeup
    /// before/during registration (so caller should immediately re-poll).
    #[must_use]
    pub fn register(&self, waker: &Waker) -> bool {
        let mut slot = self
            .waker
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        match &mut *slot {
            Some(existing) if existing.will_wake(waker) => {}
            other => *other = Some(waker.clone()),
        }
        drop(slot);
        self.woken.swap(false, Ordering::AcqRel)
    }

    /// Clear any pending wake latch right before polling Mojo.
    pub fn arm_before_poll(&self) {
        self.woken.store(false, Ordering::Release);
    }

    /// Signal wakeup from Mojo or from an internal Rust state transition (e.g. body chunk ready).
    pub fn wake(&self) {
        self.woken.store(true, Ordering::Release);
        let waker = self
            .waker
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .take();
        if let Some(waker) = waker {
            waker.wake();
        }
    }

    /// C-ABI callback passed to Mojo's `ReturnWaker` / `RunDriver::register_waker`.
    ///
    /// # Safety
    /// `ctx` must point to a live `WakeBridge` for the duration of the driver's lifetime.
    pub unsafe extern "C" fn notify_from_mojo(ctx: *mut c_void) {
        if ctx.is_null() {
            return;
        }
        // SAFETY: `ctx` is a valid `&WakeBridge` kept alive while the Mojo driver is registered.
        let bridge = unsafe { &*ctx.cast::<Self>() };
        bridge.wake();
    }
}

impl Default for WakeBridge {
    fn default() -> Self {
        Self::new()
    }
}

/// Sendable Mojo wake handle (`(ctx, fn)`) invoked from Rust tasks to wake a Mojo `Effect` fiber.
#[derive(Clone, Copy)]
pub struct MojoWaker {
    ctx: *mut c_void,
    wake_fn: AsgiWakeFn,
}

// SAFETY: Mojo's `ReturnWaker` callback synchronizes internally via `BlockingSpinLock` / atomics.
unsafe impl Send for MojoWaker {}
unsafe impl Sync for MojoWaker {}

impl MojoWaker {
    #[must_use]
    pub const fn new(ctx: *mut c_void, wake_fn: AsgiWakeFn) -> Self {
        Self { ctx, wake_fn }
    }

    pub fn wake(self) {
        if !self.ctx.is_null() {
            // SAFETY: caller guarantees `ctx` stays live until the corresponding Rust op settles/drops.
            unsafe { (self.wake_fn)(self.ctx) };
        }
    }
}

/// One-shot guarded Mojo wake slot used by `asgi_host_start` and `asgi_host_poll_shutdown`.
pub struct MojoWakeSlot {
    slot: Mutex<Option<MojoWaker>>,
}

impl MojoWakeSlot {
    #[must_use]
    pub const fn new() -> Self {
        Self {
            slot: Mutex::new(None),
        }
    }

    pub fn set(&self, waker: MojoWaker) {
        let mut guard = self
            .slot
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        *guard = Some(waker);
    }

    pub fn clear(&self) {
        let mut guard = self
            .slot
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        *guard = None;
    }

    pub fn notify(&self) {
        let mut guard = self
            .slot
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if let Some(waker) = guard.take() {
            waker.wake();
        }
    }
}

impl Default for MojoWakeSlot {
    fn default() -> Self {
        Self::new()
    }
}
