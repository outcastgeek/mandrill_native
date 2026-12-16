"""Homogeneous prepared objects on the canonical selected-resource Effect graph."""
from std.builtin.rebind import rebind_var, rebind
from ..prepared_codec import PreparedCodec
from ..ast import SchemaAst, SchemaShape
from ..context import ParseContext, ParsePolicy
from ..issue import SchemaIssue, SchemaIssueKind, SchemaResource, IssueSegment
from ..owned_writer import JsonWriter
from ..issue_memory import PreparedIssueMemory
from ..validation_pool import physical_cause
from ..prepared_array import PreparedJsonArray, PreparedJsonArrayBuilder
from ..records.object_values import PreparedObjectEntry, PreparedObjectValue
from ..json import PreparedJsonString, JsonValue, _equal
from std.collections.string import StringSpan
from ...core.computation import Effect, EffectConstruction, HasMemory, Exit
from ...core.outcome import Outcome, FailureReason
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...memory.storage import PreparedMemory, MemoryError, SharedSlot
from .error_policy import (
    CheckedMap,
    CheckedClassify,
    _SchemaIdentityMap,
    _SchemaIdentityClassify,
)
from .object_representation import (
    PreparedObjectRepresentation,
    PreparedObjectEntryNames,
)
from .object_operations import (
    ObjectRunState,
    ObjectRunHandle,
    PreparedObjectOperationPool,
    PreparedObjectCodecResources,
)


@fieldwise_init
struct _IdentityMap[E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture, def(var SchemaIssue) -> E
):
    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __call__(self, var issue: SchemaIssue) -> Self.E:
        comptime assert (
            Self.E == SchemaIssue
        ), "default collection mapper requires SchemaIssue"
        return rebind_var[Self.E](issue^)


@fieldwise_init
struct _IdentityClassify[E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture, def(var E) -> Outcome[SchemaIssue, E]
):
    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __call__(self, var error: Self.E) -> Outcome[SchemaIssue, Self.E]:
        comptime assert (
            Self.E == SchemaIssue
        ), "default collection classifier requires SchemaIssue"
        return Outcome[SchemaIssue, Self.E].success(
            rebind_var[SchemaIssue](error^)
        )


@fieldwise_init
struct _ObjectData[
    C: PreparedCodec,
    R: PreparedObjectRepresentation,
    F: def(var SchemaIssue) -> C.Error,
    G: def(var C.Error) -> Outcome[SchemaIssue, C.Error],
](Movable, UnsafeAuditedCapture):
    var codec: Self.C
    var representation: Self.R
    var resources: PreparedObjectCodecResources[
        Self.C.A, Self.C.Encoded, Self.R.WriteAdmission
    ]
    var policy: ParsePolicy
    var mapper: Self.F
    var classify: Self.G
    var ast: SchemaAst
    var has_validator: Bool
    var has_default_validator: Bool
    var has_writer: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.C]()
        require_owned_capture[Self.R]()
        require_owned_capture[Self.F]()
        require_owned_capture[Self.G]()


@fieldwise_init
struct _Run[
    C: PreparedCodec,
    R: PreparedObjectRepresentation,
    F: def(var SchemaIssue) -> C.Error,
    G: def(var C.Error) -> Outcome[SchemaIssue, C.Error],
    Env: HasMemory,
    O: Movable & Deinitable,
    direction: Int,
](Movable, UnsafeAuditedCapture):
    var owner: SharedSlot[_ObjectData[Self.C, Self.R, Self.F, Self.G]]
    var construction: EffectConstruction[Self.C.Error, Self.Env]

    @staticmethod
    @inline(.always)
    def audit_capture():
        _ObjectData[Self.C, Self.R, Self.F, Self.G].audit_capture()


