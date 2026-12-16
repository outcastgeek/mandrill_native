"""Prepared sequential collection directions on the canonical Effect graph."""
from std.builtin.rebind import rebind_var, rebind
from ..prepared_codec import PreparedCodec
from ..json import JsonValue
from ..ast import SchemaAst, SchemaShape
from ..context import ParseContext, ParsePolicy
from ..issue import SchemaIssue, SchemaIssueKind, SchemaResource, IssueSegment
from ..owned_writer import JsonWriter
from ..issue_memory import PreparedIssueMemory
from ..prepared_array import PreparedJsonArray, PreparedJsonArrayBuilder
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
from .sequence import PreparedSequenceRepresentation
from .operations import (
    SequenceRunState,
    SequenceRunHandle,
    PreparedSequenceOperationPool,
    PreparedSequenceCodecResources,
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
struct _SequenceData[
    C: PreparedCodec,
    R: PreparedSequenceRepresentation,
    F: def(var SchemaIssue) -> C.Error,
    G: def(var C.Error) -> Outcome[SchemaIssue, C.Error],
](Movable, UnsafeAuditedCapture):
    var codec: Self.C
    var representation: Self.R
    var resources: PreparedSequenceCodecResources[
        Self.C.A, Self.R.Cursor, Self.R.WriteAdmission
    ]
    var policy: ParsePolicy
    var mapper: Self.F
    var classify: Self.G
    var ast: SchemaAst
    var validator: Bool
    var default_validator: Bool
    var writer_available: Bool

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
    R: PreparedSequenceRepresentation,
    F: def(var SchemaIssue) -> C.Error,
    G: def(var C.Error) -> Outcome[SchemaIssue, C.Error],
    Env: HasMemory,
    O: Movable & Deinitable,
    direction: Int,
](Movable, UnsafeAuditedCapture):
    var owner: SharedSlot[_SequenceData[Self.C, Self.R, Self.F, Self.G]]
    var construction: EffectConstruction[Self.C.Error, Self.Env]

    @staticmethod
    @inline(.always)
    def audit_capture():
        _SequenceData[Self.C, Self.R, Self.F, Self.G].audit_capture()


@fieldwise_init
struct _Start[
    C: PreparedCodec,
    R: PreparedSequenceRepresentation,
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
    var values: Optional[PreparedJsonArray[Self.C.A]]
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
    R: PreparedSequenceRepresentation,
    F: def(var SchemaIssue) -> C.Error,
    G: def(var C.Error) -> Outcome[SchemaIssue, C.Error],
](Movable, UnsafeAuditedCapture):
    var owner: SharedSlot[_SequenceData[Self.C, Self.R, Self.F, Self.G]]
    var handle: Optional[
        SequenceRunHandle[Self.C.A, Self.R.Cursor, Self.R.WriteAdmission]
    ]
    var index: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        _SequenceData[Self.C, Self.R, Self.F, Self.G].audit_capture()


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
    R: PreparedSequenceRepresentation,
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
        ), "decode direction roles must match child"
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
        ), "encode direction roles must match child"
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
        ), "validation direction roles must match child"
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
        ), "writer direction roles must match child"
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
    R: PreparedSequenceRepresentation,
    F: def(var SchemaIssue) -> C.Error,
    G: def(var C.Error) -> Outcome[SchemaIssue, C.Error],
    O: Movable & Deinitable,
](owner: SharedSlot[_SequenceData[C, R, F, G]], var issue: SchemaIssue) -> Exit[
    O, C.Error
]:
    return Exit[O, C.Error].failure(
        FailureReason[C.Error].expected(owner.value().mapper(issue^))
    )


