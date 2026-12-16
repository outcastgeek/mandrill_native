"""Record encode/validate/write stages over canonical admitted operation rows."""
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from std.collections.string import StringSpan
from .effect_fields import (
    EffectRecordField,
    _CaptureChild,
    _First,
    _field_error,
    _capture_child,
)
from .effect_state import FieldRef, RecordBacking, RecordState, ErrorPolicy
from .pure import RecordUnit
from ..context import ParseContext
from ..issue import SchemaIssue, SchemaIssueKind
from ..owned_writer import JsonWriter
from ..writer_state import WriterBoundary
from ..collections.operation import OperationHandle
from ...core.computation import Effect, EffectConstruction, HasMemory, Exit
from ...core.outcome import Outcome, FailureReason
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...memory.storage import MemoryError, SharedSlot
from ...memory.admission import BoundedExit, BoundedFailureReason


comptime OutputHead[
    F: EffectRecordField, direction: Int
] = F.Head if direction == 1 else RecordUnit
comptime OutputValue[
    F: EffectRecordField, direction: Int
] = F.Values if direction == 1 else RecordUnit


@fieldwise_init
struct _Plan[
    F: EffectRecordField, B: RecordBacking, P: ErrorPolicy, direction: Int
](Movable, UnsafeAuditedCapture):
    var field: FieldRef[Self.F]
    var handle: OperationHandle[RecordState[Self.B]]
    var errors: SharedSlot[Self.P]
    var construction: EffectConstruction[Self.F.Error, Self.F.EncodeEnv]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.F]()
        require_owned_capture[Self.B]()
        require_owned_capture[Self.P]()


@fieldwise_init
struct _Begin[
    F: EffectRecordField, B: RecordBacking, P: ErrorPolicy, direction: Int
](Movable, UnsafeAuditedCapture):
    var plan: _Plan[Self.F, Self.B, Self.P, Self.direction]
    var value: Self.F.Head
    var omitted: Bool
    var context: Optional[ParseContext]

    def into_parts(
        deinit self,
    ) -> Tuple[
        _Plan[Self.F, Self.B, Self.P, Self.direction],
        Self.F.Head,
        Bool,
        Optional[ParseContext],
    ]:
        return self.plan^, self.value^, self.omitted, self.context^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.F]()
        require_owned_capture[Self.F.Head]()
        require_owned_capture[Self.B]()
        require_owned_capture[Self.P]()


@fieldwise_init
struct _Start[V: Movable & Deinitable](Movable):
    var value: Self.V
    var omitted: Bool
    var context: Optional[ParseContext]
    var writer: Optional[JsonWriter]
    var boundary: Optional[WriterBoundary]
    var first: Bool
    var before: Int

    def into_parts(
        deinit self,
    ) -> Tuple[
        Self.V,
        Bool,
        Optional[ParseContext],
        Optional[JsonWriter],
        Optional[WriterBoundary],
        Bool,
        Int,
    ]:
        return (
            self.value^,
            self.omitted,
            self.context^,
            self.writer^,
            self.boundary^,
            self.first,
            self.before,
        )


def _begin[
    F: EffectRecordField, B: RecordBacking, P: ErrorPolicy, direction: Int
](
    var capture: _Begin[F, B, P, direction], mut environment: F.EncodeEnv
) -> BoundedExit[_Start[F.Head], F.Error, 0]:
    comptime assert P.Error == F.Error
    comptime Result = BoundedExit[_Start[F.Head], F.Error, 0]
    var plan, value, omitted, context = capture^.into_parts()
    try:
        var access = plan.handle.access()
        ref state = access.state.value()
        var first = True
        var before = state.budget.used()
        comptime if direction != 2:
            first, before = state.begin_pair()
        var writer: Optional[JsonWriter] = None
        var boundary: Optional[WriterBoundary] = None
        if not omitted:
            comptime if direction == 0:
                if not state.output:
                    raise SchemaIssue(SchemaIssueKind.invalid_definition)
                state.backing.preflight(
                    state.output.value(),
                    plan.field.value().field_name().bytes(),
                )
            elif direction == 2:
                if not state.writer:
                    raise SchemaIssue(SchemaIssueKind.invalid_definition)
                writer = state.writer.take()
                var name = plan.field.value().field_name().bytes()
                writer.value().property(StringSpan(unsafe_from_utf8=name))
                boundary = writer.value().boundary()
        return Result.success(
            _Start[F.Head](
                value^, omitted, context^, writer^, boundary^, first, before
            )
        )
    except issue:
        try:
            var access = plan.handle.access()
            issue = access.state.value().diagnostics.prefix(
                issue^, plan.field.value().field_name().bytes()
            )
        except decoration:
            issue = decoration^
        return Result.failure(
            BoundedFailureReason[F.Error, 0].expected(
                rebind_var[F.Error](plan.errors.value().map(issue^))
            )
        )


