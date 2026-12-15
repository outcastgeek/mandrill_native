//! Lifetime-bound SQLx binding helpers for native Identity operations.
//!
//! Transaction ownership and cleanup remain exclusively in SqlKernel. This helper
//! serializes mutable borrowing of that operation's connection, not database writes
//! across processes. Every collection query supplies its native contract bound.

use super::error::{NativeCommandFailure, ProviderFailure};
use super::schema::{SecurityFailure, SecurityScope, SecurityText};
use effect::memory::MemoryError;
use identity_rs::identity::StoreError;
use sqlx::{Arguments, AssertSqlSafe, Row, TursoArguments, TursoConnection, TursoRow};
use std::sync::{Arc, Mutex as DiagnosticMutex};
use tokio::sync::Mutex;

/// First retained provider and prepared-memory failures for one connection operation.
#[derive(Default)]
struct Failures {
    /// First original native provider failure retained for outer error restoration.
    provider: Option<ProviderFailure>,
    /// First prepared-memory failure retained before native error narrowing.
    memory: Option<MemoryError>,
}

/// Retain the first provider failure in an operation-local failure cell.
fn retain_provider_failure(
    failures: &DiagnosticMutex<Failures>,
    error: sqlx::Error,
) -> ProviderFailure {
    let error = ProviderFailure(Arc::new(error));
    let mut retained = failures
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner);
    if retained.provider.is_none() {
        retained.provider = Some(error.clone());
    }
    drop(retained);
    error
}

/// Project security codec failures into the native store contract while retaining
/// the first complete memory refusal for the outer SQL error channel.
fn record_security_error(
    failures: &DiagnosticMutex<Failures>,
    error: SecurityFailure,
) -> StoreError {
    match error {
        SecurityFailure::Native(error) => error,
        SecurityFailure::Memory(error) => {
            let mut retained = failures
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            retained.memory.get_or_insert(error);
            drop(retained);
            StoreError::BackendUnavailable
        }
    }
}

/// One borrowed connection within a kernel-owned operation; it cannot escape run.
pub(super) struct StoreConnection<'a> {
    /// Borrow serialization makes helper calls share exactly the same native owner.
    connection: Mutex<&'a mut TursoConnection>,
    /// Inline per-operation failure retention; never shared by unrelated calls.
    failures: DiagnosticMutex<Failures>,
    /// Selected security-record lane retained across native encoding or decoding.
    security: SecurityScope,
}
impl<'a> StoreConnection<'a> {
    /// Borrow an existing kernel owner; this acquires no pool lease or transaction.
    pub(super) fn new(connection: &'a mut TursoConnection, security: SecurityScope) -> Self {
        Self {
            connection: Mutex::new(connection),
            failures: DiagnosticMutex::new(Failures::default()),
            security,
        }
    }

    /// Rejoin a narrowed command rejection with this operation's original source.
    pub(crate) fn command_error(&self, category: StoreError) -> effect_sql::SqlError {
        let (memory, provider) = {
            let mut retained = self
                .failures
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            (retained.memory.take(), retained.provider.take())
        };
        if let Some(error) = memory {
            return effect_sql::SqlError::Memory(error);
        }
        effect_sql::SqlError::Binding(Box::new(NativeCommandFailure { category, provider }))
    }

    /// Encode through this operation's selected security lane and retain narrow-error context.
    pub(super) fn encode_security<T: serde::Serialize + ?Sized>(
        &self,
        value: &T,
    ) -> Result<SecurityText, StoreError> {
        self.security
            .encode(value)
            .map_err(|error| record_security_error(&self.failures, error))
    }
    /// Execute bound trusted schema SQL and preserve acknowledged affected rows.
    pub(crate) async fn execute(
        &self,
        text: &'static str,
        values: impl StoreParams + Send,
    ) -> Result<u64, ProviderFailure> {
        let arguments = values
            .arguments()
            .map_err(|error| retain_provider_failure(&self.failures, error))?;
        let mut owner = self.connection.lock().await;
        sqlx::query_with(AssertSqlSafe(text), arguments)
            .execute(&mut **owner)
            .await
            .map(|result| result.rows_affected())
            .map_err(|error| retain_provider_failure(&self.failures, error))
    }
    /// Read native rows bounded by each statement's SQL limit/unique key. No cell
    /// conversion or security-payload copying is used to satisfy reusable bounds.
    pub(crate) async fn query<'c>(
        &'c self,
        text: &'static str,
        values: impl StoreParams + Send,
    ) -> Result<StoreRows<'c>, ProviderFailure> {
        let arguments = values
            .arguments()
            .map_err(|error| retain_provider_failure(&self.failures, error))?;
        let mut owner = self.connection.lock().await;
        let rows = sqlx::query_with(AssertSqlSafe(text), arguments)
            .fetch_all(&mut **owner)
            .await
            .map_err(|error| retain_provider_failure(&self.failures, error))?;
        drop(owner);
        Ok(StoreRows {
            rows: rows.into_iter(),
            security: &self.security,
            failures: &self.failures,
        })
    }
}

