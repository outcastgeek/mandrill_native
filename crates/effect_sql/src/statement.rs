//! Inert SQL descriptions separate caller-reviewed syntax from bound values.

use crate::SqlError;
use crate::sql;
use effect::memory::{AdmissionBundle, MemoryError};
use sqlx::{Arguments, Encode, Turso, TursoArguments, Type, Value};
use std::collections::HashSet;

/// Validated identifier path; each component is quoted with `SQLite`/Turso double quotes.
#[derive(Clone, Debug, PartialEq, Eq)]
#[must_use]
pub struct Identifier {
    /// Quoted immutable syntax, never an application value.
    quoted: String,
}
impl Identifier {
    /// Validate and quote a schema/table/column path. Quotes are escaped, NUL/empty parts rejected.
    #[expect(
        clippy::result_large_err,
        reason = "retains the owned SQL error representation without an extra heap allocation"
    )]
    ///
    /// # Errors
    /// Returns an identifier error for NUL or empty path components, or a memory error if quoting cannot be reserved.
    pub fn new(value: impl AsRef<str>) -> Result<Self, SqlError> {
        let value = value.as_ref();
        validate_identifier(value)?;
        let size = quoted_identifier_len(value)?;
        let mut quoted = String::new();
        quoted
            .try_reserve_exact(size)
            .map_err(|_| SqlError::Memory(MemoryError::CollectionReservationFailed))?;
        write_quoted_identifier(&mut quoted, value);
        Ok(Self { quoted })
    }
    /// Borrow the quoted SQL representation for trusted syntax assembly.
    #[must_use]
    pub fn quoted(&self) -> &str {
        &self.quoted
    }
}

/// Explicit caller-reviewed SQL syntax. Dynamic text is trusted by the caller, never escaped as data.
#[derive(Clone, Debug)]
#[must_use]
pub struct TrustedSql(pub(crate) String);
impl TrustedSql {
    /// Validate text for NUL; SQL correctness is still the native provider's responsibility.
    #[expect(
        clippy::result_large_err,
        reason = "retains the owned SQL error representation without an extra heap allocation"
    )]
    ///
    /// # Errors
    /// Returns a configuration error if the text contains NUL.
    pub fn new(text: impl Into<String>) -> Result<Self, SqlError> {
        let text = text.into();
        if text.contains('\0') {
            return Err(SqlError::Configuration("SQL text contains NUL".into()));
        }
        Ok(Self(text))
    }
}

/// Owned compiled statement. Values move once into `SQLx`; no Clone bound or payload copy is imposed.
#[must_use]
pub struct SqlStatement {
    /// Provider SQL, kept out of public Debug and telemetry.
    pub(crate) text: String,
    /// Ordered typed native bindings, owned by this execution.
    pub(crate) arguments: TursoArguments,
    /// Prepared source and admission owners that must survive native execution.
    pub(crate) retention: StatementRetention,
}

/// Admission held for a prepared statement's materialized execution lifetime.
pub type MaterializationCharge = AdmissionBundle<'static, 1>;

#[derive(Default)]
/// Owners that must survive SQL and argument extraction through native execution.
pub struct StatementRetention {
    /// Originating prepared statement retained through materialized execution.
    pub(crate) prepared_source: Option<crate::PreparedSqlStatement>,
    /// Materialization admissions retained when composing executable fragments.
    charges: MaterializationCharges,
}

#[derive(Default)]
/// Keep the first charge inline and retain additional charges when composing fragments.
struct MaterializationCharges {
    /// First materialization charge stored inline without a vector allocation.
    first: Option<MaterializationCharge>,
    /// Additional materialization charges retained after fragment composition.
    rest: Vec<MaterializationCharge>,
}

impl MaterializationCharges {
    /// Move fragment charges into this owner, reserving extra vector capacity before transfer.
    fn append(&mut self, other: &mut Self) -> Result<(), MemoryError> {
        if self.first.is_none() {
            *self = std::mem::take(other);
            return Ok(());
        }
        let additional = other
            .rest
            .len()
            .checked_add(usize::from(other.first.is_some()))
            .ok_or(MemoryError::ArithmeticOverflow)?;
        self.rest
            .try_reserve(additional)
            .map_err(|_| MemoryError::CollectionReservationFailed)?;
        if let Some(first) = other.first.take() {
            self.rest.push(first);
        }
        self.rest.append(&mut other.rest);
        Ok(())
    }
}

