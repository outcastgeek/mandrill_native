"""Owned record directions with preadmitted backing and canonical typed graphs."""
from .effect_state import (
    RecordBacking,
    RecordState,
    FieldRef,
    ErrorPolicy,
    PreparedRecordOperationPool,
    RecordBuilderStack,
    RecordDiagnostics,
)
from .effect_fields import EffectRecordFields, RecordNames
from .pure import RecordResources, RecordUnit
from ..prepared_codec import PreparedCodec
from ..context import ParseContext, ParsePolicy
from ..ast import SchemaAst
from ..owned_writer import JsonWriter
from ..issue import SchemaIssue, SchemaIssueKind
from ..collections.operation import OperationHandle, _OperationCell
from ..prepared_array import PreparedJsonArrayPool
from ..variants.budget import Budget
from ...core.computation import Effect, EffectConstruction, HasMemory, Exit
from ...core.outcome import Outcome, FailureReason
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...memory.storage import (
    MemoryError,
    SharedSlot,
    PoolLease,
    Reservation,
    PreparedMemory,
)
from ...memory.admission import BoundedExit, BoundedFailureReason


trait RecordCodecDescription(PreparedCodec):
    comptime F: EffectRecordFields
    comptime B: RecordBacking
    comptime P: ErrorPolicy

    def field_definitions(ref self) -> ref[self] SharedSlot[Self.F]:
        ...

    def error_policy(ref self) -> ref[self] SharedSlot[Self.P]:
        ...

    def operation_pool(
        ref self,
    ) -> ref[self] Optional[PreparedRecordOperationPool[Self.Error, Self.B]]:
        ...

    def record_resources(ref self) -> ref[self] RecordResources:
        ...

    def record_backing(ref self) -> ref[self] Self.B:
        ...

    def selected_policy(self) -> ParsePolicy:
        ...

    def construct(self, var fields: Self.F.Values) -> Self.A:
        ...

    def split(self, var value: Self.A) -> Self.F.Values:
        ...


