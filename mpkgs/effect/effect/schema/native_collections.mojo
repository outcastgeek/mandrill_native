"""Ordinary native array/map effects on the canonical owned Effect graph."""
from .effect import ContextualCodec, RawCodec
from .ast import HasSchemaAst, SchemaAst, SchemaShape
from .native import (
    OrdinaryRepresentation,
    OrdinarySequenceRepresentation,
    OrdinaryObjectRepresentation,
)
from .records.owned_object import OwnedObjectValue
from .strings import SchemaString
from .json import JsonValue
from .context import ParseContext, ParsePolicy, SchemaErrorMode
from .issue import SchemaIssue, SchemaIssueKind, SchemaResource, IssueSegment
from .owned_writer import JsonWriter, WriterBoundary
from .validation_pool import scan_issue_owned
from .validation import check_prepared_json
from .variants.budget import Budget, root_resource
from .collections.operation import OperationHandle
from .collections.element import CollectionElement, SchemaElement
from ..memory.storage import (
    PreparedMemory,
    MemoryError,
    SharedSlot,
    _checked_add,
)
from ..memory.buffer import PreparedValues
from ..core.computation import Effect, EffectConstruction, HasMemory, Exit
from ..core.outcome import FailureReason
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from std.builtin.rebind import rebind_var


trait _Family(Movable):
    comptime object: Bool
    comptime Rows[T: Movable & Deinitable]: Movable & Deinitable & Sized

    @staticmethod
    def make[
        T: Movable & Deinitable
    ](memory: PreparedMemory, count: Int) raises MemoryError -> Self.Rows[T]:
        ...

    @staticmethod
    def read[
        R: OrdinaryRepresentation
    ](
        representation: R, var input: R.Encoded, policy: ParsePolicy
    ) raises SchemaIssue -> Self.Rows[R.Encoded]:
        ...

    @staticmethod
    def write[
        R: OrdinaryRepresentation
    ](
        representation: R, var rows: Self.Rows[R.Encoded], policy: ParsePolicy
    ) raises SchemaIssue -> R.Encoded:
        ...

    @staticmethod
    def take[
        T: Movable & Deinitable
    ](mut rows: Self.Rows[T]) raises SchemaIssue -> Tuple[
        Optional[SchemaString], T
    ]:
        ...

    @staticmethod
    def push[
        T: Movable & Deinitable
    ](
        mut rows: Self.Rows[T], var name: Optional[SchemaString], var value: T
    ) raises SchemaIssue:
        ...


@fieldwise_init
struct _Sequence(_Family):
    comptime object = False
    comptime Rows[T: Movable & Deinitable] = PreparedValues[T]

    @staticmethod
    def make[
        T: Movable & Deinitable
    ](memory: PreparedMemory, count: Int) raises MemoryError -> Self.Rows[T]:
        return PreparedValues[T](memory, count)

    @staticmethod
    def read[
        R: OrdinaryRepresentation
    ](
        representation: R, var input: R.Encoded, policy: ParsePolicy
    ) raises SchemaIssue -> Self.Rows[R.Encoded]:
        comptime if conforms_to(R, OrdinarySequenceRepresentation):
            return representation.read_sequence(input^, policy)
        else:
            comptime assert (
                False
            ), "native array requires ordinary sequence representation"

    @staticmethod
    def write[
        R: OrdinaryRepresentation
    ](
        representation: R, var rows: Self.Rows[R.Encoded], policy: ParsePolicy
    ) raises SchemaIssue -> R.Encoded:
        comptime if conforms_to(R, OrdinarySequenceRepresentation):
            return representation.write_sequence(rows^, policy)
        else:
            comptime assert (
                False
            ), "native array requires ordinary sequence representation"

    @staticmethod
    def take[
        T: Movable & Deinitable
    ](mut rows: Self.Rows[T]) raises SchemaIssue -> Tuple[
        Optional[SchemaString], T
    ]:
        var first = rows.pop_front()
        if not first:
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        return (None, first.take())

    @staticmethod
    def push[
        T: Movable & Deinitable
    ](
        mut rows: Self.Rows[T], var name: Optional[SchemaString], var value: T
    ) raises SchemaIssue:
        try:
            rows.append(value^)
        except error:
            raise SchemaIssue.backing(error)