impl SqlStatement {
    /// Build an executable statement while retaining its originating prepared source and charge.
    pub(crate) const fn materialized(
        text: String,
        arguments: TursoArguments,
        charge: Option<MaterializationCharge>,
    ) -> Self {
        Self {
            text,
            arguments,
            retention: StatementRetention {
                prepared_source: None,
                charges: MaterializationCharges {
                    first: charge,
                    rest: Vec::new(),
                },
            },
        }
    }

    /// Start an inert statement builder. Descriptions are assembled within an execution for moved payloads.
    pub fn builder() -> StatementBuilder {
        StatementBuilder {
            text: String::new(),
            arguments: TursoArguments::default(),
            failure: None,
            charges: MaterializationCharges::default(),
        }
    }
    /// Construct a parameter-free caller-reviewed native statement.
    #[expect(
        clippy::result_large_err,
        reason = "retains the owned SQL error representation without an extra heap allocation"
    )]
    ///
    /// # Errors
    /// Returns the first builder error, including NUL-containing or blank SQL text and allocation refusal.
    pub fn trusted(text: impl Into<String>) -> Result<Self, SqlError> {
        Self::builder().text(text).finish()
    }
    /// Borrow native SQL only for explicit checked/native interoperation; never log it by default.
    #[must_use]
    pub fn sql(&self) -> &str {
        &self.text
    }
    /// Explicitly transfer copied parts for direct `SQLx` use. Effect-sql's
    /// prepared-source lease and materialization charges are released here.
    #[must_use]
    pub fn into_parts(self) -> (String, TursoArguments) {
        (self.text, self.arguments)
    }
    /// Move SQL, bindings, and all backing owners together into the execution boundary.
    pub(crate) fn into_retained_parts(self) -> (String, TursoArguments, StatementRetention) {
        (self.text, self.arguments, self.retention)
    }
}