@fieldwise_init
struct _Place[
    F: EffectRecordField, B: RecordBacking, P: ErrorPolicy, direction: Int
](Movable, UnsafeAuditedCapture):
    var plan: _Plan[Self.F, Self.B, Self.P, Self.direction]
    var boundary: Optional[WriterBoundary]
    var gate: BlockingSpinLock

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.F]()
        require_owned_capture[Self.B]()
        require_owned_capture[Self.P]()


def _place[
    F: EffectRecordField, B: RecordBacking, P: ErrorPolicy
](
    capture: _Place[F, B, P, 0],
    var value: F.Child.Encoded,
    mut environment: F.EncodeEnv,
) -> Effect[RecordUnit, F.Error, F.EncodeEnv]:
    comptime assert F.Child.Encoded == B.Encoded
    comptime assert P.Error == F.Error
    try:
        var access = capture.plan.handle.access()
        ref state = access.state.value()
        if not state.output:
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        state.backing.push(
            state.output.value(),
            capture.plan.field.value().field_name().bytes(),
            rebind_var[B.Encoded](value^),
        )
        return Effect[
            RecordUnit, F.Error, F.EncodeEnv
        ].from_result_once_with_storage(
            capture.plan.construction,
            Outcome[RecordUnit, F.Error].success(RecordUnit()),
        )
    except issue:
        return Effect[
            RecordUnit, F.Error, F.EncodeEnv
        ].from_result_once_with_storage(
            capture.plan.construction,
            Outcome[RecordUnit, F.Error].failure(
                rebind_var[F.Error](capture.plan.errors.value().map(issue^))
            ),
        )


def _place_writer[
    F: EffectRecordField, B: RecordBacking, P: ErrorPolicy
](
    capture: SharedSlot[_Place[F, B, P, 2]],
    var writer: JsonWriter,
    mut environment: F.EncodeEnv,
) -> Effect[RecordUnit, F.Error, F.EncodeEnv]:
    comptime assert P.Error == F.Error
    var cell = capture._unsafe_mut_pointer()
    try:
        var boundary: Optional[WriterBoundary] = None
        with BlockingScopedLock(cell[].gate):
            if cell[].boundary:
                boundary = cell[].boundary.take()
        if not boundary:
            raise SchemaIssue(SchemaIssueKind.input_consumed)
        writer.complete_value(boundary.take())
        var access = cell[].plan.handle.access()
        if access.state.value().writer:
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        access.state.value().writer = writer^
        return Effect[
            RecordUnit, F.Error, F.EncodeEnv
        ].from_result_once_with_storage(
            cell[].plan.construction,
            Outcome[RecordUnit, F.Error].success(RecordUnit()),
        )
    except issue:
        writer.poison()
        return Effect[
            RecordUnit, F.Error, F.EncodeEnv
        ].from_result_once_with_storage(
            cell[].plan.construction,
            Outcome[RecordUnit, F.Error].failure(
                rebind_var[F.Error](cell[].plan.errors.value().map(issue^))
            ),
        )