@fieldwise_init
struct PreparedEffectRecordCodec[
    T: Movable & Deinitable,
    Fields: EffectRecordFields,
    K: def(var Fields.Values) -> T,
    S: def(var T) -> Fields.Values,
    Policy: ErrorPolicy,
    Backing: RecordBacking,
    ordinary: Bool = False,
](RecordCodecDescription, UnsafeAuditedCapture):
    comptime F = Self.Fields
    comptime P = Self.Policy
    comptime B = Self.Backing
    comptime A = Self.T
    comptime Encoded = Self.B.Encoded
    comptime Error = Self.P.Error
    comptime DecodeEnv = Self.F.DecodeEnv
    comptime EncodeEnv = Self.F.EncodeEnv
    var fields: SharedSlot[Self.F]
    var constructor: SharedSlot[Self.K]
    var splitter: SharedSlot[Self.S]
    var errors: SharedSlot[Self.P]
    var backing: Self.B
    var operations: Optional[PreparedRecordOperationPool[Self.Error, Self.B]]
    var resources: RecordResources
    var policy: ParsePolicy
    var _ast: SchemaAst

    def field_definitions(ref self) -> ref[self] SharedSlot[Self.F]:
        return self.fields

    def error_policy(ref self) -> ref[self] SharedSlot[Self.P]:
        return self.errors

    def operation_pool(
        ref self,
    ) -> ref[self] Optional[PreparedRecordOperationPool[Self.Error, Self.B]]:
        return self.operations

    def record_resources(ref self) -> ref[self] RecordResources:
        return self.resources

    def record_backing(ref self) -> ref[self] Self.B:
        return self.backing

    def selected_policy(self) -> ParsePolicy:
        return self.policy

    def construct(self, var fields: Self.F.Values) -> Self.T:
        return self.constructor.value()(fields^)

    def split(self, var value: Self.T) -> Self.F.Values:
        return self.splitter.value()(value^)

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()
        require_owned_capture[Self.F]()
        require_owned_capture[Self.K]()
        require_owned_capture[Self.S]()
        require_owned_capture[Self.P]()
        require_owned_capture[Self.B]()

    def try_clone(self) raises MemoryError -> Self:
        var operations: Optional[
            PreparedRecordOperationPool[Self.Error, Self.B]
        ] = None
        if self.operations:
            operations = self.operations.value().try_clone()
        return Self(
            self.fields.try_clone(),
            self.constructor.try_clone(),
            self.splitter.try_clone(),
            self.errors.try_clone(),
            self.backing.try_clone(),
            operations^,
            self.resources.try_clone(),
            self.policy,
            self._ast.try_clone(),
        )

    def ast(ref self) -> ref[self] SchemaAst:
        return self._ast

    def has_validator(self) -> Bool:
        return Self.ordinary or self.fields.value().has_validator()

    def has_default_validator(self) -> Bool:
        return not Self.ordinary and self.fields.value().has_default_validator()

    def has_writer(self) -> Bool:
        return self.fields.value().has_writer()

    def map_schema_issue(self, var issue: SchemaIssue) -> Self.Error:
        return self.errors.value().map(issue^)

    def validate_default_ref(
        self, value: Self.T, mut context: Optional[ParseContext]
    ) raises Self.Error:
        if not self.has_default_validator():
            raise self.map_schema_issue(
                SchemaIssue(SchemaIssueKind.missing_validator)
            )
        comptime assert Self.F.Error == Self.Error
        if context:
            try:
                context.value().visit()
            except issue:
                raise self.map_schema_issue(issue^)
        try:
            self.fields.value().validate_borrowed(
                value, context, self.resources, self.errors
            )
        except error:
            raise rebind_var[Self.Error](error^)

    def decode(
        self,
        var value: Self.Encoded,
        var context: Optional[ParseContext],
        construction: EffectConstruction[Self.Error, Self.DecodeEnv],
    ) -> Effect[Self.T, Self.Error, Self.DecodeEnv]:
        comptime assert Self.F.Error == Self.Error
        comptime assert Self.F.Encoded == Self.Encoded
        comptime Result = Effect[Self.T, Self.Error, Self.DecodeEnv]
        try:
            var initial = _DecodeRoot[Self](self.try_clone(), value^, context^)
            var next = _RunDecode[Self](
                self.try_clone(), construction.try_clone()
            )
            var ready = Effect[
                OperationHandle[RecordState[Self.B]], Self.Error, Self.DecodeEnv
            ].leaf_once_bounded_with_storage[
                _DecodeRoot[Self], 0, _admit_decode[Self]
            ](
                construction, initial^
            )
            return ready^.flat_map_with_storage[
                _RunDecode[Self], Self.T, _run_decode[Self]
            ](construction, next^)
        except error:
            return Result.construction_refused(construction, error^)

    def encode(
        self,
        var value: Self.T,
        var context: Optional[ParseContext],
        construction: EffectConstruction[Self.Error, Self.EncodeEnv],
    ) -> Effect[Self.Encoded, Self.Error, Self.EncodeEnv]:
        return self._encode_direction[0](value^, context^, None, construction)

    def validate(
        self,
        var value: Self.T,
        var context: Optional[ParseContext],
        construction: EffectConstruction[Self.Error, Self.EncodeEnv],
    ) -> Effect[Self.T, Self.Error, Self.EncodeEnv]:
        return self._encode_direction[1](value^, context^, None, construction)

    def write(
        self,
        var value: Self.T,
        var writer: JsonWriter,
        construction: EffectConstruction[Self.Error, Self.EncodeEnv],
    ) -> Effect[JsonWriter, Self.Error, Self.EncodeEnv]:
        return self._encode_direction[2](
            value^, None, Optional(writer^), construction
        )

    def _encode_direction[
        direction: Int
    ](
        self,
        var value: Self.T,
        var context: Optional[ParseContext],
        var writer: Optional[JsonWriter],
        construction: EffectConstruction[Self.Error, Self.EncodeEnv],
    ) -> Effect[_Output[Self, direction], Self.Error, Self.EncodeEnv]:
        comptime Result = Effect[
            _Output[Self, direction], Self.Error, Self.EncodeEnv
        ]
        try:
            var initial = _EncodeRoot[Self, direction](
                self.try_clone(), value^, context^, writer^
            )
            var next = _RunEncode[Self, direction](
                self.try_clone(), construction.try_clone()
            )
            var ready = Effect[
                _EncodeReady[Self], Self.Error, Self.EncodeEnv
            ].leaf_once_bounded_with_storage[
                _EncodeRoot[Self, direction], 0, _admit_encode[Self, direction]
            ](
                construction, initial^
            )
            return ready^.flat_map_with_storage[
                _RunEncode[Self, direction],
                _Output[Self, direction],
                _run_encode[Self, direction],
            ](construction, next^)
        except error:
            return Result.construction_refused(construction, error^)


