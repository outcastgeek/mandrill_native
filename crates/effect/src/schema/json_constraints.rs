//! Prepared JSON constraints with caller-owned policies.

use super::{
    IssueSegment, JsonValue, ParsePolicy, PureCodec, SchemaAst, SchemaIssue, SchemaIssueKind,
    SchemaResource, SchemaShape, StringLengthUnit, ValueKind, value_kind,
};
use crate::codec;
use regex_automata::nfa::thompson::{self, pikevm::PikeVM};
use std::collections::BTreeMap;
use std::num::NonZeroUsize;
use std::sync::Arc;
/// Explicit limits for compiling and searching one checked regular expression.
#[derive(Clone, Copy, Debug)]
pub struct PatternPolicy {
    /// Maximum Thompson NFA compilation size in bytes.
    pub compiled_bytes: NonZeroUsize,
    /// Maximum regex syntax nesting; must fit the compiler's u32 nesting limit.
    pub syntax_depth: NonZeroUsize,
    /// Maximum conservative search demand: UTF-8 input bytes plus one, multiplied by NFA states.
    pub steps: NonZeroUsize,
}
/// A prepared bounded `PikeVM` pattern; clones share immutable compiled state.
///
/// Ordinary searches create a matcher cache; explicit prepared selection reuses
/// exclusive startup-prepared cache owners. In configured codecs, demand is
/// also charged to the invocation's cumulative pattern budget. Search follows
/// regex semantics: use anchors when a full-string match is required.
#[derive(Clone)]
pub struct CheckedPattern {
    /// Original pattern spelling retained for definition metadata and diagnostics.
    source: Arc<str>,
    /// Prepared pattern program used to match strings under the selected work budget.
    vm: Arc<PikeVM>,
    /// Caller-selected logical limits, field behavior, and error-accumulation policy.
    policy: PatternPolicy,
    /// Optional actual prepared backing or checked compiled representation selected at construction.
    prepared: Option<Arc<super::prepared_pattern_cache::PreparedPatternCaches>>,
}
impl CheckedPattern {
    /// Compile under the supplied syntax and size bounds; invalid or over-budget patterns return `InvalidDefinition`.
    ///
    /// # Errors
    /// Returns an invalid-definition issue if regex syntax, syntax-depth conversion, or compiled-size limits prevent construction.
    pub fn new(source: impl Into<Arc<str>>, policy: PatternPolicy) -> Result<Self, SchemaIssue> {
        let source = source.into();
        let depth = u32::try_from(policy.syntax_depth.get()).map_err(|_| invalid())?;
        let vm = PikeVM::builder()
            .syntax(regex_automata::util::syntax::Config::new().nest_limit(depth))
            .thompson(thompson::Config::new().nfa_size_limit(Some(policy.compiled_bytes.get())))
            .build(&source)
            .map_err(|_| invalid())?;
        Ok(Self {
            source,
            vm: Arc::new(vm),
            policy,
            prepared: None,
        })
    }
    /// Borrow the original pattern source used for introspection.
    #[must_use]
    pub fn source(&self) -> &str {
        &self.source
    }
    /// Checked region and logical native-cache entry demand for this pattern.
    ///
    /// # Errors
    /// Returns a memory error if the requested matcher-cache backing demand cannot be represented.
    pub fn prepared_cache_demand(
        &self,
        caches: usize,
    ) -> Result<super::PreparedPatternCacheDemand, crate::memory::MemoryError> {
        super::prepared_pattern_cache::demand(&self.vm, caches)
    }
    /// Prepare an explicit number of exclusive native matcher caches at startup.
    /// Native cache allocations and their allocator overhead are separate from
    /// region records; the original matcher remains the runtime search engine.
    ///
    /// # Errors
    /// Returns a memory error if matcher cache storage or selected-region controls cannot be prepared.
    pub fn with_prepared_caches(
        &self,
        memory: &crate::memory::PreparedMemory<'static>,
        region: crate::memory::RegionId,
        caches: usize,
    ) -> Result<Self, crate::memory::MemoryError> {
        let prepared = super::prepared_pattern_cache::prepare(memory, region, &self.vm, caches)?;
        Ok(Self {
            source: Arc::clone(&self.source),
            vm: Arc::clone(&self.vm),
            policy: self.policy,
            prepared: Some(Arc::new(prepared)),
        })
    }
    /// Search `text` using this pattern's explicit per-search budget.
    ///
    /// Returns `PatternBudget` before running an excessive or overflowing search.
    /// This standalone method has no shared configured invocation budget.
    ///
    /// # Errors
    /// Returns a pattern-work budget issue or selected matcher-cache admission error.
    pub fn matches(&self, text: &str) -> Result<bool, SchemaIssue> {
        // Thompson simulation visits each state at most once per input position.
        // The extra position is the end-of-input transition, not a policy default.
        self.matches_in(text, None)
    }
    /// Runs the prepared pattern program with the active invocation's cumulative pattern budget.
    pub(super) fn matches_in(
        &self,
        text: &str,
        context: Option<&super::ParseContext>,
    ) -> Result<bool, SchemaIssue> {
        let demand = text
            .len()
            .checked_add(1)
            .and_then(|len| len.checked_mul(self.vm.get_nfa().states().len()));
        if demand.is_none_or(|demand| demand > self.policy.steps.get()) {
            return Err(SchemaIssue::new(SchemaIssueKind::PatternBudget));
        }
        if let Some(context) = context {
            context.charge_pattern(
                demand.ok_or_else(|| SchemaIssue::new(SchemaIssueKind::PatternBudget))?,
            )?;
        }
        if let Some(prepared) = &self.prepared {
            let mut cache = prepared
                .pool
                .checkout()
                .map_err(|error| SchemaIssue::new(SchemaIssueKind::Memory(error)))?;
            Ok(self.vm.is_match(&mut cache, text))
        } else {
            let mut cache = self.vm.create_cache();
            Ok(self.vm.is_match(&mut cache, text))
        }
    }
    /// Reports whether this pattern has genuine caller-provisioned execution-cache backing.
    pub(super) const fn has_prepared_cache(&self) -> bool {
        self.prepared.is_some()
    }
}
/// Constructs the existing invalid-definition issue for an inconsistent schema or consumed internal state.
const fn invalid() -> SchemaIssue {
    SchemaIssue::new(SchemaIssueKind::InvalidDefinition)
}
/// Constructs a structured constraint failure retaining its stable name and checked operand.
fn constraint(name: &'static str, operand: impl Into<Arc<str>>) -> SchemaIssue {
    SchemaIssue::new(SchemaIssueKind::Constraint {
        name: name.into(),
        operand: operand.into(),
    })
}
/// Inclusive Unicode scalar-length bounds, an optional pattern and optional UUID v4 validation.
#[derive(Clone)]
pub struct StringConstraints {
    /// Minimum Unicode scalar count, including zero for an allowed empty string.
    pub minimum: usize,
    /// Maximum Unicode scalar count, independent of UTF-8 byte length.
    pub maximum: usize,
    /// Optional bounded regex search, using anchors when full-string matching is required.
    pub pattern: Option<CheckedPattern>,
    /// Require RFC UUID text layout, version-4 nibble and RFC variant bits when true.
    pub uuid_v4: bool,
}
#[derive(Clone)]
/// Prepared string checks retaining their pattern program and original diagnostic operands.
struct PreparedStringConstraints {
    /// Checked string/array constraints applied by this codec.
    constraints: StringConstraints,
    /// Constraint identifier retained for length-failure diagnostics.
    length_name: Arc<str>,
    /// Constraint operand retained for length-failure diagnostics.
    length_operand: Arc<str>,
    /// Constraint identifier retained for UUID-failure diagnostics.
    uuid_name: Arc<str>,
    /// Constraint operand retained for UUID-failure diagnostics.
    uuid_operand: Arc<str>,
}
impl PreparedStringConstraints {
    /// Validates with the supplied invocation context, preserving its shared limits and path while avoiding encoder fallback.
    fn validate_in(
        &self,
        value: &str,
        context: Option<&super::ParseContext>,
    ) -> Result<(), SchemaIssue> {
        if let Some(context) = context {
            let limit = context.policy().string_length.get();
            let observed = value.chars().count();
            if observed > limit {
                return Err(SchemaIssue::new(SchemaIssueKind::ResourceDemand {
                    resource: SchemaResource::StringLength,
                    limit,
                    observed,
                }));
            }
        }
        let length = value.chars().count();
        if length < self.constraints.minimum || length > self.constraints.maximum {
            return Err(SchemaIssue::new(SchemaIssueKind::Constraint {
                name: Arc::clone(&self.length_name),
                operand: Arc::clone(&self.length_operand),
            }));
        }
        if let Some(pattern) = &self.constraints.pattern
            && !pattern.matches_in(value, context)?
        {
            return Err(SchemaIssue::new(SchemaIssueKind::PatternMismatch));
        }
        if self.constraints.uuid_v4 {
            // RFC 9562 UUID textual layout, version 4 nibble and RFC variant.
            let valid = value.len() == 36
                && value.bytes().enumerate().all(|(index, byte)| {
                    if matches!(index, 8 | 13 | 18 | 23) {
                        byte == b'-'
                    } else if index == 14 {
                        byte == b'4'
                    } else if index == 19 {
                        matches!(byte, b'8'..=b'9' | b'a'..=b'b' | b'A'..=b'B')
                    } else {
                        byte.is_ascii_hexdigit()
                    }
                });
            if !valid {
                return Err(SchemaIssue::new(SchemaIssueKind::Constraint {
                    name: Arc::clone(&self.uuid_name),
                    operand: Arc::clone(&self.uuid_operand),
                }));
            }
        }
        Ok(())
    }
}
/// Build a string codec with independent validation, direct JSON writing and equality.
///
/// Rejects reversed length bounds at construction. All directions apply Unicode
/// length, pattern and UUID checks; configured decode/encode/validation also use
/// the active string and cumulative pattern budgets. Constraint failures retain
/// the violated predicate; resource exhaustion is not treated as a mismatch.
///
/// # Errors
/// Returns an invalid string-bound, pattern, or schema definition issue.
pub fn json_string_constraints(
    constraints: StringConstraints,
) -> Result<PureCodec<String, JsonValue>, SchemaIssue> {
    let (ast, constraints) = prepare_string_constraints(constraints)?;
    let source = super::json_string();
    let decode = constraints.clone();
    let validate = constraints.clone();
    let writer_constraints = constraints.clone();
    Ok(PureCodec::with_context_ast(
        ast,
        move |value, context| {
            let value =
                source.decode_in_ref(value, super::parse_context::descend(context)?.as_ref())?;
            decode.validate_in(&value, context)?;
            Ok(value)
        },
        move |value: &String, context| {
            constraints.validate_in(value, context)?;
            Ok(JsonValue::String(value.clone()))
        },
    )
    .with_context_type_validator(move |value, context| validate.validate_in(value, context))
    .with_writer(move |value, writer| {
        writer_constraints.validate_in(value, None)?;
        writer.string(value)
    })
    .with_equivalence(|left, right| left == right))
}
/// Validates string constraint definitions and retains compiled pattern and diagnostic operands before decoding.
fn prepare_string_constraints(
    constraints: StringConstraints,
) -> Result<(SchemaAst, PreparedStringConstraints), SchemaIssue> {
    if constraints.minimum > constraints.maximum {
        return Err(invalid());
    }
    let mut ast = SchemaAst::new(SchemaShape::StringLength {
        source: SchemaAst::primitive(super::PrimitiveShape::String),
        minimum: constraints.minimum,
        maximum: constraints.maximum,
        unit: StringLengthUnit::UnicodeScalars,
    });
    if constraints.pattern.is_some() || constraints.uuid_v4 {
        ast = ast.derive(SchemaShape::Checked {
            source: ast.clone(),
            name: "checked_string".into(),
        });
    }
    let constraints = PreparedStringConstraints {
        length_name: Arc::from("stringLength"),
        length_operand: Arc::from(format!("{}..={}", constraints.minimum, constraints.maximum)),
        uuid_name: Arc::from("uuid"),
        uuid_operand: Arc::from("v4"),
        constraints,
    };
    Ok((ast, constraints))
}

