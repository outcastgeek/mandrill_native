//! Physical typed attribute records held through their native handoff.

use super::NativeError;
use crate::demand::{PartitionDemand, buffer_pool_demand};
use effect::memory::{
    Buffer, BufferLease, Bytes, ErasedSharedFrame, FramePool, MemoryError, PreparedMemory,
    RegionId, SharedBuffer, SlotPool,
};
use effect::{Annotations, Defect};
use effect_tracing::{PreparedSpanAnnotations, PreparedTracingCapacity};
use opentelemetry::{Array, KeyValue, StringValue, Value};
use std::alloc::Layout;
use std::mem::{align_of, size_of};
use std::num::NonZeroUsize;

/// Native-word byte width used for packed metadata length prefixes.
const WORD: usize = size_of::<usize>();
/// Packed signal type tag distinguishing this native scalar or array representation.
const BOOL: u8 = 0;
/// Packed signal type tag distinguishing this native scalar or array representation.
const I64: u8 = 1;
/// Packed signal type tag distinguishing this native scalar or array representation.
const F64: u8 = 2;
/// Packed signal type tag distinguishing this native scalar or array representation.
const STRING: u8 = 3;
/// Packed signal type tag distinguishing this native scalar or array representation.
const BOOL_ARRAY: u8 = 4;
/// Packed signal type tag distinguishing this native scalar or array representation.
const I64_ARRAY: u8 = 5;
/// Packed signal type tag distinguishing this native scalar or array representation.
const F64_ARRAY: u8 = 6;
/// Packed signal type tag distinguishing this native scalar or array representation.
const STRING_ARRAY: u8 = 7;

