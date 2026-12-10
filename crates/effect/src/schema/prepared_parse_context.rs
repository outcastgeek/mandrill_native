//! Finite backing for existing `ParseContext` roots and immutable path snapshots.
use super::{IssueBudget, IssueSegment, ParseContext, SchemaPolicy};
use crate::memory::{
    Bytes, FixedVector, MemoryError, PreparedMemory, RegionId, SharedSlot, SlotPool,
};
use std::cell::UnsafeCell;
use std::sync::atomic::{AtomicUsize, Ordering, fence};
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
    /// Root/path controls and the shared path registry Arc.
    pub startup_arc_controls: usize,
    /// Arc payload bytes, excluding Arc headers and allocator rounding.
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
/// Registry-owned root counter cell retained for the full invocation lifetime.
struct RootControl {
    /// Shared prepared invocation counters retained by this root owner.
    counts: SharedSlot<'static, Mutex<Counts>>,
}
/// Provisioned root-control registry guarded during independent invocation admission.
struct RootRegistry {
    /// Provisioned root controls checked out for independent parse runs.
    controls: Mutex<FixedVector<'static, Arc<RootControl>>>,
    /// Rotating scan cursor reducing repeated scans over busy slots.
    cursor: AtomicUsize,
}
#[derive(Clone)]
/// Retained invocation counter identity and selected issue/validation pools.
pub(super) struct RootRef {
    /// Retained root/path control identifying its physical backing generation.
    control: Arc<RootControl>,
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
    /// Lock shared invocation counters, recovering poisoned state.
    pub fn lock(&self) -> MutexGuard<'_, Counts> {
        self.control
            .counts
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
    }
}
/// Immutable published path segments protected by a reader-loan count.
struct PathPayload {
    /// Number of live immutable path readers preventing mutation or final cleanup.
    loans: AtomicUsize,
    /// Ordered child values or immutable path segments retained by this owner.
    values: UnsafeCell<FixedVector<'static, IssueSegment>>,
}
// SAFETY: only an exclusive unpublished vacancy writes; after publication every
// reader retains a loan. Last-loan cleanup starts only after all readers retire.
unsafe impl Sync for PathPayload {}
/// Registry-owned path payload allowing reuse only after its final immutable loan leaves.
struct PathControl {
    /// Typed array, path, or diagnostic payload installed in its selected backing.
    payload: SharedSlot<'static, PathPayload>,
}
/// Distinguishes logical path-depth refusal from physical path-storage admission refusal.
pub(super) enum PathError {
    /// Logical path-depth or resource admission limit was reached.
    Resource(
        /** Specific logical resource whose selected bound was exhausted. */ super::SchemaResource,
    ),
    /// Physical storage or retained-owner admission refused.
    Memory(/** Exact physical admission or retained-owner refusal reason. */ MemoryError),
}
/// Provisioned path-control registry selecting unpublished segment-vector vacancies.
struct PathRegistry {
    /// Provisioned path controls selecting unpublished segment-vector vacancies.
    controls: Mutex<FixedVector<'static, Arc<PathControl>>>,
    /// Rotating scan cursor reducing repeated scans over busy slots.
    cursor: AtomicUsize,
}
/// Provisioned registry selecting exclusive unpublished vacancies for new path snapshots.
struct Paths {
    /// Provisioned registry retaining reusable physical root or path controls.
    registry: SharedSlot<'static, PathRegistry>,
}
/// Immutable path loan retaining both its physical segment vector and registry.
pub(super) struct PathRef {
    /// Retained root/path control identifying its physical backing generation.
    control: Arc<PathControl>,
    /// Physical issue-path storage or registry retained by this owner.
    paths: Arc<Paths>,
}
impl Clone for PathRef {
    /// Retains or copies the same semantic value while preserving the documented native/prepared ownership behavior.
    fn clone(&self) -> Self {
        let control = Arc::clone(&self.control);
        control.payload.loans.fetch_add(1, Ordering::Relaxed);
        Self {
            control,
            paths: Arc::clone(&self.paths),
        }
    }
}
impl PathRef {
    /// Borrows immutable path segments while this reader loan prevents mutation or reclamation.
    fn values(&self) -> &[IssueSegment] {
        // SAFETY: a live loan prevents any mutation or final cleanup of this snapshot.
        unsafe { (&*self.control.payload.values.get()).as_slice() }
    }
    /// Retain a new immutable path snapshot with the supplied child segment appended.
    pub fn child(&self, segment: IssueSegment) -> Result<Self, PathError> {
        let capacity = self
            .values()
            .len()
            .checked_add(1)
            .ok_or(PathError::Resource(super::SchemaResource::Depth))?;
        // SAFETY: this live immutable loan prevents path mutation or reclamation.
        let limit = unsafe { (&*self.control.payload.values.get()).capacity() };
        if capacity > limit {
            return Err(PathError::Resource(super::SchemaResource::Depth));
        }
        let mut vacancy = self
            .paths
            .reserve()
            .map_err(|_| PathError::Resource(super::SchemaResource::ContextPaths))?;
        for item in self.values() {
            vacancy
                .push(item.try_clone_prepared().map_err(PathError::Memory)?)
                .map_err(|_| PathError::Resource(super::SchemaResource::Depth))?;
        }
        vacancy
            .push(segment)
            .map_err(|_| PathError::Resource(super::SchemaResource::Depth))?;
        Ok(vacancy.publish(Arc::clone(&self.paths)))
    }
}
impl Drop for PathRef {
    fn drop(&mut self) {
        if self.control.payload.loans.fetch_sub(1, Ordering::Release) == 1 {
            fence(Ordering::Acquire);
            // SAFETY: the last loan is gone (Acquire fence synchronizes with all
            // prior Release decrements) and this Arc prevents registry reuse;
            // values.clear() retires all segments before this Arc drops.
            let values = unsafe { &mut *self.control.payload.values.get() };
            values.clear();
        }
    }
}
/// Exclusive unpublished path storage that must be filled before becoming a shared immutable snapshot.
struct PathVacancy {
    /// Retained root/path control identifying its physical backing generation.
    control: Arc<PathControl>,
    /// Whether the unpublished exclusive path vacancy has become a shared immutable snapshot.
    published: bool,
}
impl PathVacancy {
    /// Appends one admitted value/frame to its selected backing; bounded refusal remains a structured memory issue.
    fn push(&mut self, value: IssueSegment) -> Result<(), IssueSegment> {
        // SAFETY: the sole unpublished vacancy owns this initialized fixed backing.
        let values = unsafe { &mut *self.control.payload.values.get() };
        values.push(value)
    }
    /// Installs initialized state/output into its already-admitted backing and transfers retained ownership to the returned handle.
    fn publish(mut self, paths: Arc<Paths>) -> PathRef {
        self.control.payload.loans.store(1, Ordering::Release);
        self.published = true;
        PathRef {
            control: Arc::clone(&self.control),
            paths,
        }
    }
}
impl Drop for PathVacancy {
    fn drop(&mut self) {
        if !self.published {
            // SAFETY: unpublished vacancy exclusively owns its physical cell.
            let values = unsafe { &mut *self.control.payload.values.get() };
            values.clear();
        }
    }
}
/// Selects the next unused control starting from a rotating cursor.
fn reserve_control<T>(
    controls: &Mutex<FixedVector<'static, Arc<T>>>,
    cursor: &AtomicUsize,
) -> Result<Arc<T>, MemoryError> {
    let mut registry = controls
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner);
    let slice = registry.as_mut_slice();
    let len = slice.len();
    if len == 0 {
        return Err(MemoryError::NoSlot);
    }
    let start = cursor.load(Ordering::Relaxed) % len;
    let (head, tail) = slice.split_at_mut(start);
    for (offset, control) in tail.iter_mut().chain(head.iter_mut()).enumerate() {
        if Arc::get_mut(control).is_some() {
            cursor.store((start + offset + 1) % len, Ordering::Relaxed);
            let chosen = Arc::clone(control);
            drop(registry);
            return Ok(chosen);
        }
    }
    drop(registry);
    Err(MemoryError::NoSlot)
}
impl Paths {
    /// Checks out physical operation or builder ownership before invoking child codecs or constructors.
    fn reserve(&self) -> Result<PathVacancy, MemoryError> {
        let control = reserve_control(&self.registry.controls, &self.registry.cursor)?;
        Ok(PathVacancy {
            control,
            published: false,
        })
    }
}
/// Caller-prepared roots and paths; context clones allocate no control blocks.
///
/// Pass an admitted context to `PureCodec::decode_ref_in` or `encode_ref_in`.
/// Path segments retain their existing owners; `SchemaIssue` payloads and JSON
/// representation traversal remain separately allocated by ordinary paths.
pub struct PreparedParseContextPool {
    /// Provisioned invocation-root counters checked out for independent parse runs.
    roots: SharedSlot<'static, RootRegistry>,
    /// Physical issue-path storage or registry retained by this owner.
    paths: Arc<Paths>,
    /// Selected prepared representation and issue-counting scratch, admitted independently of output backing.
    validation: Option<Arc<super::PreparedJsonValidationPool>>,
    /// Selected diagnostic backing or pre-admitted issue collection retained for this invocation.
    issues: Option<Arc<super::PreparedIssueMemory>>,
}
impl PreparedParseContextCapacity {
    /// Physical selected-region bytes and separately requested startup Arc payloads.
    ///
    /// # Errors
    /// Returns a memory error if a registry/path layout or combined storage demand overflows.
    pub fn demand(self) -> Result<PreparedParseContextDemand, MemoryError> {
        let root_index = std::alloc::Layout::array::<Arc<RootControl>>(self.roots)
            .map_err(|_| MemoryError::InvalidLayout)?;
        let path_index = std::alloc::Layout::array::<Arc<PathControl>>(self.paths)
            .map_err(|_| MemoryError::InvalidLayout)?;
        let segments = std::alloc::Layout::array::<IssueSegment>(self.segments_per_path)
            .map_err(|_| MemoryError::InvalidLayout)?;
        let region_bytes = SlotPool::<Mutex<Counts>>::storage_bytes(self.roots)?
            .checked_add(SlotPool::<PathPayload>::storage_bytes(self.paths)?)?
            .checked_add(SlotPool::<RootRegistry>::storage_bytes(1)?)?
            .checked_add(SlotPool::<PathRegistry>::storage_bytes(1)?)?
            .checked_add(Bytes::new(root_index.size()))?
            .checked_add(Bytes::new(path_index.size()))?
            .checked_add(Bytes::new(segments.size()).checked_mul(self.paths)?)?;
        let controls = self
            .roots
            .checked_add(self.paths)
            .and_then(|n| n.checked_add(1))
            .ok_or(MemoryError::ArithmeticOverflow)?;
        let payload = Bytes::new(std::mem::size_of::<RootControl>())
            .checked_mul(self.roots)?
            .checked_add(Bytes::new(std::mem::size_of::<PathControl>()).checked_mul(self.paths)?)?
            .checked_add(Bytes::new(std::mem::size_of::<Paths>()))?;
        Ok(PreparedParseContextDemand {
            region_bytes,
            startup_arc_controls: controls,
            startup_arc_payload_bytes: payload,
        })
    }
}
impl PreparedParseContextPool {
    /// Prepare all selected-region records before allocating startup Arc controls.
    ///
    /// # Errors
    /// Returns a memory error if the selected region cannot prepare every root, path and registry.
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
            Ok(PathPayload {
                loans: AtomicUsize::new(0),
                values: UnsafeCell::new(FixedVector::prepare(
                    memory.allocator(region)?,
                    capacity.segments_per_path,
                )?),
            })
        })?;
        let mut root_index = Some(FixedVector::prepare(
            memory.allocator(region)?,
            capacity.roots,
        )?);
        let mut path_index = Some(FixedVector::prepare(
            memory.allocator(region)?,
            capacity.paths,
        )?);
        let root_registry = memory.slots(region, 1, |_| {
            Ok(RootRegistry {
                controls: Mutex::new(root_index.take().ok_or(MemoryError::NoSlot)?),
                cursor: AtomicUsize::new(0),
            })
        })?;
        let path_registry = memory.slots(region, 1, |_| {
            Ok(PathRegistry {
                controls: Mutex::new(path_index.take().ok_or(MemoryError::NoSlot)?),
                cursor: AtomicUsize::new(0),
            })
        })?;
        let mut root_registry = root_registry.checkout()?;
        let mut path_registry = path_registry.checkout()?;
        for _ in 0..capacity.roots {
            root_registry
                .controls
                .get_mut()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .push(Arc::new(RootControl {
                    counts: roots.checkout()?.share(),
                }))
                .map_err(|_| MemoryError::NoSlot)?;
        }
        for _ in 0..capacity.paths {
            path_registry
                .controls
                .get_mut()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .push(Arc::new(PathControl {
                    payload: paths.checkout()?.share(),
                }))
                .map_err(|_| MemoryError::NoSlot)?;
        }
        Ok(Self {
            roots: root_registry.share(),
            paths: Arc::new(Paths {
                registry: path_registry.share(),
            }),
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
        let root = reserve_control(&self.roots.controls, &self.roots.cursor)?;
        let root = RootRef {
            control: root,
            validation: self.validation.clone(),
            issues: self.issues.clone(),
        };
        *root.lock() = Counts::default();
        let path = self.paths.reserve()?.publish(Arc::clone(&self.paths));
        let issues = IssueBudget::prepared(policy.parse.limits.issues, root.clone());
        Ok(ParseContext::prepared(policy, root, path, issues))
    }
}