@fieldwise_init
struct _Object(_Family):
    comptime object = True
    comptime Rows[T: Movable & Deinitable] = OwnedObjectValue[T]

    @staticmethod
    def make[
        T: Movable & Deinitable
    ](memory: PreparedMemory, count: Int) raises MemoryError -> Self.Rows[T]:
        return OwnedObjectValue[T].reserve(memory, count)

    @staticmethod
    def read[
        R: OrdinaryRepresentation
    ](
        representation: R, var input: R.Encoded, policy: ParsePolicy
    ) raises SchemaIssue -> Self.Rows[R.Encoded]:
        comptime if conforms_to(R, OrdinaryObjectRepresentation):
            return representation.read_object(input^, policy)
        else:
            comptime assert (
                False
            ), "native map requires ordinary object representation"

    @staticmethod
    def write[
        R: OrdinaryRepresentation
    ](
        representation: R, var rows: Self.Rows[R.Encoded], policy: ParsePolicy
    ) raises SchemaIssue -> R.Encoded:
        comptime if conforms_to(R, OrdinaryObjectRepresentation):
            return representation.write_object(rows^, policy)
        else:
            comptime assert (
                False
            ), "native map requires ordinary object representation"

    @staticmethod
    def take[
        T: Movable & Deinitable
    ](mut rows: Self.Rows[T]) raises SchemaIssue -> Tuple[
        Optional[SchemaString], T
    ]:
        var first = rows.take_next()
        if not first:
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        var entry = first.take()
        var name, value = entry^.into_parts()
        return (name^, value^)

    @staticmethod
    def push[
        T: Movable & Deinitable
    ](
        mut rows: Self.Rows[T], var name: Optional[SchemaString], var value: T
    ) raises SchemaIssue:
        if not name:
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        rows.push(name.take(), value^)


def _memory(error: MemoryError) -> SchemaIssue:
    return SchemaIssue.backing(error)


struct _State[
    A: Movable & Deinitable, Encoded: Movable & Deinitable, F: _Family
](Movable, UnsafeAuditedCapture):
    var input: Optional[Self.F.Rows[Self.Encoded]]
    var values: Optional[Self.F.Rows[Self.A]]
    var typed: Optional[Self.F.Rows[Self.A]]
    var encoded: Optional[Self.F.Rows[Self.Encoded]]
    var writer: Optional[JsonWriter]
    var boundary: Optional[WriterBoundary]
    var context: Optional[ParseContext]
    var memory: PreparedMemory
    var policy: ParsePolicy
    var budget: Budget
    var errors: PreparedValues[SchemaIssue]
    var stop: Optional[SchemaIssue]
    var initial: Int
    var before: Int
    var index: Int
    var count: Int
    var public_boundary: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.Encoded]()
        require_owned_capture[Self.F.Rows[Self.A]]()
        require_owned_capture[Self.F.Rows[Self.Encoded]]()
        require_owned_capture[SchemaString]()
        require_owned_capture[JsonWriter]()

    def __init__(
        out self,
        var input: Optional[Self.F.Rows[Self.Encoded]],
        var values: Optional[Self.F.Rows[Self.A]],
        var typed: Optional[Self.F.Rows[Self.A]],
        var encoded: Optional[Self.F.Rows[Self.Encoded]],
        var writer: Optional[JsonWriter],
        var boundary: Optional[WriterBoundary],
        var context: Optional[ParseContext],
        memory: PreparedMemory,
        policy: ParsePolicy,
        count: Int,
        public_boundary: Bool,
    ) raises SchemaIssue:
        self.budget = Budget.new(context, policy)
        self.initial = self.budget.used()
        try:
            self.memory = memory.try_clone()
            self.errors = PreparedValues[SchemaIssue](memory, 0)
        except error:
            raise SchemaIssue.backing(error)
        self.input = input^
        self.values = values^
        self.typed = typed^
        self.encoded = encoded^
        self.writer = writer^
        self.boundary = boundary^
        self.context = context^
        self.policy = policy
        self.stop = None
        self.before = 0
        self.index = 0
        self.count = count
        self.public_boundary = public_boundary

    def more(self) -> Bool:
        return not self.stop and self.index < self.count

    def begin_child(mut self) raises SchemaIssue:
        if self.policy.errors.accumulate:
            self.budget.available()
        self.before = self.budget.used()

    def record_failure(mut self, var issue: SchemaIssue) raises SchemaIssue:
        if not self.policy.errors.accumulate or root_resource(issue):
            self.stop = issue^
        else:
            var scan = scan_issue_owned(
                issue, self.memory, stop_on_resource=True
            )
            if scan.resource:
                self.stop = issue^
            else:
                self.budget.record(self.before, scan.count)
                try:
                    if len(self.errors) == self.errors.capacity():
                        var required = _checked_add(len(self.errors), 1)
                        var cap = self.errors.capacity()
                        var grown = required
                        if cap <= Int.max // 2:
                            grown = max(required, cap * 2)
                        try:
                            self.errors.reserve_capacity(self.memory, grown)
                        except error:
                            if grown > required:
                                self.errors.reserve_capacity(
                                    self.memory, required
                                )
                            else:
                                raise error^
                    self.errors.append(issue^)
                except error:
                    raise SchemaIssue.backing(error)
        self.index += 1

    def finish_errors(mut self) raises SchemaIssue:
        if self.stop:
            raise self.stop.take()
        if len(self.errors):
            var issue: SchemaIssue
            if len(self.errors) == 1:
                var first = self.errors.pop_front()
                issue = first.take()
            else:
                issue = SchemaIssue(SchemaIssueKind.multiple)
                var errors = self.errors^
                self.errors = PreparedValues[SchemaIssue]()
                issue.with_children(errors^)
            var scan = scan_issue_owned(
                issue, self.memory, stop_on_resource=True
            )
            self.budget.record(self.initial, scan.count)
            raise issue^


