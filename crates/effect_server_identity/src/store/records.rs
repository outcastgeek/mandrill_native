//! SQL-backed selected extension records with typed codecs and acknowledgment.
//!
//! Session tickets/key documents/consent/delivery/notifications/jobs are stored
//! independently unless a caller explicitly supplies a coupled operation. Durable
//! acceptance is not delivery completion or a job execution engine. Every adapter
//! is fenced to the selected account-store configuration.

/// Optional physical private-record buffers and concrete bounded codec dispatch.
mod prepared;

pub use prepared::{PreparedRecordCodec, PreparedRecordMemory, RecordWriter};

use super::SqlxIdentityStore;
use crate::demand::{
    ContextFutureFactory, IdentityOperationDemand, uninterruptible_context_future_demand,
};
use crate::{effect_future, effect_uninterruptible};
use effect::{
    Effect, EffectConstruction, NativeContext,
    memory::{MemoryError, MetadataLock},
};
use effect_sql::{NativeOperation, SqlError, kernel::NativeTransactionReservation, sql};
pub(super) use prepared::RecordBuffer;
use prepared::{PayloadBinding, PreparedCodec};
use sqlx::{AssertSqlSafe, Row};
use std::{
    alloc::Layout,
    marker::PhantomData,
    num::{NonZeroU16, NonZeroUsize},
    sync::Arc,
};
use time::OffsetDateTime;
use uuid::Uuid;

/// Versioned storage category identities; these are schema contracts rather than
/// hidden policy strings. Public account views have separate application codecs.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RecordCategory {
    /// Native serialized stored ticket/session bytes with expiry/revocation.
    Session,
    /// Validated native Data Protection XML key documents.
    Key,
    /// Application permission/grant decision records; writing one does not authorize.
    Permission,
    /// Purpose/owner/expiry-bound generic one-use challenge records.
    Challenge,
    /// Application consent/preference state.
    Consent,
    /// Durable transport acceptance/state; actual transport is application-owned.
    Delivery,
    /// Durable notification state, independently acknowledged.
    Notification,
    /// Acknowledged export/delete request, without a job execution engine.
    Job,
    /// Application-selected personal-data hook state, not an invented inventory.
    PersonalData,
}
impl RecordCategory {
    /// Stable SQL discriminator in the v1 schema.
    const fn key(self) -> &'static str {
        match self {
            Self::Session => "session",
            Self::Key => "key",
            Self::Permission => "permission",
            Self::Challenge => "challenge",
            Self::Consent => "consent",
            Self::Delivery => "delivery",
            Self::Notification => "notification",
            Self::Job => "job",
            Self::PersonalData => "personal-data",
        }
    }
}

/// Explicit encoded-payload and page limits; all values carry native units.
#[derive(Clone, Copy)]
pub struct RecordPolicy {
    /// Maximum encoded bytes for one selected private security record.
    pub max_bytes: NonZeroUsize,
    /// Maximum records requested/allocated in a single incremental page.
    pub page_limit: NonZeroU16,
}
/// Compile-time exact maximum ASCII decimal digit count of `usize::MAX`.
const USIZE_DECIMAL_MAX_LEN: usize = {
    let mut max = usize::MAX;
    let mut digits = 1usize;
    while max >= 10 {
        max /= 10;
        digits += 1;
    }
    digits
};

/// Format a `usize` as ASCII decimal digits into a stack buffer without heap allocation.
fn format_usize_decimal(
    mut value: usize,
    buffer: &mut [u8; USIZE_DECIMAL_MAX_LEN],
) -> Result<&str, std::str::Utf8Error> {
    const DIGITS: &[u8; 10] = b"0123456789";
    let mut index = buffer.len();
    loop {
        index = index.saturating_sub(1);
        if let (Some(slot), Some(&digit)) = (buffer.get_mut(index), DIGITS.get(value % 10)) {
            *slot = digit;
        }
        value /= 10;
        if value == 0 {
            break;
        }
    }
    let slice = buffer.get(index..).unwrap_or(&[]);
    std::str::from_utf8(slice)
}

/// Borrowed record partition owner: either a direct owner slice or a length-prefixed
/// challenge partition assembled directly in SQL without Rust heap allocation.
#[derive(Clone, Copy)]
enum RecordOwner<'a> {
    /// Direct owner namespace string.
    Direct(&'a str),
    /// Unambiguous `{user_uuid}:{purpose_len}:{purpose}` challenge partition.
    Challenge {
        /// Stable account identity UUID.
        user: Uuid,
        /// Validated non-empty challenge purpose string.
        purpose: &'a str,
    },
}

/// Bind the selected byte ceiling before returning stored payload cells. Oversize
/// corrupt payloads become NULL/decode failure instead of allocating their bytes.
#[expect(
    clippy::result_large_err,
    reason = "retains owned SQL diagnostics without an extra heap allocation"
)]
fn max_bytes_sql(policy: RecordPolicy) -> Result<i64, SqlError> {
    i64::try_from(policy.max_bytes.get())
        .map_err(|_| SqlError::Binding(Box::new(RecordError::Bound)))
}
/// Preserve native expiry precision and reject instants outside SQLite's integer
/// nanosecond representation instead of silently truncating or changing expiry.
#[expect(
    clippy::result_large_err,
    reason = "retains owned SQL diagnostics without an extra heap allocation"
)]
fn utc_nanos(value: OffsetDateTime) -> Result<i64, RecordError> {
    i64::try_from(value.unix_timestamp_nanos()).map_err(|_| RecordError::Bound)
}

/// Typed private persistence codec. It validates decoded data and refuses unknown
/// versions; neither HTTP views nor `serde::Value` are implicit persistence codecs.
pub trait RecordCodec<A>: Send + Sync + 'static {
    /// Stable version identifying this private record representation.
    fn version(&self) -> NonZeroU16;
    /// Encode by borrow into the provider's necessary owned byte representation.
    ///
    /// # Errors
    /// Returns a record error if encoding fails.
    #[expect(
        clippy::result_large_err,
        reason = "retains owned SQL diagnostics without an extra heap allocation"
    )]
    fn encode(&self, value: &A) -> Result<Vec<u8>, RecordError>;
    /// Validate and decode exactly the selected acknowledged version.
    ///
    /// # Errors
    /// Returns a record error if the version is unsupported or decoding fails.
    #[expect(
        clippy::result_large_err,
        reason = "retains owned SQL diagnostics without an extra heap allocation"
    )]
    fn decode(&self, version: NonZeroU16, bytes: &[u8]) -> Result<A, RecordError>;
}

/// Record failures retain native SQL diagnostics and uncertain acknowledgment.
#[derive(Debug)]
pub enum RecordError {
    /// Selected handle does not belong to the definition's storage configuration.
    WrongConfiguration,
    /// Caller policy/input would exceed the selected byte/page bound.
    Bound,
    /// Persisted record version or representation failed validation.
    Corrupt,
    /// Expected revision did not match or the record is missing.
    Conflict,
    /// Codec rejected the private representation with a safe application reason.
    Codec(#[doc = "Safe application-selected private-codec rejection reason."] String),
    /// Native SQL primary/cleanup/commit uncertainty tree; do not blindly retry.
    Sql(
        #[doc = "Complete original SQL outcome including cleanup and acknowledgment uncertainty."]
        SqlError,
    ),
}
impl std::fmt::Display for RecordError {
    /// Safe category display excludes record bytes, keys and SQL diagnostics.
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(match self {
            Self::WrongConfiguration => "identity storage configuration mismatch",
            Self::Bound => "identity record bound exceeded",
            Self::Corrupt => "corrupt identity record",
            Self::Conflict => "identity record revision conflict",
            Self::Codec(_) => "identity record codec failed",
            Self::Sql(_) => "identity record persistence failed",
        })
    }
}
impl std::error::Error for RecordError {
    /// Trusted callers can inspect richer SQL categories without exposing them publicly.
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        match self {
            Self::Sql(error) => Some(error),
            Self::WrongConfiguration
            | Self::Bound
            | Self::Corrupt
            | Self::Conflict
            | Self::Codec(_) => None,
        }
    }
}
impl From<SqlError> for RecordError {
    /// Preserve acknowledgment uncertainty and cleanup as the same typed SQL error tree.
    fn from(value: SqlError) -> Self {
        Self::Sql(value)
    }
}
impl RecordError {
    /// Restore native defects/interruption/ordered finalization at an Effect
    /// boundary; ordinary codec/conflict failures stay in the expected channel.
    pub fn into_exit<A>(self) -> effect::Exit<A, Self> {
        match self {
            Self::Sql(error) => error.into_exit().map_error(Self::Sql),
            error @ (Self::WrongConfiguration
            | Self::Bound
            | Self::Corrupt
            | Self::Conflict
            | Self::Codec(_)) => effect::Exit::Fail(error),
        }
    }
}

