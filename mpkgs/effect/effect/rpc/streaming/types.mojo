"""Typed stream schemas, injected provider capabilities and closed failures."""
from std.utils import Variant
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...core.computation import Effect, HasMemory
from ...core.outcome import Outcome
from ...memory.storage import PreparedMemory, MemoryError, SharedSlot
from ...encoding.owned import EncodingBytes
from ...encoding.frame_parts import FrameParts
from ...schema.codec_parts.boxed import BoxedPureCodec
from ...schema.json import JsonValue
from ...schema.context import ParseLimits
from ...schema.issue import SchemaIssue
from ..definition import (
    OperationId,
    RpcVersion,
    RpcCallId,
    RpcOperationKind,
    RpcOperationSpec,
)
from ..wire import RpcWireError, RpcEnvelopeKind


@fieldwise_init
struct RpcStreamEnvironment(HasMemory, Movable, UnsafeAuditedCapture):
    var controls: PreparedMemory

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.controls

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.controls.try_clone())


def retain_environment(
    value: RpcStreamEnvironment,
) raises MemoryError -> RpcStreamEnvironment:
    return value.try_clone()


trait RpcStreamSession(Deinitable, Movable):
    comptime Error: Movable & Deinitable

    def send(
        self, var frame: FrameParts
    ) -> Effect[NoneType, Self.Error, RpcStreamEnvironment]:
        ...

    def receive_frame(
        self,
    ) -> Effect[Optional[EncodingBytes], Self.Error, RpcStreamEnvironment]:
        ...

    def close(self) -> Effect[NoneType, Self.Error, RpcStreamEnvironment]:
        ...


trait RpcStreamConnector(Deinitable, Movable):
    comptime Error: Movable & Deinitable
    comptime Session: RpcStreamSession

    def open(
        self,
    ) -> Effect[SharedSlot[Self.Session], Self.Error, RpcStreamEnvironment]:
        ...


trait HasRpcStreamConnector:
    comptime Connector: RpcStreamConnector

    def rpc_stream_connector(ref self) -> ref[self] Self.Connector:
        ...


@fieldwise_init
struct RpcStreamOperation[
    Q: Movable & Deinitable,
    C: Movable & Deinitable,
    T: Movable & Deinitable,
    E: Movable & Deinitable,
](Movable, UnsafeAuditedCapture):
    var _spec: RpcOperationSpec
    var _request: BoxedPureCodec[Self.Q, JsonValue]
    var _chunk: BoxedPureCodec[Self.C, JsonValue]
    var _terminal: BoxedPureCodec[Self.T, JsonValue]
    var _error: BoxedPureCodec[Self.E, JsonValue]
    var _limits: ParseLimits

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Q]()
        require_owned_capture[Self.C]()
        require_owned_capture[Self.T]()
        require_owned_capture[Self.E]()

    @staticmethod
    def new(
        var id: OperationId,
        version: RpcVersion,
        var request: BoxedPureCodec[Self.Q, JsonValue],
        var chunk: BoxedPureCodec[Self.C, JsonValue],
        var terminal: BoxedPureCodec[Self.T, JsonValue],
        var error: BoxedPureCodec[Self.E, JsonValue],
        limits: ParseLimits,
    ) -> Self:
        return Self(
            RpcOperationSpec(id^, version, RpcOperationKind.Stream),
            request^,
            chunk^,
            terminal^,
            error^,
            limits,
        )

    def spec(ref self) -> ref[self] RpcOperationSpec:
        return self._spec

    def request_codec(ref self) -> ref[self] BoxedPureCodec[Self.Q, JsonValue]:
        return self._request

    def chunk_codec(ref self) -> ref[self] BoxedPureCodec[Self.C, JsonValue]:
        return self._chunk

    def terminal_codec(ref self) -> ref[self] BoxedPureCodec[Self.T, JsonValue]:
        return self._terminal

    def error_codec(ref self) -> ref[self] BoxedPureCodec[Self.E, JsonValue]:
        return self._error

    def limits(self) -> ParseLimits:
        return self._limits

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self._spec.try_clone(),
            self._request.try_clone(),
            self._chunk.try_clone(),
            self._terminal.try_clone(),
            self._error.try_clone(),
            self._limits,
        )

    def with_error_codec[
        F: Movable & Deinitable
    ](
        self, var error: BoxedPureCodec[F, JsonValue]
    ) raises MemoryError -> RpcStreamOperation[Self.Q, Self.C, Self.T, F]:
        return RpcStreamOperation[Self.Q, Self.C, Self.T, F](
            self._spec.try_clone(),
            self._request.try_clone(),
            self._chunk.try_clone(),
            self._terminal.try_clone(),
            error^,
            self._limits,
        )