@fieldwise_init
struct _Data[C: CollectionElement, R: OrdinaryRepresentation, F: _Family](
    Movable, UnsafeAuditedCapture
):
    var codec: Self.C
    var representation: Self.R
    var policy: ParsePolicy
    var ast: SchemaAst

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.C]()
        require_owned_capture[Self.R]()


@fieldwise_init
struct _Run[
    C: CollectionElement,
    R: OrdinaryRepresentation,
    F: _Family,
    Env: HasMemory,
    O: Movable & Deinitable,
    direction: Int,
](Movable, UnsafeAuditedCapture):
    var owner: SharedSlot[_Data[Self.C, Self.R, Self.F]]
    var construction: EffectConstruction[Self.C.Error, Self.Env]

    @staticmethod
    @inline(.always)
    def audit_capture():
        _Data[Self.C, Self.R, Self.F].audit_capture()


@fieldwise_init
struct _Start[
    C: CollectionElement,
    R: OrdinaryRepresentation,
    F: _Family,
    Env: HasMemory,
    O: Movable & Deinitable,
    direction: Int,
](Movable, UnsafeAuditedCapture):
    var run: _Run[Self.C, Self.R, Self.F, Self.Env, Self.O, Self.direction]
    var input: Optional[Self.C.Encoded]
    var values: Optional[Self.F.Rows[Self.C.A]]
    var writer: Optional[JsonWriter]
    var context: Optional[ParseContext]

    @staticmethod
    @inline(.always)
    def audit_capture():
        _Data[Self.C, Self.R, Self.F].audit_capture()
        require_owned_capture[Self.C.A]()
        require_owned_capture[Self.C.Encoded]()


@fieldwise_init
struct _Child[C: CollectionElement, R: OrdinaryRepresentation, F: _Family](
    Movable, UnsafeAuditedCapture
):
    var owner: SharedSlot[_Data[Self.C, Self.R, Self.F]]
    var handle: Optional[
        OperationHandle[_State[Self.C.A, Self.C.Encoded, Self.F]]
    ]
    var name: Optional[SchemaString]
    var index: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        _Data[Self.C, Self.R, Self.F].audit_capture()


def _failure[
    C: CollectionElement,
    R: OrdinaryRepresentation,
    F: _Family,
    O: Movable & Deinitable,
    direction: Int,
](owner: SharedSlot[_Data[C, R, F]], var issue: SchemaIssue) -> Exit[
    O, C.Error
]:
    comptime if direction == 0:
        return .failure(
            FailureReason[C.Error].expected(
                owner.value().codec.map_decode_issue(issue^)
            )
        )
    else:
        return .failure(
            FailureReason[C.Error].expected(
                owner.value().codec.map_encode_issue(issue^)
            )
        )