/// Constrained managed string retaining its original document owner. A selected
/// pattern must have caller-prepared caches; no ordinary cache fallback occurs.
///
/// # Errors
/// Returns a missing prepared-pattern-cache memory issue or invalid string-bound/schema definition issue.
pub fn json_prepared_string_constraints(
    constraints: StringConstraints,
) -> Result<PureCodec<super::PreparedJsonString, super::SharedPreparedJsonValue>, SchemaIssue> {
    if constraints
        .pattern
        .as_ref()
        .is_some_and(|pattern| pattern.prepared.is_none())
    {
        return Err(SchemaIssue::new(SchemaIssueKind::Memory(
            crate::memory::MemoryError::UnsupportedRunContract,
        )));
    }
    let (ast, constraints) = prepare_string_constraints(constraints)?;
    let source = super::json_prepared_string();
    let decode = constraints.clone();
    let validate = constraints.clone();
    let writer_constraints = constraints.clone();
    Ok(PureCodec::with_context_ast(
        ast,
        move |value, context| {
            let value =
                source.decode_in_ref(value, super::parse_context::descend(context)?.as_ref())?;
            decode.validate_in(value.as_str(), context)?;
            Ok(value)
        },
        move |value: &super::PreparedJsonString, context| {
            constraints.validate_in(value.as_str(), context)?;
            value
                .retain_value()
                .map_err(|error| SchemaIssue::new(SchemaIssueKind::Memory(error)))
        },
    )
    .with_context_type_validator(move |value: &super::PreparedJsonString, context| {
        validate.validate_in(value.as_str(), context)
    })
    .with_writer(move |value, writer| {
        writer_constraints.validate_in(value.as_str(), None)?;
        writer.string(value.as_str())
    })
    .with_equivalence(|left, right| left.as_str() == right.as_str()))
}
/// Whether a scalar literal enum rejects or retains values outside its declared set.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum UnknownLiteralPolicy {
    /// Reject values not equal to any declared literal.
    Reject,
    /// Retain unknown literals of the same scalar kind as the declared set.
    Preserve,
}
/// A declared literal index or a retained unknown scalar from [`json_literal_enum`].
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum LiteralEnumValue {
    /// Zero-based index into the original declared literal list.
    Known(/** Zero-based index identifying the matching declared enum literal. */ usize),
    /// An unknown scalar; valid only under Preserve and when its kind agrees with the declared set.
    Unknown(
        /** Original unmatched value retained for typed validation or diagnostics. */ JsonValue,
    ),
}
/// Classifies a declared native JSON literal without decoding an application value.
fn literal_kind(value: &JsonValue) -> ValueKind {
    if value.is_number() {
        ValueKind::Number
    } else {
        value_kind(value)
    }
}
/// Compares encoded literals using the selected exact numeric and structural semantics.
fn literal_equal(left: &JsonValue, right: &JsonValue) -> bool {
    match (left.as_number(), right.as_number()) {
        (Some(left), Some(right)) => {
            let left = left.to_string();
            let right = right.to_string();
            let limit = std::num::NonZeroUsize::new(left.len().max(right.len()))
                .unwrap_or(std::num::NonZeroUsize::MIN);
            match (
                super::JsonExactNumber::parse(&left, limit),
                super::JsonExactNumber::parse(&right, limit),
            ) {
                (Ok(left), Ok(right)) => left.compare(&right) == std::cmp::Ordering::Equal,
                _ => false,
            }
        }
        _ => match (left, right) {
            (JsonValue::Array(left), JsonValue::Array(right)) => {
                left.len() == right.len()
                    && left
                        .iter()
                        .zip(right)
                        .all(|(left, right)| literal_equal(left, right))
            }
            (JsonValue::Object(left), JsonValue::Object(right)) => {
                left.len() == right.len()
                    && left.iter().all(|(name, value)| {
                        right
                            .get(name)
                            .is_some_and(|other| literal_equal(value, other))
                    })
            }
            _ => left == right,
        },
    }
}
/// Finds the declared native literal matching the input or retains the original unmatched value.
fn enum_value<'a>(
    value: &'a LiteralEnumValue,
    literals: &'a [JsonValue],
    unknown: UnknownLiteralPolicy,
    kind: &ValueKind,
) -> Result<&'a JsonValue, SchemaIssue> {
    match value {
        LiteralEnumValue::Known(index) => literals.get(*index).ok_or_else(invalid),
        LiteralEnumValue::Unknown(value)
            if unknown == UnknownLiteralPolicy::Preserve
                && literal_kind(value) == *kind
                && !literals.iter().any(|literal| literal_equal(literal, value)) =>
        {
            Ok(value)
        }
        LiteralEnumValue::Unknown(_) => Err(SchemaIssue::new(SchemaIssueKind::LiteralMismatch)),
    }
}
/// Build a homogeneous scalar enum with checked indexes and independent witnesses.
///
/// Rejects an empty list, containers, mixed scalar kinds and numerically equivalent
/// duplicates such as `1` and `1.0`. Encode/validation reject out-of-range Known
/// indexes and Unknown values that contradict the selected policy.
///
/// # Errors
/// Returns an invalid-definition issue for an empty, mixed-kind, compound, or duplicate literal set.
pub fn json_literal_enum(
    literals: Vec<JsonValue>,
    unknown: UnknownLiteralPolicy,
) -> Result<PureCodec<LiteralEnumValue, JsonValue>, SchemaIssue> {
    let Some(first) = literals.first() else {
        return Err(invalid());
    };
    let kind = literal_kind(first);
    if matches!(kind, ValueKind::Sequence | ValueKind::Record)
        || literals.iter().any(|value| literal_kind(value) != kind)
    {
        return Err(invalid());
    }
    for (index, value) in literals.iter().enumerate() {
        if literals
            .iter()
            .take(index)
            .any(|candidate| literal_equal(candidate, value))
        {
            return Err(invalid());
        }
    }
    let ast = if unknown == UnknownLiteralPolicy::Reject {
        SchemaAst::new(SchemaShape::Union(
            literals
                .iter()
                .map(|value| SchemaAst::new(SchemaShape::Literal(Arc::new(value.clone()))))
                .collect(),
        ))
    } else {
        SchemaAst::opaque()
    };
    let literals: Arc<[JsonValue]> = literals.into();
    let decode = Arc::clone(&literals);
    let decode_kind = kind.clone();
    let validate_literals = Arc::clone(&literals);
    let validate_kind = kind.clone();
    let writer_literals = Arc::clone(&literals);
    let writer_kind = kind.clone();
    Ok(codec! { pure; ast: ast, decode: move |value| {
        decode.iter().position(|literal| literal_equal(literal, value)).map_or_else(
            || if unknown == UnknownLiteralPolicy::Preserve && literal_kind(value) == decode_kind {
                Ok(LiteralEnumValue::Unknown(value.clone()))
            } else {
                Err(SchemaIssue::new(SchemaIssueKind::LiteralMismatch))
            },
            |index| Ok(LiteralEnumValue::Known(index)),
        )
    }, encode: move |value| match value {
        LiteralEnumValue::Known(index) => literals.get(*index).cloned().ok_or_else(invalid),
        LiteralEnumValue::Unknown(value)
            if unknown == UnknownLiteralPolicy::Preserve
                && literal_kind(value) == kind
                && !literals.iter().any(|literal| literal_equal(literal, value)) =>
        {
            Ok(value.clone())
        }
        LiteralEnumValue::Unknown(_) => Err(SchemaIssue::new(SchemaIssueKind::LiteralMismatch)),
    }, }
    .with_type_validator(move |value| {
        enum_value(value, &validate_literals, unknown, &validate_kind).map(|_| ())
    })
    .with_writer(move |value, writer| {
        writer.tree(enum_value(value, &writer_literals, unknown, &writer_kind)?)
    }))
}
/// A managed literal-enum result; unknown values retain their whole document.
pub enum PreparedLiteralEnumValue {
    /// Index into the startup literal list.
    Known(/** Zero-based index identifying the matching declared enum literal. */ usize),
    /// A non-member scalar retained when Preserve is selected.
    Unknown(
        /** Original unmatched value retained for typed validation or diagnostics. */
        super::SharedPreparedJsonValue,
    ),
}
impl PreparedLiteralEnumValue {
    /// Fallibly retain a complete unknown document, or copy the known index.
    ///
    /// # Errors
    /// Returns a memory error if an unknown literal's complete prepared document cannot be retained.
    pub fn try_clone(&self) -> Result<Self, crate::memory::MemoryError> {
        match self {
            Self::Known(index) => Ok(Self::Known(*index)),
            Self::Unknown(value) => Ok(Self::Unknown(value.try_clone()?)),
        }
    }
}
/// Classifies a managed literal token without materializing a native JSON value.
fn managed_literal_kind(value: &super::SharedPreparedJsonValue) -> Result<ValueKind, SchemaIssue> {
    if value.view().kind() == Some(super::PreparedJsonKind::Number) {
        Ok(ValueKind::Number)
    } else {
        super::json_codec::prepared_view_kind(value.view())
    }
}
/// Compares a managed encoded value with a declared literal using exact retained token semantics.
fn managed_enum_equal(
    value: &super::SharedPreparedJsonValue,
    literal: &JsonValue,
) -> Result<bool, SchemaIssue> {
    if let (Some(token), Some(number)) = (value.view().number_token(), literal.as_number()) {
        let left = super::managed_number::ManagedNumber::parse(token).ok_or_else(invalid)?;
        let right =
            super::managed_number::ManagedNumber::parse(number.as_str()).ok_or_else(invalid)?;
        return left
            .compare(right)
            .map(|ordering| ordering == std::cmp::Ordering::Equal)
            .map_err(|error| SchemaIssue::new(SchemaIssueKind::Memory(error)));
    }
    super::managed_literal::equals(value.view(), literal)
}
/// Selects a declared literal index or retains the original unmatched managed value for diagnostics.
fn prepared_enum_value<'a>(
    value: &'a PreparedLiteralEnumValue,
    literals: &[JsonValue],
    templates: &'a [super::SharedPreparedJsonValue],
    unknown: UnknownLiteralPolicy,
    kind: &ValueKind,
) -> Result<&'a super::SharedPreparedJsonValue, SchemaIssue> {
    match value {
        PreparedLiteralEnumValue::Known(index) => templates.get(*index).ok_or_else(invalid),
        PreparedLiteralEnumValue::Unknown(value) => {
            if unknown != UnknownLiteralPolicy::Preserve || managed_literal_kind(value)? != *kind {
                return Err(SchemaIssue::new(SchemaIssueKind::LiteralMismatch));
            }
            for literal in literals {
                if managed_enum_equal(value, literal)? {
                    return Err(SchemaIssue::new(SchemaIssueKind::LiteralMismatch));
                }
            }
            Ok(value)
        }
    }
}
/// Prepare a scalar literal enum; each template retains a full managed document.
///
/// # Errors
/// Returns a literal-set definition, schema preparation, or literal document admission/construction issue.
pub fn json_prepared_literal_enum(
    literals: Vec<JsonValue>,
    unknown: UnknownLiteralPolicy,
    output: &super::PreparedJsonParserPool,
    policy: ParsePolicy,
) -> Result<PureCodec<PreparedLiteralEnumValue, super::SharedPreparedJsonValue>, SchemaIssue> {
    let first = literals.first().ok_or_else(invalid)?;
    let kind = literal_kind(first);
    if matches!(kind, ValueKind::Sequence | ValueKind::Record)
        || literals.iter().any(|value| literal_kind(value) != kind)
    {
        return Err(invalid());
    }
    for (index, value) in literals.iter().enumerate() {
        if literals
            .iter()
            .take(index)
            .any(|previous| literal_equal(previous, value))
        {
            return Err(invalid());
        }
    }
    let ast = if unknown == UnknownLiteralPolicy::Reject {
        SchemaAst::new(SchemaShape::Union(
            literals
                .iter()
                .map(|value| SchemaAst::new(SchemaShape::Literal(Arc::new(value.clone()))))
                .collect(),
        ))
    } else {
        SchemaAst::opaque()
    };
    let mut prepared = Vec::new();
    prepared.try_reserve_exact(literals.len()).map_err(|_| {
        SchemaIssue::new(SchemaIssueKind::Memory(
            crate::memory::MemoryError::BackingAllocationFailed,
        ))
    })?;
    for literal in &literals {
        prepared.push(output.copy_native_template(literal, policy)?);
    }
    let literals: Arc<[JsonValue]> = literals.into();
    let templates: Arc<[super::SharedPreparedJsonValue]> = prepared.into();
    let dec_literals = Arc::clone(&literals);
    let enc_literals = Arc::clone(&literals);
    let val_literals = Arc::clone(&literals);
    let write_literals = Arc::clone(&literals);
    let enc_templates = Arc::clone(&templates);
    let val_templates = Arc::clone(&templates);
    let write_templates = Arc::clone(&templates);
    let dec_kind = kind.clone();
    let enc_kind = kind.clone();
    let val_kind = kind.clone();
    let write_kind = kind;
    Ok(PureCodec::with_context_ast(
        ast,
        move |value: &super::SharedPreparedJsonValue, _| {
            for (index, literal) in dec_literals.iter().enumerate() {
                if managed_enum_equal(value, literal)? {
                    return Ok(PreparedLiteralEnumValue::Known(index));
                }
            }
            if unknown == UnknownLiteralPolicy::Preserve && managed_literal_kind(value)? == dec_kind
            {
                Ok(PreparedLiteralEnumValue::Unknown(
                    value
                        .try_clone()
                        .map_err(|e| SchemaIssue::new(SchemaIssueKind::Memory(e)))?,
                ))
            } else {
                Err(SchemaIssue::new(SchemaIssueKind::LiteralMismatch))
            }
        },
        move |value: &PreparedLiteralEnumValue, _| {
            prepared_enum_value(value, &enc_literals, &enc_templates, unknown, &enc_kind)?
                .try_clone()
                .map_err(|e| SchemaIssue::new(SchemaIssueKind::Memory(e)))
        },
    )
    .with_type_validator(move |value| {
        prepared_enum_value(value, &val_literals, &val_templates, unknown, &val_kind).map(|_| ())
    })
    .with_writer(move |value, writer| {
        prepared_enum_value(
            value,
            &write_literals,
            &write_templates,
            unknown,
            &write_kind,
        )?
        .view()
        .write_to(writer)
    }))
}
/// Report whether an issue represents resource exhaustion rather than a value mismatch.
pub fn resource_failure(issue: &SchemaIssue) -> bool {
    matches!(
        issue.kind(),
        SchemaIssueKind::LimitExceeded { .. }
            | SchemaIssueKind::Memory(_)
            | SchemaIssueKind::ResourceDemand { .. }
            | SchemaIssueKind::PatternBudget
    ) || issue.children().iter().any(resource_failure)
}
/// Retain successful alternative values and bounded ordinary issues, while
/// propagating resource exhaustion immediately instead of trying later branches.
fn branch_matches<A: Send + 'static>(
    codecs: &[PureCodec<A, JsonValue>],
    value: &JsonValue,
    policy: ParsePolicy,
    context: Option<&super::ParseContext>,
) -> Result<Vec<(usize, A)>, SchemaIssue> {
    let policy = super::parse_context::policy(context, policy);
    super::internal::parser::check_limits(value, &policy.limits)?;
    let budget = super::parse_context::budget(context, policy);
    let initial = budget.used();
    let mut matches = Vec::new();
    let mut issues = Vec::new();
    for (index, codec) in codecs.iter().enumerate() {
        budget.available()?;
        let before = budget.used();
        let child = super::parse_context::child(context, IssueSegment::Alternative(index))?;
        match codec.decode_in_ref(value, child.as_ref()) {
            Ok(value) => matches.push((index, value)),
            Err(issue) if resource_failure(&issue) => {
                return Err(issue.at(IssueSegment::Alternative(index)));
            }
            Err(issue) => {
                let issue = issue.at(IssueSegment::Alternative(index));
                budget.record(before, &issue)?;
                issues.push(issue);
            }
        }
    }
    if matches.is_empty() {
        let issue = SchemaIssue::new(SchemaIssueKind::NoAlternative).with_children(issues);
        budget.record(initial, &issue)?;
        Err(issue)
    } else {
        Ok(matches)
    }
}
/// Counts or selects alternatives using genuine borrowed validators rather than encoder fallback.
fn typed_matches<A: Send + 'static>(
    codecs: &[PureCodec<A, JsonValue>],
    value: &A,
    policy: ParsePolicy,
    context: Option<&super::ParseContext>,
) -> Result<Vec<usize>, SchemaIssue> {
    let policy = super::parse_context::policy(context, policy);
    let budget = super::parse_context::budget(context, policy);
    let initial = budget.used();
    let mut matches = Vec::new();
    let mut issues = Vec::new();
    for (index, codec) in codecs.iter().enumerate() {
        budget.available()?;
        let before = budget.used();
        let child = super::parse_context::child(context, IssueSegment::Alternative(index))?;
        match codec.validate_in_ref(value, child.as_ref()) {
            Ok(()) => matches.push(index),
            Err(issue) if resource_failure(&issue) => {
                return Err(issue.at(IssueSegment::Alternative(index)));
            }
            Err(issue) => {
                let issue = issue.at(IssueSegment::Alternative(index));
                budget.record(before, &issue)?;
                issues.push(issue);
            }
        }
    }
    if matches.is_empty() {
        let issue = SchemaIssue::new(SchemaIssueKind::NoAlternative).with_children(issues);
        budget.record(initial, &issue)?;
        Err(issue)
    } else {
        Ok(matches)
    }
}
/// Require exactly one successful alternative and return its owned decoded value.
///
/// Zero matches produce `NoAlternative`; multiple matches produce
/// `AmbiguousAlternatives`. Resource failures stop evaluation immediately and
/// ordinary branch errors carry alternative paths within the issue budget.
/// `select_encode` chooses an alternative index. Independent type validation and
/// writing exist only if every branch supplies the required genuine witnesses;
/// those paths verify that exactly one typed branch matches the selected index.
///
/// # Errors
/// Returns an invalid candidate-count or schema preparation issue.
pub fn json_one_of<A: Send + 'static>(
    codecs: Vec<PureCodec<A, JsonValue>>,
    select_encode: impl Fn(&A) -> usize + Send + Sync + 'static,
    policy: ParsePolicy,
) -> Result<PureCodec<A, JsonValue>, SchemaIssue> {
    if codecs.is_empty() || codecs.len() > policy.limits.collection.get() {
        return Err(invalid());
    }
    let ast = SchemaAst::new(SchemaShape::Checked {
        source: SchemaAst::new(SchemaShape::Union(
            codecs.iter().map(|c| c.ast().clone()).collect(),
        )),
        name: "oneOf".into(),
    });
    let codecs: Arc<[PureCodec<A, JsonValue>]> = codecs.into();
    let decode = Arc::clone(&codecs);
    let validate = Arc::clone(&codecs);
    let write = Arc::clone(&codecs);
    let has_validator = codecs.iter().all(PureCodec::has_type_validator);
    let has_writer = has_validator && codecs.iter().all(PureCodec::has_writer);
    let select = Arc::new(select_encode);
    let validate_select = Arc::clone(&select);
    let write_select = Arc::clone(&select);
    let result = PureCodec::with_context_ast(
        ast,
        move |value, context| {
            let mut matches = branch_matches(&decode, value, policy, context)?;
            if matches.len() != 1 {
                return Err(SchemaIssue::new(SchemaIssueKind::AmbiguousAlternatives {
                    matches: matches.iter().map(|(index, _)| *index).collect(),
                }));
            }
            matches.pop().map(|(_, value)| value).ok_or_else(invalid)
        },
        move |value, context| {
            let selected = select(value);
            let child = super::parse_context::child(context, IssueSegment::Alternative(selected))?;
            let encoded = codecs
                .get(selected)
                .ok_or_else(invalid)?
                .encode_in_ref(value, child.as_ref())?;
            let matches = branch_matches(&codecs, &encoded, policy, context)?;
            if matches.len() != 1 {
                return Err(SchemaIssue::new(SchemaIssueKind::AmbiguousAlternatives {
                    matches: matches.iter().map(|(index, _)| *index).collect(),
                }));
            }
            Ok(encoded)
        },
    );
    let result = if has_validator {
        result.with_context_type_validator(move |value, context| {
            let matches = typed_matches(&validate, value, policy, context)?;
            if matches.len() != 1 {
                return Err(SchemaIssue::new(SchemaIssueKind::AmbiguousAlternatives {
                    matches,
                }));
            }
            if matches.first().copied() != Some(validate_select(value)) {
                return Err(invalid());
            }
            Ok(())
        })
    } else {
        result
    };
    Ok(if has_writer {
        result.with_writer(move |value, writer| {
            let matches = typed_matches(&write, value, policy, None)?;
            if matches.len() != 1 {
                return Err(SchemaIssue::new(SchemaIssueKind::AmbiguousAlternatives {
                    matches,
                }));
            }
            let selected = write_select(value);
            if matches.first().copied() != Some(selected) {
                return Err(invalid());
            }
            write
                .get(selected)
                .ok_or_else(invalid)?
                .write_into(value, writer)
        })
    } else {
        result
    })
}
/// An immutable original JSON input and the owned results of every matching alternative.
///
/// Only [`json_any_of`] constructs this invariant. Encoding returns the retained
/// input without replaying decoders or choosing one branch; inspect results with
/// [`Self::matches`] and the original representation with [`Self::input`].
pub struct AnyOfValue<A> {
    /// Owned encoded input or borrowed value cursor retained until its children are consumed.
    input: JsonValue,
    /// Variant-selection predicate or retained branch indices matched by this operation.
    matches: Vec<(usize, A)>,
}
impl<A> AnyOfValue<A> {
    /// Borrow the original representation retained by a successful anyOf decode.
    #[must_use]
    pub const fn input(&self) -> &JsonValue {
        &self.input
    }
    /// Borrow successful `(alternative_index, decoded_value)` pairs in declaration order.
    #[must_use]
    pub fn matches(&self) -> &[(usize, A)] {
        &self.matches
    }
}
/// Require at least one successful branch and retain all matches plus the original input.
///
/// No-match errors include bounded alternative failures; resource exhaustion stops
/// immediately. Encoding preserves the retained representation without decoder
/// replay. An independent validator requires all child validators; direct writing
/// uses the retained checked JSON input rather than child encoders.
///
/// # Errors
/// Returns an invalid candidate-count or schema preparation issue.
pub fn json_any_of<A: Send + 'static>(
    codecs: Vec<PureCodec<A, JsonValue>>,
    policy: ParsePolicy,
) -> Result<PureCodec<AnyOfValue<A>, JsonValue>, SchemaIssue> {
    if codecs.is_empty() || codecs.len() > policy.limits.collection.get() {
        return Err(invalid());
    }
    let ast = SchemaAst::new(SchemaShape::Union(
        codecs.iter().map(|c| c.ast().clone()).collect(),
    ));
    let codecs: Arc<[PureCodec<A, JsonValue>]> = codecs.into();
    let decode = Arc::clone(&codecs);
    let validate = Arc::clone(&codecs);
    let write = Arc::clone(&codecs);
    let has_validator = codecs.iter().all(PureCodec::has_type_validator);
    let result = PureCodec::with_context_ast(
        ast,
        move |value: &JsonValue, context| {
            Ok(AnyOfValue {
                input: value.clone(),
                matches: branch_matches(&decode, value, policy, context)?,
            })
        },
        move |value: &AnyOfValue<A>, context| {
            let active = super::parse_context::policy(context, policy);
            super::internal::parser::check_limits(&value.input, &active.limits)?;
            Ok(value.input.clone())
        },
    );
    let result = if has_validator {
        result.with_context_type_validator(move |value: &AnyOfValue<A>, context| {
            validate_any(value, &validate, policy, context)
        })
    } else {
        result
    };
    // anyOf stores its original JSON as part of the typed value. This is its
    // explicit retained-input writer, never a fallback to a child encoder.
    Ok(if has_validator {
        result.with_writer(move |value, writer| {
            validate_any(value, &write, policy, None)?;
            writer.tree(&value.input)
        })
    } else {
        result
    })
}
/// Checks alternatives with their independent validators under the selected shared issue/resource policy.
fn validate_any<A: Send + 'static>(
    value: &AnyOfValue<A>,
    codecs: &[PureCodec<A, JsonValue>],
    policy: ParsePolicy,
    context: Option<&super::ParseContext>,
) -> Result<(), SchemaIssue> {
    let active = super::parse_context::policy(context, policy);
    super::internal::parser::check_limits(&value.input, &active.limits)?;
    if value.matches.is_empty() {
        return Err(invalid());
    }
    for (index, value) in &value.matches {
        let child = super::parse_context::child(context, IssueSegment::Alternative(*index))?;
        codecs
            .get(*index)
            .ok_or_else(invalid)?
            .validate_in_ref(value, child.as_ref())
            .map_err(|issue| issue.at(IssueSegment::Alternative(*index)))?;
    }
    Ok(())
}
/// Combines compatible decoded/encoded constraint results, returning a merge-conflict issue for incompatible values.
fn merge(left: &mut JsonValue, right: JsonValue) -> Result<(), SchemaIssue> {
    match (&mut *left, right) {
        (JsonValue::Object(left), JsonValue::Object(right)) => {
            for (name, value) in right {
                match left.get_mut(&name) {
                    Some(previous) => merge(previous, value)
                        .map_err(|issue| issue.at(IssueSegment::Field(Arc::from(name.as_str()))))?,
                    None => {
                        left.insert(name, value);
                    }
                }
            }
            Ok(())
        }
        (left, right) if literal_equal(left, &right) => Ok(()),
        _ => Err(SchemaIssue::new(SchemaIssueKind::MergeConflict)),
    }
}
/// Require every branch to decode and return the branch indexed by `select_decode`.
///
/// Encoding merges branch outputs recursively: object fields combine, while
/// conflicting values yield `MergeConflict`. Rejects an invalid selected index or
/// excessive branch count. Type validation requires all child validators; direct
/// writing requires all child writers and merges their checked outputs under the
/// supplied policy without invoking ordinary encoders.
///
/// # Errors
/// Returns an invalid candidate selection/count or schema preparation issue.
pub fn json_all_of<A: Send + 'static>(
    codecs: Vec<PureCodec<A, JsonValue>>,
    select_decode: usize,
    policy: ParsePolicy,
) -> Result<PureCodec<A, JsonValue>, SchemaIssue> {
    if codecs.get(select_decode).is_none() || codecs.len() > policy.limits.collection.get() {
        return Err(invalid());
    }
    let ast = SchemaAst::new(SchemaShape::Checked {
        source: SchemaAst::opaque(),
        name: "allOf".into(),
    });
    let codecs: Arc<[PureCodec<A, JsonValue>]> = codecs.into();
    let decode = Arc::clone(&codecs);
    let validate = Arc::clone(&codecs);
    let write = Arc::clone(&codecs);
    let has_validator = codecs.iter().all(PureCodec::has_type_validator);
    let has_writer = codecs.iter().all(PureCodec::has_writer);
    let result = PureCodec::with_context_ast(
        ast,
        move |value, context| {
            let active = super::parse_context::policy(context, policy);
            super::internal::parser::check_limits(value, &active.limits)?;
            let budget = super::parse_context::budget(context, active);
            let initial = budget.used();
            let mut issues = Vec::new();
            let mut selected = None;

            for (index, codec) in decode.iter().enumerate() {
                if active.errors != super::SchemaErrorMode::First {
                    budget.available()?;
                }
                let before = budget.used();
                let child = super::parse_context::child(context, IssueSegment::Alternative(index))?;
                match codec.decode_in_ref(value, child.as_ref()) {
                    Ok(decoded) => {
                        if index == select_decode {
                            selected = Some(decoded);
                        }
                    }
                    Err(issue) => retain_decode_issue(
                        &mut issues,
                        issue.at(IssueSegment::Alternative(index)),
                        active,
                        &budget,
                        before,
                    )?,
                }
            }
            finish_decode_issues(issues, &budget, initial)?;
            selected.ok_or_else(invalid)
        },
        move |value, context| {
            let active = super::parse_context::policy(context, policy);
            let mut encoded = None;
            for (index, codec) in codecs.iter().enumerate() {
                let child = super::parse_context::child(context, IssueSegment::Alternative(index))?;
                let next = codec
                    .encode_in_ref(value, child.as_ref())
                    .map_err(|issue| issue.at(IssueSegment::Alternative(index)))?;
                super::internal::parser::check_limits(&next, &active.limits)?;
                match &mut encoded {
                    Some(previous) => merge(previous, next)?,
                    None => encoded = Some(next),
                }
            }
            let encoded = encoded.ok_or_else(invalid)?;
            super::internal::parser::check_limits(&encoded, &active.limits)?;
            Ok(encoded)
        },
    );
    let result = if has_validator {
        result.with_context_type_validator(move |value, context| {
            for (index, codec) in validate.iter().enumerate() {
                let child = super::parse_context::child(context, IssueSegment::Alternative(index))?;
                codec
                    .validate_in_ref(value, child.as_ref())
                    .map_err(|issue| issue.at(IssueSegment::Alternative(index)))?;
            }
            Ok(())
        })
    } else {
        result
    };
    Ok(if has_writer {
        result.with_writer(move |value, writer| {
            let mut encoded = None;
            for (index, codec) in write.iter().enumerate() {
                let bytes = codec
                    .write(value, writer.policy())
                    .map_err(|issue| issue.at(IssueSegment::Alternative(index)))?;
                let next = super::internal::parser::parse_json_bytes(&bytes, policy)?;
                match &mut encoded {
                    Some(previous) => merge(previous, next)?,
                    None => encoded = Some(next),
                }
            }
            writer.tree(&encoded.ok_or_else(invalid)?)
        })
    } else {
        result
    })
}

