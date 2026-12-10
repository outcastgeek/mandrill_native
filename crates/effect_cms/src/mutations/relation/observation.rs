//! Relation-mutation requests, consumer observations and classified outcomes.
//!
//! The before hook and executor return observations tied to the exact private
//! readiness/request they were issued for. The observation constructors preserve
//! the zero-observation branch, the optional rejection cause and the synthesized
//! stopped-without-cause diagnostic. The applied result keeps its publication
//! private and is valid only for the executed request.

use std::fmt;
use std::sync::Arc;

use crate::validation::{RelationRowIssue, RelationRowsDraft};

use super::execution::RelationMutationReadiness;

/// Why a relation mutation did not apply.
#[derive(Debug)]
pub enum RelationMutationCause<E> {
    /// The consumer's expected failure value.
    Consumer(
        /// Typed failure supplied by the consumer.
        E,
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

impl<E: fmt::Display> fmt::Display for RelationMutationCause<E> {
    /// Display the consumer error, contract message, or cancellation diagnostic.
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Consumer(error) => fmt::Display::fmt(error, formatter),
            Self::Message(message) => formatter.write_str(message.as_str()),
            Self::Cancelled => formatter.write_str("context canceled"),
        }
    }
}

impl<E: fmt::Debug + fmt::Display + std::error::Error + 'static> std::error::Error
    for RelationMutationCause<E>
{
    /// Expose the original error only when the consumer supplied one.
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        match self {
            Self::Consumer(error) => Some(error),
            Self::Message(_) | Self::Cancelled => None,
        }
    }
}

/// A relation-mutation constructor refusal.
#[derive(Debug)]
pub struct RelationMutationContractError {
    /// Owned diagnostic returned when the contract refuses construction.
    message: String,
}

impl RelationMutationContractError {
    /// Retain the diagnostic explaining how a constructor was refused.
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

impl fmt::Display for RelationMutationContractError {
    /// Write the constructor refusal diagnostic verbatim.
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str(self.message.as_str())
    }
}

impl std::error::Error for RelationMutationContractError {}

/// One before-hook observation.
pub struct RelationBeforeObservation<E> {
    /// Hook outcome when an observation was recorded for a valid draft.
    value: Option<RelationBeforeObservationValue<E>>,
}

/// One before-hook observation payload.
pub(super) enum RelationBeforeObservationValue<E> {
    /// The hook accepted the draft.
    Accepted {
        /// Draft retained with the hook's acceptance.
        draft: RelationRowsDraft,
    },
    /// The hook rejected the draft with ordered issues.
    Rejected {
        /// Draft rejected by the before hook.
        draft: RelationRowsDraft,
        /// Validation issues in the order the hook supplied them.
        issues: Vec<RelationRowIssue>,
        /// Optional diagnostic supplied with the rejection.
        cause: Option<RelationMutationCause<E>>,
    },
    /// The hook failed.
    Failed {
        /// Draft observed when the before hook failed.
        draft: RelationRowsDraft,
        /// Diagnostic explaining the before-hook failure.
        cause: RelationMutationCause<E>,
    },
}

impl<E> Default for RelationBeforeObservation<E> {
    /// Create an observation without a recorded hook outcome.
    fn default() -> Self {
        Self { value: None }
    }
}

impl<E> RelationBeforeObservation<E> {
    /// Take the recorded hook result, if present.
    pub(super) fn into_value(self) -> Option<RelationBeforeObservationValue<E>> {
        self.value
    }

    /// Whether this observation belongs to exactly the supplied draft.
    pub(super) fn is_matching(&self, draft: &RelationRowsDraft) -> bool {
        match self.value.as_ref() {
            Some(
                RelationBeforeObservationValue::Accepted { draft: observed }
                | RelationBeforeObservationValue::Rejected {
                    draft: observed, ..
                }
                | RelationBeforeObservationValue::Failed {
                    draft: observed, ..
                },
            ) => observed == draft,
            None => false,
        }
    }
}

/// Record acceptance by the before hook.
#[must_use]
pub fn observe_relation_before_accepted<E>(
    draft: RelationRowsDraft,
) -> RelationBeforeObservation<E> {
    if !draft.is_valid() {
        return RelationBeforeObservation::default();
    }
    RelationBeforeObservation {
        value: Some(RelationBeforeObservationValue::Accepted { draft }),
    }
}

