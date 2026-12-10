//! Versioned security persistence schema owned by Effect Identity.
//!
//! Apply this source through `effect_sql`'s migration catalog and SQLx journal.
//! Construction of a store does not create tables or maintain another history.
//! Existing native Turso deployments require an explicit import migration.

use effect::memory::{
    Buffer, BufferLease, Bytes, MemoryError, PreparedMemory, RegionId, SharedSlot, SlotPool,
};
use identity_rs::identity::StoreError;
use std::alloc::Layout;
use std::io;
use std::num::NonZeroUsize;

/// Stable SQLx migration identity for the first Effect Identity schema, dated
/// 2026-10-09 with sequence 0001. It is independent of source locations.
pub const SCHEMA_MIGRATION_VERSION: i64 = 202610090001;

/// Version-one schema source. Account snapshots and indexes are private persistence
/// data; the record codec version never identifies a public HTTP view schema.
pub const SCHEMA_UP: &str = include_str!("../../migrations/202610090001_identity.sql");

/// Persistence codec version for the account/role/native security DTOs at the
/// pinned Identity revision. Unknown versions reject rather than reinterpret data.
pub const SECURITY_CODEC_VERSION: u16 = 1;

/// Maximum bounded page and per-owner claim/login/role/passkey collection count
/// required by identity_rs revision 7ba00864's store/user.rs and store/role.rs.
pub const NATIVE_COLLECTION_LIMIT: usize = 100;
/// One extra row used to reject overfull security collections or expose page continuation.
pub const NATIVE_COLLECTION_LOOKAHEAD: usize = NATIVE_COLLECTION_LIMIT + 1;

/// Recovery-hash capacity from the pinned native UserTwoFactorRecoveryCodeStore.
pub const NATIVE_RECOVERY_LIMIT: usize = 256;

/// Browser-context capacity permitted by the pinned native browser implementation.
/// Applications supply their own nonzero capacity at or below this contract bound.
pub const NATIVE_BROWSER_LIMIT: usize = 4096;

/// Maximum readable protection-index versions accepted by the native encrypted
/// personal-data store contract; this is a compatibility bound, not retention policy.
pub const NATIVE_PROTECTED_INDEX_LIMIT: usize = 128;

/// Embed the pinned per-owner count in static SQL without runtime query building.
macro_rules! collection_limit_sql {
    ($before:literal,$after:literal) => {
        concat!($before, "100", $after)
    };
}
/// Embed the native page/collection one-row lookahead in static SQL.
macro_rules! collection_lookahead_sql {
    ($before:literal,$after:literal) => {
        concat!($before, "101", $after)
    };
}
/// Embed the native recovery hash one-row lookahead in static SQL.
macro_rules! recovery_lookahead_sql {
    ($before:literal,$after:literal) => {
        concat!($before, "257", $after)
    };
}
pub(crate) use {collection_limit_sql, collection_lookahead_sql, recovery_lookahead_sql};

/// Private codec envelope shared by native security DTOs, never HTTP views.
#[derive(serde::Serialize, serde::Deserialize)]
struct SecurityEnvelope<T> {
    /// Format generation independent of native public model serialization.
    version: u16,
    /// Validated native security representation, borrowed during encoding.
    value: T,
}

/// One invocation lane retaining its fixed pool of security-record byte buffers.
struct SecurityLane {
    /// Fixed private record-buffer pool belonging to this invocation lane.
    records: SlotPool<'static, Buffer<'static>>,
}

/// Startup-backed native store lanes for versioned security record bytes.
pub struct PreparedSecurityRecords {
    /// Independent security-record lanes admitted for concurrent native invocations.
    lanes: SlotPool<'static, SecurityLane>,
    /// Maximum allowed byte length for one encoded or decoded security record.
    max_bytes: Bytes,
}

