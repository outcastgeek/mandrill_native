//! Projection replay over leased journal pages and encoded snapshots.

use super::event_journal::validate_journal_positions;
use super::{
    EventGroupId, EventTag, EventVersion, JournalCursor, PreparedJournalEntry,
    PreparedJournalError, PreparedJournalReadOutcome, PreparedMemoryEventJournal,
    PreparedMemoryProjectionStore, PreparedProjectionError, PreparedProjectionReservation,
    PreparedProjectionSnapshot, PreparedProjectionWrite, ProjectionAdvanceError, ProjectionKey,
    ProjectionVersion,
};
use crate::memory::{
    Bytes, FixedVector, FramePool, MemoryError, PreparedMemory, RegionId, SharedRuntimeFrame,
};
use std::alloc::Layout;
use std::collections::BTreeMap;
use std::num::NonZeroUsize;
use std::sync::Arc;

/// Result of replaying one prepared journal page into a projection checkpoint.
pub enum PreparedProjectionAdvance {
    /// Existing projection already matches the replayed journal head.
    Current(PreparedProjectionSnapshot),
    /// A newly folded state and checkpoint were published.
    Advanced {
        /// Retained projection state after the successful checkpoint update.
        snapshot: PreparedProjectionSnapshot,
        /// Whether another journal page remains after this checkpoint.
        has_more: bool,
    },
    /// Concurrent checkpoint change prevented publishing the folded state.
    Conflict(Option<PreparedProjectionSnapshot>),
}

/// Journal, projection-store, replay validation, or application fold failure.
pub type PreparedProjectionAdvanceError<E> =
    ProjectionAdvanceError<PreparedJournalError, PreparedProjectionError, E>;

type Initial<E> = dyn Fn(&mut PreparedProjectionReservation) -> Result<(), E> + Send + Sync;
type Fold<E> = dyn Fn(&[u8], &PreparedJournalEntry, &mut PreparedProjectionReservation) -> Result<(), E>
    + Send
    + Sync;
type AcceptedEntry = ((EventGroupId, EventTag), EventVersion);

enum AcceptedEvents {
    Ordinary(BTreeMap<(EventGroupId, EventTag), EventVersion>),
    Prepared(FixedVector<'static, AcceptedEntry>),
}

impl AcceptedEvents {
    fn get(&self, key: &(EventGroupId, EventTag)) -> Option<EventVersion> {
        match self {
            Self::Ordinary(map) => map.get(key).copied(),
            Self::Prepared(entries) => entries
                .as_slice()
                .iter()
                .find(|(entry_key, _)| entry_key == key)
                .map(|(_, version)| *version),
        }
    }
}

enum ProjectionCallbacks<E> {
    Ordinary {
        initial: Arc<Initial<E>>,
        fold: Arc<Fold<E>>,
    },
    Prepared {
        frame: SharedRuntimeFrame,
        initial: fn(&SharedRuntimeFrame, &mut PreparedProjectionReservation) -> Result<(), E>,
        fold: fn(
            &SharedRuntimeFrame,
            &[u8],
            &PreparedJournalEntry,
            &mut PreparedProjectionReservation,
        ) -> Result<(), E>,
    },
}

impl<E> ProjectionCallbacks<E> {
    fn run_initial(&self, target: &mut PreparedProjectionReservation) -> Result<(), E> {
        match self {
            Self::Ordinary { initial, .. } => initial(target),
            Self::Prepared { frame, initial, .. } => initial(frame, target),
        }
    }

    fn run_fold(
        &self,
        state: &[u8],
        entry: &PreparedJournalEntry,
        target: &mut PreparedProjectionReservation,
    ) -> Result<(), E> {
        match self {
            Self::Ordinary { fold, .. } => fold(state, entry, target),
            Self::Prepared { frame, fold, .. } => fold(frame, state, entry, target),
        }
    }
}

/// An ordered byte-state projection. The next state is written into a reserved
/// snapshot, separate from the current state and journal page.
pub struct PreparedProjection<E> {
    key: ProjectionKey,
    version: ProjectionVersion,
    accepted: AcceptedEvents,
    callbacks: ProjectionCallbacks<E>,
}

impl<E> PreparedProjection<E> {
    #[must_use]
    /// Configure the projection identity, accepted event versions, and state-writing callbacks.
    pub fn new(
        key: ProjectionKey,
        version: ProjectionVersion,
        accepted: BTreeMap<(EventGroupId, EventTag), EventVersion>,
        initial: impl Fn(&mut PreparedProjectionReservation) -> Result<(), E> + Send + Sync + 'static,
        fold: impl Fn(&[u8], &PreparedJournalEntry, &mut PreparedProjectionReservation) -> Result<(), E>
        + Send
        + Sync
        + 'static,
    ) -> Self {
        Self {
            key,
            version,
            accepted: AcceptedEvents::Ordinary(accepted),
            callbacks: ProjectionCallbacks::Ordinary {
                initial: Arc::new(initial),
                fold: Arc::new(fold),
            },
        }
    }

