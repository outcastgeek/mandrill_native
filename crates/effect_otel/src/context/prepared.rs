use crate::NativeError;
use crate::demand::{PartitionDemand, fixed_vector_demand, slot_pool_demand};
use effect::memory::{
    Buffer, Bytes, FixedVector, MemoryError, PreparedMemory, RegionId, SlotLease, SlotPool,
};
#[cfg(feature = "server")]
use opentelemetry::propagation::Extractor;
use opentelemetry::propagation::Injector;
use std::{alloc::Layout, num::NonZeroUsize, ops::Range};

/// Physical limits for one selected propagation carrier.
#[derive(Clone, Copy, Debug)]
pub struct PreparedPropagationCapacity {
    /// Simultaneous incoming/outgoing carrier operations.
    pub carriers: NonZeroUsize,
    /// Incoming distinct field names or outgoing setter calls.
    pub fields: NonZeroUsize,
    /// Visible text values across all fields, including repeated incoming fields.
    pub values: NonZeroUsize,
    /// Total bytes of field names and visible values.
    pub bytes: Bytes,
}

impl PreparedPropagationCapacity {
    /// Checked layouts for the carrier slots, field records and actual wire bytes.
    ///
    /// # Errors
    /// Returns an invalid-layout or arithmetic-overflow error if the requested
    /// carrier, field, value, or text backing cannot be represented.
    pub fn storage_bytes(self) -> Result<Bytes, MemoryError> {
        /// Calculate slot-pool byte demand for the requested payload count.
        fn bytes<T>(items: usize) -> Result<Bytes, MemoryError> {
            Layout::array::<T>(items)
                .map(|layout| Bytes::new(layout.size()))
                .map_err(|_| MemoryError::InvalidLayout)
        }
        let total = bytes::<u8>(self.bytes.get())?
            .checked_add(bytes::<Field>(self.fields.get())?)?
            .checked_add(bytes::<Range<usize>>(self.values.get())?)?;
        SlotPool::<Carrier>::storage_bytes(self.carriers.get())?
            .checked_add(total.checked_mul(self.carriers.get())?)
    }

    /// Exact fresh-partition demand for [`PreparedPropagationCarriers::prepare`],
    /// including region allocator headers, block rounding, and worst-case sequential
    /// alignment padding for the carrier pool and per-carrier text, field, and value tables.
    ///
    /// # Errors
    /// Returns an invalid-layout or arithmetic-overflow error if the requested
    /// carrier, field, value, or text backing cannot be represented.
    pub fn partition_demand(self) -> Result<PartitionDemand, MemoryError> {
        let text_layout =
            Layout::array::<u8>(self.bytes.get()).map_err(|_| MemoryError::InvalidLayout)?;
        let per_carrier = PartitionDemand::for_layout(text_layout)?
            .checked_add(fixed_vector_demand::<Field>(self.fields.get())?)?
            .checked_add(fixed_vector_demand::<Range<usize>>(self.values.get())?)?;
        slot_pool_demand::<Carrier>(self.carriers.get())?
            .checked_add(per_carrier.checked_mul(self.carriers.get())?)
    }

    /// Exact fresh-partition byte capacity for [`PreparedPropagationCarriers::prepare`].
    ///
    /// # Errors
    /// Returns an invalid-layout or arithmetic-overflow error if the requested
    /// carrier, field, value, or text backing cannot be represented.
    pub fn partition_bytes(self) -> Result<Bytes, MemoryError> {
        Ok(self.partition_demand()?.partition_bytes)
    }
}

/// Startup-provisioned scratch owners for selected native propagation.
pub struct PreparedPropagationCarriers {
    /// Reusable propagation-carrier storage provisioned before runtime use.
    carriers: SlotPool<'static, Carrier>,
}

impl PreparedPropagationCarriers {
    /// Exact frame layout required to retain [`Self`] inside a [`effect::memory::FramePool`].
    #[must_use]
    pub const fn control_frame_layout() -> Layout {
        Layout::new::<Self>()
    }