/// Ordered builder carrying its first validation error without panicking in macro expansion.
#[must_use]
pub struct StatementBuilder {
    /// SQL assembled in declaration order.
    text: String,
    /// Bindings assembled in declaration order.
    arguments: TursoArguments,
    /// First validation failure; subsequent operations retain its precedence.
    failure: Option<SqlError>,
    /// Charges retained with materialized fragments transferred here.
    charges: MaterializationCharges,
}
impl StatementBuilder {
    /// Start an inert statement builder with fallibly pre-sized SQL text and parameter storage.
    #[doc(hidden)]
    pub fn with_capacity(sql_bytes: usize, params: usize) -> Self {
        let mut text = String::new();
        let mut arguments = TursoArguments::default();
        let mut failure = None;
        if sql_bytes != 0 && text.try_reserve_exact(sql_bytes).is_err() {
            failure = Some(SqlError::Memory(MemoryError::CollectionReservationFailed));
        } else if params != 0 && arguments.try_reserve_exact(params).is_err() {
            text = String::new();
            failure = Some(SqlError::Memory(MemoryError::CollectionReservationFailed));
        }
        Self {
            text,
            arguments,
            failure,
            charges: MaterializationCharges::default(),
        }
    }
    /// Append explicitly trusted borrowed syntax without allocating an intermediate `String`.
    #[doc(hidden)]
    pub fn text_str(mut self, fragment: &str) -> Self {
        if self.failure.is_none() {
            let result = if fragment.contains('\0') {
                Err(SqlError::Configuration("SQL text contains NUL".into()))
            } else {
                append_sql(&mut self.text, &[fragment])
            };
            if let Err(error) = result {
                self.record(error);
            }
        }
        self
    }
    /// Append explicitly trusted syntax; no I/O occurs.
    pub fn text(mut self, text: impl Into<String>) -> Self {
        if self.failure.is_none() {
            let result = match TrustedSql::new(text) {
                Ok(text) if self.text.is_empty() && self.text.capacity() == 0 => {
                    self.text = text.0;
                    Ok(())
                }
                Ok(text) => append_sql(&mut self.text, &[&text.0]),
                Err(error) => Err(error),
            };
            if let Err(error) = result {
                self.record(error);
            }
        }
        self
    }
    /// Append a quoted identifier; values must use param instead.
    pub fn identifier(mut self, identifier: impl AsRef<str>) -> Self {
        if self.failure.is_none()
            && let Err(error) = append_quoted_identifier(&mut self.text, identifier.as_ref())
        {
            self.record(error);
        }
        self
    }
    /// Encode one native binding and append an anonymous placeholder preserving insertion order.
    pub fn param<T>(mut self, value: T) -> Self
    where
        T: Type<Turso> + for<'q> Encode<'q, Turso>,
    {
        if self.failure.is_none() {
            let result = match self.arguments.add(value) {
                Ok(()) => append_sql(&mut self.text, &["?"]),
                Err(error) => Err(SqlError::Binding(error)),
            };
            if let Err(error) = result {
                self.record(error);
            }
        }
        self
    }
    /// Append an already owned fragment, moving its bindings without cloning cells.
    #[expect(
        clippy::result_large_err,
        reason = "retains the first owned SQL error without boxing"
    )]
    pub fn fragment(mut self, mut fragment: SqlStatement) -> Self {
        if self.failure.is_none() {
            let result = (|| {
                let empty_text = self.text.is_empty() && self.text.capacity() == 0;
                if !empty_text {
                    self.text
                        .try_reserve(fragment.text.len())
                        .map_err(|_| SqlError::Memory(MemoryError::CollectionReservationFailed))?;
                }

                let has_fragment_arguments = fragment.arguments.len() != 0;
                let empty_arguments = self.arguments.len() == 0;
                if has_fragment_arguments && !empty_arguments {
                    self.arguments
                        .try_reserve_exact(fragment.arguments.len())
                        .map_err(|_| SqlError::Memory(MemoryError::CollectionReservationFailed))?;
                }
                self.charges
                    .append(&mut fragment.retention.charges)
                    .map_err(SqlError::Memory)?;
                if empty_text {
                    self.text = std::mem::take(&mut fragment.text);
                } else {
                    self.text.push_str(&fragment.text);
                }
                if has_fragment_arguments {
                    if empty_arguments {
                        self.arguments = std::mem::take(&mut fragment.arguments);
                    } else {
                        self.arguments
                            .append(std::mem::take(&mut fragment.arguments));
                    }
                }
                Ok(())
            })();
            if let Err(error) = result {
                self.record(error);
            }
        }
        self
    }
    /// Append one typed WHERE predicate; guarded mutation uses its own exactly-one grammar.
    pub fn predicate(self, predicate: SqlPredicate) -> Self {
        self.text_str(" WHERE ").fragment(predicate.0)
    }
    /// Return the checked owned statement, preserving the first configuration error.
    #[expect(
        clippy::result_large_err,
        reason = "retains the owned SQL error representation without an extra heap allocation"
    )]
    ///
    /// # Errors
    /// Returns the first recorded validation, binding, or memory error, or a configuration error for blank SQL.
    pub fn finish(self) -> Result<SqlStatement, SqlError> {
        if let Some(error) = self.failure {
            return Err(error);
        }
        if self.text.trim().is_empty() {
            return Err(SqlError::Configuration("empty SQL statement".into()));
        }
        Ok(SqlStatement {
            text: self.text,
            arguments: self.arguments,
            retention: StatementRetention {
                prepared_source: None,
                charges: self.charges,
            },
        })
    }
    /// Retain deterministic validation precedence without replacing an earlier diagnostic.
    fn record(&mut self, error: SqlError) {
        if self.failure.is_none() {
            self.failure = Some(error);
            drop(std::mem::take(&mut self.text));
            drop(std::mem::take(&mut self.arguments));
            drop(std::mem::take(&mut self.charges));
        }
    }
}

