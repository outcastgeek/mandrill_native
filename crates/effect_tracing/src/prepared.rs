//! Prepared native span records and checked redaction output.

use super::LiveSpan;
use effect::memory::{
    Buffer, Bytes, FixedVector, MemoryError, PreparedMemory, RegionAllocator, RegionId, SharedSlot,
    SlotLease, SlotPool,
};
use effect::{Annotations, Defect, SpanId, SpanStart};
use std::alloc::Layout;
use std::fmt;
use std::num::{NonZeroU64, NonZeroUsize};
use std::sync::{PoisonError, RwLock, RwLockReadGuard, RwLockWriteGuard};
use std::time::Duration;

/// Native-word byte width used for packed metadata length prefixes.
const WORD: usize = std::mem::size_of::<usize>();

/// Caller-selected live span and per-record metadata storage.
#[derive(Clone, Copy, Debug)]
pub struct PreparedTracingCapacity {
    /// Live spans, accepted starts, and spans held by an active native callback.
    pub spans: NonZeroUsize,
    /// Maximum UTF-8 bytes in one span name.
    pub name_bytes: Bytes,
    /// Maximum number of source and redacted annotations.
    pub annotations: usize,
    /// Maximum packed annotation bytes, including two native-word lengths per pair.
    pub annotation_bytes: Bytes,
}

/// Exact checked regional demand for preparing [`crate::TracingStorage`] or [`crate::TracingBackend`].
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct PreparedTracingDemand {
    /// Exact payload bytes in the span region, excluding region allocator headers and rounding.
    pub storage_bytes: Bytes,
    /// Exact partition capacity in a fresh aligned span region, including region allocator
    /// headers and block rounding for every internal allocation.
    pub partition_bytes: Bytes,
    /// Exact count of non-zero regional allocations made inside the span region.
    pub allocations: usize,
    /// Exact control-frame layout reserved from `controls` for span storage.
    pub control_frame_layout: Layout,
}

/// Exact slab layout allocated in the span region by `SlotPool::<SpanRecord>`.
fn record_pool_layout(spans: usize) -> Result<Layout, MemoryError> {
    let size = SlotPool::<SpanRecord>::storage_bytes(spans)?.get();
    let align = std::mem::align_of::<SpanRecord>().max(std::mem::align_of::<usize>());
    Layout::from_size_align(size, align).map_err(|_| MemoryError::InvalidLayout)
}

impl PreparedTracingCapacity {
    /// Calculate checked per-span storage for the name and packed annotation payload.
    fn record_bytes(self) -> Result<Bytes, MemoryError> {
        let bytes = self.name_bytes.checked_add(self.annotation_bytes)?;
        Layout::array::<u8>(bytes.get()).map_err(|_| MemoryError::InvalidLayout)?;
        Ok(bytes)
    }

    /// Actual span records and metadata payload, excluding region allocator overhead.
    ///
    /// # Errors
    ///
    /// Returns a layout or arithmetic error if the selected capacities cannot be represented.
    pub fn storage_bytes(self) -> Result<Bytes, MemoryError> {
        let spans = self.spans.get();
        let index = Layout::array::<SpanOwner>(spans).map_err(|_| MemoryError::InvalidLayout)?;
        SlotPool::<SpanRecord>::storage_bytes(spans)?
            .checked_add(Bytes::new(index.size()))?
            .checked_add(self.record_bytes()?.checked_mul(spans)?)
    }

    /// Exact partition capacity in a fresh aligned region, including region allocator headers
    /// and block rounding for every internal span-region allocation.
    ///
    /// # Errors
    ///
    /// Returns a layout or arithmetic error if the selected capacities cannot be represented.
    pub fn partition_bytes(self) -> Result<Bytes, MemoryError> {
        Ok(self.partition_demand()?.partition_bytes)
    }

