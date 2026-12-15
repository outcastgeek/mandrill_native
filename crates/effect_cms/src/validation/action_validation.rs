//! The W6 action-validation workflow: action support, target decision, command-input
//! parsing, list-query validation, supplied binder/validator sequencing and invalid
//! result projection.
//!
//! The workflow consumes the command owner's `CommandInput`, the query owner's
//! admitted list/detail records and query service, and this owner's binding, issue,
//! path and result contracts. All executors and data access remain consumer-owned; this
//! owner performs validation and orchestration only.
//!
//! # Sequence
//!
//! 1. The definition's declared actions decide support. `translate` is supported when
//!    widgets are declared; otherwise the action must be listed.
//! 2. A supported action builds the command input from the request: merged body/query
//!    form values, the admitted list query and the admitted detail query.
//! 3. The admitted list query is validated against the definition's filters.
//! 4. Update, delete, publish and draft require a detail target (identifier, slug or
//!    parent); an absent target is an invalid request.
//! 5. The supplied command-input validator runs with the mutable input and may update
//!    it.
//! 6. The resource/action binding is resolved **after** that validator, so a validator
//!    that changes the binding map is observed.
//! 7. The resource validator runs with the same mutable input, then the accepted
//!    result passes the supplied result validator.
//! 8. Every failure is projected as an invalid form result; a failure of the result
//!    validator stops the outcome without publishing the rejection.
//!
//! Construction performs no work. The returned [`Effect`] reads the request form,
//! admits queries and invokes validators only when it runs. An absent request yields
//! the invalid-request outcome, and an absent query service yields zero list/detail
//! queries.

use std::collections::BTreeMap;
use std::error::Error;
use std::fmt;
use std::num::NonZeroUsize;
use std::sync::Arc;

use effect::memory::MemoryError;
use effect::{Effect, effect, effect_map_error, effect_ref, effect_try_future, effect_try_sync};
use effect_server::{ByteFormData, ByteFormPolicy, Request, ServerError, decode_url_encoded_pairs};
use http::Method;

use crate::commands::{
    CommandInput, CommandInputHandle, ERR_INVALID_REQUEST, ERR_UNSUPPORTED_ACTION, InputBytes,
};
use crate::definitions::{
    RESOURCE_ACTION_DELETE, RESOURCE_ACTION_DRAFT, RESOURCE_ACTION_PUBLISH,
    RESOURCE_ACTION_TRANSLATE, RESOURCE_ACTION_UPDATE, RESOURCE_FILTER_SORT, Registry,
    ResourceAction, ResourceDefinition, ResourceFilterDefinition, ResourceFilterKey, ResourceKind,
    UnknownResourceKind,
};
use crate::forms::PreparedMergedForms;
use crate::queries::{
    PreparedDetailLimits, PreparedListLimits, QueryError, QueryService, ResourceDetailQuery,
    ResourceListQuery, check_request_bytes,
};

use super::bindings::Options;
use super::result::{
    CODE_INVALID_QUERY, CODE_INVALID_REQUEST, CODE_UNSUPPORTED_ACTION, ValidationCode,
    ValidationResult, invalid_validation_result_from_error, success_validation_result,
};

/// Explicit URL-encoded body and encoded-segment bounds for action-validation form parsing.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct ActionFormPolicy {
    /// URL-encoded body byte, field-count, and value bounds.
    pub urlencoded: ByteFormPolicy,
    /// Maximum encoded query segments examined per request.
    pub query_segments: NonZeroUsize,
    /// Maximum encoded URL-encoded body segments examined per request.
    pub body_segments: NonZeroUsize,
}

/// A validation workflow contract failure.
#[derive(Clone, Debug, Eq, PartialEq)]
pub enum ActionValidationError {
    /// The resource kind is not registered.
    UnknownResource(
        /// Unregistered resource-kind lookup failure.
        UnknownResourceKind,
    ),
    /// A malformed or incomplete request.
    InvalidRequest(
        /// Diagnostic detail describing the malformed request.
        String,
    ),
    /// Encoded query segment count exceeded the caller-configured policy limit.
    QuerySegmentLimitExceeded {
        /// Observed encoded query segment count.
        observed: usize,
        /// Caller-configured maximum query segment count.
        limit: NonZeroUsize,
    },
    /// Encoded URL-encoded body segment count exceeded the caller-configured policy limit.
    BodySegmentLimitExceeded {
        /// Caller-configured maximum body segment count.
        limit: NonZeroUsize,
    },
    /// List or detail query admission violated an explicit limit or memory bound.
    Query(
        /// Underlying query admission refusal.
        QueryError,
    ),
    /// An action the definition does not declare.
    UnsupportedAction(
        /// Action identifier absent from the resource definition.
        ResourceAction,
    ),
    /// A list-query filter key the definition does not declare.
    UnsupportedFilter(
        /// Filter key absent from the resource definition.
        ResourceFilterKey,
    ),
    /// A list-query value outside the declared allowed values.
    InvalidFilter(
        /// Diagnostic detail describing the disallowed filter value.
        String,
    ),
}

impl ActionValidationError {
    /// Construct a malformed-request contract failure from its diagnostic detail.
    fn invalid_request(detail: impl Into<String>) -> Self {
        Self::InvalidRequest(detail.into())
    }
}

impl fmt::Display for ActionValidationError {
    /// Format the action-validation contract failure for display.
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::UnknownResource(error) => fmt::Display::fmt(error, formatter),
            Self::InvalidRequest(detail) => write!(formatter, "{ERR_INVALID_REQUEST}: {detail}"),
            Self::QuerySegmentLimitExceeded { observed, limit } => write!(
                formatter,
                "{ERR_INVALID_REQUEST}: parse form: query segment count {observed} exceeds configured limit {limit}"
            ),
            Self::BodySegmentLimitExceeded { limit } => write!(
                formatter,
                "{ERR_INVALID_REQUEST}: parse form: body segment count exceeds configured limit {limit}"
            ),
            Self::Query(error) => write!(formatter, "{ERR_INVALID_REQUEST}: {error}"),
            Self::UnsupportedAction(action) => {
                write!(formatter, "{ERR_UNSUPPORTED_ACTION}: {action}")
            }
            Self::UnsupportedFilter(key) => {
                write!(formatter, "contentmgmt: unsupported filter: {key}")
            }
            Self::InvalidFilter(detail) => {
                write!(formatter, "contentmgmt: invalid filter value: {detail}")
            }
        }
    }
}

