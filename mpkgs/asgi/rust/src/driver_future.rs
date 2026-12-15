//! `MojoEffectFuture` cooperative driver bridging Mojo `AsgiAppVTable` onto Tokio.
//!
//! Zero polling spin, zero-alloc `effect::OwnedCancellationWait`, interleaved Rust
//! transport advancement, cooperative cancellation propagation, and guaranteed `destroy` on drop.

use crate::abi::{ASGI_SCOPE_HTTP, AsgiAppVTable, AsgiQuickReply, AsgiScopeHeaderView, AsgiStatus};
use crate::http_bridge::drop_unused_quick_reply;
use crate::wake_bridge::WakeBridge;
use effect::{Cancellation, OwnedCancellationWait};
use std::ffi::c_void;
use std::future::Future;
use std::pin::Pin;
use std::sync::Arc;
use std::task::{Context, Poll};

/// Maximum consecutive synchronous poll transitions before cooperatively yielding to Tokio.
pub(crate) const MAX_SYNC_POLL_QUANTA: usize = 64;

/// Invocation transport hook for HTTP, WebSocket, and Lifespan state machines.
///
/// Advances Rust-side async transport state in lockstep with polling the Mojo Effect driver.
pub trait AsgiInvocationDriver: Send + 'static {
    /// Advance Rust-side async transport state; returns `true` if new state became visible to Mojo
    /// (meaning the Mojo driver should be polled again right away).
    fn poll_transport(&self, cx: &mut Context<'_>) -> bool;

    /// Called right after the Mojo driver finishes (success, error, cancel, or drop) so the
    /// invocation can finalize any open response channel or WebSocket close cleanly.
    fn on_mojo_finished(&self, status: AsgiStatus);

    /// Raw opaque pointer handed to Mojo as `rust_invocation`.
    fn as_invocation_ptr(&self) -> *mut c_void;

    /// Zero-copy scope view passed directly into `vtable.start` (0 `ffi_invocation_scope_info` calls).
    fn scope_header_view(&self) -> AsgiScopeHeaderView;

    /// Commit a stack-allocated `AsgiQuickReply` when `vtable.start` returns `ASGI_DONE_QUICK_REPLY`.
    fn commit_quick_reply(&self, reply: &AsgiQuickReply) -> AsgiStatus {
        drop_unused_quick_reply(reply);
        AsgiStatus::Protocol
    }
}

/// Rust `Future` driving one Mojo `AsgiAppVTable` execution for HTTP, WebSocket, or Lifespan.
pub struct MojoEffectFuture<I: AsgiInvocationDriver> {
    vtable: AsgiAppVTable,
    scope_kind: u8,
    invocation: Arc<I>,
    wake_bridge: Arc<WakeBridge>,
    cancellation: Cancellation,
    cancel_wait: Option<OwnedCancellationWait>,
    mojo_driver: *mut c_void,
    started: bool,
    cancel_forwarded: bool,
    finished: bool,
}

// SAFETY: `mojo_driver` is exclusively owned by this `MojoEffectFuture` (never shared concurrently;
// only polled/cancelled/destroyed from `&mut self` or `Drop`) and `WakeBridge` is `Send + Sync`.
#[allow(clippy::non_send_fields_in_send_ty)]
unsafe impl<I: AsgiInvocationDriver> Send for MojoEffectFuture<I> {}

impl<I: AsgiInvocationDriver> MojoEffectFuture<I> {
    #[must_use]
    pub const fn new(
        vtable: AsgiAppVTable,
        scope_kind: u8,
        invocation: Arc<I>,
        wake_bridge: Arc<WakeBridge>,
        cancellation: Cancellation,
    ) -> Self {
        Self {
            vtable,
            scope_kind,
            invocation,
            wake_bridge,
            cancellation,
            cancel_wait: None,
            mojo_driver: core::ptr::null_mut(),
            started: false,
            cancel_forwarded: false,
            finished: false,
        }
    }