    /// Complete regional demand (payload bytes, exact partition bytes, allocation count, and
    /// control-frame layout) for preparing this capacity in a dedicated fresh aligned region.
    ///
    /// # Errors
    ///
    /// Returns a layout or arithmetic error if the selected capacities cannot be represented.
    pub fn partition_demand(self) -> Result<PreparedTracingDemand, MemoryError> {
        let spans = self.spans.get();
        let record_bytes = self.record_bytes()?;
        let pool_layout = record_pool_layout(spans)?;
        let index_layout =
            Layout::array::<SpanOwner>(spans).map_err(|_| MemoryError::InvalidLayout)?;
        let metadata_layout =
            Layout::array::<u8>(record_bytes.get()).map_err(|_| MemoryError::InvalidLayout)?;
        let storage_bytes = Bytes::new(pool_layout.size())
            .checked_add(Bytes::new(index_layout.size()))?
            .checked_add(record_bytes.checked_mul(spans)?)?;
        let partition_bytes = RegionAllocator::fresh_partition_capacity(pool_layout)?
            .checked_add(RegionAllocator::fresh_partition_capacity(index_layout)?)?
            .checked_add(
                RegionAllocator::fresh_partition_capacity(metadata_layout)?.checked_mul(spans)?,
            )?;
        let metadata_allocations = if metadata_layout.size() == 0 {
            0
        } else {
            spans
        };
        let allocations = usize::from(pool_layout.size() > 0)
            .checked_add(usize::from(index_layout.size() > 0))
            .and_then(|count| count.checked_add(metadata_allocations))
            .ok_or(MemoryError::ArithmeticOverflow)?;
        Ok(PreparedTracingDemand {
            storage_bytes,
            partition_bytes,
            allocations,
            control_frame_layout: super::TracingStorage::control_frame_layout(),
        })
    }
}

/// Reusable packed metadata and optional live native span retained by shared span owners.
struct SpanRecord {
    /// Prepared metadata bytes or recipes retained for this operation.
    metadata: Buffer<'static>,
    /// Native non-zero span identifier associated with this native span record.
    id: Option<NonZeroU64>,
    /// Native provider object or runtime handle retained by the adapter.
    native: Option<LiveSpan>,
}

/// Shared lease keeping a prepared native span and its metadata alive until the last owner retires.
pub struct SpanOwner(
    #[doc = "Native span record retained while this owner or poll loan remains live."]
    Option<SharedSlot<'static, SpanRecord>>,
);

impl SpanOwner {
    /// Construct an empty open-addressed bucket marker without retaining a span slot.
    const fn empty() -> Self {
        Self(None)
    }

    /// Retain another handle to the same backing, propagating refusal before publishing an alias.
    pub(super) fn try_clone(&self) -> Result<Self, MemoryError> {
        self.0
            .as_ref()
            .ok_or(MemoryError::Closed)?
            .try_clone()
            .map(|slot| Self(Some(slot)))
    }

    /// Native runtime boundary exposed by the example application.
    pub(super) fn native(&self) -> Option<&tracing::Span> {
        self.0
            .as_ref()
            .and_then(|slot| slot.native.as_ref().map(|span| &span.native))
    }

    /// Borrow the native non-zero identifier retained in this prepared span record.
    fn raw_id(&self) -> Option<NonZeroU64> {
        self.0.as_ref().and_then(|slot| slot.id)
    }
}

impl Drop for SpanOwner {
    /// Retire this owner’s resources, releasing retained payloads when their last owner leaves.
    fn drop(&mut self) {
        if let Some(mut record) = self.0.take().and_then(SharedSlot::into_last) {
            let native = record.native.take();
            record.id = None;
            record.metadata.clear();
            drop(native);
        }
    }
}

/// Exclusive prepared span checkout staged before native construction and shared publication.
pub struct SpanVacancy {
    /// Exclusive prepared record being staged before shared publication.
    record: SlotLease<'static, SpanRecord>,
    /// Explicit capacity envelope controlling this record’s storage admission.
    capacity: PreparedTracingCapacity,
    /// Number of redacted annotations successfully staged in `record.metadata`.
    annotation_count: usize,
}