def _admit[
    C: CollectionElement,
    R: OrdinaryRepresentation,
    F: _Family,
    Env: HasMemory,
    O: Movable & Deinitable,
    direction: Int,
    raw: Bool,
](var start: _Start[C, R, F, Env, O, direction], mut env: Env) -> Exit[
    OperationHandle[_State[C.A, C.Encoded, F]], C.Error
]:
    comptime Handle = OperationHandle[_State[C.A, C.Encoded, F]]
    ref data = start.run.owner.value()
    try:
        var policy = data.policy
        if start.context:
            policy = start.context.value().policy
            comptime if not raw and C.schema and direction != 3:
                start.context.value().visit()
                comptime if direction == 0 and C.Encoded == JsonValue:
                    check_prepared_json(
                        Pointer(to=start.input.value()).unsafe_bitcast[
                            JsonValue
                        ]()[],
                        start.context.value(),
                    )
            comptime if C.Encoded == JsonValue:
                if start.context.value()._schema_policy:
                    policy.limits.depth = (
                        start.context.value()._schema_policy.value().json_depth
                    )
        comptime if not C.schema:
            policy.errors = SchemaErrorMode.first()
        var input: Optional[F.Rows[C.Encoded]] = None
        var values: Optional[F.Rows[C.A]] = None
        var typed: Optional[F.Rows[C.A]] = None
        var encoded: Optional[F.Rows[C.Encoded]] = None
        var writer: Optional[JsonWriter] = None
        var boundary: Optional[WriterBoundary] = None
        var count: Int
        comptime if direction == 0:
            var read = F.read(
                data.representation,
                rebind_var[R.Encoded](start.input.take()),
                policy,
            )
            input = rebind_var[F.Rows[C.Encoded]](read^)
            count = len(input.value())
        else:
            values = start.values.take()
            count = len(values.value())
        if count > policy.limits.collection:
            raise SchemaIssue.limit(SchemaResource.Width)
        try:
            comptime if direction == 0 or direction == 2:
                typed = F.make[C.A](env.memory(), count)
            elif direction == 1:
                encoded = F.make[C.Encoded](env.memory(), count)
        except error:
            raise SchemaIssue.backing(error)
        comptime if direction == 3:
            if not data.codec.has_writer():
                raise SchemaIssue(SchemaIssueKind.unsupported_representation)
            writer = start.writer.take()
            comptime if not raw:
                boundary = writer.value().boundary()
            comptime if F.object:
                writer.value().begin_object()
            else:
                writer.value().begin_array()
        var context: Optional[ParseContext] = None
        if start.context:
            context = start.context.take()
        var state = _State[C.A, C.Encoded, F](
            input^,
            values^,
            typed^,
            encoded^,
            writer^,
            boundary^,
            context^,
            env.memory(),
            policy,
            count,
            not raw and C.schema,
        )
        try:
            return Exit[Handle, C.Error].success(
                Handle.ordinary(state^, env.memory())
            )
        except error:
            raise SchemaIssue.backing(error)
    except issue:
        return _failure[C, R, F, Handle, direction](start.run.owner, issue^)


def _prefix[
    C: CollectionElement, R: OrdinaryRepresentation, F: _Family
](capture: SharedSlot[_Child[C, R, F]], var error: C.Error) -> C.Error:
    comptime assert (
        C.schema and C.Error == SchemaIssue
    ), "relative schema paths require actual schema errors"
    var issue = rebind_var[SchemaIssue](error^)
    try:
        var access = capture.value().handle.value().access()
        ref state = access.state.value()
        var segment: IssueSegment
        comptime if F.object:
            try:
                segment = capture.value().name.value().segment()
            except error:
                return rebind_var[C.Error](SchemaIssue.backing(error))
        else:
            segment = IssueSegment.index(capture.value().index)
        if state.context:
            var selected: type_of(state.context.value().issue_memory())
            try:
                selected = state.context.value().issue_memory()
            except error:
                return rebind_var[C.Error](SchemaIssue.backing(error))
            if selected:
                try:
                    selected.value().at(issue, segment^)
                except error:
                    return rebind_var[C.Error](SchemaIssue.backing(error))
                return rebind_var[C.Error](issue^)
        try:
            issue.prepend_owned(segment^, state.memory)
        except error:
            return rebind_var[C.Error](SchemaIssue.backing(error))
        return rebind_var[C.Error](issue^)
    except failed:
        return rebind_var[C.Error](failed^)