impl Error for ActionValidationError {
    /// Expose the underlying resource-lookup or query admission error when present.
    fn source(&self) -> Option<&(dyn Error + 'static)> {
        match self {
            Self::UnknownResource(error) => Some(error),
            Self::Query(error) => Some(error),
            Self::InvalidRequest(_)
            | Self::QuerySegmentLimitExceeded { .. }
            | Self::BodySegmentLimitExceeded { .. }
            | Self::UnsupportedAction(_)
            | Self::UnsupportedFilter(_)
            | Self::InvalidFilter(_) => None,
        }
    }
}

/// The cause of a rejected validation outcome.
#[derive(Clone, Debug)]
pub enum ActionValidationCause<E> {
    /// A workflow contract failure.
    Contract(
        /// Original action-validation contract failure.
        ActionValidationError,
    ),
    /// A consumer-supplied validator failure.
    Consumer(
        /// Original consumer-supplied validator failure.
        E,
    ),
}

impl<E> fmt::Display for ActionValidationCause<E>
where
    E: fmt::Display,
{
    /// Format the underlying contract or consumer rejection cause.
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Contract(error) => fmt::Display::fmt(error, formatter),
            Self::Consumer(error) => fmt::Display::fmt(error, formatter),
        }
    }
}

impl<E> Error for ActionValidationCause<E>
where
    E: Error + 'static,
{
    /// Expose the wrapped contract or consumer error as the error source.
    fn source(&self) -> Option<&(dyn Error + 'static)> {
        match self {
            Self::Contract(error) => Some(error),
            Self::Consumer(error) => Some(error),
        }
    }
}

/// An accepted action input.
#[derive(Clone)]
pub struct ActionValidationAccepted {
    /// Handle retaining the accepted command input.
    input: CommandInputHandle,
    /// Accepted validation result projection.
    result: ValidationResult,
}

impl ActionValidationAccepted {
    /// The parsed command-input identity.
    #[must_use]
    pub fn input(&self) -> CommandInputHandle {
        self.input.clone()
    }

    /// The accepted result.
    #[must_use]
    pub const fn result(&self) -> &ValidationResult {
        &self.result
    }

    /// Decompose the accepted outcome into its command input handle and result.
    fn into_parts(self) -> (CommandInputHandle, ValidationResult) {
        (self.input, self.result)
    }
}

/// A rejected action input.
#[derive(Clone)]
pub struct ActionValidationRejected<E> {
    /// Parsed command-input identity when decoding completed before rejection.
    input: Option<CommandInputHandle>,
    /// Invalid-form validation result projection.
    result: ValidationResult,
    /// Original contract or consumer failure responsible for rejection.
    cause: ActionValidationCause<E>,
}

impl<E> ActionValidationRejected<E> {
    /// The parsed command-input identity, when parsing completed before the rejection.
    #[must_use]
    pub fn input(&self) -> Option<CommandInputHandle> {
        self.input.clone()
    }

    /// The invalid-form result.
    #[must_use]
    pub const fn result(&self) -> &ValidationResult {
        &self.result
    }

    /// The rejection cause.
    #[must_use]
    pub const fn cause(&self) -> &ActionValidationCause<E> {
        &self.cause
    }
}

/// An outcome stopped by the result validator.
#[derive(Clone, Debug)]
pub struct ActionValidationStopped<E> {
    /// Validation result whose publication was stopped.
    result: ValidationResult,
    /// Failure returned by the consumer result validator.
    cause: E,
}

impl<E> ActionValidationStopped<E> {
    /// The result that failed validation.
    #[must_use]
    pub const fn result(&self) -> &ValidationResult {
        &self.result
    }

    /// The result-validator failure.
    #[must_use]
    pub const fn cause(&self) -> &E {
        &self.cause
    }
}

/// The closed validation outcome.
#[derive(Clone)]
pub enum ActionValidationOutcome<E> {
    /// The action input was accepted.
    Accepted(
        /// Accepted input identity and its validation result.
        ActionValidationAccepted,
    ),
    /// The action input was rejected with an invalid-form result.
    Rejected(
        /// Optional input identity, invalid-form result, and original rejection cause.
        ActionValidationRejected<E>,
    ),
    /// The result validator stopped publication.
    Stopped(
        /// Unpublished validation result and the consumer result-validator failure.
        ActionValidationStopped<E>,
    ),
}

impl<E> ActionValidationOutcome<E> {
    /// The projected validation result.
    #[must_use]
    pub const fn result(&self) -> &ValidationResult {
        match self {
            Self::Accepted(accepted) => accepted.result(),
            Self::Rejected(rejected) => rejected.result(),
            Self::Stopped(stopped) => stopped.result(),
        }
    }

    /// The parsed command-input identity, when one is retained by the outcome.
    #[must_use]
    pub fn input(&self) -> Option<CommandInputHandle> {
        match self {
            Self::Accepted(accepted) => Some(accepted.input()),
            Self::Rejected(rejected) => rejected.input(),
            Self::Stopped(_) => None,
        }
    }

    /// Consume the outcome into input identity, result and cause.
    #[must_use]
    pub fn into_projection(
        self,
    ) -> (
        Option<CommandInputHandle>,
        ValidationResult,
        Option<ActionValidationCause<E>>,
    ) {
        match self {
            Self::Accepted(accepted) => {
                let (input, result) = accepted.into_parts();
                (Some(input), result, None)
            }
            Self::Rejected(rejected) => (rejected.input, rejected.result, Some(rejected.cause)),
            Self::Stopped(stopped) => (
                None,
                stopped.result,
                Some(ActionValidationCause::Consumer(stopped.cause)),
            ),
        }
    }
}