    /// Allocate actual carrier records and text backing in the selected region.
    ///
    /// # Errors
    /// Returns the actual layout, arithmetic, or regional memory refusal while
    /// provisioning carrier slots, text, fields, and values.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        capacity: PreparedPropagationCapacity,
    ) -> Result<Self, MemoryError> {
        capacity.storage_bytes()?;
        let carriers = memory.slots(region, capacity.carriers.get(), |_| {
            Ok(Carrier {
                text: memory.buffer(region, capacity.bytes)?,
                fields: FixedVector::prepare(memory.allocator(region)?, capacity.fields.get())?,
                values: FixedVector::prepare(memory.allocator(region)?, capacity.values.get())?,
            })
        })?;
        Ok(Self { carriers })
    }

    /// Admit one operation’s backing before constructing or publishing its payload.
    pub(super) fn reserve(&self) -> Result<CarrierLease, NativeError> {
        Ok(CarrierLease {
            carrier: self.carriers.checkout().map_err(NativeError::Memory)?,
            refusal: None,
        })
    }
}

/// Ranges and linked repeated-value indexes for one staged propagation header.
struct Field {
    /// Range identifying a staged attribute or header key in packed text.
    key: Range<usize>,
    /// Primary retained value or range for this staged record.
    first: Option<usize>,
    #[cfg(feature = "server")]
    /// Retained sample, attribute, or propagation-value backing.
    values: Range<usize>,
}

/// Reusable packed text and field indexes for a complete propagation carrier.
struct Carrier {
    /// Packed UTF-8 text backing or text ranges retained by the record.
    text: Buffer<'static>,
    /// Prepared propagation-field indexes and their text ranges.
    fields: FixedVector<'static, Field>,
    /// Retained sample, attribute, or propagation-value backing.
    values: FixedVector<'static, Range<usize>>,
}

impl Carrier {
    /// Append formatted content while preserving the first backing-storage refusal.
    fn append(&mut self, text: &str) -> Result<Range<usize>, MemoryError> {
        let start = self.text.len();
        self.text.extend_from_slice(text.as_bytes())?;
        Ok(start..self.text.len())
    }

    /// Append a header value and retain its text range in the repeated-value index.
    fn append_value(&mut self, text: &str) -> Result<usize, MemoryError> {
        let index = self.values.len();
        if index == self.values.capacity() {
            return Err(MemoryError::CollectionReservationFailed);
        }
        let range = self.append(text)?;
        self.values
            .push(range)
            .map_err(|_| MemoryError::CollectionReservationFailed)?;
        Ok(index)
    }

    /// Refuse a new propagation field before mutating storage when its field index is full.
    const fn check_field_capacity(&self) -> Result<(), MemoryError> {
        if self.fields.len() == self.fields.capacity() {
            return Err(MemoryError::CollectionReservationFailed);
        }
        Ok(())
    }

    /// Commit one staged propagation field to its bounded field index.
    fn push_field(&mut self, field: Field) -> Result<(), MemoryError> {
        self.fields
            .push(field)
            .map_err(|_| MemoryError::CollectionReservationFailed)
    }

    /// Borrow the active bounded text builder from its selected ownership backing.
    fn text(&self, range: &Range<usize>) -> Option<&str> {
        std::str::from_utf8(self.text.as_slice().get(range.clone())?).ok()
    }

    /// Borrow a repeated header value by its retained text-range index.
    fn value(&self, index: usize) -> Option<&str> {
        self.text(self.values.as_slice().get(index)?)
    }
}

/// Exclusive carrier checkout retaining the first staging failure until extraction or atomic emission.
pub(super) struct CarrierLease {
    /// Exclusive prepared propagation carrier retained for staging or extraction.
    carrier: SlotLease<'static, Carrier>,
    /// Physical command-admission refusal retained when native work could not start.
    refusal: Option<MemoryError>,
}

