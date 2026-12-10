//! Managed prefix/rest array codecs with explicit result backing.
use super::{
    IssueSegment, ParsePolicy, PreparedJsonArray, PreparedJsonArrayPool, PreparedJsonKind,
    PreparedJsonParserPool, PreparedJsonValidationPool, PureCodec, SchemaAst, SchemaIssue,
    SchemaIssueKind, SchemaResource, SharedPreparedJsonValue, ValueKind,
};
use std::sync::Arc;
/// A managed prefix element and whether its position is required.
pub struct PreparedPrefixElement<A> {
    /// Managed codec for this position.
    pub codec: PureCodec<A, SharedPreparedJsonValue>,
    /// Whether the position must be present.
    pub required: bool,
}
/// Prefix slots and remaining elements, each retaining its own fixed array/frame.
pub struct PreparedPrefixValue<A: Send + 'static, B: Send + 'static> {
    /// Declared prefix positions; absent entries are trailing None.
    pub prefix: PreparedJsonArray<Option<A>>,
    /// Elements after the prefix.
    pub rest: PreparedJsonArray<B>,
}
/// Checked constraint operands retained for path-aware failure reporting without reinterpreting definitions.
struct Diagnostics {
    /// Required prefix width or checked field obligation used before child decoding.
    required: Arc<str>,
    /// Prepared child positions retained for prefix or alternative diagnostics.
    indices: Vec<Arc<str>>,
    /// Checked policy for elements beyond the declared positional prefix.
    additional: Arc<str>,
    /// Retained false-schema marker used to reject prohibited additional elements.
    false_value: Arc<str>,
}
impl Diagnostics {
    /// Provisions the selected actual pattern, prefix-diagnostic, or other typed backing before input callbacks run.
    fn prepare(count: usize) -> Result<Self, SchemaIssue> {
        let mut indices = Vec::new();
        indices
            .try_reserve_exact(count)
            .map_err(|_| memory(crate::memory::MemoryError::BackingAllocationFailed))?;
        for index in 0..count {
            indices.push(Arc::from(index.to_string()));
        }
        Ok(Self {
            required: Arc::from("requiredPrefix"),
            indices,
            additional: Arc::from("additionalItems"),
            false_value: Arc::from("false"),
        })
    }
    /// Returns whether this field/prefix obligation must be present before decoding can succeed.
    fn required(&self, index: usize) -> SchemaIssue {
        let Some(operand) = self.indices.get(index).map(Arc::clone) else {
            return invalid();
        };
        SchemaIssue::new(SchemaIssueKind::Constraint {
            name: Arc::clone(&self.required),
            operand,
        })
    }
    /// Returns the checked policy for positional values beyond the declared prefix.
    fn additional(&self) -> SchemaIssue {
        SchemaIssue::new(SchemaIssueKind::Constraint {
            name: Arc::clone(&self.additional),
            operand: Arc::clone(&self.false_value),
        })
    }
}
/// Constructs the existing invalid-definition issue for an inconsistent schema or consumed internal state.
const fn invalid() -> SchemaIssue {
    SchemaIssue::new(SchemaIssueKind::InvalidDefinition)
}
/// Wraps the original physical storage error in the schema issue channel without replacing it by a logical limit.
const fn memory(error: crate::memory::MemoryError) -> SchemaIssue {
    SchemaIssue::new(SchemaIssueKind::Memory(error))
}
/// Rejects inconsistent positional prefix requirements before admitting child processing.
fn check_layout<A: Send + 'static, B: Send + 'static>(
    value: &PreparedPrefixValue<A, B>,
    prefix: &[PreparedPrefixElement<A>],
    has_rest: bool,
    policy: ParsePolicy,
    diagnostics: &Diagnostics,
    prefix_issue: impl Fn(SchemaIssue, usize) -> SchemaIssue,
) -> Result<(), SchemaIssue> {
    let values = value.prefix.as_slice();
    if values.len() != prefix.len() {
        return Err(invalid());
    }
    let mut absent = false;
    let mut length = value.rest.as_slice().len();
    for (index, (value, element)) in values.iter().zip(prefix).enumerate() {
        match value {
            Some(_) if !absent => length = length.saturating_add(1),
            None if !element.required => absent = true,
            _ => return Err(prefix_issue(diagnostics.required(index), index)),
        }
    }
    if (!has_rest || absent) && !value.rest.as_slice().is_empty() {
        return Err(diagnostics.additional());
    }
    if length > policy.limits.collection.get() {
        return Err(SchemaIssue::new(SchemaIssueKind::LimitExceeded {
            resource: SchemaResource::Width,
        }));
    }
    Ok(())
}
/// Construct a managed prefix/rest codec using explicit typed arrays and output backing.
/// # Errors
/// Returns invalid prefix definitions or policy bounds, including unsupported default validation requirements.
pub fn json_prepared_prefix_rest<A: Send + 'static, B: Send + 'static>(
    prefix: Vec<PreparedPrefixElement<A>>,
    rest: Option<PureCodec<B, SharedPreparedJsonValue>>,
    policy: ParsePolicy,
    prefix_arrays: Arc<PreparedJsonArrayPool<Option<A>>>,
    rest_arrays: Arc<PreparedJsonArrayPool<B>>,
    output: Arc<PreparedJsonParserPool>,
    validation: Arc<PreparedJsonValidationPool>,
) -> Result<PureCodec<PreparedPrefixValue<A, B>, SharedPreparedJsonValue>, SchemaIssue> {
    if prefix.len() > policy.limits.collection.get() {
        return Err(invalid());
    }
    let diagnostics = Arc::new(Diagnostics::prepare(prefix.len())?);
    let prefix: Arc<[PreparedPrefixElement<A>]> = prefix.into();
    let decode = Arc::clone(&prefix);
    let decode_rest = rest.clone();
    let validator_prefix = Arc::clone(&prefix);
    let validator_rest = rest.clone();
    let writer_prefix = Arc::clone(&prefix);
    let writer_rest = rest.clone();
    let has_validator = prefix.iter().all(|p| p.codec.has_type_validator())
        && rest.as_ref().is_none_or(PureCodec::has_type_validator);
    let has_writer = prefix.iter().all(|p| p.codec.has_writer())
        && rest.as_ref().is_none_or(PureCodec::has_writer);
    let decode_diag = Arc::clone(&diagnostics);
    let validate_diag = Arc::clone(&diagnostics);
    let writer_diag = Arc::clone(&diagnostics);
    let result = PureCodec::with_context_ast(
        SchemaAst::opaque(),
        move |input: &SharedPreparedJsonValue, context| {
            decode_prefix_value(
                input,
                context,
                policy,
                (&decode, decode_rest.as_ref()),
                (&prefix_arrays, &rest_arrays),
                &validation,
                &decode_diag,
            )
        },
        move |value: &PreparedPrefixValue<A, B>, context| {
            encode_prefix_value(value, context, &prefix, rest.as_ref(), policy, &output)
        },
    );
    let result = if has_validator {
        result.with_context_type_validator(move |value: &PreparedPrefixValue<A, B>, context| {
            check_layout(
                value,
                &validator_prefix,
                validator_rest.is_some(),
                super::parse_context::policy(context, policy),
                &validate_diag,
                |issue, index| super::prepared_issue_at(context, issue, IssueSegment::Index(index)),
            )?;
            for (index, (item, element)) in value
                .prefix
                .as_slice()
                .iter()
                .zip(validator_prefix.iter())
                .enumerate()
            {
                if let Some(item) = item {
                    let ctx = super::parse_context::child(context, IssueSegment::Index(index))?;
                    element
                        .codec
                        .validate_in_ref(item, ctx.as_ref())
                        .map_err(|issue| {
                            super::prepared_issue_at(context, issue, IssueSegment::Index(index))
                        })?;
                }
            }
            for (offset, item) in value.rest.as_slice().iter().enumerate() {
                let index = validator_prefix.len().saturating_add(offset);
                let ctx = super::parse_context::child(context, IssueSegment::Index(index))?;
                validator_rest
                    .as_ref()
                    .ok_or_else(invalid)?
                    .validate_in_ref(item, ctx.as_ref())
                    .map_err(|issue| {
                        super::prepared_issue_at(context, issue, IssueSegment::Index(index))
                    })?;
            }
            Ok(())
        })
    } else {
        result
    };
    Ok(if has_writer {
        result.with_writer(move |value, writer| {
            write_prefix_value(
                value,
                writer,
                &writer_prefix,
                writer_rest.as_ref(),
                policy,
                &writer_diag,
            )
        })
    } else {
        result
    })
}