impl SpanVacancy {
    /// Write the retained payload to the selected output without discarding I/O or capacity failures.
    pub(super) fn write<T>(
        &mut self,
        info: &SpanStart,
        redact: impl FnOnce(&Annotations, &mut PreparedSpanAnnotations<'_>) -> Result<T, Defect>,
    ) -> Result<T, Defect> {
        validate_source(info, self.capacity).map_err(capacity_defect)?;
        self.write_borrowed(&info.name, |output| redact(&info.annotations, output))
    }

    /// Validate a borrowed span name and write redacted annotations directly into the reserved record.
    pub(super) fn write_borrowed<T>(
        &mut self,
        name: &str,
        redact: impl FnOnce(&mut PreparedSpanAnnotations<'_>) -> Result<T, Defect>,
    ) -> Result<T, Defect> {
        self.annotation_count = 0;
        let requested = Bytes::new(name.len());
        if requested > self.capacity.name_bytes {
            return Err(capacity_defect(MemoryError::ValueTooLarge {
                requested,
                capacity: self.capacity.name_bytes,
            }));
        }
        let name_bytes = name.as_bytes();
        self.record.metadata.clear();
        self.record
            .metadata
            .extend_from_slice(name_bytes)
            .map_err(capacity_defect)?;
        let mut output = PreparedSpanAnnotations {
            buffer: &mut self.record.metadata,
            name: name_bytes.len(),
            limit: self.capacity.annotation_bytes.get(),
            maximum: self.capacity.annotations,
            count: 0,
            failure: None,
        };
        let result = redact(&mut output)?;
        let count = output.count;
        let failure = output.failure;
        if let Some(error) = failure {
            return Err(capacity_defect(error));
        }
        self.annotation_count = count;
        Ok(result)
    }

    /// Borrow the staged redacted metadata together with the source parent and start time.
    pub(super) fn info<'a>(
        &'a self,
        info: &'a SpanStart,
    ) -> Result<PreparedSpanStart<'a>, MemoryError> {
        self.info_borrowed(&info.name, info.parent.as_ref(), info.time)
    }

    /// Borrow the staged redacted metadata together with explicit borrowed span start fields.
    pub(super) fn info_borrowed<'a>(
        &'a self,
        name: &'a str,
        parent: Option<&'a SpanId>,
        time: Duration,
    ) -> Result<PreparedSpanStart<'a>, MemoryError> {
        let annotations = self
            .record
            .metadata
            .as_slice()
            .get(name.len()..)
            .ok_or(MemoryError::InvalidLayout)?;
        Ok(PreparedSpanStart {
            name,
            parent,
            time,
            annotations,
            annotation_count: self.annotation_count,
        })
    }

    /// Initialize the reserved record and transfer it to its retained shared owner.
    pub(super) fn publish(mut self, id: NonZeroU64, native: LiveSpan) -> SpanOwner {
        self.record.id = Some(id);
        self.record.native = Some(native);
        SpanOwner(Some(self.record.share()))
    }
}

/// Fixed-capacity open-addressed span index using linear probing and backward-shift deletion.
struct SpanIndex {
    /// Pre-filled open-addressed buckets; `SpanOwner(None)` marks an empty bucket.
    buckets: FixedVector<'static, SpanOwner>,
    /// Number of live spans currently stored in the table.
    active: usize,
}

impl SpanIndex {
    /// Locate the bucket holding `key`, if present.
    fn find_slot(&self, key: NonZeroU64) -> Result<Option<usize>, MemoryError> {
        if self.active == 0 {
            return Ok(None);
        }
        let buckets = self.buckets.as_slice();
        let len = NonZeroUsize::new(buckets.len()).ok_or(MemoryError::InvalidLayout)?;
        let mut index = bucket_for(key, len)?;
        for _ in 0..len.get() {
            let slot = buckets.get(index).ok_or(MemoryError::InvalidLayout)?;
            let Some(candidate) = slot.raw_id() else {
                return Ok(None);
            };
            if candidate == key {
                return Ok(Some(index));
            }
            index = next_bucket(index, len.get());
        }
        Ok(None)
    }

    /// Insert or replace `entry` under `key`, returning any displaced owner for out-of-lock drop.
    fn insert(
        &mut self,
        key: NonZeroU64,
        entry: SpanOwner,
    ) -> Result<Option<SpanOwner>, (MemoryError, SpanOwner)> {
        let buckets = self.buckets.as_mut_slice();
        let Some(len) = NonZeroUsize::new(buckets.len()) else {
            return Err((MemoryError::InvalidLayout, entry));
        };
        let mut index = match bucket_for(key, len) {
            Ok(index) => index,
            Err(error) => return Err((error, entry)),
        };
        for _ in 0..len.get() {
            let Some(slot) = buckets.get_mut(index) else {
                return Err((MemoryError::InvalidLayout, entry));
            };
            match slot.raw_id() {
                None => {
                    *slot = entry;
                    self.active += 1;
                    return Ok(None);
                }
                Some(candidate) if candidate == key => {
                    let previous = std::mem::replace(slot, entry);
                    return Ok(Some(previous));
                }
                Some(_) => {
                    index = next_bucket(index, len.get());
                }
            }
        }
        Err((MemoryError::NoSlot, entry))
    }