/// Record rejection by the before hook.
#[must_use]
pub fn observe_relation_before_rejected<E>(
    draft: RelationRowsDraft,
    issues: &[RelationRowIssue],
) -> RelationBeforeObservation<E> {
    if !draft.is_valid() {
        return RelationBeforeObservation::default();
    }
    RelationBeforeObservation {
        value: Some(RelationBeforeObservationValue::Rejected {
            draft,
            issues: issues.to_vec(),
            cause: None,
        }),
    }
}

/// Record failure by the before hook.
///
/// An absent cause receives the owner's stopped-without-cause diagnostic.
#[must_use]
pub fn observe_relation_before_failed<E>(
    draft: RelationRowsDraft,
    cause: Option<E>,
) -> RelationBeforeObservation<E> {
    if !draft.is_valid() {
        return RelationBeforeObservation::default();
    }
    let cause = cause.map_or_else(
        || RelationMutationCause::Message("relation before hook stopped without cause".to_owned()),
        RelationMutationCause::Consumer,
    );
    RelationBeforeObservation {
        value: Some(RelationBeforeObservationValue::Failed { draft, cause }),
    }
}

/// The private request issued to one bound relation executor.
///
/// A request is not permanent write authority: the consumer's adapter rechecks
/// current facts in its own transaction.
#[derive(Clone, Default)]
pub struct RelationMutationRequest {
    /// Shared claim and execution state for validating this request.
    readiness: Option<Arc<RelationMutationReadiness>>,
}

impl RelationMutationRequest {
    /// Bind a request to the supplied readiness claim and execution state.
    pub(super) const fn from_readiness(readiness: Arc<RelationMutationReadiness>) -> Self {
        Self {
            readiness: Some(readiness),
        }
    }

    /// Borrow the retained readiness state without performing validation.
    pub(super) const fn readiness(&self) -> Option<&Arc<RelationMutationReadiness>> {
        self.readiness.as_ref()
    }

    /// Return readiness only when the claim is valid and the before phase started.
    pub(super) fn valid_readiness(&self) -> Option<&Arc<RelationMutationReadiness>> {
        if self.is_valid() {
            self.readiness.as_ref()
        } else {
            None
        }
    }

    /// Whether this request belongs to the consumed validated execution.
    #[must_use]
    pub fn is_valid(&self) -> bool {
        let Some(readiness) = self.readiness.as_ref() else {
            return false;
        };
        readiness.claim.is_valid()
            && readiness
                .execution
                .before_started
                .load(std::sync::atomic::Ordering::SeqCst)
    }

    /// The detached draft for this request.
    #[must_use]
    pub fn draft(&self) -> RelationRowsDraft {
        match self.readiness.as_ref() {
            Some(readiness) if self.is_valid() => readiness.claim.draft(),
            _ => RelationRowsDraft::default(),
        }
    }
}

impl fmt::Debug for RelationMutationRequest {
    /// Report whether the request is valid without exposing readiness internals.
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter
            .debug_struct("RelationMutationRequest")
            .field("valid", &self.is_valid())
            .finish_non_exhaustive()
    }
}

/// One executor observation.
pub struct RelationMutationObservation<E> {
    /// Executor outcome when a valid request was observed.
    value: Option<RelationMutationObservationValue<E>>,
}

/// One executor observation payload.
pub(super) enum RelationMutationObservationValue<E> {
    /// The executor applied the mutation and established its resulting revision.
    Applied {
        /// Readiness state identifying the applied request.
        readiness: Arc<RelationMutationReadiness>,
        /// Revision the executor established after applying the mutation.
        revision: String,
    },
    /// The executor rejected the rows with ordered issues.
    Rejected {
        /// Readiness state identifying the rejected request.
        readiness: Arc<RelationMutationReadiness>,
        /// Ordered issues reported by the executor.
        issues: Vec<RelationRowIssue>,
        /// Optional consumer diagnostic provided with rejection.
        cause: Option<RelationMutationCause<E>>,
    },
    /// The executor failed.
    Failed {
        /// Readiness state identifying the failed request.
        readiness: Arc<RelationMutationReadiness>,
        /// Diagnostic explaining executor failure.
        cause: RelationMutationCause<E>,
    },
    /// The executor could not resolve the mutation outcome.
    Unresolved {
        /// Readiness state identifying the request with unknown outcome.
        readiness: Arc<RelationMutationReadiness>,
        /// Diagnostic explaining why the outcome could not be established.
        cause: RelationMutationCause<E>,
    },
}

impl<E> Default for RelationMutationObservation<E> {
    /// Create an observation with no recorded executor outcome.
    fn default() -> Self {
        Self { value: None }
    }
}