impl PreparedSecurityRecords {
    /// Region demand for independently retained lanes and their record buffers.
    pub fn storage_bytes(
        invocations: NonZeroUsize,
        records: NonZeroUsize,
        bytes: Bytes,
    ) -> Result<Bytes, MemoryError> {
        let record = Layout::array::<u8>(bytes.get()).map_err(|_| MemoryError::InvalidLayout)?;
        let lane = SlotPool::<Buffer<'static>>::storage_bytes(records.get())?
            .checked_add(Bytes::new(record.size()).checked_mul(records.get())?)?;
        SlotPool::<SecurityLane>::storage_bytes(invocations.get())?
            .checked_add(lane.checked_mul(invocations.get())?)
    }

    /// Prepare actual encoded record bytes and borrowed decode staging.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        invocations: NonZeroUsize,
        records: NonZeroUsize,
        bytes: Bytes,
    ) -> Result<Self, MemoryError> {
        Self::storage_bytes(invocations, records, bytes)?;
        Ok(Self {
            lanes: memory.slots(region, invocations.get(), |_| {
                Ok(SecurityLane {
                    records: memory.buffers(region, records.get(), bytes)?,
                })
            })?,
            max_bytes: bytes,
        })
    }

    /// Check out one exclusive invocation lane, failing when no prepared lane is free.
    pub(super) fn reserve(&self) -> Result<SecurityScope, MemoryError> {
        Ok(SecurityScope {
            lane: Some(self.lanes.checkout()?.share()),
            max_bytes: self.max_bytes,
        })
    }
}

#[derive(Default)]
/// Optional retained security-record lane shared by clones of one invocation store.
/// An absent lane uses the existing ordinary codec path.
pub(super) struct SecurityScope {
    /// Selected invocation lane; absence retains the ordinary codec path.
    lane: Option<SharedSlot<'static, SecurityLane>>,
    /// Maximum allowed security-record byte length when a prepared lane is selected.
    max_bytes: Bytes,
}

impl Clone for SecurityScope {
    #[expect(
        clippy::expect_used,
        reason = "existing native store clones must retain their exact admitted security lane"
    )]
    /// Retain the exact selected lane; reference-count refusal follows the native
    /// Clone contract by panicking instead of switching storage.
    fn clone(&self) -> Self {
        self.try_clone()
            .expect("identity security lane reference count")
    }
}

impl SecurityScope {
    /// Report whether this invocation owns prepared security-record backing.
    pub(super) fn is_prepared(&self) -> bool {
        self.lane.is_some()
    }

    /// Retain the same lane with an explicit memory-refusal result.
    pub(super) fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            lane: self.lane.as_ref().map(SharedSlot::try_clone).transpose()?,
            max_bytes: self.max_bytes,
        })
    }

    /// Reserve record bytes and retain the lane until those bytes have retired.
    /// Return None only for an invocation that selected ordinary codec storage.
    fn buffer(&self) -> Result<Option<SecurityBuffer>, MemoryError> {
        self.lane
            .as_ref()
            .map(|lane| {
                let bytes = lane.records.checkout()?;
                Ok(SecurityBuffer {
                    bytes,
                    _lane: lane.try_clone()?,
                })
            })
            .transpose()
    }

    /// Serialize the versioned security envelope into this invocation's selected storage.
    /// Prepared byte exhaustion remains a memory failure; serialization failure is
    /// reported as corrupt native data.
    pub(super) fn encode<T: serde::Serialize + ?Sized>(
        &self,
        value: &T,
    ) -> Result<SecurityText, SecurityFailure> {
        let Some(mut buffer) = self.buffer()? else {
            return encode_security(value)
                .map(SecurityText::Ordinary)
                .map_err(SecurityFailure::Native);
        };
        let mut writer = SecurityWriter {
            bytes: &mut buffer.bytes,
            refusal: None,
        };
        let result = serde_json::to_writer(
            &mut writer,
            &SecurityEnvelope {
                version: SECURITY_CODEC_VERSION,
                value,
            },
        );
        if let Some(error) = writer.refusal {
            return Err(error.into());
        }
        result.map_err(|_| SecurityFailure::Native(StoreError::CorruptStoredData))?;
        Ok(SecurityText::Prepared(buffer))
    }

    /// Decode the exact supported envelope generation directly from borrowed bytes
    /// after enforcing the selected lane's byte bound when prepared storage is active.
    pub(super) fn decode<T: serde::de::DeserializeOwned>(
        &self,
        payload: &str,
    ) -> Result<T, SecurityFailure> {
        if self.lane.is_some() && payload.len() > self.max_bytes.get() {
            return Err(MemoryError::ValueTooLarge {
                requested: Bytes::new(payload.len()),
                capacity: self.max_bytes,
            }
            .into());
        }
        decode_security(payload).map_err(SecurityFailure::Native)
    }
}