/// Action validation with its report held by prepared result backing.
pub enum PreparedActionValidationOutcome<E> {
    /// Accepted input and its validation report.
    Accepted {
        /// Command input identity retained when decoding reached that stage.
        input: CommandInputHandle,
        /// Prepared validation report retaining its region-backed result lease.
        result: super::PreparedValidationResult,
    },
    /// Rejected input, report and original rejection cause.
    Rejected {
        /// Command input identity retained when decoding reached that stage.
        input: Option<CommandInputHandle>,
        /// Prepared validation report retaining its region-backed result lease.
        result: super::PreparedValidationResult,
        /// Original failure responsible for rejection or stopped publication.
        cause: ActionValidationCause<E>,
    },
    /// The result validator stopped publication.
    Stopped {
        /// Prepared validation report retaining its region-backed result lease.
        result: super::PreparedValidationResult,
        /// Original failure responsible for rejection or stopped publication.
        cause: E,
    },
}

/// Failure before publishing a prepared action validation outcome.
#[derive(Debug)]
pub enum PreparedActionValidationError<E> {
    /// Admission or result storage refused the operation.
    Memory(
        /// Original prepared admission or publication refusal.
        MemoryError,
    ),
    /// The existing validation workflow failed.
    Validation(
        /// Original contract or consumer validation cause.
        ActionValidationCause<E>,
    ),
}

/// Publish the closed action-validation result into an already admitted prepared result reservation.
fn prepare_action_outcome<E>(
    outcome: ActionValidationOutcome<E>,
    reservation: super::ValidationResultReservation,
) -> Result<PreparedActionValidationOutcome<E>, MemoryError> {
    Ok(match outcome {
        ActionValidationOutcome::Accepted(accepted) => {
            let (input, result) = accepted.into_parts();
            PreparedActionValidationOutcome::Accepted {
                input,
                result: reservation.publish(result)?,
            }
        }
        ActionValidationOutcome::Rejected(rejected) => PreparedActionValidationOutcome::Rejected {
            input: rejected.input,
            result: reservation.publish(rejected.result)?,
            cause: rejected.cause,
        },
        ActionValidationOutcome::Stopped(stopped) => PreparedActionValidationOutcome::Stopped {
            result: reservation.publish(stopped.result)?,
            cause: stopped.cause,
        },
    })
}

/// The W6 action-validation service.
pub struct ActionValidationService<E: Send + 'static, R: Send + Sync + 'static> {
    /// Registered resource definitions checked for action and filter validity.
    resources: Arc<dyn Registry + Send + Sync>,
    /// Optional query service admitting list and detail queries.
    queries: Option<QueryService>,
    /// Explicit URL-encoded body and query/body segment limits.
    form_policy: ActionFormPolicy,
    /// Consumer-supplied action bindings, validators, and path catalog.
    options: Options<CommandInput, E, R>,
    /// Optional prepared form and query input configuration.
    prepared_input: Option<Arc<PreparedValidationInput<E>>>,
}

/// Prepared form workspace, query limits, and typed capacity mapper used before action validation.
pub struct PreparedValidationInput<E> {
    /// Shared prepared merged form owner selected for validation input.
    pub(crate) storage: Arc<PreparedMergedForms>,
    /// List-query limits applied during prepared input admission.
    pub(crate) list: PreparedListLimits,
    /// Detail-query limits applied during prepared input admission.
    pub(crate) detail: PreparedDetailLimits,
    /// Map server/query admission refusal into the consumer error family.
    pub(crate) on_capacity: Arc<dyn Fn(ServerError) -> E + Send + Sync>,
}

impl<E: Send + 'static, R: Send + Sync + 'static> Clone for ActionValidationService<E, R> {
    /// Clone shared registry, query, binding, and prepared-input handles.
    fn clone(&self) -> Self {
        Self {
            resources: Arc::clone(&self.resources),
            queries: self.queries.clone(),
            form_policy: self.form_policy,
            options: self.options.clone(),
            prepared_input: self.prepared_input.clone(),
        }
    }
}

