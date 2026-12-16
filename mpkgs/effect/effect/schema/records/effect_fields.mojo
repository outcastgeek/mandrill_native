"""Typed record child composition through the existing Effect graph kernels."""
from .effect_state import FieldRef, RecordState, RecordBacking, ErrorPolicy
from .pure import RecordName, RecordResources, RecordUnit, RecordGetter
from .field_policy import FieldPolicy
from ..prepared_codec import PreparedCodec
from ..collections.operation import OperationHandle
from ..context import ParseContext
from ..issue import SchemaIssue, SchemaIssueKind
from ..ast import SchemaProperty, SchemaAst
from ..json import PreparedJsonString, JsonValue
from ..owned_writer import JsonWriter
from ...core.computation import Effect, EffectConstruction, HasMemory, Exit
from ...core.outcome import Outcome, FailureReason
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...memory.storage import SharedSlot, MemoryError
from ...memory.buffer import PreparedValues as OwnedValues
from ..collections.object_representation import PreparedObjectNames
from ...encoding.bytes import SharedPreparedBytes
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from ...memory.admission import BoundedExit, BoundedFailureReason
from ..validation_pool import physical_cause


trait EffectRecordFields(Deinitable, Movable):
    comptime Encoded: Movable & Deinitable
    comptime Error: Movable & Deinitable
    comptime DecodeEnv: HasMemory
    comptime EncodeEnv: HasMemory
    comptime Values: Movable & Deinitable
    comptime PreparedValues: Movable & Deinitable

    def count(self) -> Int:
        ...

    @staticmethod
    def contains_static[name: StaticString]() -> Bool:
        ...

    def name_count(self, guaranteed: Bool) -> Int:
        ...

    def name_at(
        ref self, index: Int, guaranteed: Bool
    ) raises SchemaIssue -> Span[mut=False, UInt8, origin_of(self)]:
        ...

    def properties(
        self,
        mut properties: OwnedValues[SchemaProperty],
        resources: RecordResources,
    ) raises SchemaIssue:
        ...

    def has_validator(self) -> Bool:
        ...

    def has_default_validator(self) -> Bool:
        ...

    def has_writer(self) -> Bool:
        ...

    def prepare_values(
        self,
        var values: Self.Values,
        context: Optional[ParseContext],
        resources: RecordResources,
    ) raises SchemaIssue -> Self.PreparedValues:
        ...

    def decode[
        B: RecordBacking, P: ErrorPolicy
    ](
        self,
        descriptor: FieldRef[Self],
        handle: OperationHandle[RecordState[B]],
        errors: SharedSlot[P],
        construction: EffectConstruction[Self.Error, Self.DecodeEnv],
    ) -> Effect[Outcome[Self.Values, SchemaIssue], Self.Error, Self.DecodeEnv]:
        ...

    def encode[
        B: RecordBacking, P: ErrorPolicy
    ](
        self,
        descriptor: FieldRef[Self],
        var values: Self.PreparedValues,
        handle: OperationHandle[RecordState[B]],
        errors: SharedSlot[P],
        construction: EffectConstruction[Self.Error, Self.EncodeEnv],
    ) -> Effect[Outcome[RecordUnit, SchemaIssue], Self.Error, Self.EncodeEnv]:
        ...

    def validate[
        B: RecordBacking, P: ErrorPolicy
    ](
        self,
        descriptor: FieldRef[Self],
        var values: Self.PreparedValues,
        handle: OperationHandle[RecordState[B]],
        errors: SharedSlot[P],
        construction: EffectConstruction[Self.Error, Self.EncodeEnv],
    ) -> Effect[Outcome[Self.Values, SchemaIssue], Self.Error, Self.EncodeEnv]:
        ...

    def write[
        B: RecordBacking, P: ErrorPolicy
    ](
        self,
        descriptor: FieldRef[Self],
        var values: Self.PreparedValues,
        handle: OperationHandle[RecordState[B]],
        errors: SharedSlot[P],
        construction: EffectConstruction[Self.Error, Self.EncodeEnv],
    ) -> Effect[RecordUnit, Self.Error, Self.EncodeEnv]:
        ...

    def validate_borrowed[
        T: Movable & Deinitable, P: ErrorPolicy
    ](
        self,
        value: T,
        mut context: Optional[ParseContext],
        resources: RecordResources,
        errors: SharedSlot[P],
    ) raises Self.Error:
        ...