/// Typed predicate; guarded updates cannot accept arbitrary missing WHERE text.
#[must_use]
pub struct SqlPredicate(pub(crate) SqlStatement);
impl SqlPredicate {
    /// Bind equality, emitting IS `NULL` for an explicitly encoded SQL `NULL`.
    #[expect(
        clippy::result_large_err,
        reason = "retains the owned SQL error representation without an extra heap allocation"
    )]
    ///
    /// # Errors
    /// Returns an identifier, native binding encoding, or SQL storage reservation error.
    pub fn equal<T>(column: impl AsRef<str>, value: T) -> Result<Self, SqlError>
    where
        T: Type<Turso> + for<'q> Encode<'q, Turso>,
    {
        let column = column.as_ref();
        validate_identifier(column)?;
        let mut arguments = TursoArguments::default();
        arguments
            .try_reserve_exact(1)
            .map_err(|_| SqlError::Memory(MemoryError::CollectionReservationFailed))?;
        arguments.add(value).map_err(SqlError::Binding)?;
        let null = arguments.values().first().is_some_and(Value::is_null);
        let suffix = if null { " IS NULL" } else { " = ?" };
        let size = quoted_identifier_len(column)?
            .checked_add(suffix.len())
            .ok_or(SqlError::Memory(MemoryError::ArithmeticOverflow))?;
        let mut text = String::new();
        text.try_reserve_exact(size)
            .map_err(|_| SqlError::Memory(MemoryError::CollectionReservationFailed))?;
        write_quoted_identifier(&mut text, column);
        text.push_str(suffix);
        Ok(Self(SqlStatement {
            text,
            arguments: if null {
                TursoArguments::default()
            } else {
                arguments
            },
            retention: StatementRetention::default(),
        }))
    }
    /// Use an explicit trusted predicate fragment whose placeholders already carry bindings.
    pub const fn trusted(statement: SqlStatement) -> Self {
        Self(statement)
    }
    /// Combine predicates while preserving native parameter ordering.
    #[expect(
        clippy::result_large_err,
        reason = "retains the owned SQL error representation without an extra heap allocation"
    )]
    ///
    /// # Errors
    /// Returns a validation or storage reservation error while combining the predicate descriptions.
    pub fn and(self, other: Self) -> Result<Self, SqlError> {
        Ok(Self(sql! {
            text("(");
            fragment(self.0);
            text(") AND (");
            fragment(other.0);
            text(")");
        }?))
    }
}

/// Column count threshold above which `MutationBuilder` promotes duplicate tracking to a `HashSet`.
const INLINE_DEDUP_LIMIT: usize = 32;