impl<E> RelationMutationObservation<E> {
    /// Take the recorded executor result, if present.
    pub(super) fn into_value(self) -> Option<RelationMutationObservationValue<E>> {
        self.value
    }
}

/// Record an applied mutation after the executor established commit/application.
#[must_use]
pub fn observe_relation_mutation_applied<E>(
    request: &RelationMutationRequest,
    revision: impl Into<String>,
) -> RelationMutationObservation<E> {
    let Some(readiness) = request.valid_readiness() else {
        return RelationMutationObservation::default();
    };
    RelationMutationObservation {
        value: Some(RelationMutationObservationValue::Applied {
            readiness: Arc::clone(readiness),
            revision: revision.into(),
        }),
    }
}

/// Record a rejected mutation.
#[must_use]
pub fn observe_relation_mutation_rejected<E>(
    request: &RelationMutationRequest,
    issues: &[RelationRowIssue],
    cause: Option<E>,
) -> RelationMutationObservation<E> {
    let Some(readiness) = request.valid_readiness() else {
        return RelationMutationObservation::default();
    };
    RelationMutationObservation {
        value: Some(RelationMutationObservationValue::Rejected {
            readiness: Arc::clone(readiness),
            issues: issues.to_vec(),
            cause: cause.map(RelationMutationCause::Consumer),
        }),
    }
}

/// Record a failed mutation.
#[must_use]
pub fn observe_relation_mutation_failed<E>(
    request: &RelationMutationRequest,
    cause: Option<E>,
) -> RelationMutationObservation<E> {
    relation_mutation_stop(request, cause, false)
}

/// Record an unresolved mutation.
#[must_use]
pub fn observe_relation_mutation_unresolved<E>(
    request: &RelationMutationRequest,
    cause: Option<E>,
) -> RelationMutationObservation<E> {
    relation_mutation_stop(request, cause, true)
}

/// Record failure or uncertainty for a valid request, using a contract message when no cause was supplied.
fn relation_mutation_stop<E>(
    request: &RelationMutationRequest,
    cause: Option<E>,
    unresolved: bool,
) -> RelationMutationObservation<E> {
    let Some(readiness) = request.valid_readiness() else {
        return RelationMutationObservation::default();
    };
    let cause = cause.map_or_else(
        || {
            RelationMutationCause::Message(
                "relation mutation stopped without a diagnostic cause".to_owned(),
            )
        },
        RelationMutationCause::Consumer,
    );
    let value = if unresolved {
        RelationMutationObservationValue::Unresolved {
            readiness: Arc::clone(readiness),
            cause,
        }
    } else {
        RelationMutationObservationValue::Failed {
            readiness: Arc::clone(readiness),
            cause,
        }
    };
    RelationMutationObservation { value: Some(value) }
}

/// An applied relation mutation.
#[derive(Clone, Default)]
pub struct RelationMutationApplied {
    /// Shared publication data for the applied request and its revision.
    publication: Option<Arc<RelationMutationPublication>>,
}

#[derive(Clone)]
/// Retains the mutation request and the executor's resulting revision.
struct RelationMutationPublication {
    /// Request used to validate publication and recover the original draft.
    request: RelationMutationRequest,
    /// Revision established by the executor.
    revision: String,
}

impl RelationMutationApplied {
    /// Retain the applied request and its revision as a publication result.
    pub(super) fn new(request: RelationMutationRequest, revision: String) -> Self {
        Self {
            publication: Some(Arc::new(RelationMutationPublication { request, revision })),
        }
    }

    /// Whether this result belongs to the executed validated request.
    #[must_use]
    pub fn is_valid(&self) -> bool {
        let Some(publication) = self.publication.as_ref() else {
            return false;
        };
        if !publication.request.is_valid() {
            return false;
        }
        publication.request.readiness().is_some_and(|readiness| {
            readiness
                .execution
                .execute_started
                .load(std::sync::atomic::Ordering::SeqCst)
        })
    }

    /// The applied request's detached draft.
    #[must_use]
    pub fn draft(&self) -> RelationRowsDraft {
        match self.publication.as_ref() {
            Some(publication) if self.is_valid() => publication.request.draft(),
            _ => RelationRowsDraft::default(),
        }
    }

    /// The executor's resulting revision, empty for an invalid result.
    #[must_use]
    pub fn revision(&self) -> String {
        self.publication
            .as_ref()
            .filter(|_| self.is_valid())
            .map_or_else(String::new, |publication| publication.revision.clone())
    }
}