/// Records one child decode issue while preserving fail-fast and physical/resource termination rules.
fn retain_decode_issue(
    issues: &mut Vec<SchemaIssue>,
    issue: SchemaIssue,
    policy: ParsePolicy,
    budget: &super::parse_context::IssueBudget,
    before: usize,
) -> Result<(), SchemaIssue> {
    if policy.errors == super::SchemaErrorMode::First || resource_failure(&issue) {
        return Err(issue);
    }
    budget.record(before, &issue)?;
    issues.push(issue);
    Ok(())
}

/// Combines accumulated child issues using the selected issue storage, or returns the successful decoded value.
fn finish_decode_issues(
    mut issues: Vec<SchemaIssue>,
    budget: &super::parse_context::IssueBudget,
    initial: usize,
) -> Result<(), SchemaIssue> {
    if issues.is_empty() {
        return Ok(());
    }
    let issue = if issues.len() == 1 {
        issues.remove(0)
    } else {
        SchemaIssue::new(SchemaIssueKind::Multiple).with_children(issues)
    };
    budget.record(initial, &issue)?;
    Err(issue)
}
/// Inclusive array-length bounds and optional JSON/type-side uniqueness checks.
#[derive(Clone, Copy, Debug)]
pub struct ArrayConstraints {
    /// Minimum number of array elements, inclusive.
    pub minimum: usize,
    /// Maximum number of array elements, inclusive and no greater than policy width.
    pub maximum: usize,
    /// Require unique JSON elements; type-side checks additionally need a semantic equality witness.
    pub unique: bool,
}
/// Constrain array width and optional uniqueness, using the caller's traversal policy.
///
/// Rejects reversed bounds or a maximum above policy width. JSON uniqueness uses
/// numeric-aware literal equality. Independent typed uniqueness and writing need
/// [`PureCodec::with_equivalence`] on the element codec; missing witnesses are
/// not replaced by encoding/decoding round trips.
///
/// # Errors
/// Returns an invalid array-bound or schema preparation issue.
pub fn json_array_constraints<A: Send + 'static>(
    element: PureCodec<A, JsonValue>,
    constraints: ArrayConstraints,
    policy: ParsePolicy,
) -> Result<PureCodec<Vec<A>, JsonValue>, SchemaIssue> {
    if constraints.minimum > constraints.maximum
        || constraints.maximum > policy.limits.collection.get()
    {
        return Err(invalid());
    }
    let equivalent = element.equivalence();
    let validation_equivalent = equivalent.as_ref().map(Arc::clone);
    let writer_equivalent = equivalent.as_ref().map(Arc::clone);
    let base = super::json_array(element, Some(policy.limits.collection));
    let decode = base.clone();
    let validate = base.clone();
    let write = base.clone();
    let has_validator = base.has_type_validator() && (!constraints.unique || equivalent.is_some());
    let has_writer = base.has_writer() && (!constraints.unique || equivalent.is_some());
    let result = PureCodec::with_context_ast(
        base.ast().derive(SchemaShape::Checked {
            source: base.ast().clone(),
            name: "array_constraints".into(),
        }),
        move |value, context| {
            let active = super::parse_context::policy(context, policy);
            super::internal::parser::check_limits(value, &active.limits)?;
            let JsonValue::Array(items) = value else {
                return Err(invalid());
            };
            check_array_length(items.len(), constraints, active)?;
            if constraints.unique {
                for (index, item) in items.iter().enumerate() {
                    if items
                        .iter()
                        .take(index)
                        .any(|previous| literal_equal(previous, item))
                    {
                        return Err(
                            constraint("uniqueItems", "true").at(IssueSegment::Index(index))
                        );
                    }
                }
            }
            decode.decode_in_ref(value, context)
        },
        move |value, context| {
            let active = super::parse_context::policy(context, policy);
            check_array_length(value.len(), constraints, active)?;
            let encoded = base.encode_in_ref(value, context)?;
            if constraints.unique {
                let JsonValue::Array(items) = &encoded else {
                    return Err(invalid());
                };
                for (index, item) in items.iter().enumerate() {
                    if items
                        .iter()
                        .take(index)
                        .any(|previous| literal_equal(previous, item))
                    {
                        return Err(
                            constraint("uniqueItems", "true").at(IssueSegment::Index(index))
                        );
                    }
                }
            }
            Ok(encoded)
        },
    );
    let result = if has_validator {
        result.with_context_type_validator(move |value: &Vec<A>, context| {
            check_array_length(
                value.len(),
                constraints,
                super::parse_context::policy(context, policy),
            )?;
            check_typed_unique(value, constraints, validation_equivalent.as_deref())?;
            validate.validate_in_ref(value, context)
        })
    } else {
        result
    };
    Ok(if has_writer {
        result.with_writer(move |value, writer| {
            check_array_length(value.len(), constraints, policy)?;
            check_typed_unique(value, constraints, writer_equivalent.as_deref())?;
            write.write_into(value, writer)
        })
    } else {
        result
    })
}
#[derive(Clone)]
/// Retained operands used to report array length and uniqueness violations.
struct PreparedArrayDiagnostics {
    /// Constraint identifier retained for length-failure diagnostics.
    length_name: Arc<str>,
    /// Constraint operand retained for length-failure diagnostics.
    length_operand: Arc<str>,
    /// Constraint identifier used when duplicate array values are detected.
    unique_name: Arc<str>,
    /// Constraint operand retained for uniqueness diagnostics.
    unique_operand: Arc<str>,
}
impl PreparedArrayDiagnostics {
    /// Constructs a length-constraint issue retaining the selected operand and actual collection size.
    fn length(
        &self,
        length: usize,
        constraints: ArrayConstraints,
        policy: ParsePolicy,
    ) -> Result<(), SchemaIssue> {
        if length > policy.limits.collection.get() {
            return Err(SchemaIssue::new(SchemaIssueKind::LimitExceeded {
                resource: SchemaResource::Width,
            }));
        }
        if length < constraints.minimum || length > constraints.maximum {
            return Err(SchemaIssue::new(SchemaIssueKind::Constraint {
                name: Arc::clone(&self.length_name),
                operand: Arc::clone(&self.length_operand),
            }));
        }
        Ok(())
    }
    /// Constructs the uniqueness diagnostic for the detected duplicate array element.
    fn duplicate(&self) -> SchemaIssue {
        SchemaIssue::new(SchemaIssueKind::Constraint {
            name: Arc::clone(&self.unique_name),
            operand: Arc::clone(&self.unique_operand),
        })
    }
    /// Checks encoded array uniqueness using the selected encoded-value equivalence semantics.
    fn encoded_unique(
        &self,
        value: &super::SharedPreparedJsonValue,
        prefix: impl Fn(SchemaIssue, usize) -> SchemaIssue,
    ) -> Result<(), SchemaIssue> {
        let mut current = value.view().first_child();
        let mut index = 0usize;
        while let Some(item) = current {
            let mut previous = value.view().first_child();
            for _ in 0..index {
                let candidate = previous.ok_or_else(invalid)?;
                if super::managed_literal::numeric_structural_equal(candidate, item)? {
                    return Err(prefix(self.duplicate(), index));
                }
                previous = candidate.next_sibling();
            }
            current = item.next_sibling();
            index = index.checked_add(1).ok_or_else(|| {
                SchemaIssue::new(SchemaIssueKind::Memory(
                    crate::memory::MemoryError::ArithmeticOverflow,
                ))
            })?;
        }
        Ok(())
    }
    /// Checks typed array uniqueness using the child's independent semantic-equivalence witness.
    fn typed_unique<A>(
        &self,
        values: &[A],
        constraints: ArrayConstraints,
        equivalent: Option<&SemanticEquality<A>>,
        prefix: impl Fn(SchemaIssue, usize) -> SchemaIssue,
    ) -> Result<(), SchemaIssue> {
        if constraints.unique {
            let equivalent =
                equivalent.ok_or_else(|| SchemaIssue::new(SchemaIssueKind::MissingValidator))?;
            for (index, value) in values.iter().enumerate() {
                if values
                    .iter()
                    .take(index)
                    .any(|previous| equivalent(previous, value))
                {
                    return Err(prefix(self.duplicate(), index));
                }
            }
        }
        Ok(())
    }
}
/// Apply array constraints to managed values with actual prepared backing.
///
/// # Errors
/// Returns an invalid array-bound or schema preparation issue.
pub fn json_prepared_array_constraints<A: Send + 'static>(
    element: PureCodec<A, super::SharedPreparedJsonValue>,
    constraints: ArrayConstraints,
    policy: ParsePolicy,
    arrays: Arc<super::PreparedJsonArrayPool<A>>,
    output: Arc<super::PreparedJsonParserPool>,
    validation: Arc<super::PreparedJsonValidationPool>,
) -> Result<PureCodec<super::PreparedJsonArray<A>, super::SharedPreparedJsonValue>, SchemaIssue> {
    if constraints.minimum > constraints.maximum
        || constraints.maximum > policy.limits.collection.get()
    {
        return Err(invalid());
    }
    let diagnostics = PreparedArrayDiagnostics {
        length_name: Arc::from("arrayLength"),
        length_operand: Arc::from(format!("{}..={}", constraints.minimum, constraints.maximum)),
        unique_name: Arc::from("uniqueItems"),
        unique_operand: Arc::from("true"),
    };
    let equivalent = element.equivalence();
    let validator_eq = equivalent.as_ref().map(Arc::clone);
    let writer_eq = equivalent.as_ref().map(Arc::clone);
    let base = super::json_prepared_array(
        element,
        arrays,
        output,
        policy,
        Some(policy.limits.collection),
    );
    let decode = base.clone();
    let validate = base.clone();
    let write = base.clone();
    let has_validator = base.has_type_validator() && (!constraints.unique || equivalent.is_some());
    let has_writer = base.has_writer() && (!constraints.unique || equivalent.is_some());
    let decode_diag = diagnostics.clone();
    let validate_diag = diagnostics.clone();
    let writer_diag = diagnostics.clone();
    let result = PureCodec::with_context_ast(
        base.ast().derive(SchemaShape::Checked {
            source: base.ast().clone(),
            name: Arc::from("array_constraints"),
        }),
        move |value: &super::SharedPreparedJsonValue, context| {
            let active = super::parse_context::policy(context, policy);
            validation.check_parse_limits(value, &active.limits)?;
            if value.view().kind() != Some(super::PreparedJsonKind::Array) {
                return Err(invalid());
            }
            decode_diag.length(value.view().len(), constraints, active)?;
            if constraints.unique {
                decode_diag.encoded_unique(value, |issue, index| {
                    super::prepared_issue_at(context, issue, IssueSegment::Index(index))
                })?;
            }
            decode.decode_in_ref(value, context)
        },
        move |value: &super::PreparedJsonArray<A>, context| {
            let active = super::parse_context::policy(context, policy);
            diagnostics.length(value.as_slice().len(), constraints, active)?;
            let encoded = base.encode_in_ref(value, context)?;
            if constraints.unique {
                if encoded.view().kind() != Some(super::PreparedJsonKind::Array) {
                    return Err(invalid());
                }
                diagnostics.encoded_unique(&encoded, |issue, index| {
                    super::prepared_issue_at(context, issue, IssueSegment::Index(index))
                })?;
            }
            Ok(encoded)
        },
    );
    let result = if has_validator {
        result.with_context_type_validator(move |value: &super::PreparedJsonArray<A>, context| {
            validate_diag.length(
                value.as_slice().len(),
                constraints,
                super::parse_context::policy(context, policy),
            )?;
            validate_diag.typed_unique(
                value.as_slice(),
                constraints,
                validator_eq.as_deref(),
                |issue, index| super::prepared_issue_at(context, issue, IssueSegment::Index(index)),
            )?;
            validate.validate_in_ref(value, context)
        })
    } else {
        result
    };
    Ok(if has_writer {
        result.with_writer(move |value, writer| {
            writer_diag.length(value.as_slice().len(), constraints, policy)?;
            writer_diag.typed_unique(
                value.as_slice(),
                constraints,
                writer_eq.as_deref(),
                |issue, index| writer.issue_at(issue, IssueSegment::Index(index)),
            )?;
            write.write_into(value, writer)
        })
    } else {
        result
    })
}
/// Rejects array lengths outside the checked lower/upper bounds before dispatching child codecs.
fn check_array_length(
    length: usize,
    constraints: ArrayConstraints,
    policy: ParsePolicy,
) -> Result<(), SchemaIssue> {
    if length > policy.limits.collection.get() {
        return Err(SchemaIssue::new(SchemaIssueKind::LimitExceeded {
            resource: SchemaResource::Width,
        }));
    }
    if length < constraints.minimum || length > constraints.maximum {
        return Err(constraint(
            "arrayLength",
            format!("{}..={}", constraints.minimum, constraints.maximum),
        ));
    }
    Ok(())
}
/// Child-provided semantic equivalence callback used to check typed array uniqueness.
type SemanticEquality<A> = dyn Fn(&A, &A) -> bool + Send + Sync;
/// Checks typed element duplicates using the selected genuine equality witness.
fn check_typed_unique<A>(
    values: &[A],
    constraints: ArrayConstraints,
    equivalent: Option<&SemanticEquality<A>>,
) -> Result<(), SchemaIssue> {
    if constraints.unique {
        let equivalent =
            equivalent.ok_or_else(|| SchemaIssue::new(SchemaIssueKind::MissingValidator))?;
        for (index, value) in values.iter().enumerate() {
            if values
                .iter()
                .take(index)
                .any(|previous| equivalent(previous, value))
            {
                return Err(constraint("uniqueItems", "true").at(IssueSegment::Index(index)));
            }
        }
    }
    Ok(())
}
/// A positional prefix codec and whether its encoded position may be absent.
pub struct PrefixElement<A> {
    /// Codec for this prefix position; all positions share the prefix payload type.
    pub codec: PureCodec<A, JsonValue>,
    /// Whether decoding an absent position is an error.
    pub required: bool,
}
/// Owned decoded prefix slots and homogeneous remaining elements.
pub struct PrefixValue<A, B> {
    /// One slot per declared prefix position; None denotes trailing absence, not JSON null.
    pub prefix: Vec<Option<A>>,
    /// Elements after the declared prefix, validated by the optional rest codec.
    pub rest: Vec<B>,
}
/// Describe positional prefix entries and an optional homogeneous rest codec.
///
/// Required positions cannot be absent. Encoding/validation reject holes followed
/// by present slots or rest elements; absence is supported only at the end. When
/// `rest` is None, extra elements are rejected. Independent validation and writing
/// are exposed only if each participating child has the corresponding witness.
///
/// # Errors
/// Returns an invalid prefix/rest definition or schema preparation issue.
pub fn json_prefix_rest<A: Send + 'static, B: Send + 'static>(
    prefix: Vec<PrefixElement<A>>,
    rest: Option<PureCodec<B, JsonValue>>,
    policy: ParsePolicy,
) -> Result<PureCodec<PrefixValue<A, B>, JsonValue>, SchemaIssue> {
    if prefix.len() > policy.limits.collection.get() {
        return Err(invalid());
    }
    let prefix: Arc<[PrefixElement<A>]> = prefix.into();
    let decode = Arc::clone(&prefix);
    let decode_rest = rest.clone();
    let validate_prefix = Arc::clone(&prefix);
    let validate_rest = rest.clone();
    let write_prefix = Arc::clone(&prefix);
    let write_rest = rest.clone();
    let has_validator = prefix.iter().all(|p| p.codec.has_type_validator())
        && rest.as_ref().is_none_or(PureCodec::has_type_validator);
    let has_writer = prefix.iter().all(|p| p.codec.has_writer())
        && rest.as_ref().is_none_or(PureCodec::has_writer);
    let result = PureCodec::with_context_ast(
        SchemaAst::opaque(),
        move |value, context| {
            decode_prefix_value(value, context, policy, &decode, decode_rest.as_ref())
        },
        move |value: &PrefixValue<A, B>, context| {
            let policy = super::parse_context::policy(context, policy);
            if value.prefix.len() != prefix.len() {
                return Err(invalid());
            }
            let mut encoded = Vec::new();
            let mut absent = false;
            for (index, (value, element)) in value.prefix.iter().zip(prefix.iter()).enumerate() {
                match value {
                    Some(value) if !absent => encoded.push(
                        element
                            .codec
                            .encode_in_ref(
                                value,
                                super::parse_context::child(context, IssueSegment::Index(index))?
                                    .as_ref(),
                            )
                            .map_err(|issue| issue.at(IssueSegment::Index(index)))?,
                    ),
                    None if !element.required => absent = true,
                    _ => return Err(invalid()),
                }
            }
            if absent && !value.rest.is_empty() {
                return Err(invalid());
            }
            for (offset, value) in value.rest.iter().enumerate() {
                let index = prefix.len().saturating_add(offset);
                let codec = rest.as_ref().ok_or_else(invalid)?;
                encoded.push(codec.encode_in_ref(
                    value,
                    super::parse_context::child(context, IssueSegment::Index(index))?.as_ref(),
                )?);
            }
            let value = JsonValue::Array(encoded);
            super::internal::parser::check_limits(&value, &policy.limits)?;
            Ok(value)
        },
    );
    let result = if has_validator {
        result.with_context_type_validator(move |value, context| {
            validate_prefix_value(
                value,
                &validate_prefix,
                validate_rest.as_ref(),
                super::parse_context::policy(context, policy),
                context,
            )
        })
    } else {
        result
    };
    Ok(if has_writer {
        result.with_writer(move |value, writer| {
            write_prefix_value(value, writer, &write_prefix, write_rest.as_ref(), policy)
        })
    } else {
        result
    })
}
/// Writes checked positional prefix and additional elements with direct child writer witnesses.
fn write_prefix_value<A: Send + 'static, B: Send + 'static>(
    value: &PrefixValue<A, B>,
    writer: &mut super::JsonWriter,
    prefix: &[PrefixElement<A>],
    rest: Option<&PureCodec<B, JsonValue>>,
    policy: ParsePolicy,
) -> Result<(), SchemaIssue> {
    check_prefix_layout(value, prefix, rest.is_some(), policy)?;
    writer.begin_array()?;
    for (index, (value, element)) in value.prefix.iter().zip(prefix.iter()).enumerate() {
        if let Some(value) = value {
            element
                .codec
                .write_into(value, writer)
                .map_err(|issue| issue.at(IssueSegment::Index(index)))?;
        }
    }
    for (offset, value) in value.rest.iter().enumerate() {
        rest.ok_or_else(invalid)?
            .write_into(value, writer)
            .map_err(|issue| issue.at(IssueSegment::Index(prefix.len().saturating_add(offset))))?;
    }
    writer.end_array()
}
/// Decodes positional prefix elements and applies the selected additional-element rule with index paths.
fn decode_prefix_value<A: Send + 'static, B: Send + 'static>(
    value: &JsonValue,
    context: Option<&super::ParseContext>,
    policy: ParsePolicy,
    prefix: &[PrefixElement<A>],
    rest: Option<&PureCodec<B, JsonValue>>,
) -> Result<PrefixValue<A, B>, SchemaIssue> {
    let policy = super::parse_context::policy(context, policy);
    super::internal::parser::check_limits(value, &policy.limits)?;
    let JsonValue::Array(items) = value else {
        return Err(SchemaIssue::new(SchemaIssueKind::TypeMismatch {
            expected: ValueKind::Sequence,
            actual: value_kind(value),
        }));
    };
    let mut values = Vec::new();
    for (index, element) in prefix.iter().enumerate() {
        match items.get(index) {
            Some(value) => values.push(Some(
                element
                    .codec
                    .decode_in_ref(
                        value,
                        super::parse_context::child(context, IssueSegment::Index(index))?.as_ref(),
                    )
                    .map_err(|issue| issue.at(IssueSegment::Index(index)))?,
            )),
            None if !element.required => values.push(None),
            None => {
                return Err(
                    constraint("requiredPrefix", index.to_string()).at(IssueSegment::Index(index))
                );
            }
        }
    }
    let mut remaining = Vec::new();
    for (index, value) in items.iter().enumerate().skip(prefix.len()) {
        let codec = rest.ok_or_else(|| constraint("additionalItems", "false"))?;
        remaining.push(
            codec
                .decode_in_ref(
                    value,
                    super::parse_context::child(context, IssueSegment::Index(index))?.as_ref(),
                )
                .map_err(|issue| issue.at(IssueSegment::Index(index)))?,
        );
    }
    Ok(PrefixValue {
        prefix: values,
        rest: remaining,
    })
}
/// Rejects incomplete or inconsistent positional prefix definitions before child execution.
fn check_prefix_layout<A, B>(
    value: &PrefixValue<A, B>,
    prefix: &[PrefixElement<A>],
    has_rest: bool,
    policy: ParsePolicy,
) -> Result<(), SchemaIssue> {
    if value.prefix.len() != prefix.len() {
        return Err(invalid());
    }
    let mut absent = false;
    let mut length = value.rest.len();
    for (index, (value, element)) in value.prefix.iter().zip(prefix).enumerate() {
        match value {
            Some(_) if !absent => length = length.saturating_add(1),
            None if !element.required => absent = true,
            _ => {
                return Err(
                    constraint("requiredPrefix", index.to_string()).at(IssueSegment::Index(index))
                );
            }
        }
    }
    if (!has_rest || absent) && !value.rest.is_empty() {
        return Err(constraint("additionalItems", "false"));
    }
    if length > policy.limits.collection.get() {
        return Err(SchemaIssue::new(SchemaIssueKind::LimitExceeded {
            resource: SchemaResource::Width,
        }));
    }
    Ok(())
}
/// Validates borrowed prefix elements independently of encoding and preserves their index paths.
fn validate_prefix_value<A: Send + 'static, B: Send + 'static>(
    value: &PrefixValue<A, B>,
    prefix: &[PrefixElement<A>],
    rest: Option<&PureCodec<B, JsonValue>>,
    policy: ParsePolicy,
    context: Option<&super::ParseContext>,
) -> Result<(), SchemaIssue> {
    check_prefix_layout(value, prefix, rest.is_some(), policy)?;
    for (index, (value, element)) in value.prefix.iter().zip(prefix).enumerate() {
        if let Some(value) = value {
            let child = super::parse_context::child(context, IssueSegment::Index(index))?;
            element
                .codec
                .validate_in_ref(value, child.as_ref())
                .map_err(|issue| issue.at(IssueSegment::Index(index)))?;
        }
    }
    for (offset, value) in value.rest.iter().enumerate() {
        let index = prefix.len().saturating_add(offset);
        let child = super::parse_context::child(context, IssueSegment::Index(index))?;
        rest.ok_or_else(invalid)?
            .validate_in_ref(value, child.as_ref())
            .map_err(|issue| issue.at(IssueSegment::Index(index)))?;
    }
    Ok(())
}
/// How to handle a property name matching more than one pattern-property route.
#[derive(Clone, Copy, Debug)]
pub enum MultiplePatternPolicy {
    /// Reject a property name matching multiple patterns, even if their values could agree.
    Reject,
    /// Run every matching route; their encoded or written values must merge without conflict.
    ValidateAll,
}
/// A checked name pattern and the value codec selected by its match.
pub struct PatternProperty<A> {
    /// Bounded regex selecting matching property names.
    pub pattern: CheckedPattern,
    /// Value codec applied when this property-name pattern matches.
    pub codec: PureCodec<A, JsonValue>,
}
/// Property-name validation, declared/pattern routes, additional values and width bounds.
///
/// Declared routes and matching patterns apply together. The additional route is
/// used only when neither matches. These declarations route present properties;
/// they do not impose required-field presence.
pub struct ObjectConstraints<A> {
    /// Codec validating each property name as a JSON string; typed directions require its independent validator.
    pub names: PureCodec<String, JsonValue>,
    /// Named value routes applied alongside any matching pattern routes.
    pub declared: BTreeMap<String, PureCodec<A, JsonValue>>,
    /// Pattern routes searched in declaration order, with shared configured search demand.
    pub patterns: Vec<PatternProperty<A>>,
    /// Fallback codec for otherwise unmatched names; None rejects them as unknown fields.
    pub additional: Option<PureCodec<A, JsonValue>>,
    /// Minimum number of present object properties, inclusive.
    pub minimum: usize,
    /// Maximum number of present object properties, inclusive and bounded by policy width.
    pub maximum: usize,
    /// Whether multiple matching pattern routes are rejected or all checked.
    pub multiple_patterns: MultiplePatternPolicy,
}
impl<A: Send + 'static> ObjectConstraints<A> {
    /// Selects the checked field/property constraint routes that apply to this encoded name.
    fn select(
        &self,
        name: &str,
        context: Option<&super::ParseContext>,
    ) -> Result<Vec<&PureCodec<A, JsonValue>>, SchemaIssue> {
        self.names
            .decode_in_ref(
                &JsonValue::String(name.to_owned()),
                super::parse_context::child(context, IssueSegment::PropertyName(name.into()))?
                    .as_ref(),
            )
            .map_err(|issue| issue.at(IssueSegment::PropertyName(name.into())))?;
        self.routes(name, context)
    }
    /// Select routes after independent borrowed name validation; avoids decoder replay in typed directions.
    fn select_typed(
        &self,
        name: &String,
        context: Option<&super::ParseContext>,
    ) -> Result<Vec<&PureCodec<A, JsonValue>>, SchemaIssue> {
        let child =
            super::parse_context::child(context, IssueSegment::PropertyName(name.as_str().into()))?;
        self.names
            .validate_in_ref(name, child.as_ref())
            .map_err(|issue| issue.at(IssueSegment::PropertyName(name.as_str().into())))?;
        self.routes(name, context)
    }
    /// Resolves named, pattern, and additional-property codecs using the checked routing definition.
    fn routes(
        &self,
        name: &str,
        context: Option<&super::ParseContext>,
    ) -> Result<Vec<&PureCodec<A, JsonValue>>, SchemaIssue> {
        let mut codecs = Vec::new();
        if let Some(codec) = self.declared.get(name) {
            codecs.push(codec);
        }
        let mut matched_patterns = 0;
        for pattern in &self.patterns {
            if pattern.pattern.matches_in(name, context)? {
                matched_patterns += 1;
                codecs.push(&pattern.codec);
            }
        }
        if matched_patterns > 1 && matches!(self.multiple_patterns, MultiplePatternPolicy::Reject) {
            return Err(constraint("multiplePatterns", "reject"));
        }
        if codecs.is_empty() {
            if let Some(codec) = &self.additional {
                codecs.push(codec);
            } else {
                return Err(SchemaIssue::new(SchemaIssueKind::UnknownField(name.into())));
            }
        }
        Ok(codecs)
    }
}
/// Build a bounded string-keyed object codec with explicit routing and name validation.
///
/// Rejects reversed or over-policy width bounds. All applicable value routes are
/// validated; encoding merges their outputs and reports conflicts. Property-name
/// failures use `PropertyName` paths, while value failures use Field paths. Typed
/// validation and direct writing require genuine name/child witnesses and never
/// replay a name decoder to validate an already typed key.
///
/// # Errors
/// Returns an invalid object-bound, pattern/property definition, or schema preparation issue.
pub fn json_object_constraints<A: Send + 'static>(
    constraints: ObjectConstraints<A>,
    policy: ParsePolicy,
) -> Result<PureCodec<BTreeMap<String, A>, JsonValue>, SchemaIssue> {
    if constraints.minimum > constraints.maximum
        || constraints.maximum > policy.limits.collection.get()
    {
        return Err(invalid());
    }
    let constraints = Arc::new(constraints);
    let decode = Arc::clone(&constraints);
    let validate = Arc::clone(&constraints);
    let write = Arc::clone(&constraints);
    let has_validator = constraints.names.has_type_validator()
        && constraints
            .declared
            .values()
            .all(PureCodec::has_type_validator)
        && constraints
            .patterns
            .iter()
            .all(|p| p.codec.has_type_validator())
        && constraints
            .additional
            .as_ref()
            .is_none_or(PureCodec::has_type_validator);
    let has_writer = has_validator
        && constraints.declared.values().all(PureCodec::has_writer)
        && constraints.patterns.iter().all(|p| p.codec.has_writer())
        && constraints
            .additional
            .as_ref()
            .is_none_or(PureCodec::has_writer);
    let result = PureCodec::with_context_ast(
        SchemaAst::opaque(),
        move |value, context| decode_object_value(value, context, policy, &decode),
        move |values: &BTreeMap<String, A>, context| {
            let policy = super::parse_context::policy(context, policy);
            if values.len() < constraints.minimum || values.len() > constraints.maximum {
                return Err(constraint(
                    "propertyCount",
                    format!("{}..={}", constraints.minimum, constraints.maximum),
                ));
            }
            let mut fields = serde_json::Map::new();
            for (name, value) in values {
                let mut encoded = None;
                for codec in constraints.select(name, context)? {
                    let next = codec
                        .encode_in_ref(
                            value,
                            super::parse_context::child(
                                context,
                                IssueSegment::Field(name.as_str().into()),
                            )?
                            .as_ref(),
                        )
                        .map_err(|issue| issue.at(IssueSegment::Field(name.as_str().into())))?;
                    match &mut encoded {
                        Some(previous) => merge(previous, next)?,
                        None => encoded = Some(next),
                    }
                }
                fields.insert(name.clone(), encoded.ok_or_else(invalid)?);
            }
            let encoded = JsonValue::Object(fields);
            super::internal::parser::check_limits(&encoded, &policy.limits)?;
            Ok(encoded)
        },
    );
    let result = if has_validator {
        result.with_context_type_validator(move |values, context| {
            validate_object(
                values,
                &validate,
                super::parse_context::policy(context, policy),
                context,
            )
        })
    } else {
        result
    };
    Ok(if has_writer {
        result.with_writer(move |values, writer| write_object_value(values, writer, &write, policy))
    } else {
        result
    })
}
/// Writes selected object routes through genuine child writers after property-name and count checks.
fn write_object_value<A: Send + 'static>(
    values: &BTreeMap<String, A>,
    writer: &mut super::JsonWriter,
    constraints: &ObjectConstraints<A>,
    policy: ParsePolicy,
) -> Result<(), SchemaIssue> {
    check_object_count(values.len(), constraints, policy)?;
    writer.begin_object()?;
    for (name, value) in values {
        let mut encoded = None;
        for codec in constraints.select_typed(name, None)? {
            let bytes = codec.write(value, writer.policy())?;
            let next = super::internal::parser::parse_json_bytes(&bytes, policy)?;
            match &mut encoded {
                Some(previous) => merge(previous, next)?,
                None => encoded = Some(next),
            }
        }
        writer.property(name)?;
        writer.tree(&encoded.ok_or_else(invalid)?)?;
    }
    writer.end_object()
}
/// Decodes selected property routes while preserving original names, count constraints, and located child issues.
fn decode_object_value<A: Send + 'static>(
    value: &JsonValue,
    context: Option<&super::ParseContext>,
    policy: ParsePolicy,
    constraints: &ObjectConstraints<A>,
) -> Result<BTreeMap<String, A>, SchemaIssue> {
    let policy = super::parse_context::policy(context, policy);
    super::internal::parser::check_limits(value, &policy.limits)?;
    let JsonValue::Object(fields) = value else {
        return Err(SchemaIssue::new(SchemaIssueKind::TypeMismatch {
            expected: ValueKind::Record,
            actual: value_kind(value),
        }));
    };
    if fields.len() < constraints.minimum || fields.len() > constraints.maximum {
        return Err(constraint(
            "propertyCount",
            format!("{}..={}", constraints.minimum, constraints.maximum),
        ));
    }
    let budget = super::parse_context::budget(context, policy);
    let initial = budget.used();
    let mut issues = Vec::new();
    let mut values = BTreeMap::new();

    for (name, value) in fields {
        if policy.errors != super::SchemaErrorMode::First {
            budget.available()?;
        }
        let before = budget.used();
        let routes = match constraints.select(name, context) {
            Ok(routes) => routes,
            Err(issue) => {
                retain_decode_issue(&mut issues, issue, policy, &budget, before)?;
                continue;
            }
        };
        let mut selected = None;
        let mut failed = false;
        for codec in routes {
            if policy.errors != super::SchemaErrorMode::First {
                budget.available()?;
            }
            let before = budget.used();
            let child =
                super::parse_context::child(context, IssueSegment::Field(name.as_str().into()))?;
            match codec.decode_in_ref(value, child.as_ref()) {
                Ok(decoded) => {
                    if selected.is_none() {
                        selected = Some(decoded);
                    }
                }
                Err(issue) => {
                    failed = true;
                    retain_decode_issue(
                        &mut issues,
                        issue.at(IssueSegment::Field(name.as_str().into())),
                        policy,
                        &budget,
                        before,
                    )?;
                }
            }
        }
        if !failed {
            values.insert(name.clone(), selected.ok_or_else(invalid)?);
        }
    }
    finish_decode_issues(issues, &budget, initial)?;
    Ok(values)
}
/// Validates borrowed object entries with independent child witnesses and checked property/count policies.
fn validate_object<A: Send + 'static>(
    values: &BTreeMap<String, A>,
    constraints: &ObjectConstraints<A>,
    policy: ParsePolicy,
    context: Option<&super::ParseContext>,
) -> Result<(), SchemaIssue> {
    if values.len() > policy.limits.collection.get() {
        return Err(SchemaIssue::new(SchemaIssueKind::LimitExceeded {
            resource: SchemaResource::Width,
        }));
    }
    if values.len() < constraints.minimum || values.len() > constraints.maximum {
        return Err(constraint(
            "propertyCount",
            format!("{}..={}", constraints.minimum, constraints.maximum),
        ));
    }
    for (name, value) in values {
        let name_context =
            super::parse_context::child(context, IssueSegment::PropertyName(name.as_str().into()))?;
        constraints
            .names
            .validate_in_ref(name, name_context.as_ref())
            .map_err(|issue| issue.at(IssueSegment::PropertyName(name.as_str().into())))?;
        let mut codecs = Vec::new();
        if let Some(codec) = constraints.declared.get(name) {
            codecs.push(codec);
        }
        let mut patterns = 0usize;
        for pattern in &constraints.patterns {
            if pattern.pattern.matches_in(name, context)? {
                patterns = patterns.saturating_add(1);
                codecs.push(&pattern.codec);
            }
        }
        if patterns > 1 && matches!(constraints.multiple_patterns, MultiplePatternPolicy::Reject) {
            return Err(constraint("multiplePatterns", "reject"));
        }
        if codecs.is_empty() {
            codecs.push(constraints.additional.as_ref().ok_or_else(|| {
                SchemaIssue::new(SchemaIssueKind::UnknownField(name.as_str().into()))
            })?);
        }
        for codec in codecs {
            let child =
                super::parse_context::child(context, IssueSegment::Field(name.as_str().into()))?;
            codec
                .validate_in_ref(value, child.as_ref())
                .map_err(|issue| issue.at(IssueSegment::Field(name.as_str().into())))?;
        }
    }
    Ok(())
}

/// Rejects object member counts outside the checked count constraints.
fn check_object_count<A>(
    length: usize,
    constraints: &ObjectConstraints<A>,
    policy: ParsePolicy,
) -> Result<(), SchemaIssue> {
    if length > policy.limits.collection.get() {
        return Err(SchemaIssue::new(SchemaIssueKind::LimitExceeded {
            resource: SchemaResource::Width,
        }));
    }
    if length < constraints.minimum || length > constraints.maximum {
        return Err(constraint(
            "propertyCount",
            format!("{}..={}", constraints.minimum, constraints.maximum),
        ));
    }
    Ok(())
}