/// Application callback redacting Effect annotations into checked prepared signal storage.
type AnnotationRedactor =
    dyn Fn(&Annotations, &mut PreparedSpanAnnotations<'_>) -> Result<(), Defect> + Send + Sync;
/// Application callback redacting native attributes into checked prepared signal storage.
type AttributeRedactor =
    dyn Fn(&[KeyValue], &mut PreparedAttributeWriter<'_>) -> Result<(), Defect> + Send + Sync;
/// Type-erased accessor borrowing both redaction callbacks from a retained regional frame.
type RedactionDispatch =
    fn(&ErasedSharedFrame) -> Option<(&AnnotationRedactor, &AttributeRedactor)>;

/// Explicit prepared span and transient native-signal staging limits.
#[derive(Clone, Copy, Debug)]
pub struct PreparedOtelSignalCapacity {
    /// Physical tracing span and metadata capacities.
    pub tracing: PreparedTracingCapacity,
    /// Concurrent redaction and native handoffs for span options, events, and attributes.
    pub records: NonZeroUsize,
    /// Maximum packed record bytes, including names, typed values and lengths.
    pub record_bytes: Bytes,
    /// Maximum name bytes per event.
    pub event_name_bytes: Bytes,
    /// Maximum total attributes in a record including every linked group.
    pub attributes: usize,
    /// Maximum number of links admitted by a span start.
    pub links: usize,
}

impl PreparedOtelSignalCapacity {
    /// Regional span and record payload, excluding allocator overhead and native SDK copies.
    ///
    /// # Errors
    /// Returns an invalid-layout or arithmetic-overflow error if tracing and
    /// packed signal backing cannot be represented.
    pub fn storage_bytes(self) -> Result<Bytes, MemoryError> {
        let layout =
            Layout::array::<u8>(self.record_bytes.get()).map_err(|_| MemoryError::InvalidLayout)?;
        self.tracing
            .storage_bytes()?
            .checked_add(SlotPool::<Buffer<'static>>::storage_bytes(
                self.records.get(),
            )?)?
            .checked_add(Bytes::new(layout.size()).checked_mul(self.records.get())?)
    }

    /// Exact fresh-partition demand for [`crate::OtelBackend::with_prepared_signals`]
    /// inside the signal region, including region allocator headers, block rounding,
    /// and worst-case sequential alignment padding for both tracing span records and
    /// packed `OTel` signal staging buffers.
    ///
    /// Control frames reserved from `controls` (`TracingStorage::control_frame_layout()`
    /// and `OtelBackend::prepared_signals_control_frame_layout()`) are accounted for
    /// separately via those control-frame layout APIs.
    ///
    /// # Errors
    /// Returns an invalid-layout or arithmetic-overflow error if tracing or
    /// packed signal backing cannot be represented.
    pub fn partition_demand(self) -> Result<PartitionDemand, MemoryError> {
        let tracing = self.tracing.partition_demand()?;
        let tracing_demand = PartitionDemand {
            storage_bytes: tracing.storage_bytes,
            partition_bytes: tracing.partition_bytes,
            alignment: align_of::<usize>(),
            allocations: tracing.allocations,
        };
        let records = buffer_pool_demand(self.records.get(), self.record_bytes)?;
        tracing_demand.checked_add(records)
    }

    /// Exact fresh-partition byte capacity for [`crate::OtelBackend::with_prepared_signals`]
    /// inside the signal region.
    ///
    /// # Errors
    /// Returns an invalid-layout or arithmetic-overflow error if tracing or
    /// packed signal backing cannot be represented.
    pub fn partition_bytes(self) -> Result<Bytes, MemoryError> {
        Ok(self.partition_demand()?.partition_bytes)
    }
}

/// Backing storage for prepared redaction callbacks with zero global-heap `Arc`s.
enum PreparedOtelRedactionStorage {
    /// Zero-allocation static function pointers (requires zero control frames).
    Functions {
        /// Redact core Effect annotations into bounded prepared span storage.
        annotations: fn(&Annotations, &mut PreparedSpanAnnotations<'_>) -> Result<(), Defect>,
        /// Redact native typed attributes into bounded prepared signal storage.
        attributes: fn(&[KeyValue], &mut PreparedAttributeWriter<'_>) -> Result<(), Defect>,
    },
    /// Stateful closures stored in one caller-provisioned regional control frame.
    Regional {
        /// Regional frame retaining the concrete `(annotations, attributes)` callback pair.
        owner: ErasedSharedFrame,
        /// Checked typed accessor borrowing the retained callback pair.
        dispatch: RedactionDispatch,
    },
}

/// Caller redaction writes approved output into each physically admitted record
/// without global-heap `Arc` allocations.
pub struct PreparedOtelRedaction {
    /// Function-pointer or regional-frame backing retaining the redaction callbacks.
    storage: PreparedOtelRedactionStorage,
}

impl PreparedOtelRedaction {
    /// Construct prepared redaction from stateless function pointers with zero
    /// heap allocations and zero control frames.
    #[must_use]
    pub const fn from_functions(
        annotations: fn(&Annotations, &mut PreparedSpanAnnotations<'_>) -> Result<(), Defect>,
        attributes: fn(&[KeyValue], &mut PreparedAttributeWriter<'_>) -> Result<(), Defect>,
    ) -> Self {
        Self {
            storage: PreparedOtelRedactionStorage::Functions {
                annotations,
                attributes,
            },
        }
    }

    /// Exact frame layout reserved from `frames` by [`Self::prepare`] for the
    /// supplied annotation and attribute redaction closures.
    #[must_use]
    pub const fn control_frame_layout<A, B>(_annotations: &A, _attributes: &B) -> Layout
    where
        A: Fn(&Annotations, &mut PreparedSpanAnnotations<'_>) -> Result<(), Defect>
            + Send
            + Sync
            + 'static,
        B: Fn(&[KeyValue], &mut PreparedAttributeWriter<'_>) -> Result<(), Defect>
            + Send
            + Sync
            + 'static,
    {
        Layout::new::<(A, B)>()
    }

    /// Store stateful annotation and attribute redaction closures in a single
    /// caller-provisioned regional frame (zero global-heap `Arc` allocations).
    ///
    /// # Errors
    /// Returns the actual frame-pool reservation refusal if `frames` cannot
    /// admit `(annotations, attributes)`.
    pub fn prepare<A, B>(
        frames: &FramePool<'static>,
        annotations: A,
        attributes: B,
    ) -> Result<Self, MemoryError>
    where
        A: Fn(&Annotations, &mut PreparedSpanAnnotations<'_>) -> Result<(), Defect>
            + Send
            + Sync
            + 'static,
        B: Fn(&[KeyValue], &mut PreparedAttributeWriter<'_>) -> Result<(), Defect>
            + Send
            + Sync
            + 'static,
    {
        let owner = frames
            .reserve()?
            .initialize_shared((annotations, attributes))
            .into_erased();
        Ok(Self {
            storage: PreparedOtelRedactionStorage::Regional {
                owner,
                dispatch: |owner| {
                    let (annotations, attributes) = owner.downcast_ref::<(A, B)>()?;
                    Some((annotations, attributes))
                },
            },
        })
    }

    /// Retain another handle using checked regional ownership (or copy function pointers).
    ///
    /// # Errors
    /// Returns `MemoryError::OwnerLimit` if the regional callback frame cannot be retained.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        let storage = match &self.storage {
            PreparedOtelRedactionStorage::Functions {
                annotations,
                attributes,
            } => PreparedOtelRedactionStorage::Functions {
                annotations: *annotations,
                attributes: *attributes,
            },
            PreparedOtelRedactionStorage::Regional { owner, dispatch } => {
                PreparedOtelRedactionStorage::Regional {
                    owner: owner.try_clone()?,
                    dispatch: *dispatch,
                }
            }
        };
        Ok(Self { storage })
    }

    /// Invoke the annotation redactor without heap allocation.
    pub(super) fn redact_annotations(
        &self,
        source: &Annotations,
        output: &mut PreparedSpanAnnotations<'_>,
    ) -> Result<(), Defect> {
        match &self.storage {
            PreparedOtelRedactionStorage::Functions { annotations, .. } => {
                annotations(source, output)
            }
            PreparedOtelRedactionStorage::Regional { owner, dispatch } => {
                let Some((annotations, _)) = dispatch(owner) else {
                    return Err(Defect::from(MemoryError::UnsupportedRunContract));
                };
                annotations(source, output)
            }
        }
    }

    /// Invoke the typed attribute redactor without heap allocation.
    pub(super) fn redact_attributes(
        &self,
        source: &[KeyValue],
        output: &mut PreparedAttributeWriter<'_>,
    ) -> Result<(), Defect> {
        match &self.storage {
            PreparedOtelRedactionStorage::Functions { attributes, .. } => {
                attributes(source, output)
            }
            PreparedOtelRedactionStorage::Regional { owner, dispatch } => {
                let Some((_, attributes)) = dispatch(owner) else {
                    return Err(Defect::from(MemoryError::UnsupportedRunContract));
                };
                attributes(source, output)
            }
        }
    }
}

/// Prepared signal-record pool retaining fixed per-record text and attribute capacities.
pub(super) struct PreparedSignals {
    /// Explicit capacity envelope controlling this record’s storage admission.
    capacity: PreparedOtelSignalCapacity,
    /// Prepared payload slots available to this adapter.
    slots: SlotPool<'static, Buffer<'static>>,
    /// Application-selected callback redacting metadata before native publication.
    pub(super) redact: PreparedOtelRedaction,
}

impl PreparedSignals {
    /// Provision the selected typed backing and control storage before publishing the adapter.
    pub(super) fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        capacity: PreparedOtelSignalCapacity,
        redact: PreparedOtelRedaction,
    ) -> Result<Self, MemoryError> {
        let _ = capacity.storage_bytes()?;
        Ok(Self {
            slots: memory.buffers(region, capacity.records.get(), capacity.record_bytes)?,
            capacity,
            redact,
        })
    }

    /// Stage the supplied labels or signal metadata in the selected bounded record before publication.
    pub(super) fn stage<'a>(
        &self,
        name: &str,
        attributes: &'a [KeyValue],
        links: &'a [opentelemetry::trace::Link],
    ) -> Result<SignalRecord, NativeError> {
        let mut buffer = self.slots.checkout().map_err(NativeError::Memory)?;
        if name.len() > self.capacity.event_name_bytes.get() || links.len() > self.capacity.links {
            return Err(NativeError::Memory(
                MemoryError::CollectionReservationFailed,
            ));
        }
        let groups = || {
            std::iter::once(attributes).chain(links.iter().map(|link| link.attributes.as_slice()))
        };
        let mut count = 0usize;
        let mut bytes = length_prefixed(name).map_err(NativeError::Memory)?;
        for group in groups() {
            count = count
                .checked_add(group.len())
                .ok_or(NativeError::Memory(MemoryError::ArithmeticOverflow))?;
            if count > self.capacity.attributes {
                return Err(NativeError::Memory(
                    MemoryError::CollectionReservationFailed,
                ));
            }
            bytes = bytes
                .checked_add(Bytes::new(WORD))
                .map_err(NativeError::Memory)?;
            for value in group {
                bytes = bytes
                    .checked_add(
                        attribute_bytes(value.key.as_str(), Borrowed::Native(&value.value))
                            .map_err(NativeError::Memory)?,
                    )
                    .map_err(NativeError::Memory)?;
            }
            if bytes > self.capacity.record_bytes {
                return Err(NativeError::Memory(MemoryError::ValueTooLarge {
                    requested: bytes,
                    capacity: self.capacity.record_bytes,
                }));
            }
        }

        buffer.clear();
        append_text(&mut buffer, name).map_err(NativeError::Memory)?;
        let mut remaining = self.capacity.attributes;
        for group in groups() {
            let start = buffer.len();
            buffer
                .extend_from_slice(&0usize.to_ne_bytes())
                .map_err(NativeError::Memory)?;
            let mut writer = PreparedAttributeWriter {
                buffer: &mut buffer,
                remaining,
                failure: None,
            };
            self.redact
                .redact_attributes(group, &mut writer)
                .map_err(NativeError::Native)?;
            if let Some(error) = writer.failure {
                return Err(NativeError::Memory(error));
            }
            remaining = writer.remaining;
            let size = buffer.len() - start - WORD;
            buffer
                .as_mut_slice()
                .get_mut(start..start + WORD)
                .ok_or_else(invalid)?
                .copy_from_slice(&size.to_ne_bytes());
        }
        Ok(SignalRecord { buffer })
    }
}

/// A checked destination for the selected typed attribute redactor.
pub struct PreparedAttributeWriter<'a> {
    /// Bounded backing receiving encoded or redacted metadata.
    buffer: &'a mut Buffer<'static>,
    /// Unconsumed attribute allowance in the selected record.
    remaining: usize,
    /// First retained staging failure, preventing later partial publication.
    failure: Option<MemoryError>,
}

impl PreparedAttributeWriter<'_> {
    /// Copy approved native typed data into the admitted record without cloning
    /// the SDK's owned strings or vectors.
    ///
    /// # Errors
    /// Returns the first recorded refusal, or the actual attribute-count,
    /// arithmetic, or byte-capacity refusal while encoding the value.
    pub fn push(&mut self, value: &KeyValue) -> Result<(), MemoryError> {
        self.push_value(value.key.as_str(), Borrowed::Native(&value.value))
    }

    /// Write a borrowed redacted string, including replacements produced from
    /// static policy, without making a native `KeyValue` first.
    ///
    /// # Errors
    /// Returns the first recorded refusal, or the actual attribute-count,
    /// arithmetic, or byte-capacity refusal while encoding the key and value.
    pub fn push_string(&mut self, key: &str, value: &str) -> Result<(), MemoryError> {
        self.push_value(key, Borrowed::String(value))
    }

    /// Write a boolean attribute directly without constructing an intermediate `KeyValue`.
    ///
    /// # Errors
    /// Returns the first recorded refusal, or the actual attribute-count,
    /// arithmetic, or byte-capacity refusal while encoding the key and value.
    pub fn push_bool(&mut self, key: &str, value: bool) -> Result<(), MemoryError> {
        self.push_value(key, Borrowed::Bool(value))
    }

    /// Write an `i64` attribute directly without constructing an intermediate `KeyValue`.
    ///
    /// # Errors
    /// Returns the first recorded refusal, or the actual attribute-count,
    /// arithmetic, or byte-capacity refusal while encoding the key and value.
    pub fn push_i64(&mut self, key: &str, value: i64) -> Result<(), MemoryError> {
        self.push_value(key, Borrowed::I64(value))
    }

    /// Write an `f64` attribute directly without constructing an intermediate `KeyValue`.
    ///
    /// # Errors
    /// Returns the first recorded refusal, or the actual attribute-count,
    /// arithmetic, or byte-capacity refusal while encoding the key and value.
    pub fn push_f64(&mut self, key: &str, value: f64) -> Result<(), MemoryError> {
        self.push_value(key, Borrowed::F64(value))
    }

    /// Append an attribute to the staged record while retaining any prior capacity failure.
    fn push_value(&mut self, key: &str, value: Borrowed<'_>) -> Result<(), MemoryError> {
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
    fn push_checked(&mut self, key: &str, value: Borrowed<'_>) -> Result<(), MemoryError> {
        if self.remaining == 0 {
            return Err(MemoryError::CollectionReservationFailed);
        }
        let requested = Bytes::new(self.buffer.len()).checked_add(attribute_bytes(key, value)?)?;
        let capacity = self.buffer.capacity();
        if requested > capacity {
            return Err(MemoryError::ValueTooLarge {
                requested,
                capacity,
            });
        }
        append_text(self.buffer, key)?;
        encode(self.buffer, value)?;
        self.remaining -= 1;
        Ok(())
    }
}

/// Retained packed signal name and redacted attribute groups ready for native emission.
pub(super) struct SignalRecord {
    /// Bounded backing receiving encoded or redacted metadata.
    buffer: BufferLease<'static>,
}

impl SignalRecord {
    /// Convert this exclusive staged record into a shareable regional handle without copying.
    #[cfg(feature = "server")]
    pub(super) fn into_shared(self) -> SharedSignalRecord {
        SharedSignalRecord {
            buffer: self.buffer.share(),
        }
    }

    /// Decode the retained signal name and expose its packed attribute groups.
    pub(super) fn parts(&self) -> Result<(&str, Groups<'_>), NativeError> {
        decode_parts(self.buffer.as_slice())
    }
}

/// Shared regional handle retaining a pre-staged signal record across poll boundaries.
pub struct SharedSignalRecord {
    /// Shared regional buffer returning to `PreparedSignals` when the last handle drops.
    buffer: SharedBuffer<'static>,
}

impl SharedSignalRecord {
    /// Retain another handle to the same staged record with checked regional ownership.
    pub(crate) fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            buffer: self.buffer.try_clone()?,
        })
    }

    /// Decode the retained signal name and expose its packed attribute groups.
    pub(super) fn parts(&self) -> Result<(&str, Groups<'_>), NativeError> {
        decode_parts(self.buffer.as_slice())
    }
}

/// Decode the length-prefixed name and trailing attribute groups from packed bytes.
fn decode_parts(mut bytes: &[u8]) -> Result<(&str, Groups<'_>), NativeError> {
    let name = read_text(&mut bytes)?;
    Ok((name, Groups(bytes)))
}

/// Cursor over length-prefixed attribute groups in a prepared signal record.
pub(super) struct Groups<'a>(
    #[doc = "Remaining packed record bytes consumed by this decoding cursor."] &'a [u8],
);