def _complete[
    C: CollectionElement,
    R: OrdinaryRepresentation,
    F: _Family,
    ChildOutput: Movable & Deinitable,
    direction: Int,
](
    capture: SharedSlot[_Child[C, R, F]], var result: Exit[ChildOutput, C.Error]
) -> Exit[OperationHandle[_State[C.A, C.Encoded, F]], C.Error]:
    comptime Handle = OperationHandle[_State[C.A, C.Encoded, F]]
    var pointer = capture._unsafe_mut_pointer()
    if not pointer[].handle:
        return _failure[C, R, F, Handle, direction](
            capture.value().owner,
            SchemaIssue(SchemaIssueKind.invalid_definition),
        )
    var handle = pointer[].handle.take()
    var value: ChildOutput
    try:
        value = result^.take()
    except reason:
        comptime if C.schema and direction != 3:
            comptime assert (
                C.Error == SchemaIssue
            ), "schema collection must retain schema error identity"
            if not reason.is_expected():
                return .failure(reason^)
            var issue: SchemaIssue
            try:
                var domain = reason^.take_expected()
                issue = rebind_var[SchemaIssue](domain^)
            except preserved:
                return .failure(preserved^)
            try:
                var access = handle.access()
                access.state.value().record_failure(issue^)
            except failed:
                return _failure[C, R, F, Handle, direction](
                    capture.value().owner, failed^
                )
            return .success(handle^)
        else:
            return .failure(reason^)
    try:
        var access = handle.access()
        ref state = access.state.value()
        comptime if direction == 0 or direction == 2:
            var name: Optional[SchemaString] = None
            if pointer[].name:
                name = pointer[].name.take()
            var produced = rebind_var[C.A](value^)
            F.push[C.A](state.typed.value(), name^, produced^)
        elif direction == 1:
            var name: Optional[SchemaString] = None
            if pointer[].name:
                name = pointer[].name.take()
            var produced = rebind_var[C.Encoded](value^)
            F.push[C.Encoded](state.encoded.value(), name^, produced^)
        else:
            state.writer = rebind_var[JsonWriter](value^)
        state.index += 1
    except issue:
        return _failure[C, R, F, Handle, direction](
            capture.value().owner, issue^
        )
    return .success(handle^)


def _finish[
    C: CollectionElement,
    R: OrdinaryRepresentation,
    F: _Family,
    Env: HasMemory,
    O: Movable & Deinitable,
    direction: Int,
](
    var pair: Tuple[
        _Run[C, R, F, Env, O, direction],
        OperationHandle[_State[C.A, C.Encoded, F]],
    ],
    mut env: Env,
) -> Exit[O, C.Error]:
    ref data = pair[0].owner.value()
    try:
        var access = pair[1].access()
        ref state = access.state.value()
        state.finish_errors()
        comptime if direction == 0 or direction == 2:
            return .success(rebind_var[O](state.typed.take()))
        elif direction == 1:
            var rows = rebind_var[F.Rows[R.Encoded]](state.encoded.take())
            var result = F.write(data.representation, rows^, state.policy)
            comptime if R.Encoded == JsonValue:
                if state.public_boundary and state.context:
                    check_prepared_json(
                        Pointer(to=result).unsafe_bitcast[JsonValue]()[],
                        state.context.value(),
                    )
            return .success(rebind_var[O](result^))
        else:
            comptime if F.object:
                state.writer.value().end_object()
            else:
                state.writer.value().end_array()
            if state.boundary:
                state.writer.value().complete_value(state.boundary.value())
            return .success(rebind_var[O](state.writer.take()))
    except issue:
        return _failure[C, R, F, O, direction](pair[0].owner, issue^)


