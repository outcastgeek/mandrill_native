"""Closed native, protocol, capacity and lifecycle WebSocket failures."""
from std.utils import Variant
from ..core.outcome import Defect
from ..core.capture import UnsafeAuditedCapture
from ..memory.storage import MemoryError
from .metadata import WebSocketProtocolError


@fieldwise_init
struct _Connect(ImplicitlyCopyable, Movable):
    pass


@fieldwise_init
struct _Send(ImplicitlyCopyable, Movable):
    pass


@fieldwise_init
struct _Receive(ImplicitlyCopyable, Movable):
    pass


@fieldwise_init
struct _Close(ImplicitlyCopyable, Movable):
    pass


@fieldwise_init
struct _Abort(ImplicitlyCopyable, Movable):
    pass


@fieldwise_init
struct _Dispose(ImplicitlyCopyable, Movable):
    pass


comptime _Operation = Variant[
    _Connect, _Send, _Receive, _Close, _Abort, _Dispose
]


@fieldwise_init
struct WebSocketOperation(Equatable, ImplicitlyCopyable, Movable, Writable):
    var _arm: _Operation
    comptime Connect = Self(_Operation(_Connect()))
    comptime Send = Self(_Operation(_Send()))
    comptime Receive = Self(_Operation(_Receive()))
    comptime Close = Self(_Operation(_Close()))
    comptime Abort = Self(_Operation(_Abort()))
    comptime Dispose = Self(_Operation(_Dispose()))

    def code(self) -> Int:
        if self._arm.isa[_Connect]():
            return 0
        if self._arm.isa[_Send]():
            return 1
        if self._arm.isa[_Receive]():
            return 2
        if self._arm.isa[_Close]():
            return 3
        if self._arm.isa[_Abort]():
            return 4
        return 5

    def __eq__(self, other: Self) -> Bool:
        return self.code() == other.code()

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.code())


@fieldwise_init
struct _UnexpectedContinuation(ImplicitlyCopyable, Movable):
    pass


@fieldwise_init
struct _UnexpectedMessageStart(ImplicitlyCopyable, Movable):
    pass


@fieldwise_init
struct _InvalidUtf8(ImplicitlyCopyable, Movable):
    pass


@fieldwise_init
struct _FragmentAfterClose(ImplicitlyCopyable, Movable):
    pass


comptime _Invalid = Variant[
    _UnexpectedContinuation,
    _UnexpectedMessageStart,
    _InvalidUtf8,
    _FragmentAfterClose,
]


@fieldwise_init
struct InvalidWebSocketMessage(
    Equatable, ImplicitlyCopyable, Movable, Writable
):
    var _arm: _Invalid
    comptime UnexpectedContinuation = Self(_Invalid(_UnexpectedContinuation()))
    comptime UnexpectedMessageStart = Self(_Invalid(_UnexpectedMessageStart()))
    comptime InvalidUtf8 = Self(_Invalid(_InvalidUtf8()))
    comptime FragmentAfterClose = Self(_Invalid(_FragmentAfterClose()))

    def code(self) -> Int:
        if self._arm.isa[_UnexpectedContinuation]():
            return 0
        if self._arm.isa[_UnexpectedMessageStart]():
            return 1
        if self._arm.isa[_InvalidUtf8]():
            return 2
        return 3

    def __eq__(self, other: Self) -> Bool:
        return self.code() == other.code()

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.code())


struct WebSocketTransportError(Movable, UnsafeAuditedCapture, Writable):
    var _arm: Variant[Defect, MemoryError]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, var arm: Variant[Defect, MemoryError]):
        self._arm = arm^

    @staticmethod
    def defect(var cause: Defect) -> Self:
        return Self(Variant[Defect, MemoryError](cause^))

    @staticmethod
    def memory(var error: MemoryError) -> Self:
        return Self(Variant[Defect, MemoryError](error^))

    @staticmethod
    def from_defect(var cause: Defect) -> Self:
        return Self.defect(cause^)

    @staticmethod
    def from_memory(var error: MemoryError) -> Self:
        return Self.memory(error^)

    def memory_error(self) -> Optional[MemoryError]:
        if self._arm.isa[MemoryError]():
            return self._arm[MemoryError].copy()
        return None

    def into_parts(deinit self) -> Variant[Defect, MemoryError]:
        return self._arm^

    def write_to(self, mut writer: Some[Writer]):
        if self._arm.isa[MemoryError]():
            writer.write(
                "WebSocketTransportError.Memory(", self._arm[MemoryError], ")"
            )
        else:
            writer.write(
                "WebSocketTransportError.Defect(", self._arm[Defect], ")"
            )


@fieldwise_init
struct _Closed(ImplicitlyCopyable, Movable):
    pass


