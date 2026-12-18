"""Typed schemas, explicit parse policies and prepared representations."""
from .issue import SchemaIssue, SchemaIssueKind
from .context import (
    ParseLimits,
    ParsePolicy,
    ParseContext,
    SchemaErrorMode,
    UnknownFields,
    DuplicateFields,
)
from .codec import (
    PureCodec,
    RawPureCodec,
    ReusablePureCodec,
    ValidatingCodec,
    WritingCodec,
    UnconfiguredCodec,
    UnconfiguredValidatingCodec,
    EquivalenceCodec,
    JsonWritingCodec,
)
from .effect import (
    Codec,
    ContextualCodec,
    SchemaCodec,
    RawCodec,
    PureEffectCodec,
    HasSchema,
    into_effect,
)
from .prepared_codec import PreparedCodec
from .ast import (
    HasSchemaAst,
    SchemaAst,
    SchemaShape,
    SchemaProperty,
    SchemaReference,
    PrimitiveShape,
    ShapeKind,
    StringLengthUnit,
    StringPattern,
)
from .ast_text import SchemaText
from .context import SchemaPolicy
from .context_pool import (
    PreparedParseContextCapacity,
    PreparedParseContextDemand,
    PreparedParseContextPool,
)
from .json import (
    JsonValue,
    ValueKind,
    JsonParser,
    PreparedJsonValue,
    PreparedJsonString,
    PreparedJsonParserCapacity,
    PreparedJsonParserDemand,
    PreparedJsonParserPool,
)
from .scalar import (
    json_null,
    json_bool,
    json_i64,
    json_u64,
    json_f64,
    json_string,
    json_decimal,
    json_utc_millis,
)
from .strings import SchemaString, OwnedStringCodec, json_owned_string
from .writer import PreparedJsonWriterPool, PreparedJsonWriterCapacity
from .owned_writer import (
    JsonWriter,
    JsonWriterSink,
    PreparedJsonOutput,
    PreparedJsonWriterSinkReservation,
)
from .writer_state import JsonWriterPolicy, WriterBoundary, ByteLimitAttempt
from .validation_pool import (
    PreparedJsonValidationCapacity,
    PreparedJsonValidationDemand,
    PreparedJsonValidationPool,
    PreparedJsonLimitsReservation,
    physical_cause,
)
from .memory import (
    PreparedSchemaMemory,
    PreparedSchemaMemoryCapacity,
    PreparedSchemaMemoryDemand,
)
from .json_schema import (
    JsonSchemaDocument,
    RepresentationLimits,
    RepresentationPrecision,
    RepresentationError,
    json_schema,
    export_json_schema,
)
from .decimal import Decimal, DecimalError
from .numbers.exact import JsonExactNumber, ExactInteger, NumericConstraint
from .numbers.codec import (
    ExactNumberCodec,
    PreparedJsonExactNumber,
    json_exact_number,
    json_prepared_exact_number,
)
from .numbers.scratch import (
    PreparedNumericScratchCapacity,
    PreparedNumericScratchDemand,
    PreparedNumericScratchPool,
)
from .issue import IssueSegment, SchemaResource
from .issue_budget import IssueBudget
from .issue_memory import (
    PreparedIssueMemory,
    PreparedIssueMemoryCapacity,
    PreparedIssueMemoryDemand,
    PreparedMatchIndices,
    selected_issue_at,
    selected_issue_at_control,
)
from .issue_text import (
    PreparedDiagnosticText,
    PreparedDiagnosticTextBuilder,
    PreparedDiagnosticTextError,
)
from .issue_accumulator import PreparedIssueAccumulator
from .prepared_array import (
    PreparedJsonArray,
    PreparedJsonArrayBuilder,
    PreparedJsonArrayCapacity,
    PreparedJsonArrayDemand,
    PreparedJsonArrayPool,
    SharedPreparedJsonArray,
)
from .json import SharedPreparedJsonValue
from .reader import PreparedJsonReaderPool
from .projection import (
    PreparedJsonField,
    PreparedJsonShape,
    PreparedJsonProjection,
    PreparedJsonProjectionError,
)
from .document import PreparedJsonDocument, PreparedJsonParseReservation
from .prepared_scalar import (
    PreparedScalarCodec,
    json_prepared_null,
    json_prepared_bool,
    json_prepared_i64,
    json_prepared_u64,
    json_prepared_f64,
    json_prepared_string,
)
from .scalar_values import (
    BytesCodec,
    OrdinaryBytesCodec,
    StableKeyCodec,
    LiteralCodec,
    json_bytes,
    json_prepared_bytes,
    json_stable_key,
    json_literal,
    json_prepared_literal,
)
from .native import (
    JsonRepresentation,
    ObjectRepresentation,
    SequenceRepresentation,
    OrdinaryJsonRepresentation,
    OrdinaryObjectRepresentation,
    OrdinarySequenceRepresentation,
)
from .native_collections import NativeCollectionCodec, native_array, native_map
from .codec_parts import (
    BoxedPureCodec,
    pure_codec,
    CallbackCodec,
    PreparedPureCodec,
    PreparedEffectCodec,
    DomainCodec,
    DomainCodecProtocol,
    OwnedDomainCodec,
    RefinedCodec,
    TransformedCodec,
    transform_effectful,
    refine_effectful,
    provide_decode,
    provide_encode,
    EffectSchema,
    as_effect_schema,
    OwnedValidation,
    OwnedWriter,
    BorrowedDefault,
)
from .effect import into_effect_configured
from .collections import (
    JsonArrayCodec,
    json_array,
    json_prepared_array,
    JsonTuple2Codec,
    json_tuple2,
    json_prepared_tuple2,
    NullableCodec,
    nullable,
    ArrayConstraints,
    JsonArrayConstraintsCodec,
    json_array_constraints,
    json_prepared_array_constraints,
    PrefixCodecs,
    PrefixEnd,
    PrefixCons,
    PrefixElement,
    PreparedPrefixElement,
    PrefixVector,
    PrefixValue,
    PreparedPrefixValue,
    JsonPrefixCodec,
    json_prefix_rest,
    json_prepared_prefix_rest,
    NoRest,
)
from .collections import (
    PreparedSequenceCursor,
    PreparedSequenceRepresentation,
    PreparedJsonSequenceCursor,
    PreparedJsonSequenceWriteAdmission,
    PreparedJsonSequenceRepresentation,
    PreparedSequenceOperationCapacity,
    PreparedSequenceOperationPool,
    PreparedSequenceCodecResources,
    PreparedSequenceCodec,
    PreparedArrayOperationCapacity,
    PreparedArrayOperationPool,
    PreparedJsonArrayCodecResources,
    PreparedJsonArrayCodec,
    PreparedMapOperationCapacity,
    PreparedMapOperationPool,
    PreparedJsonMapCodecResources,
    PreparedJsonMapCodec,
)
from .collections import (
    PreparedObjectNames,
    PreparedObjectEntryNames,
    PreparedObjectCursor,
    PreparedObjectRepresentation,
    PreparedRecordRepresentation,
    PreparedObjectOperationCapacity,
    PreparedObjectOperationPool,
    PreparedObjectCodecResources,
    PreparedObjectCodec,
)
from .constraints import (
    CheckedStringPattern,
    NoStringPattern,
    StringConstraints,
    StringConstraintsCodec,
    OwnedStringConstraintsCodec,
    json_string_constraints,
    json_prepared_string_constraints,
    StringPatternCodec,
    OwnedStringPatternCodec,
    json_string_pattern,
    MultiplePatternPolicy,
    DeclaredProperty,
    PatternProperty,
    PreparedPatternProperty,
    ObjectConstraints,
    PreparedObjectConstraints,
    ObjectConstraintsCodec,
    json_object_constraints,
    json_prepared_object_constraints,
)
from .variants import (
    TaggedEnumBuilder,
    PreparedTaggedEnumBuilder,
    TypedTaggedEnumBuilder,
    PreparedTypedTaggedEnumBuilder,
    VariantProjection,
    TaggedEnumCodec,
    tagged_enum,
    json_result,
    json_option,
    UnknownLiteralPolicy,
    LiteralEnumValue,
    PreparedLiteralEnumValue,
    LiteralEnumCodec,
    json_literal_enum,
    json_prepared_literal_enum,
)
from .variants import (
    StoredDefect,
    StoredPrimary,
    StoredCleanup,
    StoredFinalization,
    StoredOutcome,
    stored_outcome_codec,
    StoredOutcomeCodec,
    AnyOfValue,
    PreparedAnyOfValue,
    AlternativeMatch,
    AlternativeResources,
    RuntimeAlternatives,
    alternatives,
    alternative,
    alternative_list,
    json_any_of,
    json_one_of,
    json_all_of,
    json_prepared_any_of,
    json_prepared_one_of,
    json_prepared_all_of,
)
from .records import (
    RecordBuilder,
    PreparedRecordBuilder,
    RecordGetter,
    RecordCodec,
    RecordResources,
    RecordName,
    RecordUnit,
)
from .codec_parts import ConfiguredCodec, configured, BoxedCodec
from .effect import HasSchemaPolicy
from .decimal import parse_decimal
from .scalar import ScalarCodec, OrdinaryScalarCodec
from .numbers import (
    ManagedNumber,
    DecimalParts,
    json_equal,
    literal_equal,
    numeric_structural_equal,
    OrdinaryNumericScratch,
    OrdinaryDecimalCodec,
    json_ordinary_decimal,
)
from .kinds import value_kind, prepared_view_kind
from .native import OrdinaryRepresentation
from .records.owned_object import OwnedObjectEntry, OwnedObjectValue
from .collections.sequence import PreparedArraySequenceCursor, sequence_cursor
from .collections.nullable import json_nullable, json_prepared_nullable
from .records import (
    RecordField,
    RecordFields,
    RecordNil,
    PreparedObjectEntry,
    PreparedObjectValue,
    PreparedJsonObjectCursor,
    PreparedJsonObjectWrite,
    PreparedJsonObjectWriteAdmission,
    PreparedJsonObjectRepresentation,
)
from .records import (
    EffectRecordField,
    EffectRecordFields,
    PreparedEffectRecordNil,
    PreparedEffectRecordField,
    PreparedEffectRecordCodec,
    RecordBacking,
    PreparedGenericRecordBacking,
    JsonRecordBacking,
    PreparedRecordOperationCapacity,
    PreparedRecordOperationPool,
    PreparedGenericRecordResources,
    PreparedEffectRecordResources,
    ErrorPolicy,
    SchemaErrorPolicy,
    SelectedErrorPolicy,
)
from .records import (
    PreparedRecordRequired,
    PreparedRecordOptional,
    PreparedRecordDefaulted,
    PreparedRecordChildDefaultValidator,
    PreparedRecordContextDefaultValidator,
)
from .records import (
    PreparedEffectRecordBuilder,
    NativeRecordBuilder,
    NativeRecordCodec,
)
from .codec_parts.domain_options import (
    DomainOptionalCodec,
    DomainNullableCodec,
    domain_optional,
    domain_nullable,
)
from .codec_parts.domain_collections import (
    DomainCollectionCodec,
    domain_sequence,
    domain_map,
)
from .codec_parts.recursive import recursive_pure, recursive_pure_named
from .codec_parts.recursive_effect import recursive_codec, recursive_codec_named
from .records import (
    PreparedObjectEntryIterator,
    PreparedObjectEntries,
    PreparedRecordField,
    PreparedRecordFields,
    PreparedRecordNil,
    PreparedEffectRecordFields,
    NativeFields,
    NativeNil,
)
from .json_kind import PreparedJsonKind
from .issue_helpers import (
    format_diagnostic_text,
    prepared_unknown_field,
    prepared_issue_at,
)
from .codec_parts import from_raw_codec
from .decoder import Schema
from .records import PreparedObjectAssembly, PreparedObjectEncoder
from .codec_parts import (
    parse_pure_utf8,
    parse_pure_str,
    parse_pure_str_in,
    write_pure,
    new_codec,
    codec_with_ast,
)
from .records import PreparedRecordIssues
from .records import (
    NativeField,
    PreparedEffectRecordWithPolicy,
    PreparedEffectRecordAdded,
    PreparedEffectRecordBuilt,
    PreparedOptionalRecord,
    PreparedDefaultRecord,
    PreparedContextDefaultRecord,
)
from .decoder import pure_to_schema
from .derive import (
    EffectJsonSchema,
    RecordSchemaBuilder,
    EffectJsonSchemaEnum,
    EffectJsonSchemaUnit,
    EffectJsonSchemaTuple,
    EnumSchemaBuilder,
)
from .constraints.pattern_policy import PatternPolicy
from .constraints.checked_pattern import CheckedPattern
from .pattern_cache import (
    PreparedPatternCacheDemand,
    PreparedPatternWrapperDemand,
)
