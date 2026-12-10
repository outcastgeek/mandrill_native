//! Fixed backing for the existing JSON writer and its codec boundaries.
use super::{JsonWriterSink, SchemaIssue};
use crate::memory::{
    Admission, AdmissionBundle, Buffer, Bytes, CapacityUnit, FixedVector, FramePool, MemoryError,
    PreparedMemory, RegionId, RetainedFrameValue, RuntimeFrame, SharedSlot, SlotLease, SlotPool,
};

/// Caller-selected physical JSON writer and codec-boundary backing.
///
/// Storage exhaustion reports a `SchemaIssueKind::Memory` cause, distinct from
/// the logical byte and depth limits in `JsonWriterPolicy`; boundary snapshot
/// scarcity retains its `WriterBoundaries` category.
#[derive(Clone, Copy, Debug)]
pub struct PreparedJsonWriterCapacity {
    /// Simultaneously admitted writers.
    pub writers: usize,
    /// Buffered output bytes per writer (unused by sink-mode writers).
    pub output_bytes: usize,
    /// Retained property-name bytes per writer.
    pub name_bytes: usize,
    /// Concurrent retained property names per writer.
    pub names: usize,
    /// Concurrent open container frames per writer.
    pub depth: usize,
    /// Fixed tree traversal depth per writer.
    pub tree_frames: usize,
    /// Concurrent codec boundary snapshots across this pool.
    pub boundaries: usize,
}
#[derive(Clone, Copy)]
/// Explicit managed/native JSON traversal frame stored in prepared writer scratch.
pub(super) struct TreeFrame {
    /// Index of the next child visited by the bounded tree traversal.
    pub next: usize,
}
#[derive(Clone, Copy)]
/// Byte range identifying one retained property name for duplicate detection.
pub(super) struct NameSpan {
    /// Inclusive byte offset of the retained property name.
    pub start: usize,
    /// Exclusive byte offset of the retained property name.
    pub end: usize,
}
#[derive(Clone, Copy)]
/// Parser container frame retaining accumulated values and the next permitted grammar transition.
pub(super) enum Container {
    /// Ordered array container whose children retain their original positional meaning.
    Array {
        /// Monotonic container identity checked across writer codec boundaries.
        serial: u64,
        /// Number of children or bytes already charged to this container operation.
        count: usize,
    },
    /// Named-member object retaining the selected duplicate and member-order policy.
    Object {
        /// Monotonic container identity checked across writer codec boundaries.
        serial: u64,
        /// Property-name index position before opening this object.
        names_base: usize,
        /// Retained-name byte position restored when this object closes.
        bytes_base: usize,
        /// Number of children or bytes already charged to this container operation.
        count: usize,
        /// Whether an object property name has been emitted without its corresponding value.
        pending: bool,
    },
}
#[derive(Clone, Copy)]
/// Container identity and completion counters saved before invoking a child writer witness.
pub(super) enum BoundaryFrame {
    /// Ordered array container whose children retain their original positional meaning.
    Array {
        /// Monotonic container identity checked across writer codec boundaries.
        serial: u64,
        /// Number of children or bytes already charged to this container operation.
        count: usize,
    },
    /// Named-member object retaining the selected duplicate and member-order policy.
    Object {
        /// Monotonic container identity checked across writer codec boundaries.
        serial: u64,
        /// Number of children or bytes already charged to this container operation.
        count: usize,
        /// Whether an object property name has been emitted without its corresponding value.
        pending: bool,
    },
}
/// Physical output/name buffers and bounded container/tree stacks owned by one writer slot.
pub(super) struct Storage {
    /// Prepared byte backing used by buffered writer mode.
    pub output: Buffer<'static>,
    /// Retained property-name bytes used for duplicate detection.
    pub names: Buffer<'static>,
    /// Byte ranges indexing retained property names.
    pub index: FixedVector<'static, NameSpan>,
    /// Bounded stack of currently open JSON containers.
    pub containers: FixedVector<'static, Container>,
    /// Bounded stack used while traversing existing JSON values.
    pub tree: FixedVector<'static, TreeFrame>,
    /// Monotonic identity assigned to newly opened containers.
    pub serial: u64,
}
/// Pre-admitted copy of container identities and counters at a codec boundary.
pub(super) struct Snapshot {
    /// Container states retained at a codec boundary.
    pub frames: FixedVector<'static, BoundaryFrame>,
}
/// Retained writer checkpoint used to enforce one complete value at a codec boundary.
pub struct Boundary {
    /// Pre-held codec-boundary snapshot retaining open-container state for validation.
    pub(super) snapshot: SlotLease<'static, Snapshot>,
    /// Original JSON number spelling retained without parsing through a floating-point value.
    pub(super) token: SharedSlot<'static, ()>,
    /// Root node index or root-value boundary state for the selected owned document.
    pub(super) root: bool,
}
impl Drop for Boundary {
    fn drop(&mut self) {
        self.snapshot.frames.clear();
    }
}

