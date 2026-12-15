use super::{RecordCodec, RecordError, RecordPolicy};
use effect::memory::{Buffer, Bytes, MemoryError, PreparedMemory, RegionId, SlotLease, SlotPool};
use std::{
    alloc::Layout,
    num::{NonZeroU16, NonZeroUsize},
    sync::Arc,
};

/// Finite physical storage for private record wire bytes shared by selected adapters.
/// Each live write or read (including a page) holds one buffer.
pub struct PreparedRecordMemory {
    /// Reusable bounded private record byte buffers.
    buffers: SlotPool<'static, Buffer<'static>>,
    /// Physical payload ceiling used to validate selected record policies.
    bytes_per_record: NonZeroUsize,
}

impl PreparedRecordMemory {
    /// Checked demand for reusable buffers and their lease controls.
    ///
    /// # Errors
    /// Returns a layout or arithmetic error if the demand cannot be represented.
    pub fn storage_bytes(
        operations: NonZeroUsize,
        bytes_per_record: NonZeroUsize,
    ) -> Result<Bytes, MemoryError> {
        let buffer =
            Layout::array::<u8>(bytes_per_record.get()).map_err(|_| MemoryError::InvalidLayout)?;
        SlotPool::<Buffer<'static>>::storage_bytes(operations.get())?
            .checked_add(Bytes::new(buffer.size()).checked_mul(operations.get())?)
    }

    /// Exact fresh-partition demand (including `RegionAllocator::fresh_partition_capacity` headers
    /// and padding) for [`Self::prepare`].
    ///
    /// # Errors
    /// Returns an arithmetic or layout error if the demand cannot be represented.
    pub fn partition_demand(
        operations: NonZeroUsize,
        bytes_per_record: NonZeroUsize,
    ) -> Result<crate::demand::PartitionDemand, MemoryError> {
        crate::demand::buffer_pool_partition_demand(
            operations.get(),
            Bytes::new(bytes_per_record.get()),
        )
    }

    /// Allocate the selected record working set in the supplied startup region.
    ///
    /// # Errors
    /// Returns a memory error if `region` cannot satisfy the record buffer demand.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        operations: NonZeroUsize,
        bytes_per_record: NonZeroUsize,
    ) -> Result<Self, MemoryError> {
        Self::storage_bytes(operations, bytes_per_record)?;
        Ok(Self {
            buffers: memory.buffers(
                region,
                operations.get(),
                Bytes::new(bytes_per_record.get()),
            )?,
            bytes_per_record,
        })
    }

    /// Reject a record policy whose payload ceiling exceeds the selected physical buffer.
    fn check_policy(&self, policy: RecordPolicy) -> Result<(), MemoryError> {
        if policy.max_bytes > self.bytes_per_record {
            return Err(MemoryError::ValueTooLarge {
                requested: Bytes::new(policy.max_bytes.get()),
                capacity: Bytes::new(self.bytes_per_record.get()),
            });
        }
        Ok(())
    }

    /// Reserve one reusable record buffer, returning the pool's typed capacity refusal.
    fn reserve(&self) -> Result<RecordBuffer, MemoryError> {
        Ok(RecordBuffer {
            lease: self.buffers.checkout()?,
            dirty: false,
        })
    }
}

/// A codec for the selected working set.
///
/// Decoded owned values belong to the codec and may outlive the reserved borrowed
/// bytes. Supply a bounded native value type or an independently admitted owner
/// when a decoded value must retain its backing.
pub trait PreparedRecordCodec<A>: RecordCodec<A> {
    /// Encode directly into the real admitted record buffer.
    ///
    /// # Errors
    /// Returns a record error if encoding or bounded buffer writing fails.
    #[expect(
        clippy::result_large_err,
        reason = "preserves the established typed codec ABI"
    )]
    fn encode_prepared(&self, value: &A, writer: &mut RecordWriter<'_>) -> Result<(), RecordError>;

    /// Validate the version and decode from a borrowed bounded secret buffer.
    ///
    /// # Errors
    /// Returns a record error if the version is unsupported or decoding fails.
    #[expect(
        clippy::result_large_err,
        reason = "preserves the established typed codec ABI"
    )]
    fn decode_prepared(&self, version: NonZeroU16, bytes: &[u8]) -> Result<A, RecordError>;
}