impl<E, R> ActionValidationService<E, R>
where
    E: Error + Send + 'static,
    R: Send + Sync + 'static,
{
    /// Construct the service.
    ///
    /// The definition registry is required. The optional query service preserves the
    /// absent-query branch: when absent, the command input carries zero queries.
    #[must_use]
    pub fn new(
        resources: Arc<dyn Registry + Send + Sync>,
        queries: Option<QueryService>,
        form_policy: ActionFormPolicy,
        options: Options<CommandInput, E, R>,
    ) -> Self {
        Self {
            resources,
            queries,
            form_policy,
            options,
            prepared_input: None,
        }
    }

    /// Attach prepared form and query input backing to this service.
    pub(crate) fn with_prepared_input(mut self, prepared: Arc<PreparedValidationInput<E>>) -> Self {
        self.prepared_input = Some(prepared);
        self
    }

    /// Validate that the definition declares an action.
    ///
    /// `translate` is accepted when widgets are declared or when the definition
    /// lists it; every other action is accepted exactly when the definition lists
    /// it.
    ///
    /// # Errors
    /// Returns an unknown-resource error or `UnsupportedAction` if the resource does not admit the action.
    pub fn validate_action(
        &self,
        kind: &ResourceKind,
        action: &ResourceAction,
    ) -> Result<(), ActionValidationError> {
        let definition = self
            .resources
            .definition(kind)
            .map_err(ActionValidationError::UnknownResource)?;
        if action.as_str() == RESOURCE_ACTION_TRANSLATE && !definition.widgets.is_empty() {
            return Ok(());
        }
        if definition.actions.with(|actions| actions.contains(action)) {
            Ok(())
        } else {
            Err(ActionValidationError::UnsupportedAction(action.clone()))
        }
    }

    /// Validate an admitted list query against the definition's filters.
    ///
    /// # Errors
    /// Returns an unknown-resource error or a query/filter validation error for the resource definition.
    pub fn validate_list_query(
        &self,
        kind: &ResourceKind,
        query: &ResourceListQuery,
    ) -> Result<(), ActionValidationError> {
        let definition = self
            .resources
            .definition(kind)
            .map_err(ActionValidationError::UnknownResource)?;
        validate_list_query_definition(&definition, query)
    }

    /// Validate a create request.
    pub fn validate_create(
        &self,
        request: Option<&Request>,
        kind: &ResourceKind,
    ) -> Effect<ActionValidationOutcome<E>, ActionValidationCause<E>, R>
    where
        R: Send + Sync + 'static,
    {
        self.validate_action_input(
            request,
            kind,
            &ResourceAction::new(crate::definitions::RESOURCE_ACTION_CREATE),
        )
    }

    /// Validate an update request.
    pub fn validate_update(
        &self,
        request: Option<&Request>,
        kind: &ResourceKind,
    ) -> Effect<ActionValidationOutcome<E>, ActionValidationCause<E>, R>
    where
        R: Send + Sync + 'static,
    {
        self.validate_action_input(request, kind, &ResourceAction::new(RESOURCE_ACTION_UPDATE))
    }

    /// Run the workflow for one action and project its outcome.
    pub fn validate_action_input(
        &self,
        request: Option<&Request>,
        kind: &ResourceKind,
        action: &ResourceAction,
    ) -> Effect<ActionValidationOutcome<E>, ActionValidationCause<E>, R>
    where
        R: Send + Sync + 'static,
    {
        let service = self.clone();
        let request = match request.map(Request::try_clone).transpose() {
            Ok(request) => request,
            Err(error) => return effect::effect_die! { defect: effect::Defect::from(error), },
        };
        let kind = kind.clone();
        let action = action.clone();
        effect! {
            let service = service.clone();
            let kind = kind.clone();
            let action = action.clone();
            let request = match request.as_ref().map(Request::try_clone).transpose() { Ok(request) => request, Err(error) => effect::effect_die! { defect: effect::Defect::from(error), }? };
            match service.validate_action(&kind, &action) {
                Err(error) => service.rejected(
                    None,
                    &action,
                    ValidationCode::from(CODE_UNSUPPORTED_ACTION),
                    ActionValidationCause::Contract(error),
                ),
                Ok(()) => {
                    let built = effect! { either; program: service.input_effect(request.as_ref(), &kind, &action), }?;
                    match built {
                        Err(error @ ActionValidationCause::Consumer(_)) => effect_try_sync! {
                            once;
                            body: move || Err(error),
                        }?,
                        Err(error) => service.rejected(
                            None,
                            &action,
                            ValidationCode::from(CODE_INVALID_REQUEST),
                            error,
                        ),
                        Ok(input) => {
                            let input = CommandInputHandle::new(input);
                            service.finish_effect(input, request.as_ref(), &kind, &action)?
                        }
                    }
                }
            }
        }
    }

    /// Reserve issue, argument and byte storage before invoking action validation.
    ///
    /// The existing binder and validator contracts produce the original typed
    /// outcome. Its projection publishes into the held cell before mutation callers
    /// can consume it. Caller-owned validator payloads retain their normal ownership.
    pub fn validate_action_input_prepared(
        &self,
        request: Option<&Request>,
        kind: &ResourceKind,
        action: &ResourceAction,
        results: Arc<super::PreparedValidationResults>,
    ) -> Effect<PreparedActionValidationOutcome<E>, PreparedActionValidationError<E>, R> {
        let service = self.clone();
        let request = match request.map(Request::try_clone).transpose() {
            Ok(request) => request,
            Err(error) => {
                return effect::effect_from_result! { once; result: Err(PreparedActionValidationError::Memory(error)), };
            }
        };
        let kind = kind.clone();
        let action = action.clone();
        effect! {
            let service = service.clone();
            let kind = kind.clone();
            let action = action.clone();
            let results = results.clone();
            let request = match request.as_ref().map(Request::try_clone).transpose() { Ok(request) => request, Err(error) => effect::effect_from_result! { once; result: Err(PreparedActionValidationError::Memory(error)), }? };
            let reservation = effect_try_sync! {
                body { results.reserve() }, on_error: PreparedActionValidationError::Memory,
            }?;
            let outcome = effect_map_error! {
                program: service.validate_action_input(request.as_ref(), &kind, &action),
                map: PreparedActionValidationError::Validation,
            }?;
            effect_try_sync! {
                once;
                body: move || prepare_action_outcome(outcome, reservation),
                on_error: PreparedActionValidationError::Memory,
            }?
        }
    }

    /// Build the command-input acquisition effect on either the ordinary or prepared path.
    fn input_effect(
        &self,
        request: Option<&Request>,
        kind: &ResourceKind,
        action: &ResourceAction,
    ) -> Effect<CommandInput, ActionValidationCause<E>, R>
    where
        R: Send + Sync + 'static,
    {
        self.prepared_input.as_ref().map_or_else(|| effect_map_error! {
            program: build_command_input(self.queries.clone(), request, kind, action, self.form_policy),
            map: ActionValidationCause::Contract,
        }, |prepared| build_prepared_command_input(
            self.queries.clone(), request, kind, action, self.form_policy, prepared.clone()
        ))
    }

    /// Run query, detail-target, command-input, resource, and result validators in order.
    fn finish_effect(
        &self,
        input: CommandInputHandle,
        request: Option<&Request>,
        kind: &ResourceKind,
        action: &ResourceAction,
    ) -> Effect<ActionValidationOutcome<E>, ActionValidationCause<E>, R>
    where
        R: Send + Sync + 'static,
    {
        let service = self.clone();
        let input_handle = input.clone();
        let request = match request.map(Request::try_clone).transpose() {
            Ok(request) => request,
            Err(error) => return effect::effect_die! { defect: effect::Defect::from(error), },
        };
        let kind = kind.clone();
        let action = action.clone();
        effect! {
            let service = service.clone();
            let input = input.clone();
            let input_handle = input_handle.clone();
            let kind = kind.clone();
            let action = action.clone();
            let guard_service = service.clone();
            let guard_input = input_handle.clone();
            let guard_kind = kind.clone();
            let guard_action = action.clone();
            let captured_request = request.as_ref().map(Request::try_clone).transpose();
            let early = effect_ref! {
                in_place;
                reference: input,
                modify: move |value| guard_service.finish_in_place(value, guard_input.clone(), &guard_kind, &guard_action),
            }?;
            let request = match captured_request { Ok(request) => request, Err(error) => effect::effect_die! { defect: effect::Defect::from(error), }? };
            if let Some(outcome) = early {
                outcome
            } else if let Some(validator) = service.options.bindings.get(&kind, &action) {
                if let Some(request) = request.as_ref() {
                    let result = effect_map_error! {
                        program: validator(request, input_handle.clone()),
                        map: ActionValidationCause::Consumer,
                    };
                    let result = effect! { either; program: result, }?;
                    match result {
                        Ok(()) => service.accepted(input_handle, &action),
                        Err(cause) => service.rejected(Some(input_handle), &action, ValidationCode::from(CODE_INVALID_REQUEST), cause),
                    }
                } else {
                    service.rejected(Some(input_handle), &action, ValidationCode::from(CODE_INVALID_REQUEST), ActionValidationCause::Contract(ActionValidationError::invalid_request("request is nil")))
                }
            } else {
                service.accepted(input_handle, &action)
            }
        }
    }

    /// Execute synchronous in-place validation stages against the mutable command input.
    fn finish_in_place(
        &self,
        input: &mut CommandInput,
        input_handle: CommandInputHandle,
        kind: &ResourceKind,
        action: &ResourceAction,
    ) -> Option<ActionValidationOutcome<E>> {
        if let Err(error) = self.validate_list_query(kind, &input.list_query) {
            return Some(self.rejected(
                Some(input_handle),
                action,
                ValidationCode::from(CODE_INVALID_QUERY),
                ActionValidationCause::Contract(error),
            ));
        }
        if missing_detail_target(action, &input.detail_query) {
            return Some(self.rejected(
                Some(input_handle),
                action,
                ValidationCode::from(CODE_INVALID_REQUEST),
                ActionValidationCause::Contract(ActionValidationError::invalid_request(
                    "missing detail target",
                )),
            ));
        }
        if let Some(validate) = self.options.validators.command_input.as_ref()
            && let Err(error) = validate(input)
        {
            return Some(self.rejected(
                Some(input_handle),
                action,
                ValidationCode::from(CODE_INVALID_REQUEST),
                ActionValidationCause::Consumer(error),
            ));
        }

        None
    }

    /// Finalize an accepted action outcome after running the optional result validator.
    fn accepted(
        &self,
        input_handle: CommandInputHandle,
        action: &ResourceAction,
    ) -> ActionValidationOutcome<E> {
        let result = success_validation_result(action.clone());
        if let Some(validate) = self.options.validators.validation_result.as_ref()
            && let Err(error) = validate(&result)
        {
            return ActionValidationOutcome::Stopped(ActionValidationStopped {
                result,
                cause: error,
            });
        }
        ActionValidationOutcome::Accepted(ActionValidationAccepted {
            input: input_handle,
            result,
        })
    }

    /// Finalize a rejected action outcome after running the optional result validator.
    fn rejected(
        &self,
        input: Option<CommandInputHandle>,
        action: &ResourceAction,
        code: ValidationCode,
        cause: ActionValidationCause<E>,
    ) -> ActionValidationOutcome<E> {
        let result = match &cause {
            ActionValidationCause::Contract(error) => {
                invalid_validation_result_from_error(action.clone(), code, Some(error))
            }
            ActionValidationCause::Consumer(error) => {
                invalid_validation_result_from_error(action.clone(), code, Some(error))
            }
        };
        if let Some(validate) = self.options.validators.validation_result.as_ref()
            && let Err(error) = validate(&result)
        {
            return ActionValidationOutcome::Stopped(ActionValidationStopped {
                result,
                cause: error,
            });
        }
        ActionValidationOutcome::Rejected(ActionValidationRejected {
            input,
            result,
            cause,
        })
    }
}