@fieldwise_init
struct _Start[
    C: PreparedCodec,
    R: PreparedObjectRepresentation,
    F: def(var SchemaIssue) -> C.Error,
    G: def(var C.Error) -> Outcome[SchemaIssue, C.Error],
    Env: HasMemory,
    O: Movable & Deinitable,
    direction: Int,
](Movable, UnsafeAuditedCapture):
    var run: _Run[
        Self.C, Self.R, Self.F, Self.G, Self.Env, Self.O, Self.direction
    ]
    var input: Optional[Self.C.Encoded]
    var values: Optional[PreparedObjectValue[Self.C.A]]
    var writer: Optional[JsonWriter]
    var context: Optional[ParseContext]

    @staticmethod
    @inline(.always)
    def audit_capture():
        _Run[
            Self.C, Self.R, Self.F, Self.G, Self.Env, Self.O, Self.direction
        ].audit_capture()
        require_owned_capture[Self.C.Encoded]()
        require_owned_capture[Self.C.A]()


@fieldwise_init
struct _Child[
    C: PreparedCodec,
    R: PreparedObjectRepresentation,
    F: def(var SchemaIssue) -> C.Error,
    G: def(var C.Error) -> Outcome[SchemaIssue, C.Error],
](Movable, UnsafeAuditedCapture):
    var owner: SharedSlot[_ObjectData[Self.C, Self.R, Self.F, Self.G]]
    var handle: Optional[
        ObjectRunHandle[Self.C.A, Self.C.Encoded, Self.R.WriteAdmission]
    ]

    @staticmethod
    @inline(.always)
    def audit_capture():
        _ObjectData[Self.C, Self.R, Self.F, Self.G].audit_capture()


@fieldwise_init
struct _Invocation[C: PreparedCodec](Movable, UnsafeAuditedCapture):
    var encoded: Optional[Self.C.Encoded]
    var typed: Optional[Self.C.A]
    var context: Optional[ParseContext]
    var writer: Optional[JsonWriter]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.C.A]()
        require_owned_capture[Self.C.Encoded]()


def _invoke[
    C: PreparedCodec,
    R: PreparedObjectRepresentation,
    F: def(var SchemaIssue) -> C.Error,
    G: def(var C.Error) -> Outcome[SchemaIssue, C.Error],
    Env: HasMemory,
    O: Movable & Deinitable,
    ChildOutput: Movable & Deinitable,
    direction: Int,
](
    run: _Run[C, R, F, G, Env, O, direction],
    var input: _Invocation[C],
    mut env: Env,
) -> Effect[ChildOutput, C.Error, Env]:
    ref data = run.owner.value()
    var selected: Optional[ParseContext] = None
    if input.context:
        selected = input.context.take()
    comptime if direction == 0:
        comptime assert (
            Env == C.DecodeEnv and ChildOutput == C.A
        ), "object decode roles must match child"
        return rebind_var[Effect[ChildOutput, C.Error, Env]](
            data.codec.decode(
                input.encoded.take(),
                selected^,
                rebind[EffectConstruction[C.Error, C.DecodeEnv]](
                    run.construction
                ),
            )
        )
    elif direction == 1:
        comptime assert (
            Env == C.EncodeEnv and ChildOutput == C.Encoded
        ), "object encode roles must match child"
        return rebind_var[Effect[ChildOutput, C.Error, Env]](
            data.codec.encode(
                input.typed.take(),
                selected^,
                rebind[EffectConstruction[C.Error, C.EncodeEnv]](
                    run.construction
                ),
            )
        )
    elif direction == 2:
        comptime assert (
            Env == C.EncodeEnv and ChildOutput == C.A
        ), "object validation roles must match child"
        return rebind_var[Effect[ChildOutput, C.Error, Env]](
            data.codec.validate(
                input.typed.take(),
                selected^,
                rebind[EffectConstruction[C.Error, C.EncodeEnv]](
                    run.construction
                ),
            )
        )
    else:
        comptime assert (
            Env == C.EncodeEnv and ChildOutput == JsonWriter
        ), "object writer roles must match child"
        return rebind_var[Effect[ChildOutput, C.Error, Env]](
            data.codec.write(
                input.typed.take(),
                input.writer.take(),
                rebind[EffectConstruction[C.Error, C.EncodeEnv]](
                    run.construction
                ),
            )
        )


def _failure[
    C: PreparedCodec,
    R: PreparedObjectRepresentation,
    F: def(var SchemaIssue) -> C.Error,
    G: def(var C.Error) -> Outcome[SchemaIssue, C.Error],
    O: Movable & Deinitable,
](owner: SharedSlot[_ObjectData[C, R, F, G]], var issue: SchemaIssue) -> Exit[
    O, C.Error
]:
    return Exit[O, C.Error].failure(
        FailureReason[C.Error].expected(owner.value().mapper(issue^))
    )