def _admit[
    C: PreparedCodec,
    R: PreparedSequenceRepresentation,
    F: def(var SchemaIssue) -> C.Error,
    G: def(var C.Error) -> Outcome[SchemaIssue, C.Error],
    Env: HasMemory,
    O: Movable & Deinitable,
    direction: Int,
](var capture: _Start[C, R, F, G, Env, O, direction], mut env: Env) -> Exit[
    SequenceRunHandle[C.A, R.Cursor, R.WriteAdmission], C.Error
]:
    comptime assert (
        C.Encoded == R.Encoded and R.Cursor.Encoded == C.Encoded
    ), "sequence encoded and cursor roles must match child"
    comptime Handle = SequenceRunHandle[C.A, R.Cursor, R.WriteAdmission]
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
        var input: Optional[R.Cursor] = None
        var values: Optional[PreparedJsonArray[C.A]]
        var assembly: Optional[R.WriteAdmission] = None
        var writer: Optional[JsonWriter] = None
        var errors: Optional[PreparedJsonArrayBuilder[SchemaIssue]] = None
        var count: Int
        comptime if direction == 0:
            input = data.representation.read(
                rebind_var[R.Encoded](capture.input.take()), policy
            )
            count = input.value().remaining()
            if count < 0:
                raise SchemaIssue(SchemaIssueKind.invalid_definition)
            if count > policy.limits.collection:
                raise SchemaIssue.limit(SchemaResource.Width)
            try:
                values = data.resources.arrays.reserve()
                if count > values.value().capacity():
                    raise MemoryError(
                        MemoryError.NoSlot, count, values.value().capacity()
                    )
            except error:
                raise SchemaIssue.backing(error)
        else:
            comptime if direction == 2:
                if not data.validator:
                    raise SchemaIssue(SchemaIssueKind.missing_validator)
            elif direction == 3:
                if not data.writer_available:
                    raise SchemaIssue(SchemaIssueKind.missing_writer)
            values = capture.values.take()
            count = len(values.value())
            if count > policy.limits.collection:
                raise SchemaIssue.limit(SchemaResource.Width)
            comptime if direction == 1:
                assembly = data.representation.admit_write(count, policy)
            elif direction == 3:
                writer = capture.writer.take()
                writer.value().begin_array()
        if count and policy.errors.accumulate and direction != 3:
            try:
                errors = data.resources.issues.children(
                    min(count, policy.limits.issues)
                )
            except error:
                raise SchemaIssue.backing(error)
        var context: Optional[ParseContext] = None
        if capture.context:
            context = capture.context.take()
        var state = SequenceRunState[C.A, R.Cursor, R.WriteAdmission](
            input^,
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
            PreparedSequenceOperationPool[
                C.A, R.Cursor, R.WriteAdmission
            ].publish(row^, state^)
        )
    except issue:
        return _failure[C, R, F, G, Handle](capture.run.owner, issue^)


def _selected_at(
    context: Optional[ParseContext],
    fallback: PreparedIssueMemory,
    index: Int,
    var issue: SchemaIssue,
) -> SchemaIssue:
    try:
        var selected: Optional[PreparedIssueMemory] = None
        if context:
            selected = context.value().issue_memory()
        if selected:
            selected.value().at(issue, IssueSegment.index(index))
        else:
            fallback.at(issue, IssueSegment.index(index))
    except error:
        return SchemaIssue.backing(error)
    return issue^


def _located[
    C: PreparedCodec,
    R: PreparedSequenceRepresentation,
    F: def(var SchemaIssue) -> C.Error,
    G: def(var C.Error) -> Outcome[SchemaIssue, C.Error],
](
    owner: SharedSlot[_SequenceData[C, R, F, G]],
    handle: SequenceRunHandle[C.A, R.Cursor, R.WriteAdmission],
    index: Int,
    var issue: SchemaIssue,
) -> C.Error:
    ref data = owner.value()
    var located: SchemaIssue
    try:
        var access = handle.access()
        located = _selected_at(
            access.state.value().context, data.resources.issues, index, issue^
        )
    except invalid:
        located = invalid^
    return data.mapper(located^)


def _prefix[
    C: PreparedCodec,
    R: PreparedSequenceRepresentation,
    F: def(var SchemaIssue) -> C.Error,
    G: def(var C.Error) -> Outcome[SchemaIssue, C.Error],
](capture: SharedSlot[_Child[C, R, F, G]], var error: C.Error) -> C.Error:
    ref child = capture.value()
    var classified = child.owner.value().classify(error^)
    var issue: SchemaIssue
    try:
        issue = classified^.take()
    except unrelated:
        return unrelated^
    return _located[C, R, F, G](
        child.owner, child.handle.value(), child.index, issue^
    )