/// Validate pagination, sort, and single/multi-value filters against a resource definition.
fn validate_list_query_definition(
    definition: &ResourceDefinition,
    query: &ResourceListQuery,
) -> Result<(), ActionValidationError> {
    if query.page < 1 || query.page_size < 1 {
        return Err(ActionValidationError::InvalidFilter(
            "invalid pagination".to_owned(),
        ));
    }
    let filter_definitions: BTreeMap<ResourceFilterKey, ResourceFilterDefinition> = definition
        .filters
        .to_vec()
        .into_iter()
        .map(|filter| (filter.key.clone(), filter))
        .collect();

    if !query.sort.trim().is_empty()
        && let Some(filter) = filter_definitions.get(&ResourceFilterKey::new(RESOURCE_FILTER_SORT))
        && !filter.allowed.is_empty()
        && !filter.allowed.with(|allowed| {
            allowed
                .iter()
                .any(|allowed| allowed.as_str().as_bytes() == query.sort.as_bytes())
        })
    {
        return Err(ActionValidationError::InvalidFilter(format!(
            "{}={}",
            filter.key,
            crate::byte_text::encoding_text(query.sort.as_bytes())
        )));
    }
    for (key, value) in &query.filters {
        let Some(filter) = filter_definitions.get(key) else {
            return Err(ActionValidationError::UnsupportedFilter(key.clone()));
        };
        if !value.trim().is_empty()
            && !filter.allowed.is_empty()
            && !filter.allowed.with(|allowed| {
                allowed
                    .iter()
                    .any(|allowed| allowed.as_str().as_bytes() == value.as_bytes())
            })
        {
            return Err(ActionValidationError::InvalidFilter(format!(
                "{}={}",
                filter.key,
                crate::byte_text::encoding_text(value.as_bytes())
            )));
        }
    }
    for (key, values) in &query.filter_values {
        let Some(filter) = filter_definitions.get(key) else {
            return Err(ActionValidationError::UnsupportedFilter(key.clone()));
        };
        for value in values {
            let value = value.trim();
            if !value.is_empty()
                && !filter.allowed.is_empty()
                && !filter.allowed.with(|allowed| {
                    allowed
                        .iter()
                        .any(|allowed| allowed.as_str().as_bytes() == value.as_bytes())
                })
            {
                return Err(ActionValidationError::InvalidFilter(format!(
                    "{}={}",
                    filter.key,
                    crate::byte_text::encoding_text(value.as_bytes())
                )));
            }
        }
    }
    Ok(())
}

