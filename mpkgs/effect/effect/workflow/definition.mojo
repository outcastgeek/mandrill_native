"""Typed immutable workflow descriptions over the canonical Schema descriptors."""
from .codec import (
    WorkflowCodecError,
    encode_json,
    decode_json,
    encode_outcome as _encode_outcome,
    decode_outcome as _decode_outcome,
)
from .identity import WorkflowDefinitionId, WorkflowVersion
from .typed import WorkflowRegistration
from .types import EncodedWorkflowOutcome, HasWorkflowEngine
from ..schema.codec import RawPureCodec
from ..schema.ast import HasSchemaAst
from ..schema.codec_parts.boxed import BoxedPureCodec
from ..schema.json import JsonValue
from ..schema.context import ParseLimits
from ..schema.issue import SchemaIssue
from ..core.encoded import EncodedBytes
from ..core.outcome import Outcome
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..memory.storage import PreparedMemory, MemoryError, HasMemory


@fieldwise_init
struct WorkflowDefinition[
    Input: Movable & Deinitable,
    Value: Movable & Deinitable,
    Error: Movable & Deinitable,
](Movable, UnsafeAuditedCapture):
    comptime I = Self.Input
    comptime A = Self.Value
    comptime E = Self.Error
    var id: WorkflowDefinitionId
    var version: WorkflowVersion
    var input: BoxedPureCodec[Self.I, JsonValue]
    var success: BoxedPureCodec[Self.A, JsonValue]
    var error: BoxedPureCodec[Self.E, JsonValue]
    var compatibility: EncodedBytes
    var limits: ParseLimits
    var _controls: PreparedMemory

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.I]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()

    @staticmethod
    def new(
        var id: WorkflowDefinitionId,
        version: WorkflowVersion,
        var input: BoxedPureCodec[Self.I, JsonValue],
        var success: BoxedPureCodec[Self.A, JsonValue],
        var error: BoxedPureCodec[Self.E, JsonValue],
        var compatibility: EncodedBytes,
        limits: ParseLimits,
        controls: PreparedMemory,
    ) raises MemoryError -> Self:
        return Self(
            id^,
            version,
            input^,
            success^,
            error^,
            compatibility^,
            limits,
            controls.try_clone(),
        )

    @staticmethod
    def from_codecs[
        IC: RawPureCodec & HasSchemaAst,
        AC: RawPureCodec & HasSchemaAst,
        EC: RawPureCodec & HasSchemaAst,
    ](
        var id: WorkflowDefinitionId,
        version: WorkflowVersion,
        var input: IC,
        var success: AC,
        var error: EC,
        var compatibility: EncodedBytes,
        limits: ParseLimits,
        controls: PreparedMemory,
    ) raises MemoryError -> Self:
        comptime assert (
            IC.A == Self.I and AC.A == Self.A and EC.A == Self.E
        ), "workflow codecs must preserve exact I/A/E roles"
        comptime assert (
            IC.Encoded == JsonValue
            and AC.Encoded == JsonValue
            and EC.Encoded == JsonValue
        ), "workflow records use JSON"
        var inputs = BoxedPureCodec[Self.I, JsonValue].from_codec(
            input^, controls
        )
        var successes = BoxedPureCodec[Self.A, JsonValue].from_codec(
            success^, controls
        )
        var errors = BoxedPureCodec[Self.E, JsonValue].from_codec(
            error^, controls
        )
        return Self.new(
            id^,
            version,
            inputs^,
            successes^,
            errors^,
            compatibility^,
            limits,
            controls,
        )

    def try_clone(self) raises MemoryError -> Self:
        return Self.new(
            self.id.try_clone(),
            self.version,
            self.input.try_clone(),
            self.success.try_clone(),
            self.error.try_clone(),
            self.compatibility.try_clone(),
            self.limits,
            self._controls,
        )

    def encode_input(self, value: Self.I) raises SchemaIssue -> JsonValue:
        return self.input.encode_ref(value)

    def decode_success(self, value: JsonValue) raises SchemaIssue -> Self.A:
        return self.success.decode_ref(value)

    def decode_error(self, value: JsonValue) raises SchemaIssue -> Self.E:
        return self.error.decode_ref(value)

    def registration(
        self,
    ) raises MemoryError -> WorkflowRegistration[EncodedBytes]:
        return WorkflowRegistration[EncodedBytes](
            self.id.try_clone(), self.version, self.compatibility.try_clone()
        )

    def encode_input_bytes(
        self, value: Self.I
    ) raises WorkflowCodecError -> EncodedBytes:
        var encoded: JsonValue
        try:
            encoded = self.encode_input(value)
        except issue:
            raise WorkflowCodecError.schema(issue^)
        return encode_json(encoded, self.limits, self._controls)

    def decode_input_bytes(
        self, bytes: Span[mut=False, UInt8, _]
    ) raises WorkflowCodecError -> Self.I:
        var encoded = decode_json(bytes, self.limits, self._controls)
        try:
            return self.input.decode_ref(encoded)
        except issue:
            raise WorkflowCodecError.schema(issue^)

    def encode_outcome(
        self, outcome: Outcome[Self.A, Self.E]
    ) raises WorkflowCodecError -> EncodedWorkflowOutcome[EncodedBytes]:
        return _encode_outcome(
            outcome, self.success, self.error, self.limits, self._controls
        )

    def decode_outcome(
        self, recorded: EncodedWorkflowOutcome[EncodedBytes]
    ) raises WorkflowCodecError -> Outcome[Self.A, Self.E]:
        return _decode_outcome(
            recorded, self.success, self.error, self.limits, self._controls
        )

    def execute[
        BE: Movable & Deinitable,
        R: HasMemory & HasWorkflowEngine,
        C: Movable & Deinitable,
        body: def(C, var Self.I) thin -> Durable[
            Outcome[Self.A, Self.E], BE, R
        ],
    ](
        self,
        construction: EffectConstruction[
            WorkflowRunError[R.Engine.Error, BE], R
        ],
        var run: WorkflowRunId,
        var input: Self.I,
        var capture: C,
    ) -> Effect[
        WorkflowRunResult[Self.A, Self.E],
        WorkflowRunError[R.Engine.Error, BE],
        R,
    ]:
        comptime Executable = TypedWorkflowDefinition[
            Self.I, Self.A, Self.E, BE, R, C, body
        ]
        var executable: Executable
        try:
            executable = Executable.new(
                self.try_clone(), capture^, construction.memory()
            )
        except error:
            return .refused(error^, construction._on_memory)
        return executable.run(run^, input^, construction)

    def execute_resumable[
        BE: Movable & Deinitable,
        R: HasMemory & HasWorkflowEngine,
        C: Movable & Deinitable,
        body: def(C, var Self.I) thin -> Durable[
            WorkflowStep[Self.A, Self.E], BE, R
        ],
    ](
        self,
        construction: EffectConstruction[
            WorkflowRunError[R.Engine.Error, BE], R
        ],
        var run: WorkflowRunId,
        var input: Self.I,
        var capture: C,
    ) -> Effect[
        WorkflowRunResult[Self.A, Self.E],
        WorkflowRunError[R.Engine.Error, BE],
        R,
    ]:
        comptime Executable = ResumableWorkflowDefinition[
            Self.I, Self.A, Self.E, BE, R, C, body
        ]
        var executable: Executable
        try:
            executable = Executable.new(
                self.try_clone(), capture^, construction.memory()
            )
        except error:
            return .refused(error^, construction._on_memory)
        return executable.run(run^, input^, construction)


from ..core.computation import Effect, EffectConstruction
from .durable import Durable
from .identity import WorkflowRunId
from .execution import (
    WorkflowRunResult,
    WorkflowRunError,
    WorkflowStep,
    TypedWorkflowDefinition,
    ResumableWorkflowDefinition,
)