trait EffectRecordField(EffectRecordFields):
    comptime Child: PreparedCodec
    comptime Head: Movable & Deinitable
    comptime Tail: EffectRecordFields
    comptime required: Bool

    def field_name(ref self) -> ref[self] RecordName:
        ...

    def child_codec(ref self) -> ref[self] Self.Child:
        ...

    def tail(ref self) -> ref[self] Self.Tail:
        ...

    def missing[
        P: ErrorPolicy
    ](
        self,
        descriptor: FieldRef[Self],
        var context: Optional[ParseContext],
        errors: SharedSlot[P],
        construction: EffectConstruction[Self.Error, Self.DecodeEnv],
    ) -> Effect[Self.Head, Self.Error, Self.DecodeEnv]:
        ...


@fieldwise_init
struct _UnitResult[X: Movable & Deinitable](Movable):
    pass


def _unit_result[
    X: Movable & Deinitable, R: HasMemory
](capture: _UnitResult[X], mut environment: R) -> Outcome[
    Outcome[RecordUnit, SchemaIssue], X
]:
    return Outcome[Outcome[RecordUnit, SchemaIssue], X].success(
        Outcome[RecordUnit, SchemaIssue].success(RecordUnit())
    )


@fieldwise_init
struct PreparedEffectRecordNil[
    V: Movable & Deinitable, D: HasMemory, E: HasMemory, X: Movable & Deinitable
](EffectRecordFields):
    comptime Encoded = Self.V
    comptime Error = Self.X
    comptime DecodeEnv = Self.D
    comptime EncodeEnv = Self.E
    comptime Values = RecordUnit
    comptime PreparedValues = RecordUnit

    def count(self) -> Int:
        return 0

    @staticmethod
    def contains_static[name: StaticString]() -> Bool:
        return False

    def name_count(self, guaranteed: Bool) -> Int:
        return 0

    def name_at(
        ref self, index: Int, guaranteed: Bool
    ) raises SchemaIssue -> Span[mut=False, UInt8, origin_of(self)]:
        raise SchemaIssue(SchemaIssueKind.invalid_definition)

    def properties(
        self,
        mut properties: OwnedValues[SchemaProperty],
        resources: RecordResources,
    ) raises SchemaIssue:
        pass

    def has_validator(self) -> Bool:
        return True

    def has_default_validator(self) -> Bool:
        return True

    def has_writer(self) -> Bool:
        return True

    def prepare_values(
        self,
        var values: RecordUnit,
        context: Optional[ParseContext],
        resources: RecordResources,
    ) raises SchemaIssue -> RecordUnit:
        return values^

    def decode[
        B: RecordBacking, P: ErrorPolicy
    ](
        self,
        descriptor: FieldRef[Self],
        handle: OperationHandle[RecordState[B]],
        errors: SharedSlot[P],
        construction: EffectConstruction[Self.X, Self.D],
    ) -> Effect[Outcome[RecordUnit, SchemaIssue], Self.X, Self.D]:
        return Effect[
            Outcome[RecordUnit, SchemaIssue], Self.X, Self.D
        ]._leaf_with_storage[_UnitResult[Self.X], _unit_result[Self.X, Self.D]](
            construction, _UnitResult[Self.X]()
        )

    def encode[
        B: RecordBacking, P: ErrorPolicy
    ](
        self,
        descriptor: FieldRef[Self],
        var values: RecordUnit,
        handle: OperationHandle[RecordState[B]],
        errors: SharedSlot[P],
        construction: EffectConstruction[Self.X, Self.E],
    ) -> Effect[Outcome[RecordUnit, SchemaIssue], Self.X, Self.E]:
        return Effect[
            Outcome[RecordUnit, SchemaIssue], Self.X, Self.E
        ].from_result_once_with_storage(
            construction,
            Outcome[Outcome[RecordUnit, SchemaIssue], Self.X].success(
                Outcome[RecordUnit, SchemaIssue].success(values^)
            ),
        )

    def validate[
        B: RecordBacking, P: ErrorPolicy
    ](
        self,
        descriptor: FieldRef[Self],
        var values: RecordUnit,
        handle: OperationHandle[RecordState[B]],
        errors: SharedSlot[P],
        construction: EffectConstruction[Self.X, Self.E],
    ) -> Effect[Outcome[RecordUnit, SchemaIssue], Self.X, Self.E]:
        return self.encode(descriptor, values^, handle, errors, construction)

    def write[
        B: RecordBacking, P: ErrorPolicy
    ](
        self,
        descriptor: FieldRef[Self],
        var values: RecordUnit,
        handle: OperationHandle[RecordState[B]],
        errors: SharedSlot[P],
        construction: EffectConstruction[Self.X, Self.E],
    ) -> Effect[RecordUnit, Self.X, Self.E]:
        return Effect[RecordUnit, Self.X, Self.E].from_result_once_with_storage(
            construction, Outcome[RecordUnit, Self.X].success(values^)
        )

    def validate_borrowed[
        T: Movable & Deinitable, P: ErrorPolicy
    ](
        self,
        value: T,
        mut context: Optional[ParseContext],
        resources: RecordResources,
        errors: SharedSlot[P],
    ) raises Self.X:
        pass