comptime _Output[
    C: RecordCodecDescription, direction: Int
] = C.Encoded if direction == 0 else (C.A if direction == 1 else JsonWriter)


def _metadata[
    C: RecordCodecDescription
](codec: C) raises SchemaIssue -> Tuple[RecordResources, C.B]:
    try:
        return (
            codec.record_resources().try_clone(),
            codec.record_backing().try_clone(),
        )
    except error:
        raise SchemaIssue.backing(error)


def _prepared_owners[
    X: Movable & Deinitable, B: RecordBacking
](
    pool: PreparedRecordOperationPool[X, B],
    count: Int,
    issues: PreparedJsonArrayPool[SchemaIssue],
) raises SchemaIssue -> Tuple[
    PoolLease[_OperationCell[RecordState[B]]], RecordBuilderStack
]:
    try:
        var row = pool.pool.reserve()
        var builders = pool.reserve_builders(count, issues)
        return row^, builders^
    except error:
        raise SchemaIssue.backing(error)


def _ordinary_owners[
    B: RecordBacking
](memory: PreparedMemory, count: Int) raises SchemaIssue -> Tuple[
    Reservation[_OperationCell[RecordState[B]]], RecordBuilderStack
]:
    try:
        var row = OperationHandle[RecordState[B]].reserve_ordinary(memory)
        var builders = RecordBuilderStack.ordinary(count, memory)
        return row^, builders^
    except error:
        raise SchemaIssue.backing(error)


@fieldwise_init
struct _DecodeRoot[C: RecordCodecDescription](Movable, UnsafeAuditedCapture):
    var codec: Self.C
    var input: Self.C.Encoded
    var context: Optional[ParseContext]

    def into_parts(
        deinit self,
    ) -> Tuple[Self.C, Self.C.Encoded, Optional[ParseContext]]:
        return self.codec^, self.input^, self.context^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.C]()
        require_owned_capture[Self.C.Encoded]()


def _admit_decode[
    C: RecordCodecDescription
](var capture: _DecodeRoot[C], mut environment: C.DecodeEnv) -> BoundedExit[
    OperationHandle[RecordState[C.B]], C.Error, 0
]:
    var codec, input_value, context = capture^.into_parts()
    comptime assert C.B.Encoded == C.Encoded
    comptime Result = BoundedExit[OperationHandle[RecordState[C.B]], C.Error, 0]
    var policy = codec.selected_policy()
    if context:
        policy = context.value().policy
    policy.unknown_fields = codec.selected_policy().unknown_fields
    try:
        var resources, backing = _metadata(codec)
        var diagnostics = resources.diagnostics(context)
        var builders: RecordBuilderStack
        if codec.operation_pool():
            var row, selected_builders = _prepared_owners(
                codec.operation_pool().value(),
                max(
                    0, codec.field_definitions().value().count() - 1
                ) if policy.errors.accumulate else 0,
                resources.issue_entries.value(),
            )
            builders = selected_builders^
            var budget = Budget.new(context, policy)
            var names = RecordNames(
                Pointer(to=codec.field_definitions().value()), False
            )
            var input = backing.read(
                rebind_var[C.B.Encoded](input_value^), policy, names, resources
            )
            var state = RecordState[C.B](
                backing^,
                Optional(input^),
                None,
                None,
                builders^,
                context^,
                policy,
                budget^,
                resources^,
                diagnostics^,
            )
            return Result.success(
                codec.operation_pool().value().pool.publish(row^, state^)
            )
        var reserved, selected_builders = _ordinary_owners[C.B](
            environment.memory(),
            max(
                0, codec.field_definitions().value().count() - 1
            ) if policy.errors.accumulate else 0,
        )
        builders = selected_builders^
        var budget = Budget.new(context, policy)
        var names = RecordNames(
            Pointer(to=codec.field_definitions().value()), False
        )
        var input = backing.read(
            rebind_var[C.B.Encoded](input_value^), policy, names, resources
        )
        var state = RecordState[C.B](
            backing^,
            Optional(input^),
            None,
            None,
            builders^,
            context^,
            policy,
            budget^,
            resources^,
            diagnostics^,
        )
        return Result.success(
            OperationHandle[RecordState[C.B]].publish_ordinary(
                reserved^, state^
            )
        )
    except issue:
        return Result.failure(
            BoundedFailureReason[C.Error, 0].expected(
                codec.map_schema_issue(issue^)
            )
        )


@fieldwise_init
struct _RunDecode[C: RecordCodecDescription](Movable, UnsafeAuditedCapture):
    var codec: Self.C
    var construction: EffectConstruction[Self.C.Error, Self.C.DecodeEnv]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.C]()


