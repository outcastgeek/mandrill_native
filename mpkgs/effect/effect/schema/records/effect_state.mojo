"""Typed prepared record backing and lexical per-invocation state ownership."""
from std.sys import size_of
from std.utils import Variant
from ..collections.operation import OperationPool, OperationHandle
from ..collections.object_representation import (
    PreparedRecordRepresentation,
    PreparedObjectNames,
)
from ..context import ParseContext, ParsePolicy
from ..issue import SchemaIssue, SchemaIssueKind, IssueSegment, SchemaResource
from ..issue_memory import PreparedIssueMemory
from ..validation_pool import physical_cause, PreparedJsonValidationPool
from ..json import JsonValue, PreparedJsonString, ValueKind
from ..prepared_array import (
    PreparedJsonArray,
    PreparedJsonArrayPool,
    PreparedJsonArrayBuilder,
)
from ..owned_writer import JsonWriter
from ..variants.budget import Budget, root_resource, scan_issue, count_issue
from ..ast import _compare
from .object_values import PreparedObjectValue, PreparedObjectEntry
from .pure import RecordResources
from .json_object import (
    PreparedJsonObjectRepresentation,
    PreparedJsonObjectWrite,
)
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...core.outcome import Outcome
from ...memory.storage import (
    PreparedMemory,
    MemoryError,
    SharedErasedLease,
    SharedSlot,
    MemoryPlan,
    Partition,
    RegionKey,
    SlotPool,
    PoolLease,
    _checked_add,
)
from ...memory.buffer import PreparedValues
from ...cache.index import _row_bytes, _prepare_rows


trait ErrorPolicy(Deinitable, Movable):
    comptime Error: Movable & Deinitable

    def map(self, var issue: SchemaIssue) -> Self.Error:
        ...

    def classify(
        self, var error: Self.Error
    ) -> Outcome[SchemaIssue, Self.Error]:
        ...


from .resources import RecordDiagnostics


struct RecordIssueArray(Movable):
    var _arm: Variant[
        PreparedJsonArrayBuilder[SchemaIssue], PreparedValues[SchemaIssue]
    ]

    @staticmethod
    def prepared(var value: PreparedJsonArrayBuilder[SchemaIssue]) -> Self:
        return Self(
            Variant[
                PreparedJsonArrayBuilder[SchemaIssue],
                PreparedValues[SchemaIssue],
            ](value^)
        )

    @staticmethod
    def ordinary(memory: PreparedMemory) raises MemoryError -> Self:
        return Self(
            Variant[
                PreparedJsonArrayBuilder[SchemaIssue],
                PreparedValues[SchemaIssue],
            ](PreparedValues[SchemaIssue](memory, 2))
        )

    def __init__(
        out self,
        var arm: Variant[
            PreparedJsonArrayBuilder[SchemaIssue], PreparedValues[SchemaIssue]
        ],
    ):
        self._arm = arm^

    def append(mut self, var issue: SchemaIssue) raises MemoryError:
        if self._arm.isa[PreparedJsonArrayBuilder[SchemaIssue]]():
            self._arm[PreparedJsonArrayBuilder[SchemaIssue]].append(issue^)
        else:
            self._arm[PreparedValues[SchemaIssue]].append(issue^)

    def finish(deinit self) -> SchemaIssue:
        var issue = SchemaIssue(SchemaIssueKind.multiple)
        if self._arm.isa[PreparedJsonArrayBuilder[SchemaIssue]]():
            var builder = (
                self._arm^.unwrap[PreparedJsonArrayBuilder[SchemaIssue]]()
            )
            issue.with_prepared_children(builder^.publish())
        else:
            issue.with_children(
                self._arm^.unwrap[PreparedValues[SchemaIssue]]()
            )
        return issue^