@fieldwise_init
struct _DecodeStart[V: Movable & Deinitable](Movable):
    var first: Bool
    var before: Int
    var encoded: Optional[Self.V]
    var context: Optional[ParseContext]

    def into_parts(
        deinit self,
    ) -> Tuple[Bool, Int, Optional[Self.V], Optional[ParseContext]]:
        return self.first, self.before, self.encoded^, self.context^


@fieldwise_init
struct _First[A: Movable & Deinitable](Movable):
    var first: Bool
    var before: Int
    var result: Outcome[Self.A, SchemaIssue]

    def into_parts(
        deinit self,
    ) -> Tuple[Bool, Int, Outcome[Self.A, SchemaIssue]]:
        return self.first, self.before, self.result^


@fieldwise_init
struct _DecodeField[F: EffectRecordField, B: RecordBacking, P: ErrorPolicy](
    Movable, UnsafeAuditedCapture
):
    var field: FieldRef[Self.F]
    var handle: OperationHandle[RecordState[Self.B]]
    var errors: SharedSlot[Self.P]
    var construction: EffectConstruction[Self.F.Error, Self.F.DecodeEnv]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.F]()
        require_owned_capture[Self.B]()
        require_owned_capture[Self.P]()


@fieldwise_init
struct _CaptureChild[F: EffectRecordField, B: RecordBacking, P: ErrorPolicy](
    Movable, UnsafeAuditedCapture
):
    var field: FieldRef[Self.F]
    var handle: OperationHandle[RecordState[Self.B]]
    var errors: SharedSlot[Self.P]
    var first: Bool
    var before: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.F]()
        require_owned_capture[Self.B]()
        require_owned_capture[Self.P]()


def _begin_decode[
    F: EffectRecordField, B: RecordBacking, P: ErrorPolicy
](capture: _DecodeField[F, B, P], mut environment: F.DecodeEnv) -> Outcome[
    _DecodeStart[B.Encoded], F.Error
]:
    comptime assert B.Encoded == F.Encoded
    comptime assert P.Error == F.Error
    var first: Bool
    var before: Int
    try:
        var access = capture.handle.access()
        first, before = access.state.value().begin_pair()
    except issue:
        return Outcome[_DecodeStart[B.Encoded], F.Error].failure(
            rebind_var[F.Error](capture.errors.value().map(issue^))
        )
    try:
        var access = capture.handle.access()
        ref state = access.state.value()
        if not state.input:
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        var encoded = state.backing.take(
            state.input.value(), capture.field.value().field_name().bytes()
        )
        var context: Optional[ParseContext] = None
        if encoded or not F.required:
            if state.context:
                context = state.context.value().child(
                    state.diagnostics.field(
                        capture.field.value().field_name().bytes()
                    )
                )
        return Outcome[_DecodeStart[B.Encoded], F.Error].success(
            _DecodeStart[B.Encoded](first, before, encoded^, context^)
        )
    except issue:
        var physical = Bool(physical_cause(issue))
        try:
            var access = capture.handle.access()
            issue = access.state.value().diagnostics.prefix(
                issue^, capture.field.value().field_name().bytes()
            )
        except decoration:
            if not physical:
                issue = decoration^
        return Outcome[_DecodeStart[B.Encoded], F.Error].failure(
            rebind_var[F.Error](capture.errors.value().map(issue^))
        )


