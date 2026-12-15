//! Native contract validation for the content document selectors.
//!
//! Ten builtin selectors name the closed documents the content owner publishes:
//! command input, validation result, mutation result, form page, list page,
//! detail page, dashboard page, SEO record, sitemap document and sitemap index.
//! Each contract reuses the shared record, list, map, enum and scalar codecs; it
//! checks declared field presence, closed property sets, wildcard and enum-keyed
//! maps, recursive list children, Unicode scalar-length minima, integral and
//! inclusive numeric bounds, and declared literal values.
//!
//! Validation accepts already parsed JSON, serialized JSON text, or any value
//! implementing [`Serialize`]. Failures become the owner's [`ValidationIssue`]
//! values with selector-relative field paths, typed arguments and the underlying
//! [`SchemaIssue`] retained as the error cause. An unknown selector, or a contract
//! whose definition cannot be built, is an explicit error; it is never treated as
//! a pass. Caller-defined contract files, overlays and selector lookup are outside
//! this builtin surface.
//!
//! Every entry point takes the caller's traversal policy. The policy's collection
//! limit bounds each object's property count and each array's element count, and
//! its issue limit bounds reported issues; no hidden default is supplied.
//!
//! Wrapper codecs forward the invocation context: required-field presence and value
//! validation are composed with an all-of codec, so a caller's [`ParseContext`]
//! reaches presence checks, nested maps, arrays and recursive children. The owned
//! effect entry accepts an existing context; the serialized effect entry creates one
//! from the supplied schema policy. Borrowed and serialized convenience entries also
//! carry explicit contexts through the native codec boundary.

/// Shared record, collection, enum, and scalar codec constructors.
///
mod codec;
/// Codecs for command input and the validation and mutation results.
///
mod command;
/// Codecs for the form, list, detail, and dashboard page documents.
///
mod pages;
/// Reusable contract fragments and issue handling for prepared values.
///
mod shared;
/// Codecs for sitemap documents and indexes.
///
mod sitemap;

use std::collections::BTreeMap;
use std::error::Error;
use std::fmt;
use std::sync::Arc;

use effect::{
    Effect, IssueSegment, JsonValue, ParseContext, ParsePolicy, PureCodec, SchemaIssue,
    SchemaIssueKind, SchemaPolicy, effect_schema_parse,
};
use serde::Serialize;

use super::issues::{
    VALIDATION_ISSUE_DUPLICATE, VALIDATION_ISSUE_INVALID_FORMAT, VALIDATION_ISSUE_INVALID_OPTION,
    VALIDATION_ISSUE_MAX_LENGTH, VALIDATION_ISSUE_MIN_LENGTH, VALIDATION_ISSUE_REQUIRED,
    VALIDATION_ISSUE_SCHEMA, VALIDATION_ISSUE_SCOPE_FIELD, VALIDATION_ISSUE_SCOPE_FORM,
    VALIDATION_ISSUE_SOURCE_CUE, ValidationArgument, ValidationError, ValidationIssue,
    ValidationIssueCode, ValidationIssueScope, ValidationIssueSource, normalize,
};

/// The command-input document selector.
pub const SELECTOR_COMMAND_INPUT: &str = "#CommandInputVM";
/// The validation-result document selector.
pub const SELECTOR_VALIDATION_RESULT: &str = "#ValidationResultVM";
/// The mutation-result document selector.
pub const SELECTOR_MUTATION_RESULT: &str = "#MutationResultVM";
/// The form-page document selector.
pub const SELECTOR_RESOURCE_FORM_PAGE: &str = "#ResourceFormPageVM";
/// The list-page document selector.
pub const SELECTOR_RESOURCE_LIST_PAGE: &str = "#ResourceListPageVM";
/// The detail-page document selector.
pub const SELECTOR_RESOURCE_DETAIL_PAGE: &str = "#ResourceDetailPageVM";
/// The dashboard-page document selector.
pub const SELECTOR_RESOURCE_DASHBOARD_PAGE: &str = "#ResourceDashboardPageVM";
/// The SEO document selector.
pub const SELECTOR_SEO: &str = "#SEOVM";
/// The sitemap-document selector.
pub const SELECTOR_SITEMAP_DOCUMENT: &str = "#SitemapDocumentVM";
/// The sitemap-index selector.
pub const SELECTOR_SITEMAP_INDEX: &str = "#SitemapIndexVM";