/// Report whether an action requires a detail target that is absent from `detail`.
fn missing_detail_target(action: &ResourceAction, detail: &ResourceDetailQuery) -> bool {
    let target_action = action.as_str() == RESOURCE_ACTION_UPDATE
        || action.as_str() == RESOURCE_ACTION_DELETE
        || action.as_str() == RESOURCE_ACTION_PUBLISH
        || action.as_str() == RESOURCE_ACTION_DRAFT;
    target_action
        && detail.id.trim().is_empty()
        && detail.slug.trim().is_empty()
        && detail.parent.trim().is_empty()
}

/// Build a command input from one request.
///
/// The request's merged form map supplies the command form values as exact bytes
/// (body values first by byte key, then query values, first value per key, Unicode
/// whitespace trimmed at the value boundaries). The optional query service supplies
/// admitted list/detail queries; absent, both are zero values. A body or query parse
/// failure is an invalid request: a raw semicolon, malformed escape or byte/count
/// bound violation is never admitted, while valid decoded non-UTF8 bytes are data.
pub fn build_command_input<R>(
    query_service: Option<QueryService>,
    request: Option<&Request>,
    kind: &ResourceKind,
    action: &ResourceAction,
    form_policy: ActionFormPolicy,
) -> Effect<CommandInput, ActionValidationError, R>
where
    R: Send + Sync + 'static,
{
    build_command_input_from_form(query_service, request, kind, action, form_policy, None)
}

/// Build with an optional already initialized merged form owned by the caller.
///
/// A supplied map is authoritative, including mutations and prior partial results;
/// neither body nor query form parsing is repeated. Query admission is unchanged.
pub fn build_command_input_from_form<R>(
    query_service: Option<QueryService>,
    request: Option<&Request>,
    kind: &ResourceKind,
    action: &ResourceAction,
    form_policy: ActionFormPolicy,
    initialized_form: Option<ByteFormData>,
) -> Effect<CommandInput, ActionValidationError, R>
where
    R: Send + Sync + 'static,
{
    let initialized_form = initialized_form.map(Arc::new);
    let request = match request.map(Request::try_clone).transpose() {
        Ok(request) => request,
        Err(error) => return effect::effect_die! { defect: effect::Defect::from(error), },
    };
    let kind = kind.clone();
    let action = action.clone();
    effect! {
        let initialized_form = initialized_form.clone();
        let kind = kind.clone();
        let action = action.clone();
        let query_service = query_service.clone();
        let request = match request.as_ref().map(Request::try_clone).transpose() { Ok(request) => request, Err(error) => effect::effect_die! { defect: effect::Defect::from(error), }? };
        let request = match request {
            Some(request) => request,
            None => failed_value::<Request, R>("request is nil")?,
        };
        let (body, query_values, request) = match initialized_form.as_ref() {
            Some(_) => (None, BTreeMap::new(), request),
            None => {
            let body_capture = request.try_clone();
            let query_capture = request.try_clone();
            let body_request = match body_capture { Ok(request) => request, Err(error) => effect::effect_die! { defect: effect::Defect::from(error), }? };
            let query_request = match query_capture { Ok(request) => request, Err(error) => effect::effect_die! { defect: effect::Defect::from(error), }? };
            let body = effect_try_future! {
                once;
                body: move |_| async move { read_validation_body(&body_request, form_policy).await },
                on_error: move |error| map_body_parse_error(&error, form_policy.body_segments),
            }?;
            let query_values = effect_try_sync! {
                once;
                body: move || query_form_values(&query_request, form_policy.query_segments),
            }?;
                (body, query_values, request)
            }
        };
        let list_query = match query_service.as_ref() {
            Some(service) => effect_map_error! {
                program: service.list_query::<R>(&request, &kind),
                map: ActionValidationError::Query,
            }?,
            None => ResourceListQuery::default(),
        };
        let detail_query = match query_service.as_ref() {
            Some(service) => effect_map_error! {
                program: service.detail_query::<R>(&request, &kind),
                map: ActionValidationError::Query,
            }?,
            None => ResourceDetailQuery::default(),
        };
        CommandInput {
            kind,
            action,
            list_query,
            detail_query,
            form_values: merged_form_values(
                initialized_form.as_deref().or(body.as_ref()),
                &query_values,
            ),
        }
    }
}