def _field_error[
    F: EffectRecordField, B: RecordBacking, P: ErrorPolicy
](capture: _CaptureChild[F, B, P], var error: F.Error) -> F.Error:
    comptime assert P.Error == F.Error
    var classified = capture.errors.value().classify(
        rebind_var[P.Error](error^)
    )
    var issue: SchemaIssue
    try:
        issue = classified^.take()
    except unrelated:
        return rebind_var[F.Error](unrelated^)
    var physical = Bool(physical_cause(issue))
    try:
        var access = capture.handle.access()
        var name = capture.field.value().field_name().bytes()
        if issue.kind == SchemaIssueKind.missing_field and not issue.detail:
            issue.detail = access.state.value().diagnostics.field(name)
        issue = access.state.value().diagnostics.prefix(issue^, name)
    except decoration:
        if not physical:
            issue = decoration^
    return rebind_var[F.Error](capture.errors.value().map(issue^))


def _capture_child[
    F: EffectRecordField,
    B: RecordBacking,
    P: ErrorPolicy,
    A: Movable & Deinitable,
](capture: _CaptureChild[F, B, P], var outcome: Exit[A, F.Error]) -> Exit[
    _First[A], F.Error
]:
    comptime assert P.Error == F.Error
    var value: A
    try:
        value = outcome^.take()
    except reason:
        if capture.first:
            return Exit[_First[A], F.Error].failure(reason^)
        var expected: F.Error
        try:
            expected = reason^.take_expected()
        except unchanged:
            return Exit[_First[A], F.Error].failure(unchanged^)
        var classified = capture.errors.value().classify(
            rebind_var[P.Error](expected^)
        )
        var issue: SchemaIssue
        try:
            issue = classified^.take()
        except unrelated:
            return Exit[_First[A], F.Error].failure(
                FailureReason[F.Error].expected(rebind_var[F.Error](unrelated^))
            )
        try:
            var access = capture.handle.access()
            issue = access.state.value().account(capture.before, issue^, True)
        except terminal:
            return Exit[_First[A], F.Error].failure(
                FailureReason[F.Error].expected(
                    rebind_var[F.Error](capture.errors.value().map(terminal^))
                )
            )
        return Exit[_First[A], F.Error].success(
            _First[A](
                capture.first,
                capture.before,
                Outcome[A, SchemaIssue].failure(issue^),
            )
        )
    return Exit[_First[A], F.Error].success(
        _First[A](
            capture.first,
            capture.before,
            Outcome[A, SchemaIssue].success(value^),
        )
    )


def _decode_child[
    F: EffectRecordField, B: RecordBacking, P: ErrorPolicy
](
    capture: _DecodeField[F, B, P],
    var selected: _DecodeStart[B.Encoded],
    mut environment: F.DecodeEnv,
) -> Effect[_First[F.Head], F.Error, F.DecodeEnv]:
    var selected_first, selected_before, selected_encoded, selected_context = (
        selected^.into_parts()
    )
    comptime assert B.Encoded == F.Encoded
    comptime assert F.Child.Encoded == B.Encoded
    comptime assert F.Child.Error == F.Error
    comptime assert F.Child.DecodeEnv == F.DecodeEnv
    comptime Result = Effect[_First[F.Head], F.Error, F.DecodeEnv]
    var child: Effect[F.Head, F.Error, F.DecodeEnv]
    try:
        var mapping = _CaptureChild[F, B, P](
            capture.field.try_clone(),
            capture.handle.try_clone(),
            capture.errors.try_clone(),
            selected_first,
            selected_before,
        )
        var collecting = _CaptureChild[F, B, P](
            capture.field.try_clone(),
            capture.handle.try_clone(),
            capture.errors.try_clone(),
            selected_first,
            selected_before,
        )
        if selected_encoded:
            child = rebind_var[Effect[F.Head, F.Error, F.DecodeEnv]](
                capture.field.value()
                .child_codec()
                .decode(
                    rebind_var[F.Child.Encoded](selected_encoded.take()),
                    selected_context^,
                    rebind[
                        EffectConstruction[F.Child.Error, F.Child.DecodeEnv]
                    ](capture.construction),
                )
            )
        else:
            child = capture.field.value().missing(
                capture.field,
                selected_context^,
                capture.errors,
                capture.construction,
            )
        var located = child^.map_error_with_storage[
            _CaptureChild[F, B, P], F.Error, _field_error[F, B, P]
        ](capture.construction, mapping^)
        return located^.fold_exit_with_storage[
            _CaptureChild[F, B, P],
            _First[F.Head],
            F.Error,
            _capture_child[F, B, P, F.Head],
        ](capture.construction, collecting^)
    except error:
        return Result.construction_refused(capture.construction, error^)