def _child[
    F: EffectRecordField, B: RecordBacking, P: ErrorPolicy, direction: Int
](
    capture: _Plan[F, B, P, direction],
    var start: _Start[F.Head],
    mut environment: F.EncodeEnv,
) -> Effect[_First[OutputHead[F, direction]], F.Error, F.EncodeEnv]:
    comptime assert F.Child.A == F.Head
    comptime assert F.Child.Error == F.Error
    comptime assert F.Child.EncodeEnv == F.EncodeEnv
    comptime Result = Effect[
        _First[OutputHead[F, direction]], F.Error, F.EncodeEnv
    ]
    var value, omitted, context, writer, boundary, first, before = (
        start^.into_parts()
    )
    if omitted:
        comptime if direction == 1:
            var result = Outcome[_First[F.Head], F.Error].success(
                _First[F.Head](
                    first, before, Outcome[F.Head, SchemaIssue].success(value^)
                )
            )
            return Result.from_result_once_with_storage(
                capture.construction,
                rebind_var[Outcome[_First[OutputHead[F, direction]], F.Error]](
                    result^
                ),
            )
        else:
            _ = value^
            var result = Outcome[_First[RecordUnit], F.Error].success(
                _First[RecordUnit](
                    first,
                    before,
                    Outcome[RecordUnit, SchemaIssue].success(RecordUnit()),
                )
            )
            return Result.from_result_once_with_storage(
                capture.construction,
                rebind_var[Outcome[_First[OutputHead[F, direction]], F.Error]](
                    result^
                ),
            )
    try:
        var mapping = _CaptureChild[F, B, P](
            capture.field.try_clone(),
            capture.handle.try_clone(),
            capture.errors.try_clone(),
            first,
            before,
        )
        var collecting = _CaptureChild[F, B, P](
            capture.field.try_clone(),
            capture.handle.try_clone(),
            capture.errors.try_clone(),
            first,
            before,
        )
        var child: Effect[OutputHead[F, direction], F.Error, F.EncodeEnv]
        comptime if direction == 0:
            var place = _Place[F, B, P, 0](
                _Plan[F, B, P, 0](
                    capture.field.try_clone(),
                    capture.handle.try_clone(),
                    capture.errors.try_clone(),
                    capture.construction.try_clone(),
                ),
                None,
                BlockingSpinLock(),
            )
            var encoded = (
                capture.field.value()
                .child_codec()
                .encode(
                    rebind_var[F.Child.A](value^),
                    context^,
                    rebind[
                        EffectConstruction[F.Child.Error, F.Child.EncodeEnv]
                    ](capture.construction),
                )
            )
            var normalized = rebind_var[
                Effect[F.Child.Encoded, F.Error, F.EncodeEnv]
            ](encoded^)
            child = rebind_var[type_of(child)](
                normalized
                ^.flat_map_with_storage[
                    _Place[F, B, P, 0], RecordUnit, _place[F, B, P]
                ](capture.construction, place^)
            )
        elif direction == 1:
            child = rebind_var[type_of(child)](
                capture.field.value()
                .child_codec()
                .validate(
                    rebind_var[F.Child.A](value^),
                    context^,
                    rebind[
                        EffectConstruction[F.Child.Error, F.Child.EncodeEnv]
                    ](capture.construction),
                )
            )
        else:
            var place = capture.construction.capture(
                _Place[F, B, P, 2](
                    _Plan[F, B, P, 2](
                        capture.field.try_clone(),
                        capture.handle.try_clone(),
                        capture.errors.try_clone(),
                        capture.construction.try_clone(),
                    ),
                    boundary^,
                    BlockingSpinLock(),
                )
            )
            var written = (
                capture.field.value()
                .child_codec()
                .write(
                    rebind_var[F.Child.A](value^),
                    writer.take(),
                    rebind[
                        EffectConstruction[F.Child.Error, F.Child.EncodeEnv]
                    ](capture.construction),
                )
            )
            var normalized = rebind_var[
                Effect[JsonWriter, F.Error, F.EncodeEnv]
            ](written^)
            child = rebind_var[type_of(child)](
                normalized
                ^.flat_map_with_storage[
                    SharedSlot[_Place[F, B, P, 2]],
                    RecordUnit,
                    _place_writer[F, B, P],
                ](capture.construction, place^)
            )
        var located = child^.map_error_with_storage[
            _CaptureChild[F, B, P], F.Error, _field_error[F, B, P]
        ](capture.construction, mapping^)
        return located^.fold_exit_with_storage[
            _CaptureChild[F, B, P],
            _First[OutputHead[F, direction]],
            F.Error,
            _capture_child[F, B, P, OutputHead[F, direction]],
        ](capture.construction, collecting^)
    except error:
        return Result.construction_refused(capture.construction, error^)