    /// Remove `key` using tombstone-free backward-shift deletion and return its owner.
    fn remove(&mut self, key: NonZeroU64) -> Result<Option<SpanOwner>, MemoryError> {
        if self.active == 0 {
            return Ok(None);
        }
        let buckets = self.buckets.as_mut_slice();
        let len = NonZeroUsize::new(buckets.len()).ok_or(MemoryError::InvalidLayout)?;
        let mut hole = bucket_for(key, len)?;
        let mut found = false;
        for _ in 0..len.get() {
            let slot = buckets.get(hole).ok_or(MemoryError::InvalidLayout)?;
            let Some(candidate) = slot.raw_id() else {
                return Ok(None);
            };
            if candidate == key {
                found = true;
                break;
            }
            hole = next_bucket(hole, len.get());
        }
        if !found {
            return Ok(None);
        }
        let removed = std::mem::replace(
            buckets.get_mut(hole).ok_or(MemoryError::InvalidLayout)?,
            SpanOwner::empty(),
        );
        self.active -= 1;

        let mut cursor = next_bucket(hole, len.get());
        while let Some(candidate) = buckets.get(cursor).and_then(SpanOwner::raw_id) {
            let natural = bucket_for(candidate, len)?;
            if probe_distance(natural, hole, len.get()) < probe_distance(natural, cursor, len.get())
            {
                buckets.swap(hole, cursor);
                hole = cursor;
            }
            cursor = next_bucket(cursor, len.get());
        }
        Ok(Some(removed))
    }
}

/// Prepared span-record pool and bounded identifier index used by the tracing backend.
pub struct PreparedSpans {
    /// Prepared record pool or retained ordered lifecycle report.
    records: SlotPool<'static, SpanRecord>,
    /// Bounded open-addressed index retaining admitted native records by identity.
    index: RwLock<SpanIndex>,
    /// Explicit capacity envelope controlling this record’s storage admission.
    capacity: PreparedTracingCapacity,
}

impl PreparedSpans {
    /// Provision the selected typed backing and control storage before publishing the adapter.
    pub(super) fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        capacity: PreparedTracingCapacity,
    ) -> Result<Self, MemoryError> {
        let _ = capacity.storage_bytes()?;
        let bytes = capacity.record_bytes()?;
        let span_count = capacity.spans.get();
        let records = memory.slots(region, span_count, |_| {
            Ok(SpanRecord {
                metadata: memory.buffer(region, bytes)?,
                id: None,
                native: None,
            })
        })?;
        let mut buckets = FixedVector::prepare(memory.allocator(region)?, span_count)?;
        for _ in 0..span_count {
            buckets
                .push(SpanOwner::empty())
                .map_err(|_| MemoryError::CollectionReservationFailed)?;
        }
        Ok(Self {
            records,
            index: RwLock::new(SpanIndex { buckets, active: 0 }),
            capacity,
        })
    }

    /// Acquire a shared read guard on the bounded span index, recovering from poisoning.
    fn read_index(&self) -> RwLockReadGuard<'_, SpanIndex> {
        self.index.read().unwrap_or_else(PoisonError::into_inner)
    }

    /// Acquire an exclusive write guard on the bounded span index, recovering from poisoning.
    fn write_index(&self) -> RwLockWriteGuard<'_, SpanIndex> {
        self.index.write().unwrap_or_else(PoisonError::into_inner)
    }

    /// Admit one operation’s backing before constructing or publishing its payload.
    pub(super) fn reserve(&self) -> Result<SpanVacancy, Defect> {
        let record = self.records.checkout().map_err(capacity_defect)?;
        Ok(SpanVacancy {
            record,
            capacity: self.capacity,
            annotation_count: 0,
        })
    }

    /// Count currently admitted records retained by the adapter’s live index.
    pub(super) fn active(&self) -> usize {
        self.read_index().active
    }

    /// Find a live span by identifier and retain a shared lease before releasing the index lock.
    pub(super) fn lookup(&self, id: &str) -> Result<Option<SpanOwner>, MemoryError> {
        let Some(key) = parse_span_id(id.as_bytes()) else {
            return Ok(None);
        };
        let index = self.read_index();
        index
            .find_slot(key)?
            .and_then(|slot| index.buckets.as_slice().get(slot))
            .map(SpanOwner::try_clone)
            .transpose()
    }

    /// Publish a retained span in the bounded identifier index or report capacity refusal.
    pub(super) fn insert(&self, id: NonZeroU64, entry: SpanOwner) -> Result<(), Defect> {
        let outcome = self.write_index().insert(id, entry);
        match outcome {
            Ok(previous) => {
                drop(previous);
                Ok(())
            }
            Err((error, rejected)) => {
                drop(rejected);
                Err(capacity_defect(error))
            }
        }
    }

    /// Remove the indexed span owner for this identifier, allowing existing poll loans to finish.
    pub(super) fn remove(&self, id: &SpanId) -> Result<Option<SpanOwner>, MemoryError> {
        let Some(key) = parse_span_id(id.as_str().as_bytes()) else {
            return Ok(None);
        };
        self.write_index().remove(key)
    }
}

