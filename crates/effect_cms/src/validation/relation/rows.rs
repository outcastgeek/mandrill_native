//! Relation row input, detached draft, private validated authority and rejection
//! evidence.
//!
//! The draft copies its rows and each row's value map on every projection, so a
//! caller cannot change the admitted value through a returned draft. The
//! validated record and its one-shot claim are private constructions: a valid
//! instance exists only after the owner's complete validation sequence, and a
//! claim exists only when the same execution owner has not been consumed before.

use std::collections::BTreeMap;
use std::fmt;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};

use effect_server::Request;

use crate::definitions::{
    RelationError, ResourceFieldKey, ResourceKind, ResourceRelationDescriptor, UnknownResourceKind,
};
use crate::queries::RelationSelection;

/// One decoded relation row.
///
/// A row grants no current membership and no permission to mutate its target. The
/// selection is a typed target identity; whether it belongs to the declared relation
/// is rechecked by the validation workflow.
#[derive(Clone, Debug, Default)]
pub struct RelationRowInput {
    /// Stable row key.
    pub key: String,
    /// Row revision, when the transport supplies one.
    pub revision: String,
    /// Explicit row intent, or empty when the operation is supplied by the request.
    pub operation: String,
    /// Typed target selection, or the zero selection for a new related record.
    pub selection: RelationSelection,
    /// Additional row values, keyed by resource field.
    pub values: BTreeMap<ResourceFieldKey, String>,
    /// Explicit order position.
    pub position: i64,
    /// Whether an explicit order position was supplied.
    pub has_position: bool,
}

/// The decoded transport input for one relation validation.
#[derive(Default)]
pub struct RelationValidationInput {
    /// The request whose cancellation source gates each validation step.
    pub request: Option<Request>,
    /// Source resource kind.
    pub source: ResourceKind,
    /// Relation declaration name.
    pub relation: String,
    /// Source record identity.
    pub source_id: String,
    /// Source revision.
    pub revision: String,
    /// Requested relation operation.
    pub operation: String,
    /// Requested relation save mode.
    pub save_mode: String,
    /// Decoded relation rows.
    pub rows: Vec<RelationRowInput>,
}

impl RelationValidationInput {
    ///
    /// # Errors
    /// Returns a memory error if the optional request owner cannot be retained. The original input remains unchanged.
    pub fn try_clone(&self) -> Result<Self, effect::memory::MemoryError> {
        let request = self.request.as_ref().map(Request::try_clone).transpose()?;
        Ok(Self {
            request,
            source: self.source.clone(),
            relation: self.relation.clone(),
            source_id: self.source_id.clone(),
            revision: self.revision.clone(),
            operation: self.operation.clone(),
            save_mode: self.save_mode.clone(),
            rows: self.rows.clone(),
        })
    }
}

impl fmt::Debug for RelationValidationInput {
    /// Show request presence, relation metadata, and row count without dumping the request or row values.
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter
            .debug_struct("RelationValidationInput")
            .field("has_request", &self.request.is_some())
            .field("source", &self.source)
            .field("relation", &self.relation)
            .field("source_id", &self.source_id)
            .field("revision", &self.revision)
            .field("operation", &self.operation)
            .field("save_mode", &self.save_mode)
            .field("rows", &self.rows.len())
            .finish_non_exhaustive()
    }
}

/// One ordered relation row issue.
#[derive(Clone, Debug, Default, Eq, PartialEq)]
pub struct RelationRowIssue {
    /// Row key, or empty for a request-level issue.
    pub row: String,
    /// Field key, or empty for a row-level issue.
    pub field: ResourceFieldKey,
    /// Issue code.
    pub code: String,
    /// Optional issue message.
    pub message: String,
}

/// Why a relation validation did not accept its rows.
///
/// A consumer cause keeps its own identity; an owner contract violation keeps its
/// source message; cancellation is distinct from both.
#[derive(Debug)]
pub enum RelationValidationCause<E> {
    /// The consumer's expected failure value.
    Consumer(
        /// Original expected failure from the consumer.
        E,
    ),
    /// A registered source definition was absent.
    Definition(
        /// Missing source resource kind reported by lookup.
        UnknownResourceKind,
    ),
    /// A named relation declaration was refused.
    Relation(
        /// Reason the relation declaration was not accepted.
        RelationError,
    ),
    /// An owner contract violation, with its message text.
    Message(
        /// Human-readable owner contract diagnostic.
        String,
    ),
    /// The request's cancellation source was requested.
    ///
    /// The token is boolean: it does not establish whether the caller cancelled or a
    /// deadline expired.
    Cancelled,
}