/// Acknowledged owned value with its explicit conditional-mutation revision.
pub struct Record<A> {
    /// Stable record identity, independent of owner and storage category.
    pub id: Uuid,
    /// Committed revision to use for the next conditional mutation.
    pub revision: Uuid,
    /// Optional expiry; None is deliberately nonexpiring caller policy.
    pub expires_at: Option<OffsetDateTime>,
    /// Validated native/application value moved out of its codec.
    pub value: A,
}
/// A finite page retains no SQL transaction during application/browser consumption.
pub struct RecordPage<A> {
    /// Strictly ascending record IDs returned under the selected finite limit.
    pub records: Vec<Record<A>>,
    /// Exclusive continuation if more records exist at this query boundary.
    pub next: Option<Uuid>,
}

/// Preadmitted record buffer and optional native transaction-operation reservation.
/// Both remain owned until encoding and transaction handoff have completed.
pub(super) struct RecordWriteAdmission<'a> {
    /// Optional preadmitted private record staging retained through this operation.
    buffer: Option<RecordBuffer>,
    /// Prepared transaction-operation reservation paired with the record write.
    transaction: Option<NativeTransactionReservation<'a>>,
}

impl<'a> RecordWriteAdmission<'a> {
    #[expect(
        clippy::result_large_err,
        reason = "preserves the established typed record ABI"
    )]
    /// Reserve transaction-operation backing when this write uses prepared record bytes.
    fn reserve(
        backend: &'a SqlxIdentityStore,
        buffer: Option<RecordBuffer>,
    ) -> Result<Self, RecordError> {
        let transaction = buffer
            .as_ref()
            .map(|_| sql! { reserve_transaction_operation; kernel: backend.kernel, })
            .transpose()?;
        Ok(Self {
            buffer,
            transaction,
        })
    }
}

/// One borrowed-owner/moved-payload record mutation executed under kernel settlement.
struct RecordMutation<'a> {
    /// Category/version are stable codec/schema metadata.
    category: &'static str,
    /// Owner is borrowed until acknowledged completion, not copied for a reusable Effect.
    owner: RecordOwner<'a>,
    /// Record identity and optional expected committed revision.
    id: Uuid,
    /// None means insert; Some means compare-and-replace.
    expected: Option<Uuid>,
    /// Explicit caller expiry in epoch nanoseconds, matching the private schema.
    expires_at: Option<i64>,
    /// Codec generation version, independent of public-view schemas.
    version: u16,
    /// Encoded native/provider ownership conversion, moved once.
    payload: PayloadBinding<'a>,
    /// Optional live-record quota and explicit UTC nanosecond instant.
    capacity: Option<(i64, i64)>,
}

impl RecordMutation<'_> {
    /// Execute a direct-owner insert, bounded insert, or compare-and-replace mutation.
    #[expect(
        clippy::result_large_err,
        reason = "retains owned SQL diagnostics without an extra heap allocation"
    )]
    async fn execute_direct(
        self,
        connection: &mut sqlx::TursoConnection,
        owner: &str,
        id_text: &str,
        revision_text: &str,
    ) -> Result<u64, SqlError> {
        let mut expected_buf = [0u8; uuid::fmt::Hyphenated::LENGTH];
        let result = if let Some(expected) = self.expected {
            let expected_text: &str = expected.hyphenated().encode_lower(&mut expected_buf);
            self.payload
                .bind(
                    sqlx::query(AssertSqlSafe(
                        "UPDATE effect_identity_records SET revision=?,codec_version=?,expires_at=?,payload=? WHERE category=? AND owner=? AND record_id=? AND revision=?",
                    ))
                    .bind(revision_text)
                    .bind(i64::from(self.version))
                    .bind(self.expires_at),
                )
                .bind(self.category)
                .bind(owner)
                .bind(id_text)
                .bind(expected_text)
                .execute(connection)
                .await?
        } else if let Some((capacity, now)) = self.capacity {
            sqlx::query(AssertSqlSafe(
                "DELETE FROM effect_identity_records WHERE category=? AND owner=? AND expires_at<=?",
            ))
            .bind(self.category)
            .bind(owner)
            .bind(now)
            .execute(&mut *connection)
            .await?;
            self.payload
                .bind(
                    sqlx::query(AssertSqlSafe(
                        "INSERT INTO effect_identity_records(category,owner,record_id,revision,codec_version,expires_at,payload) SELECT ?,?,?,?,?,?,? WHERE (SELECT COUNT(*) FROM effect_identity_records WHERE category=? AND owner=?)<?",
                    ))
                    .bind(self.category)
                    .bind(owner)
                    .bind(id_text)
                    .bind(revision_text)
                    .bind(i64::from(self.version))
                    .bind(self.expires_at),
                )
                .bind(self.category)
                .bind(owner)
                .bind(capacity)
                .execute(connection)
                .await?
        } else {
            self.payload
                .bind(
                    sqlx::query(AssertSqlSafe(
                        "INSERT INTO effect_identity_records(category,owner,record_id,revision,codec_version,expires_at,payload) VALUES(?,?,?,?,?,?,?)",
                    ))
                    .bind(self.category)
                    .bind(owner)
                    .bind(id_text)
                    .bind(revision_text)
                    .bind(i64::from(self.version))
                    .bind(self.expires_at),
                )
                .execute(connection)
                .await?
        };
        Ok(result.rows_affected())
    }

    /// Execute a bounded challenge insert using a SQL-composed length-prefixed owner partition.
    #[expect(
        clippy::result_large_err,
        reason = "retains owned SQL diagnostics without an extra heap allocation"
    )]
    async fn execute_challenge(
        self,
        connection: &mut sqlx::TursoConnection,
        user: Uuid,
        purpose: &str,
        id_text: &str,
        revision_text: &str,
    ) -> Result<u64, SqlError> {
        let (capacity, now) = self
            .capacity
            .ok_or_else(|| SqlError::Binding(Box::new(RecordError::Bound)))?;
        let mut user_buf = [0u8; uuid::fmt::Hyphenated::LENGTH];
        let user_text: &str = user.hyphenated().encode_lower(&mut user_buf);
        let mut len_buf = [0u8; USIZE_DECIMAL_MAX_LEN];
        let len_text = format_usize_decimal(purpose.len(), &mut len_buf)
            .map_err(|error| SqlError::Binding(Box::new(error)))?;
        sqlx::query(AssertSqlSafe(
            "DELETE FROM effect_identity_records WHERE category=? AND owner=(? || ':' || ? || ':' || ?) AND expires_at<=?",
        ))
        .bind(self.category)
        .bind(user_text)
        .bind(len_text)
        .bind(purpose)
        .bind(now)
        .execute(&mut *connection)
        .await?;
        let result = self
            .payload
            .bind(
                sqlx::query(AssertSqlSafe(
                    "INSERT INTO effect_identity_records(category,owner,record_id,revision,codec_version,expires_at,payload) SELECT ?,(? || ':' || ? || ':' || ?),?,?,?,?,? WHERE (SELECT COUNT(*) FROM effect_identity_records WHERE category=? AND owner=(? || ':' || ? || ':' || ?))<?",
                ))
                .bind(self.category)
                .bind(user_text)
                .bind(len_text)
                .bind(purpose)
                .bind(id_text)
                .bind(revision_text)
                .bind(i64::from(self.version))
                .bind(self.expires_at),
            )
            .bind(self.category)
            .bind(user_text)
            .bind(len_text)
            .bind(purpose)
            .bind(capacity)
            .execute(connection)
            .await?;
        Ok(result.rows_affected())
    }
}