def _complete[
    C: PreparedCodec,
    R: PreparedSequenceRepresentation,
    F: def(var SchemaIssue) -> C.Error,
    G: def(var C.Error) -> Outcome[SchemaIssue, C.Error],
    ChildOutput: Movable & Deinitable,
    direction: Int,
](
    capture: SharedSlot[_Child[C, R, F, G]],
    var result: Exit[ChildOutput, C.Error],
) -> Exit[SequenceRunHandle[C.A, R.Cursor, R.WriteAdmission], C.Error]:
    comptime Handle = SequenceRunHandle[C.A, R.Cursor, R.WriteAdmission]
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
        # First-error and writer traversals propagate the already-mapped child
        # outcome directly; only accumulating traversals classify it again.
        try:
            var access = handle.access()
            if (
                direction == 3
                or not access.state.value().policy.errors.accumulate
            ):
                return Exit[Handle, C.Error].failure(reason^)
        except failed:
            return _failure[C, R, F, G, Handle](pointer[].owner, failed^)
        if not reason.is_expected():
            return Exit[Handle, C.Error].failure(reason^)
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
            access.state.value().record_failure(
                issue^, data.resources.validation
            )
        except failed:
            return _failure[C, R, F, G, Handle](pointer[].owner, failed^)
        return Exit[Handle, C.Error].success(handle^)
    try:
        var access = handle.access()
        ref state = access.state.value()
        comptime if direction == 0 or direction == 2:
            try:
                state.values.value().append(rebind_var[C.A](value^))
            except error:
                raise SchemaIssue.backing(error)
        elif direction == 1:
            data.representation.push(
                state.assembly.value(), rebind_var[R.Encoded](value^)
            )
        else:
            state.writer = rebind_var[JsonWriter](value^)
        state.index += 1
    except issue:
        return _failure[C, R, F, G, Handle](pointer[].owner, issue^)
    return Exit[Handle, C.Error].success(handle^)


