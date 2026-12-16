"""Exact native or regional socket ownership with preadmitted disposal."""
from std.collections.string import StringSpan
from std.memory import ArcPointer
from std.utils import Variant
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.outcome import Outcome, Defect
from ..memory.storage import SharedSlot, PreparedMemory, MemoryError
from ..runtime.poll import RunContext
from .transport import WebSocket, check_websocket
from .values import WebSocketMessage, WebSocketFrame
from .errors import WebSocketTransportError
from .metadata import (
    WebSocketTextStorage,
    WebSocketProtocol,
    WebSocketProtocols,
    WebSocketProtocolError,
)


struct SocketHandle[S: WebSocket](UnsafeAuditedCapture, WebSocket):
    comptime Send = Self.S.Send
    comptime Receive = Self.S.Receive
    comptime Close = Self.S.Close
    comptime Dispose = Self.S.Dispose
    """A typed projection retains the actual supplied shared native owner."""
    var _arm: Variant[ArcPointer[Self.S], SharedSlot[Self.S]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.S]()
        # Both closed arms own exactly S: std ArcPointer or its admitted slot.
        # No address cast or separately fabricated type-erased owner is stored.

    def __init__(
        out self, *, var arm: Variant[ArcPointer[Self.S], SharedSlot[Self.S]]
    ):
        Self.audit_capture()
        self._arm = arm^

    @staticmethod
    def native(var socket: ArcPointer[Self.S]) -> Self:
        """Adopt the caller's existing native control; allocate no socket owner.
        """
        return Self(
            arm=Variant[ArcPointer[Self.S], SharedSlot[Self.S]](socket^)
        )

    @staticmethod
    def regional(var socket: SharedSlot[Self.S]) -> Self:
        return Self(
            arm=Variant[ArcPointer[Self.S], SharedSlot[Self.S]](socket^)
        )

    def try_clone(self) raises MemoryError -> Self:
        if self._arm.isa[ArcPointer[Self.S]]():
            return Self.native(self._arm[ArcPointer[Self.S]].copy())
        return Self.regional(self._arm[SharedSlot[Self.S]].try_clone())

    def send(
        self,
        var message: WebSocketMessage,
        mut cancellation: RunContext,
        frames: PreparedMemory,
    ) raises MemoryError -> Self.S.Send:
        if self._arm.isa[ArcPointer[Self.S]]():
            return self._arm[ArcPointer[Self.S]][].send(
                message^, cancellation, frames
            )
        return (
            self._arm[SharedSlot[Self.S]]
            .value()
            .send(message^, cancellation, frames)
        )

    def receive(
        self,
        buffer: Int,
        mut cancellation: RunContext,
        frames: PreparedMemory,
        var description: WebSocketTextStorage,
    ) raises MemoryError -> Self.S.Receive:
        if buffer <= 0:
            raise MemoryError(MemoryError.InvalidRange)
        if self._arm.isa[ArcPointer[Self.S]]():
            return self._arm[ArcPointer[Self.S]][].receive(
                buffer, cancellation, frames, description^
            )
        return (
            self._arm[SharedSlot[Self.S]]
            .value()
            .receive(buffer, cancellation, frames, description^)
        )

    def close(
        self, mut cancellation: RunContext, frames: PreparedMemory
    ) raises MemoryError -> Self.S.Close:
        if self._arm.isa[ArcPointer[Self.S]]():
            return self._arm[ArcPointer[Self.S]][].close(cancellation, frames)
        return self._arm[SharedSlot[Self.S]].value().close(cancellation, frames)

    def abort(self) -> Outcome[NoneType, Defect]:
        if self._arm.isa[ArcPointer[Self.S]]():
            return self._arm[ArcPointer[Self.S]][].abort()
        return self._arm[SharedSlot[Self.S]].value().abort()

    def subprotocol(ref self) -> Optional[StringSpan[origin_of(self)]]:
        var result: Optional[StringSpan[origin_of(self)]] = None
        if self._arm.isa[ArcPointer[Self.S]]():
            var selected = self._arm[ArcPointer[Self.S]][].subprotocol()
            if selected:
                var bytes = selected.value().as_bytes()
                result = StringSpan(
                    unsafe_from_utf8=Span(
                        unsafe_ptr=Pointer[UInt8, origin_of(self)](
                            unsafe_from_address=Int(bytes.unsafe_ptr())
                        ),
                        length=len(bytes),
                    )
                )
        else:
            var selected = self._arm[SharedSlot[Self.S]].value().subprotocol()
            if selected:
                var bytes = selected.value().as_bytes()
                result = StringSpan(
                    unsafe_from_utf8=Span(
                        unsafe_ptr=Pointer[UInt8, origin_of(self)](
                            unsafe_from_address=Int(bytes.unsafe_ptr())
                        ),
                        length=len(bytes),
                    )
                )
        # The exact native or regional owner remains in this handle for the
        # entire returned borrow; no native pointer or metadata owner escapes.
        _ = self
        return result^


struct OwnedWebSocket[S: WebSocket](Movable, UnsafeAuditedCapture):
    var socket: SocketHandle[Self.S]
    var disposing: Self.S.Dispose
    var negotiation: Outcome[
        Optional[WebSocketProtocol], WebSocketProtocolError
    ]

    @staticmethod
    @inline(.always)
    def audit_capture():
        check_websocket[Self.S]()
        require_owned_capture[Self.S]()
        require_owned_capture[Self.S.Dispose]()
        require_owned_capture[
            Outcome[Optional[WebSocketProtocol], WebSocketProtocolError]
        ]()

    def __init__(
        out self,
        var socket: SocketHandle[Self.S],
        var disposing: Self.S.Dispose,
    ):
        Self.audit_capture()
        self.negotiation = Self._initial(socket)
        self.socket = socket^
        self.disposing = disposing^

    @staticmethod
    def _initial(
        socket: SocketHandle[Self.S],
    ) -> Outcome[Optional[WebSocketProtocol], WebSocketProtocolError]:
        if socket.subprotocol():
            return Outcome[
                Optional[WebSocketProtocol], WebSocketProtocolError
            ].failure(WebSocketProtocolError.unoffered())
        return Outcome[
            Optional[WebSocketProtocol], WebSocketProtocolError
        ].success(None)

    @staticmethod
    def new(
        var socket: ArcPointer[Self.S], var disposing: Self.S.Dispose
    ) -> Self:
        return Self(SocketHandle[Self.S].native(socket^), disposing^)

    @staticmethod
    def from_regional(
        var socket: SharedSlot[Self.S], var disposing: Self.S.Dispose
    ) -> Self:
        return Self(SocketHandle[Self.S].regional(socket^), disposing^)

    def negotiate(deinit self, var protocols: WebSocketProtocols) -> Self:
        var selected = self.socket.subprotocol()
        if selected:
            try:
                self.negotiation = Outcome[
                    Optional[WebSocketProtocol], WebSocketProtocolError
                ].success(protocols^.select(selected.value()))
            except error:
                self.negotiation = Outcome[
                    Optional[WebSocketProtocol], WebSocketProtocolError
                ].failure(error^)
        else:
            self.negotiation = Outcome[
                Optional[WebSocketProtocol], WebSocketProtocolError
            ].success(None)
        return self^

    def unpack(
        deinit self,
    ) -> Tuple[
        SocketHandle[Self.S],
        Self.S.Dispose,
        Outcome[Optional[WebSocketProtocol], WebSocketProtocolError],
    ]:
        return self.socket^, self.disposing^, self.negotiation^
