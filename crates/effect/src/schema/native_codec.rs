//! Owned representation adapters and typed effectful record composition.

use super::parse_context::IssueBudget;
use super::{
    Codec, IssueSegment, JsonValue, ParseContext, ParseLimits, ParsePolicy, SchemaAst, SchemaIssue,
    SchemaIssueKind, SchemaProperty, SchemaResource, SchemaShape, UnknownFields, ValueKind,
    value_kind,
};
use crate::Effect;
use crate::{
    codec, effect, effect_all, effect_map, effect_map_error, effect_sync, effect_try_sync,
};
use std::collections::{BTreeMap, BTreeSet};
use std::sync::Arc;

/// Ownership-preserving adapter between `Encoded` objects and named encoded fields.
///
/// Implementations must check representation shape and the supplied [`ParseLimits`]
/// without invoking field codecs. Native composites apply duplicate/width checks
/// before application callbacks; an adapter must not silently discard duplicates
/// before those checks can see them. No JSON conversion is required.
pub trait ObjectRepresentation<Encoded>: Send + Sync + 'static {
    /// Consume an object representation and return its owned fields.
    ///
    /// Preserve names and values, and report type or resource violations as
    /// [`SchemaIssue`]. Returning duplicate names allows the composite to reject them.
    ///
    /// # Errors
    /// Returns a representation shape, duplicate-name, or resource-limit issue before application field callbacks run.
    fn read(
        &self,
        value: Encoded,
        limits: ParseLimits,
    ) -> Result<Vec<(String, Encoded)>, SchemaIssue>;
    /// Consume encoded fields to build one object under `limits`.
    ///
    /// Reject duplicate names or unsupported representation shape rather than
    /// silently overwriting data; do not run application field callbacks.
    ///
    /// # Errors
    /// Returns a representation, duplicate-name, or resource-limit issue without invoking application codecs.
    fn write(
        &self,
        fields: Vec<(String, Encoded)>,
        limits: ParseLimits,
    ) -> Result<Encoded, SchemaIssue>;
}
/// Ownership-preserving sequence adapter for an explicit encoded representation.
///
/// Implementations check shape and representation resource bounds; element codec
/// effects belong to the native composite, not the adapter.
pub trait SequenceRepresentation<Encoded>: Send + Sync + 'static {
    /// Consume an encoded sequence and return owned elements in order.
    ///
    /// Check shape and the supplied limits before element callbacks are dispatched;
    /// report representation failures as [`SchemaIssue`].
    ///
    /// # Errors
    /// Returns a representation shape or resource-limit issue before application element callbacks run.
    fn read(&self, value: Encoded, limits: ParseLimits) -> Result<Vec<Encoded>, SchemaIssue>;
    /// Consume encoded elements in order to build a sequence under `limits`.
    ///
    /// Return representation or resource failures without invoking application codecs.
    ///
    /// # Errors
    /// Returns a representation or resource-limit issue without invoking application codecs.
    fn write(&self, items: Vec<Encoded>, limits: ParseLimits) -> Result<Encoded, SchemaIssue>;
}
/// Object and sequence adapters for [`JsonValue`], with recursive representation limits and duplicate-name rejection.
#[derive(Clone, Copy, Debug)]
pub struct JsonRepresentation;
impl ObjectRepresentation<JsonValue> for JsonRepresentation {
    /// Admits and checks the actual input representation before any child codec callbacks run.
    fn read(
        &self,
        value: JsonValue,
        limits: ParseLimits,
    ) -> Result<Vec<(String, JsonValue)>, SchemaIssue> {
        super::internal::parser::check_limits(&value, &limits)?;
        match value {
            JsonValue::Object(fields) => Ok(fields.into_iter().collect()),
            value @ (JsonValue::Null
            | JsonValue::Bool(_)
            | JsonValue::Number(_)
            | JsonValue::String(_)
            | JsonValue::Array(_)) => Err(SchemaIssue::new(SchemaIssueKind::TypeMismatch {
                expected: ValueKind::Record,
                actual: value_kind(&value),
            })),
        }
    }
    /// Writes the typed value through genuine direct witnesses using the caller's existing writer ownership.
    fn write(
        &self,
        fields: Vec<(String, JsonValue)>,
        limits: ParseLimits,
    ) -> Result<JsonValue, SchemaIssue> {
        let mut object = serde_json::Map::new();
        for (key, value) in fields {
            if object.contains_key(&key) {
                return Err(SchemaIssue::new(SchemaIssueKind::DuplicateField(
                    key.into(),
                )));
            }
            object.insert(key, value);
        }
        let value = JsonValue::Object(object);
        super::internal::parser::check_limits(&value, &limits)?;
        Ok(value)
    }
}
impl SequenceRepresentation<JsonValue> for JsonRepresentation {
    /// Admits and checks the actual input representation before any child codec callbacks run.
    fn read(&self, value: JsonValue, limits: ParseLimits) -> Result<Vec<JsonValue>, SchemaIssue> {
        super::internal::parser::check_limits(&value, &limits)?;
        match value {
            JsonValue::Array(items) => Ok(items),
            value @ (JsonValue::Null
            | JsonValue::Bool(_)
            | JsonValue::Number(_)
            | JsonValue::String(_)
            | JsonValue::Object(_)) => Err(SchemaIssue::new(SchemaIssueKind::TypeMismatch {
                expected: ValueKind::Sequence,
                actual: value_kind(&value),
            })),
        }
    }
    /// Writes the typed value through genuine direct witnesses using the caller's existing writer ownership.
    fn write(&self, items: Vec<JsonValue>, limits: ParseLimits) -> Result<JsonValue, SchemaIssue> {
        let value = JsonValue::Array(items);
        super::internal::parser::check_limits(&value, &limits)?;
        Ok(value)
    }
}