impl NativeOperation<Uuid> for RecordMutation<'_> {
    /// Commit one conditional statement through the common operation-owned transaction.
    async fn run<'a>(self, connection: &'a mut sqlx::TursoConnection) -> Result<Uuid, SqlError>
    where
        Self: 'a,
    {
        let revision = Uuid::new_v4();
        let mut id_buf = [0u8; uuid::fmt::Hyphenated::LENGTH];
        let id_text: &str = self.id.hyphenated().encode_lower(&mut id_buf);
        let mut revision_buf = [0u8; uuid::fmt::Hyphenated::LENGTH];
        let revision_text: &str = revision.hyphenated().encode_lower(&mut revision_buf);
        let rows_affected = match self.owner {
            RecordOwner::Direct(owner) => {
                self.execute_direct(connection, owner, id_text, revision_text)
                    .await?
            }
            RecordOwner::Challenge { user, purpose } => {
                self.execute_challenge(connection, user, purpose, id_text, revision_text)
                    .await?
            }
        };
        if rows_affected != 1 {
            return Err(SqlError::Binding(Box::new(RecordError::Conflict)));
        }
        Ok(revision)
    }
}

/// Read/delete one record under an authoritative transaction; decode occurs before acknowledgment.
struct RecordTake<'a, A, C> {
    /// Borrowed typed adapter retains selected category/codec bounds.
    adapter: &'a SqlRecordAdapter<A, C>,
    /// Protocol-selected owner/purpose namespace.
    owner: RecordOwner<'a>,
    /// Exact record and revision identifying one consumption attempt.
    id: Uuid,
    /// Prior committed revision; a copied handle grants no extra consumption.
    expected: Uuid,
    /// Selected UTC clock value for expiry comparison.
    now: OffsetDateTime,
    /// Protocol consumption requires a persisted finite expiry.
    require_expiry: bool,
    /// Optional preadmitted private record lease retained through this operation.
    buffer: Option<&'a RecordBuffer>,
}

impl<A: Send + 'static, C: RecordCodec<A>> NativeOperation<Option<Record<A>>>
    for RecordTake<'_, A, C>
{
    /// Decode before deleting so corrupt state fails closed and rolls back.
    async fn run<'a>(
        self,
        connection: &'a mut sqlx::TursoConnection,
    ) -> Result<Option<Record<A>>, SqlError>
    where
        Self: 'a,
    {
        let mut id_buf = [0u8; uuid::fmt::Hyphenated::LENGTH];
        let id_text: &str = self.id.hyphenated().encode_lower(&mut id_buf);
        let mut expected_buf = [0u8; uuid::fmt::Hyphenated::LENGTH];
        let expected_text: &str = self.expected.hyphenated().encode_lower(&mut expected_buf);
        let max_bytes = max_bytes_sql(self.adapter.policy)?;
        let now_nanos = utc_nanos(self.now).map_err(|error| SqlError::Binding(Box::new(error)))?;
        let row = match self.owner {
            RecordOwner::Direct(owner) => {
                sqlx::query(AssertSqlSafe(
                    "SELECT record_id,revision,codec_version,expires_at,CASE WHEN length(payload)<=? THEN payload ELSE NULL END AS payload FROM effect_identity_records WHERE category=? AND owner=? AND record_id=? AND revision=? AND (expires_at IS NULL OR expires_at>?)",
                ))
                .bind(max_bytes)
                .bind(self.adapter.category.key())
                .bind(owner)
                .bind(id_text)
                .bind(expected_text)
                .bind(now_nanos)
                .fetch_optional(&mut *connection)
                .await?
            }
            RecordOwner::Challenge { user, purpose } => {
                let mut user_buf = [0u8; uuid::fmt::Hyphenated::LENGTH];
                let user_text: &str = user.hyphenated().encode_lower(&mut user_buf);
                let mut len_buf = [0u8; USIZE_DECIMAL_MAX_LEN];
                let len_text = format_usize_decimal(purpose.len(), &mut len_buf)
                    .map_err(|error| SqlError::Binding(Box::new(error)))?;
                sqlx::query(AssertSqlSafe(
                    "SELECT record_id,revision,codec_version,expires_at,CASE WHEN length(payload)<=? THEN payload ELSE NULL END AS payload FROM effect_identity_records WHERE category=? AND owner=(? || ':' || ? || ':' || ?) AND record_id=? AND revision=? AND (expires_at IS NULL OR expires_at>?)",
                ))
                .bind(max_bytes)
                .bind(self.adapter.category.key())
                .bind(user_text)
                .bind(len_text)
                .bind(purpose)
                .bind(id_text)
                .bind(expected_text)
                .bind(now_nanos)
                .fetch_optional(&mut *connection)
                .await?
            }
        };
        let Some(row) = row else { return Ok(None) };
        let record = self
            .adapter
            .decode(&row, self.buffer)
            .map_err(|error| SqlError::Binding(Box::new(error)))?;
        if self.require_expiry && record.expires_at.is_none() {
            return Err(SqlError::Binding(Box::new(RecordError::Corrupt)));
        }
        let changed = match self.owner {
            RecordOwner::Direct(owner) => {
                sqlx::query(AssertSqlSafe(
                    "DELETE FROM effect_identity_records WHERE category=? AND owner=? AND record_id=? AND revision=?",
                ))
                .bind(self.adapter.category.key())
                .bind(owner)
                .bind(id_text)
                .bind(expected_text)
                .execute(connection)
                .await?
            }
            RecordOwner::Challenge { user, purpose } => {
                let mut user_buf = [0u8; uuid::fmt::Hyphenated::LENGTH];
                let user_text: &str = user.hyphenated().encode_lower(&mut user_buf);
                let mut len_buf = [0u8; USIZE_DECIMAL_MAX_LEN];
                let len_text = format_usize_decimal(purpose.len(), &mut len_buf)
                    .map_err(|error| SqlError::Binding(Box::new(error)))?;
                sqlx::query(AssertSqlSafe(
                    "DELETE FROM effect_identity_records WHERE category=? AND owner=(? || ':' || ? || ':' || ?) AND record_id=? AND revision=?",
                ))
                .bind(self.adapter.category.key())
                .bind(user_text)
                .bind(len_text)
                .bind(purpose)
                .bind(id_text)
                .bind(expected_text)
                .execute(connection)
                .await?
            }
        };
        if changed.rows_affected() != 1 {
            return Err(SqlError::Binding(Box::new(RecordError::Conflict)));
        }
        Ok(Some(record))
    }
}

