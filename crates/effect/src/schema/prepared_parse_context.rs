//! Finite backing for existing `ParseContext` roots and immutable path snapshots.
use super::{IssueBudget, IssueSegment, ParseContext, SchemaPolicy};
use crate::memory::{
    Bytes, FixedVector, MemoryError, PreparedMemory, RegionId, SharedSlot, SlotLease, SlotPool,
};
use std::mem::ManuallyDrop;
use std::sync::{Arc, Mutex, MutexGuard};

/// Physical invocation roots and independently retained immutable paths.
#[derive(Clone, Copy, Debug)]
pub struct PreparedParseContextCapacity {
    /// Simultaneously retained root counter records.
    pub roots: usize,
    /// Simultaneously retained path snapshots.
    pub paths: usize,
    /// Maximum segments retained in each path snapshot.
    pub segments_per_path: usize,
}
/// Region bytes and separately classified startup native controls.
#[derive(Clone, Copy, Debug)]
pub struct PreparedParseContextDemand {
    /// Region payload and metadata; allocator overhead is separate.
    pub region_bytes: Bytes,
    /// Startup native `Arc` controls (zero: all root and path controls live in regional slot pools).
    pub startup_arc_controls: usize,
    /// Startup native `Arc` payload bytes (zero: all controls live in regional slot pools).
    pub startup_arc_payload_bytes: Bytes,
}
#[derive(Default)]
/// Invocation counters shared by prepared root references and all nested context snapshots.
pub(super) struct Counts {
    /// Nodes visited across the invocation sharing this root.
    pub nodes: usize,
    /// Pattern work charged against this invocation root.
    pub pattern: usize,
    /// Schema issues charged against this invocation root.
    pub issues: usize,
}
/// Regional root counter ownership preserving cloning refusals as typed `MemoryError`s.
enum RootCounts {
    Live(SharedSlot<'static, Mutex<Counts>>),
    Refused(MemoryError),
}
impl Clone for RootCounts {
    fn clone(&self) -> Self {
        match self {
            Self::Live(counts) => counts.try_clone().map_or_else(Self::Refused, Self::Live),
            Self::Refused(error) => Self::Refused(*error),
        }
    }
}
/// Retained invocation counter identity and selected issue/validation pools.
#[derive(Clone)]
pub(super) struct RootRef {
    /// Shared prepared invocation counters retained by this root owner.
    counts: RootCounts,
    /// Selected prepared representation and issue-counting scratch, admitted independently of output backing.
    validation: Option<Arc<super::PreparedJsonValidationPool>>,
    /// Selected diagnostic backing or pre-admitted issue collection retained for this invocation.
    issues: Option<Arc<super::PreparedIssueMemory>>,
}
impl RootRef {
    /// Borrow diagnostic storage selected for this parse invocation.
    pub fn issue_memory(&self) -> Option<&super::PreparedIssueMemory> {
        self.issues.as_deref()
    }
    /// Borrow prepared representation-validation scratch selected for this root.
    pub fn validation(&self) -> Option<&super::PreparedJsonValidationPool> {
        self.validation.as_deref()
    }
    /// Lock shared invocation counters, returning a deferred ownership refusal if cloning saturated.
    pub fn try_lock(&self) -> Result<MutexGuard<'_, Counts>, MemoryError> {
        match &self.counts {
            RootCounts::Live(counts) => Ok(counts
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)),
            RootCounts::Refused(error) => Err(*error),
        }
    }
}
/// Fixed segment vector stored inside each reusable prepared path slot.
type PathValues = FixedVector<'static, IssueSegment>;

