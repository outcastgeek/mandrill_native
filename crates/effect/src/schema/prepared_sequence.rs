//! Owned sequence representations and their physical working-set contracts.
use super::internal::parser::PreparedArrayAssembly;
use super::{
    ParsePolicy, PreparedJsonArray, PreparedJsonKind, PreparedJsonParserPool,
    PreparedJsonValidationPool, SchemaIssue, SchemaIssueKind, SharedPreparedJsonValue, ValueKind,
};
use std::sync::Arc;
/// An owned cursor retaining actual representation backing for its whole lifetime.
pub trait PreparedSequenceCursor<Encoded>: Send + 'static {
    /// Exact number of values not yet returned.
    fn remaining(&self) -> usize;
    /// Move one value out; failure preserves the actual typed cause.
    ///
    /// # Errors
    /// Returns the representation's schema issue if extracting the next element fails.
    fn take_next(&mut self) -> Result<Option<Encoded>, SchemaIssue>;
}
impl<Encoded: Send + 'static> PreparedSequenceCursor<Encoded> for PreparedJsonArray<Encoded> {
    /// Returns the exact number of owned cursor elements still available to be moved out.
    fn remaining(&self) -> usize {
        self.as_slice().len()
    }
    /// Moves out the next owned cursor element and decrements the exact remaining count once on success.
    fn take_next(&mut self) -> Result<Option<Encoded>, SchemaIssue> {
        Ok(self.remove_first())
    }
}
/// A prepared sequence representation.
///
/// Cursor/write owners must retain actual
/// prepared backing or an explicitly bounded and separately accounted envelope;
/// implementations must not silently fall back to native Vec collection.
pub trait PreparedSequenceRepresentation<Encoded: Send + 'static>: Send + Sync + 'static {
    /// Actual owned input traversal state.
    type Cursor: PreparedSequenceCursor<Encoded>;
    /// Actual owned output construction state.
    type WriteAdmission: Send + 'static;
    /// Consume the representation and create an owned cursor.
    ///
    /// # Errors
    /// Returns a representation mismatch, policy limit, or backing admission issue.
    fn read(&self, input: Encoded, policy: ParsePolicy) -> Result<Self::Cursor, SchemaIssue>;
    /// Admit output backing for the known element count before callbacks.
    ///
    /// # Errors
    /// Returns a policy or backing capacity issue before child encoding begins.
    fn admit_write(
        &self,
        count: usize,
        policy: ParsePolicy,
    ) -> Result<Self::WriteAdmission, SchemaIssue>;
    /// Verify the next output placement before the child encoder runs.
    ///
    /// # Errors
    /// Returns a capacity or representation issue if the next placement is not available.
    fn preflight(&self, writer: &Self::WriteAdmission) -> Result<(), SchemaIssue>;
    /// Consume one encoded child into the retained output.
    ///
    /// # Errors
    /// Returns a capacity or representation issue if the encoded child cannot be retained.
    fn push(&self, writer: &mut Self::WriteAdmission, value: Encoded) -> Result<(), SchemaIssue>;
    /// Publish the actual completed representation owner.
    ///
    /// # Errors
    /// Returns a representation or validation issue if the completed owner cannot be published.
    fn finish(&self, writer: Self::WriteAdmission) -> Result<Encoded, SchemaIssue>;
}
/// Managed JSON sequence representation over existing parser and validation pools.
pub struct PreparedJsonSequenceRepresentation {
    /// Selected output parser/pool or already-admitted representation write owner.
    output: Arc<PreparedJsonParserPool>,
    /// Selected prepared representation and issue-counting scratch, admitted independently of output backing.
    validation: Arc<PreparedJsonValidationPool>,
}
impl PreparedJsonSequenceRepresentation {
    /// Select actual managed output and validation backing.
    #[must_use]
    pub const fn new(
        output: Arc<PreparedJsonParserPool>,
        validation: Arc<PreparedJsonValidationPool>,
    ) -> Self {
        Self { output, validation }
    }
}
/// Owned sibling cursor retaining complete managed document backing.
pub struct PreparedJsonSequenceCursor {
    /// Next linked sibling, path, or tree frame in the current traversal.
    next: Option<SharedPreparedJsonValue>,
    /// Exact number of cursor children still available; each successful take must decrement it once.
    remaining: usize,
}
impl PreparedSequenceCursor<SharedPreparedJsonValue> for PreparedJsonSequenceCursor {
    /// Returns the exact number of owned cursor elements still available to be moved out.
    fn remaining(&self) -> usize {
        self.remaining
    }
    /// Moves out the next owned cursor element and decrements the exact remaining count once on success.
    fn take_next(&mut self) -> Result<Option<SharedPreparedJsonValue>, SchemaIssue> {
        let Some(value) = self.next.take() else {
            return if self.remaining == 0 {
                Ok(None)
            } else {
                Err(invalid())
            };
        };
        let next = value
            .try_next_sibling()
            .map_err(super::prepared_alternatives::memory)?;
        self.remaining = self.remaining.checked_sub(1).ok_or_else(invalid)?;
        if self.remaining == 0 && next.is_some() {
            return Err(invalid());
        }
        self.next = next;
        Ok(Some(value))
    }
}
/// Opaque actual managed array document and normalized counting-writer owner.
pub struct PreparedJsonSequenceWriteAdmission {
    /// Admitted representation output owner retaining physical placement capacity through encoding.
    assembly: PreparedArrayAssembly,
    /// Exact number of cursor children still available; each successful take must decrement it once.
    remaining: usize,
}
/// Constructs the existing invalid-definition issue for an inconsistent schema or consumed internal state.
const fn invalid() -> SchemaIssue {
    SchemaIssue::new(SchemaIssueKind::InvalidDefinition)
}
impl PreparedSequenceRepresentation<SharedPreparedJsonValue>
    for PreparedJsonSequenceRepresentation
{
    /// Owned representation cursor reporting exact remaining count and moving out one child per successful take.
    type Cursor = PreparedJsonSequenceCursor;
    /// Actual owned output backing admitted before invoking child encoders.
    type WriteAdmission = PreparedJsonSequenceWriteAdmission;
    /// Admits and checks the actual input representation before any child codec callbacks run.
    fn read(
        &self,
        input: SharedPreparedJsonValue,
        policy: ParsePolicy,
    ) -> Result<Self::Cursor, SchemaIssue> {
        self.validation.check_parse_limits(&input, &policy.limits)?;
        if input.view().kind() != Some(PreparedJsonKind::Array) {
            return Err(SchemaIssue::new(SchemaIssueKind::TypeMismatch {
                expected: ValueKind::Sequence,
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
        Ok(PreparedJsonSequenceCursor { next, remaining })
    }
    /// Acquires actual representation output ownership and checks promised placement before child encoders run.
    fn admit_write(
        &self,
        count: usize,
        policy: ParsePolicy,
    ) -> Result<Self::WriteAdmission, SchemaIssue> {
        let assembly = self.output.admit_array(policy)?;
        assembly.preflight_count(count)?;
        Ok(PreparedJsonSequenceWriteAdmission {
            assembly,
            remaining: count,
        })
    }
    /// Checks placement capacity and logical bounds before invoking the corresponding child encoder.
    fn preflight(&self, writer: &Self::WriteAdmission) -> Result<(), SchemaIssue> {
        if writer.remaining == 0 {
            return Err(invalid());
        }
        writer.assembly.preflight()
    }
    /// Appends one admitted value/frame to its selected backing; bounded refusal remains a structured memory issue.
    fn push(
        &self,
        writer: &mut Self::WriteAdmission,
        value: SharedPreparedJsonValue,
    ) -> Result<(), SchemaIssue> {
        self.preflight(writer)?;
        writer.assembly.push_value(value)?;
        writer.remaining -= 1;
        Ok(())
    }
    /// Publishes the completed admitted output after checking its promised value/container boundary.
    fn finish(&self, writer: Self::WriteAdmission) -> Result<SharedPreparedJsonValue, SchemaIssue> {
        if writer.remaining != 0 {
            return Err(invalid());
        }
        writer.assembly.finish()
    }
}