/// Compose owned elements through a [`SequenceRepresentation`], preserving `D` and `E`.
///
/// The active policy bounds width before element effects. Ordinary schema failures
/// follow first-error or bounded accumulation policy; defects, interruption and
/// cleanup failures keep their outcome channels. Child issues receive index paths.
/// A direct JSON writer is exposed only when the element codec has that witness.
pub fn native_array<A, Encoded, D, E, Repr>(
    codec: Codec<A, Encoded, D, E>,
    representation: Repr,
    policy: ParsePolicy,
) -> Codec<Vec<A>, Encoded, D, E>
where
    A: Send + 'static,
    Encoded: Send + 'static,
    D: Send + Sync + 'static,
    E: Send + Sync + 'static,
    Repr: SequenceRepresentation<Encoded>,
{
    let ast = SchemaAst::new(SchemaShape::Sequence {
        element: codec.ast().clone(),
        maximum: Some(policy.limits.collection),
    });
    let decode = codec.clone();
    let validate = codec.clone();
    let writer_codec = codec.clone();
    let writer_available = codec.has_writer();
    let repr = Arc::new(representation);
    let read = Arc::clone(&repr);
    let result = codec! {
        contextual; ast: ast, decode: move |input, context| {
            let policy = active_policy::<Encoded>(context.as_ref(), policy);
            let decode = decode.clone();
            let read = Arc::clone(&read);
            {
                let __dsl_program = effect_try_sync! {
                once; body: move || {
                    let items = read.read(input, policy.limits)?;
                    if items.len() > policy.limits.collection.get() {
                        return Err(width());
                    }
                    Ok(items)
                }, on_error: std::convert::identity, }; effect! {
                    let context = context.clone(); let decode = decode.clone(); let items = __dsl_program.clone()?; {
                all_schema(
                    items
                        .into_iter()
                        .enumerate()
                        .map(|(index, item)| {
                            effect_map_error! {
                                program: match child_context(context.as_ref(), IssueSegment::Index(index)) {
                                Ok(child) => decode.decode_in(item, child),
                                Err(issue) => crate::effect_from_result! { once; result: Err(issue), },
                            }, map: move |issue| issue.at(IssueSegment::Index(index)), }
                        })
                        .collect(),
                    policy,
                    budget_for(context.as_ref(), policy),
                )
            }? } }
        }, encode: move |items: Vec<A>, context| {
            let policy = active_policy::<Encoded>(context.as_ref(), policy);
            if items.len() > policy.limits.collection.get() {
                return crate::effect_from_result! { once; result: Err(width()), };
            }
            let repr = Arc::clone(&repr);
            {
                let __dsl_program = all_schema(
                items
                    .into_iter()
                    .enumerate()
                    .map(|(index, item)| {
                        effect_map_error! {
                            program: match child_context(context.as_ref(), IssueSegment::Index(index)) {
                            Ok(child) => codec.encode_in(item, child),
                            Err(issue) => crate::effect_from_result! { once; result: Err(issue), },
                        }, map: move |issue| issue.at(IssueSegment::Index(index)), }
                    })
                    .collect(),
                policy,
                budget_for(context.as_ref(), policy),
            ); effect! {
                let repr = repr.clone(); let items = __dsl_program.clone()?; {
                let repr = Arc::clone(&repr);
                effect_try_sync! { once; body: move || repr.write(items, policy.limits), on_error: std::convert::identity, }
            }? } }
        }, }
    .with_context_validator(move |items: Vec<A>, context| {
        let policy = active_policy::<Encoded>(context.as_ref(), policy);
        if items.len() > policy.limits.collection.get() {
            return crate::effect_from_result! { once; result: Err(width()), };
        }
        all_schema(
            items
                .into_iter()
                .enumerate()
                .map(|(index, item)| {
                    effect_map_error! {
                        program: match child_context(context.as_ref(), IssueSegment::Index(index)) {
                        Ok(child) => validate.validate_in(item, child),
                        Err(issue) => crate::effect_from_result! { once; result: Err(issue), },
                    }, map: move |issue| issue.at(IssueSegment::Index(index)), }
                })
                .collect(),
            policy,
            budget_for(context.as_ref(), policy),
        )
    });
    if writer_available {
        array_writer(result, writer_codec, policy)
    } else {
        result
    }
}
/// Composes an array writer only from a genuine direct element-writing witness.
fn array_writer<A, Encoded, D, E>(
    result: Codec<Vec<A>, Encoded, D, E>,
    writer_codec: Codec<A, Encoded, D, E>,
    policy: ParsePolicy,
) -> Codec<Vec<A>, Encoded, D, E>
where
    A: Send + 'static,
    Encoded: Send + 'static,
    D: Send + Sync + 'static,
    E: Send + Sync + 'static,
{
    result.with_writer(move |items: Vec<A>, mut writer| {
        if items.len() > policy.limits.collection.get() {
            return crate::effect_from_result! { once; result: Err(width()), };
        }
        if let Err(issue) = writer.begin_array() {
            return crate::effect_from_result! { once; result: Err(issue), };
        }
        let mut result = crate::effect_from_result! { once; result: Ok(writer), };
        for item in items {
            let codec = writer_codec.clone();
            result = { let __dsl_program = { let __dsl_left_program = result; let __dsl_right_program = crate::effect_from_result! { once; result: Ok(item), }; effect! { let __dsl_right_program = __dsl_right_program.clone(); let __dsl_left_program = __dsl_left_program.clone(); let __dsl_left = __dsl_left_program?; let __dsl_right = __dsl_right_program?; (__dsl_left, __dsl_right) } }; effect! { let codec = codec.clone(); let (writer , item) = __dsl_program.clone()?; codec.write_into_once(item, writer)? } };
        }
        { let __dsl_program = result; effect! {
            let mut writer = __dsl_program.clone()?; {
            crate::effect_from_result! { once; result: writer.end_array().map(|()| writer), }
        }? } }
    })
}

/// Refuses a new retained child when its parent reaches the caller's logical collection bound.
const fn width() -> SchemaIssue {
    SchemaIssue::new(SchemaIssueKind::LimitExceeded {
        resource: SchemaResource::Width,
    })
}

