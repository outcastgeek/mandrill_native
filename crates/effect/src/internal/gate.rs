//! Private synchronization gates for Effect state.

use super::notification::notify_all;
use super::waiting::{Position, Waiting};
use crate::Cancellation;
use event_listener::Event;
use futures_util::future::{Either, select};
use std::sync::{Arc, Mutex};
#[derive(Clone, Copy)]
/// Typed failure cases for internal gate.
pub enum GateError {
    /// The selected owner has closed and cannot accept further work.
    Closed,
    /// Cancellation interrupted the pending admission or wait.
    Interrupted,
}
#[derive(Clone, Copy)]
/// Variants of status used by internal gate.
enum Status {
    /// Registration is queued for later processing.
    Queued,
    /// The requested ownership or permission was granted.
    Granted,
    /// The owner has finished closing and no longer accepts work.
    Closed,
}
/// Typed waiter used by internal gate.
struct Waiter {
    /// Recorded status used to decide the next execution transition.
    status: Mutex<Status>,
    /// Notification or flag recording a state change.
    changed: Event,
}
/// Typed state used by internal gate.
struct State {
    /// Whether the record has closed to further work.
    closed: bool,
    /// Whether the record is currently in use.
    busy: bool,
    /// Whether this entry currently has a registered observer.
    waiting: Waiting<Arc<Waiter>>,
}
/// Typed inner used by internal gate.
struct Inner {
    /// Current runtime state protected by this owner.
    state: Mutex<State>,
}
#[derive(Clone)]
/// Typed gate used by internal gate.
pub struct Gate(#[doc = "Counted owner of the shared gate state."] Arc<Inner>);
/// Typed permit used by internal gate.
pub struct Permit {
    /// Lock or state guarding the ownership transition.
    gate: Gate,
}
/// Typed registration used by internal gate.
struct Registration {
    /// Lock or state guarding the ownership transition.
    gate: Gate,
    /// Observer state retained until readiness or abandonment.
    waiter: Option<Arc<Waiter>>,
    /// Position reserved in the associated table.
    position: Position,
}
impl Gate {
    /// # Returns
    /// Type: `Self`.
    pub(crate) fn new() -> Self {
        Self(Arc::new(Inner {
            state: Mutex::new(State {
                closed: false,
                busy: false,
                waiting: Waiting::default(),
            }),
        }))
    }
    /// # Parameters
    /// - `cancellation` (`Cancellation`): The cancellation token for this operation.
    ///
    /// # Returns
    /// Type: `Result<Permit, GateError>`.
    pub(crate) async fn enter(&self, cancellation: Cancellation) -> Result<Permit, GateError> {
        if cancellation.is_requested() {
            return Err(GateError::Interrupted);
        }
        let waiter = Arc::new(Waiter {
            status: Mutex::new(Status::Queued),
            changed: Event::new(),
        });
        let (position, retired) = {
            let mut state = self
                .0
                .state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            if state.closed {
                return Err(GateError::Closed);
            }
            let position = state.waiting.push_back(Arc::clone(&waiter));
            let retired = if state.busy {
                None
            } else {
                state.busy = true;
                let retired = state.waiting.pop_front();
                *waiter
                    .status
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner) = Status::Granted;
                retired
            };
            drop(state);
            (position, retired)
        };
        drop(retired);
        let mut registration = Registration {
            gate: self.clone(),
            waiter: Some(Arc::clone(&waiter)),
            position,
        };
        loop {
            let changed = waiter.changed.listen();
            let status = *waiter
                .status
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            match status {
                Status::Granted if cancellation.is_requested() => {
                    return Err(GateError::Interrupted);
                }
                Status::Granted => {
                    registration.waiter = None;
                    return Ok(Permit { gate: self.clone() });
                }
                Status::Closed => return Err(GateError::Closed),
                Status::Queued => {}
            }
            match select(
                std::pin::pin!(changed),
                std::pin::pin!(cancellation.cancelled()),
            )
            .await
            {
                Either::Left(((), _)) => {}
                Either::Right(((), _)) => return Err(GateError::Interrupted),
            }
        }
    }
    ///
    /// # Returns
    /// Type: `()`.
    fn release(&self) {
        let next = {
            let mut state = self
                .0
                .state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            let next = state.waiting.pop_front();
            if let Some(waiter) = &next {
                *waiter
                    .status
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner) = Status::Granted;
            } else {
                state.busy = false;
            }
            next
        };
        if let Some(next) = next {
            notify_all(&next.changed);
        }
    }
    /// # Returns
    /// Type: `()`.
    pub(crate) fn close(&self) {
        let waiting = {
            let mut state = self
                .0
                .state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            state.closed = true;

            std::mem::take(&mut state.waiting)
        };
        let mut waiting = waiting;
        while let Some(waiter) = waiting.pop_front() {
            *waiter
                .status
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner) = Status::Closed;
            notify_all(&waiter.changed);
        }
    }
}
impl Drop for Permit {
    ///
    /// # Returns
    /// Type: `()`.
    fn drop(&mut self) {
        self.gate.release();
    }
}
impl Drop for Registration {
    ///
    /// # Returns
    /// Type: `()`.
    fn drop(&mut self) {
        if let Some(waiter) = self.waiter.take() {
            let (granted, retired) = {
                let mut state = self
                    .gate
                    .0
                    .state
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner);
                let retired = state
                    .waiting
                    .remove_where(self.position, |candidate| Arc::ptr_eq(candidate, &waiter));
                let granted = matches!(
                    *waiter
                        .status
                        .lock()
                        .unwrap_or_else(std::sync::PoisonError::into_inner),
                    Status::Granted
                );
                drop(state);
                (granted, retired)
            };
            drop(retired);
            if granted {
                self.gate.release();
            }
        }
    }
}
