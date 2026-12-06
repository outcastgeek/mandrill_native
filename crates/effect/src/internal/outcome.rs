//! Source Outcome.fs semantics without cloning owned application errors.
use crate::cleanup_failures::CleanupFailuresIntoIter;
use crate::{
    CleanupFailure, CleanupFailures, Defect, DefectKind, Exit, Finalization, LibraryDefect,
    PrimaryOutcome,
};

/// Ordered cleanup outcomes retaining the primary failure and subsequent finalization failures.
pub struct CleanupEntries<E> {
    /// Primary outcome retained while cleanup takes place.
    primary: Option<CleanupFailure<E>>,
    /// First admitted component in execution order.
    first: Option<CleanupFailure<E>>,
    /// Last record in the current linked sequence.
    tail: Option<CleanupFailuresIntoIter<E>>,
}

impl<E> CleanupEntries<E> {
    /// Construct an iterator over cleanup failures without a primary outcome.
    pub(crate) fn tail(first: CleanupFailure<E>, tail: CleanupFailures<E>) -> Self {
        Self {
            primary: None,
            first: Some(first),
            tail: Some(tail.into_iter()),
        }
    }

    /// Commit the whole group in order, leaving any discarded outcomes in
    /// this iterator so the caller can destroy them after releasing its gate.
    pub(crate) fn retain_in(&mut self, destination: &mut CleanupFailures<E>) {
        while destination.has_retained_room() {
            let Some(failure) = self.next() else { return };
            destination.push(failure);
        }
        let rest = self
            .tail
            .as_ref()
            .into_iter()
            .flat_map(super::super::cleanup_failures::CleanupFailuresIntoIter::remaining);
        let mut pending = self
            .primary
            .iter()
            .chain(self.first.iter())
            .chain(rest)
            .peekable();
        if pending.peek().is_none() {
            return;
        }
        let (omitted, saturated) = pending.fold((0usize, false), |(count, overflowed), entry| {
            let (add, saturated) = match entry {
                CleanupFailure::ReleaseDefect(defect) => match defect.kind() {
                    DefectKind::Library(LibraryDefect::CleanupOverflow { omitted, saturated }) => {
                        (omitted, saturated)
                    }
                    DefectKind::Custom | DefectKind::CallbackPanic | DefectKind::Library(_) => {
                        (1, false)
                    }
                },
                CleanupFailure::ReleaseFailure(_) | CleanupFailure::ReleaseInterrupted => {
                    (1, false)
                }
            };
            let (sum, overflow) = count.overflowing_add(add);
            (
                if overflow { usize::MAX } else { sum },
                overflowed || saturated || overflow,
            )
        });
        destination.push(CleanupFailure::ReleaseDefect(Defect::library(
            LibraryDefect::CleanupOverflow { omitted, saturated },
        )));
    }
}

impl<E> Iterator for CleanupEntries<E> {
    /// Value yielded by this iterator.
    type Item = CleanupFailure<E>;

    /// Advance to the next retained item or transition.
    fn next(&mut self) -> Option<Self::Item> {
        self.primary
            .take()
            .or_else(|| self.first.take())
            .or_else(|| self.tail.as_mut()?.next())
    }
}

/// # Type parameters
/// - `A`: Application value type.
/// - `E`: Domain-error type.
///
/// # Parameters
/// - `outcome` (`&Exit<A, E>`): Complete terminal outcome, including expected errors and cleanup failures.
///
/// # Returns
/// Type: `bool`.
/// Returns whether the requested condition holds.
pub const fn interrupted<A, E>(outcome: &Exit<A, E>) -> bool {
    matches!(
        outcome,
        Exit::Interrupted
            | Exit::FinalizationFailed(Finalization {
                primary: PrimaryOutcome::WasInterrupted,
                ..
            })
    )
}

/// # Type parameters
/// - `A`: Application value type.
/// - `E`: Domain-error type.
///
/// # Parameters
/// - `outcome` (`Exit<A, E>`): Complete terminal outcome, including expected errors and cleanup failures.
///
/// # Returns
/// The ordered, owned cleanup failures.
pub fn cleanup_failures<A, E>(outcome: Exit<A, E>) -> CleanupEntries<E> {
    let (primary, first, tail) = match outcome {
        Exit::Success(_) => (None, None, None),
        Exit::Fail(error) => (Some(CleanupFailure::ReleaseFailure(error)), None, None),
        Exit::Die(defect) => (Some(CleanupFailure::ReleaseDefect(defect)), None, None),
        Exit::Interrupted => (Some(CleanupFailure::ReleaseInterrupted), None, None),
        Exit::FinalizationFailed(details) => {
            let primary = match details.primary {
                PrimaryOutcome::Succeeded => None,
                PrimaryOutcome::Failed(error) => Some(CleanupFailure::ReleaseFailure(error)),
                PrimaryOutcome::Defected(defect) => Some(CleanupFailure::ReleaseDefect(defect)),
                PrimaryOutcome::WasInterrupted => Some(CleanupFailure::ReleaseInterrupted),
            };
            (primary, Some(details.first), Some(details.rest))
        }
    };
    CleanupEntries {
        primary,
        first,
        tail: tail.map(IntoIterator::into_iter),
    }
}

/// # Type parameters
/// - `A`: Application value type.
/// - `E`: Domain-error type.
///
/// # Parameters
/// - `outcome` (`Exit<A, E>`): Complete terminal outcome, including expected errors and cleanup failures.
/// - `cleanup` (`Exit<(), E>`): The cleanup supplied to this operation.
///
/// # Returns
/// Type: `Exit<A, E>`.
pub fn append_cleanup<A, E>(outcome: Exit<A, E>, cleanup: Exit<(), E>) -> Exit<A, E> {
    append_failures(outcome, cleanup_failures(cleanup))
}

/// # Type parameters
/// - `A`: Application value type.
/// - `E`: Domain-error type.
///
/// # Parameters
/// - `outcome` (`Exit<A, E>`): Complete terminal outcome, including expected errors and cleanup failures.
/// - `additional` (`impl IntoIterator<Item = CleanupFailure<E>>`): The additional supplied to this operation.
///
/// # Returns
/// Type: `Exit<A, E>`.
pub fn append_failures<A, E>(
    outcome: Exit<A, E>,
    additional: impl IntoIterator<Item = CleanupFailure<E>>,
) -> Exit<A, E> {
    let mut additional = additional.into_iter();
    let Some(first) = additional.next() else {
        return outcome;
    };
    let primary = match outcome {
        Exit::Success(_) => PrimaryOutcome::Succeeded,
        Exit::Fail(error) => PrimaryOutcome::Failed(error),
        Exit::Die(defect) => PrimaryOutcome::Defected(defect),
        Exit::Interrupted => PrimaryOutcome::WasInterrupted,
        Exit::FinalizationFailed(mut details) => {
            details.rest.push(first);
            details.rest.extend(additional);
            return Exit::FinalizationFailed(details);
        }
    };
    Exit::FinalizationFailed(Finalization {
        primary,
        first,
        rest: additional.collect(),
    })
}