struct RpcStreamSequence(Equatable, ImplicitlyCopyable):
    var _value: UInt64

    def __init__(out self, value: UInt64) raises RpcWireError:
        if value == 0:
            raise RpcWireError.invalid_sequence()
        self._value = value

    def __init__(out self, *, unsafe_nonzero: UInt64):
        self._value = unsafe_nonzero

    @staticmethod
    def first() -> Self:
        return Self(unsafe_nonzero=UInt64(1))

    def next(self) -> Optional[Self]:
        if self._value == UInt64.max:
            return None
        return Self(unsafe_nonzero=self._value + 1)

    def value(self) -> UInt64:
        return self._value

    def __eq__(self, other: Self) -> Bool:
        return self._value == other._value


@fieldwise_init
struct _Schema[tag: Int](Movable):
    var issue: SchemaIssue


@fieldwise_init
struct _Marker[tag: Int](ImplicitlyCopyable):
    pass


@fieldwise_init
struct _RequestUncertain[B: Movable & Deinitable](Movable):
    var call: Outcome[RpcCallId, MemoryError]
    var source: Self.B


@fieldwise_init
struct _AckUncertain[B: Movable & Deinitable](Movable):
    var call: Outcome[RpcCallId, MemoryError]
    var sequence: RpcStreamSequence
    var source: Self.B


@fieldwise_init
struct _CancelUncertain[B: Movable & Deinitable](Movable):
    var source: Self.B


@fieldwise_init
struct _SequenceMismatch(ImplicitlyCopyable):
    var expected: RpcStreamSequence
    var actual: RpcStreamSequence


@fieldwise_init
struct _AckRequired(ImplicitlyCopyable):
    var sequence: RpcStreamSequence


@fieldwise_init
struct _Domain[E: Movable & Deinitable](Movable):
    var error: Self.E


@fieldwise_init
struct _Transport[B: Movable & Deinitable](Movable):
    var error: Self.B