comptime DirectionResult[
    F: EffectRecordField, direction: Int
] = RecordUnit if direction == 2 else Outcome[
    OutputValue[F, direction], SchemaIssue
]
comptime TailValue[
    F: EffectRecordField, direction: Int
] = F.Tail.Values if direction == 1 else RecordUnit


@fieldwise_init
struct _Tail[
    F: EffectRecordField, B: RecordBacking, P: ErrorPolicy, direction: Int
](Movable, UnsafeAuditedCapture):
    var gate: BlockingSpinLock
    var values: Optional[Self.F.Tail.PreparedValues]
    var plan: _Plan[Self.F, Self.B, Self.P, Self.direction]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.F]()
        require_owned_capture[Self.F.Tail.PreparedValues]()
        require_owned_capture[Self.B]()
        require_owned_capture[Self.P]()


@fieldwise_init
struct _After[
    F: EffectRecordField, B: RecordBacking, P: ErrorPolicy, direction: Int
](Movable, UnsafeAuditedCapture):
    var gate: BlockingSpinLock
    var first: Optional[_First[OutputHead[Self.F, Self.direction]]]
    var before_rest: Int
    var plan: _Plan[Self.F, Self.B, Self.P, Self.direction]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.F]()
        require_owned_capture[OutputHead[Self.F, Self.direction]]()
        require_owned_capture[Self.B]()
        require_owned_capture[Self.P]()


@fieldwise_init
struct _CombineOutput[
    F: EffectRecordField, B: RecordBacking, P: ErrorPolicy, direction: Int
](Movable, UnsafeAuditedCapture):
    var first: _First[OutputHead[Self.F, Self.direction]]
    var second: Outcome[TailValue[Self.F, Self.direction], SchemaIssue]
    var before_rest: Int
    var plan: _Plan[Self.F, Self.B, Self.P, Self.direction]

    def into_parts(
        deinit self,
    ) -> Tuple[
        _First[OutputHead[Self.F, Self.direction]],
        Outcome[TailValue[Self.F, Self.direction], SchemaIssue],
        Int,
        _Plan[Self.F, Self.B, Self.P, Self.direction],
    ]:
        return self.first^, self.second^, self.before_rest, self.plan^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.F]()
        require_owned_capture[OutputHead[Self.F, Self.direction]]()
        require_owned_capture[TailValue[Self.F, Self.direction]]()
        require_owned_capture[Self.B]()
        require_owned_capture[Self.P]()


def _combine_output[
    F: EffectRecordField, B: RecordBacking, P: ErrorPolicy, direction: Int
](
    var capture: _CombineOutput[F, B, P, direction],
    mut environment: F.EncodeEnv,
) -> BoundedExit[Outcome[OutputValue[F, direction], SchemaIssue], F.Error, 0]:
    comptime assert P.Error == F.Error
    comptime Result = BoundedExit[
        Outcome[OutputValue[F, direction], SchemaIssue], F.Error, 0
    ]
    var first, second, before_rest, plan = capture^.into_parts()
    var first_mode, before, result = first^.into_parts()
    try:
        var access = plan.handle.access()
        var combined = access.state.value().combine(
            first_mode, before, before_rest, result^, second^
        )
        comptime if direction == 1:
            comptime assert F.Values == Tuple[F.Head, F.Tail.Values]
            return Result.success(
                rebind_var[Outcome[OutputValue[F, direction], SchemaIssue]](
                    combined^
                )
            )
        else:
            try:
                var values = combined^.take()
                _ = values^
                return Result.success(
                    rebind_var[Outcome[OutputValue[F, direction], SchemaIssue]](
                        Outcome[RecordUnit, SchemaIssue].success(RecordUnit())
                    )
                )
            except issue:
                return Result.success(
                    rebind_var[Outcome[OutputValue[F, direction], SchemaIssue]](
                        Outcome[RecordUnit, SchemaIssue].failure(issue^)
                    )
                )
    except issue:
        return Result.failure(
            BoundedFailureReason[F.Error, 0].expected(
                rebind_var[F.Error](plan.errors.value().map(issue^))
            )
        )