/// Every builtin selector, in declaration order.
pub const BUILTIN_CONTRACT_SELECTORS: [&str; 10] = [
    SELECTOR_COMMAND_INPUT,
    SELECTOR_VALIDATION_RESULT,
    SELECTOR_MUTATION_RESULT,
    SELECTOR_RESOURCE_FORM_PAGE,
    SELECTOR_RESOURCE_LIST_PAGE,
    SELECTOR_RESOURCE_DETAIL_PAGE,
    SELECTOR_RESOURCE_DASHBOARD_PAGE,
    SELECTOR_SEO,
    SELECTOR_SITEMAP_DOCUMENT,
    SELECTOR_SITEMAP_INDEX,
];

/// A contract failure that is not a document violation.
#[derive(Debug)]
pub enum BuiltinContractError {
    /// No builtin contract is registered under the selector.
    UnknownSelector(
        /// Contract selector that could not be resolved.
        String,
    ),
    /// The selector is registered but its contract could not be built.
    Unavailable {
        /// The selector whose contract is unavailable.
        selector: String,
        /// The definition failure.
        cause: Box<SchemaIssue>,
    },
    /// The document violated its contract.
    Invalid {
        /// The selector whose contract was applied.
        selector: String,
        /// The normalized issues derived from the structured schema failure.
        error: ValidationError,
    },
}

impl BuiltinContractError {
    /// The selector this error belongs to.
    #[must_use]
    pub fn selector(&self) -> &str {
        match self {
            Self::UnknownSelector(selector)
            | Self::Unavailable { selector, .. }
            | Self::Invalid { selector, .. } => selector,
        }
    }

    /// The normalized document issues; non-violation failures carry none.
    #[must_use]
    pub fn issues(&self) -> &[ValidationIssue] {
        match self {
            Self::Invalid { error, .. } => error.issues(),
            Self::UnknownSelector(_) | Self::Unavailable { .. } => &[],
        }
    }

    /// The retained violation wrapper for the invalid variant.
    #[must_use]
    pub const fn validation_error(&self) -> Option<&ValidationError> {
        match self {
            Self::Invalid { error, .. } => Some(error),
            Self::UnknownSelector(_) | Self::Unavailable { .. } => None,
        }
    }

    /// Convert schema violations to normalized issues and retain the original schema failure.
    pub(super) fn invalid(selector: &str, issue: SchemaIssue) -> Self {
        let issues = builtin_contract_issues(&issue);
        ValidationError::wrap(Some(Box::new(issue.clone())), issues).map_or_else(
            || Self::Unavailable {
                selector: selector.to_owned(),
                cause: Box::new(issue),
            },
            |error| Self::Invalid {
                selector: selector.to_owned(),
                error,
            },
        )
    }

    /// Attach a serialization failure to the selected contract as a form-level issue.
    fn serialization(selector: &str, error: serde_json::Error) -> Self {
        let detail = format!("value could not be serialized as JSON: {error}");
        let issue = ValidationIssue {
            code: ValidationIssueCode::from(VALIDATION_ISSUE_INVALID_FORMAT),
            source: ValidationIssueSource::from(VALIDATION_ISSUE_SOURCE_CUE),
            scope: ValidationIssueScope::from(VALIDATION_ISSUE_SCOPE_FORM),
            message: detail.clone(),
            ..ValidationIssue::default()
        };
        ValidationError::wrap(Some(Box::new(error)), vec![issue]).map_or_else(
            || Self::Unavailable {
                selector: selector.to_owned(),
                cause: Box::new(SchemaIssue::new(SchemaIssueKind::JsonEncoding {
                    detail: detail.into(),
                })),
            },
            |error| Self::Invalid {
                selector: selector.to_owned(),
                error,
            },
        )
    }
}