@fieldwise_init
struct RecordNames[F: EffectRecordFields, origin: ImmOrigin](
    PreparedObjectNames
):
    var fields: Pointer[Self.F, Self.origin]
    var guaranteed: Bool

    def count(self) -> Int:
        return self.fields[].name_count(self.guaranteed)

    def name(
        ref self, index: Int
    ) raises SchemaIssue -> Span[mut=False, UInt8, origin_of(self)]:
        var name = self.fields[].name_at(index, self.guaranteed)
        return Span(
            unsafe_ptr=Pointer[UInt8, origin_of(self)](
                unsafe_from_address=Int(name.unsafe_ptr())
            ),
            length=len(name),
        )


@fieldwise_init
struct _Combine[F: EffectRecordField, B: RecordBacking, P: ErrorPolicy](
    Movable, UnsafeAuditedCapture
):
    var first: _First[Self.F.Head]
    var second: Outcome[Self.F.Tail.Values, SchemaIssue]
    var before_rest: Int
    var handle: OperationHandle[RecordState[Self.B]]
    var errors: SharedSlot[Self.P]

    def into_parts(
        deinit self,
    ) -> Tuple[
        _First[Self.F.Head],
        Outcome[Self.F.Tail.Values, SchemaIssue],
        Int,
        OperationHandle[RecordState[Self.B]],
        SharedSlot[Self.P],
    ]:
        return (
            self.first^,
            self.second^,
            self.before_rest,
            self.handle^,
            self.errors^,
        )

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.F]()
        require_owned_capture[Self.B]()
        require_owned_capture[Self.P]()


def _combine[
    F: EffectRecordField, B: RecordBacking, P: ErrorPolicy
](var capture: _Combine[F, B, P], mut environment: F.DecodeEnv) -> BoundedExit[
    Outcome[F.Values, SchemaIssue], F.Error, 0
]:
    var first, second, before_rest, handle, errors = capture^.into_parts()
    var first_flag, first_before, first_result = first^.into_parts()
    comptime assert F.Values == Tuple[F.Head, F.Tail.Values]
    comptime assert P.Error == F.Error
    try:
        var access = handle.access()
        var result = access.state.value().combine(
            first_flag, first_before, before_rest, first_result^, second^
        )
        return BoundedExit[Outcome[F.Values, SchemaIssue], F.Error, 0].success(
            rebind_var[Outcome[F.Values, SchemaIssue]](result^)
        )
    except issue:
        return BoundedExit[Outcome[F.Values, SchemaIssue], F.Error, 0].failure(
            BoundedFailureReason[F.Error, 0].expected(
                rebind_var[F.Error](errors.value().map(issue^))
            )
        )


@fieldwise_init
struct _AfterRest[F: EffectRecordField, B: RecordBacking, P: ErrorPolicy](
    Movable, UnsafeAuditedCapture
):
    var gate: BlockingSpinLock
    var first: Optional[_First[Self.F.Head]]
    var before_rest: Int
    var handle: OperationHandle[RecordState[Self.B]]
    var errors: SharedSlot[Self.P]
    var construction: EffectConstruction[Self.F.Error, Self.F.DecodeEnv]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.F]()
        require_owned_capture[Self.B]()
        require_owned_capture[Self.P]()


def _after_rest[
    F: EffectRecordField, B: RecordBacking, P: ErrorPolicy
](
    capture: SharedSlot[_AfterRest[F, B, P]],
    var second: Outcome[F.Tail.Values, SchemaIssue],
    mut environment: F.DecodeEnv,
) -> Effect[Outcome[F.Values, SchemaIssue], F.Error, F.DecodeEnv]:
    comptime Result = Effect[
        Outcome[F.Values, SchemaIssue], F.Error, F.DecodeEnv
    ]
    var cell = capture._unsafe_mut_pointer()
    var first: Optional[_First[F.Head]] = None
    with BlockingScopedLock(cell[].gate):
        if cell[].first:
            first = cell[].first.take()
    if not first:
        comptime assert P.Error == F.Error
        return Result.from_exit_once_with_storage(
            cell[].construction,
            Exit[Outcome[F.Values, SchemaIssue], F.Error].failure(
                FailureReason[F.Error].expected(
                    rebind_var[F.Error](
                        cell[]
                        .errors.value()
                        .map(SchemaIssue(SchemaIssueKind.input_consumed))
                    )
                )
            ),
        )
    try:
        var work = _Combine[F, B, P](
            first.take(),
            second^,
            cell[].before_rest,
            cell[].handle.try_clone(),
            cell[].errors.try_clone(),
        )
        return Result.leaf_once_bounded_with_storage[
            _Combine[F, B, P], 0, _combine[F, B, P]
        ](cell[].construction, work^)
    except error:
        return Result.construction_refused(cell[].construction, error^)