def _finish_decode[
    C: RecordCodecDescription
](
    capture: _RunDecode[C],
    var values: Outcome[C.F.Values, SchemaIssue],
    mut environment: C.DecodeEnv,
) -> Effect[C.A, C.Error, C.DecodeEnv]:
    var fields: C.F.Values
    try:
        fields = values^.take()
    except issue:
        return Effect[C.A, C.Error, C.DecodeEnv].from_exit_once_with_storage(
            capture.construction,
            Exit[C.A, C.Error].failure(
                FailureReason[C.Error].expected(
                    capture.codec.map_schema_issue(issue^)
                )
            ),
        )
    var value = capture.codec.construct(fields^)
    return Effect[C.A, C.Error, C.DecodeEnv].from_result_once_with_storage(
        capture.construction, Outcome[C.A, C.Error].success(value^)
    )


def _run_decode[
    C: RecordCodecDescription
](
    capture: _RunDecode[C],
    var handle: OperationHandle[RecordState[C.B]],
    mut environment: C.DecodeEnv,
) -> Effect[C.A, C.Error, C.DecodeEnv]:
    comptime assert C.F.Error == C.Error
    comptime assert C.F.DecodeEnv == C.DecodeEnv
    try:
        var descriptor = FieldRef[C.F].root(capture.codec.field_definitions())
        var after = _RunDecode[C](
            capture.codec.try_clone(), capture.construction.try_clone()
        )
        var program = rebind_var[
            Effect[Outcome[C.F.Values, SchemaIssue], C.Error, C.DecodeEnv]
        ](
            capture.codec.field_definitions()
            .value()
            .decode(
                descriptor,
                handle,
                capture.codec.error_policy(),
                rebind[EffectConstruction[C.F.Error, C.F.DecodeEnv]](
                    capture.construction
                ),
            )
        )
        return program^.flat_map_with_storage[
            _RunDecode[C], C.A, _finish_decode[C]
        ](capture.construction, after^)
    except error:
        return Effect[C.A, C.Error, C.DecodeEnv].construction_refused(
            capture.construction, error^
        )


@fieldwise_init
struct _EncodeReady[C: RecordCodecDescription](Movable, UnsafeAuditedCapture):
    var handle: OperationHandle[RecordState[Self.C.B]]
    var values: Self.C.F.PreparedValues

    def into_parts(
        deinit self,
    ) -> Tuple[OperationHandle[RecordState[Self.C.B]], Self.C.F.PreparedValues]:
        return self.handle^, self.values^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.C]()
        require_owned_capture[Self.C.F.PreparedValues]()


@fieldwise_init
struct _EncodeRoot[C: RecordCodecDescription, direction: Int](
    Movable, UnsafeAuditedCapture
):
    var codec: Self.C
    var input: Self.C.A
    var context: Optional[ParseContext]
    var writer: Optional[JsonWriter]

    def into_parts(
        deinit self,
    ) -> Tuple[Self.C, Self.C.A, Optional[ParseContext], Optional[JsonWriter]]:
        return self.codec^, self.input^, self.context^, self.writer^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.C]()
        require_owned_capture[Self.C.A]()