struct RecordBuilderStack(Movable):
    var _arm: Variant[
        PoolLease[PreparedValues[RecordIssueArray]],
        PreparedValues[RecordIssueArray],
    ]

    def __init__(
        out self,
        var arm: Variant[
            PoolLease[PreparedValues[RecordIssueArray]],
            PreparedValues[RecordIssueArray],
        ],
    ):
        self._arm = arm^

    @staticmethod
    def prepared(var row: PoolLease[PreparedValues[RecordIssueArray]]) -> Self:
        return Self(
            Variant[
                PoolLease[PreparedValues[RecordIssueArray]],
                PreparedValues[RecordIssueArray],
            ](row^)
        )

    @staticmethod
    def ordinary(count: Int, memory: PreparedMemory) raises MemoryError -> Self:
        var values = PreparedValues[RecordIssueArray](memory, count)
        for _ in range(count):
            values.append(RecordIssueArray.ordinary(memory))
        return Self(
            Variant[
                PoolLease[PreparedValues[RecordIssueArray]],
                PreparedValues[RecordIssueArray],
            ](values^)
        )

    def pop(mut self) -> Optional[RecordIssueArray]:
        if self._arm.isa[PoolLease[PreparedValues[RecordIssueArray]]]():
            return (
                self._arm[PoolLease[PreparedValues[RecordIssueArray]]]
                .value()
                .pop()
            )
        return self._arm[PreparedValues[RecordIssueArray]].pop()

    def __deinit__(deinit self):
        if self._arm.isa[PoolLease[PreparedValues[RecordIssueArray]]]():
            while len(
                self._arm[PoolLease[PreparedValues[RecordIssueArray]]].value()
            ):
                var builder = (
                    self._arm[PoolLease[PreparedValues[RecordIssueArray]]]
                    .value()
                    .pop()
                )
                _ = builder^
        _ = self._arm^


@fieldwise_init
struct SchemaErrorPolicy(ErrorPolicy):
    comptime Error = SchemaIssue

    def map(self, var issue: SchemaIssue) -> SchemaIssue:
        return issue^

    def classify(
        self, var error: SchemaIssue
    ) -> Outcome[SchemaIssue, SchemaIssue]:
        return Outcome[SchemaIssue, SchemaIssue].success(error^)


@fieldwise_init
struct SelectedErrorPolicy[
    X: Movable & Deinitable,
    M: def(var SchemaIssue) -> X,
    C: def(var X) -> Outcome[SchemaIssue, X],
](ErrorPolicy):
    comptime Error = Self.X
    var mapper: Self.M
    var classifier: Self.C

    def map(self, var issue: SchemaIssue) -> Self.X:
        return self.mapper(issue^)

    def classify(self, var error: Self.X) -> Outcome[SchemaIssue, Self.X]:
        return self.classifier(error^)


@fieldwise_init
struct FieldRef[F: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var _owner: SharedErasedLease
    var _unsafe_field: Pointer[Self.F, ImmUnsafeUntrackedOrigin]

    @staticmethod
    @inline(.always)
    def audit_capture():
        # SAFETY: only root/project construct this exact typed interior pointer;
        # every copy retains the original immutable descriptor's admitted owner.
        require_owned_capture[Self.F]()

    @staticmethod
    def root(owner: SharedSlot[Self.F]) raises MemoryError -> Self:
        var retained = owner.try_clone().erase()
        return Self(
            retained^,
            Pointer[Self.F, ImmUnsafeUntrackedOrigin](
                unsafe_from_address=Int(Pointer(to=owner.value()))
            ),
        )

    def project[
        T: Movable & Deinitable
    ](self, value: Pointer[T, _]) raises MemoryError -> FieldRef[T]:
        # Only checked field-node code projects an actual immutable subobject.
        return FieldRef[T](
            self._owner.try_clone(),
            Pointer[T, ImmUnsafeUntrackedOrigin](unsafe_from_address=Int(value)),
        )

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._owner.try_clone(), self._unsafe_field)

    def value(ref self) -> ref[self] Self.F:
        return Pointer[Self.F, origin_of(self)](
            unsafe_from_address=Int(self._unsafe_field)
        )[]


trait RecordBacking(Deinitable, Movable):
    comptime Encoded: Movable & Deinitable
    comptime Input: Movable & Deinitable
    comptime Output: Movable & Deinitable

    def try_clone(self) raises MemoryError -> Self:
        ...

    def read[
        N: PreparedObjectNames
    ](
        self,
        var input: Self.Encoded,
        policy: ParsePolicy,
        names: N,
        resources: RecordResources,
    ) raises SchemaIssue -> Self.Input:
        ...

    def take(
        self, mut input: Self.Input, name: Span[mut=False, UInt8, _]
    ) raises SchemaIssue -> Optional[Self.Encoded]:
        ...

    def output[
        N: PreparedObjectNames
    ](
        self, guaranteed: N, maximum: Int, policy: ParsePolicy
    ) raises SchemaIssue -> Self.Output:
        ...

    def preflight(
        self, mut output: Self.Output, name: Span[mut=False, UInt8, _]
    ) raises SchemaIssue:
        ...

    def push(
        self,
        mut output: Self.Output,
        name: Span[mut=False, UInt8, _],
        var value: Self.Encoded,
    ) raises SchemaIssue:
        ...

    def finish(
        self, var output: Self.Output
    ) raises SchemaIssue -> Self.Encoded:
        ...