def _decode_rest[
    F: EffectRecordField, B: RecordBacking, P: ErrorPolicy
](
    capture: _DecodeField[F, B, P],
    var first: _First[F.Head],
    mut environment: F.DecodeEnv,
) -> Effect[Outcome[F.Values, SchemaIssue], F.Error, F.DecodeEnv]:
    comptime assert F.Tail.DecodeEnv == F.DecodeEnv
    comptime assert F.Tail.Error == F.Error
    comptime Result = Effect[
        Outcome[F.Values, SchemaIssue], F.Error, F.DecodeEnv
    ]
    var before_rest: Int
    try:
        var access = capture.handle.access()
        before_rest = access.state.value().budget.used()
    except issue:
        comptime assert P.Error == F.Error
        return Result.from_exit_once_with_storage(
            capture.construction,
            Exit[Outcome[F.Values, SchemaIssue], F.Error].failure(
                FailureReason[F.Error].expected(
                    rebind_var[F.Error](capture.errors.value().map(issue^))
                )
            ),
        )
    try:
        var tail = capture.field.project(
            Pointer(to=capture.field.value().tail())
        )
        var after = capture.construction.capture(
            _AfterRest[F, B, P](
                BlockingSpinLock(),
                Optional(first^),
                before_rest,
                capture.handle.try_clone(),
                capture.errors.try_clone(),
                capture.construction.try_clone(),
            )
        )
        var program = rebind_var[
            Effect[Outcome[F.Tail.Values, SchemaIssue], F.Error, F.DecodeEnv]
        ](
            capture.field.value()
            .tail()
            .decode(
                tail,
                capture.handle,
                capture.errors,
                rebind[EffectConstruction[F.Tail.Error, F.Tail.DecodeEnv]](
                    capture.construction
                ),
            )
        )
        return program^.flat_map_with_storage[
            SharedSlot[_AfterRest[F, B, P]],
            Outcome[F.Values, SchemaIssue],
            _after_rest[F, B, P],
        ](capture.construction, after^)
    except error:
        return Result.construction_refused(capture.construction, error^)