impl<'a> Groups<'a> {
    /// Take the next packed attribute group after validating its stored length.
    pub(super) fn next(&mut self) -> Result<Attributes<'a>, NativeError> {
        let length = usize::from_ne_bytes(take(&mut self.0)?);
        let (group, remaining) = self.0.split_at_checked(length).ok_or_else(invalid)?;
        self.0 = remaining;
        Ok(Attributes(group))
    }
}

/// Cursor over one packed group of redacted native attributes.
pub(super) struct Attributes<'a>(
    #[doc = "Remaining packed record bytes consumed by this decoding cursor."] &'a [u8],
);

impl Attributes<'_> {
    /// Decode each packed attribute and emit it through the supplied native callback.
    pub(super) fn for_each(mut self, mut emit: impl FnMut(KeyValue)) -> Result<(), NativeError> {
        while !self.0.is_empty() {
            let key = read_text(&mut self.0)?;
            let value = decode(&mut self.0)?;
            emit(KeyValue::new(key.to_owned(), value));
        }
        Ok(())
    }

    /// SDK event and link calls require an owned Vec; materialize it only at
    /// handoff from the already admitted bounded record.
    pub(super) fn native(self) -> Result<Vec<KeyValue>, NativeError> {
        let mut output = Vec::new();
        self.for_each(|value| output.push(value))?;
        Ok(output)
    }
}

