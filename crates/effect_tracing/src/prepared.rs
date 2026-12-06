//! Prepared native span records and checked redaction output.

use super::LiveSpan;
use effect::memory::{
    Buffer, Bytes, FixedVector, MemoryError, MetadataLock, PreparedMemory, RegionId, SharedSlot,
    SlotLease, SlotPool,
};
use effect::{Annotations, Defect, LibraryDefect, SpanId, SpanStart};
use std::alloc::Layout;
use std::fmt;
use std::num::NonZeroUsize;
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
}

/// Reusable packed metadata and optional live native span retained by shared span owners.
struct SpanRecord {
    /// Prepared metadata bytes or recipes retained for this operation.
    metadata: Buffer<'static>,
    /// Effect span identifier associated with this native span record.
    id: Option<SpanId>,
    /// Native provider object or runtime handle retained by the adapter.
    native: Option<LiveSpan>,
}

/// Shared lease keeping a prepared native span and its metadata alive until the last owner retires.
pub struct SpanOwner(#[doc = "Native span record retained while this owner or poll loan remains live."] Option<SharedSlot<'static, SpanRecord>>);

impl SpanOwner {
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

    /// Borrow the Effect identifier retained in this prepared span record.
    fn id(&self) -> Option<&SpanId> {
        self.0.as_ref().and_then(|slot| slot.id.as_ref())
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
}

impl SpanVacancy {
    /// Write the retained payload to the selected output without discarding I/O or capacity failures.
    pub(super) fn write<T>(
        &mut self,
        info: &SpanStart,
        redact: impl FnOnce(&Annotations, &mut PreparedSpanAnnotations<'_>) -> Result<T, Defect>,
    ) -> Result<T, Defect> {
        validate_source(info, self.capacity).map_err(capacity_defect)?;
        let name = info.name.as_bytes();
        self.record.metadata.clear();
        self.record
            .metadata
            .extend_from_slice(name)
            .map_err(capacity_defect)?;
        let mut output = PreparedSpanAnnotations {
            buffer: &mut self.record.metadata,
            name: name.len(),
            limit: self.capacity.annotation_bytes.get(),
            maximum: self.capacity.annotations,
            count: 0,
            failure: None,
        };
        let result = redact(&info.annotations, &mut output)?;
        output
            .failure
            .map_or(Ok(result), |error| Err(capacity_defect(error)))
    }

    /// Borrow the staged redacted metadata together with the source parent and start time.
    pub(super) fn info<'a>(&'a self, info: &'a SpanStart) -> PreparedSpanStart<'a> {
        let (name, annotations) = self.record.metadata.as_slice().split_at(info.name.len());
        PreparedSpanStart {
            name: str::from_utf8(name).unwrap_or_default(),
            parent: info.parent.as_ref(),
            time: info.time,
            annotations,
        }
    }

    /// Initialize the reserved record and transfer it to its retained shared owner.
    pub(super) fn publish(mut self, id: SpanId, native: LiveSpan) -> SpanOwner {
        self.record.id = Some(id);
        self.record.native = Some(native);
        SpanOwner(Some(self.record.share()))
    }
}

/// Prepared span-record pool and bounded identifier index used by the tracing backend.
pub struct PreparedSpans {
    /// Prepared record pool or retained ordered lifecycle report.
    records: SlotPool<'static, SpanRecord>,
    /// Bounded index retaining admitted native records by identity.
    index: MetadataLock<FixedVector<'static, SpanOwner>>,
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
        Ok(Self {
            records: memory.slots(region, capacity.spans.get(), |_| {
                Ok(SpanRecord {
                    metadata: memory.buffer(region, bytes)?,
                    id: None,
                    native: None,
                })
            })?,
            index: MetadataLock::new(FixedVector::prepare(
                memory.allocator(region)?,
                capacity.spans.get(),
            )?),
            capacity,
        })
    }

    /// Admit one operation’s backing before constructing or publishing its payload.
    pub(super) fn reserve(&self) -> Result<SpanVacancy, Defect> {
        let record = self.records.try_checkout().map_err(capacity_defect)?;
        Ok(SpanVacancy {
            record,
            capacity: self.capacity,
        })
    }

    /// Count currently admitted records retained by the adapter’s live index.
    pub(super) fn active(&self) -> usize {
        self.index.with(|index| index.len())
    }

    /// Find a live span by identifier and retain a shared lease before releasing the index lock.
    pub(super) fn lookup(&self, id: &str) -> Result<Option<SpanOwner>, MemoryError> {
        self.index.with(|index| {
            index
                .as_slice()
                .iter()
                .find(|entry| entry.id().is_some_and(|candidate| candidate.as_str() == id))
                .map(SpanOwner::try_clone)
                .transpose()
        })
    }

    /// Publish a retained span in the bounded identifier index or report capacity refusal.
    pub(super) fn insert(&self, id: &SpanId, entry: SpanOwner) -> Result<(), Defect> {
        let (previous, inserted) = self.index.with(|index| {
            let previous = remove(index, id);
            let inserted = index.push(entry);
            (previous, inserted)
        });
        drop(previous);
        inserted.map_err(|_| capacity_defect(MemoryError::NoSlot))
    }

    /// Remove the indexed span owner for this identifier, allowing existing poll loans to finish.
    pub(super) fn remove(&self, id: &SpanId) -> Option<SpanOwner> {
        self.index.with(|index| remove(index, id))
    }
}

/// Remove the indexed span owner for this identifier, allowing existing poll loans to finish.
fn remove(index: &mut FixedVector<'static, SpanOwner>, id: &SpanId) -> Option<SpanOwner> {
    let position = index
        .as_slice()
        .iter()
        .position(|entry| entry.id() == Some(id))?;
    index.as_mut_slice().split_at_mut(position).1.rotate_left(1);
    index.pop()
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

/// Map prepared tracing storage refusal to the instrumentation-capacity defect.
pub fn capacity_defect(_: MemoryError) -> Defect {
    Defect::from(LibraryDefect::ProviderCapacityFull)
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
        let requested =
            Bytes::new(self.buffer.len() - self.name).checked_add(pair_bytes(key, value)?)?;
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
            .field("annotations", &self.annotations().count())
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