impl<E: fmt::Display> fmt::Display for RelationValidationCause<E> {
    /// Render the original validation failure or the cancellation diagnostic.
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Consumer(error) => fmt::Display::fmt(error, formatter),
            Self::Definition(error) => fmt::Display::fmt(error, formatter),
            Self::Relation(error) => fmt::Display::fmt(error, formatter),
            Self::Message(message) => formatter.write_str(message.as_str()),
            Self::Cancelled => formatter.write_str("context canceled"),
        }
    }
}

impl<E: fmt::Debug + fmt::Display + std::error::Error + 'static> std::error::Error
    for RelationValidationCause<E>
{
    /// Expose the consumer, source definition, or relation error when present.
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        match self {
            Self::Consumer(error) => Some(error),
            Self::Definition(error) => Some(error),
            Self::Relation(error) => Some(error),
            Self::Message(_) | Self::Cancelled => None,
        }
    }
}

/// A relation-validation constructor or observation contract refusal.
#[derive(Debug)]
pub struct RelationValidationContractError {
    /// Owned refusal diagnostic for a validation constructor or observation.
    message: String,
}

impl RelationValidationContractError {
    /// Retain a diagnostic explaining why the validation contract refused the operation.
    pub(crate) fn new(message: impl Into<String>) -> Self {
        Self {
            message: message.into(),
        }
    }

    /// The refusal message.
    #[must_use]
    pub const fn message(&self) -> &str {
        self.message.as_str()
    }
}

impl fmt::Display for RelationValidationContractError {
    /// Write the refusal diagnostic verbatim.
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str(self.message.as_str())
    }
}

impl std::error::Error for RelationValidationContractError {}

/// The admitted relation rows payload.
pub(super) struct RelationRowsValue {
    /// Request supplying cancellation and extensions to the validation workflow.
    pub(super) request: Request,
    /// Checked descriptor of the relation being validated.
    pub(super) descriptor: ResourceRelationDescriptor,
    /// Identity of the source record whose relations are being edited.
    pub(super) source_id: String,
    /// Source record revision submitted with the draft.
    pub(super) revision: String,
    /// Requested operation for the relation rows.
    pub(super) operation: String,
    /// Requested save policy for the submitted rows.
    pub(super) save_mode: String,
    /// Decoded row values admitted as validation input.
    pub(super) rows: Vec<RelationRowInput>,
}

impl RelationRowsValue {
    /// Capture the admitted request, descriptor, revision, operation, save mode, and rows.
    pub(super) const fn new(
        request: Request,
        descriptor: ResourceRelationDescriptor,
        source_id: String,
        revision: String,
        operation: String,
        save_mode: String,
        rows: Vec<RelationRowInput>,
    ) -> Self {
        Self {
            request,
            descriptor,
            source_id,
            revision,
            operation,
            save_mode,
            rows,
        }
    }
}

/// The detached relation-rows draft supplied to the bound validators.
///
/// The draft remains user input until those validators accept it.
#[derive(Clone, Default)]
pub struct RelationRowsDraft {
    /// Shared admitted payload, absent on a default draft.
    value: Option<Arc<RelationRowsValue>>,
}

impl RelationRowsDraft {
    /// Wrap an admitted value as a detached draft view.
    pub(super) const fn from_value(value: Arc<RelationRowsValue>) -> Self {
        Self { value: Some(value) }
    }

    /// Borrow the shared admitted value when the draft has one.
    pub(super) const fn value(&self) -> Option<&Arc<RelationRowsValue>> {
        self.value.as_ref()
    }

    /// Take ownership of the shared admitted value when present.
    pub(super) fn into_value(self) -> Option<Arc<RelationRowsValue>> {
        self.value
    }

    /// Whether this draft was admitted by the owner's decode stage.
    #[must_use]
    pub fn is_valid(&self) -> bool {
        self.value
            .as_ref()
            .is_some_and(|value| value.descriptor.is_valid())
    }

    /// The request whose cancellation and extensions scope this draft.
    #[must_use]
    pub fn request(&self) -> Option<&Request> {
        self.value.as_ref().map(|value| &value.request)
    }

    /// The checked relation descriptor, or the zero descriptor for an invalid draft.
    #[must_use]
    pub fn descriptor(&self) -> ResourceRelationDescriptor {
        self.value
            .as_ref()
            .map_or_else(ResourceRelationDescriptor::default, |value| {
                value.descriptor.clone()
            })
    }

    /// The source record identity, or empty for an invalid draft.
    #[must_use]
    pub fn source_id(&self) -> String {
        self.value
            .as_ref()
            .map_or_else(String::new, |value| value.source_id.clone())
    }