@fieldwise_init
struct PreparedGenericRecordBacking[R: PreparedRecordRepresentation](
    RecordBacking
):
    comptime Encoded = Self.R.Encoded
    comptime Input = PreparedObjectValue[Self.Encoded]
    comptime Output = Self.R.WriteAdmission
    var representation: Self.R
    var fields: PreparedJsonArrayPool[PreparedObjectEntry[Self.Encoded]]

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.representation.try_clone(), self.fields.try_clone())

    def read[
        N: PreparedObjectNames
    ](
        self,
        var input: Self.Encoded,
        policy: ParsePolicy,
        names: N,
        resources: RecordResources,
    ) raises SchemaIssue -> Self.Input:
        comptime assert Self.R.Cursor.Encoded == Self.Encoded
        var fields: Self.Input
        try:
            fields = Self.Input.reserve(self.fields)
        except error:
            raise SchemaIssue.backing(error)
        var cursor = self.representation.read(input^, policy)
        var count = cursor.remaining()
        if count > policy.limits.collection:
            raise SchemaIssue.limit(SchemaResource.Width)
        if fields.capacity() < count:
            raise SchemaIssue.backing(
                MemoryError(MemoryError.NoSlot, count, fields.capacity())
            )
        for index in range(count):
            if cursor.remaining() != count - index:
                raise SchemaIssue(SchemaIssueKind.invalid_definition)
            var next = cursor.take_next()
            if not next or cursor.remaining() != count - index - 1:
                raise SchemaIssue(SchemaIssueKind.invalid_definition)
            var entry = next.take()
            var name, value = entry^.into_parts()
            var original_name = name.as_span()
            for previous in range(len(fields)):
                if (
                    _compare(fields.entries()[previous].name(), name.as_span())
                    == 0
                ):
                    var issue = SchemaIssue(SchemaIssueKind.duplicate_field)
                    issue.detail = resources.field(original_name)
                    raise issue^
            try:
                fields.push(name^, rebind_var[Self.Encoded](value^))
            except error:
                raise SchemaIssue.backing(error)
        if cursor.remaining() != 0:
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        if policy.unknown_fields.rejects:
            var unknown = -1
            for index in range(len(fields)):
                var known = False
                for declared in range(names.count()):
                    if (
                        _compare(
                            fields.entries()[index].name(), names.name(declared)
                        )
                        == 0
                    ):
                        known = True
                        break
                if not known and (
                    unknown < 0
                    or _compare(
                        fields.entries()[index].name(),
                        fields.entries()[unknown].name(),
                    )
                    < 0
                ):
                    unknown = index
            if unknown >= 0:
                var name = fields.entries()[unknown].name()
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
        return self.representation.admit_record_write(
            guaranteed, maximum, policy
        )

    def preflight(
        self, mut output: Self.Output, name: Span[mut=False, UInt8, _]
    ) raises SchemaIssue:
        self.representation.preflight(output, name)

    def push(
        self,
        mut output: Self.Output,
        name: Span[mut=False, UInt8, _],
        var value: Self.Encoded,
    ) raises SchemaIssue:
        self.representation.push(output, name, value^)

    def finish(
        self, var output: Self.Output
    ) raises SchemaIssue -> Self.Encoded:
        return self.representation.finish_record(output^)