def _location(
    context: Optional[ParseContext],
    name: Span[mut=False, UInt8, _],
    fallback: PreparedIssueMemory,
) raises SchemaIssue -> Tuple[PreparedIssueMemory, IssueSegment]:
    try:
        var selected: Optional[PreparedIssueMemory] = None
        if context:
            selected = context.value().issue_memory()
        if not selected:
            selected = fallback.try_clone()
        var segment = selected.value().field(name)
        return selected.take(), segment^
    except error:
        raise SchemaIssue.backing(error)


def _decorate(
    context: Optional[ParseContext],
    name: Span[mut=False, UInt8, _],
    fallback: PreparedIssueMemory,
    var issue: SchemaIssue,
) -> SchemaIssue:
    var physical = Bool(physical_cause(issue))
    var selected: PreparedIssueMemory
    var segment: IssueSegment
    try:
        selected, segment = _location(context, name, fallback)
    except failed:
        if physical:
            return issue^
        return failed^
    try:
        selected.at(issue, segment^)
    except error:
        if physical:
            return issue^
        return SchemaIssue.backing(error)
    return issue^


def _admit[
    C: PreparedCodec,
    R: PreparedObjectRepresentation,
    F: def(var SchemaIssue) -> C.Error,
    G: def(var C.Error) -> Outcome[SchemaIssue, C.Error],
    Env: HasMemory,
    O: Movable & Deinitable,
    direction: Int,
](var capture: _Start[C, R, F, G, Env, O, direction], mut env: Env) -> Exit[
    ObjectRunHandle[C.A, C.Encoded, R.WriteAdmission], C.Error
]:
    comptime assert (
        C.Encoded == R.Encoded and R.Cursor.Encoded == C.Encoded
    ), "object encoded and cursor roles must match child"
    comptime Handle = ObjectRunHandle[C.A, C.Encoded, R.WriteAdmission]
    ref data = capture.run.owner.value()
    var row: type_of(data.resources.operations.reserve())
    try:
        row = data.resources.operations.reserve()
    except error:
        return _failure[C, R, F, G, Handle](
            capture.run.owner, SchemaIssue.backing(error)
        )
    try:
        var policy = data.policy
        if capture.context:
            policy = capture.context.value().policy
            comptime if C.Encoded == JsonValue:
                if capture.context.value()._schema_policy:
                    policy.limits.depth = (
                        capture.context.value()
                        ._schema_policy.value()
                        .json_depth
                    )
        var fields: Optional[
            PreparedJsonArray[PreparedObjectEntry[C.Encoded]]
        ] = None
        var values: Optional[PreparedJsonArray[PreparedObjectEntry[C.A]]]
        var assembly: Optional[R.WriteAdmission] = None
        var writer: Optional[JsonWriter] = None
        var errors: Optional[PreparedJsonArrayBuilder[SchemaIssue]] = None
        var count: Int
        comptime if direction == 0:
            try:
                values = data.resources.entries.reserve()
                fields = data.resources.fields.reserve()
            except error:
                raise SchemaIssue.backing(error)
            var cursor = data.representation.read(
                rebind_var[R.Encoded](capture.input.take()), policy
            )
            count = cursor.remaining()
            if count < 0:
                raise SchemaIssue(SchemaIssueKind.invalid_definition)
            if count > policy.limits.collection:
                raise SchemaIssue.limit(SchemaResource.Width)
            if (
                count > values.value().capacity()
                or count > fields.value().capacity()
            ):
                raise SchemaIssue.backing(MemoryError(MemoryError.NoSlot))
            if count and policy.errors.accumulate:
                try:
                    errors = data.resources.issues.children(
                        min(count, policy.limits.issues)
                    )
                except error:
                    raise SchemaIssue.backing(error)
            for index in range(count):
                var before = cursor.remaining()
                if before != count - index:
                    raise SchemaIssue(SchemaIssueKind.invalid_definition)
                var next = cursor.take_next()
                if not next or cursor.remaining() != before - 1:
                    raise SchemaIssue(SchemaIssueKind.invalid_definition)
                var entry = next.take()
                var existing = fields.value().as_slice()
                for position in range(len(existing)):
                    if _equal(existing[position].name(), entry.name()):
                        var duplicate = SchemaIssue(
                            SchemaIssueKind.duplicate_field
                        )
                        var name = entry.name()
                        var selected_memory, segment = _location(
                            capture.context, name, data.resources.issues
                        )
                        duplicate.detail = segment^
                        _ = selected_memory^
                        raise duplicate^
                try:
                    fields.value().append(
                        rebind_var[PreparedObjectEntry[C.Encoded]](entry^)
                    )
                except error:
                    raise SchemaIssue.backing(error)
            if cursor.remaining() != 0:
                raise SchemaIssue(SchemaIssueKind.invalid_definition)
        else:
            comptime if direction == 2:
                if not data.has_validator:
                    raise SchemaIssue(SchemaIssueKind.missing_validator)
            elif direction == 3:
                if not data.has_writer:
                    raise SchemaIssue(SchemaIssueKind.missing_writer)
            values = capture.values.take().into_entries()
            count = len(values.value())
            if count > policy.limits.collection:
                raise SchemaIssue.limit(SchemaResource.Width)
            comptime if direction == 1:
                var names = PreparedObjectEntryNames(values.value().as_slice())
                assembly = data.representation.admit_write(names, policy)
            elif direction == 3:
                writer = capture.writer.take()
                writer.value().begin_object()
        if (
            direction != 0
            and count
            and policy.errors.accumulate
            and direction != 3
        ):
            try:
                errors = data.resources.issues.children(
                    min(count, policy.limits.issues)
                )
            except error:
                raise SchemaIssue.backing(error)
        var context: Optional[ParseContext] = None
        if capture.context:
            context = capture.context.take()
        var state = ObjectRunState[C.A, C.Encoded, R.WriteAdmission](
            fields^,
            values^,
            assembly^,
            writer^,
            errors^,
            context^,
            policy,
            count,
            direction,
        )
        return Exit[Handle, C.Error].success(
            PreparedObjectOperationPool[
                C.A, C.Encoded, R.WriteAdmission
            ].publish(row^, state^)
        )
    except issue:
        return _failure[C, R, F, G, Handle](capture.run.owner, issue^)


