"""Ordinary and prepared collection representations and codec operations."""
from .array import (
    JsonArrayCodec,
    json_array,
    json_prepared_array,
    ArrayTarget,
    OrdinaryArrayTarget,
    ManagedArrayTarget,
)
from .tuple import JsonTuple2Codec, json_tuple2, json_prepared_tuple2
from .nullable import NullableCodec, nullable
from .constraints import (
    ArrayConstraints,
    JsonArrayConstraintsCodec,
    json_array_constraints,
    json_prepared_array_constraints,
)
from .prefix import (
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
from .sequence import (
    PreparedSequenceCursor,
    PreparedSequenceRepresentation,
    PreparedJsonSequenceCursor,
    PreparedJsonSequenceWriteAdmission,
    PreparedJsonSequenceRepresentation,
)
from .operations import (
    PreparedSequenceOperationCapacity,
    PreparedSequenceOperationPool,
    PreparedSequenceCodecResources,
)
from .effect_sequence import PreparedSequenceCodec
from .effect_array import (
    PreparedArrayOperationCapacity,
    PreparedArrayOperationPool,
    PreparedJsonArrayCodecResources,
    PreparedJsonArrayCodec,
)
from .effect_map import (
    PreparedMapOperationCapacity,
    PreparedMapOperationPool,
    PreparedJsonMapCodecResources,
    PreparedJsonMapCodec,
)
from .object_representation import (
    PreparedObjectNames,
    PreparedObjectEntryNames,
    PreparedObjectCursor,
    PreparedObjectRepresentation,
    PreparedRecordRepresentation,
)
from .object_operations import (
    PreparedObjectOperationCapacity,
    PreparedObjectOperationPool,
    PreparedObjectCodecResources,
)
from .effect_object import PreparedObjectCodec
from .sequence import PreparedArraySequenceCursor, sequence_cursor
from .nullable import json_nullable, json_prepared_nullable