def _admit_encode[
    C: RecordCodecDescription, direction: Int
](
    var capture: _EncodeRoot[C, direction], mut environment: C.EncodeEnv
) -> BoundedExit[_EncodeReady[C], C.Error, 0]:
    var codec, input_value, context, writer = capture^.into_parts()
    comptime Result = BoundedExit[_EncodeReady[C], C.Error, 0]
    if direction == 1 and not codec.has_validator():
        return Result.failure(
            BoundedFailureReason[C.Error, 0].expected(
                codec.map_schema_issue(
                    SchemaIssue(SchemaIssueKind.missing_validator)
                )
            )
        )
    if direction == 2 and not codec.has_writer():
        return Result.failure(
            BoundedFailureReason[C.Error, 0].expected(
                codec.map_schema_issue(
                    SchemaIssue(SchemaIssueKind.missing_writer)
                )
            )
        )
    var policy = codec.selected_policy()
    if context:
        policy = context.value().policy
    var builder_count = (
        max(
            0, codec.field_definitions().value().count() - 1
        ) if policy.errors.accumulate
        and direction != 2 else 0
    )
    try:
        var resources, backing = _metadata(codec)
        var diagnostics: RecordDiagnostics
        comptime if direction == 2:
            if not writer:
                raise SchemaIssue(SchemaIssueKind.invalid_definition)
            diagnostics = RecordDiagnostics.writer(writer.value())
        else:
            diagnostics = resources.diagnostics(context)
        var builders: RecordBuilderStack
        if codec.operation_pool():
            var row, selected_builders = _prepared_owners(
                codec.operation_pool().value(),
                builder_count,
                resources.issue_entries.value(),
            )
            builders = selected_builders^
            var budget = Budget.new(context, policy)
            var output: Optional[C.B.Output] = None
            comptime if direction == 0:
                var guaranteed = RecordNames(
                    Pointer(to=codec.field_definitions().value()), True
                )
                output = backing.output(
                    guaranteed,
                    codec.field_definitions().value().count(),
                    policy,
                )
            elif direction == 2:
                writer.value().begin_object()
            var fields = codec.split(input_value^)
            var values = (
                codec.field_definitions()
                .value()
                .prepare_values(fields^, context, resources)
            )
            var state = RecordState[C.B](
                backing^,
                None,
                output^,
                writer^,
                builders^,
                context^,
                policy,
                budget^,
                resources^,
                diagnostics^,
            )
            var handle = (
                codec.operation_pool().value().pool.publish(row^, state^)
            )
            return Result.success(_EncodeReady[C](handle^, values^))
        var reserved, selected_builders = _ordinary_owners[C.B](
            environment.memory(), builder_count
        )
        builders = selected_builders^
        var budget = Budget.new(context, policy)
        var output: Optional[C.B.Output] = None
        comptime if direction == 0:
            var guaranteed = RecordNames(
                Pointer(to=codec.field_definitions().value()), True
            )
            output = backing.output(
                guaranteed, codec.field_definitions().value().count(), policy
            )
        elif direction == 2:
            writer.value().begin_object()
        var fields = codec.split(input_value^)
        var values = (
            codec.field_definitions()
            .value()
            .prepare_values(fields^, context, resources)
        )
        var state = RecordState[C.B](
            backing^,
            None,
            output^,
            writer^,
            builders^,
            context^,
            policy,
            budget^,
            resources^,
            diagnostics^,
        )
        var handle = OperationHandle[RecordState[C.B]].publish_ordinary(
            reserved^, state^
        )
        return Result.success(_EncodeReady[C](handle^, values^))
    except issue:
        return Result.failure(
            BoundedFailureReason[C.Error, 0].expected(
                codec.map_schema_issue(issue^)
            )
        )


@fieldwise_init
struct _RunEncode[C: RecordCodecDescription, direction: Int](
    Movable, UnsafeAuditedCapture
):
    var codec: Self.C
    var construction: EffectConstruction[Self.C.Error, Self.C.EncodeEnv]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.C]()


@fieldwise_init
struct _FinishEncode[C: RecordCodecDescription, direction: Int](
    Movable, UnsafeAuditedCapture
):
    var codec: Self.C
    var handle: OperationHandle[RecordState[Self.C.B]]
    var construction: EffectConstruction[Self.C.Error, Self.C.EncodeEnv]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.C]()


def _finish_encoded[
    C: RecordCodecDescription
](
    capture: _FinishEncode[C, 0],
    var result: Outcome[RecordUnit, SchemaIssue],
    mut environment: C.EncodeEnv,
) -> Effect[C.Encoded, C.Error, C.EncodeEnv]:
    comptime assert C.B.Encoded == C.Encoded
    try:
        _ = result^.take()
    except issue:
        return Effect[
            C.Encoded, C.Error, C.EncodeEnv
        ].from_result_once_with_storage(
            capture.construction,
            Outcome[C.Encoded, C.Error].failure(
                capture.codec.map_schema_issue(issue^)
            ),
        )
    try:
        var access = capture.handle.access()
        var output = access.state.value().output.take()
        var encoded = access.state.value().backing.finish(output^)
        return Effect[
            C.Encoded, C.Error, C.EncodeEnv
        ].from_result_once_with_storage(
            capture.construction,
            Outcome[C.Encoded, C.Error].success(
                rebind_var[C.Encoded](encoded^)
            ),
        )
    except issue:
        return Effect[
            C.Encoded, C.Error, C.EncodeEnv
        ].from_result_once_with_storage(
            capture.construction,
            Outcome[C.Encoded, C.Error].failure(
                capture.codec.map_schema_issue(issue^)
            ),
        )


