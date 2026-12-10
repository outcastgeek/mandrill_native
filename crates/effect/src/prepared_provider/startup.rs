//! Synchronous, region-backed worker startup acknowledgement.

use super::{lock, wait};
use crate::memory::{Bytes, MemoryError, PreparedMemory, RegionId, SharedSlot, SlotPool};
use std::any::Any;
use std::sync::{Condvar, Mutex};

/// Worker-startup result published before provider submission becomes available.
pub(super) enum Outcome {
    /// Worker context entered successfully; submission can proceed.
    Ready,
    /// Worker context entry unwound; retains its original panic payload.
    ContextPanicked(
        /** Owned payload whose lifetime is retained by this variant or adapter. */
        Box<dyn Any + Send>,
    ),
    /// Worker publisher disappeared without acknowledging startup.
    Lost,
}

/// Handshake predicate state protected by the shared publication mutex.
struct State {
    /// Whether the host receiver is still awaiting this handshake's publication.
    waiting: bool,
    /// Whether a worker publisher remains armed for the current handshake.
    publisher_live: bool,
    /// Owned terminal outcome retained until its designated consumer takes it.
    outcome: Option<Outcome>,
}

/// Stable backing grouping the payload with the synchronization or ownership needed to retain it.
struct Cell {
    /// Mutex-protected publication state shared by the handshake endpoints.
    state: Mutex<State>,
    /// Condition variable notified after the protected wait predicate changes.
    changed: Condvar,
}

/// Startup waits for each worker before starting the next, so it can reuse
/// one state cell. The cell is not part of the running provider's control.
pub(super) struct StartupHandshake {
    /// Counted backing retaining this specific signal or resource generation.
    cell: SharedSlot<'static, Cell>,
}

/// Affine host endpoint borrowing the handshake until publication or withdrawal.
pub(super) struct Receiver<'a> {
    /// Exclusive host borrow preventing concurrent reuse of the handshake cell.
    handshake: &'a mut StartupHandshake,
}

/// An affine worker-side owner. Dropping without publishing wakes the host.
pub(super) struct Publisher {
    /// Counted backing retaining this specific signal or resource generation.
    cell: Option<SharedSlot<'static, Cell>>,
}

impl StartupHandshake {
    /// Computes the concrete backing payload demand without constructing or polling work.
    pub(super) fn storage_bytes() -> Result<Bytes, MemoryError> {
        SlotPool::<Cell>::storage_bytes(1)
    }

    /// Provisions the selected typed backing and ownership before any operation is admitted.
    pub(super) fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
    ) -> Result<Self, MemoryError> {
        let cells = memory.slots(region, 1, |_| {
            Ok(Cell {
                state: Mutex::new(State {
                    waiting: false,
                    publisher_live: false,
                    outcome: None,
                }),
                changed: Condvar::new(),
            })
        })?;
        Ok(Self {
            cell: cells.checkout()?.share(),
        })
    }

    /// Arms one receiver/publisher exchange; refuses reuse while an earlier publisher remains live.
    pub(super) fn begin(&mut self) -> Result<(Receiver<'_>, Publisher), MemoryError> {
        let publisher = self.cell.try_clone()?;
        {
            let mut state = lock(&self.cell.state);
            if state.publisher_live {
                // A withdrawn receiver must not expose a later handshake
                // to the still-armed publisher of the abandoned exchange.
                return Err(MemoryError::Busy);
            }
            state.publisher_live = true;
            state.waiting = true;
        }
        Ok((
            Receiver { handshake: self },
            Publisher {
                cell: Some(publisher),
            },
        ))
    }
}

impl Receiver<'_> {
    /// Waits on the predicate mutex until publication, then withdraws the receiver before returning the owned result.
    pub(super) fn receive(self) -> Outcome {
        let cell = &self.handshake.cell;
        let mut state = lock(&cell.state);
        loop {
            if let Some(outcome) = state.outcome.take() {
                state.waiting = false;
                // Release the guard before the affine receiver's Drop.
                drop(state);
                return outcome;
            }
            state = wait(&cell.changed, state);
        }
    }
}

impl Drop for Receiver<'_> {
    /// Publishes startup loss if this affine worker endpoint is still armed.
    fn drop(&mut self) {
        let outcome = {
            let mut state = lock(&self.handshake.cell.state);
            state.waiting = false;
            state.outcome.take()
        };
        // A raw panic payload may contain a destructor; do not run it
        // under the handshake mutex.
        drop(outcome);
    }
}

impl Publisher {
    #[must_use]
    /// Publishes once to the active receiver; a withdrawn receiver rejects the outcome outside the lock.
    pub(super) fn publish(mut self, outcome: Outcome) -> bool {
        // Disarm Drop before publishing: even if the receiver immediately
        // starts the next handshake, the old publisher cannot mark it lost.
        self.cell.take().is_some_and(|cell| publish(&cell, outcome))
    }
}

impl Drop for Publisher {
    /// Publishes startup loss if this affine worker endpoint is still armed.
    fn drop(&mut self) {
        if let Some(cell) = self.cell.take() {
            publish(&cell, Outcome::Lost);
        }
    }
}

/// Publishes once to the active receiver; a withdrawn receiver rejects the outcome outside the lock.
fn publish(cell: &Cell, outcome: Outcome) -> bool {
    let mut state = lock(&cell.state);
    state.publisher_live = false;
    if !state.waiting {
        drop(state);
        return false;
    }
    // Only one publisher can be armed for this receiver. Its outcome is
    // published and the same predicate lock synchronizes wait and notify.
    state.outcome = Some(outcome);
    cell.changed.notify_one();
    drop(state);
    true
}
