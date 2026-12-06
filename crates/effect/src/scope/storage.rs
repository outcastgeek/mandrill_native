//! Shared collection contract for ordinary and prepared scope finalizers.
//! Prepared suffix transfer consumes an already-checked-out destination batch;
//! it never `split_offs`, grows or returns its physical batch before settlement.
use super::{Inner, Registered};
use crate::memory::{FixedVector, SharedSlot, SlotLease};
use std::ops::{Deref, DerefMut};

/// Affine detached-batch charge retaining its scope row until physical batch return.
pub(super) struct SegmentLease<E: Send + 'static> {
    /// Retained scope state preserving this generation through settlement and batch return.
    pub(super) inner: SharedSlot<'static, Inner<E>>,
}
impl<E: Send + 'static> Drop for SegmentLease<E> {
    /// Returns the detached-segment charge while its retained scope row remains alive.
    fn drop(&mut self) {
        // One non-Clone token per pre-body segment charge. Its inner reference
        // prevents scope-row reuse until this charge and physical batch return.
        let mut state = self.inner.state.lock();
        state.segments_in_use -= 1;
    }
}

/// Fixed registration batch retaining its segment charge through clearing and storage return.
pub struct PreparedBatch<E: Send + 'static> {
    // Field order keeps the scope alive through clearing and physical batch return.
    /// Physical resource cells or admitted acquisition controls owned by this operation.
    values: SlotLease<'static, FixedVector<'static, Registration<E>>>,
    /// Retained identity of the scope whose lifecycle governs this operation.
    scope: Option<SegmentLease<E>>,
    /// Next monotonic registration sequence; removal and suffix transfer do not renumber entries.
    next_sequence: usize,
}

/// Finalizer paired with a monotonic sequence that survives removal and suffix transfer.
pub struct Registration<E: Send + 'static> {
    /// Monotonic registration position used to identify checkpoint suffix membership.
    sequence: usize,
    /// One-shot release operation and its abandonment/retirement ownership.
    finalizer: Registered<E>,
}
impl<E: Send + 'static> Deref for PreparedBatch<E> {
    /// Borrowed canonical state or fixed registration collection exposed by this ownership adapter.
    type Target = FixedVector<'static, Registration<E>>;
    /// Borrows the retained state without changing ownership or storage identity.
    fn deref(&self) -> &Self::Target {
        &self.values
    }
}
impl<E: Send + 'static> DerefMut for PreparedBatch<E> {
    /// Borrows the retained mutable state without changing ownership or storage identity.
    fn deref_mut(&mut self) -> &mut Self::Target {
        &mut self.values
    }
}