struct RpcStreamError[E: Movable & Deinitable, B: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    comptime Arm = Variant[
        MemoryError,
        _Domain[Self.E],
        _Schema[1],
        _Schema[2],
        _Schema[3],
        _Schema[4],
        RpcWireError,
        _Transport[Self.B],
        _RequestUncertain[Self.B],
        _AckUncertain[Self.B],
        _CancelUncertain[Self.B],
        _Marker[1],
        _Marker[2],
        _Marker[3],
        _Marker[4],
        _Marker[5],
        RpcEnvelopeKind,
        _Marker[6],
        _SequenceMismatch,
        _Marker[7],
        _AckRequired,
        _Marker[8],
        _Marker[9],
        _Marker[10],
        _Marker[11],
        _Marker[12],
        _Marker[13],
        _Marker[14],
    ]
    var _arm: Self.Arm

    def __init__(out self, var arm: Self.Arm):
        self._arm = arm^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()
        require_owned_capture[Self.B]()

    @staticmethod
    def memory(error: MemoryError) -> Self:
        return Self(error.copy())

    @staticmethod
    def domain(var error: Self.E) -> Self:
        return Self(_Domain[Self.E](error^))

    @staticmethod
    def request_schema(var issue: SchemaIssue) -> Self:
        return Self(_Schema[1](issue^))

    @staticmethod
    def chunk_schema(var issue: SchemaIssue) -> Self:
        return Self(_Schema[2](issue^))

    @staticmethod
    def terminal_schema(var issue: SchemaIssue) -> Self:
        return Self(_Schema[3](issue^))

    @staticmethod
    def error_schema(var issue: SchemaIssue) -> Self:
        return Self(_Schema[4](issue^))

    @staticmethod
    def wire(var error: RpcWireError) -> Self:
        return Self(error^)

    @staticmethod
    def transport(var error: Self.B) -> Self:
        return Self(_Transport[Self.B](error^))

    @staticmethod
    def request_uncertain(
        var call: Outcome[RpcCallId, MemoryError], var source: Self.B
    ) -> Self:
        return Self(_RequestUncertain[Self.B](call^, source^))

    @staticmethod
    def acknowledgement_uncertain(
        var call: Outcome[RpcCallId, MemoryError],
        sequence: RpcStreamSequence,
        var source: Self.B,
    ) -> Self:
        return Self(_AckUncertain[Self.B](call^, sequence, source^))

    @staticmethod
    def cancellation_uncertain(var source: Self.B) -> Self:
        return Self(_CancelUncertain[Self.B](source^))

    @staticmethod
    def unexpected_kind(var kind: RpcEnvelopeKind) -> Self:
        return Self(kind^)

    @staticmethod
    def sequence_mismatch(
        expected: RpcStreamSequence, actual: RpcStreamSequence
    ) -> Self:
        return Self(_SequenceMismatch(expected, actual))

    @staticmethod
    def acknowledgement_required(sequence: RpcStreamSequence) -> Self:
        return Self(_AckRequired(sequence))

    @staticmethod
    def disconnected() -> Self:
        return Self(_Marker[1]())

    @staticmethod
    def missing_frame() -> Self:
        return Self(_Marker[2]())

    @staticmethod
    def extra_frames() -> Self:
        return Self(_Marker[3]())

    @staticmethod
    def correlation_mismatch() -> Self:
        return Self(_Marker[4]())

    @staticmethod
    def operation_mismatch() -> Self:
        return Self(_Marker[5]())

    @staticmethod
    def missing_sequence() -> Self:
        return Self(_Marker[6]())

    @staticmethod
    def sequence_exhausted() -> Self:
        return Self(_Marker[7]())

    @staticmethod
    def no_acknowledgement_pending() -> Self:
        return Self(_Marker[8]())

    @staticmethod
    def concurrent_read() -> Self:
        return Self(_Marker[9]())

    @staticmethod
    def concurrent_acknowledgement() -> Self:
        return Self(_Marker[10]())

    @staticmethod
    def ended() -> Self:
        return Self(_Marker[11]())

    @staticmethod
    def cancelled() -> Self:
        return Self(_Marker[12]())

    @staticmethod
    def failed() -> Self:
        return Self(_Marker[13]())

    @staticmethod
    def input_consumed() -> Self:
        return Self(_Marker[14]())


@fieldwise_init
struct _Chunk[C: Movable & Deinitable](Movable):
    var sequence: RpcStreamSequence
    var value: Self.C

    def take(deinit self) -> Tuple[RpcStreamSequence, Self.C]:
        var sequence = self.sequence
        return sequence, self.value^


@fieldwise_init
struct _Terminal[T: Movable & Deinitable](Movable):
    var value: Self.T

    def take(deinit self) -> Self.T:
        return self.value^


struct RpcStreamItem[C: Movable & Deinitable, T: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    comptime Arm = Variant[_Chunk[Self.C], _Terminal[Self.T]]
    var _arm: Self.Arm

    def __init__(out self, var arm: Self.Arm):
        self._arm = arm^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.C]()
        require_owned_capture[Self.T]()

    @staticmethod
    def chunk(sequence: RpcStreamSequence, var value: Self.C) -> Self:
        return Self(_Chunk[Self.C](sequence, value^))

    @staticmethod
    def terminal(var value: Self.T) -> Self:
        return Self(_Terminal[Self.T](value^))

    def is_chunk(self) -> Bool:
        return self._arm.isa[_Chunk[Self.C]]()

    def into_chunk(deinit self) raises Self -> Tuple[RpcStreamSequence, Self.C]:
        if not self.is_chunk():
            raise self^
        return self._arm^.unwrap[_Chunk[Self.C]]().take()

    def into_terminal(deinit self) raises Self -> Self.T:
        if self.is_chunk():
            raise self^
        return self._arm^.unwrap[_Terminal[Self.T]]().take()