/// Compose owned string-keyed values through an [`ObjectRepresentation`].
///
/// Rejects duplicate names and excessive width before element effects. Decode uses
/// `D`; encode and validation use `E`, without cloning payloads. Child failures
/// receive field paths and follow the active error policy. JSON writing requires
/// a genuine writer witness on the element codec.
pub fn native_map<A, Encoded, D, E, Repr>(
    codec: Codec<A, Encoded, D, E>,
    representation: Repr,
    policy: ParsePolicy,
) -> Codec<BTreeMap<String, A>, Encoded, D, E>
where
    A: Send + 'static,
    Encoded: Send + 'static,
    D: Send + Sync + 'static,
    E: Send + Sync + 'static,
    Repr: ObjectRepresentation<Encoded>,
{
    let decode = codec.clone();
    let validate = codec.clone();
    let writer_codec = codec.clone();
    let writer_available = codec.has_writer();
    let repr = Arc::new(representation);
    let read = Arc::clone(&repr);
    let result = codec! {
        contextual; ast: SchemaAst::opaque(), decode: move |input, context| {
            let policy = active_policy::<Encoded>(context.as_ref(), policy);
            let read = Arc::clone(&read);
            let decode = decode.clone();
            {
                let __dsl_program = effect_try_sync! { once; body: move || checked_fields(read.read(input, policy.limits)?, policy.limits), on_error: std::convert::identity, }; effect! {
                let context = context.clone(); let decode = decode.clone(); let fields = __dsl_program.clone()?; {
                effect_map! {
                    program: all_schema(
                    fields
                        .into_iter()
                        .map(|(name, item)| {
                            let path: Arc<str> = Arc::from(name.as_str());
                            effect_map! {
                                program: {
                                let __dsl_left_program = effect_map_error! {
                                program: match child_context(context.as_ref(), IssueSegment::Field(Arc::clone(&path))) {
                                Ok(child) => decode.decode_in(item, child),
                                Err(issue) => crate::effect_from_result! { once; result: Err(issue), },
                            }, map: move |issue| {
                                  issue.at(IssueSegment::Field(Arc::clone(&path)))
                            }, }; let __dsl_right_program = crate::effect_from_result! { once; result: Ok(name), }; effect! { let __dsl_right_program = __dsl_right_program.clone(); let __dsl_left_program = __dsl_left_program.clone(); let __dsl_left = __dsl_left_program?; let __dsl_right = __dsl_right_program?; (__dsl_left, __dsl_right) } }, map: |(value, name)| (name, value), }
                        })
                        .collect(),
                    policy,
                    budget_for(context.as_ref(), policy),
                ), map: |values| values.into_iter().collect(), }
            }? } }
        }, encode: move |items: BTreeMap<String, A>, context| {
            let policy = active_policy::<Encoded>(context.as_ref(), policy);
            if items.len() > policy.limits.collection.get() {
                return crate::effect_from_result! { once; result: Err(width()), };
            }
            let repr = Arc::clone(&repr);
            {
                let __dsl_program = all_schema(
                items
                    .into_iter()
                    .map(|(name, item)| {
                        let path: Arc<str> = Arc::from(name.as_str());
                        effect_map! {
                            program: {
                            let __dsl_left_program = effect_map_error! {
                            program: match child_context(context.as_ref(), IssueSegment::Field(Arc::clone(&path))) {
                            Ok(child) => codec.encode_in(item, child),
                            Err(issue) => crate::effect_from_result! { once; result: Err(issue), },
                        }, map: move |issue| issue.at(IssueSegment::Field(Arc::clone(&path))), }; let __dsl_right_program = crate::effect_from_result! { once; result: Ok(name), }; effect! { let __dsl_right_program = __dsl_right_program.clone(); let __dsl_left_program = __dsl_left_program.clone(); let __dsl_left = __dsl_left_program?; let __dsl_right = __dsl_right_program?; (__dsl_left, __dsl_right) } }, map: |(value, name)| (name, value), }
                    })
                    .collect(),
                policy,
                budget_for(context.as_ref(), policy),
            ); effect! {
                let repr = repr.clone(); let fields = __dsl_program.clone()?; {
                let repr = Arc::clone(&repr);
                effect_try_sync! { once; body: move || repr.write(fields, policy.limits), on_error: std::convert::identity, }
            }? } }
        }, }
    .with_context_validator(move |items: BTreeMap<String, A>, context| {
        let policy = active_policy::<Encoded>(context.as_ref(), policy);
        if items.len() > policy.limits.collection.get() {
            return crate::effect_from_result! { once; result: Err(width()), };
        }
        effect_map! {
            program: all_schema(
            items
                .into_iter()
                .map(|(name, item)| {
                    let path: Arc<str> = Arc::from(name.as_str());
                    effect_map! {
                        program: {
                        let __dsl_left_program = effect_map_error! {
                        program: match child_context(context.as_ref(), IssueSegment::Field(Arc::clone(&path))) {
                        Ok(child) => validate.validate_in(item, child),
                        Err(issue) => crate::effect_from_result! { once; result: Err(issue), },
                    }, map: move |issue| issue.at(IssueSegment::Field(Arc::clone(&path))), }; let __dsl_right_program = crate::effect_from_result! { once; result: Ok(name), }; effect! { let __dsl_right_program = __dsl_right_program.clone(); let __dsl_left_program = __dsl_left_program.clone(); let __dsl_left = __dsl_left_program?; let __dsl_right = __dsl_right_program?; (__dsl_left, __dsl_right) } }, map: |(value, name)| (name, value), }
                })
                .collect(),
            policy,
            budget_for(context.as_ref(), policy),
        ), map: |values| values.into_iter().collect(), }
    });
    if writer_available {
        map_writer(result, writer_codec, policy)
    } else {
        result
    }
}
/// Composes object writing from genuine direct value witnesses while preserving property-name semantics.
fn map_writer<A, Encoded, D, E>(
    result: Codec<BTreeMap<String, A>, Encoded, D, E>,
    writer_codec: Codec<A, Encoded, D, E>,
    policy: ParsePolicy,
) -> Codec<BTreeMap<String, A>, Encoded, D, E>
where
    A: Send + 'static,
    Encoded: Send + 'static,
    D: Send + Sync + 'static,
    E: Send + Sync + 'static,
{
    result.with_writer(move |items: BTreeMap<String, A>, mut writer| {
        if items.len() > policy.limits.collection.get() {
            return crate::effect_from_result! { once; result: Err(width()), };
        }
        if let Err(issue) = writer.begin_object() {
            return crate::effect_from_result! { once; result: Err(issue), };
        }
        let mut result = crate::effect_from_result! { once; result: Ok(writer), };
        for (name, item) in items {
            let codec = writer_codec.clone();
            result = { let __dsl_program = { let __dsl_left_program = result; let __dsl_right_program = crate::effect_from_result! { once; result: Ok((name, item)), }; effect! { let __dsl_right_program = __dsl_right_program.clone(); let __dsl_left_program = __dsl_left_program.clone(); let __dsl_left = __dsl_left_program?; let __dsl_right = __dsl_right_program?; (__dsl_left, __dsl_right) } }; effect! {
                let __dsl_program = __dsl_program.clone(); let codec = codec.clone(); let (mut writer , (name , item)) = __dsl_program?; (move || {
                    if let Err(issue) = writer.property(&name) {
                        return crate::effect_from_result! { once; result: Err(issue), };
                    }
                    codec.write_into_once(item, writer)
                })()? } };
        }
        { let __dsl_program = result; effect! {
            let mut writer = __dsl_program.clone()?; {
            crate::effect_from_result! { once; result: writer.end_object().map(|()| writer), }
        }? } }
    })
}

