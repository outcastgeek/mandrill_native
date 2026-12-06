"""Names for actual typed record states; directions are inferred from the child."""
from .effect_builder import PreparedEffectRecordBuilder
from .effect_codec import PreparedEffectRecordCodec
from .effect_fields import (
    EffectRecordFields,
    PreparedEffectRecordField,
    PreparedEffectRecordNil,
)
from .effect_state import RecordBacking, ErrorPolicy
from .field_policy import (
    FieldPolicy,
    Required,
    EffectOptionalField,
    Defaulted,
    ChildDefaultValidator,
    ContextDefaultValidator,
)
from .pure import RecordField, RecordFields, RecordNil, RecordGetter, RecordUnit
from ..prepared_codec import PreparedCodec
from ..codec_parts.prepared_effect import PreparedEffectCodec
from ..effect import ContextualCodec
from ..ast import HasSchemaAst
from ..context import ParseContext
from ..issue import SchemaIssue
from ...core.computation import Effect, HasMemory
from ...core.outcome import Outcome


comptime PreparedRecordField = RecordField
comptime PreparedRecordFields = RecordFields
comptime PreparedRecordNil = RecordNil
comptime PreparedEffectRecordFields = EffectRecordFields
comptime NativeFields = EffectRecordFields
comptime NativeNil[
    V: Movable & Deinitable, D: HasMemory, E: HasMemory
] = PreparedEffectRecordNil[V, D, E, SchemaIssue]
comptime NativeField[
    C: ContextualCodec & HasSchemaAst,
    Rest: EffectRecordFields,
    P: FieldPolicy,
    name: StaticString = "",
] = PreparedEffectRecordField[PreparedEffectCodec[C], RecordUnit, Rest, P, name]

comptime PreparedEffectRecordWithPolicy[
    T: Movable & Deinitable,
    C: PreparedCodec,
    G: RecordGetter,
    Fields: EffectRecordFields,
    P: FieldPolicy,
    name: StaticString = "",
] = PreparedEffectRecordBuilder[
    T,
    C.DecodeEnv,
    C.EncodeEnv,
    C.Error,
    C.Encoded,
    PreparedEffectRecordField[C, G, Fields, P, name],
]
comptime PreparedEffectRecordAdded[
    T: Movable & Deinitable,
    C: PreparedCodec,
    G: RecordGetter,
    Fields: EffectRecordFields,
    name: StaticString = "",
] = PreparedEffectRecordWithPolicy[
    T, C, G, Fields, Required[C.A, C.Error, C.DecodeEnv], name
]
comptime PreparedOptionalRecord[
    T: Movable & Deinitable,
    C: PreparedCodec,
    G: RecordGetter,
    Fields: EffectRecordFields,
    F: def() -> Effect[C.A, C.Error, C.DecodeEnv],
    O: def(C.A) -> Bool,
    name: StaticString = "",
] = PreparedEffectRecordWithPolicy[
    T, C, G, Fields, EffectOptionalField[C.A, C.Error, C.DecodeEnv, F, O], name
]
comptime PreparedDefaultRecord[
    T: Movable & Deinitable,
    C: PreparedCodec,
    G: RecordGetter,
    Fields: EffectRecordFields,
    F: def() -> Effect[C.A, C.Error, C.DecodeEnv],
    name: StaticString = "",
] = PreparedEffectRecordWithPolicy[
    T,
    C,
    G,
    Fields,
    Defaulted[
        C.A, C.Error, C.DecodeEnv, F, ChildDefaultValidator[C.A, C.Error]
    ],
    name,
]
comptime PreparedContextDefaultRecord[
    T: Movable & Deinitable,
    C: PreparedCodec,
    G: RecordGetter,
    Fields: EffectRecordFields,
    F: def() -> Effect[C.A, C.Error, C.DecodeEnv],
    V: def(C.A, mut Optional[ParseContext]) raises C.Error -> None,
    name: StaticString = "",
] = PreparedEffectRecordWithPolicy[
    T,
    C,
    G,
    Fields,
    Defaulted[
        C.A, C.Error, C.DecodeEnv, F, ContextDefaultValidator[C.A, C.Error, V]
    ],
    name,
]
comptime PreparedEffectRecordBuilt[
    T: Movable & Deinitable,
    Fields: EffectRecordFields,
    K: def(var Fields.Values) -> T,
    S: def(var T) -> Fields.Values,
    P: ErrorPolicy,
    B: RecordBacking,
] = Outcome[PreparedEffectRecordCodec[T, Fields, K, S, P, B], SchemaIssue]