/// Checked insert/update collector used by macros; duplicate columns fail before I/O.
#[must_use]
pub struct MutationBuilder {
    /// Validated table or first failure.
    table: Result<Identifier, SqlError>,
    /// Unique quoted assignments preserving declaration order.
    columns: Vec<Identifier>,
    /// Native binding payloads moved in declaration order.
    arguments: TursoArguments,
    /// Optional lookup set allocated only when column count exceeds `INLINE_DEDUP_LIMIT`.
    seen: Option<HashSet<String>>,
}
impl MutationBuilder {
    /// Start a nonexecuting mutation description for one table.
    pub fn new(table: impl AsRef<str>) -> Self {
        Self {
            table: Identifier::new(table),
            columns: Vec::new(),
            arguments: TursoArguments::default(),
            seen: None,
        }
    }
    /// Move one assignment into the description; native encoders retain original value types.
    #[expect(
        clippy::result_large_err,
        reason = "retains the owned SQL error representation without an extra heap allocation"
    )]
    pub fn value<T>(mut self, column: impl AsRef<str>, value: T) -> Self
    where
        T: Type<Turso> + for<'q> Encode<'q, Turso>,
    {
        if self.table.is_err() {
            return self;
        }
        let result = (|| {
            let column = Identifier::new(column)?;
            if let Some(seen) = &mut self.seen {
                if seen.contains(column.quoted()) {
                    return Err(SqlError::Configuration("duplicate mutation column".into()));
                }
                seen.try_reserve(1)
                    .map_err(|_| SqlError::Memory(MemoryError::CollectionReservationFailed))?;
                self.columns
                    .try_reserve(1)
                    .map_err(|_| SqlError::Memory(MemoryError::CollectionReservationFailed))?;
                let key = copy_quoted_key(column.quoted())?;
                self.arguments.add(value).map_err(SqlError::Binding)?;
                seen.insert(key);
            } else {
                if self
                    .columns
                    .iter()
                    .any(|existing| existing.quoted() == column.quoted())
                {
                    return Err(SqlError::Configuration("duplicate mutation column".into()));
                }
                self.columns
                    .try_reserve(1)
                    .map_err(|_| SqlError::Memory(MemoryError::CollectionReservationFailed))?;
                if self.columns.len() >= INLINE_DEDUP_LIMIT {
                    let capacity = self
                        .columns
                        .len()
                        .checked_add(1)
                        .ok_or(SqlError::Memory(MemoryError::ArithmeticOverflow))?;
                    let mut seen = HashSet::new();
                    seen.try_reserve(capacity)
                        .map_err(|_| SqlError::Memory(MemoryError::CollectionReservationFailed))?;
                    for existing in &self.columns {
                        seen.insert(copy_quoted_key(existing.quoted())?);
                    }
                    let key = copy_quoted_key(column.quoted())?;
                    self.arguments.add(value).map_err(SqlError::Binding)?;
                    seen.insert(key);
                    self.seen = Some(seen);
                } else {
                    self.arguments.add(value).map_err(SqlError::Binding)?;
                }
            }
            self.columns.push(column);
            Ok(())
        })();
        if let Err(error) = result {
            self.table = Err(error);
            drop(std::mem::take(&mut self.arguments));
            drop(std::mem::take(&mut self.columns));
            drop(self.seen.take());
        }
        self
    }
    /// Finish an INSERT; at least one unique column/value is required.
    #[expect(
        clippy::result_large_err,
        reason = "retains the owned SQL error representation without an extra heap allocation"
    )]
    ///
    /// # Errors
    /// Returns the recorded identifier/binding error, a configuration error for missing values, or a storage reservation error.
    pub fn insert(self) -> Result<SqlStatement, SqlError> {
        let table = self.table?;
        if self.columns.is_empty() {
            return Err(SqlError::Configuration("insert requires values".into()));
        }
        let cols = self.columns.len();
        let sep_count = cols - 1;
        let mut total = "INSERT INTO "
            .len()
            .checked_add(table.quoted().len())
            .and_then(|len| len.checked_add(" (".len()))
            .and_then(|len| len.checked_add(") VALUES (?".len()))
            .and_then(|len| len.checked_add(")".len()))
            .and_then(|len| len.checked_add(sep_count.checked_mul(", ".len() + ", ?".len())?))
            .ok_or(SqlError::Memory(MemoryError::ArithmeticOverflow))?;
        for column in &self.columns {
            total = total
                .checked_add(column.quoted().len())
                .ok_or(SqlError::Memory(MemoryError::ArithmeticOverflow))?;
        }
        let mut text = String::new();
        text.try_reserve_exact(total)
            .map_err(|_| SqlError::Memory(MemoryError::CollectionReservationFailed))?;
        text.push_str("INSERT INTO ");
        text.push_str(table.quoted());
        text.push_str(" (");
        for (index, column) in self.columns.iter().enumerate() {
            if index != 0 {
                text.push_str(", ");
            }
            text.push_str(column.quoted());
        }
        text.push_str(") VALUES (?");
        for _ in 1..cols {
            text.push_str(", ?");
        }
        text.push(')');
        Ok(SqlStatement {
            text,
            arguments: self.arguments,
            retention: StatementRetention::default(),
        })
    }
    /// Finish a guarded UPDATE; this API requires one predicate rather than implicit full-table writes.
    #[expect(
        clippy::result_large_err,
        reason = "retains the owned SQL error representation without an extra heap allocation"
    )]
    ///
    /// # Errors
    /// Returns the recorded identifier/binding error, a configuration error for missing assignments, or a storage reservation error.
    pub fn update(mut self, predicate: SqlPredicate) -> Result<SqlStatement, SqlError> {
        let table = self.table?;
        if self.columns.is_empty() {
            return Err(SqlError::Configuration(
                "update requires assignments".into(),
            ));
        }
        let cols = self.columns.len();
        let sep_count = cols - 1;
        let mut total = "UPDATE "
            .len()
            .checked_add(table.quoted().len())
            .and_then(|len| len.checked_add(" SET ".len()))
            .and_then(|len| len.checked_add(cols.checked_mul(" = ?".len())?))
            .and_then(|len| len.checked_add(sep_count.checked_mul(", ".len())?))
            .and_then(|len| len.checked_add(" WHERE ".len()))
            .and_then(|len| len.checked_add(predicate.0.text.len()))
            .ok_or(SqlError::Memory(MemoryError::ArithmeticOverflow))?;
        for column in &self.columns {
            total = total
                .checked_add(column.quoted().len())
                .ok_or(SqlError::Memory(MemoryError::ArithmeticOverflow))?;
        }
        let mut text = String::new();
        text.try_reserve_exact(total)
            .map_err(|_| SqlError::Memory(MemoryError::CollectionReservationFailed))?;
        text.push_str("UPDATE ");
        text.push_str(table.quoted());
        text.push_str(" SET ");
        for (index, column) in self.columns.iter().enumerate() {
            if index != 0 {
                text.push_str(", ");
            }
            text.push_str(column.quoted());
            text.push_str(" = ?");
        }
        text.push_str(" WHERE ");
        text.push_str(&predicate.0.text);
        self.arguments
            .try_reserve_exact(predicate.0.arguments.len())
            .map_err(|_| SqlError::Memory(MemoryError::CollectionReservationFailed))?;
        self.arguments.append(predicate.0.arguments);
        Ok(SqlStatement {
            text,
            arguments: self.arguments,
            retention: StatementRetention {
                prepared_source: None,
                charges: predicate.0.retention.charges,
            },
        })
    }
}