def _step[
    C: CollectionElement,
    R: OrdinaryRepresentation,
    F: _Family,
    Env: HasMemory,
    O: Movable & Deinitable,
    direction: Int,
](
    run: _Run[C, R, F, Env, O, direction],
    var handle: OperationHandle[_State[C.A, C.Encoded, F]],
    mut env: Env,
) -> Effect[O, C.Error, Env]:
    comptime Result = Effect[O, C.Error, Env]
    comptime Run = _Run[C, R, F, Env, O, direction]
    comptime Handle = OperationHandle[_State[C.A, C.Encoded, F]]
    comptime Child = _Child[C, R, F]
    var next: Run
    try:
        next = Run(run.owner.try_clone(), run.construction.try_clone())
    except error:
        return Result.construction_refused(run.construction, error^)
    ref data = run.owner.value()
    try:
        var access = handle.access()
        ref state = access.state.value()
        if not state.more():
            _ = access^
            return Result.leaf_once_reason_with_storage[
                Tuple[Run, Handle], _finish[C, R, F, Env, O, direction]
            ](run.construction, (next^, handle^))
        comptime if direction != 3:
            state.begin_child()
        var index = state.index
        var name: Optional[SchemaString]
        var encoded: Optional[C.Encoded] = None
        var value: Optional[C.A] = None
        var writer: Optional[JsonWriter] = None
        comptime if direction == 0:
            var selected_name, selected_value = F.take[C.Encoded](
                state.input.value()
            )
            name = selected_name^
            encoded = selected_value^
        else:
            var selected_name, selected_value = F.take[C.A](
                state.values.value()
            )
            name = selected_name^
            value = selected_value^
            comptime if direction == 3:
                writer = state.writer.take()
                comptime if F.object:
                    writer.value().property(name.value().as_str())
        var context: Optional[ParseContext] = None
        comptime if direction != 3:
            if state.context:
                var segment: IssueSegment
                comptime if F.object:
                    try:
                        segment = name.value().segment()
                    except error:
                        raise SchemaIssue.backing(error)
                else:
                    segment = IssueSegment.index(index)
                context = state.context.value().child(segment^)
        _ = access^
        # Both error/completion aliases and the next continuation are admitted
        # before invoking any child codec direction or direct writer witness.
        var completion: SharedSlot[Child]
        var error_owner: Optional[SharedSlot[Child]] = None
        try:
            var reserved = run.construction.memory().reserve[Child]()
            var owner = run.owner.try_clone()
            completion = (
                reserved
                ^.initialize(Child(owner^, handle^, name^, index)).share()
            )
            comptime if direction != 3 and C.schema:
                error_owner = completion.try_clone()
        except error:
            return Result.construction_refused(run.construction, error^)
        comptime ChildOutput = C.A if direction == 0 or direction == 2 else (
            C.Encoded if direction == 1 else JsonWriter
        )
        var aligned: Effect[ChildOutput, C.Error, Env]
        var child_construction: EffectConstruction[C.Error, Env]
        try:
            child_construction = run.construction.try_clone()
        except error:
            return Result.construction_refused(run.construction, error^)
        comptime if direction == 0:
            var selected = rebind_var[EffectConstruction[C.Error, C.DecodeEnv]](
                child_construction^
            )
            var child = data.codec.decode(encoded.take(), context^, selected)
            aligned = rebind_var[Effect[ChildOutput, C.Error, Env]](child^)
        elif direction == 1:
            var selected = rebind_var[EffectConstruction[C.Error, C.EncodeEnv]](
                child_construction^
            )
            var child = data.codec.encode(value.take(), context^, selected)
            aligned = rebind_var[Effect[ChildOutput, C.Error, Env]](child^)
        elif direction == 2:
            var selected = rebind_var[EffectConstruction[C.Error, C.EncodeEnv]](
                child_construction^
            )
            var child = data.codec.validate(value.take(), context^, selected)
            aligned = rebind_var[Effect[ChildOutput, C.Error, Env]](child^)
        else:
            var selected = rebind_var[EffectConstruction[C.Error, C.EncodeEnv]](
                child_construction^
            )
            var child = data.codec.write(value.take(), writer.take(), selected)
            aligned = rebind_var[Effect[ChildOutput, C.Error, Env]](child^)
        comptime if direction != 3 and C.schema:
            var located = aligned^.map_error_with_storage[
                SharedSlot[Child], C.Error, _prefix[C, R, F]
            ](run.construction, error_owner.take())
            var completed = located^.fold_exit_with_storage[
                SharedSlot[Child],
                Handle,
                C.Error,
                _complete[C, R, F, ChildOutput, direction],
            ](run.construction, completion^)
            return completed^.flat_map_with_storage[
                Run, O, _step[C, R, F, Env, O, direction]
            ](run.construction, next^)
        else:
            var completed = aligned^.fold_exit_with_storage[
                SharedSlot[Child],
                Handle,
                C.Error,
                _complete[C, R, F, ChildOutput, direction],
            ](run.construction, completion^)
            return completed^.flat_map_with_storage[
                Run, O, _step[C, R, F, Env, O, direction]
            ](run.construction, next^)
    except issue:
        return Result.from_exit_once_with_storage(
            run.construction, _failure[C, R, F, O, direction](run.owner, issue^)
        )