def _finish[
    C: PreparedCodec,
    R: PreparedSequenceRepresentation,
    F: def(var SchemaIssue) -> C.Error,
    G: def(var C.Error) -> Outcome[SchemaIssue, C.Error],
    Env: HasMemory,
    O: Movable & Deinitable,
    direction: Int,
](
    var capture: Tuple[
        _Run[C, R, F, G, Env, O, direction],
        SequenceRunHandle[C.A, R.Cursor, R.WriteAdmission],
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
            if state.input.value().remaining() != 0:
                raise SchemaIssue(SchemaIssueKind.invalid_definition)
            return Exit[O, C.Error].success(rebind_var[O](state.values.take()))
        elif direction == 1:
            return Exit[O, C.Error].success(
                rebind_var[O](data.representation.finish(state.assembly.take()))
            )
        elif direction == 2:
            return Exit[O, C.Error].success(rebind_var[O](state.values.take()))
        else:
            state.writer.value().end_array()
            return Exit[O, C.Error].success(rebind_var[O](state.writer.take()))
    except issue:
        return _failure[C, R, F, G, O](run.owner, issue^)


def _step[
    C: PreparedCodec,
    R: PreparedSequenceRepresentation,
    F: def(var SchemaIssue) -> C.Error,
    G: def(var C.Error) -> Outcome[SchemaIssue, C.Error],
    Env: HasMemory,
    O: Movable & Deinitable,
    direction: Int,
](
    run: _Run[C, R, F, G, Env, O, direction],
    var handle: SequenceRunHandle[C.A, R.Cursor, R.WriteAdmission],
    mut env: Env,
) -> Effect[O, C.Error, Env]:
    comptime Result = Effect[O, C.Error, Env]
    comptime Handle = SequenceRunHandle[C.A, R.Cursor, R.WriteAdmission]
    comptime Run = _Run[C, R, F, G, Env, O, direction]
    comptime Child = _Child[C, R, F, G]
    ref data = run.owner.value()
    var next_run: Run
    try:
        next_run = Run(run.owner.try_clone(), run.construction.try_clone())
    except error:
        return Result.construction_refused(run.construction, error^)
    var locate_failure = False
    var current_index = 0
    try:
        var access = handle.access()
        ref state = access.state.value()
        if not state.more():
            _ = access^
            return Result.leaf_once_reason_with_storage[
                Tuple[Run, Handle], _finish[C, R, F, G, Env, O, direction]
            ](run.construction, (next_run^, handle^))
        var index = state.begin_child()
        current_index = index
        var selected: Optional[ParseContext] = None
        var encoded_input: Optional[C.Encoded] = None
        var typed_input: Optional[C.A] = None
        var selected_writer: Optional[JsonWriter] = None
        comptime if direction == 0:
            locate_failure = True
            var before = state.input.value().remaining()
            if state.count - index != before:
                raise SchemaIssue(SchemaIssueKind.invalid_definition)
            var item = state.input.value().take_next()
            if not item or state.input.value().remaining() != before - 1:
                raise SchemaIssue(SchemaIssueKind.invalid_definition)
            encoded_input = rebind_var[C.Encoded](item.take())
        else:
            comptime if direction == 1:
                data.representation.preflight(state.assembly.value())
            locate_failure = True
            if state.context:
                selected = state.context.value().child(
                    IssueSegment.index(index)
                )
            var item = state.values.value().remove_first()
            if not item:
                raise SchemaIssue(SchemaIssueKind.invalid_definition)
            typed_input = item.take()
            comptime if direction == 3:
                selected_writer = state.writer.take()
        comptime if direction == 0:
            if state.context:
                selected = state.context.value().child(
                    IssueSegment.index(index)
                )
        _ = access^
        # All callback, path, run and completion owners precede child dispatch.
        var completion: SharedSlot[Child]
        var error_owner: SharedSlot[Child]
        try:
            completion = (
                run.construction.memory()
                .reserve[Child]()
                .initialize(Child(run.owner.try_clone(), handle^, index))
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
        # The invocation leaf runs only after all mapping/completion/next
        # continuations below have acquired their actual construction storage.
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
        if locate_failure:
            var error = _located[C, R, F, G](
                run.owner, handle, current_index, issue^
            )
            return Result.from_exit_once_with_storage(
                run.construction,
                Exit[O, C.Error].failure(
                    FailureReason[C.Error].expected(error^)
                ),
            )
        return Result.from_exit_once_with_storage(
            run.construction, _failure[C, R, F, G, O](run.owner, issue^)
        )


@fieldwise_init
struct PreparedSequenceCodec[
    C: PreparedCodec,
    R: PreparedSequenceRepresentation,
    F: Movable & Deinitable = _SchemaIdentityMap,
    G: Movable & Deinitable = _SchemaIdentityClassify,
](PreparedCodec, UnsafeAuditedCapture):
    comptime A = PreparedJsonArray[Self.C.A]
    comptime Encoded = Self.C.Encoded
    comptime Error = Self.C.Error
    comptime DecodeEnv = Self.C.DecodeEnv
    comptime EncodeEnv = Self.C.EncodeEnv
    comptime Map = CheckedMap[Self.C, Self.F]
    comptime Classify = CheckedClassify[Self.C, Self.G]
    var owner: SharedSlot[
        _SequenceData[Self.C, Self.R, Self.Map, Self.Classify]
    ]

    @staticmethod
    @inline(.always)
    def audit_capture():
        comptime assert (
            Self.C.Encoded == Self.R.Encoded
            and Self.R.Cursor.Encoded == Self.C.Encoded
        ), "sequence representation roles must match child encoded type"
        _SequenceData[Self.C, Self.R, Self.Map, Self.Classify].audit_capture()

    @staticmethod
    def new_mapped(
        var codec: Self.C,
        var representation: Self.R,
        policy: ParsePolicy,
        var resources: PreparedSequenceCodecResources[
            Self.C.A, Self.R.Cursor, Self.R.WriteAdmission
        ],
        var mapper: Self.F,
        var classify: Self.G,
        controls: PreparedMemory,
    ) raises SchemaIssue -> Self:
        Self.audit_capture()
        var child_ast: SchemaAst
        try:
            child_ast = codec.ast().try_clone()
        except error:
            raise SchemaIssue.backing(error)
        var ast = SchemaAst.new(
            SchemaShape.sequence(
                child_ast^, policy.limits.collection, controls
            ),
            controls,
        )
        var validator = codec.has_validator()
        var default_validator = codec.has_default_validator()
        var writer = codec.has_writer()
        try:
            var slot = controls.reserve[
                _SequenceData[Self.C, Self.R, Self.Map, Self.Classify]
            ]()
            return Self(
                slot
                ^.initialize(
                    _SequenceData[Self.C, Self.R, Self.Map, Self.Classify](
                        codec^,
                        representation^,
                        resources^,
                        policy,
                        Self.Map(mapper^),
                        Self.Classify(classify^),
                        ast^,
                        validator,
                        default_validator,
                        writer,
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
        var resources: PreparedSequenceCodecResources[
            Self.C.A, Self.R.Cursor, Self.R.WriteAdmission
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
        return self.owner.value().validator

    def has_default_validator(self) -> Bool:
        return self.owner.value().default_validator

    def has_writer(self) -> Bool:
        return self.owner.value().writer_available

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
        comptime Handle = SequenceRunHandle[
            Self.C.A, Self.R.Cursor, Self.R.WriteAdmission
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
        if not data.default_validator:
            raise data.mapper(SchemaIssue(SchemaIssueKind.missing_validator))
        var policy = data.policy
        if context:
            policy = context.value().policy
            comptime if Self.C.Encoded == JsonValue:
                if context.value()._schema_policy:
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
            var child: Optional[ParseContext] = None
            try:
                if context:
                    child = context.value().child(IssueSegment.index(index))
            except issue:
                raise data.mapper(
                    _selected_at(context, data.resources.issues, index, issue^)
                )
            try:
                data.codec.validate_default_ref(items[index], child)
            except error:
                var classified = data.classify(error^)
                var issue: SchemaIssue
                try:
                    issue = classified^.take()
                except unrelated:
                    raise unrelated^
                raise data.mapper(
                    _selected_at(context, data.resources.issues, index, issue^)
                )