/// Checks record names and field metadata before preparing its encoded schema.
fn checked_fields<Encoded>(
    fields: Vec<(String, Encoded)>,
    limits: ParseLimits,
) -> Result<BTreeMap<String, Encoded>, SchemaIssue> {
    if fields.len() > limits.collection.get() {
        return Err(width());
    }
    let mut object = BTreeMap::new();
    for (name, value) in fields {
        if object.contains_key(&name) {
            return Err(SchemaIssue::new(SchemaIssueKind::DuplicateField(
                name.into(),
            )));
        }
        object.insert(name, value);
    }
    Ok(object)
}

/// The empty tail of a typed native field list; its owned value shape is `()`.
pub struct NativeNil;
/// A field codec and its absence/omission rules linked to the remaining typed fields.
pub struct NativeField<
    F: Send + 'static,
    Encoded: Send + 'static,
    D: Send + Sync + 'static,
    E: Send + Sync + 'static,
    Rest,
> {
    /// Encoded field/property name used for selection, omission, and diagnostic paths.
    name: Arc<str>,
    /// Retained typed child codec invoked after local admission and shape checks.
    codec: Codec<F, Encoded, D, E>,
    /// Selected missing-field behavior, including optional/default construction.
    missing: Option<DefaultFactory<F, D>>,
    /// Independent borrowed witness required before a default value can be accepted.
    default_validator: Option<DefaultValidator<F>>,
    /// Caller predicate selecting fields to omit from encoded output.
    omit: Option<OmitField<F>>,
    /// Remaining typed record-field list, preserving declaration order.
    rest: Arc<Rest>,
}
/// Typed field-list contract used by [`NativeRecordBuilder`] and generated native records.
///
/// Custom implementations must preserve the active context, policy and shared
/// issue budget in nested work. Add relative field paths once, return owned values,
/// and accumulate ordinary schema issues only within policy bounds. Defects,
/// interruption and cleanup failures must retain their original outcome channels.
pub trait NativeFields<Encoded: Send + 'static, D: Send + Sync + 'static, E: Send + Sync + 'static>:
    Send + Sync + 'static
{
    /// Owned heterogeneous field values; each built-in field adds `(Field, Rest)` to the front.
    type Values: Send + 'static;
    /// Whether every field has a genuine direct JSON writer; metadata alone is insufficient.
    fn writer_available(&self) -> bool;
    /// Lazily append each non-omitted field to an already-open JSON object in `E`.
    ///
    /// The caller owns the surrounding object and its policy. Return the same writer;
    /// do not close or replace it, and use field codecs' checked writer witnesses.
    fn write(
        &self,
        values: Self::Values,
        writer: super::JsonWriter,
    ) -> Effect<super::JsonWriter, SchemaIssue, E>;
    /// Append field metadata, returning a schema issue for invalid names or definitions.
    ///
    /// # Errors
    /// Returns a field metadata/default validation or schema definition issue.
    fn properties(&self, output: &mut Vec<SchemaProperty>) -> Result<(), SchemaIssue>;
    /// Remove this list's owned fields from `object` and lazily decode them in `D`.
    ///
    /// Only absence selects missing/default factories. Pass `context`, `policy` and
    /// `budget` through nested field work; present null is an ordinary encoded value.
    fn decode(
        &self,
        object: &mut BTreeMap<String, Encoded>,
        context: Option<ParseContext>,
        policy: ParsePolicy,
        budget: IssueBudget,
    ) -> Effect<Self::Values, SchemaIssue, D>;
    /// Lazily consume typed fields in `E` and return encoded name/value pairs.
    ///
    /// Apply omission rules and the active bounded error policy without cloning values
    /// or replacing shared invocation accounting.
    fn encode(
        &self,
        values: Self::Values,
        context: Option<ParseContext>,
        policy: ParsePolicy,
        budget: IssueBudget,
    ) -> Effect<Vec<(String, Encoded)>, SchemaIssue, E>;
    /// Lazily check owned field values in `E`, returning them on success.
    ///
    /// Use independent field validation where supplied and retain the active context,
    /// error policy and issue accounting. Do not encode defaults to validate them.
    fn validate(
        &self,
        values: Self::Values,
        context: Option<ParseContext>,
        policy: ParsePolicy,
        budget: IssueBudget,
    ) -> Effect<Self::Values, SchemaIssue, E>;
}
impl<Encoded: Send + 'static, D: Send + Sync + 'static, E: Send + Sync + 'static>
    NativeFields<Encoded, D, E> for NativeNil
{
    /// Typed nested field-value tuple produced by the checked record field list.
    type Values = ();
    /// Reports whether all required child fields provide genuine direct JSON writer witnesses.
    fn writer_available(&self) -> bool {
        true
    }
    /// Writes the typed value through genuine direct witnesses using the caller's existing writer ownership.
    fn write(
        &self,
        (): (),
        writer: super::JsonWriter,
    ) -> Effect<super::JsonWriter, SchemaIssue, E> {
        crate::effect_from_result! { once; result: Ok(writer), }
    }
    /// Appends checked encoded field metadata and independently validated defaults in declaration order.
    fn properties(&self, _: &mut Vec<SchemaProperty>) -> Result<(), SchemaIssue> {
        Ok(())
    }
    /// Decodes selected child input into typed values while preserving invocation context and located schema failures.
    fn decode(
        &self,
        _: &mut BTreeMap<String, Encoded>,
        _: Option<ParseContext>,
        _: ParsePolicy,
        _: IssueBudget,
    ) -> Effect<(), SchemaIssue, D> {
        effect_sync! { body { () }, }
    }
    /// Encodes typed values into the selected owned representation while respecting omission and child failure paths.
    fn encode(
        &self,
        (): (),
        _: Option<ParseContext>,
        _: ParsePolicy,
        _: IssueBudget,
    ) -> Effect<Vec<(String, Encoded)>, SchemaIssue, E> {
        effect_sync! { body: Vec::new, }
    }
    /// Checks borrowed typed values through independent validators without synthesizing encoded output.
    fn validate(
        &self,
        (): (),
        _: Option<ParseContext>,
        _: ParsePolicy,
        _: IssueBudget,
    ) -> Effect<(), SchemaIssue, E> {
        effect_sync! { body { () }, }
    }
}
impl<F, Encoded, D, E, Rest> NativeFields<Encoded, D, E> for NativeField<F, Encoded, D, E, Rest>
where
    F: Send + 'static,
    Encoded: Send + 'static,
    D: Send + Sync + 'static,
    E: Send + Sync + 'static,
    Rest: NativeFields<Encoded, D, E>,
{
    /// Typed nested field-value tuple produced by the checked record field list.
    type Values = (F, Rest::Values);
    /// Reports whether all required child fields provide genuine direct JSON writer witnesses.
    fn writer_available(&self) -> bool {
        self.codec.has_writer() && self.rest.writer_available()
    }
    /// Writes the typed value through genuine direct witnesses using the caller's existing writer ownership.
    fn write(
        &self,
        (value, rest): Self::Values,
        mut writer: super::JsonWriter,
    ) -> Effect<super::JsonWriter, SchemaIssue, E> {
        let field = if self.omit.as_ref().is_some_and(|omit| omit(&value)) {
            crate::effect_from_result! { once; result: Ok(writer), }
        } else {
            if let Err(issue) = writer.property(&self.name) {
                return crate::effect_from_result! { once; result: Err(issue), };
            }
            self.codec.write_into_once(value, writer)
        };
        let fields = Arc::clone(&self.rest);
        {
            let __dsl_program = {
                let __dsl_left_program = field;
                let __dsl_right_program = crate::effect_from_result! { once; result: Ok(rest), };
                effect! { let __dsl_right_program = __dsl_right_program.clone(); let __dsl_left_program = __dsl_left_program.clone(); let __dsl_left = __dsl_left_program?; let __dsl_right = __dsl_right_program?; (__dsl_left, __dsl_right) }
            };
            effect! { let fields = fields.clone(); let (writer , rest) = __dsl_program.clone()?; fields.write(rest, writer)? }
        }
    }

    /// Appends checked encoded field metadata and independently validated defaults in declaration order.
    fn properties(&self, output: &mut Vec<SchemaProperty>) -> Result<(), SchemaIssue> {
        output.push(SchemaProperty::new(
            Arc::clone(&self.name),
            self.codec.ast().clone(),
            self.missing.is_none(),
            None,
        )?);
        self.rest.properties(output)
    }
    /// Decodes selected child input into typed values while preserving invocation context and located schema failures.
    fn decode(
        &self,
        object: &mut BTreeMap<String, Encoded>,
        context: Option<ParseContext>,
        policy: ParsePolicy,
        budget: IssueBudget,
    ) -> Effect<Self::Values, SchemaIssue, D> {
        let field = match object.remove(self.name.as_ref()) {
            Some(value) => {
                match child_context(
                    context.as_ref(),
                    IssueSegment::Field(Arc::clone(&self.name)),
                ) {
                    Ok(child) => self.codec.decode_in(value, child),
                    Err(issue) => {
                        crate::effect_from_result! { once; result: Err(issue), }
                    }
                }
            }
            None => {
                if let Some(default) = &self.missing {
                    let default = Arc::clone(default);
                    let validate = self.default_validator.as_ref().map(Arc::clone);
                    let child = match child_context(
                        context.as_ref(),
                        IssueSegment::Field(Arc::clone(&self.name)),
                    ) {
                        Ok(child) => child,
                        Err(issue) => {
                            return crate::effect_from_result! { once; result: Err(
                                issue.at(IssueSegment::Field(Arc::clone(&self.name)))
                            ), };
                        }
                    };
                    {
                        let __dsl_program = {
                            let __dsl_factory = move || default();
                            effect! { __dsl_factory()? }
                        };
                        effect! {
                            let child = child.clone(); let validate = validate.clone(); let value = __dsl_program.clone()?; {
                            let validate = validate.as_ref().map(Arc::clone);
                            let child = child.clone();
                            effect_try_sync! {
                                once; body: move || {
                                    if let Some(validate) = validate {
                                        validate(&value, child.as_ref())?;
                                    }
                                    Ok(value)
                                }, on_error: std::convert::identity, }
                        }? }
                    }
                } else {
                    let name = Arc::clone(&self.name);
                    crate::effect_fail! { error: {
                        SchemaIssue::new(SchemaIssueKind::MissingField(Arc::clone(&name)))
                    }, }
                }
            }
        };
        let name = Arc::clone(&self.name);
        let field = effect_map_error! { program: field, map: move |issue| issue.at(IssueSegment::Field(Arc::clone(&name))), };
        let rest = self.rest.decode(object, context, policy, budget.clone());
        collect_pair(field, rest, policy, budget)
    }
    /// Encodes typed values into the selected owned representation while respecting omission and child failure paths.
    fn encode(
        &self,
        (value, rest): Self::Values,
        context: Option<ParseContext>,
        policy: ParsePolicy,
        budget: IssueBudget,
    ) -> Effect<Vec<(String, Encoded)>, SchemaIssue, E> {
        let field = if self.omit.as_ref().is_some_and(|omit| omit(&value)) {
            effect_sync! { body: Vec::new, }
        } else {
            let path = Arc::clone(&self.name);
            let child = match child_context(
                context.as_ref(),
                IssueSegment::Field(Arc::clone(&self.name)),
            ) {
                Ok(child) => child,
                Err(issue) => {
                    return crate::effect_from_result! { once; result: Err(
                        issue.at(IssueSegment::Field(Arc::clone(&self.name)))
                    ), };
                }
            };
            effect_map! {
            program: {
            let __dsl_left_program = effect_map_error! {
            program: self.codec
            .encode_in(value, child), map: move |issue| issue.at(IssueSegment::Field(Arc::clone(&path))), }; let __dsl_right_program = crate::effect_from_result! { once; result: Ok(self.name.to_string()), }; effect! { let __dsl_right_program = __dsl_right_program.clone(); let __dsl_left_program = __dsl_left_program.clone(); let __dsl_left = __dsl_left_program?; let __dsl_right = __dsl_right_program?; (__dsl_left, __dsl_right) } }, map: |(value, name)| vec![(name, value)], }
        };
        effect_map! {
            program: collect_pair(
            field,
            self.rest.encode(rest, context, policy, budget.clone()),
            policy,
            budget,
        ), map: |(mut field, rest)| {
            field.extend(rest);
            field
        }, }
    }
    /// Checks borrowed typed values through independent validators without synthesizing encoded output.
    fn validate(
        &self,
        (value, rest): Self::Values,
        context: Option<ParseContext>,
        policy: ParsePolicy,
        budget: IssueBudget,
    ) -> Effect<Self::Values, SchemaIssue, E> {
        let field = if self.omit.as_ref().is_some_and(|omit| omit(&value)) {
            crate::effect_from_result! { once; result: Ok(value), }
        } else {
            match child_context(
                context.as_ref(),
                IssueSegment::Field(Arc::clone(&self.name)),
            ) {
                Ok(child) => self.codec.validate_in(value, child),
                Err(issue) => {
                    return crate::effect_from_result! { once; result: Err(
                        issue.at(IssueSegment::Field(Arc::clone(&self.name)))
                    ), };
                }
            }
        };
        let name = Arc::clone(&self.name);
        let field = effect_map_error! { program: field, map: move |issue| issue.at(IssueSegment::Field(Arc::clone(&name))), };
        collect_pair(
            field,
            self.rest.validate(rest, context, policy, budget.clone()),
            policy,
            budget,
        )
    }
}