def _after[
    F: EffectRecordField, B: RecordBacking, P: ErrorPolicy, direction: Int
](
    capture: SharedSlot[_After[F, B, P, direction]],
    var second: Outcome[TailValue[F, direction], SchemaIssue],
    mut environment: F.EncodeEnv,
) -> Effect[
    Outcome[OutputValue[F, direction], SchemaIssue], F.Error, F.EncodeEnv
]:
    comptime Result = Effect[
        Outcome[OutputValue[F, direction], SchemaIssue], F.Error, F.EncodeEnv
    ]
    comptime assert P.Error == F.Error
    var pointer = capture._unsafe_mut_pointer()
    var first: Optional[_First[OutputHead[F, direction]]] = None
    with BlockingScopedLock(pointer[].gate):
        if pointer[].first:
            first = pointer[].first.take()
    if not first:
        return Result.from_result_once_with_storage(
            pointer[].plan.construction,
            Outcome[
                Outcome[OutputValue[F, direction], SchemaIssue], F.Error
            ].failure(
                rebind_var[F.Error](
                    pointer[]
                    .plan.errors.value()
                    .map(SchemaIssue(SchemaIssueKind.input_consumed))
                )
            ),
        )
    try:
        var plan = _Plan[F, B, P, direction](
            pointer[].plan.field.try_clone(),
            pointer[].plan.handle.try_clone(),
            pointer[].plan.errors.try_clone(),
            pointer[].plan.construction.try_clone(),
        )
        var work = _CombineOutput[F, B, P, direction](
            first.take(), second^, pointer[].before_rest, plan^
        )
        return Result.leaf_once_bounded_with_storage[
            _CombineOutput[F, B, P, direction],
            0,
            _combine_output[F, B, P, direction],
        ](pointer[].plan.construction, work^)
    except error:
        return Result.construction_refused(pointer[].plan.construction, error^)


def _rest[
    F: EffectRecordField, B: RecordBacking, P: ErrorPolicy, direction: Int
](
    capture: SharedSlot[_Tail[F, B, P, direction]],
    var first: _First[OutputHead[F, direction]],
    mut environment: F.EncodeEnv,
) -> Effect[DirectionResult[F, direction], F.Error, F.EncodeEnv]:
    comptime assert F.Tail.Error == F.Error
    comptime assert F.Tail.EncodeEnv == F.EncodeEnv
    comptime assert P.Error == F.Error
    comptime Result = Effect[
        DirectionResult[F, direction], F.Error, F.EncodeEnv
    ]
    var pointer = capture._unsafe_mut_pointer()
    var values: Optional[F.Tail.PreparedValues] = None
    with BlockingScopedLock(pointer[].gate):
        if pointer[].values:
            values = pointer[].values.take()
    if not values:
        return Result.from_result_once_with_storage(
            pointer[].plan.construction,
            Outcome[DirectionResult[F, direction], F.Error].failure(
                rebind_var[F.Error](
                    pointer[]
                    .plan.errors.value()
                    .map(SchemaIssue(SchemaIssueKind.input_consumed))
                )
            ),
        )
    try:
        var descriptor = pointer[].plan.field.project(
            Pointer(to=pointer[].plan.field.value().tail())
        )
        comptime if direction == 2:
            var _, _, result = first^.into_parts()
            try:
                _ = result^.take()
            except issue:
                return Result.from_result_once_with_storage(
                    pointer[].plan.construction,
                    rebind_var[Outcome[DirectionResult[F, direction], F.Error]](
                        Outcome[RecordUnit, F.Error].failure(
                            rebind_var[F.Error](
                                pointer[].plan.errors.value().map(issue^)
                            )
                        )
                    ),
                )
            return rebind_var[Result](
                pointer[]
                .plan.field.value()
                .tail()
                .write(
                    descriptor,
                    values.take(),
                    pointer[].plan.handle,
                    pointer[].plan.errors,
                    rebind[EffectConstruction[F.Tail.Error, F.Tail.EncodeEnv]](
                        pointer[].plan.construction
                    ),
                )
            )
        else:
            var before_rest: Int
            try:
                var access = pointer[].plan.handle.access()
                before_rest = access.state.value().budget.used()
            except issue:
                return Result.from_result_once_with_storage(
                    pointer[].plan.construction,
                    Outcome[DirectionResult[F, direction], F.Error].failure(
                        rebind_var[F.Error](
                            pointer[].plan.errors.value().map(issue^)
                        )
                    ),
                )
            var plan = _Plan[F, B, P, direction](
                pointer[].plan.field.try_clone(),
                pointer[].plan.handle.try_clone(),
                pointer[].plan.errors.try_clone(),
                pointer[].plan.construction.try_clone(),
            )
            var after = pointer[].plan.construction.capture(
                _After[F, B, P, direction](
                    BlockingSpinLock(), Optional(first^), before_rest, plan^
                )
            )
            var program: Effect[
                Outcome[TailValue[F, direction], SchemaIssue],
                F.Error,
                F.EncodeEnv,
            ]
            comptime if direction == 0:
                program = rebind_var[type_of(program)](
                    pointer[]
                    .plan.field.value()
                    .tail()
                    .encode(
                        descriptor,
                        values.take(),
                        pointer[].plan.handle,
                        pointer[].plan.errors,
                        rebind[
                            EffectConstruction[F.Tail.Error, F.Tail.EncodeEnv]
                        ](pointer[].plan.construction),
                    )
                )
            else:
                program = rebind_var[type_of(program)](
                    pointer[]
                    .plan.field.value()
                    .tail()
                    .validate(
                        descriptor,
                        values.take(),
                        pointer[].plan.handle,
                        pointer[].plan.errors,
                        rebind[
                            EffectConstruction[F.Tail.Error, F.Tail.EncodeEnv]
                        ](pointer[].plan.construction),
                    )
                )
            return rebind_var[Result](
                program
                ^.flat_map_with_storage[
                    SharedSlot[_After[F, B, P, direction]],
                    Outcome[OutputValue[F, direction], SchemaIssue],
                    _after[F, B, P, direction],
                ](pointer[].plan.construction, after^)
            )
    except error:
        return Result.construction_refused(pointer[].plan.construction, error^)


