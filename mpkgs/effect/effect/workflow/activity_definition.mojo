"""Named activity codec boundaries keep domain outcomes distinct from run errors."""
from .codec import WorkflowCodecError, encode_outcome, decode_outcome
from .identity import WorkflowActivityId
from .types import EncodedWorkflowOutcome
from ..schema.codec import RawPureCodec
from ..schema.ast import HasSchemaAst
from ..schema.codec_parts.boxed import BoxedPureCodec
from ..schema.json import JsonValue
from ..schema.context import ParseLimits
from ..core.encoded import EncodedBytes
from ..core.outcome import Outcome
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..memory.storage import PreparedMemory, MemoryError


@fieldwise_init
struct WorkflowActivity[
    Value: Movable & Deinitable, Error: Movable & Deinitable
](Movable, UnsafeAuditedCapture):
    comptime A = Self.Value
    comptime E = Self.Error
    var id: WorkflowActivityId
    var success: BoxedPureCodec[Self.A, JsonValue]
    var error: BoxedPureCodec[Self.E, JsonValue]
    var limits: ParseLimits
    var _controls: PreparedMemory

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()

    @staticmethod
    def new(
        var id: WorkflowActivityId,
        var success: BoxedPureCodec[Self.A, JsonValue],
        var error: BoxedPureCodec[Self.E, JsonValue],
        limits: ParseLimits,
        controls: PreparedMemory,
    ) raises MemoryError -> Self:
        return Self(id^, success^, error^, limits, controls.try_clone())

    @staticmethod
    def from_codecs[
        AC: RawPureCodec & HasSchemaAst, EC: RawPureCodec & HasSchemaAst
    ](
        var id: WorkflowActivityId,
        var success: AC,
        var error: EC,
        limits: ParseLimits,
        controls: PreparedMemory,
    ) raises MemoryError -> Self:
        comptime assert (
            AC.A == Self.A and EC.A == Self.E
        ), "activity codecs must preserve domain A/E"
        comptime assert (
            AC.Encoded == JsonValue and EC.Encoded == JsonValue
        ), "activity records use JSON"
        var successes = BoxedPureCodec[Self.A, JsonValue].from_codec(
            success^, controls
        )
        var errors = BoxedPureCodec[Self.E, JsonValue].from_codec(
            error^, controls
        )
        return Self.new(id^, successes^, errors^, limits, controls)

    def try_clone(self) raises MemoryError -> Self:
        return Self.new(
            self.id.try_clone(),
            self.success.try_clone(),
            self.error.try_clone(),
            self.limits,
            self._controls,
        )

    def encode(
        self, outcome: Outcome[Self.A, Self.E]
    ) raises WorkflowCodecError -> EncodedWorkflowOutcome[EncodedBytes]:
        return encode_outcome(
            outcome, self.success, self.error, self.limits, self._controls
        )

    def decode(
        self, recorded: EncodedWorkflowOutcome[EncodedBytes]
    ) raises WorkflowCodecError -> Outcome[Self.A, Self.E]:
        return decode_outcome(
            recorded, self.success, self.error, self.limits, self._controls
        )