/// Distinguishes logical path-depth refusal from physical path-storage admission refusal.
pub(super) enum PathError {
    /// Logical path-depth or resource admission limit was reached.
    Resource(
        /** Specific logical resource whose selected bound was exhausted. */ super::SchemaResource,
    ),
    /// Physical storage or retained-owner admission refused.
    Memory(/** Exact physical admission or retained-owner refusal reason. */ MemoryError),
}
/// Regional immutable path state preserving cloning refusals as typed `MemoryError`s.
enum PathState {
    Live {
        /// Shared immutable segment vector cleared on final owner retirement.
        values: ManuallyDrop<SharedSlot<'static, PathValues>>,
        /// Path slot pool used to admit child snapshots.
        paths: SlotPool<'static, PathValues>,
    },
    Refused(MemoryError),
}
/// Immutable path loan retaining both its physical segment vector and path pool.
pub(super) struct PathRef(PathState);
impl Clone for PathRef {
    /// Retains the same immutable path snapshot without allocating control blocks.
    fn clone(&self) -> Self {
        match &self.0 {
            PathState::Live { values, paths } => match (values.try_clone(), paths.try_clone()) {
                (Ok(values), Ok(paths)) => Self(PathState::Live {
                    values: ManuallyDrop::new(values),
                    paths,
                }),
                (Err(error), _) | (_, Err(error)) => Self(PathState::Refused(error)),
            },
            PathState::Refused(error) => Self(PathState::Refused(*error)),
        }
    }
}
impl PathRef {
    /// Retain a new immutable path snapshot with the supplied child segment appended.
    pub fn child(&self, segment: IssueSegment) -> Result<Self, PathError> {
        let PathState::Live { values, paths } = &self.0 else {
            let PathState::Refused(error) = self.0 else {
                return Err(PathError::Memory(MemoryError::UnsupportedRunContract));
            };
            return Err(PathError::Memory(error));
        };
        let capacity = values
            .as_slice()
            .len()
            .checked_add(1)
            .ok_or(PathError::Resource(super::SchemaResource::Depth))?;
        if capacity > values.capacity() {
            return Err(PathError::Resource(super::SchemaResource::Depth));
        }
        let mut vacancy = PathVacancy::checkout(paths)
            .map_err(|_| PathError::Resource(super::SchemaResource::ContextPaths))?;
        for item in values.as_slice() {
            vacancy
                .push(item.try_clone_prepared().map_err(PathError::Memory)?)
                .map_err(|_| PathError::Resource(super::SchemaResource::Depth))?;
        }
        vacancy
            .push(segment)
            .map_err(|_| PathError::Resource(super::SchemaResource::Depth))?;
        let paths = paths.try_clone().map_err(PathError::Memory)?;
        vacancy.publish(paths).map_err(PathError::Memory)
    }
}
impl Drop for PathRef {
    fn drop(&mut self) {
        if let PathState::Live { values, .. } = &mut self.0 {
            // SAFETY: `values` is moved out exactly once during `PathRef::drop`.
            let values = unsafe { ManuallyDrop::take(values) };
            if let Some(mut lease) = values.into_last() {
                lease.clear();
            }
        }
    }
}
/// Exclusive unpublished path storage that must be filled before becoming a shared immutable snapshot.
struct PathVacancy {
    /// Exclusive path slot cleared if dropped before publication.
    slot: Option<SlotLease<'static, PathValues>>,
}
impl PathVacancy {
    /// Check out an exclusive empty path slot from the pool.
    fn checkout(paths: &SlotPool<'static, PathValues>) -> Result<Self, MemoryError> {
        Ok(Self {
            slot: Some(paths.checkout()?),
        })
    }
    /// Appends one admitted segment to its exclusive backing; bounded refusal returns the segment.
    fn push(&mut self, value: IssueSegment) -> Result<(), IssueSegment> {
        let Some(slot) = self.slot.as_mut() else {
            return Err(value);
        };
        slot.push(value)
    }
    /// Transitions the initialized exclusive path slot into an immutable shared path handle.
    fn publish(mut self, paths: SlotPool<'static, PathValues>) -> Result<PathRef, MemoryError> {
        let slot = self
            .slot
            .take()
            .ok_or(MemoryError::UnsupportedRunContract)?;
        Ok(PathRef(PathState::Live {
            values: ManuallyDrop::new(slot.share()),
            paths,
        }))
    }
}
impl Drop for PathVacancy {
    fn drop(&mut self) {
        if let Some(mut slot) = self.slot.take() {
            slot.clear();
        }
    }
}
/// Caller-prepared roots and paths; context clones allocate no control blocks.
///
/// Pass an admitted context to `PureCodec::decode_ref_in` or `encode_ref_in`.
/// Path segments retain their existing owners; `SchemaIssue` payloads and JSON
/// representation traversal remain separately allocated by ordinary paths.
pub struct PreparedParseContextPool {
    /// Provisioned invocation-root counters checked out for independent parse runs.
    roots: SlotPool<'static, Mutex<Counts>>,
    /// Provisioned path segment vectors checked out for immutable path snapshots.
    paths: SlotPool<'static, PathValues>,
    /// Selected prepared representation and issue-counting scratch, admitted independently of output backing.
    validation: Option<Arc<super::PreparedJsonValidationPool>>,
    /// Selected diagnostic backing or pre-admitted issue collection retained for this invocation.
    issues: Option<Arc<super::PreparedIssueMemory>>,
}
impl PreparedParseContextCapacity {
    /// Physical selected-region bytes; all root and path controls live in regional slot pools.
    ///
    /// # Errors
    /// Returns a memory error if a slot pool/path layout or combined storage demand overflows.
    pub fn demand(self) -> Result<PreparedParseContextDemand, MemoryError> {
        let segments = std::alloc::Layout::array::<IssueSegment>(self.segments_per_path)
            .map_err(|_| MemoryError::InvalidLayout)?;
        let region_bytes = SlotPool::<Mutex<Counts>>::storage_bytes(self.roots)?
            .checked_add(SlotPool::<PathValues>::storage_bytes(self.paths)?)?
            .checked_add(Bytes::new(segments.size()).checked_mul(self.paths)?)?;
        Ok(PreparedParseContextDemand {
            region_bytes,
            startup_arc_controls: 0,
            startup_arc_payload_bytes: Bytes::new(0),
        })
    }
}
impl PreparedParseContextPool {
    /// Prepare all selected-region root and path slot pools without startup `Arc` allocations.
    ///
    /// # Errors
    /// Returns a memory error if the selected region cannot prepare every root and path slot.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        capacity: PreparedParseContextCapacity,
    ) -> Result<Self, MemoryError> {
        let _ = capacity.demand()?;
        let roots = memory.slots(region, capacity.roots, |_| {
            Ok(Mutex::new(Counts::default()))
        })?;
        let paths = memory.slots(region, capacity.paths, |_| {
            FixedVector::prepare(memory.allocator(region)?, capacity.segments_per_path)
        })?;
        Ok(Self {
            roots,
            paths,
            validation: None,
            issues: None,
        })
    }
    /// Select prepared representation-check scratch and counting writer backing.
    #[must_use]
    pub fn with_json_validation(
        mut self,
        validation: Arc<super::PreparedJsonValidationPool>,
    ) -> Self {
        self.validation = Some(validation);
        self
    }
    /// Select actual prepared path and child ownership for diagnostic operations.
    #[must_use]
    pub fn with_issue_memory(mut self, issues: Arc<super::PreparedIssueMemory>) -> Self {
        self.issues = Some(issues);
        self
    }
    /// Admit a context only when prepared JSON representation validation was selected.
    ///
    /// # Errors
    /// Returns `UnsupportedRunContract` when no JSON validation pool is selected, or a context admission error.
    pub fn try_json_context(&self, policy: SchemaPolicy) -> Result<ParseContext, MemoryError> {
        if self.validation.is_none() {
            return Err(MemoryError::UnsupportedRunContract);
        }
        self.try_context(policy)
    }
    /// Admit both a physical root and initial immutable path before publication.
    ///
    /// # Errors
    /// Returns a memory error if root/path capacity or ownership retention cannot be admitted.
    pub fn try_context(&self, policy: SchemaPolicy) -> Result<ParseContext, MemoryError> {
        let mut counts = self.roots.checkout()?;
        *counts
            .get_mut()
            .unwrap_or_else(std::sync::PoisonError::into_inner) = Counts::default();
        let vacancy = PathVacancy::checkout(&self.paths)?;
        let paths = self.paths.try_clone()?;
        let root = RootRef {
            counts: RootCounts::Live(counts.share()),
            validation: self.validation.clone(),
            issues: self.issues.clone(),
        };
        let path = vacancy.publish(paths)?;
        let issues = IssueBudget::prepared(policy.parse.limits.issues, root.clone());
        Ok(ParseContext::prepared(policy, root, path, issues))
    }
}