@fieldwise_init
struct _TooLarge(ImplicitlyCopyable, Movable):
    var limit: Int


@fieldwise_init
struct _Transport(Movable):
    var operation: WebSocketOperation
    var cause: Defect


@fieldwise_init
struct _Timeout(ImplicitlyCopyable, Movable):
    pass


struct WebSocketError(Movable, UnsafeAuditedCapture, Writable):
    comptime Memory = 0
    comptime Closed = 1
    comptime InvalidProtocol = 2
    comptime MessageTooLarge = 3
    comptime InvalidMessage = 4
    comptime Transport = 5
    comptime CloseTimeout = 6
    var _arm: Variant[
        MemoryError,
        _Closed,
        WebSocketProtocolError,
        _TooLarge,
        InvalidWebSocketMessage,
        _Transport,
        _Timeout,
    ]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        var arm: Variant[
            MemoryError,
            _Closed,
            WebSocketProtocolError,
            _TooLarge,
            InvalidWebSocketMessage,
            _Transport,
            _Timeout,
        ],
    ):
        self._arm = arm^

    @staticmethod
    def memory(var error: MemoryError) -> Self:
        return Self(
            Variant[
                MemoryError,
                _Closed,
                WebSocketProtocolError,
                _TooLarge,
                InvalidWebSocketMessage,
                _Transport,
                _Timeout,
            ](error^)
        )

    @staticmethod
    def closed() -> Self:
        return Self(
            Variant[
                MemoryError,
                _Closed,
                WebSocketProtocolError,
                _TooLarge,
                InvalidWebSocketMessage,
                _Transport,
                _Timeout,
            ](_Closed())
        )

    @staticmethod
    def invalid_protocol(var error: WebSocketProtocolError) -> Self:
        return Self(
            Variant[
                MemoryError,
                _Closed,
                WebSocketProtocolError,
                _TooLarge,
                InvalidWebSocketMessage,
                _Transport,
                _Timeout,
            ](error^)
        )

    @staticmethod
    def message_too_large(limit: Int) -> Self:
        return Self(
            Variant[
                MemoryError,
                _Closed,
                WebSocketProtocolError,
                _TooLarge,
                InvalidWebSocketMessage,
                _Transport,
                _Timeout,
            ](_TooLarge(limit))
        )

    @staticmethod
    def invalid_message(error: InvalidWebSocketMessage) -> Self:
        return Self(
            Variant[
                MemoryError,
                _Closed,
                WebSocketProtocolError,
                _TooLarge,
                InvalidWebSocketMessage,
                _Transport,
                _Timeout,
            ](error)
        )

    @staticmethod
    def transport(operation: WebSocketOperation, var cause: Defect) -> Self:
        return Self(
            Variant[
                MemoryError,
                _Closed,
                WebSocketProtocolError,
                _TooLarge,
                InvalidWebSocketMessage,
                _Transport,
                _Timeout,
            ](_Transport(operation, cause^))
        )

    @staticmethod
    def close_timeout() -> Self:
        return Self(
            Variant[
                MemoryError,
                _Closed,
                WebSocketProtocolError,
                _TooLarge,
                InvalidWebSocketMessage,
                _Transport,
                _Timeout,
            ](_Timeout())
        )

    def kind(self) -> Int:
        if self._arm.isa[MemoryError]():
            return Self.Memory
        if self._arm.isa[_Closed]():
            return Self.Closed
        if self._arm.isa[WebSocketProtocolError]():
            return Self.InvalidProtocol
        if self._arm.isa[_TooLarge]():
            return Self.MessageTooLarge
        if self._arm.isa[InvalidWebSocketMessage]():
            return Self.InvalidMessage
        if self._arm.isa[_Transport]():
            return Self.Transport
        return Self.CloseTimeout

    def memory_error(self) -> Optional[MemoryError]:
        if self._arm.isa[MemoryError]():
            return self._arm[MemoryError].copy()
        return None

    def invalid_reason(self) -> Optional[InvalidWebSocketMessage]:
        if self._arm.isa[InvalidWebSocketMessage]():
            return self._arm[InvalidWebSocketMessage]
        return None

    def limit(self) -> Optional[Int]:
        if self._arm.isa[_TooLarge]():
            return self._arm[_TooLarge].limit
        return None

    def with_transport[
        B: Movable & Deinitable, F: def(WebSocketOperation, Defect) -> B
    ](self, inspect: F) -> Optional[B]:
        if self._arm.isa[_Transport]():
            ref failure = self._arm[_Transport]
            return inspect(failure.operation, failure.cause)
        return None

    def write_to(self, mut writer: Some[Writer]):
        writer.write("WebSocketError(", self.kind(), ")")