/// Append-only view of the preadmitted record backing.
pub struct RecordWriter<'a> {
    /// Exclusive destination for this prepared record encoding.
    buffer: &'a mut Buffer<'static>,
    /// Selected logical maximum encoded record length.
    limit: NonZeroUsize,
    /// Sticky refusal flag preventing a codec from ignoring a failed bounded append.
    overflow: bool,
}

impl RecordWriter<'_> {
    /// Append bytes atomically against the installed record policy.
    ///
    /// # Errors
    /// Returns a memory error if appending exceeds the configured record limit or buffer capacity.
    pub fn extend_from_slice(&mut self, bytes: &[u8]) -> Result<(), MemoryError> {
        let overflow = self
            .buffer
            .len()
            .checked_add(bytes.len())
            .ok_or(MemoryError::ArithmeticOverflow)
            .and_then(|total| {
                if total <= self.limit.get() {
                    Ok(())
                } else {
                    Err(MemoryError::ValueTooLarge {
                        requested: Bytes::new(total),
                        capacity: Bytes::new(self.limit.get()),
                    })
                }
            });
        let result = overflow.and_then(|()| self.buffer.extend_from_slice(bytes));
        self.overflow |= result.is_err();
        result
    }
}

/// Exclusive private record bytes, zeroed when written bytes retire to the pool.
pub(in crate::store) struct RecordBuffer {
    /// Exclusive private byte lease erased before pool return when written.
    lease: SlotLease<'static, Buffer<'static>>,
    /// Tracks whether bytes were written into this lease and require volatile zeroing on drop.
    dirty: bool,
}

impl Drop for RecordBuffer {
    /// Erase retained private record bytes before returning this slot.
    fn drop(&mut self) {
        if self.dirty {
            self.lease.clear_zeroed();
        }
    }
}