#[derive(Clone, Copy)]
/// Borrowed annotation or native attribute value encoded without taking payload ownership.
enum Borrowed<'a> {
    /// Retain the original native value without conversion to display text.
    Native(
        #[doc = "Borrowed native attribute value encoded without cloning its source payload."]
        &'a Value,
    ),
    /// Borrow an annotation string for checked signal encoding.
    String(#[doc = "Borrowed annotation text encoded into the prepared signal record."] &'a str),
    /// Direct boolean scalar encoded without allocating a `KeyValue`.
    Bool(bool),
    /// Direct `i64` scalar encoded without allocating a `KeyValue`.
    I64(i64),
    /// Direct `f64` scalar encoded without allocating a `KeyValue`.
    F64(f64),
}

/// Compute the encoded text demand including its native-word length prefix.
const fn length_prefixed(text: &str) -> Result<Bytes, MemoryError> {
    Bytes::new(WORD).checked_add(Bytes::new(text.len()))
}

/// Calculate the checked encoded byte demand for one attribute key and value.
fn attribute_bytes(key: &str, value: Borrowed<'_>) -> Result<Bytes, MemoryError> {
    let size = match value {
        Borrowed::String(text) => length_prefixed(text)?,
        Borrowed::Bool(_) => Bytes::new(size_of::<u8>()),
        Borrowed::I64(_) => Bytes::new(size_of::<i64>()),
        Borrowed::F64(_) => Bytes::new(size_of::<f64>()),
        Borrowed::Native(value) => match value {
            Value::Bool(_) => Bytes::new(size_of::<u8>()),
            Value::I64(_) => Bytes::new(size_of::<i64>()),
            Value::F64(_) => Bytes::new(size_of::<f64>()),
            Value::String(text) => length_prefixed(text.as_str())?,
            Value::Array(array) => match array {
                Array::Bool(values) => array_bytes::<u8>(values.len())?,
                Array::I64(values) => array_bytes::<i64>(values.len())?,
                Array::F64(values) => array_bytes::<f64>(values.len())?,
                Array::String(values) => {
                    values.iter().try_fold(Bytes::new(WORD), |bytes, text| {
                        bytes.checked_add(length_prefixed(text.as_str())?)
                    })?
                }
                _ => return Err(MemoryError::UnsupportedRunContract),
            },
            _ => return Err(MemoryError::UnsupportedRunContract),
        },
    };
    length_prefixed(key)?
        .checked_add(Bytes::new(size_of::<u8>()))?
        .checked_add(size)
}