/// Decodes positional prefix elements and applies the selected additional-element rule with index paths.
fn decode_prefix_value<A: Send + 'static, B: Send + 'static>(
    input: &SharedPreparedJsonValue,
    context: Option<&super::ParseContext>,
    policy: ParsePolicy,
    codecs: (
        &[PreparedPrefixElement<A>],
        Option<&PureCodec<B, SharedPreparedJsonValue>>,
    ),
    arrays: (&PreparedJsonArrayPool<Option<A>>, &PreparedJsonArrayPool<B>),
    validation: &PreparedJsonValidationPool,
    decode_diag: &Diagnostics,
) -> Result<PreparedPrefixValue<A, B>, SchemaIssue> {
    let (decode, decode_rest) = codecs;
    let (prefix_arrays, rest_arrays) = arrays;
    let active = super::parse_context::policy(context, policy);
    validation.check_parse_limits(input, &active.limits)?;
    if input.view().kind() != Some(PreparedJsonKind::Array) {
        return Err(SchemaIssue::new(SchemaIssueKind::TypeMismatch {
            expected: ValueKind::Sequence,
            actual: super::json_codec::prepared_value_kind(input)?,
        }));
    }
    let count = input.view().len();
    let mut values = prefix_arrays.reserve().map_err(memory)?;
    let mut remaining = rest_arrays.reserve().map_err(memory)?;
    let rest_needed = if decode_rest.is_some() {
        count.saturating_sub(decode.len())
    } else {
        0
    };
    if values.capacity() < decode.len() || remaining.capacity() < rest_needed {
        return Err(memory(crate::memory::MemoryError::NoSlot));
    }
    let mut cursor = if count > 0 && (!decode.is_empty() || decode_rest.is_some()) {
        input.try_first_child().map_err(memory)?
    } else {
        None
    };
    for (index, element) in decode.iter().enumerate() {
        let value = if index < count {
            let child = cursor.take().ok_or_else(invalid)?;
            let ctx = super::parse_context::child(context, IssueSegment::Index(index))?;
            let decoded = element
                .codec
                .decode_in_ref(&child, ctx.as_ref())
                .map_err(|issue| {
                    super::prepared_issue_at(context, issue, IssueSegment::Index(index))
                })?;
            if index + 1 < count && (index + 1 < decode.len() || decode_rest.is_some()) {
                cursor = child.try_next_sibling().map_err(memory)?;
            }
            Some(decoded)
        } else if !element.required {
            None
        } else {
            return Err(super::prepared_issue_at(
                context,
                decode_diag.required(index),
                IssueSegment::Index(index),
            ));
        };
        values
            .push(value)
            .map_err(|_| memory(crate::memory::MemoryError::NoSlot))?;
    }
    for index in decode.len()..count {
        let codec = decode_rest.ok_or_else(|| decode_diag.additional())?;
        let child = cursor.take().ok_or_else(invalid)?;
        let ctx = super::parse_context::child(context, IssueSegment::Index(index))?;
        let value = codec.decode_in_ref(&child, ctx.as_ref()).map_err(|issue| {
            super::prepared_issue_at(context, issue, IssueSegment::Index(index))
        })?;
        if index + 1 < count {
            cursor = child.try_next_sibling().map_err(memory)?;
        }
        remaining
            .push(value)
            .map_err(|_| memory(crate::memory::MemoryError::NoSlot))?;
    }
    Ok(PreparedPrefixValue {
        prefix: values,
        rest: remaining,
    })
}
/// Encodes positional prefix/additional children into output admitted before their callbacks.
fn encode_prefix_value<A: Send + 'static, B: Send + 'static>(
    value: &PreparedPrefixValue<A, B>,
    context: Option<&super::ParseContext>,
    prefix: &[PreparedPrefixElement<A>],
    rest: Option<&PureCodec<B, SharedPreparedJsonValue>>,
    policy: ParsePolicy,
    output: &PreparedJsonParserPool,
) -> Result<SharedPreparedJsonValue, SchemaIssue> {
    if value.prefix.as_slice().len() != prefix.len() {
        return Err(invalid());
    }
    let active = super::parse_context::policy(context, policy);
    let mut encoded = output.admit_array(active)?;
    let mut absent = false;
    for (index, (item, element)) in value
        .prefix
        .as_slice()
        .iter()
        .zip(prefix.iter())
        .enumerate()
    {
        match item {
            Some(item) if !absent => encoded.push(|| {
                let ctx = super::parse_context::child(context, IssueSegment::Index(index))?;
                element
                    .codec
                    .encode_in_ref(item, ctx.as_ref())
                    .map_err(|issue| {
                        super::prepared_issue_at(context, issue, IssueSegment::Index(index))
                    })
            })?,
            None if !element.required => absent = true,
            _ => return Err(invalid()),
        }
    }
    if absent && !value.rest.as_slice().is_empty() {
        return Err(invalid());
    }
    for (offset, item) in value.rest.as_slice().iter().enumerate() {
        let index = prefix.len().saturating_add(offset);
        let codec = rest.ok_or_else(invalid)?;
        encoded.push(|| {
            let ctx = super::parse_context::child(context, IssueSegment::Index(index))?;
            codec.encode_in_ref(item, ctx.as_ref())
        })?;
    }
    encoded.finish()
}
/// Writes checked positional prefix and additional elements with direct child writer witnesses.
fn write_prefix_value<A: Send + 'static, B: Send + 'static>(
    value: &PreparedPrefixValue<A, B>,
    writer: &mut super::JsonWriter,
    writer_prefix: &[PreparedPrefixElement<A>],
    writer_rest: Option<&PureCodec<B, SharedPreparedJsonValue>>,
    policy: ParsePolicy,
    writer_diag: &Diagnostics,
) -> Result<(), SchemaIssue> {
    check_layout(
        value,
        writer_prefix,
        writer_rest.is_some(),
        policy,
        writer_diag,
        |issue, index| writer.issue_at(issue, IssueSegment::Index(index)),
    )?;
    writer.begin_array()?;
    for (index, (item, element)) in value
        .prefix
        .as_slice()
        .iter()
        .zip(writer_prefix.iter())
        .enumerate()
    {
        if let Some(item) = item {
            element
                .codec
                .write_into(item, writer)
                .map_err(|issue| writer.issue_at(issue, IssueSegment::Index(index)))?;
        }
    }
    for (offset, item) in value.rest.as_slice().iter().enumerate() {
        let index = writer_prefix.len().saturating_add(offset);
        writer_rest
            .ok_or_else(invalid)?
            .write_into(item, writer)
            .map_err(|issue| writer.issue_at(issue, IssueSegment::Index(index)))?;
    }
    writer.end_array()
}
