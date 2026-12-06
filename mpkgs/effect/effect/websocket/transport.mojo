"""Typed provider-owned WebSocket operations over the existing pending kernel."""
from std.collections.string import StringSpan
from ..core.outcome import Outcome, Defect
from ..memory.storage import PreparedMemory, MemoryError
from ..runtime.poll import PendingOperation, RunContext
from .values import WebSocketMessage, WebSocketFrame, WebSocketConnectOptions
from .errors import WebSocketTransportError
from .metadata import WebSocketTextStorage


trait WebSocket(Deinitable, Movable):
    """The provider owns its reactor; abort makes accepted I/O settle.

    Dispose is a type for the separately preadmitted disposal operation. It is
    never synthesized by dropping an accepted send, receive, or close future.
    """

    comptime Send: PendingOperation
    comptime Receive: PendingOperation
    comptime Close: PendingOperation
    comptime Dispose: PendingOperation

    def send(
        self,
        var message: WebSocketMessage,
        mut cancellation: RunContext,
        frames: PreparedMemory,
    ) raises MemoryError -> Self.Send:
        ...

    def receive(
        self,
        buffer: Int,
        mut cancellation: RunContext,
        frames: PreparedMemory,
        var description: WebSocketTextStorage,
    ) raises MemoryError -> Self.Receive:
        ...

    def close(
        self, mut cancellation: RunContext, frames: PreparedMemory
    ) raises MemoryError -> Self.Close:
        ...

    def abort(self) -> Outcome[NoneType, Defect]:
        ...

    def subprotocol(ref self) -> Optional[StringSpan[origin_of(self)]]:
        ...


trait WebSocketTransport(Deinitable, Movable):
    comptime Socket: WebSocket
    comptime Connect: PendingOperation

    def connect(
        self,
        var options: WebSocketConnectOptions,
        mut cancellation: RunContext,
        frames: PreparedMemory,
    ) raises MemoryError -> Self.Connect:
        ...


trait HasWebSocketTransport:
    comptime Transport: WebSocketTransport

    def websocket_transport(ref self) -> ref[self] Self.Transport:
        ...


def check_websocket[S: WebSocket]():
    comptime assert (
        S.Send.A == NoneType and S.Send.E == Defect
    ), "WebSocket send must retain its exact native defect channel"
    comptime assert (
        S.Receive.A == WebSocketFrame and S.Receive.E == WebSocketTransportError
    ), "WebSocket receive must retain its frame and typed transport error"
    comptime assert (
        S.Close.A == NoneType and S.Close.E == Defect
    ), "WebSocket close must retain its exact native defect channel"
    comptime assert (
        S.Dispose.A == NoneType and S.Dispose.E == Defect
    ), "WebSocket disposal must retain its exact native defect channel"


def check_websocket_transport[T: WebSocketTransport]():
    check_websocket[T.Socket]()
    comptime assert (
        T.Connect.A == OwnedWebSocket[T.Socket]
    ), "WebSocket connect must return its preowned socket and disposal"
    comptime assert (
        T.Connect.E == Defect
    ), "WebSocket connect failures are native defects"


from .owner import OwnedWebSocket