/// Calculate array payload demand with checked element-count arithmetic.
fn array_bytes<T>(count: usize) -> Result<Bytes, MemoryError> {
    Bytes::new(WORD).checked_add(Bytes::new(size_of::<T>()).checked_mul(count)?)
}

/// Append a length-prefixed UTF-8 string to the selected packed record.
fn append_text(buffer: &mut Buffer<'_>, text: &str) -> Result<(), MemoryError> {
    buffer.extend_from_slice(&text.len().to_ne_bytes())?;
    buffer.extend_from_slice(text.as_bytes())
}

/// Encode a borrowed scalar or array value into bounded signal storage.
fn encode(buffer: &mut Buffer<'_>, value: Borrowed<'_>) -> Result<(), MemoryError> {
    let tag = match value {
        Borrowed::String(_) | Borrowed::Native(Value::String(_)) => STRING,
        Borrowed::Bool(_) | Borrowed::Native(Value::Bool(_)) => BOOL,
        Borrowed::I64(_) | Borrowed::Native(Value::I64(_)) => I64,
        Borrowed::F64(_) | Borrowed::Native(Value::F64(_)) => F64,
        Borrowed::Native(Value::Array(Array::Bool(_))) => BOOL_ARRAY,
        Borrowed::Native(Value::Array(Array::I64(_))) => I64_ARRAY,
        Borrowed::Native(Value::Array(Array::F64(_))) => F64_ARRAY,
        Borrowed::Native(Value::Array(Array::String(_))) => STRING_ARRAY,
        Borrowed::Native(_) => return Err(MemoryError::UnsupportedRunContract),
    };
    buffer.extend_from_slice(&[tag])?;
    match value {
        Borrowed::String(text) => append_text(buffer, text),
        Borrowed::Bool(value) => buffer.extend_from_slice(&[u8::from(value)]),
        Borrowed::I64(value) => buffer.extend_from_slice(&value.to_ne_bytes()),
        Borrowed::F64(value) => buffer.extend_from_slice(&value.to_ne_bytes()),
        Borrowed::Native(value) => match value {
            Value::Bool(value) => buffer.extend_from_slice(&[u8::from(*value)]),
            Value::I64(value) => buffer.extend_from_slice(&value.to_ne_bytes()),
            Value::F64(value) => buffer.extend_from_slice(&value.to_ne_bytes()),
            Value::String(value) => append_text(buffer, value.as_str()),
            Value::Array(array) => match array {
                Array::Bool(values) => write_array(buffer, values, |buffer, value| {
                    buffer.extend_from_slice(&[u8::from(*value)])
                }),
                Array::I64(values) => write_array(buffer, values, |buffer, value| {
                    buffer.extend_from_slice(&value.to_ne_bytes())
                }),
                Array::F64(values) => write_array(buffer, values, |buffer, value| {
                    buffer.extend_from_slice(&value.to_ne_bytes())
                }),
                Array::String(values) => write_array(buffer, values, |buffer, value| {
                    append_text(buffer, value.as_str())
                }),
                _ => Err(MemoryError::UnsupportedRunContract),
            },
            _ => Err(MemoryError::UnsupportedRunContract),
        },
    }
}

