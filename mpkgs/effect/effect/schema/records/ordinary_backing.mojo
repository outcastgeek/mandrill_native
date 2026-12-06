"""Ordinary record objects use selected R growth, independently of JSON pools."""
from ..native import OrdinaryObjectRepresentation
from ..collections.object_representation import PreparedObjectNames
from ..context import ParsePolicy
from ..strings import SchemaString
from ..json import _equal
from ..issue import SchemaIssue, SchemaIssueKind, SchemaResource
from .effect_state import RecordBacking
from .owned_object import OwnedObjectValue
from .pure import RecordResources
from ...memory.storage import PreparedMemory, MemoryError
from ...memory.buffer import PreparedValues
from ...core.capture import UnsafeAuditedCapture, require_owned_capture


@fieldwise_init
struct OrdinaryRecordOutput[V: Movable & Deinitable](Movable):
    var fields: OwnedObjectValue[Self.V]
    var names: PreparedValues[SchemaString]
    var pending: Optional[SchemaString]
    var maximum: Int
    var policy: ParsePolicy
    var memory: PreparedMemory

    def into_parts(
        deinit self,
    ) -> Tuple[
        OwnedObjectValue[Self.V],
        PreparedValues[SchemaString],
        Optional[SchemaString],
        Int,
        ParsePolicy,
        PreparedMemory,
    ]:
        return (
            self.fields^,
            self.names^,
            self.pending^,
            self.maximum,
            self.policy,
            self.memory^,
        )


@fieldwise_init
struct OrdinaryRecordBacking[R: OrdinaryObjectRepresentation](
    RecordBacking, UnsafeAuditedCapture
):
    comptime Encoded = Self.R.Encoded
    comptime Input = OwnedObjectValue[Self.Encoded]
    comptime Output = OrdinaryRecordOutput[Self.Encoded]
    var representation: Self.R
    var memory: PreparedMemory

    @staticmethod
    def audit_capture():
        require_owned_capture[Self.R]()

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.representation.try_clone(), self.memory.try_clone())

    def read[
        N: PreparedObjectNames
    ](
        self,
        var input: Self.Encoded,
        policy: ParsePolicy,
        names: N,
        resources: RecordResources,
    ) raises SchemaIssue -> Self.Input:
        var fields = self.representation.read_object(input^, policy)
        if len(fields) > policy.limits.collection:
            raise SchemaIssue.limit(SchemaResource.Width)
        if policy.unknown_fields.rejects:
            for index in range(len(fields)):
                var name = fields.name(index).as_span()
                var known = False
                for declared in range(names.count()):
                    if _equal(name, names.name(declared)):
                        known = True
                        break
                if not known:
                    var issue: SchemaIssue
                    issue = resources.unknown(name)
                    raise issue^
        return fields^

    def take(
        self, mut input: Self.Input, name: Span[mut=False, UInt8, _]
    ) raises SchemaIssue -> Optional[Self.Encoded]:
        return input.take_named(name)

    def output[
        N: PreparedObjectNames
    ](
        self, guaranteed: N, maximum: Int, policy: ParsePolicy
    ) raises SchemaIssue -> Self.Output:
        if maximum < guaranteed.count() or maximum < 0:
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        if guaranteed.count() > policy.limits.collection:
            raise SchemaIssue.limit(SchemaResource.Width)
        var fields: Self.Input
        var names: PreparedValues[SchemaString]
        var memory: PreparedMemory
        try:
            fields = Self.Input.reserve(self.memory, maximum)
            names = PreparedValues[SchemaString](
                self.memory, guaranteed.count()
            )
            memory = self.memory.try_clone()
        except error:
            raise SchemaIssue.backing(error)
        for index in range(guaranteed.count()):
            var name = SchemaString.from_utf8(
                guaranteed.name(index), self.memory
            )
            for previous in range(len(names)):
                if _equal(name.as_span(), names.as_span()[previous].as_span()):
                    raise SchemaIssue(SchemaIssueKind.duplicate_field)
            try:
                names.append(name^)
            except error:
                raise SchemaIssue.backing(error)
        return Self.Output(fields^, names^, None, maximum, policy, memory^)

    def preflight(
        self, mut output: Self.Output, name: Span[mut=False, UInt8, _]
    ) raises SchemaIssue:
        if output.pending or len(output.fields) >= output.maximum:
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        if len(output.fields) >= output.policy.limits.collection:
            raise SchemaIssue.limit(SchemaResource.Width)
        for index in range(len(output.fields)):
            if _equal(output.fields.name(index).as_span(), name):
                raise SchemaIssue(SchemaIssueKind.duplicate_field)
        for index in range(len(output.names)):
            if _equal(output.names.as_span()[index].as_span(), name):
                try:
                    output.pending = output.names.as_span()[index].try_clone()
                except error:
                    raise SchemaIssue.backing(error)
                return
        output.pending = SchemaString.from_utf8(name, output.memory)

    def push(
        self,
        mut output: Self.Output,
        name: Span[mut=False, UInt8, _],
        var value: Self.Encoded,
    ) raises SchemaIssue:
        if not output.pending or not _equal(
            output.pending.value().as_span(), name
        ):
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        output.fields.push(output.pending.take(), value^)

    def finish(
        self, var output: Self.Output
    ) raises SchemaIssue -> Self.Encoded:
        var fields, names, pending, maximum, policy, memory = (
            output^.into_parts()
        )
        if pending:
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        _ = names^
        _ = memory^
        return self.representation.write_object(fields^, policy)
