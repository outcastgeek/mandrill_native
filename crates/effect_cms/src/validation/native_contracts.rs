//! Native caller contracts and typed DTO preparation. Consumers supply codecs;
//! this owner routes selectors and reports issues without a foreign schema runtime.
use super::{
    BUILTIN_CONTRACT_SELECTORS, BuiltinContractError, CODE_INVALID_REQUEST,
    PreparedValidationResult, PreparedValidationResults, ValidationArgument, ValidationResult,
    builtin_contract, is_builtin_contract_selector,
};
use effect::memory::MemoryError;
use effect::{
    Effect, JsonValue, ParseContext, PureCodec, SchemaIssue, SchemaPolicy, effect_try_sync,
};
use std::num::NonZeroU8;
use std::{collections::BTreeMap, error::Error, fmt, sync::Arc};

/// One immutable native selector set, prepared by its owning application.
#[derive(Clone, Default)]
pub struct NativeContractValidator {
    /// Prepared native codecs indexed by their exact contract selector.
    contracts: BTreeMap<String, PureCodec<JsonValue, JsonValue>>,
}
impl NativeContractValidator {
    /// Supply caller-native contracts without interpreting filesystem schema text.
    #[must_use]
    pub const fn new(contracts: BTreeMap<String, PureCodec<JsonValue, JsonValue>>) -> Self {
        Self { contracts }
    }
    /// Prepare the builtin set under the application's explicit construction policy.
    ///
    /// # Errors
    /// Returns the first built-in contract schema-construction error.
    pub fn builtin(policy: effect::ParsePolicy) -> Result<Self, BuiltinContractError> {
        BUILTIN_CONTRACT_SELECTORS
            .iter()
            .map(|selector| {
                builtin_contract(selector, policy).map(|codec| ((*selector).to_owned(), codec))
            })
            .collect::<Result<BTreeMap<_, _>, _>>()
            .map(Self::new)
    }
    /// Validate a document with shared invocation paths and budgets.
    ///
    /// # Errors
    /// Returns a missing-selector error or the document/context contract validation error.
    pub fn validate(
        &self,
        selector: &str,
        document: &JsonValue,
        context: &ParseContext,
    ) -> Result<(), NativeContractError> {
        let codec = self
            .contracts
            .get(selector)
            .ok_or_else(|| NativeContractError::MissingSelector(selector.to_owned()))?;
        context
            .check_json(document)
            .and_then(|()| codec.decode_ref_in(document, context).map(|_| ()))
            .map_err(|issue| {
                NativeContractError::Contract(BuiltinContractError::invalid(selector, issue))
            })
    }

    /// Validate a borrowed document with prepared issue backing and publication.
    /// A rejected document retains both the original schema issue and the prepared
    /// normalized projection. The caller owns the supplied document representation.
    ///
    /// # Errors
    /// Returns a missing-selector or prepared issue/output admission/publication error. A schema rejection is returned as `Ok(Some(...))`.
    pub fn validate_prepared(
        &self,
        selector: &str,
        document: &JsonValue,
        context: &ParseContext,
        outputs: &PreparedValidationResults,
        group_depth: NonZeroU8,
    ) -> Result<Option<PreparedNativeContractRejection>, PreparedNativeContractError> {
        let codec = self
            .contracts
            .get(selector)
            .ok_or(PreparedNativeContractError::MissingSelector)?;
        if context.issue_memory().is_none() {
            return Err(PreparedNativeContractError::Memory(
                MemoryError::UnsupportedRunContract,
            ));
        }
        let output = outputs
            .reserve()
            .map_err(PreparedNativeContractError::Memory)?;
        let validated = context
            .check_json(document)
            .and_then(|()| codec.decode_ref_in(document, context).map(|_| ()));
        match validated {
            Ok(()) => Ok(None),
            Err(cause) => {
                let report = output
                    .publish_schema_rejection("", CODE_INVALID_REQUEST, &cause, group_depth)
                    .map_err(PreparedNativeContractError::Memory)?;
                Ok(Some(PreparedNativeContractRejection { cause, report }))
            }
        }
    }
    /// Parse serialized input and validate using one supplied context.
    ///
    /// # Errors
    /// Returns a missing-selector, JSON parsing, policy, or contract validation error.
    pub fn validate_serialized(
        &self,
        selector: &str,
        text: &str,
        context: &ParseContext,
    ) -> Result<(), NativeContractError> {
        let codec = self
            .contracts
            .get(selector)
            .ok_or_else(|| NativeContractError::MissingSelector(selector.to_owned()))?;
        codec
            .parse_str_in(text, context)
            .map(|_| ())
            .map_err(|issue| {
                NativeContractError::Contract(BuiltinContractError::invalid(selector, issue))
            })
    }
    /// Prepare a typed value through its declared native codec and validate it.
    ///
    /// # Errors
    /// Returns a document encoding, missing-selector, policy, or contract validation error.
    pub fn validate_typed<A: Send + 'static>(
        &self,
        selector: &str,
        value: &A,
        preparation: &NativeContractDocument<A>,
        context: &ParseContext,
    ) -> Result<(), NativeContractError> {
        let document = preparation
            .codec
            .encode_ref_in(value, context)
            .map_err(|issue| {
                NativeContractError::Contract(BuiltinContractError::invalid(selector, issue))
            })?;
        self.validate(selector, &document, context)
    }
    /// Build a reusable lazy validation; each execution has fresh counters.
    pub fn validate_effect<R: Send + Sync + 'static>(
        &self,
        selector: String,
        document: JsonValue,
        policy: SchemaPolicy,
    ) -> Effect<(), NativeContractError, R> {
        let validator = self.clone();
        effect_try_sync! { body: move || validator.validate(&selector, &document, &ParseContext::new(policy)), }
    }
}