/// Selected SQL adapter for exactly one storage category and typed private codec.
pub struct SqlRecordAdapter<A, C> {
    /// Actual account backend, shared as immutable service configuration.
    backend: SqlxIdentityStore,
    /// Stable schema discriminator, never inferred from a type's debug name.
    category: RecordCategory,
    /// Byte/page policy selected at installation.
    policy: RecordPolicy,
    /// Typed codec generation shared without copying record payloads.
    codec: Arc<C>,
    /// Optional selected physical record-memory owner and concrete codec callbacks.
    prepared: Option<PreparedCodec<A, C>>,
    /// Application payload remains statically typed; it is not retained in the handle.
    value: PhantomData<fn() -> A>,
}
impl<A, C> Clone for SqlRecordAdapter<A, C> {
    /// Clone shares configuration/codec handles, with no Clone requirement on A.
    fn clone(&self) -> Self {
        Self {
            backend: self.backend.clone(),
            category: self.category,
            policy: self.policy,
            codec: self.codec.clone(),
            prepared: self.prepared.clone(),
            value: PhantomData,
        }
    }
}
impl<A: Send + 'static, C: RecordCodec<A>> SqlRecordAdapter<A, C> {
    /// Select one application codec/policy against the existing authoritative backend.
    pub fn new(
        backend: SqlxIdentityStore,
        category: RecordCategory,
        policy: RecordPolicy,
        codec: C,
    ) -> Self {
        Self {
            backend,
            category,
            policy,
            codec: Arc::new(codec),
            prepared: None,
            value: PhantomData,
        }
    }
    /// Select preadmitted record bytes for every read and write on this adapter.
    ///
    /// Exhaustion uses the existing record bound failure before codec invocation.
    ///
    /// # Errors
    /// Returns a memory error if this adapter's `max_bytes` policy exceeds `memory`'s buffer size.
    pub fn with_prepared_memory(
        mut self,
        memory: Arc<PreparedRecordMemory>,
    ) -> Result<Self, MemoryError>
    where
        C: PreparedRecordCodec<A>,
    {
        self.prepared = Some(PreparedCodec::new(memory, self.policy)?);
        Ok(self)
    }
    /// Borrow the optional codec callbacks and pool selected for this adapter.
    const fn prepared_codec(&self) -> Option<&PreparedCodec<A, C>> {
        self.prepared.as_ref()
    }
    #[expect(
        clippy::result_large_err,
        reason = "preserves the established typed record ABI"
    )]
    /// Reserve optional prepared record staging, mapping backing refusal to the record bound error.
    pub(super) fn reserve_buffer(&self) -> Result<Option<RecordBuffer>, RecordError> {
        prepared::reserve(self.prepared_codec()).map_err(|_| RecordError::Bound)
    }
    #[expect(
        clippy::result_large_err,
        reason = "preserves the established typed record ABI"
    )]
    /// Reserve the record bytes before transaction-operation capacity for one write.
    pub(super) fn reserve_write(&self) -> Result<RecordWriteAdmission<'_>, RecordError> {
        self.reserve_write_with(self.reserve_buffer()?)
    }
    #[expect(
        clippy::result_large_err,
        reason = "preserves the established typed record ABI"
    )]
    /// Pair an existing record-buffer reservation with this backend's transaction admission.
    pub(super) fn reserve_write_with(
        &self,
        buffer: Option<RecordBuffer>,
    ) -> Result<RecordWriteAdmission<'_>, RecordError> {
        RecordWriteAdmission::reserve(&self.backend, buffer)
    }
    #[expect(
        clippy::result_large_err,
        reason = "preserves the established typed record ABI"
    )]
    /// Reject oversized caller payloads before prepared write execution; ordinary
    /// encoding retains its existing later size check.
    pub(super) const fn check_selected_size(&self, bytes: usize) -> Result<(), RecordError> {
        if self.prepared.is_some() && bytes > self.policy.max_bytes.get() {
            return Err(RecordError::Bound);
        }
        Ok(())
    }
    /// Check the handle's private configuration identity before a selected workflow.
    #[must_use]
    pub fn belongs_to(&self, configuration: &crate::capabilities::StorageConfiguration) -> bool {
        Arc::ptr_eq(&self.backend.identity, &configuration.identity)
    }
    /// Exact selected private persistence domain; consent/request services verify it.
    #[must_use]
    pub const fn category(&self) -> RecordCategory {
        self.category
    }
    /// Read current unexpired state; storage/codec errors are never absent state.
    ///
    /// # Errors
    /// Returns a record error if buffer admission, SQL lookup, or codec decoding fails.
    #[expect(
        clippy::result_large_err,
        reason = "retains owned SQL diagnostics without an extra heap allocation"
    )]
    pub async fn find(
        &self,
        owner: &str,
        id: Uuid,
        now: OffsetDateTime,
    ) -> Result<Option<Record<A>>, RecordError> {
        let buffer = self.reserve_buffer()?;
        self.find_reserved(owner, id, now, buffer.as_ref()).await
    }
    #[expect(
        clippy::result_large_err,
        reason = "preserves the established typed record ABI"
    )]
    /// Read one current owner-scoped record using the caller's admitted decode reservation.
    /// Expired rows are absent; SQL and decoding failures retain their error channels.
    pub(super) async fn find_reserved(
        &self,
        owner: &str,
        id: Uuid,
        now: OffsetDateTime,
        buffer: Option<&RecordBuffer>,
    ) -> Result<Option<Record<A>>, RecordError> {
        /// Finite borrowed native read executed under the shared connection owner.
        struct Find<'a, A, C> {
            /// Selected typed adapter and codec generation.
            adapter: &'a SqlRecordAdapter<A, C>,
            /// Owner partition borrowed until query settlement.
            owner: &'a str,
            /// Exact record identity, independent of authorization.
            id: Uuid,
            /// Caller-selected UTC value for expiry.
            now: OffsetDateTime,
            /// Optional preadmitted private record lease retained through this operation.
            buffer: Option<&'a RecordBuffer>,
        }
        impl<A: Send + 'static, C: RecordCodec<A>> NativeOperation<Option<Record<A>>> for Find<'_, A, C> {
            /// Decode owned native cells under the kernel lease, retaining typed failures.
            #[expect(
                clippy::result_large_err,
                reason = "retains owned SQL diagnostics without an extra heap allocation"
            )]
            async fn run<'a>(
                self,
                connection: &'a mut sqlx::TursoConnection,
            ) -> Result<Option<Record<A>>, SqlError>
            where
                Self: 'a,
            {
                let mut id_buf = [0u8; uuid::fmt::Hyphenated::LENGTH];
                let id_text: &str = self.id.hyphenated().encode_lower(&mut id_buf);
                let row=sqlx::query(AssertSqlSafe("SELECT record_id,revision,codec_version,expires_at,CASE WHEN length(payload)<=? THEN payload ELSE NULL END AS payload FROM effect_identity_records WHERE category=? AND owner=? AND record_id=? AND (expires_at IS NULL OR expires_at>?)"))
                    .bind(max_bytes_sql(self.adapter.policy)?).bind(self.adapter.category.key()).bind(self.owner).bind(id_text).bind(utc_nanos(self.now).map_err(|error|SqlError::Binding(Box::new(error)))?).fetch_optional(connection).await?;
                row.map(|row| self.adapter.decode(&row, self.buffer))
                    .transpose()
                    .map_err(|error| SqlError::Binding(Box::new(error)))
            }
        }
        sql! {
            connection_operation; kernel: self.backend.kernel, operation: Find {
                adapter: self,
                owner,
                id,
                now,
                buffer,
            },
        }
        .await
        .map_err(record_sql_error)
    }
    /// Create a fresh record atomically; uniqueness/commit uncertainty propagate.
    ///
    /// This returns the committed revision only after native settlement.
    ///
    /// # Errors
    /// Returns a record error if bounds, encoding, uniqueness, or SQL persistence fails.
    #[expect(
        clippy::result_large_err,
        reason = "retains owned SQL diagnostics without an extra heap allocation"
    )]
    pub async fn create(
        &self,
        owner: &str,
        id: Uuid,
        expires_at: Option<OffsetDateTime>,
        value: A,
    ) -> Result<Uuid, RecordError> {
        self.write_reserved(
            owner,
            id,
            (None, expires_at),
            value,
            self.reserve_write()?,
            None,
        )
        .await
        .map(|(revision, _)| revision)
    }
    /// Replace exactly the expected revision.
    ///
    /// This does not imply a caller's surrounding account/session workflow is a single SQL transaction.
    ///
    /// # Errors
    /// Returns a record error if bounds, encoding, revision matching, or SQL persistence fails.
    #[expect(
        clippy::result_large_err,
        reason = "retains owned SQL diagnostics without an extra heap allocation"
    )]
    pub async fn replace(
        &self,
        owner: &str,
        id: Uuid,
        expected: Uuid,
        expires_at: Option<OffsetDateTime>,
        value: A,
    ) -> Result<Uuid, RecordError> {
        self.write_reserved(
            owner,
            id,
            (Some(expected), expires_at),
            value,
            self.reserve_write()?,
            None,
        )
        .await
        .map(|(revision, _)| revision)
    }
    /// Acknowledge acceptance while returning the original moved payload for an
    /// explicitly selected application transport/job callback; no Clone is needed.
    ///
    /// # Errors
    /// Returns a record error if bounds, encoding, uniqueness, or SQL persistence fails.
    #[expect(
        clippy::result_large_err,
        reason = "retains owned SQL diagnostics without an extra heap allocation"
    )]
    pub async fn create_returned(
        &self,
        owner: &str,
        id: Uuid,
        expires_at: Option<OffsetDateTime>,
        value: A,
    ) -> Result<(Uuid, A), RecordError> {
        self.write_reserved(
            owner,
            id,
            (None, expires_at),
            value,
            self.reserve_write()?,
            None,
        )
        .await
    }
    /// Create one expiring record under a caller-selected live owner quota.
    ///
    /// Cleanup, quota check and insertion share one acknowledged transaction across clients.
    ///
    /// # Errors
    /// Returns a record error if expiry, quota, bounds, encoding, or SQL persistence fails.
    #[expect(
        clippy::result_large_err,
        reason = "retains owned SQL diagnostics without an extra heap allocation"
    )]
    pub async fn create_bounded(
        &self,
        owner: &str,
        id: Uuid,
        expires_at: OffsetDateTime,
        now: OffsetDateTime,
        capacity: NonZeroUsize,
        value: A,
    ) -> Result<Uuid, RecordError> {
        if expires_at <= now {
            return Err(RecordError::Bound);
        }
        let capacity = i64::try_from(capacity.get()).map_err(|_| RecordError::Bound)?;
        let now = utc_nanos(now)?;
        self.write_reserved(
            owner,
            id,
            (None, Some(expires_at)),
            value,
            self.reserve_write()?,
            Some((capacity, now)),
        )
        .await
        .map(|(revision, _)| revision)
    }
    /// Create one expiring challenge record under a caller-selected live owner/purpose quota
    /// without heap-allocating the composite partition key.
    #[expect(
        clippy::result_large_err,
        reason = "retains owned SQL diagnostics without an extra heap allocation"
    )]
    #[allow(clippy::too_many_arguments)]
    pub(super) async fn create_bounded_challenge(
        &self,
        user: Uuid,
        purpose: &str,
        id: Uuid,
        expires_at: OffsetDateTime,
        now: OffsetDateTime,
        capacity: NonZeroUsize,
        value: A,
    ) -> Result<Uuid, RecordError> {
        if expires_at <= now {
            return Err(RecordError::Bound);
        }
        let capacity = i64::try_from(capacity.get()).map_err(|_| RecordError::Bound)?;
        let now = utc_nanos(now)?;
        self.write_reserved_owner(
            RecordOwner::Challenge { user, purpose },
            id,
            (None, Some(expires_at)),
            value,
            self.reserve_write()?,
            Some((capacity, now)),
        )
        .await
        .map(|(revision, _)| revision)
    }
    /// Encode and move one admitted operation directly into the established SQL settlement path.
    #[expect(
        clippy::result_large_err,
        reason = "preserves the established typed record ABI"
    )]
    pub(super) async fn write_reserved(
        &self,
        owner: &str,
        id: Uuid,
        (expected, expires_at): (Option<Uuid>, Option<OffsetDateTime>),
        value: A,
        admission: RecordWriteAdmission<'_>,
        capacity: Option<(i64, i64)>,
    ) -> Result<(Uuid, A), RecordError> {
        self.write_reserved_owner(
            RecordOwner::Direct(owner),
            id,
            (expected, expires_at),
            value,
            admission,
            capacity,
        )
        .await
    }
    /// Encode and move one admitted operation with either a direct or composite owner partition.
    #[expect(
        clippy::result_large_err,
        reason = "preserves the established typed record ABI"
    )]
    async fn write_reserved_owner(
        &self,
        owner: RecordOwner<'_>,
        id: Uuid,
        (expected, expires_at): (Option<Uuid>, Option<OffsetDateTime>),
        value: A,
        admission: RecordWriteAdmission<'_>,
        capacity: Option<(i64, i64)>,
    ) -> Result<(Uuid, A), RecordError> {
        let mut payload = prepared::encode(
            &*self.codec,
            self.prepared_codec(),
            self.policy,
            &value,
            admission.buffer,
        )?;
        let version = self.codec.version().get();
        let expires_at = expires_at.map(utc_nanos).transpose()?;
        let operation = RecordMutation {
            category: self.category.key(),
            owner,
            id,
            expected,
            expires_at,
            version,
            payload: payload.binding(),
            capacity,
        };
        let result = match admission.transaction {
            Some(transaction) => {
                sql! { run_transaction_operation; reservation: transaction, operation: operation, }
                    .await
            }
            None => {
                sql! { transaction_operation; kernel: self.backend.kernel, operation: operation, }
                    .await
            }
        };
        let revision = result.map_err(record_sql_error)?;
        Ok((revision, value))
    }
    /// Consume one matching purpose/owner-bound unexpired record at one durable
    /// linearization point. The record ID supplied by the selected protocol binds purpose.
    ///
    /// # Errors
    /// Returns a record error if buffer admission, decoding, conflict checking, or SQL fails.
    #[expect(
        clippy::result_large_err,
        reason = "retains owned SQL diagnostics without an extra heap allocation"
    )]
    pub async fn take(
        &self,
        owner: &str,
        id: Uuid,
        expected: Uuid,
        now: OffsetDateTime,
    ) -> Result<Option<Record<A>>, RecordError> {
        self.take_inner(RecordOwner::Direct(owner), id, expected, now, false)
            .await
    }
    /// Consume an explicitly expiring protocol record.
    ///
    /// A null persisted expiry is corruption, never a permanent challenge; validation occurs before delete.
    ///
    /// # Errors
    /// Returns a record error if buffer admission, expiry validation, decoding, or SQL fails.
    #[expect(
        clippy::result_large_err,
        reason = "retains owned SQL diagnostics without an extra heap allocation"
    )]
    pub async fn take_expiring(
        &self,
        owner: &str,
        id: Uuid,
        expected: Uuid,
        now: OffsetDateTime,
    ) -> Result<Option<Record<A>>, RecordError> {
        self.take_inner(RecordOwner::Direct(owner), id, expected, now, true)
            .await
    }
    /// Consume an explicitly expiring challenge record without heap-allocating its partition key.
    #[expect(
        clippy::result_large_err,
        reason = "retains owned SQL diagnostics without an extra heap allocation"
    )]
    pub(super) async fn take_expiring_challenge(
        &self,
        user: Uuid,
        purpose: &str,
        id: Uuid,
        expected: Uuid,
        now: OffsetDateTime,
    ) -> Result<Option<Record<A>>, RecordError> {
        self.take_inner(
            RecordOwner::Challenge { user, purpose },
            id,
            expected,
            now,
            true,
        )
        .await
    }
    /// Share the same durable consume path while retaining the protocol expiry rule.
    #[expect(
        clippy::result_large_err,
        reason = "retains owned SQL diagnostics without an extra heap allocation"
    )]
    async fn take_inner(
        &self,
        owner: RecordOwner<'_>,
        id: Uuid,
        expected: Uuid,
        now: OffsetDateTime,
        require_expiry: bool,
    ) -> Result<Option<Record<A>>, RecordError> {
        let buffer = self.reserve_buffer()?;
        sql! {
            transaction_operation; kernel: self.backend.kernel, operation: RecordTake {
                adapter: self,
                owner,
                id,
                expected,
                now,
                require_expiry,
                buffer: buffer.as_ref(),
            },
        }
        .await
        .map_err(record_sql_error)
    }
    /// Revoke/remove exactly the expected record revision; failed acknowledgment
    /// cannot establish logout, delivery cancellation or completed deletion.
    ///
    /// # Errors
    /// Returns a record error if SQL deletion fails.
    #[expect(
        clippy::result_large_err,
        reason = "retains owned SQL diagnostics without an extra heap allocation"
    )]
    pub async fn remove(&self, owner: &str, id: Uuid, expected: Uuid) -> Result<bool, RecordError> {
        /// Borrowed conditional deletion shares the same native transaction semantics.
        struct Remove<'a> {
            /// Stable schema category.
            category: &'static str,
            /// Selected owner namespace.
            owner: &'a str,
            /// Record selected for conditional removal.
            id: Uuid,
            /// Expected committed revision, independent of security proof.
            expected: Uuid,
        }
        impl NativeOperation<bool> for Remove<'_> {
            /// Return the acknowledged compare/delete outcome, never a success on backend failure.
            async fn run<'a>(self, c: &'a mut sqlx::TursoConnection) -> Result<bool, SqlError>
            where
                Self: 'a,
            {
                let mut id_buf = [0u8; uuid::fmt::Hyphenated::LENGTH];
                let id_text: &str = self.id.hyphenated().encode_lower(&mut id_buf);
                let mut expected_buf = [0u8; uuid::fmt::Hyphenated::LENGTH];
                let expected_text: &str =
                    self.expected.hyphenated().encode_lower(&mut expected_buf);
                let result=sqlx::query(AssertSqlSafe("DELETE FROM effect_identity_records WHERE category=? AND owner=? AND record_id=? AND revision=?"))
                    .bind(self.category).bind(self.owner).bind(id_text).bind(expected_text).execute(c).await?;
                Ok(result.rows_affected() == 1)
            }
        }
        sql! {
            transaction_operation; kernel: self.backend.kernel, operation: Remove {
                category: self.category.key(),
                owner,
                id,
                expected,
            },
        }
        .await
        .map_err(Into::into)
    }
    /// Read one finite page; no transaction or request is retained by its consumer.
    ///
    /// # Errors
    /// Returns a record error if `limit` exceeds policy, buffer admission fails, decoding fails, or SQL fails.
    #[expect(
        clippy::result_large_err,
        reason = "retains owned SQL diagnostics without an extra heap allocation"
    )]
    pub async fn page(
        &self,
        owner: &str,
        after: Option<Uuid>,
        limit: NonZeroU16,
        now: OffsetDateTime,
    ) -> Result<RecordPage<A>, RecordError> {
        /// Bounded page query borrowing the selected codec and owner partition.
        struct Page<'a, A, C> {
            /// Exact configured adapter generation.
            adapter: &'a SqlRecordAdapter<A, C>,
            /// Application-selected owner namespace.
            owner: &'a str,
            /// Exclusive record ID continuation.
            after: Option<Uuid>,
            /// Caller finite page count, checked against policy before execution.
            limit: NonZeroU16,
            /// Explicit native UTC instant for expiry filtering.
            now: OffsetDateTime,
            /// Optional preadmitted private record lease retained through this operation.
            buffer: Option<&'a RecordBuffer>,
        }
        impl<A: Send + 'static, C: RecordCodec<A>> NativeOperation<RecordPage<A>> for Page<'_, A, C> {
            /// Decode only one finite native page and release the lease before returning it.
            #[expect(
                clippy::result_large_err,
                reason = "retains owned SQL diagnostics without an extra heap allocation"
            )]
            async fn run<'a>(
                self,
                c: &'a mut sqlx::TursoConnection,
            ) -> Result<RecordPage<A>, SqlError>
            where
                Self: 'a,
            {
                let mut after_buf = [0u8; uuid::fmt::Hyphenated::LENGTH];
                let after_text: &str = match self.after {
                    Some(value) => value.hyphenated().encode_lower(&mut after_buf),
                    None => "",
                };
                let rows=sqlx::query(AssertSqlSafe("SELECT record_id,revision,codec_version,expires_at,CASE WHEN length(payload)<=? THEN payload ELSE NULL END AS payload FROM effect_identity_records WHERE category=? AND owner=? AND record_id>? AND (expires_at IS NULL OR expires_at>?) ORDER BY record_id LIMIT ?"))
                    .bind(max_bytes_sql(self.adapter.policy)?).bind(self.adapter.category.key()).bind(self.owner).bind(after_text).bind(utc_nanos(self.now).map_err(|error|SqlError::Binding(Box::new(error)))?).bind(i64::from(self.limit.get())+1).fetch_all(c).await?;
                let mut records = rows
                    .iter()
                    .map(|row| self.adapter.decode(row, self.buffer))
                    .collect::<Result<Vec<_>, _>>()
                    .map_err(|error| SqlError::Binding(Box::new(error)))?;
                let next = if records.len() > usize::from(self.limit.get()) {
                    records.pop();
                    records.last().map(|r| r.id)
                } else {
                    None
                };
                Ok(RecordPage { records, next })
            }
        }
        if limit.get() > self.policy.page_limit.get() {
            return Err(RecordError::Bound);
        }
        let buffer = self.reserve_buffer()?;
        sql! {
            connection_operation; kernel: self.backend.kernel, operation: Page {
                adapter: self,
                owner,
                after,
                limit,
                now,
                buffer: buffer.as_ref(),
            },
        }
        .await
        .map_err(record_sql_error)
    }
    /// Decode native SQL cells and validate both codec version and policy bound.
    #[expect(
        clippy::result_large_err,
        reason = "retains owned SQL diagnostics without an extra heap allocation"
    )]
    fn decode(
        &self,
        row: &sqlx::TursoRow,
        buffer: Option<&RecordBuffer>,
    ) -> Result<Record<A>, RecordError> {
        let id: &str = row.try_get(0usize).map_err(|_| RecordError::Corrupt)?;
        let revision: &str = row.try_get(1usize).map_err(|_| RecordError::Corrupt)?;
        let version: i64 = row.try_get(2usize).map_err(|_| RecordError::Corrupt)?;
        let expires_at: Option<i64> = row.try_get(3usize).map_err(|_| RecordError::Corrupt)?;
        let payload: &[u8] = row.try_get(4usize).map_err(|_| RecordError::Corrupt)?;
        let version = u16::try_from(version)
            .ok()
            .and_then(NonZeroU16::new)
            .ok_or(RecordError::Corrupt)?;
        Ok(Record {
            id: Uuid::parse_str(id).map_err(|_| RecordError::Corrupt)?,
            revision: Uuid::parse_str(revision).map_err(|_| RecordError::Corrupt)?,
            expires_at: expires_at
                .map(|value| OffsetDateTime::from_unix_timestamp_nanos(i128::from(value)))
                .transpose()
                .map_err(|_| RecordError::Corrupt)?,
            value: prepared::decode(
                &*self.codec,
                self.prepared_codec(),
                self.policy,
                version,
                payload,
                buffer,
            )?,
        })
    }
    /// Exact upfront recipe, work, cleanup, and detached-cancellation demand for [`Self::find_effect`].
    ///
    /// # Errors
    /// Returns a layout or arithmetic error if the demand cannot be represented.
    pub fn find_effect_frame_demand<R, Owner, Now>() -> Result<IdentityOperationDemand, MemoryError>
    where
        R: Send + Sync + 'static,
        Owner: Fn(&R) -> String + Send + Sync + 'static,
        Now: Fn(&R) -> OffsetDateTime + Send + Sync + 'static,
    {
        let factory = build_find_effect_factory::<A, C, R, Owner, Now>(None);
        uninterruptible_context_future_demand(&factory, 0, Layout::new::<()>())
    }

    /// Exact upfront recipe, work, cleanup, and detached-cancellation demand for [`Self::create_once`].
    ///
    /// # Errors
    /// Returns a layout or arithmetic error if the demand cannot be represented.
    pub fn create_once_frame_demand<R>() -> Result<IdentityOperationDemand, MemoryError>
    where
        R: Send + Sync + 'static,
    {
        let factory = build_create_once_factory::<A, C, R>(None);
        uninterruptible_context_future_demand(&factory, 0, Layout::new::<()>())
    }

    /// Combined upfront demand envelope covering both [`Self::find_effect`] and [`Self::create_once`].
    ///
    /// # Errors
    /// Returns a layout or arithmetic error if the demand cannot be represented.
    pub fn frame_demand<R, Owner, Now>() -> Result<IdentityOperationDemand, MemoryError>
    where
        R: Send + Sync + 'static,
        Owner: Fn(&R) -> String + Send + Sync + 'static,
        Now: Fn(&R) -> OffsetDateTime + Send + Sync + 'static,
    {
        Self::find_effect_frame_demand::<R, Owner, Now>()?
            .union(Self::create_once_frame_demand::<R>()?)
    }

    /// Lazy reusable read selects owner/clock from R on each run; no runtime is created.
    pub fn find_effect<R, Owner, Now>(
        &self,
        storage: &EffectConstruction<R, RecordError>,
        id: Uuid,
        owner: Owner,
        now: Now,
    ) -> Effect<Option<Record<A>>, RecordError, R>
    where
        R: Send + Sync + 'static,
        Owner: Fn(&R) -> String + Send + Sync + 'static,
        Now: Fn(&R) -> OffsetDateTime + Send + Sync + 'static,
    {
        let factory = build_find_effect_factory(Some((self.clone(), id, owner, now)));
        effect_uninterruptible! {
            storage: storage,
            program: effect_future! {
                exit_with_context;
                storage: storage,
                body: factory,
            },
        }
    }
    /// Move one write payload into its Effect. Re-execution follows core one-shot
    /// semantics instead of cloning secrets; terminal native settlement is shielded.
    pub fn create_once<R: Send + Sync + 'static>(
        &self,
        storage: &EffectConstruction<R, RecordError>,
        owner: String,
        id: Uuid,
        expires_at: Option<OffsetDateTime>,
        value: A,
    ) -> Effect<Uuid, RecordError, R> {
        let factory = build_create_once_factory(Some((
            self.clone(),
            id,
            expires_at,
            MetadataLock::new(Some((owner, value))),
        )));
        effect_uninterruptible! {
            storage: storage,
            program: effect_future! {
                exit_with_context;
                storage: storage,
                body: factory,
            },
        }
    }
}