/// Keep native record corruption distinct from prepared backing refusal.
pub(super) enum SecurityFailure {
    /// Native envelope validation or serialization failure.
    Native(#[doc = "Original native corruption category."] StoreError),
    /// Prepared security-record backing refusal.
    Memory(#[doc = "Original bounded-storage or ownership failure."] MemoryError),
}

impl From<MemoryError> for SecurityFailure {
    /// Keep prepared record backing failure distinct from native corruption.
    fn from(error: MemoryError) -> Self {
        Self::Memory(error)
    }
}

/// Encoded envelope text retaining either ordinary storage or its admitted lane.
pub(super) enum SecurityText {
    /// Encoded envelope using ordinary owned text.
    Ordinary(#[doc = "Owned versioned private security envelope."] String),
    /// Encoded envelope retaining an admitted security lane.
    Prepared(#[doc = "Zeroed-on-drop private security backing."] SecurityBuffer),
}

/// Security bytes whose lane remains retained until the final buffer owner drops.
/// Drop zeroes the bytes before returning the lease.
pub(super) struct SecurityBuffer {
    /// Bounded retained storage for private security envelope bytes.
    bytes: BufferLease<'static>,
    /// Lane owner excluding reuse while encoded security bytes remain live.
    _lane: SharedSlot<'static, SecurityLane>,
}

impl Drop for SecurityBuffer {
    /// Zero security bytes before the backing buffer is returned to its lane.
    fn drop(&mut self) {
        self.bytes.clear_zeroed();
    }
}

impl SecurityBuffer {
    /// Borrow validated UTF-8 from the retained encoded envelope bytes.
    pub(super) fn text(&self) -> Result<&str, std::str::Utf8Error> {
        std::str::from_utf8(self.bytes.as_slice())
    }
}

/// Bounded JSON writer that retains the original memory refusal for typed reporting.
struct SecurityWriter<'a> {
    /// Bounded retained storage for private security envelope bytes.
    bytes: &'a mut Buffer<'static>,
    /// Original bounded-writer memory error retained alongside the I/O failure.
    refusal: Option<MemoryError>,
}

impl io::Write for SecurityWriter<'_> {
    /// Append the entire slice or preserve the backing refusal and return WriteZero.
    fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
        if let Err(error) = self.bytes.extend_from_slice(bytes) {
            self.refusal = Some(error);
            return Err(io::ErrorKind::WriteZero.into());
        }
        Ok(bytes.len())
    }

    /// Finish without extra work because all writes target the in-memory buffer.
    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}
/// Encode native security records by borrow under the explicitly versioned codec.
pub(crate) fn encode_security<T: serde::Serialize + ?Sized>(
    value: &T,
) -> Result<String, identity_rs::identity::StoreError> {
    serde_json::to_string(&SecurityEnvelope {
        version: SECURITY_CODEC_VERSION,
        value,
    })
    .map_err(|_| identity_rs::identity::StoreError::CorruptStoredData)
}
/// Decode a known codec generation through native validators; reject unknown formats.
pub(crate) fn decode_security<T: serde::de::DeserializeOwned>(
    payload: &str,
) -> Result<T, identity_rs::identity::StoreError> {
    decode_envelope(serde_json::from_str(payload))
}

/// Reject malformed JSON and unknown codec versions before exposing native values.
fn decode_envelope<T>(result: serde_json::Result<SecurityEnvelope<T>>) -> Result<T, StoreError> {
    let envelope = result.map_err(|_| StoreError::CorruptStoredData)?;
    if envelope.version != SECURITY_CODEC_VERSION {
        return Err(identity_rs::identity::StoreError::CorruptStoredData);
    }
    Ok(envelope.value)
}