/// Typed missing-field factory invoked only when the encoded field is absent.
type DefaultFactory<A, D> = Arc<dyn Fn() -> Effect<A, SchemaIssue, D> + Send + Sync>;
/// Independent validator used to check a newly constructed default without encoding it.
type DefaultValidator<A> =
    Arc<dyn Fn(&A, Option<&ParseContext>) -> Result<(), SchemaIssue> + Send + Sync>;
/// Borrowed predicate deciding whether a typed field is omitted from output.
type OmitField<A> = Arc<dyn Fn(&A) -> bool + Send + Sync>;
/// Compile-time application-record and field-value type witness.
type RecordMarker<Encoded, D, E> = std::marker::PhantomData<fn() -> (Encoded, D, E)>;
/// A typed, ownership-preserving record builder with separate decode and encode environments.
///
/// Each added field becomes the head of a nested tuple; the most recently added
/// field is destructured first. [`Self::finish`] supplies explicit representation,
/// unknown-field policy and constructor/destructor callbacks. The `schema!` macro
/// builds the same machinery for named Rust fields.
pub struct NativeRecordBuilder<Encoded, D, E, Fields = NativeNil> {
    /// Retained object fields or typed field definitions in the selected representation order.
    fields: Fields,
    /// Compile-time application, encoded, future, or environment type witness without an extra runtime payload.
    marker: RecordMarker<Encoded, D, E>,
}
impl<Encoded, D, E> Default for NativeRecordBuilder<Encoded, D, E> {
    /// Constructs the selected absent-field default and validates it independently before acceptance.
    fn default() -> Self {
        Self::new()
    }
}
impl<Encoded, D, E> NativeRecordBuilder<Encoded, D, E> {
    /// Start an empty typed field list with no inferred representation or policy.
    #[must_use]
    pub const fn new() -> Self {
        Self {
            fields: NativeNil,
            marker: std::marker::PhantomData,
        }
    }
}
impl<Encoded: Send + 'static, D: Send + Sync + 'static, E: Send + Sync + 'static, Fields>
    NativeRecordBuilder<Encoded, D, E, Fields>
{
    /// Add a required field. Decode reports `MissingField` only when its name is absent.
    ///
    /// Present null goes to `codec`; the constructor receives the owned decoded value.
    #[must_use]
    pub fn field<F: Send + 'static>(
        self,
        name: impl Into<Arc<str>>,
        codec: Codec<F, Encoded, D, E>,
    ) -> NativeRecordBuilder<Encoded, D, E, NativeField<F, Encoded, D, E, Fields>> {
        NativeRecordBuilder {
            fields: NativeField {
                name: name.into(),
                codec,
                missing: None,
                default_validator: None,
                omit: None,
                rest: Arc::new(self.fields),
            },
            marker: std::marker::PhantomData,
        }
    }
    /// Add an absent-field default factory in `D` and an independent borrowed validator.
    ///
    /// The factory runs lazily only for absence, once for that field's decode. Its owned
    /// value is validated and passed directly to the record constructor; it is never
    /// encoded and decoded again. Present null does not select the default. Use
    /// [`Self::default_with_context`] to preserve configured invocation accounting.
    #[must_use]
    pub fn default_with<F: Send + 'static>(
        self,
        name: impl Into<Arc<str>>,
        codec: Codec<F, Encoded, D, E>,
        default: impl Fn() -> Effect<F, SchemaIssue, D> + Send + Sync + 'static,
        validate: impl Fn(&F) -> Result<(), SchemaIssue> + Send + Sync + 'static,
    ) -> NativeRecordBuilder<Encoded, D, E, NativeField<F, Encoded, D, E, Fields>> {
        NativeRecordBuilder {
            fields: NativeField {
                name: name.into(),
                codec,
                missing: Some(Arc::new(default)),
                default_validator: Some(Arc::new(move |value, _| validate(value))),
                omit: None,
                rest: Arc::new(self.fields),
            },
            marker: std::marker::PhantomData,
        }
    }
    /// Add an absent-field default with a context-aware independent validator.
    ///
    /// `validate` receives the decoded child's invocation context, including shared
    /// budgets. It must check the borrowed default directly, without using encode
    /// capabilities or cloning the payload. Factory and validation errors receive the
    /// field's path; present null still goes through the ordinary decoder.
    #[must_use]
    pub fn default_with_context<F: Send + 'static>(
        self,
        name: impl Into<Arc<str>>,
        codec: Codec<F, Encoded, D, E>,
        default: impl Fn() -> Effect<F, SchemaIssue, D> + Send + Sync + 'static,
        validate: impl Fn(&F, Option<&ParseContext>) -> Result<(), SchemaIssue> + Send + Sync + 'static,
    ) -> NativeRecordBuilder<Encoded, D, E, NativeField<F, Encoded, D, E, Fields>> {
        NativeRecordBuilder {
            fields: NativeField {
                name: name.into(),
                codec,
                missing: Some(Arc::new(default)),
                default_validator: Some(Arc::new(validate)),
                omit: None,
                rest: Arc::new(self.fields),
            },
            marker: std::marker::PhantomData,
        }
    }
    /// Add explicit missing-value and encode-omission rules.
    ///
    /// `missing` creates an owned value only when the field is absent. `omit` decides
    /// whether encoding, validation and direct writing skip the field. Unlike a
    /// validated default, the absence factory has no separate borrowed validator;
    /// callers must supply a valid absent value.
    #[must_use]
    pub fn optional<F: Send + 'static>(
        self,
        name: impl Into<Arc<str>>,
        codec: Codec<F, Encoded, D, E>,
        missing: impl Fn() -> F + Send + Sync + 'static,
        omit: impl Fn(&F) -> bool + Send + Sync + 'static,
    ) -> NativeRecordBuilder<Encoded, D, E, NativeField<F, Encoded, D, E, Fields>> {
        NativeRecordBuilder {
            fields: NativeField {
                name: name.into(),
                codec,
                missing: Some({
                    let missing = Arc::new(missing);
                    Arc::new(move || {
                        let missing = Arc::clone(&missing);
                        Effect::sync(move || missing())
                    })
                }),
                default_validator: None,
                omit: Some(Arc::new(omit)),
                rest: Arc::new(self.fields),
            },
            marker: std::marker::PhantomData,
        }
    }
}
impl<
    Encoded: Send + 'static,
    D: Send + Sync + 'static,
    E: Send + Sync + 'static,
    Fields: NativeFields<Encoded, D, E>,
