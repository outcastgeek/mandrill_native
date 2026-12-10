//! Physical typed attribute records held through their native handoff.

use super::NativeError;
use effect::memory::{Buffer, BufferLease, Bytes, MemoryError, PreparedMemory, RegionId, SlotPool};
use effect::{Annotations, Defect, LibraryDefect};
use effect_tracing::{PreparedSpanAnnotations, PreparedTracingCapacity};
use opentelemetry::{Array, KeyValue, StringValue, Value};
use std::alloc::Layout;
use std::num::NonZeroUsize;
use std::sync::Arc;

/// Native-word byte width used for packed metadata length prefixes.
const WORD: usize = std::mem::size_of::<usize>();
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
}

/// Caller redaction writes approved output into each physically admitted record.
#[derive(Clone)]
pub struct PreparedOtelRedaction {
    /// Packed redacted span annotations borrowed from retained metadata.
    pub(super) annotations: Arc<AnnotationRedactor>,
    /// Native attributes retained for an admitted metric series or telemetry record.
    attributes: Arc<AttributeRedactor>,
}

impl PreparedOtelRedaction {
    #[must_use]
    /// Construct the configured local fixture or adapter with its required retained resources.
    pub fn new(
        annotations: impl Fn(&Annotations, &mut PreparedSpanAnnotations<'_>) -> Result<(), Defect>
        + Send
        + Sync
        + 'static,
        attributes: impl Fn(&[KeyValue], &mut PreparedAttributeWriter<'_>) -> Result<(), Defect>
        + Send
        + Sync
        + 'static,
    ) -> Self {
        Self {
            annotations: Arc::new(annotations),
            attributes: Arc::new(attributes),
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
        let mut buffer = self.slots.checkout().map_err(fail)?;
        if name.len() > self.capacity.event_name_bytes.get() || links.len() > self.capacity.links {
            return Err(fail(MemoryError::CollectionReservationFailed));
        }
        let groups = || {
            std::iter::once(attributes).chain(links.iter().map(|link| link.attributes.as_slice()))
        };
        let mut count = 0usize;
        let mut bytes = length_prefixed(name).map_err(fail)?;
        for group in groups() {
            count = count
                .checked_add(group.len())
                .ok_or_else(|| fail(MemoryError::ArithmeticOverflow))?;
            if count > self.capacity.attributes {
                return Err(fail(MemoryError::CollectionReservationFailed));
            }
            bytes = bytes.checked_add(Bytes::new(WORD)).map_err(fail)?;
            for value in group {
                bytes = bytes
                    .checked_add(
                        attribute_bytes(value.key.as_str(), Borrowed::Native(&value.value))
                            .map_err(fail)?,
                    )
                    .map_err(fail)?;
            }
            if bytes > self.capacity.record_bytes {
                return Err(fail(MemoryError::ValueTooLarge {
                    requested: bytes,
                    capacity: self.capacity.record_bytes,
                }));
            }
        }

        buffer.clear();
        append_text(&mut buffer, name).map_err(fail)?;
        let mut remaining = self.capacity.attributes;
        for group in groups() {
            let start = buffer.len();
            buffer
                .extend_from_slice(&0usize.to_ne_bytes())
                .map_err(fail)?;
            let mut writer = PreparedAttributeWriter {
                buffer: &mut buffer,
                remaining,
                failure: None,
            };
            (self.redact.attributes)(group, &mut writer).map_err(NativeError::Native)?;
            if let Some(error) = writer.failure {
                return Err(fail(error));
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
    /// Unconsumed byte allowance in the selected native ingress envelope.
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
    /// Decode the retained signal name and expose its packed attribute groups.
    pub(super) fn parts(&self) -> Result<(&str, Groups<'_>), NativeError> {
        let mut bytes = self.buffer.as_slice();
        let name = read_text(&mut bytes)?;
        Ok((name, Groups(bytes)))
    }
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
}

/// Compute the encoded text demand including its native-word length prefix.
const fn length_prefixed(text: &str) -> Result<Bytes, MemoryError> {
    Bytes::new(WORD).checked_add(Bytes::new(text.len()))
}

/// Calculate the checked encoded byte demand for one attribute key and value.
fn attribute_bytes(key: &str, value: Borrowed<'_>) -> Result<Bytes, MemoryError> {
    let size = match value {
        Borrowed::String(text) => length_prefixed(text)?,
        Borrowed::Native(value) => match value {
            Value::Bool(_) => Bytes::new(1),
            Value::I64(_) | Value::F64(_) => Bytes::new(8),
            Value::String(text) => length_prefixed(text.as_str())?,
            Value::Array(array) => match array {
                Array::Bool(values) => Bytes::new(WORD).checked_add(Bytes::new(values.len()))?,
                Array::I64(values) => array_bytes(values.len())?,
                Array::F64(values) => array_bytes(values.len())?,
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
        .checked_add(Bytes::new(1))?
        .checked_add(size)
}

/// Calculate array payload demand with checked element-count arithmetic.
fn array_bytes(count: usize) -> Result<Bytes, MemoryError> {
    Bytes::new(WORD).checked_add(Bytes::new(8).checked_mul(count)?)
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
        Borrowed::Native(Value::Bool(_)) => BOOL,
        Borrowed::Native(Value::I64(_)) => I64,
        Borrowed::Native(Value::F64(_)) => F64,
        Borrowed::Native(Value::Array(Array::Bool(_))) => BOOL_ARRAY,
        Borrowed::Native(Value::Array(Array::I64(_))) => I64_ARRAY,
        Borrowed::Native(Value::Array(Array::F64(_))) => F64_ARRAY,
        Borrowed::Native(Value::Array(Array::String(_))) => STRING_ARRAY,
        Borrowed::Native(_) => return Err(MemoryError::UnsupportedRunContract),
    };
    buffer.extend_from_slice(&[tag])?;
    match value {
        Borrowed::String(text) => append_text(buffer, text),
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
        .map_err(|_| fail(MemoryError::CollectionReservationFailed))?;
    for _ in 0..count {
        values.push(read(bytes)?);
    }
    Ok(values)
}

/// Translate prepared signal storage refusal into the native telemetry error boundary.
pub(super) fn fail(_: MemoryError) -> NativeError {
    NativeError::Native(Defect::from(LibraryDefect::ProviderCapacityFull))
}

/// Create the native error returned for malformed packed signal storage.
fn invalid() -> NativeError {
    NativeError::Native(Defect::new("invalid prepared telemetry record"))
}