    /// The source revision, or empty for an invalid draft.
    #[must_use]
    pub fn revision(&self) -> String {
        self.value
            .as_ref()
            .map_or_else(String::new, |value| value.revision.clone())
    }

    /// The requested operation, or empty for an invalid draft.
    #[must_use]
    pub fn operation(&self) -> String {
        self.value
            .as_ref()
            .map_or_else(String::new, |value| value.operation.clone())
    }

    /// The requested save mode, or empty for an invalid draft.
    #[must_use]
    pub fn save_mode(&self) -> String {
        self.value
            .as_ref()
            .map_or_else(String::new, |value| value.save_mode.clone())
    }

    /// A detached copy of the draft rows, including each row's value map.
    #[must_use]
    pub fn rows(&self) -> Vec<RelationRowInput> {
        match self.value.as_ref() {
            Some(value) if value.descriptor.is_valid() => clone_relation_rows(&value.rows),
            _ => Vec::new(),
        }
    }
}

impl PartialEq for RelationRowsDraft {
    /// Compare admitted drafts by allocation identity and empty drafts by equality.
    fn eq(&self, other: &Self) -> bool {
        match (self.value.as_ref(), other.value.as_ref()) {
            (None, None) => true,
            (Some(left), Some(right)) => Arc::ptr_eq(left, right),
            (Some(_), None) | (None, Some(_)) => false,
        }
    }
}

impl Eq for RelationRowsDraft {}

impl fmt::Debug for RelationRowsDraft {
    /// Show draft validity, metadata, and row count without exposing the row values.
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter
            .debug_struct("RelationRowsDraft")
            .field("valid", &self.is_valid())
            .field("source_id", &self.source_id())
            .field("operation", &self.operation())
            .field("save_mode", &self.save_mode())
            .field("rows", &self.rows().len())
            .finish_non_exhaustive()
    }
}

/// One execution owner for a validated relation-rows value.
pub(super) struct RelationValidationExecution {
    /// Exact admitted value this execution owner may authorize.
    owner: Arc<RelationRowsValue>,
    /// Atomic flag recording whether the single execution claim was consumed.
    used: AtomicBool,
}

/// Rows accepted by the complete relation-validation sequence.
#[derive(Clone, Default)]
pub struct ValidatedRelationRows {
    /// Shared row payload that passed the complete validation sequence.
    value: Option<Arc<RelationRowsValue>>,
    /// Execution owner that authorizes a single mutation preparation.
    execution: Option<Arc<RelationValidationExecution>>,
}

impl ValidatedRelationRows {
    /// Accept validated rows with a fresh unused execution owner.
    pub(super) fn accept(value: Arc<RelationRowsValue>) -> Self {
        let execution = Arc::new(RelationValidationExecution {
            owner: Arc::clone(&value),
            used: AtomicBool::new(false),
        });
        Self {
            value: Some(value),
            execution: Some(execution),
        }
    }

    /// Whether this record carries an owner-constructed validated value.
    #[must_use]
    pub fn is_valid(&self) -> bool {
        let (Some(value), Some(execution)) = (self.value.as_ref(), self.execution.as_ref()) else {
            return false;
        };
        Arc::ptr_eq(value, &execution.owner)
            && RelationRowsDraft::from_value(Arc::clone(value)).is_valid()
    }

    /// The detached draft used by the validators.
    #[must_use]
    pub fn draft(&self) -> RelationRowsDraft {
        match self.value.as_ref() {
            Some(value) if self.is_valid() => RelationRowsDraft::from_value(Arc::clone(value)),
            _ => RelationRowsDraft::default(),
        }
    }

    /// A detached copy of the validated rows.
    #[must_use]
    pub fn rows(&self) -> Vec<RelationRowInput> {
        self.draft().rows()
    }

    /// Consume this validation for one mutation preparation.
    ///
    /// A later write still rechecks current facts inside its constructor-bound
    /// transaction.
    #[must_use]
    pub fn claim(&self) -> Option<RelationRowsClaim> {
        if !self.is_valid() {
            return None;
        }
        let (Some(value), Some(execution)) = (self.value.as_ref(), self.execution.as_ref()) else {
            return None;
        };
        if execution.used.swap(true, Ordering::SeqCst) {
            return None;
        }
        Some(RelationRowsClaim {
            value: Some(Arc::clone(value)),
            execution: Some(Arc::clone(execution)),
        })
    }
}

impl fmt::Debug for ValidatedRelationRows {
    /// Display acceptance and row count without exposing payloads.
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter
            .debug_struct("ValidatedRelationRows")
            .field("valid", &self.is_valid())
            .field("rows", &self.rows().len())
            .finish_non_exhaustive()
    }
}