    fn destroy_driver(&mut self) {
        if !self.mojo_driver.is_null() {
            let drv = self.mojo_driver;
            self.mojo_driver = core::ptr::null_mut();
            // SAFETY: `drv` was created by `vtable.start` and is destroyed at most once.
            unsafe { (self.vtable.destroy)(drv) };
        }
    }

    fn forward_cancel_if_needed(&mut self, cx: &mut Context<'_>) -> bool {
        if self.cancel_forwarded {
            return false;
        }
        let mut cancel_just_fired = false;
        if self.cancellation.is_requested() {
            cancel_just_fired = true;
        } else if let Some(wait) = self.cancel_wait.as_mut()
            && core::pin::pin!(wait.wait_ref()).poll(cx).is_ready()
        {
            cancel_just_fired = true;
        }
        if cancel_just_fired {
            self.cancel_wait = None;
            self.cancel_forwarded = true;
            if !self.mojo_driver.is_null() {
                // SAFETY: `mojo_driver` is live and owned exclusively by `self`.
                unsafe { (self.vtable.cancel)(self.mojo_driver) };
            }
        }
        cancel_just_fired
    }

    fn start_driver(&mut self, cx: &mut Context<'_>) -> Option<Poll<AsgiStatus>> {
        self.started = true;
        let mut drv: *mut c_void = core::ptr::null_mut();
        let wake_ptr = Arc::as_ptr(&self.wake_bridge).cast_mut().cast::<c_void>();
        let scope_view = self.invocation.scope_header_view();
        let is_http = self.scope_kind == ASGI_SCOPE_HTTP;
        let mut quick_reply = core::mem::MaybeUninit::<AsgiQuickReply>::uninit();
        let quick_reply_ptr = if is_http {
            core::ptr::from_mut(quick_reply.write(AsgiQuickReply::empty()))
        } else {
            core::ptr::null_mut()
        };
        let poll_guard = self.wake_bridge.enter_poll();
        // SAFETY: `vtable.start` receives live invocation, stack scope_view, wake ptrs, and optional quick_reply.
        let start_code = unsafe {
            (self.vtable.start)(
                self.vtable.app_ctx,
                self.invocation.as_invocation_ptr(),
                self.scope_kind,
                &raw const scope_view,
                wake_ptr,
                WakeBridge::notify_from_mojo,
                quick_reply_ptr,
                &raw mut drv,
            )
        };
        drop(poll_guard);
        let start_status = AsgiStatus::from_code(start_code);
        if start_status == AsgiStatus::DoneQuickReply {
            if !drv.is_null() {
                // SAFETY: clean up any returned driver handle.
                unsafe { (self.vtable.destroy)(drv) };
            }
            let commit_status = if is_http {
                // SAFETY: `quick_reply` was initialized before `vtable.start` when `is_http`.
                self.invocation
                    .commit_quick_reply(unsafe { quick_reply.assume_init_ref() })
            } else {
                AsgiStatus::Protocol
            };
            self.finished = true;
            self.invocation.on_mojo_finished(commit_status);
            return Some(Poll::Ready(commit_status));
        }
        if is_http {
            // SAFETY: `quick_reply` was initialized before `vtable.start` when `is_http`.
            drop_unused_quick_reply(unsafe { quick_reply.assume_init_ref() });
        }
        if start_status == AsgiStatus::Ok && drv.is_null() {
            // Mojo settled synchronously on poll #1 and already committed via `rust_invocation`.
            self.finished = true;
            self.invocation.on_mojo_finished(AsgiStatus::Ok);
            return Some(Poll::Ready(AsgiStatus::Ok));
        }
        if !matches!(start_status, AsgiStatus::Ok | AsgiStatus::Pending) {
            if !drv.is_null() {
                // SAFETY: clean up partially returned driver if any.
                unsafe { (self.vtable.destroy)(drv) };
            }
            self.finished = true;
            self.invocation.on_mojo_finished(start_status);
            return Some(Poll::Ready(start_status));
        }
        if drv.is_null() {
            self.finished = true;
            self.invocation.on_mojo_finished(AsgiStatus::Defect);
            return Some(Poll::Ready(AsgiStatus::Defect));
        }
        self.mojo_driver = drv;
        // Reserve a zero-alloc prepared cancellation observer lazily ONLY when the Mojo driver
        // suspended and cancellation has not already fired (strictly NO heap fallback).
        if !self.cancellation.is_requested() {
            match self.cancellation.reserve_prepared_wait_owned() {
                Ok(wait) => self.cancel_wait = Some(wait),
                Err(err) => {
                    self.destroy_driver();
                    self.finished = true;
                    let status = AsgiStatus::from_memory(err);
                    self.invocation.on_mojo_finished(status);
                    return Some(Poll::Ready(status));
                }
            }
        }
        if start_status == AsgiStatus::Pending {
            let transport_changed = self.invocation.poll_transport(cx);
            let cancel_fired = self.forward_cancel_if_needed(cx);
            let woken = self.wake_bridge.register(cx.waker());
            if !transport_changed && !woken && !cancel_fired {
                return Some(Poll::Pending);
            }
        }
        None
    }
}