def build_collection[
    C: CollectionElement,
    R: OrdinaryRepresentation,
    F: _Family,
    Env: HasMemory,
    O: Movable & Deinitable,
    direction: Int,
    raw: Bool = False,
](
    owner: SharedSlot[_Data[C, R, F]],
    var input: Optional[C.Encoded],
    var values: Optional[F.Rows[C.A]],
    var context: Optional[ParseContext],
    var writer: Optional[JsonWriter],
    construction: EffectConstruction[C.Error, Env],
) -> Effect[O, C.Error, Env]:
    comptime assert (
        C.Encoded == R.Encoded
    ), "collection child and representation encoded roles must match"
    comptime Result = Effect[O, C.Error, Env]
    comptime Run = _Run[C, R, F, Env, O, direction]
    comptime Start = _Start[C, R, F, Env, O, direction]
    comptime Handle = OperationHandle[_State[C.A, C.Encoded, F]]
    try:
        var run = Run(owner.try_clone(), construction.try_clone())
        var continued = Run(owner.try_clone(), construction.try_clone())
        var admitted = Effect[
            Handle, C.Error, Env
        ].leaf_once_reason_with_storage[
            Start, _admit[C, R, F, Env, O, direction, raw]
        ](
            construction, Start(run^, input^, values^, writer^, context^)
        )
        return admitted^.flat_map_with_storage[
            Run, O, _step[C, R, F, Env, O, direction]
        ](construction, continued^)
    except error:
        return Result.construction_refused(construction, error^)