/// Encoded record owning ordinary bytes or the exact admitted prepared buffer.
pub(super) enum EncodedPayload {
    /// Ordinary encoded bytes moved into the SQL binding.
    Ordinary(#[doc = "Owned private encoded record bytes."] Vec<u8>),
    /// Prepared encoded bytes retained until SQL binding has settled.
    Prepared(#[doc = "Admitted private record buffer."] RecordBuffer),
}

impl EncodedPayload {
    /// Move ordinary bytes or borrow prepared bytes for a SQL argument binding.
    /// Prepared backing remains retained by this payload for the binding lifetime.
    pub(super) fn binding(&mut self) -> PayloadBinding<'_> {
        match self {
            Self::Ordinary(bytes) => PayloadBinding::Ordinary(std::mem::take(bytes)),
            Self::Prepared(buffer) => PayloadBinding::Prepared(buffer.lease.as_slice()),
        }
    }
}

/// SQL binding that either owns its bytes or borrows a retained prepared record.
pub(super) enum PayloadBinding<'a> {
    /// Ordinary encoded bytes moved into the SQL binding.
    Ordinary(#[doc = "Owned private encoded record bytes."] Vec<u8>),
    /// Borrowed prepared bytes tied to the retained payload lifetime.
    Prepared(#[doc = "Private encoded bytes borrowed for the query lifetime."] &'a [u8]),
}

impl<'a> PayloadBinding<'a> {
    /// Bind the selected byte representation with a lifetime covering query execution.
    pub(super) fn bind<'q>(
        self,
        query: sqlx::query::Query<'q, sqlx::Turso, sqlx::TursoArguments>,
    ) -> sqlx::query::Query<'q, sqlx::Turso, sqlx::TursoArguments>
    where
        'a: 'q,
    {
        match self {
            Self::Ordinary(bytes) => query.bind(bytes),
            Self::Prepared(bytes) => query.bind(bytes),
        }
    }
}

/// Prepared record memory plus the selected codec's concrete encode/decode callbacks.
pub(super) struct PreparedCodec<A, C> {
    /// Shared physical record working set selected for this codec.
    memory: Arc<PreparedRecordMemory>,
    /// Concrete prepared encoder receiving the admitted writer.
    encode: fn(&C, &A, &mut RecordWriter<'_>) -> Result<(), RecordError>,
    /// Concrete prepared decoder borrowing bounded private bytes.
    decode: fn(&C, NonZeroU16, &[u8]) -> Result<A, RecordError>,
}

impl<A, C> Clone for PreparedCodec<A, C> {
    /// Share the same record pool and copy callback pointers without cloning payloads.
    fn clone(&self) -> Self {
        Self {
            memory: self.memory.clone(),
            encode: self.encode,
            decode: self.decode,
        }
    }
}

impl<A, C: PreparedRecordCodec<A>> PreparedCodec<A, C> {
    /// Validate the policy against the pool and retain this codec's prepared callbacks.
    pub(super) fn new(
        memory: Arc<PreparedRecordMemory>,
        policy: RecordPolicy,
    ) -> Result<Self, MemoryError> {
        memory.check_policy(policy)?;
        Ok(Self {
            memory,
            encode: C::encode_prepared,
            decode: C::decode_prepared,
        })
    }
}

/// Reserve a record buffer only when prepared codec storage was selected.
pub(super) fn reserve(
    prepared: Option<&PreparedCodec<impl Sized, impl Sized>>,
) -> Result<Option<RecordBuffer>, MemoryError> {
    prepared.map(|codec| codec.memory.reserve()).transpose()
}

#[expect(
    clippy::result_large_err,
    reason = "preserves the established typed codec ABI"
)]
/// Encode through the selected storage path and enforce the payload byte ceiling.
/// Prepared selection requires a matching reserved buffer; mismatches fail closed.
pub(super) fn encode<A, C: RecordCodec<A>>(
    codec: &C,
    prepared: Option<&PreparedCodec<A, C>>,
    policy: RecordPolicy,
    value: &A,
    buffer: Option<RecordBuffer>,
) -> Result<EncodedPayload, RecordError> {
    match (prepared, buffer) {
        (Some(selected), Some(mut buffer)) => {
            buffer.dirty = true;
            let mut writer = RecordWriter {
                buffer: &mut buffer.lease,
                limit: policy.max_bytes,
                overflow: false,
            };
            let result = (selected.encode)(codec, value, &mut writer);
            if writer.overflow {
                return Err(RecordError::Bound);
            }
            result?;
            Ok(EncodedPayload::Prepared(buffer))
        }
        (None, None) => {
            let bytes = codec.encode(value)?;
            if bytes.len() > policy.max_bytes.get() {
                return Err(RecordError::Bound);
            }
            Ok(EncodedPayload::Ordinary(bytes))
        }
        (Some(_), None) | (None, Some(_)) => Err(RecordError::WrongConfiguration),
    }
}

#[expect(
    clippy::result_large_err,
    reason = "preserves the established typed codec ABI"
)]
/// Reject oversized persisted bytes, then decode directly from borrowed bytes
/// after verifying the selected prepared capacity bound.
pub(super) fn decode<A, C: RecordCodec<A>>(
    codec: &C,
    prepared: Option<&PreparedCodec<A, C>>,
    policy: RecordPolicy,
    version: NonZeroU16,
    bytes: &[u8],
    buffer: Option<&RecordBuffer>,
) -> Result<A, RecordError> {
    if bytes.len() > policy.max_bytes.get() {
        return Err(RecordError::Corrupt);
    }
    match (prepared, buffer) {
        (Some(selected), Some(_)) => {
            if bytes.len() > selected.memory.bytes_per_record.get() {
                return Err(RecordError::Bound);
            }
            (selected.decode)(codec, version, bytes)
        }
        (None, None) => codec.decode(version, bytes),
        (Some(_), None) | (None, Some(_)) => Err(RecordError::WrongConfiguration),
    }
}