/// Physically prepared finite writers and snapshot records. Sink frame pool is caller-owned.
pub struct PreparedJsonWriterPool {
    /// Actual document, issue, or writer backing retained until the final owner retires.
    pub(super) storage: SlotPool<'static, Storage>,
    /// Borrowed token cursor or physical writer identity tokens used by this operation.
    pub(super) tokens: SlotPool<'static, ()>,
    /// Provisioned codec-boundary records checked out before entering child writer witnesses.
    pub(super) snapshots: SlotPool<'static, Snapshot>,
    /// Separately supplied frame pool retaining typed payload owners beyond vector assembly.
    pub(super) frames: FramePool<'static>,
    /// Selected diagnostic backing or pre-admitted issue collection retained for this invocation.
    pub(super) issues: Option<IssueMemoryOwner>,
    /// Optional selected work-unit authority charged with actual checked-out writer storage.
    admission: Option<Admission<'static, 1>>,
}

/// Native or counted-prepared ownership of the selected diagnostic storage.
pub(super) enum IssueMemoryOwner {
    /// Native ownership or allocation backend preserving ordinary behavior.
    Ordinary(
        /** Native ownership or allocation backend preserving ordinary behavior. */
        std::sync::Arc<super::PreparedIssueMemory>,
    ),
    /// Caller-provisioned counted backing whose capacity and lifetime remain explicit.
    Prepared(
        /** Physical backing owner retaining this payload generation until final release. */
        crate::memory::SharedFrameValue<super::PreparedIssueMemory>,
    ),
}

impl IssueMemoryOwner {
    /// Fallibly retains the same operation-state generation without duplicating child payloads.
    fn try_clone(&self) -> Result<Self, MemoryError> {
        match self {
            Self::Ordinary(owner) => Ok(Self::Ordinary(std::sync::Arc::clone(owner))),
            Self::Prepared(owner) => owner.try_clone().map(Self::Prepared),
        }
    }
}

impl std::ops::Deref for IssueMemoryOwner {
    /// Borrowed payload or mutable scratch exposed by this retained ownership adapter.
    type Target = super::PreparedIssueMemory;

