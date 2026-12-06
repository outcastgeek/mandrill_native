"""Literal, optional, tagged, alternative and outcome schema families."""
from .runtime_tagged import TaggedEnumBuilder, PreparedTaggedEnumBuilder
from .tagged import (
    VariantProjection,
    TaggedEnumCodec,
    tagged_enum,
    TypedTaggedEnumBuilder,
    PreparedTypedTaggedEnumBuilder,
)
from .views import json_result, json_option
from .literals import (
    UnknownLiteralPolicy,
    LiteralEnumValue,
    PreparedLiteralEnumValue,
    LiteralEnumCodec,
    json_literal_enum,
    json_prepared_literal_enum,
)
from .outcome_values import (
    StoredDefect,
    StoredPrimary,
    StoredCleanup,
    StoredFinalization,
    StoredOutcome,
)
from .outcomes import stored_outcome_codec, StoredOutcomeCodec
from .alternatives import (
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
