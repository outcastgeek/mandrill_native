//! 0%-idle-CPU outer Mojo `Effect` runner over `mojo_effect_bridge::tokio_runtime::SharedTokioHandle`.
//!
//! Enables standalone `mpkgs/effect_sql` consumers (without `mpkgs/asgi`) to drive
//! lazy `Effect[A, SqlError, R]` programs via `shared_tokio.block_on_safe(...)`
//! parked cleanly via stack-owned `WakeBridge` + Mojo `ReturnWaker` and stack-pinned
//! `effect::OwnedCancellationWait` (zero `Box::pin`, zero global-heap `Arc`).

use crate::abi::{
    SqlDriverCancelFn, SqlDriverDestroyFn, SqlDriverInstallWakerFn, SqlDriverPollFn, SqlStatus,
};
use core::mem::DropGuard;
use effect::effect_drop_guard;
use effect::{Cancellation, OwnedCancellationWait};
use mojo_effect_bridge::tokio_runtime::SharedTokioHandle;
use mojo_effect_bridge::wake::WakeBridge;
use std::ffi::c_void;
use std::future::Future;
use std::pin::Pin;
use std::task::{Context, Poll};

/// Maximum synchronous poll iterations before yielding back to the Tokio scheduler so
/// peer tasks on the shared runtime are never starved.
const MAX_SYNC_POLL_QUANTA: usize = 64;

/// Stack-owned polling state for driving one outer Mojo `Effect` driver to settlement.
struct OuterDriverState<'a> {
    /// Opaque Mojo driver pointer owned exclusively by `run_mojo_effect_blocking`.
    mojo_driver: *mut c_void,
    /// C-ABI poll callback advancing the outer Mojo driver.
    poll_fn: SqlDriverPollFn,
    /// C-ABI cooperative cancellation callback for the outer Mojo driver.
    cancel_fn: SqlDriverCancelFn,
    /// C-ABI destructor callback releasing the outer Mojo driver exactly once.
    destroy_fn: SqlDriverDestroyFn,
    /// C-ABI waker registration callback connecting `WakeBridge` into Mojo.
    install_waker_fn: SqlDriverInstallWakerFn,
    /// Stack-pinned wake bridge woken by Mojo when async SQL work settles.
    wake_bridge: &'a WakeBridge,
    /// Host cancellation handle cloned from `SharedTokioHandle`.
    host_cancel: Cancellation,
    /// Whether `install_waker_fn` has already registered `wake_bridge`.
    waker_installed: bool,
    /// Whether host cancellation has already been forwarded to `cancel_fn`.
    cancel_forwarded: bool,
    /// Whether the outer driver has returned a terminal non-pending `SqlStatus`.
    finished: bool,
}

impl OuterDriverState<'_> {
    /// Poll the outer Mojo driver for up to `MAX_SYNC_POLL_QUANTA` synchronous steps before yielding.
    fn poll_step<C: Future<Output = ()>>(
        &mut self,
        mut cancel_fut: Pin<&mut C>,
        cx: &mut Context<'_>,
    ) -> Poll<SqlStatus> {
        if self.finished {
            return Poll::Ready(SqlStatus::Ok);
        }

        if !self.waker_installed {
            self.waker_installed = true;
            let _ = self.wake_bridge.register(cx.waker());
            let wake_ptr = core::ptr::from_ref(self.wake_bridge)
                .cast_mut()
                .cast::<c_void>();
            // SAFETY: `mojo_driver` is live and `wake_bridge` outlives this guard.
            unsafe {
                (self.install_waker_fn)(self.mojo_driver, wake_ptr, WakeBridge::notify_from_mojo);
            }
        }

        for _ in 0..MAX_SYNC_POLL_QUANTA {
            if !self.cancel_forwarded {
                let mut fired = self.host_cancel.is_requested();
                if !fired && cancel_fut.as_mut().poll(cx).is_ready() {
                    fired = true;
                }
                if fired {
                    self.cancel_forwarded = true;
                    // SAFETY: forward host cancellation into the outer Mojo Effect driver.
                    unsafe { (self.cancel_fn)(self.mojo_driver) };
                }
            }

            let poll_guard = self.wake_bridge.enter_poll();
            // SAFETY: `mojo_driver` is live and exclusively polled here.
            let code = unsafe { (self.poll_fn)(self.mojo_driver) };
            drop(poll_guard);
            let status = SqlStatus::from_code(code);
            if status != SqlStatus::Pending {
                self.finished = true;
                return Poll::Ready(status);
            }

            if !self.wake_bridge.register(cx.waker()) {
                return Poll::Pending;
            }
        }

        cx.waker().wake_by_ref();
        Poll::Pending
    }
}