/// Finite native result owner; rows are moved out one at a time without Clone.
pub(super) struct StoreRows<'c> {
    /// `SQLx` has already settled statement execution before releasing its borrow.
    rows: std::vec::IntoIter<TursoRow>,
    /// Selected security-record lane borrowed from the active connection operation.
    security: &'c SecurityScope,
    /// Inline operation-private failure cell borrowed from the active connection operation.
    failures: &'c DiagnosticMutex<Failures>,
}
impl StoreRows<'_> {
    /// Return the number of native rows not yet moved from this finite result owner.
    pub(super) fn remaining(&self) -> usize {
        self.rows.len()
    }

    /// Move the next native row synchronously. Provider failures occurred at query execution;
    /// decoding failures are preserved by each native persistence decoder.
    pub(crate) fn next(&mut self) -> Option<TursoRow> {
        self.rows.next()
    }

    /// Borrow one text column and decode its versioned security envelope.
    /// Invalid native columns become corruption; prepared failures retain diagnostics.
    pub(super) fn decode_security<T: serde::de::DeserializeOwned>(
        &self,
        row: &TursoRow,
        column: usize,
    ) -> Result<T, StoreError> {
        let payload = row
            .try_get::<&str, _>(column)
            .map_err(|_| StoreError::CorruptStoredData)?;
        self.security
            .decode(payload)
            .map_err(|error| record_security_error(self.failures, error))
    }
}

/// Prefix for synthetic protected-account username rows in `effect_identity_users`.
const PROTECTED_USER_NAME_PREFIX: &[u8] = b"protected:";

/// Stack-formatted lowercase hyphenated UUID text for zero-allocation SQL text binds.
#[derive(Clone, Copy)]
pub(super) struct UuidText {
    /// Hyphenated lowercase ASCII bytes of one UUID.
    bytes: [u8; uuid::fmt::Hyphenated::LENGTH],
}

impl UuidText {
    /// Format one UUID as lowercase hyphenated text without heap allocation.
    pub(super) fn from_uuid(uuid: uuid::Uuid) -> Self {
        let mut bytes = [0u8; uuid::fmt::Hyphenated::LENGTH];
        uuid.hyphenated().encode_lower(&mut bytes);
        Self { bytes }
    }

    /// Borrow the formatted UUID text with checked UTF-8 conversion.
    pub(super) const fn try_as_str(&self) -> Result<&str, std::str::Utf8Error> {
        std::str::from_utf8(&self.bytes)
    }
}

/// Optional UUID cursor that binds `""` when absent without heap allocation.
#[derive(Clone, Copy)]
pub(super) struct CursorUuidText(
    #[doc = "Present exclusive UUID cursor or empty-string lower bound."] Option<UuidText>,
);

impl CursorUuidText {
    /// Wrap an optional UUID into a stack-formatted exclusive cursor parameter.
    pub(super) fn from_option(uuid: Option<uuid::Uuid>) -> Self {
        Self(uuid.map(UuidText::from_uuid))
    }
}

/// Stack-formatted `"protected:<uuid>"` text for zero-allocation SQL text binds.
#[derive(Clone, Copy)]
pub(super) struct ProtectedUserName {
    /// `"protected:"` followed by lowercase hyphenated UUID ASCII bytes.
    bytes: [u8; PROTECTED_USER_NAME_PREFIX.len() + uuid::fmt::Hyphenated::LENGTH],
}