def _finish_validated[
    C: RecordCodecDescription
](
    capture: _FinishEncode[C, 1],
    var result: Outcome[C.F.Values, SchemaIssue],
    mut environment: C.EncodeEnv,
) -> Effect[C.A, C.Error, C.EncodeEnv]:
    try:
        var values = result^.take()
        var value = capture.codec.construct(values^)
        return Effect[C.A, C.Error, C.EncodeEnv].from_result_once_with_storage(
            capture.construction, Outcome[C.A, C.Error].success(value^)
        )
    except issue:
        return Effect[C.A, C.Error, C.EncodeEnv].from_result_once_with_storage(
            capture.construction,
            Outcome[C.A, C.Error].failure(
                capture.codec.map_schema_issue(issue^)
            ),
        )


def _finish_written[
    C: RecordCodecDescription
](
    capture: _FinishEncode[C, 2],
    var result: RecordUnit,
    mut environment: C.EncodeEnv,
) -> Effect[JsonWriter, C.Error, C.EncodeEnv]:
    try:
        var access = capture.handle.access()
        var writer = access.state.value().writer.take()
        writer.end_object()
        return Effect[
            JsonWriter, C.Error, C.EncodeEnv
        ].from_result_once_with_storage(
            capture.construction, Outcome[JsonWriter, C.Error].success(writer^)
        )
    except issue:
        return Effect[
            JsonWriter, C.Error, C.EncodeEnv
        ].from_result_once_with_storage(
            capture.construction,
            Outcome[JsonWriter, C.Error].failure(
                capture.codec.map_schema_issue(issue^)
            ),
        )


def _run_encode[
    C: RecordCodecDescription, direction: Int
](
    capture: _RunEncode[C, direction],
    var ready: _EncodeReady[C],
    mut environment: C.EncodeEnv,
) -> Effect[_Output[C, direction], C.Error, C.EncodeEnv]:
    var ready_handle, ready_values = ready^.into_parts()
    comptime assert C.F.Error == C.Error
    comptime assert C.F.EncodeEnv == C.EncodeEnv
    comptime Result = Effect[_Output[C, direction], C.Error, C.EncodeEnv]
    try:
        var descriptor = FieldRef[C.F].root(capture.codec.field_definitions())
        var after = _FinishEncode[C, direction](
            capture.codec.try_clone(),
            ready_handle.try_clone(),
            capture.construction.try_clone(),
        )
        comptime if direction == 0:
            var program = rebind_var[
                Effect[Outcome[RecordUnit, SchemaIssue], C.Error, C.EncodeEnv]
            ](
                capture.codec.field_definitions()
                .value()
                .encode(
                    descriptor,
                    ready_values^,
                    ready_handle,
                    capture.codec.error_policy(),
                    rebind[EffectConstruction[C.F.Error, C.F.EncodeEnv]](
                        capture.construction
                    ),
                )
            )
            return rebind_var[Result](
                program
                ^.flat_map_with_storage[
                    _FinishEncode[C, 0], C.Encoded, _finish_encoded[C]
                ](capture.construction, rebind_var[_FinishEncode[C, 0]](after^))
            )
        elif direction == 1:
            var program = rebind_var[
                Effect[Outcome[C.F.Values, SchemaIssue], C.Error, C.EncodeEnv]
            ](
                capture.codec.field_definitions()
                .value()
                .validate(
                    descriptor,
                    ready_values^,
                    ready_handle,
                    capture.codec.error_policy(),
                    rebind[EffectConstruction[C.F.Error, C.F.EncodeEnv]](
                        capture.construction
                    ),
                )
            )
            return rebind_var[Result](
                program
                ^.flat_map_with_storage[
                    _FinishEncode[C, 1], C.A, _finish_validated[C]
                ](capture.construction, rebind_var[_FinishEncode[C, 1]](after^))
            )
        else:
            var program = rebind_var[Effect[RecordUnit, C.Error, C.EncodeEnv]](
                capture.codec.field_definitions()
                .value()
                .write(
                    descriptor,
                    ready_values^,
                    ready_handle,
                    capture.codec.error_policy(),
                    rebind[EffectConstruction[C.F.Error, C.F.EncodeEnv]](
                        capture.construction
                    ),
                )
            )
            return rebind_var[Result](
                program
                ^.flat_map_with_storage[
                    _FinishEncode[C, 2], JsonWriter, _finish_written[C]
                ](capture.construction, rebind_var[_FinishEncode[C, 2]](after^))
            )
    except error:
        return Result.construction_refused(capture.construction, error^)