@fieldwise_init
struct JsonRecordBacking(RecordBacking):
    comptime Encoded = JsonValue
    comptime Input = JsonValue
    comptime Output = PreparedJsonObjectWrite
    var representation: PreparedJsonObjectRepresentation

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.representation.try_clone())

    def read[
        N: PreparedObjectNames
    ](
        self,
        var input: JsonValue,
        policy: ParsePolicy,
        names: N,
        resources: RecordResources,
    ) raises SchemaIssue -> JsonValue:
        resources.check_limits(input, policy)
        if input.kind() != ValueKind.object:
            raise SchemaIssue(
                SchemaIssueKind.type_mismatch, 0, ValueKind.object, input.kind()
            )
        var view = input.view()
        var first = view.first_child()
        var current = first
        var index = 0
        while current:
            var field = current.value()
            var name = field.member_name()
            var prior = first
            for _ in range(index):
                if not prior:
                    raise SchemaIssue(SchemaIssueKind.invalid_definition)
                if _compare(prior.value().member_name(), name) == 0:
                    var issue = SchemaIssue(SchemaIssueKind.duplicate_field)
                    issue.detail = resources.field(name)
                    raise issue^
                prior = prior.value().next_sibling()
            current = field.next_sibling()
            index += 1
        if policy.unknown_fields.rejects:
            var unknown_index = -1
            var scan = first
            while scan:
                var field = scan.value()
                var name = field.member_name()
                var known = False
                for declared in range(names.count()):
                    if _compare(name, names.name(declared)) == 0:
                        known = True
                        break
                if not known:
                    if unknown_index < 0:
                        unknown_index = field._index
                    elif (
                        _compare(
                            name, input._view_at(unknown_index).member_name()
                        )
                        < 0
                    ):
                        unknown_index = field._index
                scan = field.next_sibling()
            if unknown_index >= 0:
                var name = input._view_at(unknown_index).member_name()
                var issue: SchemaIssue
                issue = resources.unknown(name)
                raise issue^
        return input^

    def take(
        self, mut input: JsonValue, name: Span[mut=False, UInt8, _]
    ) raises SchemaIssue -> Optional[JsonValue]:
        return input.field(name)

    def output[
        N: PreparedObjectNames
    ](
        self, guaranteed: N, maximum: Int, policy: ParsePolicy
    ) raises SchemaIssue -> Self.Output:
        return self.representation.admit_record_write(
            guaranteed, maximum, policy
        )

    def preflight(
        self, mut output: Self.Output, name: Span[mut=False, UInt8, _]
    ) raises SchemaIssue:
        self.representation.preflight(output, name)

    def push(
        self,
        mut output: Self.Output,
        name: Span[mut=False, UInt8, _],
        var value: JsonValue,
    ) raises SchemaIssue:
        self.representation.push(output, name, value^)

    def finish(self, var output: Self.Output) raises SchemaIssue -> JsonValue:
        return self.representation.finish_record(output^)


@fieldwise_init
struct RecordState[B: RecordBacking](Movable, UnsafeAuditedCapture):
    var backing: Self.B
    var input: Optional[Self.B.Input]
    var output: Optional[Self.B.Output]
    var writer: Optional[JsonWriter]
    var builders: RecordBuilderStack
    var context: Optional[ParseContext]
    var policy: ParsePolicy
    var budget: Budget
    var resources: RecordResources
    var diagnostics: RecordDiagnostics

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.B]()
        require_owned_capture[Self.B.Input]()
        require_owned_capture[Self.B.Output]()

    def begin_pair(self) raises SchemaIssue -> Tuple[Bool, Int]:
        if self.policy.errors.accumulate:
            self.budget.available()
        return not self.policy.errors.accumulate, self.budget.used()

    def account(
        mut self, before: Int, var issue: SchemaIssue, more: Bool
    ) raises SchemaIssue -> SchemaIssue:
        if root_resource(issue):
            raise issue^
        var scan = self.resources.scan_issue(issue)
        if scan.resource:
            raise issue^
        self.budget.record(before, scan.count)
        if more:
            self.budget.available()
        return issue^

    def combine[
        A: Movable & Deinitable, Z: Movable & Deinitable
    ](
        mut self,
        first_mode: Bool,
        before: Int,
        before_rest: Int,
        var first: Outcome[A, SchemaIssue],
        var second: Outcome[Z, SchemaIssue],
    ) raises SchemaIssue -> Outcome[Tuple[A, Z], SchemaIssue]:
        var a: Optional[A] = None
        var b: Optional[Z] = None
        var left: Optional[SchemaIssue] = None
        var right: Optional[SchemaIssue] = None
        try:
            a = first^.take()
        except issue:
            left = issue^
        if first_mode and left:
            return Outcome[Tuple[A, Z], SchemaIssue].failure(left.take())
        try:
            b = second^.take()
        except issue:
            if first_mode:
                right = issue^
            else:
                right = self.account(before_rest, issue^, False)
        var combined: SchemaIssue
        if Bool(left) and Bool(right):
            var next = self.builders.pop()
            if not next:
                raise SchemaIssue.backing(MemoryError(MemoryError.NoSlot))
            var builder = next.take()
            try:
                builder.append(left.take())
                builder.append(right.take())
            except error:
                raise SchemaIssue.backing(error)
            combined = builder^.finish()
        elif left:
            combined = left.take()
        elif right:
            combined = right.take()
        else:
            return Outcome[Tuple[A, Z], SchemaIssue].success(
                (a.take(), b.take())
            )
        if not first_mode:
            self.budget.record(before, self.resources.count_issue(combined))
        return Outcome[Tuple[A, Z], SchemaIssue].failure(combined^)