impl CarrierLease {
    /// Stage an outgoing header name and value before the destination injector can be changed.
    fn stage_outgoing(&mut self, key: &str, value: &str) -> Result<(), MemoryError> {
        self.carrier.check_field_capacity()?;
        let key = self.carrier.append(key)?;
        let first = self.carrier.append_value(value)?;
        #[cfg(feature = "server")]
        let end = self.carrier.values.len();
        self.carrier.push_field(Field {
            key,
            first: Some(first),
            #[cfg(feature = "server")]
            values: first..end,
        })
    }

    /// Commit successfully staged fields to the destination, or forward the native log record to the wrapped processor.
    pub(super) fn emit(&self, output: &mut dyn Injector) -> Result<(), NativeError> {
        if let Some(error) = self.refusal {
            return Err(NativeError::Memory(error));
        }
        for field in self.carrier.fields.as_slice() {
            if let Some((key, value)) = self
                .carrier
                .text(&field.key)
                .zip(field.first.and_then(|index| self.carrier.value(index)))
            {
                // The native carrier setter must take its own String.
                output.set(key, value.to_owned());
            }
        }
        Ok(())
    }

    #[cfg(feature = "server")]
    /// Capture incoming HTTP headers in the carrier and retain any capacity refusal.
    pub(super) fn capture_headers(&mut self, headers: &http::HeaderMap) -> Result<(), NativeError> {
        self.stage_headers(headers).map_err(NativeError::Memory)
    }

    #[cfg(feature = "server")]
    /// Copy incoming header names and repeated values into checked carrier storage.
    fn stage_headers(&mut self, headers: &http::HeaderMap) -> Result<(), MemoryError> {
        for name in headers.keys() {
            self.carrier.check_field_capacity()?;
            let key = self.carrier.append(name.as_str())?;
            let start = self.carrier.values.len();
            let mut first = None;
            for (index, value) in headers.get_all(name).iter().enumerate() {
                if let Ok(value) = value.to_str() {
                    let slot = self.carrier.append_value(value)?;
                    if index == 0 {
                        first = Some(slot);
                    }
                }
            }
            let end = self.carrier.values.len();
            self.carrier.push_field(Field {
                key,
                first,
                values: start..end,
            })?;
        }
        Ok(())
    }

    #[cfg(feature = "server")]
    /// Find a staged propagation field by its header name.
    fn field(&self, key: &str) -> Option<&Field> {
        self.carrier.fields.as_slice().iter().find(|field| {
            self.carrier
                .text(&field.key)
                .is_some_and(|name| name.eq_ignore_ascii_case(key))
        })
    }
}

impl Drop for CarrierLease {
    /// Retire this owner’s resources, releasing retained payloads when their last owner leaves.
    fn drop(&mut self) {
        self.carrier.text.clear_zeroed();
        self.carrier.fields.clear();
        self.carrier.values.clear();
    }
}

impl Injector for CarrierLease {
    /// Stage a propagation field, retaining refusal rather than partially committing the destination.
    fn set(&mut self, key: &str, value: String) {
        if self.refusal.is_none() {
            self.refusal = self.stage_outgoing(key, &value).err();
        }
    }
}

#[cfg(feature = "server")]
impl Extractor for CarrierLease {
    /// Borrow the first staged value for the requested propagation field.
    fn get(&self, key: &str) -> Option<&str> {
        self.carrier.value(self.field(key)?.first?)
    }

    /// Collect the staged propagation field names for the OpenTelemetry extractor interface.
    fn keys(&self) -> Vec<&str> {
        self.carrier
            .fields
            .as_slice()
            .iter()
            .filter_map(|field| self.carrier.text(&field.key))
            .collect()
    }

    /// Collect every staged value for the requested repeated propagation field.
    fn get_all(&self, key: &str) -> Option<Vec<&str>> {
        let values = self.field(key)?.values.clone();
        if values.is_empty() {
            return None;
        }
        Some(
            values
                .filter_map(|index| self.carrier.value(index))
                .collect(),
        )
    }
}