/// Encode the array length and each element through its supplied element writer.
fn write_array<T>(
    buffer: &mut Buffer<'_>,
    values: &[T],
    write: impl Fn(&mut Buffer<'_>, &T) -> Result<(), MemoryError>,
) -> Result<(), MemoryError> {
    buffer.extend_from_slice(&values.len().to_ne_bytes())?;
    for value in values {
        write(buffer, value)?;
    }
    Ok(())
}

/// Consume a fixed-width prefix or return an invalid-record error for truncated input.
fn take<const N: usize>(bytes: &mut &[u8]) -> Result<[u8; N], NativeError> {
    let (content, rest) = bytes.split_first_chunk::<N>().ok_or_else(invalid)?;
    *bytes = rest;
    Ok(*content)
}

/// Decode a length-prefixed UTF-8 string, rejecting invalid length or text.
fn read_text<'a>(bytes: &mut &'a [u8]) -> Result<&'a str, NativeError> {
    let size = usize::from_ne_bytes(take(bytes)?);
    let (text, rest) = bytes.split_at_checked(size).ok_or_else(invalid)?;
    *bytes = rest;
    str::from_utf8(text).map_err(|_| invalid())
}

/// Decode the next typed native attribute value from a packed signal record.
fn decode(bytes: &mut &[u8]) -> Result<Value, NativeError> {
    let [tag] = take(bytes)?;
    match tag {
        BOOL => Ok(Value::Bool(take::<1>(bytes)? == [1])),
        I64 => Ok(Value::I64(i64::from_ne_bytes(take(bytes)?))),
        F64 => Ok(Value::F64(f64::from_ne_bytes(take(bytes)?))),
        STRING => Ok(Value::String(StringValue::from(
            read_text(bytes)?.to_owned(),
        ))),
        BOOL_ARRAY => read_array(bytes, |bytes| Ok(take::<1>(bytes)? == [1]))
            .map(Array::Bool)
            .map(Value::Array),
        I64_ARRAY => read_array(bytes, |bytes| Ok(i64::from_ne_bytes(take(bytes)?)))
            .map(Array::I64)
            .map(Value::Array),
        F64_ARRAY => read_array(bytes, |bytes| Ok(f64::from_ne_bytes(take(bytes)?)))
            .map(Array::F64)
            .map(Value::Array),
        STRING_ARRAY => read_array(bytes, |bytes| {
            Ok(StringValue::from(read_text(bytes)?.to_owned()))
        })
        .map(Array::String)
        .map(Value::Array),
        _ => Err(invalid()),
    }
}

/// Decode a checked array count and collect values through its element decoder.
fn read_array<T>(
    bytes: &mut &[u8],
    read: impl Fn(&mut &[u8]) -> Result<T, NativeError>,
) -> Result<Vec<T>, NativeError> {
    let count = usize::from_ne_bytes(take(bytes)?);
    let mut values = Vec::new();
    values
        .try_reserve_exact(count)
        .map_err(|_| NativeError::Memory(MemoryError::CollectionReservationFailed))?;
    for _ in 0..count {
        values.push(read(bytes)?);
    }
    Ok(values)
}

/// Create the native error returned for malformed packed signal storage.
fn invalid() -> NativeError {
    NativeError::Native(Defect::new("invalid prepared telemetry record"))
}
