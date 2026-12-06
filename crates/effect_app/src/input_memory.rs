//! Finite input file staging, JSON decoding, and retained sample storage.

use crate::AppMemoryLimits;
use effect::memory::{
    Allocation, Bytes, FixedVector, FramePool, Memory, MemoryError, MemoryPolicy, PreparedMemory,
    RegionId, SlotLease, SlotPool,
};
use effect::{
    DuplicateFields, ParseLimits, ParsePolicy, PreparedChunkPool, PreparedChunkValues,
    PreparedIssueMemory, PreparedIssueMemoryCapacity, PreparedJsonArrayCapacity, PreparedJsonKind,
    PreparedJsonParserCapacity, PreparedJsonParserPool, PreparedJsonWriterCapacity,
    PreparedJsonWriterPool, SchemaErrorMode, SchemaIssue, SchemaIssueKind, UnknownFields,
};
use std::alloc::Layout;
use std::fs::File;
use std::io::{self, Read};
use std::num::NonZeroUsize;
use std::path::Path;

// A record/object or positional record, its samples array, and an integer.
/// Maximum nesting depth needed by the sample document and its integer array.
const INPUT_DEPTH: NonZeroUsize = NonZeroUsize::MIN.saturating_add(2);
/// Failures while loading samples into a selected application memory policy.
#[derive(Debug)]
pub enum InputLoadError {
    /// Physical admission failed or the input exceeded a configured limit.
    Memory(#[doc = "Original typed cause retained for this failure."] MemoryError),
    /// Opening or reading the input failed.
    Io(#[doc = "Original typed cause retained for this failure."] io::Error),
    /// The bounded JSON parser rejected the input.
    Json(#[doc = "Structured bounded JSON diagnostic retaining its source path and failure details."] SchemaIssue),
    /// The document does not match the sample schema.
    Document(#[doc = "Static validation detail identifying the rejected configuration or input shape."] &'static str),
    /// The document supplied no samples.
    EmptySamples,
}

impl From<MemoryError> for InputLoadError {
    /// Preserve the source error in the corresponding typed adapter failure.
    fn from(error: MemoryError) -> Self {
        Self::Memory(error)
    }
}

impl From<io::Error> for InputLoadError {
    /// Preserve the source error in the corresponding typed adapter failure.
    fn from(error: io::Error) -> Self {
        Self::Io(error)
    }
}

/// Preprovisioned input-byte and sample pools reused across admitted input runs.
struct Reusable {
    /// Backing bytes retained for this record, layout, or bounded output.
    bytes: SlotPool<'static, Allocation<'static>>,
    /// Decoded sample backing, sample-array layout, or reusable sample pool.
    samples: PreparedChunkPool<i64>,
}

/// Input-byte backing selected between a reusable lease and a bounded allocation.
enum ByteStorage {
    /// Retain a reusable backing lease until its current operation finishes.
    Reused(#[doc = "Reusable input-byte allocation returned when the current input run releases its lease."] SlotLease<'static, Allocation<'static>>),
    /// Own a bounded allocation created under the selected memory authority.
    Allocated(#[doc = "Bounded input-byte allocation retained during file staging and decoding."] Allocation<'static>),
}

impl ByteStorage {
    /// Borrow the writable input bytes from the selected storage policy.
    fn as_mut_slice(&mut self) -> &mut [u8] {
        match self {
            Self::Reused(lease) => lease,
            Self::Allocated(bytes) => bytes,
        }
    }
}

/// Integer sample backing selected between a reusable chunk and bounded vector allocation.
enum SampleStorage {
    /// Retain a reusable backing lease until its current operation finishes.
    Reused(#[doc = "Reusable decoded integer samples retained through the CPU stage."] PreparedChunkValues<i64>),
    /// Own a bounded allocation created under the selected memory authority.
    Allocated(#[doc = "Bounded allocated integer samples retained through the CPU stage."] FixedVector<'static, i64>),
}

impl SampleStorage {
    /// Append a sample, translating exhausted backing capacity into a collection reservation failure.
    fn push(&mut self, sample: i64) -> Result<(), MemoryError> {
        match self {
            Self::Reused(values) => values.try_push(sample),
            Self::Allocated(values) => values.push(sample),
        }
        .map_err(|_| MemoryError::CollectionReservationFailed)
    }

    /// Borrow decoded integer samples while retaining the storage and input-run lease.
    fn as_slice(&self) -> &[i64] {
        match self {
            Self::Reused(values) => values.as_slice(),
            Self::Allocated(values) => values.as_slice(),
        }
    }
}

/// Retains the decoded samples and their input-run admission through CPU use.
pub struct Samples {
    /// Retained sample, attribute, or propagation-value backing.
    values: SampleStorage,
    /// Input-run admission retained through sample consumption.
    _run: SlotLease<'static, ()>,
}

impl Samples {
    /// Borrow decoded integer samples while retaining the storage and input-run lease.
    pub(crate) fn as_slice(&self) -> &[i64] {
        self.values.as_slice()
    }
}

/// Checked layouts and bounded JSON parser capacities derived from the application’s explicit input limits.
struct InputPlan {
    /// Backing bytes retained for this record, layout, or bounded output.
    bytes: Layout,
    /// Decoded sample backing, sample-array layout, or reusable sample pool.
    samples: Layout,
    /// Prepared bounded JSON parser or its checked capacity specification.
    parser: PreparedJsonParserCapacity,
    /// Prepared JSON writer or its capacity used during bounded input validation.
    writer: PreparedJsonWriterCapacity,
    /// Prepared schema-issue capacity retained for bounded JSON diagnostics.
    issues: PreparedIssueMemoryCapacity,
    /// Explicit storage, parsing, or metric policy selected for this adapter.
    policy: ParsePolicy,
}

impl InputPlan {
    /// Construct the configured local fixture or adapter with its required retained resources.
    fn new(limits: AppMemoryLimits) -> Result<Self, MemoryError> {
        let bytes = Layout::array::<u8>(limits.input_bytes.get())
            .map_err(|_| MemoryError::InvalidLayout)?;
        let samples =
            Layout::array::<i64>(limits.samples.get()).map_err(|_| MemoryError::InvalidLayout)?;
        let runs = limits.runs.get();
        let input_bytes = limits.input_bytes.get();
        let replacements = runs.checked_mul(2).ok_or(MemoryError::ArithmeticOverflow)?;
        let diagnostic_texts = runs
            .checked_mul(INPUT_DEPTH.get() + 1)
            .ok_or(MemoryError::ArithmeticOverflow)?;
        Ok(Self {
            bytes,
            samples,
            parser: PreparedJsonParserCapacity {
                documents: runs,
                nodes_per_document: input_bytes,
                text_bytes_per_document: input_bytes,
                depth_per_document: INPUT_DEPTH.get(),
            },
            writer: PreparedJsonWriterCapacity {
                writers: runs,
                output_bytes: 0,
                name_bytes: input_bytes,
                names: input_bytes,
                depth: INPUT_DEPTH.get(),
                tree_frames: 0,
                boundaries: 0,
            },
            issues: PreparedIssueMemoryCapacity {
                paths: PreparedJsonArrayCapacity {
                    arrays: replacements,
                    elements: INPUT_DEPTH.get(),
                },
                children: PreparedJsonArrayCapacity {
                    arrays: 0,
                    elements: 0,
                },
                text: PreparedJsonArrayCapacity {
                    arrays: diagnostic_texts,
                    elements: PreparedJsonParserPool::diagnostic_text_bytes(limits.input_bytes),
                },
                match_lists: 0,
                matches_per_list: 0,
                records: replacements,
            },
            policy: ParsePolicy {
                limits: ParseLimits {
                    bytes: limits.input_bytes,
                    depth: INPUT_DEPTH,
                    nodes: limits.input_bytes,
                    collection: limits.input_bytes,
                    issues: NonZeroUsize::MIN,
                },
                errors: SchemaErrorMode::First,
                unknown_fields: UnknownFields::Reject,
                // The ordinary Value parser replaces a repeated object key.
                duplicate_fields: DuplicateFields::KeepLast,
            },
        })
    }

    /// Calculate all backing and control storage required by the selected capacities with checked arithmetic.
    fn storage_bytes(
        &self,
        limits: AppMemoryLimits,
        policy: MemoryPolicy,
    ) -> Result<Bytes, MemoryError> {
        let runs = limits.runs.get();
        let issues = self.issues.demand()?;
        let mut bytes = self
            .parser
            .storage_bytes()?
            .checked_add(self.writer.storage_bytes()?)?
            .checked_add(FramePool::storage_bytes(0, Layout::new::<()>())?)?
            .checked_add(FramePool::storage_bytes(
                1,
                Layout::new::<PreparedIssueMemory>(),
            )?)?
            .checked_add(FramePool::storage_bytes(
                1,
                Layout::new::<PreparedJsonWriterPool>(),
            )?)?
            .checked_add(issues.region_bytes)?
            .checked_add(SlotPool::<()>::storage_bytes(runs)?)?
            .checked_add(Bytes::new(self.bytes.size()).checked_mul(runs)?)?;
        for demand in [issues.paths, issues.children, issues.text] {
            bytes = bytes.checked_add(FramePool::storage_bytes(
                demand.frames,
                demand.frame_layout,
            )?)?;
        }
        match policy {
            MemoryPolicy::PreparedReuse => bytes
                .checked_add(SlotPool::<Allocation<'static>>::storage_bytes(runs)?)?
                .checked_add(PreparedChunkPool::<i64>::storage_bytes(
                    limits.runs,
                    limits.samples,
                )?),
            MemoryPolicy::BoundedAllocation => {
                bytes.checked_add(Bytes::new(self.samples.size()).checked_mul(runs)?)
            }
        }
    }

    /// Provision the bounded parser, writer, and issue-memory controls in the selected input region.
    fn parser(
        &self,
        memory: &PreparedMemory<'static>,
        region: RegionId,
    ) -> Result<PreparedJsonParserPool, MemoryError> {
        let demand = self.issues.demand()?;
        let frames = |capacity: effect::PreparedJsonArrayDemand| {
            memory.frames(region, capacity.frames, capacity.frame_layout)
        };
        let issues = PreparedIssueMemory::prepare(
            memory,
            region,
            self.issues,
            frames(demand.paths)?,
            frames(demand.children)?,
            frames(demand.text)?,
        )?;
        let issues = memory
            .frames(region, 1, Layout::new::<PreparedIssueMemory>())?
            .reserve()?
            .initialize_shared(issues);
        let writer = PreparedJsonWriterPool::prepare(
            memory,
            region,
            self.writer,
            memory.frames(region, 0, Layout::new::<()>())?,
        )?
        .with_prepared_issue_memory(issues);
        let writer = memory
            .frames(region, 1, Layout::new::<PreparedJsonWriterPool>())?
            .reserve()?
            .initialize_shared(writer);
        PreparedJsonParserPool::prepare_with_prepared_writer(memory, region, self.parser, writer)
    }
}

/// Input admission and parser storage retained under the selected application memory policy.
pub struct InputMemory {
    /// Selected region identifier funding this adapter’s physical backing.
    region: RegionId,
    /// Configured input path or retained input-memory workspace.
    input: Layout,
    /// Configured maximum number of decoded integer samples.
    sample_limit: usize,
    /// Admission slots limiting simultaneously retained application input runs.
    runs: SlotPool<'static, ()>,
    /// Optional preprovisioned byte and sample pools for repeated input runs.
    reusable: Option<Reusable>,
    /// Prepared bounded JSON parser or its checked capacity specification.
    parser: PreparedJsonParserPool,
    /// Explicit storage, parsing, or metric policy selected for this adapter.
    policy: ParsePolicy,
}

impl InputMemory {
    /// Regional payload and pool metadata excluding region allocator overhead.
    pub(crate) fn storage_bytes(
        limits: AppMemoryLimits,
        policy: MemoryPolicy,
    ) -> Result<Bytes, MemoryError> {
        InputPlan::new(limits)?.storage_bytes(limits, policy)
    }

    /// Provision the selected typed backing and control storage before publishing the adapter.
    pub(crate) fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        limits: AppMemoryLimits,
    ) -> Result<Self, MemoryError> {
        let plan = InputPlan::new(limits)?;
        let runs = memory.slots(region, limits.runs.get(), |_| Ok(()))?;
        let reusable = match memory.policy() {
            MemoryPolicy::PreparedReuse => Some(Reusable {
                bytes: memory.slots(region, limits.runs.get(), |_| {
                    memory.allocate(region, plan.bytes)
                })?,
                samples: PreparedChunkPool::prepare(memory, region, limits.runs, limits.samples)?,
            }),
            MemoryPolicy::BoundedAllocation => None,
        };
        Ok(Self {
            region,
            input: plan.bytes,
            sample_limit: limits.samples.get(),
            runs,
            reusable,
            parser: plan.parser(memory, region)?,
            policy: plan.policy,
        })
    }

    /// Execute on the application's blocking provider. Admit input bytes and
    /// decoded samples before opening the file, and detect growth at the actual
    /// read boundary. Returning a successful sample owner releases input bytes.
    pub(crate) fn load(
        &self,
        memory: &Memory<'static>,
        path: &Path,
        cancelled: impl Fn() -> bool,
    ) -> Result<Samples, InputLoadError> {
        check_cancelled(&cancelled)?;
        let run = self.runs.try_checkout()?;
        let (mut input, mut samples) = match &self.reusable {
            Some(reusable) => (
                ByteStorage::Reused(reusable.bytes.try_checkout()?),
                SampleStorage::Reused(reusable.samples.try_checkout()?),
            ),
            None => (
                ByteStorage::Allocated(memory.allocate(self.region, self.input)?),
                SampleStorage::Allocated(FixedVector::prepare(
                    memory.allocator(self.region)?,
                    self.sample_limit,
                )?),
            ),
        };
        let bytes = read_input(path, input.as_mut_slice(), &cancelled)?;
        check_cancelled(&cancelled)?;
        let document = self
            .parser
            .parse_bytes(bytes, self.policy)
            .map_err(|issue| {
                if let SchemaIssueKind::Memory(error) = issue.kind() {
                    InputLoadError::Memory(*error)
                } else {
                    InputLoadError::Json(issue)
                }
            })?;
        let root = document.root();
        let array = match root.kind() {
            Some(PreparedJsonKind::Object) if root.len() == 1 => root.get("samples"),
            // Serde's input struct also accepts its one-field positional form.
            Some(PreparedJsonKind::Array) if root.len() == 1 => root.first_child(),
            _ => None,
        }
        .filter(|value| value.kind() == Some(PreparedJsonKind::Array))
        .ok_or(InputLoadError::Document(
            "expected a document with one samples array",
        ))?;
        if array.is_empty() {
            return Err(InputLoadError::EmptySamples);
        }
        if array.len() > self.sample_limit {
            return Err(MemoryError::ValueTooLarge {
                requested: sample_bytes(array.len())?,
                capacity: sample_bytes(self.sample_limit)?,
            }
            .into());
        }
        let mut sample = array.first_child();
        while let Some(value) = sample {
            let number = value
                .number_token()
                .and_then(|token| token.parse::<i64>().ok())
                .ok_or(InputLoadError::Document(
                    "samples must be 64-bit signed integers",
                ))?;
            samples.push(number)?;
            sample = value.next_sibling();
        }
        Ok(Samples {
            values: samples,
            _run: run,
        })
    }
}

/// Compute the byte demand for an integer sample array with checked layout arithmetic.
const fn sample_bytes(count: usize) -> Result<Bytes, MemoryError> {
    Bytes::new(std::mem::size_of::<i64>()).checked_mul(count)
}

/// Refuse further input work when the caller’s cancellation predicate is set.
fn check_cancelled(cancelled: &impl Fn() -> bool) -> io::Result<()> {
    if cancelled() {
        Err(io::ErrorKind::Interrupted.into())
    } else {
        Ok(())
    }
}

/// Open and fill the selected input buffer, checking cancellation and refusing files larger than the buffer.
fn read_input<'a>(
    path: &Path,
    input: &'a mut [u8],
    cancelled: &impl Fn() -> bool,
) -> Result<&'a [u8], InputLoadError> {
    check_cancelled(cancelled)?;
    let mut file = File::open(path)?;
    let mut length = 0;
    while length < input.len() {
        let (_, remaining) = input.split_at_mut(length);
        let read = read_checked(&mut file, remaining, cancelled)?;
        if read == 0 {
            return Ok(input.split_at(length).0);
        }
        length += read;
    }
    // An exact-size file fits. Read one byte past the boundary to distinguish
    // EOF from a file that grew or already exceeded the configured byte limit.
    let mut extra = [0];
    if read_checked(&mut file, &mut extra, cancelled)? != 0 {
        let capacity = Bytes::new(input.len());
        return Err(MemoryError::ValueTooLarge {
            requested: capacity.checked_add(Bytes::new(extra.len()))?,
            capacity,
        }
        .into());
    }
    Ok(input)
}

/// Read bytes with cancellation checks before and after the filesystem operation.
fn read_checked(
    file: &mut File,
    bytes: &mut [u8],
    cancelled: &impl Fn() -> bool,
) -> io::Result<usize> {
    loop {
        check_cancelled(cancelled)?;
        match file.read(bytes) {
            Err(error) if error.kind() == io::ErrorKind::Interrupted => {}
            result => return result,
        }
    }
}