/// A one-shot claim on one validated relation-rows execution owner.
#[derive(Clone, Default)]
pub struct RelationRowsClaim {
    /// Validated payload associated with the claimed execution owner.
    value: Option<Arc<RelationRowsValue>>,
    /// Execution owner whose one permitted claim has been consumed.
    execution: Option<Arc<RelationValidationExecution>>,
}

impl RelationRowsClaim {
    /// Whether this claim belongs to the consumed execution owner.
    #[must_use]
    pub fn is_valid(&self) -> bool {
        let (Some(value), Some(execution)) = (self.value.as_ref(), self.execution.as_ref()) else {
            return false;
        };
        Arc::ptr_eq(value, &execution.owner) && execution.used.load(Ordering::SeqCst)
    }

    /// The detached draft this claim was issued for.
    #[must_use]
    pub fn draft(&self) -> RelationRowsDraft {
        match self.value.as_ref() {
            Some(value) if self.is_valid() => RelationRowsDraft::from_value(Arc::clone(value)),
            _ => RelationRowsDraft::default(),
        }
    }
}

impl fmt::Debug for RelationRowsClaim {
    /// Display whether the claim belongs to its consumed execution owner.
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter
            .debug_struct("RelationRowsClaim")
            .field("valid", &self.is_valid())
            .finish_non_exhaustive()
    }
}

/// Rows the owner rejected.
pub struct RelationRowsRejected<E> {
    /// Original decoded rows retained as rejection evidence.
    rows: Vec<RelationRowInput>,
    /// Validation issues in their recorded order.
    issues: Vec<RelationRowIssue>,
    /// Optional explanation of the validation rejection.
    cause: Option<RelationValidationCause<E>>,
}

impl<E> RelationRowsRejected<E> {
    /// Retain rejected rows, ordered issues, and any diagnostic cause.
    pub(super) const fn new(
        rows: Vec<RelationRowInput>,
        issues: Vec<RelationRowIssue>,
        cause: Option<RelationValidationCause<E>>,
    ) -> Self {
        Self {
            rows,
            issues,
            cause,
        }
    }

    /// A detached copy of the rejected rows.
    #[must_use]
    pub fn rows(&self) -> Vec<RelationRowInput> {
        clone_relation_rows(&self.rows)
    }

    /// The ordered rejection issues.
    #[must_use]
    pub fn issues(&self) -> Vec<RelationRowIssue> {
        self.issues.clone()
    }

    /// The rejection cause, when one was recorded.
    #[must_use]
    pub const fn cause(&self) -> Option<&RelationValidationCause<E>> {
        self.cause.as_ref()
    }
}

impl<E> fmt::Debug for RelationRowsRejected<E> {
    /// Display row count, issues, and cause presence without requiring a printable consumer error.
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter
            .debug_struct("RelationRowsRejected")
            .field("rows", &self.rows.len())
            .field("issues", &self.issues)
            .field("has_cause", &self.cause.is_some())
            .finish_non_exhaustive()
    }
}

/// The closed relation-validation outcome.
pub enum RelationValidationOutcome<E> {
    /// The rows were accepted.
    Accepted(
        /// Accepted rows and their validation state.
        ValidatedRelationRows,
    ),
    /// The owner rejected the rows.
    Rejected(
        /// Details retained for rows rejected by the owner.
        RelationRowsRejected<E>,
    ),
}

impl<E> RelationValidationOutcome<E> {
    /// The detached rows for either outcome.
    #[must_use]
    pub fn rows(&self) -> Vec<RelationRowInput> {
        match self {
            Self::Accepted(accepted) => accepted.rows(),
            Self::Rejected(rejected) => rejected.rows(),
        }
    }

    /// The rejection cause, absent for an accepted outcome.
    #[must_use]
    pub const fn cause(&self) -> Option<&RelationValidationCause<E>> {
        match self {
            Self::Accepted(_) => None,
            Self::Rejected(rejected) => rejected.cause(),
        }
    }
}

impl<E> fmt::Debug for RelationValidationOutcome<E> {
    /// Display the accepted or rejected branch using its bounded debug view.
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Accepted(accepted) => formatter
                .debug_tuple("RelationValidationOutcome::Accepted")
                .field(accepted)
                .finish_non_exhaustive(),
            Self::Rejected(rejected) => formatter
                .debug_tuple("RelationValidationOutcome::Rejected")
                .field(rejected)
                .finish_non_exhaustive(),
        }
    }
}

/// Clone the rows and each row's value map.
pub(super) fn clone_relation_rows(rows: &[RelationRowInput]) -> Vec<RelationRowInput> {
    rows.to_vec()
}