/// Shared contextual future factory for [`SqlRecordAdapter::find_effect`] and
/// [`SqlRecordAdapter::find_effect_frame_demand`].
fn build_find_effect_factory<A, C, R, Owner, Now>(
    state: Option<(SqlRecordAdapter<A, C>, Uuid, Owner, Now)>,
) -> impl ContextFutureFactory<Option<Record<A>>, RecordError, R>
where
    A: Send + 'static,
    C: RecordCodec<A>,
    R: Send + Sync + 'static,
    Owner: Fn(&R) -> String + Send + Sync + 'static,
    Now: Fn(&R) -> OffsetDateTime + Send + Sync + 'static,
{
    move |env: Arc<R>, _: NativeContext| {
        let prepared = state
            .as_ref()
            .map(|(adapter, id, owner, now)| (adapter.clone(), *id, owner(&env), now(&env)));
        async move {
            let Some((adapter, id, owner, now)) = prepared else {
                return effect::Exit::Die(effect::Defect::from(
                    effect::LibraryDefect::FutureFactoryConsumed,
                ));
            };
            match adapter.find(&owner, id, now).await {
                Ok(value) => effect::Exit::Success(value),
                Err(error) => error.into_exit(),
            }
        }
    }
}

/// One-shot record creation payload captured by [`build_create_once_factory`].
type CreateOnceState<A, C> = (
    SqlRecordAdapter<A, C>,
    Uuid,
    Option<OffsetDateTime>,
    MetadataLock<Option<(String, A)>>,
);