def _prefix[
    C: PreparedCodec,
    R: PreparedObjectRepresentation,
    F: def(var SchemaIssue) -> C.Error,
    G: def(var C.Error) -> Outcome[SchemaIssue, C.Error],
](capture: SharedSlot[_Child[C, R, F, G]], var error: C.Error) -> C.Error:
    ref child = capture.value()
    ref data = child.owner.value()
    var classified = data.classify(error^)
    var issue: SchemaIssue
    try:
        issue = classified^.take()
    except unrelated:
        return unrelated^
    try:
        var access = child.handle.value().access()
        ref state = access.state.value()
        if not state.name:
            return data.mapper(SchemaIssue(SchemaIssueKind.invalid_definition))
        return data.mapper(
            _decorate(
                state.body.context,
                state.name.value().as_span(),
                data.resources.issues,
                issue^,
            )
        )
    except invalid:
        return data.mapper(invalid^)


def _complete[
    C: PreparedCodec,
    R: PreparedObjectRepresentation,
    F: def(var SchemaIssue) -> C.Error,
    G: def(var C.Error) -> Outcome[SchemaIssue, C.Error],
    ChildOutput: Movable & Deinitable,
    direction: Int,
](
    capture: SharedSlot[_Child[C, R, F, G]],
    var result: Exit[ChildOutput, C.Error],
) -> Exit[ObjectRunHandle[C.A, C.Encoded, R.WriteAdmission], C.Error]:
    comptime Handle = ObjectRunHandle[C.A, C.Encoded, R.WriteAdmission]
    var pointer = capture._unsafe_mut_pointer()
    ref data = pointer[].owner.value()
    # This completion cell is preheld before dispatch and taken exactly once.
    if not pointer[].handle:
        return _failure[C, R, F, G, Handle](
            pointer[].owner, SchemaIssue(SchemaIssueKind.invalid_definition)
        )
    var handle = pointer[].handle.take()
    var value: ChildOutput
    try:
        value = result^.take()
    except reason:
        if not reason.is_expected():
            return Exit[Handle, C.Error].failure(reason^)
        comptime if direction == 3:
            return Exit[Handle, C.Error].failure(reason^)
        try:
            var access = handle.access()
            if not access.state.value().body.policy.errors.accumulate:
                return Exit[Handle, C.Error].failure(reason^)
        except failed:
            return _failure[C, R, F, G, Handle](pointer[].owner, failed^)
        var domain: C.Error
        try:
            domain = reason^.take_expected()
        except preserved:
            return Exit[Handle, C.Error].failure(preserved^)
        var classified = data.classify(domain^)
        var issue: SchemaIssue
        try:
            issue = classified^.take()
        except unrelated:
            return Exit[Handle, C.Error].failure(
                FailureReason[C.Error].expected(unrelated^)
            )
        try:
            var access = handle.access()
            _ = access.state.value().name.take()
            access.state.value().record_failure(
                issue^, data.resources.validation
            )
        except failed:
            return _failure[C, R, F, G, Handle](pointer[].owner, failed^)
        return Exit[Handle, C.Error].success(handle^)
    try:
        var access = handle.access()
        ref state = access.state.value()
        if not state.name:
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        var name = state.name.take()
        comptime if direction == 0 or direction == 2:
            try:
                state.body.values.value().append(
                    PreparedObjectEntry[C.A](name^, rebind_var[C.A](value^))
                )
            except error:
                raise SchemaIssue.backing(error)
        elif direction == 1:
            data.representation.push(
                state.body.assembly.value(),
                name.as_span(),
                rebind_var[R.Encoded](value^),
            )
        else:
            _ = name^
            state.body.writer = rebind_var[JsonWriter](value^)
        state.body.index += 1
    except issue:
        return _failure[C, R, F, G, Handle](pointer[].owner, issue^)
    return Exit[Handle, C.Error].success(handle^)