    /// Checked regional storage demand for a prepared projection with `accepted_count` entries and callbacks `(I, F)`.
    ///
    /// # Errors
    /// Returns an invalid-layout or arithmetic-overflow error if the accepted table or callback frame cannot be sized.
    pub fn storage_bytes<I, F>(accepted_count: usize) -> Result<Bytes, MemoryError> {
        let accepted = Layout::array::<AcceptedEntry>(accepted_count)
            .map(|layout| Bytes::new(layout.size()))
            .map_err(|_| MemoryError::InvalidLayout)?;
        let callbacks = FramePool::storage_bytes(1, Layout::new::<(I, F)>())?;
        accepted.checked_add(callbacks)
    }

    /// Provision a projection whose accepted event map and callbacks reside strictly in caller-selected regional storage.
    ///
    /// # Errors
    /// Returns a memory error if the region cannot back the accepted event table or callback frame.
    pub fn prepare<I, F>(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        key: ProjectionKey,
        version: ProjectionVersion,
        accepted: &[(EventGroupId, EventTag, EventVersion)],
        initial: I,
        fold: F,
    ) -> Result<Self, MemoryError>
    where
        I: Fn(&mut PreparedProjectionReservation) -> Result<(), E> + Send + Sync + 'static,
        F: Fn(&[u8], &PreparedJournalEntry, &mut PreparedProjectionReservation) -> Result<(), E>
            + Send
            + Sync
            + 'static,
    {
        fn invoke_initial<E, I, F>(
            frame: &SharedRuntimeFrame,
            target: &mut PreparedProjectionReservation,
        ) -> Result<(), E>
        where
            I: Fn(&mut PreparedProjectionReservation) -> Result<(), E> + Send + Sync + 'static,
        {
            // SAFETY: `prepare` initializes this shared frame with `(I, F)`.
            let (initial, _) = unsafe { frame.pointer().cast::<(I, F)>().as_ref() };
            initial(target)
        }
        fn invoke_fold<E, I, F>(
            frame: &SharedRuntimeFrame,
            state: &[u8],
            entry: &PreparedJournalEntry,
            target: &mut PreparedProjectionReservation,
        ) -> Result<(), E>
        where
            F: Fn(
                    &[u8],
                    &PreparedJournalEntry,
                    &mut PreparedProjectionReservation,
                ) -> Result<(), E>
                + Send
                + Sync
                + 'static,
        {
            // SAFETY: `prepare` initializes this shared frame with `(I, F)`.
            let (_, fold) = unsafe { frame.pointer().cast::<(I, F)>().as_ref() };
            fold(state, entry, target)
        }
        Self::storage_bytes::<I, F>(accepted.len())?;
        let mut table = FixedVector::prepare(memory.allocator(region)?, accepted.len())?;
        for (group, tag, event_version) in accepted {
            table.push_reserved(((group.clone(), tag.clone()), *event_version));
        }
        let frames = memory.frames(region, 1, Layout::new::<(I, F)>())?;
        let frame = frames.reserve::<(I, F)>()?.share((initial, fold));
        Ok(Self {
            key,
            version,
            accepted: AcceptedEvents::Prepared(table),
            callbacks: ProjectionCallbacks::Prepared {
                frame,
                initial: invoke_initial::<E, I, F>,
                fold: invoke_fold::<E, I, F>,
            },
        })
    }