@fieldwise_init
struct NativeCollectionCodec[
    C: ContextualCodec & HasSchemaAst, R: OrdinaryRepresentation, F: _Family
](HasSchemaAst, RawCodec, UnsafeAuditedCapture):
    comptime A = Self.F.Rows[Self.C.A]
    comptime Encoded = Self.C.Encoded
    comptime DecodeEnv = Self.C.DecodeEnv
    comptime EncodeEnv = Self.C.EncodeEnv
    var owner: SharedSlot[_Data[SchemaElement[Self.C], Self.R, Self.F]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        _Data[SchemaElement[Self.C], Self.R, Self.F].audit_capture()

    @staticmethod
    def new(
        var codec: Self.C,
        var representation: Self.R,
        policy: ParsePolicy,
        memory: PreparedMemory,
    ) raises SchemaIssue -> Self:
        comptime assert (
            Self.C.Encoded == Self.R.Encoded
        ), "native child and representation encoded roles must match"
        comptime if Self.F.object:
            comptime assert conforms_to(
                Self.R, OrdinaryObjectRepresentation
            ), "native map requires ordinary object representation"
        else:
            comptime assert conforms_to(
                Self.R, OrdinarySequenceRepresentation
            ), "native array requires ordinary sequence representation"
        var ast: SchemaAst
        comptime if Self.F.object:
            ast = SchemaAst.opaque(memory)
        else:
            var child: SchemaAst
            try:
                child = codec.ast().try_clone()
            except error:
                raise SchemaIssue.backing(error)
            ast = SchemaAst.new(
                SchemaShape.sequence(child^, policy.limits.collection, memory),
                memory,
            )
        try:
            return Self(
                memory.reserve[_Data[SchemaElement[Self.C], Self.R, Self.F]]()
                .initialize(
                    _Data[SchemaElement[Self.C], Self.R, Self.F](
                        SchemaElement(codec^), representation^, policy, ast^
                    )
                )
                .share()
            )
        except error:
            raise SchemaIssue.backing(error)

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.owner.try_clone())

    def ast(ref self) -> ref[self] SchemaAst:
        return Pointer[SchemaAst, origin_of(self)](
            unsafe_from_address=Int(Pointer(to=self.owner.value().ast))
        )[]

    def has_validator(self) -> Bool:
        return True

    def has_writer(self) -> Bool:
        return self.owner.value().codec.has_writer()

    def _build[
        Env: HasMemory,
        O: Movable & Deinitable,
        direction: Int,
        raw: Bool = False,
    ](
        self,
        var input: Optional[Self.Encoded],
        var values: Optional[Self.A],
        var context: Optional[ParseContext],
        var writer: Optional[JsonWriter],
        mut memory: PreparedMemory,
    ) -> Effect[O, SchemaIssue, Env]:
        comptime Result = Effect[O, SchemaIssue, Env]
        var construction: EffectConstruction[SchemaIssue, Env]
        try:
            construction = EffectConstruction[SchemaIssue, Env].from_pool(
                memory, _memory
            )
        except error:
            return Result.refused(error^, _memory)
        return build_collection[
            SchemaElement[Self.C], Self.R, Self.F, Env, O, direction, raw
        ](self.owner, input^, values^, context^, writer^, construction)

    def decode(
        self, var value: Self.Encoded, mut construction: PreparedMemory
    ) -> Effect[Self.A, SchemaIssue, Self.DecodeEnv]:
        return self.decode_in(value^, None, construction)

    def decode_in(
        self,
        var value: Self.Encoded,
        var context: Optional[ParseContext],
        mut construction: PreparedMemory,
    ) -> Effect[Self.A, SchemaIssue, Self.DecodeEnv]:
        return self._build[Self.DecodeEnv, Self.A, 0](
            value^, None, context^, None, construction
        )

    def encode(
        self, var value: Self.A, mut construction: PreparedMemory
    ) -> Effect[Self.Encoded, SchemaIssue, Self.EncodeEnv]:
        return self.encode_in(value^, None, construction)

    def encode_in(
        self,
        var value: Self.A,
        var context: Optional[ParseContext],
        mut construction: PreparedMemory,
    ) -> Effect[Self.Encoded, SchemaIssue, Self.EncodeEnv]:
        return self._build[Self.EncodeEnv, Self.Encoded, 1](
            None, value^, context^, None, construction
        )

    def validate_in(
        self,
        var value: Self.A,
        var context: Optional[ParseContext],
        mut construction: PreparedMemory,
    ) -> Effect[Self.A, SchemaIssue, Self.EncodeEnv]:
        return self._build[Self.EncodeEnv, Self.A, 2](
            None, value^, context^, None, construction
        )

    def validate_once(
        self, var value: Self.A, mut construction: PreparedMemory
    ) -> Effect[Self.A, SchemaIssue, Self.EncodeEnv]:
        return self.validate_in(value^, None, construction)

    def write_into_once(
        self,
        var value: Self.A,
        var writer: JsonWriter,
        mut construction: PreparedMemory,
    ) -> Effect[JsonWriter, SchemaIssue, Self.EncodeEnv]:
        return self._build[Self.EncodeEnv, JsonWriter, 3](
            None, value^, None, writer^, construction
        )

    def decode_raw(
        self,
        var value: Self.Encoded,
        var context: Optional[ParseContext],
        mut construction: PreparedMemory,
    ) -> Effect[Self.A, SchemaIssue, Self.DecodeEnv]:
        return self._build[Self.DecodeEnv, Self.A, 0, True](
            value^, None, context^, None, construction
        )

    def encode_raw(
        self,
        var value: Self.A,
        var context: Optional[ParseContext],
        mut construction: PreparedMemory,
    ) -> Effect[Self.Encoded, SchemaIssue, Self.EncodeEnv]:
        return self._build[Self.EncodeEnv, Self.Encoded, 1, True](
            None, value^, context^, None, construction
        )

    def validate_raw(
        self,
        var value: Self.A,
        var context: Optional[ParseContext],
        mut construction: PreparedMemory,
    ) -> Effect[Self.A, SchemaIssue, Self.EncodeEnv]:
        return self._build[Self.EncodeEnv, Self.A, 2, True](
            None, value^, context^, None, construction
        )

    def write_raw(
        self,
        var value: Self.A,
        var writer: JsonWriter,
        mut construction: PreparedMemory,
    ) -> Effect[JsonWriter, SchemaIssue, Self.EncodeEnv]:
        return self._build[Self.EncodeEnv, JsonWriter, 3, True](
            None, value^, None, writer^, construction
        )


def native_array[
    C: ContextualCodec & HasSchemaAst, R: OrdinarySequenceRepresentation
](
    var codec: C,
    var representation: R,
    policy: ParsePolicy,
    memory: PreparedMemory,
) raises SchemaIssue -> NativeCollectionCodec[C, R, _Sequence]:
    return NativeCollectionCodec[C, R, _Sequence].new(
        codec^, representation^, policy, memory
    )


def native_map[
    C: ContextualCodec & HasSchemaAst, R: OrdinaryObjectRepresentation
](
    var codec: C,
    var representation: R,
    policy: ParsePolicy,
    memory: PreparedMemory,
) raises SchemaIssue -> NativeCollectionCodec[C, R, _Object]:
    return NativeCollectionCodec[C, R, _Object].new(
        codec^, representation^, policy, memory
    )