/// A rejected native contract with its original schema cause and bounded CMS report.
pub struct PreparedNativeContractRejection {
    /// Original schema rejection retained with its native paths and issue details.
    pub cause: SchemaIssue,
    /// Prepared normalized CMS validation report retaining its bounded publication storage.
    pub report: PreparedValidationResult,
}

/// Failure to resolve or run the prepared native contract.
#[derive(Debug)]
pub enum PreparedNativeContractError {
    /// No prepared codec exists for the requested selector.
    MissingSelector,
    /// Prepared issue or report storage could not admit or publish the validation attempt.
    Memory(
        /// Memory refusal while admitting or writing validation data.
        MemoryError,
    ),
}

impl fmt::Display for PreparedNativeContractError {
    /// Display the underlying validation failure or missing-selector/input diagnostic.
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::MissingSelector => formatter.write_str("validate schema: missing selector"),
            Self::Memory(error) => error.fmt(formatter),
        }
    }
}

impl Error for PreparedNativeContractError {}
/// Typed preparation uses the application's real codec, not reflection or guessed fields.
pub struct NativeContractDocument<A: Send + 'static> {
    /// Application-supplied typed encoder used to produce the JSON validation document.
    codec: PureCodec<A, JsonValue>,
}
impl<A: Send + 'static> NativeContractDocument<A> {
    #[must_use]
    /// Retain the application's typed document codec without reflective field projection.
    pub const fn new(codec: PureCodec<A, JsonValue>) -> Self {
        Self { codec }
    }
}
/// A prepared validator and its original setup error. Error takes precedence.
#[derive(Clone, Default)]
pub struct NativeContractHandle {
    /// Prepared validator selected when no setup error exists.
    pub validator: Option<Arc<NativeContractValidator>>,
    /// Original setup failure, taking precedence over validator availability.
    pub error: Option<Arc<dyn Error + Send + Sync>>,
}
#[derive(Debug)]
/// Failure to select, prepare, or validate an application-native contract.
pub enum NativeContractError {
    /// Previously recorded validator setup failure, preserved before availability checks.
    Setup(
        /// Recorded setup error shared by later validation attempts.
        Arc<dyn Error + Send + Sync>,
    ),
    /// Command input was absent at a required validation boundary.
    MissingInput,
    /// The selected contract family has no configured validator for this selector.
    MissingValidator(
        /// Selector whose contract family has no validator.
        String,
    ),
    /// The configured validator has no codec registered for this selector.
    MissingSelector(
        /// Selector with no codec in the selected validator.
        String,
    ),
    /// Document encoding, parsing, policy, or codec validation failed.
    Contract(
        /// Original contract processing error.
        BuiltinContractError,
    ),
}
impl fmt::Display for NativeContractError {
    /// Display the underlying validation failure or missing-selector/input diagnostic.
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::MissingInput => f.write_str("validate command input: nil input"),
            Self::Setup(error) => error.fmt(f),
            Self::MissingValidator(selector) => {
                write!(f, "validate contract {selector}: validator unavailable")
            }
            Self::MissingSelector(selector) => {
                write!(f, "validate schema: missing selector {selector}")
            }
            Self::Contract(error) => error.fmt(f),
        }
    }
}
impl Error for NativeContractError {
    /// Expose setup or contract causes; missing input/validator/selector conditions have no source.
    fn source(&self) -> Option<&(dyn Error + 'static)> {
        match self {
            Self::Setup(error) => Some(error.as_ref()),
            Self::Contract(error) => Some(error),
            Self::MissingInput | Self::MissingValidator(_) | Self::MissingSelector(_) => None,
        }
    }
}
impl NativeContractError {
    #[must_use]
    /// Return normalized contract issues, or one form-scoped schema issue describing a non-contract failure.
    pub fn issues(&self) -> Vec<super::ValidationIssue> {
        if let Self::Contract(error) = self {
            return error.issues().to_vec();
        }
        vec![super::ValidationIssue {
            code: super::VALIDATION_ISSUE_SCHEMA.into(),
            source: super::VALIDATION_ISSUE_SOURCE_CUE.into(),
            scope: super::VALIDATION_ISSUE_SCOPE_FORM.into(),
            message: self.to_string().trim().to_owned(),
            ..Default::default()
        }]
    }
}
/// Select platform/project by the supplied predicate (builtin selectors by default),
/// then preserve setup failure before checking availability or validating.
///
/// # Errors
/// Returns the selected platform/project validator's missing-selector or contract validation error.
pub fn route_native_contract(
    selector: &str,
    document: &JsonValue,
    platform: &NativeContractHandle,
    project: &NativeContractHandle,
    is_platform: Option<&dyn Fn(&str) -> bool>,
    context: &ParseContext,
) -> Result<(), NativeContractError> {
    let platform_selected = is_platform.map_or_else(
        || is_builtin_contract_selector(selector),
        |select| select(selector),
    );
    let handle = if platform_selected { platform } else { project };
    if let Some(error) = &handle.error {
        return Err(NativeContractError::Setup(error.clone()));
    }
    let validator = handle
        .validator
        .as_ref()
        .ok_or_else(|| NativeContractError::MissingValidator(selector.to_owned()))?;
    validator.validate(selector, document, context)
}
/// An omitted optional validator accepts the supplied document.
///
/// # Errors
/// Returns the supplied validator's missing-selector or contract validation error; absence of a validator succeeds.
pub fn validate_native_value(
    validator: Option<&NativeContractValidator>,
    selector: &str,
    document: &JsonValue,
    context: &ParseContext,
) -> Result<(), NativeContractError> {
    validator.map_or_else(
        || Ok(()),
        |validator| validator.validate(selector, document, context),
    )
}
/// Missing command input fails even when the optional validator is absent.
///
/// # Errors
/// Returns `MissingInput` when no command input exists, or the supplied validator's contract validation error.
pub fn validate_native_command_input(
    validator: Option<&NativeContractValidator>,
    input: Option<&crate::commands::CommandInput>,
    context: &ParseContext,
) -> Result<(), NativeContractError> {
    let input = input.ok_or(NativeContractError::MissingInput)?;
    if let Some(validator) = validator {
        validator.validate(
            super::SELECTOR_COMMAND_INPUT,
            &native_command_input_document(input),
            context,
        )?;
    }
    Ok(())
}
fn input_bytes_json(value: &crate::commands::InputBytes) -> JsonValue {
    JsonValue::String(crate::byte_text::encoding_text(value.as_bytes()))
}