impl fmt::Display for BuiltinContractError {
    /// Report selector resolution or construction failures, or display normalized validation issues.
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::UnknownSelector(selector) => {
                write!(formatter, "unknown builtin contract selector: {selector}")
            }
            Self::Unavailable { selector, cause } => {
                write!(
                    formatter,
                    "builtin contract {selector} is unavailable: {cause}"
                )
            }
            Self::Invalid { error, .. } => fmt::Display::fmt(error, formatter),
        }
    }
}

impl Error for BuiltinContractError {
    /// Expose the schema construction or validation cause, when present.
    fn source(&self) -> Option<&(dyn Error + 'static)> {
        match self {
            Self::UnknownSelector(_) => None,
            Self::Unavailable { cause, .. } => Some(cause.as_ref()),
            Self::Invalid { error, .. } => Some(error),
        }
    }
}

/// Whether the selector is one of the builtin contracts.
#[must_use]
pub fn is_builtin_contract_selector(selector: &str) -> bool {
    BUILTIN_CONTRACT_SELECTORS.contains(&selector)
}

/// All builtin selectors.
#[must_use]
pub const fn builtin_contract_selectors() -> &'static [&'static str] {
    &BUILTIN_CONTRACT_SELECTORS
}

/// Build the codec for one builtin selector under the supplied policy.
///
/// The decode direction validates a document and forwards any supplied
/// [`ParseContext`]. The encode direction performs the same declared checks while
/// writing the value back to the same JSON shape; it is not a general-purpose
/// encoder for application models. Records with required fields compose two
/// validation branches, so the policy's collection limit must allow at least two.
///
/// # Errors
/// Returns an unknown-selector or contract schema-construction error.
pub fn builtin_contract(
    selector: &str,
    policy: ParsePolicy,
) -> Result<PureCodec<JsonValue, JsonValue>, BuiltinContractError> {
    let built = match selector {
        SELECTOR_COMMAND_INPUT => command::command_input(policy),
        SELECTOR_VALIDATION_RESULT => command::validation_result(policy),
        SELECTOR_MUTATION_RESULT => command::mutation_result(policy),
        SELECTOR_RESOURCE_FORM_PAGE => pages::resource_form_page(policy),
        SELECTOR_RESOURCE_LIST_PAGE => pages::resource_list_page(policy),
        SELECTOR_RESOURCE_DETAIL_PAGE => pages::resource_detail_page(policy),
        SELECTOR_RESOURCE_DASHBOARD_PAGE => pages::resource_dashboard_page(policy),
        SELECTOR_SEO => shared::seo(policy),
        SELECTOR_SITEMAP_DOCUMENT => sitemap::sitemap_document(policy),
        SELECTOR_SITEMAP_INDEX => sitemap::sitemap_index(policy),
        _ => return Err(BuiltinContractError::UnknownSelector(selector.to_owned())),
    };
    built.map_err(|cause| BuiltinContractError::Unavailable {
        selector: selector.to_owned(),
        cause: Box::new(cause),
    })
}

/// Validate a borrowed document with a fresh explicit traversal policy.
///
/// # Errors
/// Returns a selector/schema-construction error or a document validation issue under the supplied policy.
pub fn validate_builtin_contract(
    selector: &str,
    value: &JsonValue,
    policy: SchemaPolicy,
) -> Result<(), BuiltinContractError> {
    validate_builtin_contract_in(selector, value, &ParseContext::new(policy))
}

/// Continue validation with the caller's existing paths and traversal budgets.
///
/// # Errors
/// Returns a selector/schema-construction error or a document/context traversal validation issue.
pub fn validate_builtin_contract_in(
    selector: &str,
    value: &JsonValue,
    context: &ParseContext,
) -> Result<(), BuiltinContractError> {
    let contract = builtin_contract(selector, context.policy().parse)?;
    context
        .check_json(value)
        .and_then(|()| contract.decode_ref_in(value, context).map(|_| ()))
        .map_err(|issue| BuiltinContractError::invalid(selector, issue))
}

/// Parse serialized JSON and validate using one fresh traversal context.
///
/// # Errors
/// Returns a selector/schema-construction, serialized JSON parsing, policy, or contract validation error.
pub fn validate_builtin_contract_serialized(
    selector: &str,
    text: &str,
    policy: SchemaPolicy,
) -> Result<(), BuiltinContractError> {
    let contract = builtin_contract(selector, policy.parse)?;
    contract
        .parse_str_in(text, &ParseContext::new(policy))
        .map(|_| ())
        .map_err(|issue| BuiltinContractError::invalid(selector, issue))
}