/// Cancel and destroy an unfinished outer Mojo driver on early drop or unwind.
#[allow(clippy::needless_pass_by_value)]
fn teardown_outer_driver(state: OuterDriverState<'_>) {
    if !state.finished && !state.mojo_driver.is_null() {
        if !state.cancel_forwarded {
            // SAFETY: notify Mojo cancellation before teardown.
            unsafe { (state.cancel_fn)(state.mojo_driver) };
        }
        // SAFETY: destroy outer driver once on early drop or unwind.
        unsafe { (state.destroy_fn)(state.mojo_driver) };
    }
}

/// Drive ANY outer Mojo `Effect` to settlement on `shared_tokio.block_on_safe` at 0% idle CPU.
///
/// # Safety
/// `mojo_driver` must be a valid Mojo driver handle owned exclusively by this call for
/// `poll_fn`, `cancel_fn`, `destroy_fn`, and `install_waker_fn`.
#[must_use]
pub unsafe fn run_mojo_effect_blocking(
    shared_tokio: &SharedTokioHandle,
    mojo_driver: *mut c_void,
    poll_fn: SqlDriverPollFn,
    cancel_fn: SqlDriverCancelFn,
    destroy_fn: SqlDriverDestroyFn,
    install_waker_fn: SqlDriverInstallWakerFn,
) -> SqlStatus {
    if mojo_driver.is_null() {
        return SqlStatus::Invalid;
    }
    let pre_guard = effect_drop_guard! {
        value: mojo_driver,
        cleanup: move |drv: *mut c_void| {
            // SAFETY: caller transferred exclusive ownership of `mojo_driver` to this runner.
            unsafe {
                (cancel_fn)(drv);
                (destroy_fn)(drv);
            }
        },
    };
    let host_cancel = match shared_tokio.cancellation.try_clone() {
        Ok(cancel) => cancel,
        Err(err) => return SqlStatus::from_memory(err),
    };
    let prepared_wait: Option<OwnedCancellationWait> = if host_cancel.is_requested() {
        None
    } else {
        match host_cancel.reserve_prepared_wait_owned() {
            Ok(wait) => Some(wait),
            Err(err) => return SqlStatus::from_memory(err),
        }
    };
    let mojo_driver = DropGuard::dismiss(pre_guard);
    let wake_bridge = WakeBridge::new();

    shared_tokio.block_on_safe(async {
        let mut cancel_fut = core::pin::pin!(async {
            if let Some(wait) = prepared_wait {
                wait.wait().await;
            }
        });
        let mut guard = effect_drop_guard! {
            value: OuterDriverState {
                mojo_driver,
                poll_fn,
                cancel_fn,
                destroy_fn,
                install_waker_fn,
                wake_bridge: &wake_bridge,
                host_cancel,
                waker_installed: false,
                cancel_forwarded: false,
                finished: false,
            },
            cleanup: teardown_outer_driver,
        };
        let status = core::future::poll_fn(|cx| guard.poll_step(cancel_fut.as_mut(), cx)).await;
        let settled = DropGuard::dismiss(guard);
        if !settled.mojo_driver.is_null() {
            // SAFETY: destroy outer driver once after normal settlement.
            unsafe { (settled.destroy_fn)(settled.mojo_driver) };
        }
        status
    })
}
