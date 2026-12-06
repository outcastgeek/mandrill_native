//! Owned object representations with actual selected backing.
use super::internal::parser::PreparedObjectAssembly;
use super::{
    ParsePolicy, PreparedJsonKind, PreparedJsonParserPool, PreparedJsonString,
    PreparedJsonValidationPool, PreparedObjectValue, SchemaIssue, SchemaIssueKind,
    SharedPreparedJsonValue, ValueKind,
};
use std::sync::Arc;
/// An owned cursor with an exact remaining field count.
pub trait PreparedObjectCursor<Encoded>: Send + 'static {
    /// Exact fields not yet returned.
    fn remaining(&self) -> usize;
    /// Move one original name and value out of the actual owner.
    ///
    /// # Errors
    /// Returns the representation's schema issue if extracting the next field fails.
    fn take_next(&mut self) -> Result<Option<(PreparedJsonString, Encoded)>, SchemaIssue>;
}
impl<Encoded: Send + 'static> PreparedObjectCursor<Encoded> for PreparedObjectValue<Encoded> {
    /// Returns the exact number of owned cursor elements still available to be moved out.
    fn remaining(&self) -> usize {
        self.entries().len()
    }
    /// Moves out the next owned cursor element and decrements the exact remaining count once on success.
    fn take_next(&mut self) -> Result<Option<(PreparedJsonString, Encoded)>, SchemaIssue> {
        Ok(self
            .remove_first()
            .map(super::PreparedObjectEntry::into_parts))
    }
}
/// An object representation retaining actual prepared or explicitly bounded backing.
/// Implementations must not silently delegate to the ordinary Vec-returning representation.
pub trait PreparedObjectRepresentation<Encoded: Send + 'static>: Send + Sync + 'static {
    /// Actual owned field cursor.
    type Cursor: PreparedObjectCursor<Encoded>;
    /// Actual owned output construction state.
    type WriteAdmission: Send + 'static;
    /// Consume the input and retain its field backing.
    ///
    /// # Errors
    /// Returns a representation mismatch, policy limit, or backing admission issue.
    fn read(&self, input: Encoded, policy: ParsePolicy) -> Result<Self::Cursor, SchemaIssue>;
    /// Consume borrowed original names synchronously and admit actual output backing.
    ///
    /// # Errors
    /// Returns a name, policy, or backing admission issue before child encoding begins.
    fn admit_write<'a>(
        &self,
        names: impl Iterator<Item = &'a str>,
        policy: ParsePolicy,
    ) -> Result<Self::WriteAdmission, SchemaIssue>;
    /// Verify one placement before its child encoder runs.
    ///
    /// # Errors
    /// Returns a name, capacity, or representation issue if the next placement is unavailable.
    fn preflight(&self, writer: &Self::WriteAdmission, name: &str) -> Result<(), SchemaIssue>;
    /// Move one encoded child into its actual output owner.
    ///
    /// # Errors
    /// Returns a name, capacity, or representation issue if the encoded field cannot be retained.
    fn push(
        &self,
        writer: &mut Self::WriteAdmission,
        name: &str,
        value: Encoded,
    ) -> Result<(), SchemaIssue>;
    /// Publish the completed owned representation.
    ///
    /// # Errors
    /// Returns a representation or validation issue if the completed owner cannot be published.
    fn finish(&self, writer: Self::WriteAdmission) -> Result<Encoded, SchemaIssue>;
}
/// Record output admission with guaranteed names and a finite field maximum.
///
/// The returned owner must be the actual representation backing. Conditional
/// names are preflighted only when emitted; the maximum is an upper bound and
/// does not require every possible field to be present. Providers must account
/// for their actual backing or a separately bounded native envelope.
pub trait PreparedRecordRepresentation<Encoded: Send + 'static>:
    PreparedObjectRepresentation<Encoded>
{
    /// Admit output before record callbacks, checking guaranteed names only.
    ///
    /// # Errors
    /// Returns a guaranteed-name, field-limit, or backing admission issue.
    fn admit_record_write<'a>(
        &self,
        guaranteed: impl Iterator<Item = &'a str>,
        maximum_fields: usize,
        policy: ParsePolicy,
    ) -> Result<Self::WriteAdmission, SchemaIssue>;
    /// Publish an output containing at most the admitted maximum fields.
    ///
    /// # Errors
    /// Returns a representation or validation issue if the completed record cannot be published.
    fn finish_record(&self, writer: Self::WriteAdmission) -> Result<Encoded, SchemaIssue>;
}
/// Managed JSON object representation with separately selected name documents.
pub struct PreparedJsonObjectRepresentation {
    /// Declared or emitted encoded names retained for duplicate checks and output preflight.
    names: Arc<PreparedJsonParserPool>,
    /// Selected output parser/pool or already-admitted representation write owner.
    output: Arc<PreparedJsonParserPool>,
    /// Selected prepared representation and issue-counting scratch, admitted independently of output backing.
    validation: Arc<PreparedJsonValidationPool>,
}
impl PreparedJsonObjectRepresentation {
    /// Select the actual name, output and validation backing.
    #[must_use]
    pub const fn new(
        names: Arc<PreparedJsonParserPool>,
        output: Arc<PreparedJsonParserPool>,
        validation: Arc<PreparedJsonValidationPool>,
    ) -> Self {
        Self {
            names,
            output,
            validation,
        }
    }
}
/// Cursor over retained managed sibling owners.
pub struct PreparedJsonObjectCursor {
    /// Next linked sibling, path, or tree frame in the current traversal.
    next: Option<SharedPreparedJsonValue>,
    /// Exact number of cursor children still available; each successful take must decrement it once.
    remaining: usize,
    /// Declared or emitted encoded names retained for duplicate checks and output preflight.
    names: Arc<PreparedJsonParserPool>,
    /// Caller-selected logical limits, field behavior, and error-accumulation policy.
    policy: ParsePolicy,
}
/// Constructs the existing invalid-definition issue for an inconsistent schema or consumed internal state.
const fn invalid() -> SchemaIssue {
    SchemaIssue::new(SchemaIssueKind::InvalidDefinition)
}
impl PreparedObjectCursor<SharedPreparedJsonValue> for PreparedJsonObjectCursor {
    /// Returns the exact number of owned cursor elements still available to be moved out.
    fn remaining(&self) -> usize {
        self.remaining
    }
    /// Moves out the next owned cursor element and decrements the exact remaining count once on success.
    fn take_next(
        &mut self,
    ) -> Result<Option<(PreparedJsonString, SharedPreparedJsonValue)>, SchemaIssue> {
        let Some(value) = self.next.take() else {
            return if self.remaining == 0 {
                Ok(None)
            } else {
                Err(invalid())
            };
        };
        let name = PreparedJsonString::copy_from(
            value.view().property_name().ok_or_else(invalid)?,
            &self.names,
            self.policy,
        )?;
        let next = value
            .try_next_sibling()
            .map_err(super::prepared_alternatives::memory)?;
        self.remaining = self.remaining.checked_sub(1).ok_or_else(invalid)?;
        if self.remaining == 0 && next.is_some() {
            return Err(invalid());
        }
        self.next = next;
        Ok(Some((name, value)))
    }
}
/// Opaque actual managed object and counting-writer owner.
pub struct PreparedJsonObjectWriteAdmission {
    /// Admitted representation output owner retaining physical placement capacity through encoding.
    assembly: PreparedObjectAssembly,
    /// Exact number of cursor children still available; each successful take must decrement it once.
    remaining: usize,
    /// Whether the assembly must satisfy an exact promised emitted-field count.
    exact: bool,
}
impl PreparedObjectRepresentation<SharedPreparedJsonValue> for PreparedJsonObjectRepresentation {
    /// Owned representation cursor reporting exact remaining count and moving out one child per successful take.
    type Cursor = PreparedJsonObjectCursor;
    /// Actual owned output backing admitted before invoking child encoders.
    type WriteAdmission = PreparedJsonObjectWriteAdmission;
    /// Admits and checks the actual input representation before any child codec callbacks run.
    fn read(
        &self,
        input: SharedPreparedJsonValue,
        policy: ParsePolicy,
    ) -> Result<Self::Cursor, SchemaIssue> {
        self.validation.check_parse_limits(&input, &policy.limits)?;
        if input.view().kind() != Some(PreparedJsonKind::Object) {
            return Err(SchemaIssue::new(SchemaIssueKind::TypeMismatch {
                expected: ValueKind::Record,
                actual: super::prepared_view_kind(input.view())?,
            }));
        }
        let remaining = input.view().len();
        let next = input
            .try_first_child()
            .map_err(super::prepared_alternatives::memory)?;
        if (remaining == 0) != next.is_none() {
            return Err(invalid());
        }
        Ok(PreparedJsonObjectCursor {
            next,
            remaining,
            names: Arc::clone(&self.names),
            policy,
        })
    }
    /// Acquires actual representation output ownership and checks promised placement before child encoders run.
    fn admit_write<'a>(
        &self,
        names: impl Iterator<Item = &'a str>,
        policy: ParsePolicy,
    ) -> Result<Self::WriteAdmission, SchemaIssue> {
        let assembly = self.output.admit_object(policy)?;
        let remaining = assembly.preflight_names(names)?;
        Ok(PreparedJsonObjectWriteAdmission {
            assembly,
            remaining,
            exact: true,
        })
    }
    /// Checks placement capacity and logical bounds before invoking the corresponding child encoder.
    fn preflight(&self, writer: &Self::WriteAdmission, name: &str) -> Result<(), SchemaIssue> {
        if writer.remaining == 0 {
            return Err(invalid());
        }
        writer.assembly.preflight(name)
    }
    /// Appends one admitted value/frame to its selected backing; bounded refusal remains a structured memory issue.
    fn push(
        &self,
        writer: &mut Self::WriteAdmission,
        name: &str,
        value: SharedPreparedJsonValue,
    ) -> Result<(), SchemaIssue> {
        self.preflight(writer, name)?;
        writer.assembly.insert_value(name, value)?;
        writer.remaining -= 1;
        Ok(())
    }
    /// Publishes the completed admitted output after checking its promised value/container boundary.
    fn finish(&self, writer: Self::WriteAdmission) -> Result<SharedPreparedJsonValue, SchemaIssue> {
        if !writer.exact || writer.remaining != 0 {
            return Err(invalid());
        }
        writer.assembly.finish()
    }
}
impl PreparedRecordRepresentation<SharedPreparedJsonValue> for PreparedJsonObjectRepresentation {
    /// Acquires actual object write ownership and preflights guaranteed names before field callbacks.
    fn admit_record_write<'a>(
        &self,
        guaranteed: impl Iterator<Item = &'a str>,
        maximum_fields: usize,
        policy: ParsePolicy,
    ) -> Result<Self::WriteAdmission, SchemaIssue> {
        let assembly = self.output.admit_object(policy)?;
        let guaranteed_count = assembly.preflight_names(guaranteed)?;
        if guaranteed_count > maximum_fields {
            return Err(invalid());
        }
        Ok(PreparedJsonObjectWriteAdmission {
            assembly,
            remaining: maximum_fields,
            exact: false,
        })
    }
    /// Publishes the completed owned record output using the same admitted representation backing.
    fn finish_record(
        &self,
        writer: Self::WriteAdmission,
    ) -> Result<SharedPreparedJsonValue, SchemaIssue> {
        if writer.exact {
            return Err(invalid());
        }
        writer.assembly.finish()
    }
}
