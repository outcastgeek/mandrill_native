//! ASGI 3.0 Lifespan bridge.
//!
//! Drives `lifespan.startup` before TCP bind, parks at 0% idle CPU while serving,
//! and runs `lifespan.shutdown` strictly after `HostPolicy::drain`.

use crate::abi::{
    ASGI_EVENT_LIFESPAN_SHUTDOWN, ASGI_EVENT_LIFESPAN_STARTUP, ASGI_LIFESPAN_SHUTDOWN_COMPLETE,
    ASGI_LIFESPAN_SHUTDOWN_FAILED, ASGI_LIFESPAN_STARTUP_COMPLETE, ASGI_LIFESPAN_STARTUP_FAILED,
    AsgiForeignBytes, AsgiReceiveEvent, AsgiSlice, AsgiStatus,
};
use crate::wake_bridge::WakeBridge;
use std::sync::{Arc, Mutex};
use std::task::Context;
use tokio::sync::oneshot;

/// Outcome reported by the Mojo ASGI app during `lifespan.startup`.
#[derive(Debug)]
pub enum LifespanStartupResult {
    Complete,
    Failed(String),
    Unsupported,
}

/// Outcome reported by the Mojo ASGI app during `lifespan.shutdown`.
#[derive(Debug)]
pub enum LifespanShutdownResult {
    Complete,
    Failed(String),
}

#[allow(clippy::struct_excessive_bools)]
struct LifespanState {
    startup_delivered: bool,
    startup_done: bool,
    shutdown_requested: bool,
    shutdown_delivered: bool,
    shutdown_done: bool,
    startup_tx: Option<oneshot::Sender<LifespanStartupResult>>,
    shutdown_tx: Option<oneshot::Sender<LifespanShutdownResult>>,
}

/// Live ASGI 3.0 Lifespan invocation state.
pub struct LifespanInvocation {
    wake_bridge: Arc<WakeBridge>,
    state: Mutex<LifespanState>,
}

impl LifespanInvocation {
    #[must_use]
    pub fn new(
        wake_bridge: Arc<WakeBridge>,
    ) -> (
        Self,
        oneshot::Receiver<LifespanStartupResult>,
        oneshot::Receiver<LifespanShutdownResult>,
    ) {
        let (startup_tx, startup_rx) = oneshot::channel();
        let (shutdown_tx, shutdown_rx) = oneshot::channel();
        let inv = Self {
            wake_bridge,
            state: Mutex::new(LifespanState {
                startup_delivered: false,
                startup_done: false,
                shutdown_requested: false,
                shutdown_delivered: false,
                shutdown_done: false,
                startup_tx: Some(startup_tx),
                shutdown_tx: Some(shutdown_tx),
            }),
        };
        (inv, startup_rx, shutdown_rx)
    }

    #[must_use]
    pub fn is_committed(&self) -> bool {
        self.state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .startup_done
    }

    /// Signal `lifespan.shutdown` strictly after HTTP/WS host drain finishes.
    pub fn trigger_shutdown(&self) {
        let mut guard = self
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        guard.shutdown_requested = true;
        drop(guard);
        self.wake_bridge.wake();
    }

    pub fn try_receive(&self, out_event: &mut AsgiReceiveEvent) -> AsgiStatus {
        let mut guard = self
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if !guard.startup_delivered {
            guard.startup_delivered = true;
            drop(guard);
            *out_event = AsgiReceiveEvent {
                kind: ASGI_EVENT_LIFESPAN_STARTUP,
                more_body: 0,
                close_code: 0,
                pad: 0,
                payload: AsgiForeignBytes::empty(),
            };
            return AsgiStatus::Ok;
        }
        if guard.shutdown_requested && !guard.shutdown_delivered {
            guard.shutdown_delivered = true;
            drop(guard);
            *out_event = AsgiReceiveEvent {
                kind: ASGI_EVENT_LIFESPAN_SHUTDOWN,
                more_body: 0,
                close_code: 0,
                pad: 0,
                payload: AsgiForeignBytes::empty(),
            };
            return AsgiStatus::Ok;
        }
        drop(guard);
        *out_event = AsgiReceiveEvent::default();
        AsgiStatus::Pending
    }

    pub fn send_lifespan(&self, event_kind: u8, message: AsgiSlice) -> AsgiStatus {
        // SAFETY: slice pointer is valid for the synchronous FFI call duration.
        let Some(msg_bytes) = (unsafe { message.as_bytes() }) else {
            return AsgiStatus::Invalid;
        };
        let msg = String::from_utf8_lossy(msg_bytes).into_owned();

        let mut guard = self
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let res = match event_kind {
            ASGI_LIFESPAN_STARTUP_COMPLETE => {
                if !guard.startup_delivered || guard.startup_done {
                    AsgiStatus::Protocol
                } else {
                    guard.startup_done = true;
                    if let Some(tx) = guard.startup_tx.take() {
                        let _ = tx.send(LifespanStartupResult::Complete);
                    }
                    AsgiStatus::Ok
                }
            }
            ASGI_LIFESPAN_STARTUP_FAILED => {
                if !guard.startup_delivered || guard.startup_done {
                    AsgiStatus::Protocol
                } else {
                    guard.startup_done = true;
                    if let Some(tx) = guard.startup_tx.take() {
                        let _ = tx.send(LifespanStartupResult::Failed(msg));
                    }
                    AsgiStatus::Ok
                }
            }
            ASGI_LIFESPAN_SHUTDOWN_COMPLETE => {
                if !guard.shutdown_delivered || guard.shutdown_done {
                    AsgiStatus::Protocol
                } else {
                    guard.shutdown_done = true;
                    if let Some(tx) = guard.shutdown_tx.take() {
                        let _ = tx.send(LifespanShutdownResult::Complete);
                    }
                    AsgiStatus::Ok
                }
            }
            ASGI_LIFESPAN_SHUTDOWN_FAILED => {
                if !guard.shutdown_delivered || guard.shutdown_done {
                    AsgiStatus::Protocol
                } else {
                    guard.shutdown_done = true;
                    if let Some(tx) = guard.shutdown_tx.take() {
                        let _ = tx.send(LifespanShutdownResult::Failed(msg));
                    }
                    AsgiStatus::Ok
                }
            }
            _ => AsgiStatus::Protocol,
        };
        drop(guard);
        res
    }

    #[must_use]
    pub const fn poll_transport(&self, _cx: &mut Context<'_>) -> bool {
        false
    }

    pub fn on_mojo_finished(&self, status: AsgiStatus) {
        let mut guard = self
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if let Some(tx) = guard.startup_tx.take() {
            if status == AsgiStatus::Ok {
                let _ = tx.send(LifespanStartupResult::Unsupported);
            } else {
                let _ = tx.send(LifespanStartupResult::Failed(format!(
                    "lifespan exited before startup.complete ({status:?})"
                )));
            }
        }
        if let Some(tx) = guard.shutdown_tx.take() {
            if status == AsgiStatus::Ok {
                let _ = tx.send(LifespanShutdownResult::Complete);
            } else {
                let _ = tx.send(LifespanShutdownResult::Failed(format!(
                    "lifespan exited before shutdown.complete ({status:?})"
                )));
            }
        }
    }
}
