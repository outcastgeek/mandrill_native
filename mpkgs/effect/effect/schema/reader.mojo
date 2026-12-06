"""Prepared wire readers retain raw members without a normalized writer quota."""
from .json import PreparedJsonParserPool, PreparedJsonParserCapacity, JsonValue
from .document import _admit_document
from .projection import PreparedJsonProjection, PreparedJsonProjectionError
from .context import (
    ParseLimits,
    ParsePolicy,
    SchemaErrorMode,
    UnknownFields,
    DuplicateFields,
)
from .issue import SchemaIssue, SchemaIssueKind
from .issue_memory import PreparedIssueMemory
from ..memory.storage import MemoryPlan, PreparedMemory, MemoryError


@fieldwise_init
struct PreparedJsonReaderPool(Movable):
    var _parser: PreparedJsonParserPool

    @staticmethod
    def prepare(
        plan: MemoryPlan,
        capacity: PreparedJsonParserCapacity,
        frames: PreparedMemory,
    ) raises MemoryError -> Self:
        return Self(PreparedJsonParserPool.prepare(plan, capacity, frames))

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._parser.try_clone())

    def read_bytes(
        self,
        input: Span[mut=False, UInt8, _],
        limits: ParseLimits,
        issues: PreparedIssueMemory,
    ) raises SchemaIssue -> JsonValue:
        var policy = ParsePolicy(
            limits,
            SchemaErrorMode.first(),
            UnknownFields.ignore(),
            DuplicateFields.keep_first(),
        )
        var document = _admit_document(self._parser, policy, False)
        try:
            return document^.parse_bytes(input, retain_members=True)
        except issue:
            if issue.kind == SchemaIssueKind.invalid_json:
                raise issues.syntax(issue.offset)
            raise issue^

    def read_projected[
        E: ImplicitlyCopyable & Deinitable,
        input_origin: ImmOrigin,
        shape_origin: ImmOrigin,
        field_origin: ImmOrigin,
        tag_origin: ImmOrigin,
    ](
        self,
        input: Span[mut=False, UInt8, input_origin],
        limits: ParseLimits,
        issues: PreparedIssueMemory,
        description: PreparedJsonProjection[
            E, shape_origin, field_origin, tag_origin
        ],
    ) raises PreparedJsonProjectionError[E] -> JsonValue:
        return self._parser.read_projected(input, limits, issues, description)