#[derive(Default)]
/// Shared finalizer-collection protocol with growable system and fixed prepared storage adapters.
pub enum FinalizerBatch<E: Send + 'static> {
    #[default]
    /// No physical batch and no retained finalizer registrations.
    Empty,
    /// Ordinary shared backing retaining its existing allocation and ownership behavior.
    System {
        /// Registrations stored in their original insertion order until reverse-order draining.
        live: Vec<Registration<E>>,
        /// Next monotonic registration sequence; removal and suffix transfer do not renumber entries.
        next_sequence: usize,
    },
    /// Counted prepared backing retaining the selected physical generation.
    Prepared(/** Owned payload whose lifetime is retained by this variant or adapter. */ PreparedBatch<E>),
}
impl<E: Send + 'static> FinalizerBatch<E> {
    #[cfg(test)]
    /// Creates an empty growable system batch for storage contract checks.
    pub(super) fn system() -> Self {
        Self::System {
            live: Vec::new(),
            next_sequence: 0,
        }
    }

    /// Returns the next registration sequence, or `None` for the empty adapter.
    pub(super) const fn checkpoint_sequence(&self) -> Option<usize> {
        match self {
            Self::System { next_sequence, .. } => Some(*next_sequence),
            Self::Prepared(values) => Some(values.next_sequence),
            Self::Empty => None,
        }
    }

    /// Preserve one sequence for this registration plus all physical promises
    /// already held by native acquisitions; direct registration cannot steal it.
    pub(super) fn sequence_room(&self, reserved: usize) -> bool {
        self.checkpoint_sequence()
            .and_then(|next| next.checked_add(reserved))
            .and_then(|next| next.checked_add(1))
            .is_some()
    }
    /// Removes the matching retirement-tag registration without renumbering surviving checkpoint sequences.
    pub(super) fn remove_tag(&mut self, tag: usize) -> Option<Registered<E>> {
        match self {
            Self::System { live, .. } => live
                .iter()
                .position(|item| item.finalizer.retirement_tag == Some(tag))
                .map(|index| live.remove(index).finalizer),
            Self::Prepared(values) => values
                .as_slice()
                .iter()
                .position(|item| item.finalizer.retirement_tag == Some(tag))
                .and_then(|index| values.remove_at(index))
                .map(|item| item.finalizer),
            Self::Empty => None,
        }
    }
    /// Wraps the checked-out fixed vector as an initially empty prepared batch with sequence zero.
    pub(super) const fn prepared(
        values: SlotLease<'static, FixedVector<'static, Registration<E>>>,
    ) -> Self {
        Self::Prepared(PreparedBatch {
            values,
            scope: None,
            next_sequence: 0,
        })
    }
    /// Attaches the detached-segment charge so clearing and physical batch return precede scope-row release.
    pub(super) fn retain_scope(&mut self, scope: SegmentLease<E>) {
        if let Self::Prepared(batch) = self {
            batch.scope = Some(scope);
        }
    }
    /// Returns the number of live registrations retained by this batch.
    pub(crate) fn len(&self) -> usize {
        match self {
            Self::Empty => 0,
            Self::System { live, .. } => live.len(),
            Self::Prepared(values) => values.len(),
        }
    }
    /// Reports whether this batch retains no live finalizer registrations.
    pub(crate) fn is_empty(&self) -> bool {
        self.len() == 0
    }
    /// None is the existing growable System lane; prepared/empty lanes expose
    /// real vacancies so acquisition promises cannot be stolen by registration.
    pub(super) fn available(&self) -> Option<usize> {
        match self {
            Self::System { .. } => None,
            Self::Empty => Some(0),
            Self::Prepared(values) => Some(values.capacity() - values.len()),
        }
    }
    /// Returns the physical registration capacity of this adapter; the empty batch has capacity zero.
    pub(super) fn capacity(&self) -> usize {
        match self {
            Self::Empty => 0,
            Self::System { live, .. } => live.capacity(),
            Self::Prepared(values) => values.capacity(),
        }
    }
    /// Removes the newest registration so cleanup runs in reverse registration order.
    pub(crate) fn pop(&mut self) -> Option<Registered<E>> {
        match self {
            Self::Empty => None,
            Self::System { live, .. } => live.pop().map(|entry| entry.finalizer),
            Self::Prepared(values) => values.pop().map(|entry| entry.finalizer),
        }
    }
    /// Assigns a fresh registration sequence and inserts the finalizer; refusal returns the original finalizer ownership.
    pub(super) fn push(&mut self, value: Registered<E>) -> Result<(), Registered<E>> {
        match self {
            Self::Empty => Err(value),
            Self::System {
                live,
                next_sequence,
            } => {
                let Some(next) = next_sequence.checked_add(1) else {
                    return Err(value);
                };
                live.push(Registration {
                    sequence: *next_sequence,
                    finalizer: value,
                });
                *next_sequence = next;
                Ok(())
            }
            Self::Prepared(values) => {
                let Some(next) = values.next_sequence.checked_add(1) else {
                    return Err(value);
                };
                let sequence = values.next_sequence;
                match values.push(Registration {
                    sequence,
                    finalizer: value,
                }) {
                    Ok(()) => {
                        values.next_sequence = next;
                        Ok(())
                    }
                    Err(value) => Err(value.finalizer),
                }
            }
        }
    }
    /// Ordinary path only. Prepared callers must hold a destination acquired
    /// before entering the relevant body; no fallback to this allocating lane.
    pub(super) fn system_suffix(&mut self, checkpoint: usize) -> Option<Self> {
        match self {
            Self::System {
                live,
                next_sequence,
            } if checkpoint <= *next_sequence => {
                let first = live.partition_point(|entry| entry.sequence < checkpoint);
                Some(Self::System {
                    live: live.split_off(first),
                    next_sequence: *next_sequence,
                })
            }
            Self::System { .. } | Self::Empty | Self::Prepared(_) => None,
        }
    }
    /// Moves the checkpoint suffix into the already-owned empty destination and restores insertion order without growing storage.
    pub(super) fn reserved_suffix(
        &mut self,
        checkpoint: usize,
        mut destination: Self,
    ) -> Result<Self, Self> {
        let Self::Prepared(source) = self else {
            return Err(destination);
        };
        let Self::Prepared(target) = &mut destination else {
            return Err(destination);
        };
        if checkpoint > source.next_sequence {
            return Err(destination);
        }
        let first = source
            .as_slice()
            .partition_point(|entry| entry.sequence < checkpoint);
        let count = source.len() - first;
        if !target.is_empty() || target.capacity() < count {
            return Err(destination);
        }
        while source.len() > first {
            if let Some(value) = source.pop() {
                target.push_reserved(value);
            }
        }
        target.as_mut_slice().reverse();
        target.next_sequence = source.next_sequence;
        Ok(destination)
    }
}
impl<E: Send + 'static> Drop for FinalizerBatch<E> {
    /// Invalidates abandoned prepared registrations before returning their physical batch backing.
    fn drop(&mut self) {
        if let Self::Prepared(values) = self {
            // Abandonment invalidates resources synchronously before the batch
            // returns. User captures/destructors run outside the scope gate.
            values.clear();
        }
    }
}

#[cfg(test)]
/// Contract checks for registration sequence, retirement, and primary/cleanup failure preservation.
mod tests;