/// Serialize a DTO and validate its representation with the supplied policy.
///
/// # Errors
/// Returns a serialization error or a selector/schema/document validation error.
pub fn validate_builtin_contract_serializable<T: Serialize>(
    selector: &str,
    value: &T,
    policy: SchemaPolicy,
) -> Result<(), BuiltinContractError> {
    let value = serde_json::to_value(value)
        .map_err(|error| BuiltinContractError::serialization(selector, error))?;
    validate_builtin_contract(selector, &value, policy)
}

/// Build a lazy configured parse that validates serialized text against a builtin
/// selector with the caller's schema policy applied to parsing and representation
/// checks.
///
/// A fresh context is created per execution from the supplied policy, the parsed
/// JSON is representation-checked, and that same context is forwarded through the
/// contract's nested codecs. The returned effect fails with the structured
/// [`SchemaIssue`] on either a representation or contract violation. Use
/// [`builtin_contract_issues`] to map that issue to the owner's validation issues,
/// or [`builtin_contract_decode_effect`] to continue an existing context after
/// parsing elsewhere.
///
/// # Errors
/// Returns a selector/schema-construction or policy configuration error before returning the lazy validation effect.
pub fn builtin_validation_effect(
    selector: &str,
    text: impl Into<Arc<str>>,
    policy: SchemaPolicy,
) -> Result<Effect<JsonValue, SchemaIssue, ()>, BuiltinContractError> {
    let contract = builtin_contract(selector, policy.parse)?;
    let configured = contract
        .into_effect::<(), ()>()
        .configured(policy)
        .map_err(|cause| BuiltinContractError::Unavailable {
            selector: selector.to_owned(),
            cause: Box::new(cause),
        })?;
    Ok(effect_schema_parse! {
        codec: configured,
        text: text,
    })
}

/// Decode and validate an owned document while forwarding the caller's existing
/// traversal context through the contract codecs.
///
/// The context's policy also supplies this contract's construction policy, so
/// widths, issue budgets and reported paths follow the caller's state rather than
/// a fresh one. The returned effect is lazy; the caller selects the executor.
///
/// # Errors
/// Returns a selector/schema-construction error before returning the lazy decode effect.
pub fn builtin_contract_decode_effect(
    selector: &str,
    value: JsonValue,
    context: ParseContext,
) -> Result<Effect<JsonValue, SchemaIssue, ()>, BuiltinContractError> {
    let policy = context.policy().parse;
    let contract = builtin_contract(selector, policy)?;
    Ok(contract
        .into_effect::<(), ()>()
        .decode_in(value, Some(context)))
}

/// Map a structured schema failure to the owner's normalized validation issues.
///
/// Nested issue groups are flattened into one issue per leaf. Each issue keeps the
/// selector-relative path (alternatives do not contribute a path segment), a typed
/// argument map for length and numeric bounds, and a readable message.
#[must_use]
pub fn builtin_contract_issues(issue: &SchemaIssue) -> Vec<ValidationIssue> {
    let mut output = Vec::new();
    collect_issues(issue, &mut output);
    if output.is_empty() {
        output.push(map_issue(issue));
    }
    output
}

/// Append normalized leaf issues in traversal order, flattening nonempty issue groups.
fn collect_issues(issue: &SchemaIssue, output: &mut Vec<ValidationIssue>) {
    if matches!(issue.kind(), SchemaIssueKind::Multiple) && !issue.children().is_empty() {
        for child in issue.children() {
            collect_issues(child, output);
        }
        return;
    }
    output.push(map_issue(issue));
}

/// Normalize a schema issue with a form or field scope derived from its path.
fn map_issue(issue: &SchemaIssue) -> ValidationIssue {
    let path = issue_path(issue);
    let (code, args, message) = issue_diagnostic(issue.kind());
    let scope = if path.is_empty() {
        VALIDATION_ISSUE_SCOPE_FORM
    } else {
        VALIDATION_ISSUE_SCOPE_FIELD
    };
    normalize(ValidationIssue {
        code,
        source: ValidationIssueSource::from(VALIDATION_ISSUE_SOURCE_CUE),
        scope: ValidationIssueScope::from(scope),
        path,
        args,
        message,
        ..ValidationIssue::default()
    })
}