def _finish[
    C: PreparedCodec,
    R: PreparedObjectRepresentation,
    F: def(var SchemaIssue) -> C.Error,
    G: def(var C.Error) -> Outcome[SchemaIssue, C.Error],
    Env: HasMemory,
    O: Movable & Deinitable,
    direction: Int,
](
    var capture: Tuple[
        _Run[C, R, F, G, Env, O, direction],
        ObjectRunHandle[C.A, C.Encoded, R.WriteAdmission],
    ],
    mut env: Env,
) -> Exit[O, C.Error]:
    ref run = capture[0]
    ref data = run.owner.value()
    try:
        var access = capture[1].access()
        ref state = access.state.value()
        state.finish_errors(data.resources.validation)
        comptime if direction == 0:
            if len(state.body.input.value()) != 0:
                raise SchemaIssue(SchemaIssueKind.invalid_definition)
            return Exit[O, C.Error].success(
                rebind_var[O](
                    PreparedObjectValue[C.A](state.body.values.take())
                )
            )
        elif direction == 1:
            return Exit[O, C.Error].success(
                rebind_var[O](
                    data.representation.finish(state.body.assembly.take())
                )
            )
        elif direction == 2:
            return Exit[O, C.Error].success(
                rebind_var[O](
                    PreparedObjectValue[C.A](state.body.values.take())
                )
            )
        else:
            state.body.writer.value().end_object()
            return Exit[O, C.Error].success(
                rebind_var[O](state.body.writer.take())
            )
    except issue:
        return _failure[C, R, F, G, O](run.owner, issue^)


