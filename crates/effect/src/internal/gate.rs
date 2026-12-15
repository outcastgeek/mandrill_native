//! Private synchronization gates for Effect state.

use super::notification::notify_all;
use super::waiting::{Position, Waiting};
use crate::Cancellation;
use event_listener::Event;
use futures_util::future::{Either, select};
use std::sync::atomic::{AtomicU8, Ordering};
use std::sync::{Arc, Mutex};
#[derive(Clone, Copy)]
/// Typed failure cases for internal gate.
pub enum GateError {
    /// The selected owner has closed and cannot accept further work.
    Closed,
    /// Cancellation interrupted the pending admission or wait.
    Interrupted,
    /// Prepared cancellation listener admission was refused.
    Memory(/** Exact regional memory refusal. */ crate::memory::MemoryError),
}
/// Registration is queued for later processing.
const STATUS_QUEUED: u8 = 0;
/// The requested ownership or permission was granted.
const STATUS_GRANTED: u8 = 1;
/// The owner has finished closing and no longer accepts work.
const STATUS_CLOSED: u8 = 2;
/// Typed waiter used by internal gate.
struct Waiter {
    /// Recorded status used to decide the next execution transition.
    status: AtomicU8,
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
        {
            let mut state = self
                .0
                .state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            if state.closed {
                return Err(GateError::Closed);
            }
            if !state.busy {
                state.busy = true;
                drop(state);
                return Ok(Permit { gate: self.clone() });
            }
        }
        let waiter = Arc::new(Waiter {
            status: AtomicU8::new(STATUS_QUEUED),
            changed: Event::new(),
        });
        let position = {
            let mut state = self
                .0
                .state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            if state.closed {
                return Err(GateError::Closed);
            }
            if !state.busy {
                if cancellation.is_requested() {
                    return Err(GateError::Interrupted);
                }
                state.busy = true;
                drop(state);
                return Ok(Permit { gate: self.clone() });
            }
            state.waiting.push_back(Arc::clone(&waiter))
        };
        let mut registration = Registration {
            gate: self.clone(),
            waiter: Some(Arc::clone(&waiter)),
            position,
        };
        loop {
            let changed = waiter.changed.listen();
            let status = waiter.status.load(Ordering::Acquire);
            if status == STATUS_GRANTED {
                if cancellation.is_requested() {
                    return Err(GateError::Interrupted);
                }
                registration.waiter = None;
                return Ok(Permit { gate: self.clone() });
            }
            if status == STATUS_CLOSED {
                return Err(GateError::Closed);
            }
            let cancelled = cancellation.try_cancelled().map_err(GateError::Memory)?;
            match select(std::pin::pin!(changed), std::pin::pin!(cancelled)).await {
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
                waiter.status.store(STATUS_GRANTED, Ordering::Release);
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
            waiter.status.store(STATUS_CLOSED, Ordering::Release);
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
                let granted = waiter.status.load(Ordering::Acquire) == STATUS_GRANTED;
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