/// Shared contextual future factory for [`SqlRecordAdapter::create_once`] and
/// [`SqlRecordAdapter::create_once_frame_demand`].
fn build_create_once_factory<A, C, R>(
    state: Option<CreateOnceState<A, C>>,
) -> impl ContextFutureFactory<Uuid, RecordError, R>
where
    A: Send + 'static,
    C: RecordCodec<A>,
    R: Send + Sync + 'static,
{
    move |_: Arc<R>, _: NativeContext| {
        let prepared = state.as_ref().map(|(adapter, id, expires_at, pending)| {
            (
                adapter.clone(),
                *id,
                *expires_at,
                pending.with(Option::take),
            )
        });
        async move {
            let Some((adapter, id, expires_at, candidate)) = prepared else {
                return effect::Exit::Die(effect::Defect::from(
                    effect::LibraryDefect::FutureFactoryConsumed,
                ));
            };
            match candidate {
                Some((owner, value)) => match adapter.create(&owner, id, expires_at, value).await {
                    Ok(revision) => effect::Exit::Success(revision),
                    Err(error) => error.into_exit(),
                },
                None => effect::Exit::Die(effect::Defect::from(
                    effect::LibraryDefect::FutureFactoryConsumed,
                )),
            }
        }
    }
}

/// Restore an invocation-local typed rejection after kernel rollback; provider
/// failures retain the whole SQL primary/cleanup/uncertainty tree.
fn record_sql_error(error: SqlError) -> RecordError {
    match error {
        SqlError::Binding(error) => match error.downcast::<RecordError>() {
            Ok(error) => *error,
            Err(error) => RecordError::Sql(SqlError::Binding(error)),
        },
        error @ (SqlError::Configuration(_)
        | SqlError::Identifier(_)
        | SqlError::Provider(_)
        | SqlError::RowAbsent
        | SqlError::Decode(_)
        | SqlError::Memory(_)
        | SqlError::RowLimit { .. }
        | SqlError::PreparedStatement(_)
        | SqlError::PreparedRow(_)
        | SqlError::InactiveSession
        | SqlError::CommitOutcomeUnknown(_)
        | SqlError::Cleanup { .. }
        | SqlError::Migration { .. }
        | SqlError::MaintenanceRequired
        | SqlError::ReplicaNotAuthoritative
        | SqlError::NativeInvocation(_)
        | SqlError::Consumed) => RecordError::Sql(error),
    }
}