    /// Fold one validated page and atomically publish its checkpoint and bytes.
    /// The page and both scratch snapshots exist before the first fold.
    ///
    /// # Errors
    /// Returns store or journal failure, projection-version mismatch, truncated history, cursor-ahead failure, selected fold failure, or prepared snapshot refusal.
    pub fn advance(
        &self,
        journal: &PreparedMemoryEventJournal,
        store: &PreparedMemoryProjectionStore,
        limit: NonZeroUsize,
    ) -> Result<PreparedProjectionAdvance, PreparedProjectionAdvanceError<E>> {
        let current = store
            .load(&self.key)
            .map_err(ProjectionAdvanceError::Store)?;
        if let Some(snapshot) = &current
            && snapshot.version != self.version
        {
            return Err(ProjectionAdvanceError::ProjectionVersionMismatch {
                expected: self.version,
                actual: snapshot.version,
            });
        }
        let expected = current.as_ref().map(|snapshot| snapshot.checkpoint);
        let after = expected.unwrap_or(JournalCursor::new(0));
        let page = match journal
            .read_prepared(&self.key.stream, after, limit)
            .map_err(ProjectionAdvanceError::Journal)?
        {
            PreparedJournalReadOutcome::Complete(page) => page,
            PreparedJournalReadOutcome::HistoryTruncated { first_available } => {
                return Err(ProjectionAdvanceError::HistoryTruncated { first_available });
            }
            PreparedJournalReadOutcome::CursorAhead { head } => {
                return Err(ProjectionAdvanceError::CursorAhead { head });
            }
        };
        let entries = page.entries();
        validate_journal_positions(
            entries.iter().map(|entry| {
                (
                    entry.sequence,
                    entry.header.journal == self.key.stream.journal
                        && entry.header.aggregate == self.key.stream.aggregate,
                )
            }),
            page.next,
            page.has_more,
            after,
            limit,
        )
        .map_err(ProjectionAdvanceError::InvalidJournalRead)?;
        if entries.is_empty() {
            if let Some(snapshot) = current {
                return Ok(PreparedProjectionAdvance::Current(snapshot));
            }
            let mut state = store.reserve_snapshot().map_err(prepared_memory)?;
            self.callbacks
                .run_initial(&mut state)
                .map_err(ProjectionAdvanceError::Fold)?;
            let snapshot = store
                .finish_snapshot(self.key.clone(), self.version, after, state)
                .map_err(ProjectionAdvanceError::Store)?;
            return Ok(PreparedProjectionAdvance::Current(snapshot));
        }
        self.validate_events(entries)?;
        let mut state = store.reserve_snapshot().map_err(prepared_memory)?;
        let mut next = store.reserve_snapshot().map_err(prepared_memory)?;
        if let Some(snapshot) = current {
            state
                .extend_from_slice(snapshot.state.as_ref())
                .map_err(prepared_memory)?;
        } else {
            self.callbacks
                .run_initial(&mut state)
                .map_err(ProjectionAdvanceError::Fold)?;
        }
        for entry in entries {
            next.clear();
            self.callbacks
                .run_fold(state.as_slice(), entry, &mut next)
                .map_err(ProjectionAdvanceError::Fold)?;
            std::mem::swap(&mut state, &mut next);
        }
        match store
            .compare_exchange(self.key.clone(), expected, self.version, page.next, state)
            .map_err(ProjectionAdvanceError::Store)?
        {
            PreparedProjectionWrite::Committed(snapshot) => {
                Ok(PreparedProjectionAdvance::Advanced {
                    snapshot,
                    has_more: page.has_more,
                })
            }
            PreparedProjectionWrite::Conflict(snapshot) => {
                Ok(PreparedProjectionAdvance::Conflict(snapshot))
            }
            PreparedProjectionWrite::VersionConflict(actual) => {
                Err(ProjectionAdvanceError::ProjectionVersionMismatch {
                    expected: self.version,
                    actual,
                })
            }
        }
    }
    fn validate_events(
        &self,
        entries: &[PreparedJournalEntry],
    ) -> Result<(), PreparedProjectionAdvanceError<E>> {
        for entry in entries {
            let key = (entry.header.group.clone(), entry.header.tag.clone());
            let Some(expected) = self.accepted.get(&key) else {
                return Err(ProjectionAdvanceError::UnexpectedEvent {
                    group: key.0,
                    tag: key.1,
                });
            };
            if expected != entry.header.version {
                return Err(ProjectionAdvanceError::EventVersionMismatch {
                    group: key.0,
                    tag: key.1,
                    expected,
                    actual: entry.header.version,
                });
            }
        }
        Ok(())
    }
}

const fn prepared_memory<E>(
    error: crate::memory::MemoryError,
) -> PreparedProjectionAdvanceError<E> {
    ProjectionAdvanceError::Store(PreparedProjectionError::Memory(error))
}
