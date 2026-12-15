//! Lock-safe cross-runtime wake bridge between Mojo `ReturnWaker` and Rust `std::task::Waker`.

use crate::abi::MojoWakeFn;
use core::mem::DropGuard;
use std::ffi::c_void;
use std::sync::Mutex;
use std::sync::atomic::{AtomicBool, Ordering};
use std::task::Waker;

fn clear_in_poll(bridge: &WakeBridge) {
    bridge.in_poll.store(false, Ordering::SeqCst);
}

/// Panic-safe `effect_drop_guard!` marking `WakeBridge` as currently inside a synchronous Mojo poll
/// (ZERO manual `impl Drop`).
pub type WakePollGuard<'a> = DropGuard<&'a WakeBridge, fn(&'a WakeBridge)>;

/// Bridge allowing Mojo's `ReturnWaker` to wake a parked Rust `Future` with 0% idle CPU.
pub struct WakeBridge {
    waker: Mutex<Option<Waker>>,
    woken: AtomicBool,
    in_poll: AtomicBool,
}

impl WakeBridge {
    #[must_use]
    pub const fn new() -> Self {
        Self {
            waker: Mutex::new(None),
            woken: AtomicBool::new(false),
            in_poll: AtomicBool::new(false),
        }
    }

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
        self.woken.swap(false, Ordering::SeqCst)
    }

    pub fn arm_before_poll(&self) {
        self.woken.store(false, Ordering::SeqCst);
    }

    #[must_use]
    pub fn enter_poll(&self) -> WakePollGuard<'_> {
        self.woken.store(false, Ordering::SeqCst);
        self.in_poll.store(true, Ordering::SeqCst);
        effect::effect_drop_guard! {
            value: self,
            cleanup: clear_in_poll as fn(&Self),
        }
    }

    pub fn wake(&self) {
        self.woken.store(true, Ordering::SeqCst);
        if self.in_poll.load(Ordering::SeqCst) {
            return;
        }
        let waker = self
            .waker
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .take();
        if let Some(waker) = waker {
            waker.wake();
        }
    }

    pub fn wake_external(&self) {
        if self.in_poll.load(Ordering::SeqCst) {
            return;
        }
        self.wake();
    }

    /// C-ABI callback passed to Mojo's `ReturnWaker`.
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
    wake_fn: MojoWakeFn,
}

// SAFETY: Mojo's `ReturnWaker` callback synchronizes internally via `BlockingSpinLock` / atomics.
unsafe impl Send for MojoWaker {}
unsafe impl Sync for MojoWaker {}

impl MojoWaker {
    #[must_use]
    pub const fn new(ctx: *mut c_void, wake_fn: MojoWakeFn) -> Self {
        Self { ctx, wake_fn }
    }

    pub fn wake(self) {
        if !self.ctx.is_null() {
            // SAFETY: caller guarantees `ctx` stays live until the corresponding Rust op settles/drops.
            unsafe { (self.wake_fn)(self.ctx) };
        }
    }
}

/// One-shot guarded Mojo wake slot used by non-blocking Rust -> Mojo async bridges.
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