/// Typed independently acknowledged audit event; it is not an implicit account transaction.
pub struct AuditEntry<A> {
    /// Monotonic database sequence used as an exclusive incremental cursor.
    pub sequence: i64,
    /// Unique caller event ID, supporting inspection after acknowledgment uncertainty.
    pub event_id: Uuid,
    /// Validated application-selected audit payload.
    pub value: A,
}
/// A finite audit page owns values and retains no native connection/transaction.
pub struct AuditPage<A> {
    /// Ascending sequence records, bounded by the selected policy.
    pub entries: Vec<AuditEntry<A>>,
    /// Exclusive sequence boundary if another record existed at query time.
    pub next: Option<i64>,
}
/// SQL-backed append/read audit capability using an explicit private payload codec.
pub struct SqlAuditAdapter<A, C> {
    /// Selected authoritative account backend.
    backend: SqlxIdentityStore,
    /// Application-owned codec retained once; no untyped event interpretation.
    codec: Arc<C>,
    /// Optional selected physical record-memory owner and concrete codec callbacks.
    prepared: Option<PreparedCodec<A, C>>,
    /// Explicit encoded byte/page bounds.
    policy: RecordPolicy,
    /// Payload type remains static without retained active values.
    value: PhantomData<fn() -> A>,
}
impl<A, C> Clone for SqlAuditAdapter<A, C> {
    /// Share provider/codec configuration without requiring event payload Clone.
    fn clone(&self) -> Self {
        Self {
            backend: self.backend.clone(),
            codec: self.codec.clone(),
            prepared: self.prepared.clone(),
            policy: self.policy,
            value: PhantomData,
        }
    }
}
impl<A: Send + 'static, C: RecordCodec<A>> SqlAuditAdapter<A, C> {
    /// Select an inert SQL audit backend; no automatic account/audit coupling is claimed.
    pub fn new(backend: SqlxIdentityStore, policy: RecordPolicy, codec: C) -> Self {
        Self {
            backend,
            codec: Arc::new(codec),
            prepared: None,
            policy,
            value: PhantomData,
        }
    }
    /// Select preadmitted record bytes for every read and write on this adapter.
    ///
    /// Exhaustion uses the existing record bound failure before codec invocation.
    ///
    /// # Errors
    /// Returns a memory error if this adapter's `max_bytes` policy exceeds `memory`'s buffer size.
    pub fn with_prepared_memory(
        mut self,
        memory: Arc<PreparedRecordMemory>,
    ) -> Result<Self, MemoryError>
    where
        C: PreparedRecordCodec<A>,
    {
        self.prepared = Some(PreparedCodec::new(memory, self.policy)?);
        Ok(self)
    }
    /// Borrow the optional codec callbacks and pool selected for this adapter.
    const fn prepared_codec(&self) -> Option<&PreparedCodec<A, C>> {
        self.prepared.as_ref()
    }
    #[expect(
        clippy::result_large_err,
        reason = "preserves the established typed record ABI"
    )]
    /// Reserve audit record staging before codec or SQL work, preserving typed bound refusal.
    fn reserve_buffer(&self) -> Result<Option<RecordBuffer>, RecordError> {
        prepared::reserve(self.prepared_codec()).map_err(|_| RecordError::Bound)
    }
    /// Reject a selected handle from another storage definition.
    #[must_use]
    pub fn belongs_to(&self, configuration: &crate::capabilities::StorageConfiguration) -> bool {
        Arc::ptr_eq(&self.backend.identity, &configuration.identity)
    }
    /// Append exactly one moved event and return its acknowledged sequence.
    ///
    /// Lost acknowledgment is inspected by event ID instead of blindly retried.
    ///
    /// # Errors
    /// Returns a record error if buffer admission, encoding, or SQL insertion fails.
    #[expect(
        clippy::result_large_err,
        reason = "retains owned SQL diagnostics without an extra heap allocation"
    )]
    pub async fn append(&self, owner: &str, event_id: Uuid, value: A) -> Result<i64, RecordError> {
        /// Borrow owner while moving one encoded event under kernel settlement.
        struct Append<'a> {
            /// Selected administrative owner namespace, not authority by itself.
            owner: &'a str,
            /// Caller-generated inspection/idempotency identity.
            event_id: Uuid,
            /// Stable private codec version.
            version: u16,
            /// Encoded moved event bytes, bounded before native execution.
            payload: PayloadBinding<'a>,
        }
        impl NativeOperation<i64> for Append<'_> {
            /// Native INSERT RETURNING acknowledges this event's actual sequence.
            async fn run<'a>(self, c: &'a mut sqlx::TursoConnection) -> Result<i64, SqlError>
            where
                Self: 'a,
            {
                let mut event_buf = [0u8; uuid::fmt::Hyphenated::LENGTH];
                let event_text: &str = self.event_id.hyphenated().encode_lower(&mut event_buf);
                let row=self.payload.bind(sqlx::query(AssertSqlSafe("INSERT INTO effect_identity_audit(owner,event_id,codec_version,payload) VALUES(?,?,?,?) RETURNING sequence"))
                    .bind(self.owner).bind(event_text).bind(i64::from(self.version))).fetch_one(c).await?;
                row.try_get(0usize).map_err(Into::into)
            }
        }
        let RecordWriteAdmission {
            buffer,
            transaction,
        } = RecordWriteAdmission::reserve(&self.backend, self.reserve_buffer()?)?;
        let mut payload = prepared::encode(
            &*self.codec,
            self.prepared_codec(),
            self.policy,
            &value,
            buffer,
        )?;
        let operation = Append {
            owner,
            event_id,
            version: self.codec.version().get(),
            payload: payload.binding(),
        };
        let result = match transaction {
            Some(transaction) => {
                sql! { run_transaction_operation; reservation: transaction, operation: operation, }
                    .await
            }
            None => {
                sql! { transaction_operation; kernel: self.backend.kernel, operation: operation, }
                    .await
            }
        };
        result.map_err(Into::into)
    }
    /// Incrementally read a finite page for application authority checks before each
    /// emitted record. This store method alone does not establish operator permission.
    ///
    /// # Errors
    /// Returns a record error if bounds, buffer admission, decoding, or SQL fails.
    #[expect(
        clippy::result_large_err,
        reason = "retains owned SQL diagnostics without an extra heap allocation"
    )]
    pub async fn page(
        &self,
        owner: &str,
        after: Option<i64>,
        limit: NonZeroU16,
    ) -> Result<AuditPage<A>, RecordError> {
        /// Borrow the owner/codec while the native kernel owns one finite query.
        struct Read<'a, A, C> {
            /// Selected typed audit adapter.
            adapter: &'a SqlAuditAdapter<A, C>,
            /// Selected owner partition, validated by the authorization workflow.
            owner: &'a str,
            /// Exclusive prior sequence; zero is the schema AUTOINCREMENT start boundary.
            after: i64,
            /// Explicit finite query limit with one continuation lookahead.
            limit: u16,
            /// Optional preadmitted private record lease retained through this operation.
            buffer: Option<&'a RecordBuffer>,
        }
        impl<A: Send + 'static, C: RecordCodec<A>> NativeOperation<AuditPage<A>> for Read<'_, A, C> {
            /// Consume native cells under the lease; no native row escapes into Effect.
            #[expect(
                clippy::result_large_err,
                reason = "retains owned SQL diagnostics without an extra heap allocation"
            )]
            async fn run<'a>(
                self,
                c: &'a mut sqlx::TursoConnection,
            ) -> Result<AuditPage<A>, SqlError>
            where
                Self: 'a,
            {
                let rows=sqlx::query(AssertSqlSafe("SELECT sequence,event_id,codec_version,CASE WHEN length(payload)<=? THEN payload ELSE NULL END AS payload FROM effect_identity_audit WHERE owner=? AND sequence>? ORDER BY sequence LIMIT ?"))
                    .bind(max_bytes_sql(self.adapter.policy)?).bind(self.owner).bind(self.after).bind(i64::from(self.limit)+1).fetch_all(c).await?;
                let mut entries = Vec::with_capacity(rows.len());
                for row in rows {
                    let sequence: i64 = row.try_get(0usize)?;
                    let event_id: &str = row.try_get(1usize)?;
                    let version: i64 = row.try_get(2usize)?;
                    let payload: &[u8] = row.try_get(3usize)?;
                    let decode = || -> Result<AuditEntry<A>, RecordError> {
                        let version = u16::try_from(version)
                            .ok()
                            .and_then(NonZeroU16::new)
                            .ok_or(RecordError::Corrupt)?;
                        Ok(AuditEntry {
                            sequence,
                            event_id: Uuid::parse_str(event_id)
                                .map_err(|_| RecordError::Corrupt)?,
                            value: prepared::decode(
                                &*self.adapter.codec,
                                self.adapter.prepared_codec(),
                                self.adapter.policy,
                                version,
                                payload,
                                self.buffer,
                            )?,
                        })
                    };
                    entries.push(decode().map_err(|error| SqlError::Binding(Box::new(error)))?);
                }
                let next = if entries.len() > usize::from(self.limit) {
                    entries.pop();
                    entries.last().map(|entry| entry.sequence)
                } else {
                    None
                };
                Ok(AuditPage { entries, next })
            }
        }
        if limit.get() > self.policy.page_limit.get() || after.is_some_and(|v| v < 0) {
            return Err(RecordError::Bound);
        }
        let buffer = self.reserve_buffer()?;
        sql! {
            connection_operation; kernel: self.backend.kernel, operation: Read {
                adapter: self,
                owner,
                after: after.unwrap_or(0),
                limit: limit.get(),
                buffer: buffer.as_ref(),
            },
        }
        .await
        .map_err(record_sql_error)
    }
}