@fieldwise_init
struct PreparedRecordOperationCapacity(ImplicitlyCopyable):
    var operations: Int
    var issue_builders: Int

    def demand_for[
        X: Movable & Deinitable, B: RecordBacking = JsonRecordBacking
    ](self) raises MemoryError -> Int:
        return self.demand[X, B]()

    def demand[
        X: Movable & Deinitable, B: RecordBacking = JsonRecordBacking
    ](self) raises MemoryError -> Int:
        if self.issue_builders < 0:
            raise MemoryError(MemoryError.InvalidRange)
        return _checked_add(
            OperationPool[RecordState[B]].storage_bytes(self.operations),
            _row_bytes[RecordIssueArray](self.operations, self.issue_builders),
        )


struct _RecordOperationRows[B: RecordBacking]:
    pass


struct _RecordBuilderRows[B: RecordBacking]:
    pass


@fieldwise_init
struct PreparedRecordOperationPool[
    X: Movable & Deinitable, B: RecordBacking = JsonRecordBacking
](Movable):
    var pool: OperationPool[RecordState[Self.B]]
    var builders: SlotPool[PreparedValues[RecordIssueArray]]

    @staticmethod
    def prepare(
        plan: MemoryPlan, capacity: PreparedRecordOperationCapacity
    ) raises MemoryError -> Self:
        _ = capacity.demand[Self.X, Self.B]()
        var region = plan.partition(
            Partition[_RecordOperationRows[Self.B]](
                capacity.operations, Self.pool_bytes()
            )
        )
        var builders = _prepare_rows[
            RecordIssueArray, _RecordBuilderRows[Self.B]
        ](plan, capacity.operations, capacity.issue_builders)
        return Self(
            OperationPool[RecordState[Self.B]].prepare(
                region^, capacity.operations
            ),
            builders^,
        )

    @staticmethod
    def pool_bytes() -> Int:
        from ..collections.operation import _OperationCell

        return size_of[_OperationCell[RecordState[Self.B]]]()

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.pool.try_clone(), self.builders.try_clone())

    def reserve_builders(
        self, count: Int, issues: PreparedJsonArrayPool[SchemaIssue]
    ) raises MemoryError -> RecordBuilderStack:
        var row = self.builders.try_checkout()
        while len(row.value()):
            var discarded = row.value().pop()
            _ = discarded^
        if count > row.value().capacity():
            raise MemoryError(MemoryError.NoSlot, count, row.value().capacity())
        for _ in range(count):
            var builder = issues.reserve_shared()
            if builder.capacity() < 2:
                raise MemoryError(MemoryError.NoSlot, 2, builder.capacity())
            row.value().append(RecordIssueArray.prepared(builder^))
        return RecordBuilderStack.prepared(row^)


struct PreparedGenericRecordResources[
    X: Movable & Deinitable, B: RecordBacking = JsonRecordBacking
](Movable):
    var operations: PreparedRecordOperationPool[Self.X, Self.B]
    var backing: Self.B
    var record: RecordResources

    def __init__(
        out self,
        var operations: PreparedRecordOperationPool[Self.X, Self.B],
        var backing: Self.B,
        var record: RecordResources,
    ):
        self.operations = operations^
        self.backing = backing^
        self.record = record^

    def __init__(
        out self,
        var operations: PreparedRecordOperationPool[Self.X, Self.B],
        var backing: Self.B,
        issues: PreparedIssueMemory,
        validation: PreparedJsonValidationPool,
        controls: PreparedMemory,
        policy: ParsePolicy,
    ) raises MemoryError:
        var record = RecordResources.prepared_diagnostics(
            issues, validation, controls, policy
        )
        self.operations = operations^
        self.backing = backing^
        self.record = record^

    def into_parts(
        deinit self,
    ) -> Tuple[
        PreparedRecordOperationPool[Self.X, Self.B], Self.B, RecordResources
    ]:
        return self.operations^, self.backing^, self.record^

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.operations.try_clone(),
            self.backing.try_clone(),
            self.record.try_clone(),
        )


comptime RecordHandle = OperationHandle
comptime PreparedEffectRecordResources = PreparedGenericRecordResources