/// Render named and indexed path components and append an unknown field name.
fn issue_path(issue: &SchemaIssue) -> String {
    let mut parts: Vec<String> = Vec::with_capacity(issue.path().len());
    for segment in issue.path() {
        if let Some(name) = segment.text() {
            parts.push(name.to_owned());
        } else if let IssueSegment::Index(index) = segment {
            parts.push(index.to_string());
        }
    }
    let path = parts.join(".");
    let unknown = if let SchemaIssueKind::UnknownField(name) = issue.kind() {
        Some(name.as_ref())
    } else if let SchemaIssueKind::PreparedUnknownField(name) = issue.kind() {
        Some(name.as_str())
    } else {
        None
    };
    match unknown {
        Some(name) if path.is_empty() => name.to_owned(),
        Some(name) => format!("{path}.{name}"),
        None => path,
    }
}

/// Up to two named length values for a validation diagnostic.
pub(super) type DiagnosticLengths = [Option<(&'static str, usize)>; 2];

/// Materialize the diagnostic code, typed length arguments, and display message.
fn issue_diagnostic(
    kind: &SchemaIssueKind,
) -> (
    ValidationIssueCode,
    BTreeMap<String, ValidationArgument>,
    String,
) {
    with_issue_diagnostic(kind, |code, message, lengths| {
        let args = lengths
            .into_iter()
            .flatten()
            .map(|(name, value)| (name.to_owned(), length_argument(value)))
            .collect();
        (ValidationIssueCode::from(code), args, message.to_string())
    })
}

/// Invoke a diagnostic visitor with formatted arguments and no length metadata.
macro_rules! issue_diagnostic {
    ($visit:ident; $code:expr, $($message:tt)+) => {
        $visit($code, format_args!($($message)+), [None, None])
    };
}

/// Pass a static schema diagnostic code and message to a visitor with no length metadata.
fn with_static_diagnostic<R>(
    code: &'static str,
    message: &'static str,
    visit: impl FnOnce(&'static str, fmt::Arguments<'_>, DiagnosticLengths) -> R,
) -> R {
    visit(code, format_args!("{message}"), [None, None])
}

/// Pass a static `VALIDATION_ISSUE_SCHEMA` diagnostic message to a visitor with no length metadata.
fn with_schema_text<R>(
    message: &'static str,
    visit: impl FnOnce(&'static str, fmt::Arguments<'_>, DiagnosticLengths) -> R,
) -> R {
    with_static_diagnostic(VALIDATION_ISSUE_SCHEMA, message, visit)
}

/// Classify a schema issue and pass its borrowed message and length arguments to a visitor.
pub(super) fn with_issue_diagnostic<R>(
    kind: &SchemaIssueKind,
    visit: impl FnOnce(&'static str, fmt::Arguments<'_>, DiagnosticLengths) -> R,
) -> R {
    use IssueDetail::{
        Duplicate, Invalid, JsonEncoding, JsonSyntax, Representation, Required, Unknown,
    };

    match kind {
        SchemaIssueKind::Memory(error) => {
            issue_diagnostic!(visit; VALIDATION_ISSUE_SCHEMA, "validation storage refused: {error}")
        }
        SchemaIssueKind::MissingField(name) => with_detail(&Required(name), visit),
        SchemaIssueKind::StaticMissingField(name) => with_detail(&Required(name), visit),
        SchemaIssueKind::UnknownField(name) => with_detail(&Unknown(name), visit),
        SchemaIssueKind::PreparedUnknownField(name) => with_detail(&Unknown(name.as_str()), visit),
        SchemaIssueKind::DuplicateField(name) => with_detail(&Duplicate(name), visit),
        SchemaIssueKind::PreparedDuplicateField(name) => {
            with_detail(&Duplicate(name.as_str()), visit)
        }
        SchemaIssueKind::LiteralMismatch
        | SchemaIssueKind::InvalidTag
        | SchemaIssueKind::NoAlternative
        | SchemaIssueKind::AmbiguousAlternatives { .. } => with_static_diagnostic(
            VALIDATION_ISSUE_INVALID_OPTION,
            "value is not one of the permitted values",
            visit,
        ),
        SchemaIssueKind::PatternMismatch => with_static_diagnostic(
            VALIDATION_ISSUE_INVALID_FORMAT,
            "value does not match the required format",
            visit,
        ),
        SchemaIssueKind::TypeMismatch { expected, actual } => {
            issue_diagnostic!(visit; VALIDATION_ISSUE_SCHEMA, "expected {expected:?} but received {actual:?}")
        }
        SchemaIssueKind::VersionMismatch { expected, actual } => {
            issue_diagnostic!(visit; VALIDATION_ISSUE_SCHEMA, "expected version {expected} but received {actual:?}")
        }
        SchemaIssueKind::LengthMismatch { expected, actual } => {
            issue_diagnostic!(visit; VALIDATION_ISSUE_SCHEMA, "expected length {expected} but received {actual}")
        }
        SchemaIssueKind::OutOfRange => {
            with_schema_text("numeric value is outside the permitted range", visit)
        }
        SchemaIssueKind::NonFinite => with_schema_text("numeric value must be finite", visit),
        SchemaIssueKind::InvalidValue { code } => with_detail(&Invalid(code), visit),
        SchemaIssueKind::Constraint { name, operand } => {
            with_constraint_diagnostic(name, operand, visit)
        }
        SchemaIssueKind::JsonSyntax { detail } => with_detail(&JsonSyntax(detail), visit),
        SchemaIssueKind::PreparedJsonSyntax { detail } => {
            with_detail(&JsonSyntax(detail.as_str()), visit)
        }
        SchemaIssueKind::JsonEncoding { detail } => with_detail(&JsonEncoding(detail), visit),
        SchemaIssueKind::PreparedJsonEncoding { detail } => {
            with_detail(&JsonEncoding(detail.as_str()), visit)
        }
        SchemaIssueKind::UnsupportedRepresentation { kind } => {
            with_detail(&Representation(kind), visit)
        }
        SchemaIssueKind::LimitExceeded { resource } => {
            issue_diagnostic!(visit; VALIDATION_ISSUE_SCHEMA, "validation limit exceeded: {resource:?}")
        }
        SchemaIssueKind::ResourceDemand {
            resource,
            limit,
            observed,
        } => issue_diagnostic!(visit;
            VALIDATION_ISSUE_SCHEMA,
            "validation demand {observed} for {resource:?} exceeds limit {limit}",
        ),
        SchemaIssueKind::PatternBudget => {
            with_schema_text("validation pattern budget exceeded", visit)
        }
        SchemaIssueKind::InvalidDefinition => {
            with_schema_text("contract definition is invalid", visit)
        }
        SchemaIssueKind::MissingValidator => {
            with_schema_text("contract validation path is unavailable", visit)
        }
        SchemaIssueKind::MissingWriter => {
            with_schema_text("contract encoding path is unavailable", visit)
        }
        SchemaIssueKind::InputConsumed => {
            with_schema_text("validation input was already consumed", visit)
        }
        SchemaIssueKind::MergeConflict => with_schema_text("encoded values conflict", visit),
        SchemaIssueKind::Multiple => with_schema_text("multiple contract issues", visit),
    }
}

/// Borrowed details for schema diagnostics that share message formatting.
enum IssueDetail<'a> {
    /// A required field was missing.
    Required(
        /// Name of the missing field.
        &'a str,
    ),
    /// A field was unexpected under the contract.
    Unknown(
        /// Name of the unexpected field.
        &'a str,
    ),
    /// A field was supplied more than once.
    Duplicate(
        /// Name of the duplicate field.
        &'a str,
    ),
    /// A value violated a schema condition.
    Invalid(
        /// Code naming the violated condition.
        &'a str,
    ),
    /// The serialized JSON could not be parsed.
    JsonSyntax(
        /// Parser diagnostic text.
        &'a str,
    ),
    /// The value could not be written as JSON.
    JsonEncoding(
        /// Encoder diagnostic text.
        &'a str,
    ),
    /// The contract could not support the requested representation.
    Representation(
        /// Name of the unsupported representation.
        &'a str,
    ),
}

/// Select the issue code and message for a borrowed diagnostic detail.
fn with_detail<R>(
    detail: &IssueDetail<'_>,
    visit: impl FnOnce(&'static str, fmt::Arguments<'_>, DiagnosticLengths) -> R,
) -> R {
    match detail {
        IssueDetail::Required(name) => {
            issue_diagnostic!(visit; VALIDATION_ISSUE_REQUIRED, "missing required field: {name}")
        }
        IssueDetail::Unknown(name) => {
            issue_diagnostic!(visit; VALIDATION_ISSUE_INVALID_OPTION, "unknown field: {name}")
        }
        IssueDetail::Duplicate(name) => {
            issue_diagnostic!(visit; VALIDATION_ISSUE_DUPLICATE, "duplicate field: {name}")
        }
        IssueDetail::Invalid(code) => {
            issue_diagnostic!(visit; VALIDATION_ISSUE_SCHEMA, "invalid value: {code}")
        }
        IssueDetail::JsonSyntax(detail) => {
            issue_diagnostic!(visit; VALIDATION_ISSUE_INVALID_FORMAT, "invalid JSON: {detail}")
        }
        IssueDetail::JsonEncoding(detail) => issue_diagnostic!(visit;
            VALIDATION_ISSUE_INVALID_FORMAT,
            "value could not be encoded as JSON: {detail}"
        ),
        IssueDetail::Representation(kind) => issue_diagnostic!(visit;
            VALIDATION_ISSUE_SCHEMA,
            "unsupported representation: {kind}"
        ),
    }
}

/// Format named schema constraints and expose parseable length limits as arguments.
fn with_constraint_diagnostic<R>(
    name: &str,
    operand: &str,
    visit: impl FnOnce(&'static str, fmt::Arguments<'_>, DiagnosticLengths) -> R,
) -> R {
    match name {
        "stringLength" => match string_length_limits(operand) {
            Some((minimum, _)) if minimum > 0 => visit(
                VALIDATION_ISSUE_MIN_LENGTH,
                format_args!("value must contain at least {minimum} rune(s)"),
                [Some(("min", minimum)), None],
            ),
            Some((_, maximum)) => visit(
                VALIDATION_ISSUE_MAX_LENGTH,
                format_args!("value must contain at most {maximum} rune(s)"),
                [Some(("max", maximum)), None],
            ),
            None => visit(
                VALIDATION_ISSUE_SCHEMA,
                format_args!("string length constraint failed: {operand}"),
                [None, None],
            ),
        },
        "minimum" | "exclusiveMinimum" => visit(
            VALIDATION_ISSUE_SCHEMA,
            format_args!("value must be at least {operand}"),
            [None, None],
        ),
        "maximum" | "exclusiveMaximum" => visit(
            VALIDATION_ISSUE_SCHEMA,
            format_args!("value must be at most {operand}"),
            [None, None],
        ),
        "arrayLength" | "propertyCount" => {
            let lengths = string_length_limits(operand)
                .map_or([None, None], |(minimum, maximum)| {
                    [Some(("max", maximum)), Some(("min", minimum))]
                });
            visit(
                VALIDATION_ISSUE_SCHEMA,
                format_args!("{name} constraint failed: {operand}"),
                lengths,
            )
        }
        _ => visit(
            VALIDATION_ISSUE_SCHEMA,
            format_args!("{name} constraint failed: {operand}"),
            [None, None],
        ),
    }
}

/// Parse an inclusive `minimum..=maximum` operand into two unsigned lengths.
fn string_length_limits(operand: &str) -> Option<(usize, usize)> {
    let (minimum, maximum) = operand.split_once("..=")?;
    Some((minimum.parse().ok()?, maximum.parse().ok()?))
}

/// Use an integer validation argument when representable, otherwise preserve the exact digits as text.
fn length_argument(value: usize) -> ValidationArgument {
    i64::try_from(value).map_or_else(
        |_| ValidationArgument::Text(value.to_string()),
        ValidationArgument::Integer,
    )
}