def _step[
    C: PreparedCodec,
    R: PreparedObjectRepresentation,
    F: def(var SchemaIssue) -> C.Error,
    G: def(var C.Error) -> Outcome[SchemaIssue, C.Error],
    Env: HasMemory,
    O: Movable & Deinitable,
    direction: Int,
](
    run: _Run[C, R, F, G, Env, O, direction],
    var handle: ObjectRunHandle[C.A, C.Encoded, R.WriteAdmission],
    mut env: Env,
) -> Effect[O, C.Error, Env]:
    comptime Result = Effect[O, C.Error, Env]
    comptime Handle = ObjectRunHandle[C.A, C.Encoded, R.WriteAdmission]
    comptime Run = _Run[C, R, F, G, Env, O, direction]
    comptime Child = _Child[C, R, F, G]
    ref data = run.owner.value()
    var next_run: Run
    try:
        next_run = Run(run.owner.try_clone(), run.construction.try_clone())
    except error:
        return Result.construction_refused(run.construction, error^)
    try:
        var access = handle.access()
        ref state = access.state.value()
        if not state.more():
            _ = access^
            return Result.leaf_once_reason_with_storage[
                Tuple[Run, Handle], _finish[C, R, F, G, Env, O, direction]
            ](run.construction, (next_run^, handle^))
        var index: Int
        comptime if direction == 3:
            index = state.body.index
        else:
            index = state.begin_child()
        var selected: Optional[ParseContext] = None
        var encoded_input: Optional[C.Encoded] = None
        var typed_input: Optional[C.A] = None
        var selected_writer: Optional[JsonWriter] = None
        comptime if direction == 0:
            var before = len(state.body.input.value())
            if state.body.count - index != before:
                raise SchemaIssue(SchemaIssueKind.invalid_definition)
            var item = state.body.input.value().remove_first()
            if not item or len(state.body.input.value()) != before - 1:
                raise SchemaIssue(SchemaIssueKind.invalid_definition)
            var name, payload = item.take().into_parts()
            state.name = name^
            encoded_input = payload^
        else:
            var item = state.body.values.value().remove_first()
            if not item:
                raise SchemaIssue(SchemaIssueKind.invalid_definition)
            var name, payload = item.take().into_parts()
            comptime if direction == 1:
                data.representation.preflight(
                    state.body.assembly.value(), name.as_span()
                )
            state.name = name^
            typed_input = payload^
            comptime if direction == 3:
                selected_writer = state.body.writer.take()
                selected_writer.value().property(
                    StringSpan(unsafe_from_utf8=state.name.value().as_span())
                )
        comptime if direction != 3:
            if state.body.context:
                try:
                    var selected_memory, segment = _location(
                        state.body.context,
                        state.name.value().as_span(),
                        data.resources.issues,
                    )
                    selected = state.body.context.value().child(segment^)
                    _ = selected_memory^
                except issue:
                    raise _decorate(
                        state.body.context,
                        state.name.value().as_span(),
                        data.resources.issues,
                        issue^,
                    )
        _ = access^
        # All callback, path, run and completion owners precede child dispatch.
        var completion: SharedSlot[Child]
        var error_owner: SharedSlot[Child]
        try:
            completion = (
                run.construction.memory()
                .reserve[Child]()
                .initialize(Child(run.owner.try_clone(), handle^))
                .share()
            )
            error_owner = completion.try_clone()
        except error:
            return Result.construction_refused(run.construction, error^)
        comptime ChildOutput = C.A if direction == 0 or direction == 2 else (
            C.Encoded if direction == 1 else JsonWriter
        )
        var invoke_run: Run
        try:
            invoke_run = Run(
                run.owner.try_clone(), run.construction.try_clone()
            )
        except error:
            return Result.construction_refused(run.construction, error^)
        var invocation = _Invocation[C](
            encoded_input^, typed_input^, selected^, selected_writer^
        )
        var seed = Effect[
            _Invocation[C], C.Error, Env
        ].from_result_once_with_storage(
            run.construction,
            Outcome[_Invocation[C], C.Error].success(invocation^),
        )
        var aligned = seed^.flat_map_with_storage[
            Run,
            ChildOutput,
            _invoke[C, R, F, G, Env, O, ChildOutput, direction],
        ](run.construction, invoke_run^)
        var located = aligned^.map_error_with_storage[
            SharedSlot[Child], C.Error, _prefix[C, R, F, G]
        ](run.construction, error_owner^)
        var completed = located^.fold_exit_with_storage[
            SharedSlot[Child],
            Handle,
            C.Error,
            _complete[C, R, F, G, ChildOutput, direction],
        ](run.construction, completion^)
        return completed^.flat_map_with_storage[
            Run, O, _step[C, R, F, G, Env, O, direction]
        ](run.construction, next_run^)
    except issue:
        return Result.from_exit_once_with_storage(
            run.construction, _failure[C, R, F, G, O](run.owner, issue^)
        )