/// Build a command input from prepared form storage and explicit list/detail query limits.
fn build_prepared_command_input<E, R>(
    queries: Option<QueryService>,
    request: Option<&Request>,
    kind: &ResourceKind,
    action: &ResourceAction,
    form_policy: ActionFormPolicy,
    prepared: Arc<PreparedValidationInput<E>>,
) -> Effect<CommandInput, ActionValidationCause<E>, R>
where
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    let request = match request.map(Request::try_clone).transpose() {
        Ok(request) => request,
        Err(error) => return effect::effect_die! { defect: effect::Defect::from(error), },
    };
    let kind = kind.clone();
    let action = action.clone();
    let capacity = prepared.on_capacity.clone();
    effect_try_future! {
        body: move |_| {
            let prepared = prepared.clone();
            let request = request.as_ref().map(Request::try_clone).transpose();
            let kind = kind.clone();
            let action = action.clone();
            let queries = queries.clone();
            async move {
                let request = request.map_err(ServerError::Memory)?.ok_or_else(|| ServerError::Invalid("request is nil".into()))?;
                check_request_bytes(&request, prepared.list.request)?;
                check_request_bytes(&request, prepared.detail.request)?;
                let form = prepared.storage.read_validation(&request, form_policy.urlencoded).await?;
                if let Some(diagnostic) = form.validation_diagnostic() {
                    return Err(ServerError::Invalid(diagnostic.to_string()));
                }
                let (list_query, detail_query) = match queries {
                    Some(queries) => queries.admit_prepared(
                        &request, &kind, &form, prepared.list, prepared.detail
                    )?,
                    None => (ResourceListQuery::default(), ResourceDetailQuery::default()),
                };
                let mut form_values = BTreeMap::new();
                let mut prior = None;
                for (key, value) in form.validation_pairs() {
                    if prior == Some(key) {
                        continue;
                    }
                    prior = Some(key);
                    form_values.insert(InputBytes::from(key), InputBytes::from(trim_unicode_whitespace(value)));
                }
                Ok(CommandInput { kind, action, list_query, detail_query, form_values })
            }
        },
        on_error: move |error| {
            if matches!(&error, ServerError::Memory(_) | ServerError::Limit(_)) {
                ActionValidationCause::Consumer(capacity(error))
            } else {
                ActionValidationCause::Contract(ActionValidationError::invalid_request(format!("parse form: {error}")))
            }
        },
    }
}

/// Read first values from a caller-owned initialized merged form without reparsing.
#[must_use]
pub fn form_values_from_form(form: &ByteFormData) -> BTreeMap<InputBytes, InputBytes> {
    untrimmed_form_values(Some(form), &BTreeMap::new())
}

/// Read the request's untrimmed merged form values as exact bytes.
///
/// An absent request yields an empty map; body or query parse failures and
/// segment-limit refusals fail explicitly with [`ActionValidationError`].
pub fn form_values<R>(
    request: Option<&Request>,
    form_policy: ActionFormPolicy,
) -> Effect<BTreeMap<InputBytes, InputBytes>, ActionValidationError, R>
where
    R: Send + Sync + 'static,
{
    let request = match request.map(Request::try_clone).transpose() {
        Ok(request) => request,
        Err(error) => return effect::effect_die! { defect: effect::Defect::from(error), },
    };
    effect! {
        let request = match request.as_ref().map(Request::try_clone).transpose() { Ok(request) => request, Err(error) => effect::effect_die! { defect: effect::Defect::from(error), }? };
        match request {
            None => BTreeMap::new(),
            Some(request) => {
                let body_request = match request.try_clone() { Ok(request) => request, Err(error) => effect::effect_die! { defect: effect::Defect::from(error), }? };
                let body = effect_try_future! {
                    once;
                    body: move |_| async move { read_validation_body(&body_request, form_policy).await },
                    on_error: move |error| map_body_parse_error(&error, form_policy.body_segments),
                }?;
                let query_values = effect_try_sync! {
                    once;
                    body: move || query_form_values(&request, form_policy.query_segments),
                }?;
                untrimmed_form_values(body.as_ref(), &query_values)
            }
        }
    }
}

/// Map a URL-encoded body parsing failure into a typed action-validation error.
fn map_body_parse_error(error: &ServerError, body_segments: NonZeroUsize) -> ActionValidationError {
    if matches!(error, ServerError::Limit(reason) if reason == "form segments") {
        ActionValidationError::BodySegmentLimitExceeded {
            limit: body_segments,
        }
    } else {
        ActionValidationError::invalid_request(format!("parse form: {error}"))
    }
}

/// Parse URL query pairs under the caller's explicit encoded-segment limit.
fn query_form_values(
    request: &Request,
    max_segments: NonZeroUsize,
) -> Result<BTreeMap<InputBytes, Vec<InputBytes>>, ActionValidationError> {
    let Some(query) = request.uri().query().filter(|query| !query.is_empty()) else {
        return Ok(BTreeMap::new());
    };
    let observed = query.as_bytes().split(|byte| *byte == b'&').count();
    if observed > max_segments.get() {
        return Err(ActionValidationError::QuerySegmentLimitExceeded {
            observed,
            limit: max_segments,
        });
    }
    let decoded = decode_url_encoded_pairs(query.as_bytes(), true)
        .map_err(|error| ActionValidationError::invalid_request(format!("parse form: {error}")))?;
    Ok(decoded
        .into_iter()
        .map(|(key, values)| {
            (
                InputBytes::from(key),
                values.into_iter().map(InputBytes::from).collect(),
            )
        })
        .collect())
}

/// Lift an invalid-request failure into a typed one-shot effect.
fn failed_value<A, R>(detail: &str) -> Effect<A, ActionValidationError, R>
where
    A: Send + 'static,
    R: Send + Sync + 'static,
{
    let error = ActionValidationError::invalid_request(detail);
    effect_try_sync! {
        once;
        body: move || {
            let value: Result<A, ActionValidationError> = Err(error);
            value
        },
    }
}

/// Report whether the request method carries a URL-encoded form body.
fn reads_body_form(request: &Request) -> bool {
    matches!(
        request.method(),
        &Method::POST | &Method::PUT | &Method::PATCH
    )
}