    /// Borrows the retained payload without changing physical storage or generation identity.
    fn deref(&self) -> &Self::Target {
        match self {
            Self::Ordinary(owner) => owner,
            Self::Prepared(owner) => owner.value(),
        }
    }
}
/// A fully admitted sink writer, before its sink value is constructed.
pub struct PreparedJsonWriterSinkReservation<T: JsonWriterSink> {
    /// Exact physical frame reservation retained for the corresponding typed payload.
    frame: crate::memory::FrameReservation<'static, RetainedFrameValue<T, Core>>,
    /// Admitted writer storage, identity, issue owner, and quota retained until output retirement.
    core: Core,
    /// Caller-selected logical limits, field behavior, and error-accumulation policy.
    policy: super::JsonWriterPolicy,
}
impl<T: JsonWriterSink> PreparedJsonWriterSinkReservation<T> {
    /// Publish the concrete sink into its already-reserved frame without further admission.
    #[must_use]
    pub fn publish(self, sink: T) -> super::JsonWriter {
        let sink = Sink::new(self.frame, sink, self.core);
        super::JsonWriter::from_prepared(
            self.policy,
            Owner {
                backing: Backing::Sink(sink),
            },
        )
    }
}
/// A completed buffered JSON output retaining its actual region-backed writer slot.
pub struct PreparedJsonOutput {
    /// Retained backing owner preventing its payload or document generation from being reused.
    pub(super) owner: Owner,
}
impl PreparedJsonOutput {
    /// Borrow the retained complete JSON bytes.
    #[must_use]
    pub fn as_bytes(&self) -> &[u8] {
        self.owner.storage.output.as_slice()
    }
}
impl PreparedJsonWriterCapacity {
    /// Actual region payload and pool bookkeeping; frame pool backing is separately supplied.
    ///
    /// # Errors
    /// Returns a memory error if a scratch layout or combined writer storage demand overflows.
    pub fn storage_bytes(self) -> Result<Bytes, MemoryError> {
        let names = std::alloc::Layout::array::<NameSpan>(self.names)
            .map_err(|_| MemoryError::InvalidLayout)?
            .size();
        let containers = std::alloc::Layout::array::<Container>(self.depth)
            .map_err(|_| MemoryError::InvalidLayout)?
            .size();
        let tree = std::alloc::Layout::array::<TreeFrame>(self.tree_frames)
            .map_err(|_| MemoryError::InvalidLayout)?
            .size();
        let snapshot = std::alloc::Layout::array::<BoundaryFrame>(self.depth)
            .map_err(|_| MemoryError::InvalidLayout)?
            .size();
        let writer = Bytes::new(self.output_bytes)
            .checked_add(Bytes::new(self.name_bytes))?
            .checked_add(Bytes::new(names))?
            .checked_add(Bytes::new(containers))?
            .checked_add(Bytes::new(tree))?;
        SlotPool::<Storage>::storage_bytes(self.writers)?
            .checked_add(SlotPool::<()>::storage_bytes(self.writers)?)?
            .checked_add(SlotPool::<Snapshot>::storage_bytes(self.boundaries)?)?
            .checked_add(writer.checked_mul(self.writers)?)?
            .checked_add(Bytes::new(snapshot).checked_mul(self.boundaries)?)
    }
}
impl PreparedJsonWriterPool {
    /// Borrows selected prepared diagnostic storage while retaining its existing owner boundary.
    pub(super) fn issue_memory(&self) -> Option<&super::PreparedIssueMemory> {
        self.issues.as_deref()
    }
    /// Provision all fixed writer and boundary records before writer admission.
    ///
    /// # Errors
    /// Returns a memory error if the selected region cannot prepare every writer scratch owner.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        capacity: PreparedJsonWriterCapacity,
        frames: FramePool<'static>,
    ) -> Result<Self, MemoryError> {
        let _ = capacity.storage_bytes()?;
        let storage = memory.slots(region, capacity.writers, |_| {
            Ok(Storage {
                output: memory.buffer(region, Bytes::new(capacity.output_bytes))?,
                names: memory.buffer(region, Bytes::new(capacity.name_bytes))?,
                index: FixedVector::prepare(memory.allocator(region)?, capacity.names)?,
                containers: FixedVector::prepare(memory.allocator(region)?, capacity.depth)?,
                tree: FixedVector::prepare(memory.allocator(region)?, capacity.tree_frames)?,
                serial: 0,
            })
        })?;
        let tokens = memory.slots(region, capacity.writers, |_| Ok(()))?;
        let snapshots = memory.slots(region, capacity.boundaries, |_| {
            Ok(Snapshot {
                frames: FixedVector::prepare(memory.allocator(region)?, capacity.depth)?,
            })
        })?;
        Ok(Self {
            storage,
            tokens,
            snapshots,
            frames,
            issues: None,
            admission: None,
        })
    }
    /// Select the caller-owned issue backing retained by each admitted writer.
    #[must_use]
    pub fn with_issue_memory(mut self, issues: std::sync::Arc<super::PreparedIssueMemory>) -> Self {
        self.issues = Some(IssueMemoryOwner::Ordinary(issues));
        self
    }

    /// Retain the selected issue owner through every admitted writer.
    #[must_use]
    pub fn with_prepared_issue_memory(
        mut self,
        issues: crate::memory::SharedFrameValue<super::PreparedIssueMemory>,
    ) -> Self {
        self.issues = Some(IssueMemoryOwner::Prepared(issues));
        self
    }
    /// Couple each actual writer storage slot to one Slots work unit. Frames,
    /// snapshots and native sink allocations are separate.
    ///
    /// # Errors
    /// Returns `UnsupportedRunContract` unless the selected admission resource uses slot units.
    pub fn with_admission(mut self, admission: Admission<'static, 1>) -> Result<Self, MemoryError> {
        if admission.capacities().first().map(|capacity| capacity.unit) != Some(CapacityUnit::Slots)
        {
            return Err(MemoryError::UnsupportedRunContract);
        }
        self.admission = Some(admission);
        Ok(self)
    }
    /// Checks out writer storage and identity/boundary backing before constructing a sink or invoking a witness.
    fn reserve_physical(&self) -> Result<Core, MemoryError> {
        let storage = self.storage.checkout()?;
        let token = self.tokens.checkout()?.share();
        let snapshots = self.snapshots.try_clone()?;
        Ok(Core {
            storage,
            token,
            snapshots,
            issues: self
                .issues
                .as_ref()
                .map(IssueMemoryOwner::try_clone)
                .transpose()?,
            quota: None,
        })
    }
    /// Claims the optional actual work-unit charge paired with the checked-out writer storage.
    fn admit_quota(&self, core: &mut Core) -> Result<(), MemoryError> {
        if let Some(admission) = &self.admission {
            core.quota = Some(admission.reserve([1], [0])?);
        }
        Ok(())
    }
    /// Checks out physical operation or builder ownership before invoking child codecs or constructors.
    fn reserve(&self) -> Result<Core, MemoryError> {
        let mut core = self.reserve_physical()?;
        self.admit_quota(&mut core)?;
        Ok(core)
    }
    /// Admit a buffered writer whose finished bytes retain the actual prepared slot.
    ///
    /// # Errors
    /// Returns a memory error if physical writer storage or selected work admission is unavailable.
    pub fn admit_buffered(
        &self,
        policy: super::JsonWriterPolicy,
    ) -> Result<super::JsonWriter, MemoryError> {
        Ok(super::JsonWriter::from_prepared(
            policy,
            Owner {
                backing: Backing::Buffered(self.reserve()?),
            },
        ))
    }
    /// Admit a counting writer using the same prepared structural state without output or sink backing.
    ///
    /// # Errors
    /// Returns a memory error if physical writer storage or selected work admission is unavailable.
    pub fn admit_counting(
        &self,
        policy: super::JsonWriterPolicy,
    ) -> Result<super::JsonWriter, MemoryError> {
        Ok(super::JsonWriter::from_prepared(
            policy,
            Owner {
                backing: Backing::Counting(self.reserve()?),
            },
        ))
    }
    /// Admits byte-counting mode with its actual writer owner and selected logical policy.
    pub(crate) fn admit_serde_counting(
        &self,
        policy: super::JsonWriterPolicy,
    ) -> Result<super::JsonWriter, MemoryError> {
        Ok(super::JsonWriter::from_serde_counting(
            policy,
            Owner {
                backing: Backing::Counting(self.reserve()?),
            },
        ))
    }
    /// Admit a buffered writer using `serde_json`'s short escapes for backspace
    /// and form feed. It uses the same prepared backing and bounds as
    /// [`Self::admit_buffered`]; it does not invoke Serde or allocate a second
    /// output buffer.
    ///
    /// # Errors
    /// Returns a memory error if physical writer storage or selected work admission is unavailable.
    pub fn admit_serde_buffered(
        &self,
        policy: super::JsonWriterPolicy,
    ) -> Result<super::JsonWriter, MemoryError> {
        Ok(super::JsonWriter::from_serde_counting(
            policy,
            Owner {
                backing: Backing::Buffered(self.reserve()?),
            },
        ))
    }
    /// Exact caller-frame layout required for this sink and its retained writer footer.
    #[must_use]
    pub const fn sink_layout<T: JsonWriterSink>() -> std::alloc::Layout {
        std::alloc::Layout::new::<RetainedFrameValue<T, Core>>()
    }
    /// Reserve writer, identity, snapshot-pool ownership and concrete sink frame before sink creation.
    /// Each codec boundary subsequently checks out its own actual snapshot before its callback.
    ///
    /// # Errors
    /// Returns a memory error if writer storage, the concrete sink frame, or selected work admission is unavailable.
    pub fn reserve_sink<T: JsonWriterSink>(
        &self,
        policy: super::JsonWriterPolicy,
    ) -> Result<PreparedJsonWriterSinkReservation<T>, MemoryError> {
        let mut core = self.reserve_physical()?;
        let frame = self.frames.reserve::<RetainedFrameValue<T, Core>>()?;
        self.admit_quota(&mut core)?;
        Ok(PreparedJsonWriterSinkReservation {
            frame,
            core,
            policy,
        })
    }
    /// Admit every physical owner before running the sink factory.
    ///
    /// # Errors
    /// Returns the admission error with the original uncalled factory if writer/sink storage or work admission is unavailable.
    pub fn admit_sink<T, F>(
        &self,
        policy: super::JsonWriterPolicy,
        factory: F,
    ) -> Result<super::JsonWriter, (MemoryError, F)>
    where
        T: JsonWriterSink,
        F: FnOnce() -> T,
    {
        let reservation = match self.reserve_sink::<T>(policy) {
            Ok(value) => value,
            Err(error) => return Err((error, factory)),
        };
        Ok(reservation.publish(factory()))
    }
}
/// Typed sink payload paired with its admitted writer core and matching completion dispatch.
struct Sink {
    /// Exact physical frame reservation retained for the corresponding typed payload.
    frame: RuntimeFrame,
    /// Admitted writer storage, identity, issue owner, and quota retained until output retirement.
    core: std::ptr::NonNull<Core>,
    /// Type-matched sink-writing shim borrowing the concrete retained sink payload.
    write: fn(&mut RuntimeFrame, &[u8]) -> Result<(), SchemaIssue>,
    /// Type-matched sink-completion shim consuming the concrete retained sink payload.
    finish: fn(&mut RuntimeFrame) -> Result<(), SchemaIssue>,
}
impl Sink {
    /// Creates the typed descriptor or cursor from its supplied owners without invoking deferred child codec callbacks.
    fn new<T: JsonWriterSink>(
        reservation: crate::memory::FrameReservation<'static, RetainedFrameValue<T, Core>>,
        value: T,
        core: Core,
    ) -> Self {
        /// Writes the typed value through genuine direct witnesses using the caller's existing writer ownership.
        fn write<T: JsonWriterSink>(
            frame: &mut RuntimeFrame,
            bytes: &[u8],
        ) -> Result<(), SchemaIssue> {
            // SAFETY: this vtable is paired with the exact initialized retained T/Core frame;
            // exclusive Sink access prevents aliasing and T is not structurally pinned.
            let value =
                unsafe { RetainedFrameValue::<T, Core>::value_pointer(frame.pointer().cast()) };
            unsafe { value.as_ptr().as_mut() }
                .ok_or_else(|| SchemaIssue::new(super::SchemaIssueKind::InvalidDefinition))?
                .write(bytes)
        }
        /// Publishes the completed admitted output after checking its promised value/container boundary.
        fn finish<T: JsonWriterSink>(frame: &mut RuntimeFrame) -> Result<(), SchemaIssue> {
            // SAFETY: the exact same concrete frame and exclusive access proof applies.
            let value =
                unsafe { RetainedFrameValue::<T, Core>::value_pointer(frame.pointer().cast()) };
            unsafe { value.as_ptr().as_mut() }
                .ok_or_else(|| SchemaIssue::new(super::SchemaIssueKind::InvalidDefinition))?
                .finish()
        }
        let frame = reservation.retain_parts(value, core);
        // SAFETY: frame was just initialized with exactly T/Core and owns its live footer.
        let core = unsafe { RetainedFrameValue::<T, Core>::footer_pointer(frame.pointer().cast()) };
        Self {
            frame,
            core,
            write: write::<T>,
            finish: finish::<T>,
        }
    }
}
// SAFETY: the unique frame owns both Send sink and Send footer; the pointer addresses
// that footer only while its frame is alive, and cannot be accessed concurrently.
unsafe impl Send for Sink {}
// SAFETY: construction requires T: JsonWriterSink (therefore Sync); Core is Sync,
// shared access exposes only an immutable footer, and invocation needs &mut Sink.
unsafe impl Sync for Sink where Core: Sync {}
/// Writer storage, identity, issue authority, and work-unit charge retained as one ownership boundary.
pub(super) struct Core {
    /// Exclusive prepared writer storage retained until this owner retires.
    pub storage: SlotLease<'static, Storage>,
    /// Shared writer identity used to verify boundary provenance.
    pub token: SharedSlot<'static, ()>,
    /// Pool supplying bounded codec-boundary checkpoints.
    pub snapshots: SlotPool<'static, Snapshot>,
    /// Optional prepared diagnostic storage used by this writer.
    pub issues: Option<IssueMemoryOwner>,
    /// Actual admitted work-unit charge retained with the writer or completed output.
    quota: Option<AdmissionBundle<'static, 1>>,
}
impl Drop for Core {
    fn drop(&mut self) {
        self.storage.output.clear();
        self.storage.names.clear();
        self.storage.index.clear();
        self.storage.containers.clear();
        self.storage.tree.clear();
        self.storage.serial = 0;
    }
}
/// Buffered, counting-only, or typed external-sink ownership used by the same writer protocol.
enum Backing {
    /// Retained finite output buffer owned by the checked-out writer slot.
    Buffered(/** Retained finite output buffer owned by the checked-out writer slot. */ Core),
    /// Byte-counting-only output with no buffered application bytes.
    Counting(/** Byte-counting-only output with no buffered application bytes. */ Core),
    /// Decoded text could not be accepted by the selected storage sink.
    Sink(/** Decoded text could not be accepted by the selected storage sink. */ Sink),
}
/// Retained writer storage or issue-kind backing returned only after its payload is retired.
pub(super) struct Owner {
    /// Actual selected input/output representation owner retained through child execution.
    backing: Backing,
}
impl std::ops::Deref for Owner {
    /// Borrowed payload or mutable scratch exposed by this retained ownership adapter.
    type Target = Core;
    /// Borrows the retained payload without changing physical storage or generation identity.
    fn deref(&self) -> &Core {
        match &self.backing {
            Backing::Buffered(core) | Backing::Counting(core) => core,
            Backing::Sink(sink) => {
                // SAFETY: the frame owns its initialized Core footer until its own retirement.
                unsafe { sink.core.as_ref() }
            }
        }
    }
}
impl std::ops::DerefMut for Owner {
    /// Mutably borrows exclusively held scratch without admitting replacement storage.
    fn deref_mut(&mut self) -> &mut Core {
        match &mut self.backing {
            Backing::Buffered(core) | Backing::Counting(core) => core,
            Backing::Sink(sink) => {
                // SAFETY: exclusive Owner access is the only path to the footer and frame is live.
                unsafe { sink.core.as_mut() }
            }
        }
    }
}
impl Owner {
    /// Report whether this owner uses counting or external-sink output.
    pub const fn has_sink(&self) -> bool {
        matches!(self.backing, Backing::Sink(_) | Backing::Counting(_))
    }
    /// Write bytes through a sink, count them without storage, or defer buffered output.
    pub fn write_sink(&mut self, bytes: &[u8]) -> Option<Result<(), SchemaIssue>> {
        match &mut self.backing {
            Backing::Buffered(_) => None,
            Backing::Counting(_) => Some(Ok(())),
            Backing::Sink(sink) => Some((sink.write)(&mut sink.frame, bytes)),
        }
    }
    /// Finish external sink output, accepting counting mode and deferring buffered mode.
    pub fn finish_sink(&mut self) -> Option<Result<(), SchemaIssue>> {
        match &mut self.backing {
            Backing::Buffered(_) => None,
            Backing::Counting(_) => Some(Ok(())),
            Backing::Sink(sink) => Some((sink.finish)(&mut sink.frame)),
        }
    }
}