> NativeRecordBuilder<Encoded, D, E, Fields>
{
    /// Validate field metadata and prepare a record codec under the explicit policies.
    ///
    /// `construct` consumes the nested field tuple after successful decoding or
    /// validation; `destruct` consumes `T` for encoding and validation. These callbacks
    /// must agree with the field order. Invalid names, duplicate definitions or
    /// preparation limits fail eagerly; field effects remain lazy. Unknown-field
    /// handling applies before construction, and writers are available only when all
    /// fields have genuine witnesses.
    ///
    /// # Errors
    /// Returns a field metadata/default validation, duplicate property, invalid object definition, or schema preparation limit issue.
    pub fn finish<T: Send + 'static, Repr: ObjectRepresentation<Encoded>>(
        self,
        representation: Repr,
        policy: ParsePolicy,
        unknown_fields: UnknownFields,
        construct: impl Fn(Fields::Values) -> T + Send + Sync + 'static,
        destruct: impl Fn(T) -> Fields::Values + Send + Sync + 'static,
    ) -> Result<Codec<T, Encoded, D, E>, SchemaIssue> {
        let mut properties = Vec::new();
        self.fields.properties(&mut properties)?;
        let known: BTreeSet<_> = properties
            .iter()
            .map(|p| Arc::<str>::from(p.name()))
            .collect();
        let ast = SchemaAst::object(properties, unknown_fields)?;
        ast.prepare(policy.limits)?;
        let fields = Arc::new(self.fields);
        let writer_fields = Arc::clone(&fields);
        let writer_available = fields.writer_available();
        let decode = Arc::clone(&fields);
        let validate = Arc::clone(&fields);
        let repr = Arc::new(representation);
        let read = Arc::clone(&repr);
        let construct = Arc::new(construct);
        let constructor = Arc::clone(&construct);
        let destruct = Arc::new(destruct);
        let destructor = Arc::clone(&destruct);
        let writer_destruct = Arc::clone(&destruct);
        let codec = Codec::with_context(
            ast,
            move |input, context| {
                let policy = active_policy::<Encoded>(context.as_ref(), policy);
                let read = Arc::clone(&read);
                let known = known.clone();
                let decode = Arc::clone(&decode);
                let construct = Arc::clone(&constructor);
                let object = effect_try_sync! {
                    once;
                    body: move || {
                        let object =
                            checked_fields(read.read(input, policy.limits)?, policy.limits)?;
                        if unknown_fields == UnknownFields::Reject
                            && let Some(name) =
                                object.keys().find(|name| !known.contains(name.as_str()))
                        {
                            return Err(SchemaIssue::new(SchemaIssueKind::UnknownField(
                                Arc::from(name.as_str()),
                            )));
                        }
                        Ok(object)
                    },
                };
                effect! {
                    bind;
                    program: object,
                    body: move |mut object| effect_map! {
                        program: decode.decode(
                            &mut object,
                            context.clone(),
                            policy,
                            budget_for(context.as_ref(), policy),
                        ),
                        map: {
                            let construct = Arc::clone(&construct);
                            move |values| construct(values)
                        },
                    },
                }
            },
            move |value, context| {
                let policy = active_policy::<Encoded>(context.as_ref(), policy);
                let repr = Arc::clone(&repr);
                effect! {
                    bind;
                    program: fields.encode(
                        destructor(value),
                        context.clone(),
                        policy,
                        budget_for(context.as_ref(), policy),
                    ),
                    body: move |fields| {
                        let repr = Arc::clone(&repr);
                        effect_try_sync! { once; body: move || repr.write(fields, policy.limits), }
                    },
                }
            },
        )
        .with_context_validator(move |value, context| {
            let policy = active_policy::<Encoded>(context.as_ref(), policy);
            effect_map! {
                program: validate.validate(
                    destruct(value),
                    context.clone(),
                    policy,
                    budget_for(context.as_ref(), policy),
                ),
                map: {
                    let construct = Arc::clone(&construct);
                    move |values| construct(values)
                },
            }
        });
        Ok(if writer_available {
            record_writer(codec, writer_fields, writer_destruct)
        } else {
            codec
        })
    }
}