/// Parse a canonical non-zero decimal span identifier from raw bytes without UTF-8 validation.
fn parse_span_id(bytes: &[u8]) -> Option<NonZeroU64> {
    let (&first, rest) = bytes.split_first()?;
    if !(b'1'..=b'9').contains(&first) {
        return None;
    }
    let mut value = u64::from(first - b'0');
    for &byte in rest {
        if !byte.is_ascii_digit() {
            return None;
        }
        value = value.checked_mul(10)?.checked_add(u64::from(byte - b'0'))?;
    }
    NonZeroU64::new(value)
}

/// Mix a native span identifier using the `SplitMix64` finalizer for uniform bucket distribution.
const fn mix_span_id(id: NonZeroU64) -> u64 {
    let mut mixed = id.get();
    mixed ^= mixed >> 30;
    mixed = mixed.wrapping_mul(0xbf58_476d_1ce4_e5b9);
    mixed ^= mixed >> 27;
    mixed = mixed.wrapping_mul(0x94d0_49bb_1331_11eb);
    mixed ^= mixed >> 31;
    mixed
}

/// Map a span identifier to its home bucket in an open-addressed table of non-zero length `len`.
fn bucket_for(id: NonZeroU64, len: NonZeroUsize) -> Result<usize, MemoryError> {
    let mixed = mix_span_id(id);
    let remainder = match u64::try_from(len.get()) {
        Ok(value) => {
            let modulus = NonZeroU64::new(value).ok_or(MemoryError::InvalidLayout)?;
            mixed % modulus
        }
        Err(_) => mixed,
    };
    usize::try_from(remainder).map_err(|_| MemoryError::ArithmeticOverflow)
}

/// Advance one bucket clockwise in the circular open-addressed table.
const fn next_bucket(index: usize, len: usize) -> usize {
    let next = index + 1;
    if next == len { 0 } else { next }
}

/// Compute the clockwise probe distance from `home` to `index` in a table of size `len`.
const fn probe_distance(home: usize, index: usize, len: usize) -> usize {
    if index >= home {
        index - home
    } else {
        len - home + index
    }
}

/// Reject source span metadata exceeding configured name, annotation-count, or byte bounds.
fn validate_source(info: &SpanStart, capacity: PreparedTracingCapacity) -> Result<(), MemoryError> {
    let requested = Bytes::new(info.name.len());
    if requested > capacity.name_bytes {
        return Err(MemoryError::ValueTooLarge {
            requested,
            capacity: capacity.name_bytes,
        });
    }
    if info.annotations.len() > capacity.annotations {
        return Err(MemoryError::CollectionReservationFailed);
    }
    if info.annotations.is_empty() {
        return Ok(());
    }
    let bytes = info
        .annotations
        .iter()
        .try_fold(Bytes::new(0), |bytes, (key, value)| {
            bytes.checked_add(pair_bytes(key, value)?)
        })?;
    if bytes > capacity.annotation_bytes {
        return Err(MemoryError::ValueTooLarge {
            requested: bytes,
            capacity: capacity.annotation_bytes,
        });
    }
    Ok(())
}