impl ProtectedUserName {
    /// Format `"protected:<uuid>"` on the stack without heap allocation.
    pub(super) fn from_uuid(uuid: uuid::Uuid) -> Self {
        let mut bytes = [0u8; PROTECTED_USER_NAME_PREFIX.len() + uuid::fmt::Hyphenated::LENGTH];
        let (prefix, rest) = bytes.split_at_mut(PROTECTED_USER_NAME_PREFIX.len());
        prefix.copy_from_slice(PROTECTED_USER_NAME_PREFIX);
        uuid.hyphenated().encode_lower(rest);
        Self { bytes }
    }
}

/// Move or encode one native binding into `SQLx`'s owned argument representation.
pub(super) trait StoreValue {
    /// Encode once; `SQLx`'s driver owns any unavoidable borrowed-byte conversion.
    fn append(self, arguments: &mut TursoArguments) -> Result<(), sqlx::Error>;
}
/// Encode the ordered tuple accepted by schema-local native commands.
pub(super) trait StoreParams {
    /// Build the `SQLx` buffer without a blanket Clone or untyped value conversion.
    fn arguments(self) -> Result<TursoArguments, sqlx::Error>;
}
impl StoreParams for () {
    /// Empty commands bind no values.
    fn arguments(self) -> Result<TursoArguments, sqlx::Error> {
        Ok(TursoArguments::default())
    }
}

/// Generate concrete `SQLx` encoding implementations; the native argument buffer
/// performs necessary ownership conversion for borrowed text/blob bindings.
macro_rules! store_value {
    ($($value:ty),+ $(,)?) => { $(impl StoreValue for $value {
        /// Delegate the concrete native representation to `SQLx`'s encoder.
        fn append(self, arguments: &mut TursoArguments) -> Result<(), sqlx::Error> {
            arguments.add(self).map_err(sqlx::Error::Encode)
        }
    })+ };
}
store_value!(
    String,
    Option<String>,
    i64,
    i32,
    u32,
    bool,
    Vec<u8>,
    &str,
    Option<&str>,
    &[u8]
);

impl StoreValue for UuidText {
    /// Bind the stack-formatted UUID text directly into `SQLx`'s argument buffer.
    fn append(self, arguments: &mut TursoArguments) -> Result<(), sqlx::Error> {
        self.try_as_str()
            .map_err(|error| sqlx::Error::Encode(Box::new(error)))?
            .append(arguments)
    }
}

impl StoreValue for CursorUuidText {
    /// Bind the formatted cursor UUID or empty lower bound directly into `SQLx`'s argument buffer.
    fn append(self, arguments: &mut TursoArguments) -> Result<(), sqlx::Error> {
        match self.0 {
            Some(uuid) => uuid.append(arguments),
            None => "".append(arguments),
        }
    }
}

impl StoreValue for ProtectedUserName {
    /// Bind the stack-formatted `"protected:<uuid>"` text directly into `SQLx`'s argument buffer.
    fn append(self, arguments: &mut TursoArguments) -> Result<(), sqlx::Error> {
        std::str::from_utf8(&self.bytes)
            .map_err(|error| sqlx::Error::Encode(Box::new(error)))?
            .append(arguments)
    }
}

impl StoreValue for SecurityText {
    /// Move or borrow encoded security text into the native SQL argument representation.
    fn append(self, arguments: &mut TursoArguments) -> Result<(), sqlx::Error> {
        match self {
            Self::Ordinary(text) => text.append(arguments),
            Self::Prepared(buffer) => buffer
                .text()
                .map_err(|error| sqlx::Error::Encode(Box::new(error)))?
                .append(arguments),
        }
    }
}

/// Tuple arities follow only the native store statements, retaining bind order.
macro_rules! store_params {
    ($($name:ident),+) => {
        impl<$($name: StoreValue),+> StoreParams for ($($name,)+) {
            /// Move each field into the buffer in native placeholder order.
            #[allow(non_snake_case)]
            fn arguments(self) -> Result<TursoArguments, sqlx::Error> {
                let ($($name,)+) = self;
                let mut arguments = TursoArguments::default();
                $($name.append(&mut arguments)?;)+
                Ok(arguments)
            }
        }
    };
}
store_params!(A);
store_params!(A, B);
store_params!(A, B, C);
store_params!(A, B, C, D);
store_params!(A, B, C, D, E);
store_params!(A, B, C, D, E, F);