/// Canonical command-input DTO fields; submitted bytes convert only at JSON encoding.
#[must_use]
pub fn native_command_input_document(value: &crate::commands::CommandInput) -> JsonValue {
    let list = &value.list_query;
    let detail = &value.detail_query;
    let mut filters = serde_json::Map::new();
    for (key, filter_value) in &list.filters {
        filters.insert(key.as_str().to_owned(), input_bytes_json(filter_value));
    }
    let mut filter_values = serde_json::Map::new();
    for (key, values) in &list.filter_values {
        filter_values.insert(
            key.as_str().to_owned(),
            JsonValue::Array(values.iter().map(input_bytes_json).collect()),
        );
    }
    let mut list_query = serde_json::Map::new();
    list_query.insert("Page".to_owned(), JsonValue::Number(list.page.into()));
    list_query.insert(
        "PageSize".to_owned(),
        JsonValue::Number(list.page_size.into()),
    );
    list_query.insert("Search".to_owned(), input_bytes_json(&list.search));
    list_query.insert("Sort".to_owned(), input_bytes_json(&list.sort));
    list_query.insert("Filters".to_owned(), JsonValue::Object(filters));
    list_query.insert("FilterValues".to_owned(), JsonValue::Object(filter_values));

    let mut detail_query = serde_json::Map::new();
    detail_query.insert("ID".to_owned(), input_bytes_json(&detail.id));
    detail_query.insert("Slug".to_owned(), input_bytes_json(&detail.slug));
    detail_query.insert("Parent".to_owned(), input_bytes_json(&detail.parent));
    detail_query.insert("Locale".to_owned(), input_bytes_json(&detail.locale));

    let mut form_values = serde_json::Map::new();
    for (key, form_value) in &value.form_values {
        form_values.insert(
            crate::byte_text::encoding_text(key.as_bytes()),
            input_bytes_json(form_value),
        );
    }

    let mut document = serde_json::Map::new();
    document.insert(
        "Kind".to_owned(),
        JsonValue::String(value.kind.as_str().to_owned()),
    );
    document.insert(
        "Action".to_owned(),
        JsonValue::String(value.action.as_str().to_owned()),
    );
    document.insert("ListQuery".to_owned(), JsonValue::Object(list_query));
    document.insert("DetailQuery".to_owned(), JsonValue::Object(detail_query));
    document.insert("FormValues".to_owned(), JsonValue::Object(form_values));
    JsonValue::Object(document)
}
/// Canonical mutation result document, reading the shared redirect map at invocation.
#[must_use]
pub fn native_mutation_result_document(value: &crate::commands::MutationResult) -> JsonValue {
    value.redirect_params.with(|params| {
        let mut redirect_params = serde_json::Map::new();
        for (key, param_value) in params {
            redirect_params.insert(key.clone(), JsonValue::String(param_value.clone()));
        }
        let mut document = serde_json::Map::new();
        document.insert(
            "Kind".to_owned(),
            JsonValue::String(value.kind.as_str().to_owned()),
        );
        document.insert(
            "Action".to_owned(),
            JsonValue::String(value.action.as_str().to_owned()),
        );
        document.insert(
            "RedirectRoute".to_owned(),
            JsonValue::String(value.redirect_route.clone()),
        );
        document.insert(
            "RedirectLanguage".to_owned(),
            JsonValue::String(value.redirect_language.clone()),
        );
        document.insert(
            "RedirectParams".to_owned(),
            JsonValue::Object(redirect_params),
        );
        JsonValue::Object(document)
    })
}
/// Canonical validation result document. Non-finite issue arguments are encoding errors.
///
/// # Errors
/// Returns a JSON encoding issue if an issue argument is non-finite.
pub fn native_validation_result_document(
    value: &ValidationResult,
) -> Result<JsonValue, SchemaIssue> {
    let mut issues = Vec::with_capacity(value.issues.len());
    for issue in &value.issues {
        let mut args = serde_json::Map::new();
        for (key, argument) in &issue.args {
            let encoded = match argument {
                ValidationArgument::Integer(number) => JsonValue::Number((*number).into()),
                ValidationArgument::Text(text) => JsonValue::String(text.clone()),
                ValidationArgument::Number(number) => serde_json::Number::from_f64(*number)
                    .map(JsonValue::Number)
                    .ok_or_else(|| {
                        SchemaIssue::new(effect::SchemaIssueKind::JsonEncoding {
                            detail: "non-finite validation argument".into(),
                        })
                    })?,
            };
            args.insert(key.clone(), encoded);
        }
        let mut entry = serde_json::Map::new();
        entry.insert(
            "Code".to_owned(),
            JsonValue::String(issue.code.as_str().to_owned()),
        );
        entry.insert(
            "Source".to_owned(),
            JsonValue::String(issue.source.as_str().to_owned()),
        );
        entry.insert(
            "Scope".to_owned(),
            JsonValue::String(issue.scope.as_str().to_owned()),
        );
        entry.insert("Path".to_owned(), JsonValue::String(issue.path.clone()));
        entry.insert("Field".to_owned(), JsonValue::String(issue.field.clone()));
        entry.insert(
            "FieldID".to_owned(),
            JsonValue::String(issue.field_id.clone()),
        );
        entry.insert(
            "FieldKey".to_owned(),
            JsonValue::String(issue.field_key.clone()),
        );
        entry.insert(
            "SectionKey".to_owned(),
            JsonValue::String(issue.section_key.clone()),
        );
        entry.insert(
            "MessageKey".to_owned(),
            JsonValue::String(issue.message_key.clone()),
        );
        entry.insert("Args".to_owned(), JsonValue::Object(args));
        entry.insert(
            "Message".to_owned(),
            JsonValue::String(issue.message.clone()),
        );
        issues.push(JsonValue::Object(entry));
    }
    let mut document = serde_json::Map::new();
    document.insert(
        "Action".to_owned(),
        JsonValue::String(value.action.as_str().to_owned()),
    );
    document.insert(
        "Code".to_owned(),
        JsonValue::String(value.code.as_str().to_owned()),
    );
    document.insert(
        "Message".to_owned(),
        JsonValue::String(value.message.clone()),
    );
    document.insert("Issues".to_owned(), JsonValue::Array(issues));
    document.insert(
        "SubmitDisabled".to_owned(),
        JsonValue::Bool(value.submit_disabled),
    );
    document.insert(
        "RequiresRehydrate".to_owned(),
        JsonValue::Bool(value.requires_rehydrate),
    );
    Ok(JsonValue::Object(document))
}