/// Composes a direct object writer from checked typed field accessors and genuine child witnesses.
fn record_writer<T, Encoded, D, E, Fields, F>(
    codec: Codec<T, Encoded, D, E>,
    writer_fields: Arc<Fields>,
    writer_destruct: Arc<F>,
) -> Codec<T, Encoded, D, E>
where
    T: Send + 'static,
    Encoded: Send + 'static,
    D: Send + Sync + 'static,
    E: Send + Sync + 'static,
    Fields: NativeFields<Encoded, D, E>,
    F: Fn(T) -> Fields::Values + Send + Sync + 'static,
{
    codec.with_writer(move |value, mut writer| {
        if let Err(issue) = writer.begin_object() {
            return crate::effect_from_result! { once; result: Err(issue), };
        }
        effect! {
            bind;
            program: writer_fields.write(writer_destruct(value), writer),
            body: |mut writer| crate::effect_from_result! {
                once;
                result: writer.end_object().map(|()| writer),
            },
        }
    })
}

/// Descends the invocation context with the selected field/index path before invoking a child codec.
fn child_context(
    context: Option<&ParseContext>,
    segment: IssueSegment,
) -> Result<Option<ParseContext>, SchemaIssue> {
    context.map(|context| context.child(segment)).transpose()
}

/// Constructs a logical resource-limit issue without disguising it as physical backing refusal.
fn resource_issue(issue: &SchemaIssue) -> bool {
    matches!(
        issue.kind(),
        SchemaIssueKind::LimitExceeded { .. }
            | SchemaIssueKind::Memory(_)
            | SchemaIssueKind::ResourceDemand { .. }
            | SchemaIssueKind::PatternBudget
    ) || issue.children().iter().any(resource_issue)
}
/// Selects the invocation's active parse policy when configured context is present.
fn active_policy<Encoded: 'static>(
    context: Option<&ParseContext>,
    fallback: ParsePolicy,
) -> ParsePolicy {
    context.map_or(fallback, |context| {
        let mut policy = context.policy().parse;
        if std::any::TypeId::of::<Encoded>() == std::any::TypeId::of::<JsonValue>() {
            policy.limits.depth = context.policy().json_depth;
        }
        policy
    })
}
/// Shares the active invocation issue counter or creates local bounded accounting for the composition.
fn budget_for(context: Option<&ParseContext>, policy: ParsePolicy) -> IssueBudget {
    context.map_or_else(
        || IssueBudget::new(policy.limits.issues),
        ParseContext::issue_budget,
    )
}
/// Evaluate field and tail with bounded schema-issue accumulation, preserving
/// non-schema outcomes and charging composite wrappers without double-counting children.
fn collect_pair<A: Send + 'static, B: Send + 'static, R: Send + Sync + 'static>(
    first: Effect<A, SchemaIssue, R>,
    second: Effect<B, SchemaIssue, R>,
    policy: ParsePolicy,
    budget: IssueBudget,
) -> Effect<(A, B), SchemaIssue, R> {
    if policy.errors == super::SchemaErrorMode::First {
        return {
            let __dsl_left_program = first;
            let __dsl_right_program = second;
            effect! { let __dsl_right_program = __dsl_right_program.clone(); let __dsl_left_program = __dsl_left_program.clone(); let __dsl_left = __dsl_left_program?; let __dsl_right = __dsl_right_program?; (__dsl_left, __dsl_right) }
        };
    }
    {
        let __dsl_program = effect_try_sync! {
        body: {
            let budget = budget.clone();
            move || {
                budget.available()?;
                Ok(budget.used())
            }
        }, on_error: std::convert::identity, };
        effect! {
                let __dsl_program = __dsl_program.clone(); let budget = budget.clone(); let first = first.clone(); let second = second.clone(); let before = __dsl_program?; {
            let second = second.clone();
            let budget = budget.clone();
            {
                let __dsl_program = crate::effect! { either; program: first, }; effect! {
                let __dsl_program = __dsl_program.clone(); let budget = budget.clone(); let second = second.clone(); let first = __dsl_program?; (move || {
                if let Err(issue) = &first {
                    if resource_issue(issue) {
                        return crate::effect_from_result! { once; result: Err(issue.clone()), };
                    }
                    if let Err(issue) = budget
                        .record(before, issue)
                        .and_then(|()| budget.available())
                    {
                        return crate::effect_from_result! { once; result: Err(issue), };
                    }
                }
                let budget = budget.clone();
                let before_second = budget.used();
                {
                    let __dsl_program = {
                    let __dsl_left_program = crate::effect! { either; program: second.clone(), }; let __dsl_right_program = crate::effect_from_result! { once; result: Ok(first), }; effect! { let __dsl_right_program = __dsl_right_program.clone(); let __dsl_left_program = __dsl_left_program.clone(); let __dsl_left = __dsl_left_program?; let __dsl_right = __dsl_right_program?; (__dsl_left, __dsl_right) } }; effect! {
                        let __dsl_program = __dsl_program.clone(); let budget = budget.clone(); let (second , first) = __dsl_program?; (move || {
                        if let Err(issue) = &second {
                            if resource_issue(issue) {
                                return crate::effect_from_result! { once; result: Err(issue.clone()), };
                            }
                            if let Err(issue) = budget.record(before_second, issue) {
                                return crate::effect_from_result! { once; result: Err(issue), };
                            }
                        }
                        let outcome = match (first, second) {
                            (Ok(first), Ok(second)) => Ok((first, second)),
                            (Err(issue), Ok(_)) | (Ok(_), Err(issue)) => Err(issue),
                            (Err(first), Err(second)) => {
                                Err(SchemaIssue::new(SchemaIssueKind::Multiple)
                                    .with_children(vec![first, second]))
                            }
                        };
                        if let Err(issue) = &outcome
                            && let Err(limit) = budget.record(before, issue)
                        {
                            return crate::effect_from_result! { once; result: Err(limit), };
                        }
                        crate::effect_from_result! { once; result: outcome, }
                    })()? } }
            })()? } }
        }? }
    }
}
/// Checks that every required child supplies the selected genuine schema witness.
fn all_schema<A: Send + 'static, R: Send + Sync + 'static>(
    effects: Vec<Effect<A, SchemaIssue, R>>,
    policy: ParsePolicy,
    budget: IssueBudget,
) -> Effect<Vec<A>, SchemaIssue, R> {
    if policy.errors == super::SchemaErrorMode::First {
        return effect_all! { items: effects, };
    }
    let mut collected =
        crate::effect_from_result! { once; result: Ok((Vec::new(), Vec::<SchemaIssue>::new())), };
    let beginning = budget.used();
    for effect in effects {
        let budget = budget.clone();
        collected = {
            let __dsl_program = collected;
            effect! {
                let __dsl_program = __dsl_program.clone(); let budget = budget.clone(); let effect = effect.clone(); let state = __dsl_program?; (move || {
                if let Err(issue) = budget.available() {
                    return crate::effect_from_result! { once; result: Err(issue), };
                }
                let before = budget.used();
                let budget = budget.clone();
                {
                    let __dsl_program = {
                    let __dsl_left_program = crate::effect! { either; program: effect.clone(), }; let __dsl_right_program = crate::effect_from_result! { once; result: Ok(state), }; effect! { let __dsl_right_program = __dsl_right_program.clone(); let __dsl_left_program = __dsl_left_program.clone(); let __dsl_left = __dsl_left_program?; let __dsl_right = __dsl_right_program?; (__dsl_left, __dsl_right) } }; effect! {
                        let __dsl_program = __dsl_program.clone(); let budget = budget.clone(); let (result , (mut values , mut issues)) = __dsl_program?; (move || {
                        match result {
                            Ok(value) => values.push(value),
                            Err(issue) => {
                                if resource_issue(&issue) {
                                    return crate::effect_from_result! { once; result: Err(issue), };
                                }
                                if let Err(limit) = budget.record(before, &issue) {
                                    return crate::effect_from_result! { once; result: Err(limit), };
                                }
                                issues.push(issue);
                            }
                        }
                        crate::effect_from_result! { once; result: Ok((values, issues)), }
                    })()? } }
            })()? }
        };
    }
    {
        let __dsl_program = collected;
        effect! {
            let __dsl_program = __dsl_program.clone(); let budget = budget.clone(); let (values , mut issues) = __dsl_program?; (move || {
            let result = if issues.is_empty() {
                Ok(values)
            } else if issues.len() == 1 {
                Err(issues.remove(0))
            } else {
                Err(SchemaIssue::new(SchemaIssueKind::Multiple).with_children(issues))
            };
            if let Err(issue) = &result
                && let Err(limit) = budget.record(beginning, issue)
            {
                return crate::effect_from_result! { once; result: Err(limit), };
            }
            crate::effect_from_result! { once; result: result, }
        })()? }
    }
}