@fieldwise_init
struct PreparedObjectCodec[
    C: PreparedCodec,
    R: PreparedObjectRepresentation,
    F: Movable & Deinitable = _SchemaIdentityMap,
    G: Movable & Deinitable = _SchemaIdentityClassify,
](PreparedCodec, UnsafeAuditedCapture):
    comptime A = PreparedObjectValue[Self.C.A]
    comptime Encoded = Self.C.Encoded
    comptime Error = Self.C.Error
    comptime DecodeEnv = Self.C.DecodeEnv
    comptime EncodeEnv = Self.C.EncodeEnv
    comptime Map = CheckedMap[Self.C, Self.F]
    comptime Classify = CheckedClassify[Self.C, Self.G]
    var owner: SharedSlot[_ObjectData[Self.C, Self.R, Self.Map, Self.Classify]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        comptime assert (
            Self.C.Encoded == Self.R.Encoded
            and Self.R.Cursor.Encoded == Self.C.Encoded
        ), "object representation roles must match child encoded type"
        _ObjectData[Self.C, Self.R, Self.Map, Self.Classify].audit_capture()

    @staticmethod
    def new_mapped(
        var codec: Self.C,
        var representation: Self.R,
        policy: ParsePolicy,
        var resources: PreparedObjectCodecResources[
            Self.C.A, Self.C.Encoded, Self.R.WriteAdmission
        ],
        var mapper: Self.F,
        var classify: Self.G,
        controls: PreparedMemory,
    ) raises SchemaIssue -> Self:
        Self.audit_capture()
        var has_validator = codec.has_validator()
        var has_default_validator = codec.has_default_validator()
        var has_writer = codec.has_writer()
        var ast = SchemaAst.opaque(controls)
        try:
            var slot = controls.reserve[
                _ObjectData[Self.C, Self.R, Self.Map, Self.Classify]
            ]()
            return Self(
                slot
                ^.initialize(
                    _ObjectData[Self.C, Self.R, Self.Map, Self.Classify](
                        codec^,
                        representation^,
                        resources^,
                        policy,
                        Self.Map(mapper^),
                        Self.Classify(classify^),
                        ast^,
                        has_validator,
                        has_default_validator,
                        has_writer,
                    )
                ).share()
            )
        except error:
            raise SchemaIssue.backing(error)

    @staticmethod
    def new(
        var codec: Self.C,
        var representation: Self.R,
        policy: ParsePolicy,
        var resources: PreparedObjectCodecResources[
            Self.C.A, Self.C.Encoded, Self.R.WriteAdmission
        ],
        controls: PreparedMemory,
    ) raises SchemaIssue -> Self where (
        Self.Error == SchemaIssue
        and Self.F == _SchemaIdentityMap
        and Self.G == _SchemaIdentityClassify
    ):
        return Self.new_mapped(
            codec^,
            representation^,
            policy,
            resources^,
            rebind_var[Self.F](_SchemaIdentityMap()),
            rebind_var[Self.G](_SchemaIdentityClassify()),
            controls,
        )

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.owner.try_clone())

    def ast(ref self) -> ref[self] SchemaAst:
        ref ast = self.owner.value().ast
        return Pointer[SchemaAst, origin_of(self)](
            unsafe_from_address=Int(Pointer(to=ast))
        )[]

    def map_schema_issue(self, var issue: SchemaIssue) -> Self.Error:
        return self.owner.value().mapper(issue^)

    def has_validator(self) -> Bool:
        return self.owner.value().has_validator

    def has_default_validator(self) -> Bool:
        return self.owner.value().has_default_validator

    def has_writer(self) -> Bool:
        return self.owner.value().has_writer

    def _build[
        Env: HasMemory, O: Movable & Deinitable, direction: Int
    ](
        self,
        var input: Optional[Self.C.Encoded],
        var values: Optional[Self.A],
        var context: Optional[ParseContext],
        var writer: Optional[JsonWriter],
        construction: EffectConstruction[Self.Error, Env],
    ) -> Effect[O, Self.Error, Env]:
        comptime Result = Effect[O, Self.Error, Env]
        comptime Handle = ObjectRunHandle[
            Self.C.A, Self.C.Encoded, Self.R.WriteAdmission
        ]
        comptime Run = _Run[
            Self.C, Self.R, Self.Map, Self.Classify, Env, O, direction
        ]
        comptime Start = _Start[
            Self.C, Self.R, Self.Map, Self.Classify, Env, O, direction
        ]
        try:
            var next_run = Run(self.owner.try_clone(), construction.try_clone())
            var start_run = Run(
                self.owner.try_clone(), construction.try_clone()
            )
            var admitted = Effect[
                Handle, Self.Error, Env
            ].leaf_once_reason_with_storage[
                Start,
                _admit[
                    Self.C, Self.R, Self.Map, Self.Classify, Env, O, direction
                ],
            ](
                construction,
                Start(start_run^, input^, values^, writer^, context^),
            )
            return admitted^.flat_map_with_storage[
                Run,
                O,
                _step[
                    Self.C, Self.R, Self.Map, Self.Classify, Env, O, direction
                ],
            ](construction, next_run^)
        except error:
            return Result.construction_refused(construction, error^)

    def decode(
        self,
        var value: Self.Encoded,
        var context: Optional[ParseContext],
        construction: EffectConstruction[Self.Error, Self.DecodeEnv],
    ) -> Effect[Self.A, Self.Error, Self.DecodeEnv]:
        return self._build[Self.DecodeEnv, Self.A, 0](
            value^, None, context^, None, construction
        )

    def encode(
        self,
        var value: Self.A,
        var context: Optional[ParseContext],
        construction: EffectConstruction[Self.Error, Self.EncodeEnv],
    ) -> Effect[Self.Encoded, Self.Error, Self.EncodeEnv]:
        return self._build[Self.EncodeEnv, Self.Encoded, 1](
            None, value^, context^, None, construction
        )

    def validate(
        self,
        var value: Self.A,
        var context: Optional[ParseContext],
        construction: EffectConstruction[Self.Error, Self.EncodeEnv],
    ) -> Effect[Self.A, Self.Error, Self.EncodeEnv]:
        return self._build[Self.EncodeEnv, Self.A, 2](
            None, value^, context^, None, construction
        )

    def write(
        self,
        var value: Self.A,
        var writer: JsonWriter,
        construction: EffectConstruction[Self.Error, Self.EncodeEnv],
    ) -> Effect[JsonWriter, Self.Error, Self.EncodeEnv]:
        return self._build[Self.EncodeEnv, JsonWriter, 3](
            None, value^, None, writer^, construction
        )

    def validate_default_ref(
        self, value: Self.A, mut context: Optional[ParseContext]
    ) raises Self.Error:
        ref data = self.owner.value()
        if not data.has_default_validator:
            raise data.mapper(SchemaIssue(SchemaIssueKind.missing_validator))
        var policy = data.policy
        if context:
            policy = context.value().policy
        comptime if Self.C.Encoded == JsonValue:
            if context and context.value()._schema_policy:
                policy.limits.depth = (
                    context.value()._schema_policy.value().json_depth
                )
        if len(value) > policy.limits.collection:
            raise data.mapper(SchemaIssue.limit(SchemaResource.Width))
        if context:
            try:
                context.value().visit()
            except issue:
                raise data.mapper(issue^)
        var items = value.as_slice()
        for index in range(len(items)):
            var name: Span[mut=False, UInt8, origin_of(value)]
            try:
                var bytes = items[index].name()
                name = Span(
                    unsafe_ptr=Pointer[UInt8, origin_of(value)](
                        unsafe_from_address=Int(bytes.unsafe_ptr())
                    ),
                    length=len(bytes),
                )
            except issue:
                raise data.mapper(issue^)
            var child: Optional[ParseContext] = None
            try:
                if context:
                    var selected_memory, segment = _location(
                        context, name, data.resources.issues
                    )
                    child = context.value().child(segment^)
                    _ = selected_memory^
            except issue:
                raise data.mapper(
                    _decorate(context, name, data.resources.issues, issue^)
                )
            try:
                data.codec.validate_default_ref(items[index].value(), child)
            except error:
                var classified = data.classify(error^)
                var issue: SchemaIssue
                try:
                    issue = classified^.take()
                except unrelated:
                    raise unrelated^
                raise data.mapper(
                    _decorate(context, name, data.resources.issues, issue^)
                )