/// Compute the packed annotation pair demand, including both length prefixes.
fn pair_bytes(key: &str, value: &str) -> Result<Bytes, MemoryError> {
    Bytes::new(2 * WORD)
        .checked_add(Bytes::new(key.len()))?
        .checked_add(Bytes::new(value.len()))
}

/// Map prepared tracing storage refusal to a typed defect preserving the exact `MemoryError` cause.
#[must_use]
pub fn capacity_defect(error: MemoryError) -> Defect {
    Defect::from(error)
}

/// Checked destination for a redactor to write metadata before native span entry.
pub struct PreparedSpanAnnotations<'a> {
    /// Bounded backing receiving encoded or redacted metadata.
    buffer: &'a mut Buffer<'static>,
    /// Retained or borrowed native signal or metric name.
    name: usize,
    /// Maximum encoded bytes permitted in the current bounded record.
    limit: usize,
    /// Maximum entry count permitted by the selected record capacity.
    maximum: usize,
    /// Number of successfully staged entries in the bounded record.
    count: usize,
    /// First retained staging failure, preventing later partial publication.
    failure: Option<MemoryError>,
}

impl PreparedSpanAnnotations<'_> {
    /// Write one pair in the selected annotation storage. A refused write
    /// prevents publication even if the callback does not propagate its error.
    ///
    /// # Errors
    ///
    /// Returns the previously recorded refusal, or an arithmetic, pair count or byte capacity error when this annotation does not fit the selected storage.
    pub fn push(&mut self, key: &str, value: &str) -> Result<(), MemoryError> {
        if let Some(error) = self.failure {
            return Err(error);
        }
        let result = self.push_checked(key, value);
        if let Err(error) = result {
            self.failure = Some(error);
        }
        result
    }

    /// Check attribute limits and encode one key and value into the bounded record.
    fn push_checked(&mut self, key: &str, value: &str) -> Result<(), MemoryError> {
        if self.count == self.maximum {
            return Err(MemoryError::CollectionReservationFailed);
        }
        let annotation_len = self
            .buffer
            .len()
            .checked_sub(self.name)
            .ok_or(MemoryError::InvalidLayout)?;
        let requested = Bytes::new(annotation_len).checked_add(pair_bytes(key, value)?)?;
        let capacity = Bytes::new(self.limit);
        if requested > capacity {
            return Err(MemoryError::ValueTooLarge {
                requested,
                capacity,
            });
        }
        self.buffer.extend_from_slice(&key.len().to_ne_bytes())?;
        self.buffer.extend_from_slice(key.as_bytes())?;
        self.buffer.extend_from_slice(&value.len().to_ne_bytes())?;
        self.buffer.extend_from_slice(value.as_bytes())?;
        self.count += 1;
        Ok(())
    }
}

/// Borrowed, validated and redacted metadata for one admitted native span.
pub struct PreparedSpanStart<'a> {
    /// Redacted span name borrowed from its retained prepared metadata.
    pub name: &'a str,
    /// Optional parent span identifier selected by the source span start.
    pub parent: Option<&'a SpanId>,
    /// Start time recorded for this span.
    pub time: Duration,
    /// Packed redacted span annotations borrowed from retained metadata.
    annotations: &'a [u8],
    /// Cached redacted annotation pair count for O(1) debug formatting.
    annotation_count: usize,
}

impl PreparedSpanStart<'_> {
    /// Borrow annotations in the order written by the redactor.
    pub fn annotations(&self) -> impl Iterator<Item = (&str, &str)> {
        let mut bytes = self.annotations;
        std::iter::from_fn(move || Some((take_text(&mut bytes)?, take_text(&mut bytes)?)))
    }
}

impl fmt::Debug for PreparedSpanStart<'_> {
    /// Format this adapter value while preserving its retained diagnostic and ownership state.
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        // As with ordinary SharedAnnotations, do not expose annotated values.
        formatter
            .debug_struct("PreparedSpanStart")
            .field("annotations", &self.annotation_count)
            .finish_non_exhaustive()
    }
}

/// Consume one packed UTF-8 annotation string, returning none for malformed backing.
fn take_text<'a>(bytes: &mut &'a [u8]) -> Option<&'a str> {
    let (length, rest) = bytes.split_first_chunk::<WORD>()?;
    let (text, tail) = rest.split_at_checked(usize::from_ne_bytes(*length))?;
    *bytes = tail;
    str::from_utf8(text).ok()
}