impl<I: AsgiInvocationDriver> Future for MojoEffectFuture<I> {
    type Output = AsgiStatus;

    fn poll(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Self::Output> {
        // SAFETY: `MojoEffectFuture` is `Unpin` (no self-referential fields).
        let this = self.get_mut();
        if this.finished {
            return Poll::Ready(AsgiStatus::Ok);
        }

        // Start the Mojo Effect driver lazily on first poll so Rust's `WakeBridge` is already wired.
        if !this.started
            && let Some(outcome) = this.start_driver(cx)
        {
            return outcome;
        }

        // Interleave transport progress and Mojo polling in a bounded loop until quiescent.
        for _ in 0..MAX_SYNC_POLL_QUANTA {
            // 1. Advance Rust transport first so inbound chunks / send capacity / disconnects are visible.
            let _ = this.invocation.poll_transport(cx);

            // 2. Forward cooperative Cancellation into Mojo's driver once (and keep waker registered).
            let _ = this.forward_cancel_if_needed(cx);

            // 3. Arm wake latch and suppress synchronous self-wakes during Mojo polling.
            let poll_guard = this.wake_bridge.enter_poll();

            // 4. Drive Mojo Effect state machine one quantum.
            // SAFETY: `mojo_driver` is live and exclusively borrowed.
            let poll_code = unsafe { (this.vtable.poll)(this.mojo_driver) };
            drop(poll_guard);
            let status = AsgiStatus::from_code(poll_code);
            if status != AsgiStatus::Pending {
                this.destroy_driver();
                this.finished = true;
                this.invocation.on_mojo_finished(status);
                return Poll::Ready(status);
            }

            // 5. Advance Rust transport again in case Mojo just queued a response start/chunk/close
            //    or requested the next inbound chunk.
            let transport_changed = this.invocation.poll_transport(cx);

            // 6. Register Rust Waker; if Mojo woke concurrently or transport moved, loop immediately.
            let woken_during_poll = this.wake_bridge.register(cx.waker());
            if !transport_changed && !woken_during_poll {
                return Poll::Pending;
            }
        }

        // Yield cooperatively to Tokio executor if consecutive transitions completed synchronously.
        cx.waker().wake_by_ref();
        Poll::Pending
    }
}

impl<I: AsgiInvocationDriver> Drop for MojoEffectFuture<I> {
    fn drop(&mut self) {
        if !self.finished {
            if !self.mojo_driver.is_null() && !self.cancel_forwarded {
                self.cancel_forwarded = true;
                // SAFETY: notify Mojo cancellation before teardown.
                unsafe { (self.vtable.cancel)(self.mojo_driver) };
            }
            self.destroy_driver();
            self.finished = true;
            self.invocation.on_mojo_finished(AsgiStatus::Cancelled);
        }
    }
}