@fieldwise_init
struct PreparedEffectRecordField[
    C: PreparedCodec,
    G: Movable & Deinitable,
    Rest: EffectRecordFields,
    Policy: FieldPolicy,
    static_name: StaticString = "",
](EffectRecordField, UnsafeAuditedCapture):
    comptime Child = Self.C
    comptime Head = Self.C.A
    comptime Tail = Self.Rest
    comptime Encoded = Self.C.Encoded
    comptime Error = Self.C.Error
    comptime DecodeEnv = Self.C.DecodeEnv
    comptime EncodeEnv = Self.C.EncodeEnv
    comptime Values = Tuple[Self.C.A, Self.Rest.Values]
    comptime PreparedValues = Tuple[
        Tuple[Self.C.A, Bool, Optional[ParseContext]], Self.Rest.PreparedValues
    ]
    comptime required = Self.Policy.required
    var name: RecordName
    var codec: Self.C
    var getter: Self.G
    var policy: Self.Policy
    var rest: Self.Rest

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.C]()
        require_owned_capture[Self.G]()
        require_owned_capture[Self.Policy]()
        require_owned_capture[Self.Rest]()

    def field_name(ref self) -> ref[self] RecordName:
        return self.name

    def child_codec(ref self) -> ref[self] Self.C:
        return self.codec

    def tail(ref self) -> ref[self] Self.Rest:
        return self.rest

    def count(self) -> Int:
        return 1 + self.rest.count()

    @staticmethod
    def contains_static[name: StaticString]() -> Bool:
        return (
            Self.static_name.byte_length() > 0 and Self.static_name == name
        ) or Self.Rest.contains_static[name]()

    def name_count(self, guaranteed: Bool) -> Int:
        return Int(
            not guaranteed or not Self.Policy.conditional
        ) + self.rest.name_count(guaranteed)

    def name_at(
        ref self, index: Int, guaranteed: Bool
    ) raises SchemaIssue -> Span[mut=False, UInt8, origin_of(self)]:
        var includes = not guaranteed or not Self.Policy.conditional
        if includes and index == 0:
            var name = self.name.bytes()
            return Span(
                unsafe_ptr=Pointer[UInt8, origin_of(self)](
                    unsafe_from_address=Int(name.unsafe_ptr())
                ),
                length=len(name),
            )
        var remaining = self.rest.name_at(index - Int(includes), guaranteed)
        return Span(
            unsafe_ptr=Pointer[UInt8, origin_of(self)](
                unsafe_from_address=Int(remaining.unsafe_ptr())
            ),
            length=len(remaining),
        )

    def properties(
        self,
        mut properties: OwnedValues[SchemaProperty],
        resources: RecordResources,
    ) raises SchemaIssue:
        comptime assert Self.Rest.Encoded == Self.Encoded
        comptime assert Self.Rest.Error == Self.Error
        comptime assert Self.Rest.DecodeEnv == Self.DecodeEnv
        comptime assert Self.Rest.EncodeEnv == Self.EncodeEnv
        comptime assert Self.Policy.A == Self.C.A
        comptime assert Self.Policy.Error == Self.Error
        comptime assert Self.Policy.Env == Self.DecodeEnv
        var text = self.name.bytes()
        var schema: SchemaAst
        var annotation: Optional[JsonValue]
        try:
            schema = self.codec.ast().try_clone()
            annotation = self.policy.annotation()
        except error:
            raise SchemaIssue.backing(error)
        var property = resources.property(
            text, schema^, Self.Policy.required, annotation^
        )
        try:
            properties.append(property^)
        except error:
            raise SchemaIssue.backing(error)
        self.rest.properties(properties, resources)

    def has_validator(self) -> Bool:
        return self.codec.has_validator() and self.rest.has_validator()

    def has_default_validator(self) -> Bool:
        comptime if conforms_to(Self.G, RecordGetter):
            return (
                self.codec.has_default_validator()
                and self.rest.has_default_validator()
            )
        else:
            return False

    def has_writer(self) -> Bool:
        return self.codec.has_writer() and self.rest.has_writer()

    def prepare_values(
        self,
        var values: Self.Values,
        context: Optional[ParseContext],
        resources: RecordResources,
    ) raises SchemaIssue -> Self.PreparedValues:
        comptime assert Self.Policy.A == Self.C.A
        var field, tail = values^
        var omitted = self.policy.omit(rebind[Self.Policy.A](field))
        var child: Optional[ParseContext] = None
        if not omitted and context:
            try:
                child = context.value().child(self.name.segment(resources))
            except issue:
                raise self.name.locate(issue^, resources)
        var rest = self.rest.prepare_values(tail^, context, resources)
        return ((field^, omitted, child^), rest^)

    def missing[
        P: ErrorPolicy
    ](
        self,
        descriptor: FieldRef[Self],
        var context: Optional[ParseContext],
        errors: SharedSlot[P],
        construction: EffectConstruction[Self.Error, Self.DecodeEnv],
    ) -> Effect[Self.Head, Self.Error, Self.DecodeEnv]:
        comptime assert Self.Policy.A == Self.Head
        comptime assert Self.Policy.Error == Self.Error
        comptime assert Self.Policy.Env == Self.DecodeEnv
        try:
            var policy = descriptor.project(Pointer(to=self.policy))
            return rebind_var[Effect[Self.Head, Self.Error, Self.DecodeEnv]](
                self.policy.missing(
                    policy,
                    self.codec,
                    context^,
                    errors,
                    rebind[
                        EffectConstruction[Self.Policy.Error, Self.Policy.Env]
                    ](construction),
                )
            )
        except error:
            return Effect[
                Self.Head, Self.Error, Self.DecodeEnv
            ].construction_refused(construction, error^)

    def decode[
        B: RecordBacking, P: ErrorPolicy
    ](
        self,
        descriptor: FieldRef[Self],
        handle: OperationHandle[RecordState[B]],
        errors: SharedSlot[P],
        construction: EffectConstruction[Self.Error, Self.DecodeEnv],
    ) -> Effect[Outcome[Self.Values, SchemaIssue], Self.Error, Self.DecodeEnv]:
        comptime Result = Effect[
            Outcome[Self.Values, SchemaIssue], Self.Error, Self.DecodeEnv
        ]
        try:
            var begin = _DecodeField[Self, B, P](
                descriptor.try_clone(),
                handle.try_clone(),
                errors.try_clone(),
                construction.try_clone(),
            )
            var child = _DecodeField[Self, B, P](
                descriptor.try_clone(),
                handle.try_clone(),
                errors.try_clone(),
                construction.try_clone(),
            )
            var rest = _DecodeField[Self, B, P](
                descriptor.try_clone(),
                handle.try_clone(),
                errors.try_clone(),
                construction.try_clone(),
            )
            var start = Effect[
                _DecodeStart[B.Encoded], Self.Error, Self.DecodeEnv
            ]._leaf_with_storage[
                _DecodeField[Self, B, P], _begin_decode[Self, B, P]
            ](
                construction, begin^
            )
            var field = start^.flat_map_with_storage[
                _DecodeField[Self, B, P],
                _First[Self.Head],
                _decode_child[Self, B, P],
            ](construction, child^)
            return field^.flat_map_with_storage[
                _DecodeField[Self, B, P],
                Outcome[Self.Values, SchemaIssue],
                _decode_rest[Self, B, P],
            ](construction, rest^)
        except error:
            return Result.construction_refused(construction, error^)

    def encode[
        B: RecordBacking, P: ErrorPolicy
    ](
        self,
        descriptor: FieldRef[Self],
        var values: Self.PreparedValues,
        handle: OperationHandle[RecordState[B]],
        errors: SharedSlot[P],
        construction: EffectConstruction[Self.Error, Self.EncodeEnv],
    ) -> Effect[Outcome[RecordUnit, SchemaIssue], Self.Error, Self.EncodeEnv]:
        from .effect_output import output_fields

        return output_fields[Self, B, P, 0](
            descriptor, values^, handle, errors, construction
        )

    def validate[
        B: RecordBacking, P: ErrorPolicy
    ](
        self,
        descriptor: FieldRef[Self],
        var values: Self.PreparedValues,
        handle: OperationHandle[RecordState[B]],
        errors: SharedSlot[P],
        construction: EffectConstruction[Self.Error, Self.EncodeEnv],
    ) -> Effect[Outcome[Self.Values, SchemaIssue], Self.Error, Self.EncodeEnv]:
        from .effect_output import output_fields

        return output_fields[Self, B, P, 1](
            descriptor, values^, handle, errors, construction
        )

    def write[
        B: RecordBacking, P: ErrorPolicy
    ](
        self,
        descriptor: FieldRef[Self],
        var values: Self.PreparedValues,
        handle: OperationHandle[RecordState[B]],
        errors: SharedSlot[P],
        construction: EffectConstruction[Self.Error, Self.EncodeEnv],
    ) -> Effect[RecordUnit, Self.Error, Self.EncodeEnv]:
        from .effect_output import output_fields

        return output_fields[Self, B, P, 2](
            descriptor, values^, handle, errors, construction
        )

    def validate_borrowed[
        T: Movable & Deinitable, P: ErrorPolicy
    ](
        self,
        value: T,
        mut context: Optional[ParseContext],
        resources: RecordResources,
        errors: SharedSlot[P],
    ) raises Self.Error:
        comptime assert P.Error == Self.Error
        comptime if conforms_to(Self.G, RecordGetter):
            comptime assert Self.G.Record == T
            comptime assert Self.G.Field == Self.C.A
            comptime assert Self.Policy.A == Self.C.A
            var field = self.getter.get(
                Pointer(to=value).unsafe_bitcast[Self.G.Record]()
            )
            if not self.policy.omit(rebind[Self.Policy.A](field[])):
                var child: Optional[ParseContext] = None
                try:
                    if context:
                        child = context.value().child(
                            self.name.segment(resources)
                        )
                except issue:
                    var located: SchemaIssue
                    try:
                        located = self.name.locate(issue^, resources)
                    except decoration:
                        located = decoration^
                    raise rebind_var[Self.Error](errors.value().map(located^))
                try:
                    self.codec.validate_default_ref(
                        rebind[Self.C.A](field[]), child
                    )
                except error:
                    var classified = errors.value().classify(
                        rebind_var[P.Error](error^)
                    )
                    var issue: SchemaIssue
                    try:
                        issue = classified^.take()
                    except unrelated:
                        raise rebind_var[Self.Error](unrelated^)
                    try:
                        issue = self.name.locate(issue^, resources)
                    except decoration:
                        issue = decoration^
                    raise rebind_var[Self.Error](errors.value().map(issue^))
            comptime assert Self.Rest.Error == Self.Error
            try:
                self.rest.validate_borrowed(value, context, resources, errors)
            except error:
                raise rebind_var[Self.Error](error^)
        else:
            raise rebind_var[Self.Error](
                errors.value().map(
                    SchemaIssue(SchemaIssueKind.missing_validator)
                )
            )