def output_fields[
    F: EffectRecordField, B: RecordBacking, P: ErrorPolicy, direction: Int
](
    descriptor: FieldRef[F],
    var values: F.PreparedValues,
    handle: OperationHandle[RecordState[B]],
    errors: SharedSlot[P],
    construction: EffectConstruction[F.Error, F.EncodeEnv],
) -> Effect[DirectionResult[F, direction], F.Error, F.EncodeEnv]:
    comptime assert (
        F.PreparedValues
        == Tuple[
            Tuple[F.Head, Bool, Optional[ParseContext]], F.Tail.PreparedValues
        ]
    )
    comptime Result = Effect[
        DirectionResult[F, direction], F.Error, F.EncodeEnv
    ]
    var prepared = rebind_var[
        Tuple[
            Tuple[F.Head, Bool, Optional[ParseContext]], F.Tail.PreparedValues
        ]
    ](values^)
    var head, tail = prepared^
    var value, omitted, context = head^
    try:
        var beginning = _Plan[F, B, P, direction](
            descriptor.try_clone(),
            handle.try_clone(),
            errors.try_clone(),
            construction.try_clone(),
        )
        var running = _Plan[F, B, P, direction](
            descriptor.try_clone(),
            handle.try_clone(),
            errors.try_clone(),
            construction.try_clone(),
        )
        var remaining = _Plan[F, B, P, direction](
            descriptor.try_clone(),
            handle.try_clone(),
            errors.try_clone(),
            construction.try_clone(),
        )
        var next = construction.capture(
            _Tail[F, B, P, direction](
                BlockingSpinLock(), Optional(tail^), remaining^
            )
        )
        var ready = Effect[
            _Start[F.Head], F.Error, F.EncodeEnv
        ].leaf_once_bounded_with_storage[
            _Begin[F, B, P, direction], 0, _begin[F, B, P, direction]
        ](
            construction,
            _Begin[F, B, P, direction](beginning^, value^, omitted, context^),
        )
        var child = ready^.flat_map_with_storage[
            _Plan[F, B, P, direction],
            _First[OutputHead[F, direction]],
            _child[F, B, P, direction],
        ](construction, running^)
        return child^.flat_map_with_storage[
            SharedSlot[_Tail[F, B, P, direction]],
            DirectionResult[F, direction],
            _rest[F, B, P, direction],
        ](construction, next^)
    except error:
        return Result.construction_refused(construction, error^)