/// Read an optional URL-encoded request body under the caller's explicit body and segment policy.
async fn read_validation_body(
    request: &Request,
    policy: ActionFormPolicy,
) -> Result<Option<ByteFormData>, ServerError> {
    if let Some(values) = request.peek_completed_form_fields() {
        return Ok(Some(values));
    }
    if !reads_body_form(request) {
        return Ok(None);
    }
    let raw = request
        .headers()
        .get(http::header::CONTENT_TYPE)
        .map_or(&b""[..], |v| v.as_bytes());
    let (urlencoded, diagnostic) = crate::form_media::form_media_type(raw);
    let values = if urlencoded {
        let body = match request
            .read_partial_byte_form_with_segment_limit(
                policy.urlencoded,
                Some(policy.body_segments),
            )
            .await
        {
            Ok(body) => body,
            Err(error) => {
                if matches!(error, ServerError::Limit(_)) {
                    return Err(error);
                }
                if let Some(diagnostic) = diagnostic {
                    return Err(ServerError::Invalid(diagnostic.into()));
                }
                return Err(error);
            }
        };
        if let Some(error) = diagnostic {
            return Err(ServerError::Invalid(error.into()));
        }
        if let Some(error) = &body.diagnostic {
            if let ServerError::Limit(reason) = error {
                return Err(ServerError::Limit(reason.clone()));
            }
            return Err(ServerError::Invalid(format!("parse form: {error}")));
        }
        Some(ByteFormData {
            values: Arc::try_unwrap(body)
                .map_or_else(|shared| shared.values.clone(), |owned| owned.values),
        })
    } else {
        None
    };
    if let Some(error) = diagnostic {
        return Err(ServerError::Invalid(error.into()));
    }
    Ok(values)
}

/// Merge body-before-query first values while trimming Unicode whitespace at value boundaries.
fn merged_form_values(
    body: Option<&ByteFormData>,
    query: &BTreeMap<InputBytes, Vec<InputBytes>>,
) -> BTreeMap<InputBytes, InputBytes> {
    collect_first_form_values(body, query, true)
}

/// Merge body-before-query first values without trimming whitespace.
fn untrimmed_form_values(
    body: Option<&ByteFormData>,
    query: &BTreeMap<InputBytes, Vec<InputBytes>>,
) -> BTreeMap<InputBytes, InputBytes> {
    collect_first_form_values(body, query, false)
}

/// Collect the first body or query value per field key, optionally trimming Unicode whitespace.
fn collect_first_form_values(
    body: Option<&ByteFormData>,
    query: &BTreeMap<InputBytes, Vec<InputBytes>>,
    trim: bool,
) -> BTreeMap<InputBytes, InputBytes> {
    let project = |bytes: &[u8]| {
        if trim {
            InputBytes::from(trim_unicode_whitespace(bytes))
        } else {
            InputBytes::from(bytes)
        }
    };
    let mut values = BTreeMap::new();
    if let Some(body) = body {
        for (key, body_values) in &body.values {
            let first = body_values.first().map_or_else(
                || {
                    query
                        .get(key.as_slice())
                        .and_then(|query_values| query_values.first())
                        .map_or_else(InputBytes::default, |value| project(value.as_bytes()))
                },
                |value| project(value.as_slice()),
            );
            values.insert(InputBytes::from(key.as_slice()), first);
        }
    }
    for (key, query_values) in query {
        if body.is_some_and(|body| body.values.contains_key(key.as_bytes())) {
            continue;
        }
        let first = query_values
            .first()
            .map_or_else(InputBytes::default, |value| project(value.as_bytes()));
        values.insert(key.clone(), first);
    }
    values
}

/// Trim Unicode whitespace at both byte boundaries without converting the data.
///
/// Only a valid text rune that is whitespace is removed. An invalid byte sequence
/// is preserved as a non-whitespace boundary.
pub fn trim_unicode_whitespace(bytes: &[u8]) -> &[u8] {
    let mut trimmed = bytes;
    while let Some((character, size)) = first_text_rune(trimmed) {
        if !character.is_whitespace() {
            break;
        }
        let Some((_, tail)) = trimmed.split_at_checked(size) else {
            break;
        };
        trimmed = tail;
    }
    while let Some((character, size)) = last_text_rune(trimmed) {
        if !character.is_whitespace() {
            break;
        }
        let Some(end) = trimmed.len().checked_sub(size) else {
            break;
        };
        let Some((head, _)) = trimmed.split_at_checked(end) else {
            break;
        };
        trimmed = head;
    }
    trimmed
}

/// Exclusive upper bound of single-byte ASCII UTF-8 code units (RFC 3629).
const UTF8_ASCII_LIMIT: u8 = 0x80;
/// Maximum byte width of one encoded UTF-8 scalar value (RFC 3629).
const UTF8_MAX_SCALAR_BYTES: usize = 4;

/// Decode the leading UTF-8 scalar and its byte width, if valid.
fn first_text_rune(bytes: &[u8]) -> Option<(char, usize)> {
    let first = *bytes.first()?;
    if first < UTF8_ASCII_LIMIT {
        return Some((char::from(first), 1));
    }
    for width in 2..=UTF8_MAX_SCALAR_BYTES {
        if bytes.len() < width {
            break;
        }
        if let Ok(text) = std::str::from_utf8(bytes.get(..width)?) {
            let mut characters = text.chars();
            if let (Some(character), None) = (characters.next(), characters.next()) {
                return Some((character, width));
            }
        }
    }
    None
}

/// Decode the trailing UTF-8 scalar and its byte width, if valid.
fn last_text_rune(bytes: &[u8]) -> Option<(char, usize)> {
    let last = *bytes.last()?;
    if last < UTF8_ASCII_LIMIT {
        return Some((char::from(last), 1));
    }
    for width in 2..=UTF8_MAX_SCALAR_BYTES {
        if bytes.len() < width {
            break;
        }
        if let Ok(text) = std::str::from_utf8(bytes.get(bytes.len().checked_sub(width)?..)?) {
            let mut characters = text.chars();
            if let (Some(character), None) = (characters.next(), characters.next()) {
                return Some((character, width));
            }
        }
    }
    None
}