impl fmt::Debug for RelationMutationApplied {
    /// Report validity and the visible revision without exposing the retained request.
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter
            .debug_struct("RelationMutationApplied")
            .field("valid", &self.is_valid())
            .field("revision", &self.revision())
            .finish_non_exhaustive()
    }
}

/// A rejected relation mutation.
pub struct RelationMutationRejected<E> {
    /// Detached draft rejected by the executor.
    draft: RelationRowsDraft,
    /// Rejection issues in their original order.
    issues: Vec<RelationRowIssue>,
    /// Optional diagnostic associated with the rejection.
    cause: Option<RelationMutationCause<E>>,
}

impl<E> RelationMutationRejected<E> {
    /// Record the detached draft, ordered issues, and optional rejection cause.
    pub(super) const fn new(
        draft: RelationRowsDraft,
        issues: Vec<RelationRowIssue>,
        cause: Option<RelationMutationCause<E>>,
    ) -> Self {
        Self {
            draft,
            issues,
            cause,
        }
    }

    /// The rejected draft.
    #[must_use]
    pub fn draft(&self) -> RelationRowsDraft {
        self.draft.clone()
    }

    /// The ordered rejection issues.
    #[must_use]
    pub fn issues(&self) -> Vec<RelationRowIssue> {
        self.issues.clone()
    }

    /// The rejection cause, when one was recorded.
    #[must_use]
    pub const fn cause(&self) -> Option<&RelationMutationCause<E>> {
        self.cause.as_ref()
    }
}

/// A failed relation mutation.
pub struct RelationMutationFailed<E> {
    /// Detached draft observed at executor failure.
    draft: RelationRowsDraft,
    /// Diagnostic explaining the failure.
    cause: RelationMutationCause<E>,
}

impl<E> RelationMutationFailed<E> {
    /// Record the detached draft and its failure cause.
    pub(super) const fn new(draft: RelationRowsDraft, cause: RelationMutationCause<E>) -> Self {
        Self { draft, cause }
    }

    /// The detached draft observed at failure.
    #[must_use]
    pub fn draft(&self) -> RelationRowsDraft {
        self.draft.clone()
    }

    /// The failure cause.
    #[must_use]
    pub const fn cause(&self) -> &RelationMutationCause<E> {
        &self.cause
    }
}

/// An unresolved relation mutation.
pub struct RelationMutationUnresolved<E> {
    /// Detached draft whose mutation outcome could not be established.
    draft: RelationRowsDraft,
    /// Diagnostic explaining why the outcome remains unresolved.
    cause: RelationMutationCause<E>,
}

impl<E> RelationMutationUnresolved<E> {
    /// Record the detached draft and the cause of the unresolved outcome.
    pub(super) const fn new(draft: RelationRowsDraft, cause: RelationMutationCause<E>) -> Self {
        Self { draft, cause }
    }

    /// The detached draft observed as unresolved.
    #[must_use]
    pub fn draft(&self) -> RelationRowsDraft {
        self.draft.clone()
    }

    /// The unresolved cause.
    #[must_use]
    pub const fn cause(&self) -> &RelationMutationCause<E> {
        &self.cause
    }
}

/// The closed relation-mutation outcome.
pub enum RelationMutationOutcome<E> {
    /// The mutation was applied.
    Applied(
        /// Observation retained for an applied mutation.
        RelationMutationApplied,
    ),
    /// The mutation was rejected.
    Rejected(
        /// Validation details retained for a rejected mutation.
        RelationMutationRejected<E>,
    ),
    /// The mutation failed.
    Failed(
        /// Typed cause and context for a failed mutation.
        RelationMutationFailed<E>,
    ),
    /// The mutation outcome could not be resolved.
    Unresolved(
        /// Diagnostic context for an indeterminate mutation.
        RelationMutationUnresolved<E>,
    ),
}

impl<E> RelationMutationOutcome<E> {
    /// The detached draft for any outcome.
    #[must_use]
    pub fn draft(&self) -> RelationRowsDraft {
        match self {
            Self::Applied(applied) => applied.draft(),
            Self::Rejected(rejected) => rejected.draft(),
            Self::Failed(failed) => failed.draft(),
            Self::Unresolved(unresolved) => unresolved.draft(),
        }
    }

    /// The failure/rejection cause, absent for an applied outcome.
    #[must_use]
    pub const fn cause(&self) -> Option<&RelationMutationCause<E>> {
        match self {
            Self::Applied(_) => None,
            Self::Rejected(rejected) => rejected.cause(),
            Self::Failed(failed) => Some(failed.cause()),
            Self::Unresolved(unresolved) => Some(unresolved.cause()),
        }
    }
}