#[expect(
    clippy::result_large_err,
    reason = "retains the original SQL error representation without heap allocation"
)]
fn validate_identifier(value: &str) -> Result<(), SqlError> {
    if value.contains('\0') || value.split('.').any(|part| part.trim().is_empty()) {
        let mut invalid = String::new();
        append_sql(&mut invalid, &[value])?;
        return Err(SqlError::Identifier(invalid));
    }
    Ok(())
}

#[expect(
    clippy::result_large_err,
    reason = "retains the original SQL error representation without heap allocation"
)]
fn quoted_identifier_len(value: &str) -> Result<usize, SqlError> {
    let mut quote_bytes = 2usize;
    for byte in value.bytes() {
        let extra = match byte {
            b'.' => 2,
            b'"' => 1,
            _ => 0,
        };
        quote_bytes = quote_bytes
            .checked_add(extra)
            .ok_or(SqlError::Memory(MemoryError::ArithmeticOverflow))?;
    }
    value
        .len()
        .checked_add(quote_bytes)
        .ok_or(SqlError::Memory(MemoryError::ArithmeticOverflow))
}

fn write_quoted_identifier(quoted: &mut String, value: &str) {
    for (index, part) in value.split('.').enumerate() {
        if index != 0 {
            quoted.push('.');
        }
        quoted.push('"');
        for character in part.chars() {
            if character == '"' {
                quoted.push('"');
            }
            quoted.push(character);
        }
        quoted.push('"');
    }
}

#[expect(
    clippy::result_large_err,
    reason = "retains the original SQL error representation without heap allocation"
)]
fn append_quoted_identifier(text: &mut String, value: &str) -> Result<(), SqlError> {
    validate_identifier(value)?;
    let size = quoted_identifier_len(value)?;
    text.try_reserve(size)
        .map_err(|_| SqlError::Memory(MemoryError::CollectionReservationFailed))?;
    write_quoted_identifier(text, value);
    Ok(())
}

#[expect(
    clippy::result_large_err,
    reason = "retains the original SQL error representation without heap allocation"
)]
fn copy_quoted_key(quoted: &str) -> Result<String, SqlError> {
    let mut key = String::new();
    key.try_reserve_exact(quoted.len())
        .map_err(|_| SqlError::Memory(MemoryError::CollectionReservationFailed))?;
    key.push_str(quoted);
    Ok(key)
}

#[expect(
    clippy::result_large_err,
    reason = "retains the original SQL error representation without heap allocation"
)]
fn append_sql(text: &mut String, parts: &[&str]) -> Result<(), SqlError> {
    let len = parts
        .iter()
        .try_fold(0usize, |len, part| len.checked_add(part.len()))
        .ok_or(SqlError::Memory(MemoryError::ArithmeticOverflow))?;
    text.try_reserve(len)
        .map_err(|_| SqlError::Memory(MemoryError::CollectionReservationFailed))?;
    for part in parts {
        text.push_str(part);
    }
    Ok(())
}
