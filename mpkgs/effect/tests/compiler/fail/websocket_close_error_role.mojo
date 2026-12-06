"""Compiler-only native socket and transport roles; no provider work executes."""
from std.collections.string import StringSpan
from effect.core.outcome import Outcome, Defect, LibraryDefect
from effect.memory.storage import PreparedMemory, MemoryError
from effect.runtime.poll import PendingOperation, RunContext
from effect.websocket.transport import (
    WebSocket,
    WebSocketTransport,
    check_websocket,
    check_websocket_transport,
)
from effect.websocket.owner import OwnedWebSocket
from effect.websocket.values import (
    WebSocketMessage,
    WebSocketFrame,
    WebSocketConnectOptions,
)
from effect.websocket.errors import WebSocketTransportError
from effect.websocket.metadata import WebSocketTextStorage


def native_error() -> Defect:
    return Defect.library(LibraryDefect.RunDriverDropped)


def receive_error() -> WebSocketTransportError:
    return WebSocketTransportError.from_defect(native_error())


def integer_error() -> Int:
    return 1


struct Operation[
    Value: Movable & Deinitable,
    Error: Movable & Deinitable,
    error: def() thin -> Error,
](PendingOperation):
    comptime A = Self.Value
    comptime E = Self.Error

    def __init__(out self):
        pass

    def cancelled(self) -> Self.E:
        return Self.error()

    def driver_lost(self) -> Self.E:
        return Self.error()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        return None


comptime Unit = Operation[NoneType, Defect, native_error]
comptime Frame = Operation[
    WebSocketFrame, WebSocketTransportError, receive_error
]
comptime WrongUnitResult = Operation[Int, Defect, native_error]
comptime WrongUnitError = Operation[NoneType, Int, integer_error]
comptime WrongFrameResult = Operation[
    Int, WebSocketTransportError, receive_error
]
comptime WrongFrameError = Operation[WebSocketFrame, Int, integer_error]


def unit() -> Unit:
    return Unit()


def frame() -> Frame:
    return Frame()


def wrong_unit_result() -> WrongUnitResult:
    return WrongUnitResult()


def wrong_unit_error() -> WrongUnitError:
    return WrongUnitError()


def wrong_frame_result() -> WrongFrameResult:
    return WrongFrameResult()


def wrong_frame_error() -> WrongFrameError:
    return WrongFrameError()


struct Socket[
    SendOp: PendingOperation,
    ReceiveOp: PendingOperation,
    CloseOp: PendingOperation,
    DisposeOp: PendingOperation,
    make_send: def() thin -> SendOp,
    make_receive: def() thin -> ReceiveOp,
    make_close: def() thin -> CloseOp,
](WebSocket):
    comptime Send = Self.SendOp
    comptime Receive = Self.ReceiveOp
    comptime Close = Self.CloseOp
    comptime Dispose = Self.DisposeOp

    def __init__(out self):
        pass

    def send(
        self,
        var message: WebSocketMessage,
        mut context: RunContext,
        frames: PreparedMemory,
    ) raises MemoryError -> Self.Send:
        return Self.make_send()

    def receive(
        self,
        buffer: Int,
        mut context: RunContext,
        frames: PreparedMemory,
        var description: WebSocketTextStorage,
    ) raises MemoryError -> Self.Receive:
        return Self.make_receive()

    def close(
        self, mut context: RunContext, frames: PreparedMemory
    ) raises MemoryError -> Self.Close:
        return Self.make_close()

    def abort(self) -> Outcome[NoneType, Defect]:
        return Outcome[NoneType, Defect].success(None)

    def subprotocol(ref self) -> Optional[StringSpan[origin_of(self)]]:
        return None


comptime GoodSocket = Socket[Unit, Frame, Unit, Unit, unit, frame, unit]
comptime Connected = Operation[OwnedWebSocket[GoodSocket], Defect, native_error]
comptime WrongConnectResult = Operation[Int, Defect, native_error]
comptime WrongConnectError = Operation[
    OwnedWebSocket[GoodSocket], Int, integer_error
]


def connected() -> Connected:
    return Connected()


def wrong_connect_result() -> WrongConnectResult:
    return WrongConnectResult()


def wrong_connect_error() -> WrongConnectError:
    return WrongConnectError()


struct Provider[
    ConnectOp: PendingOperation, make_connect: def() thin -> ConnectOp
](WebSocketTransport):
    comptime Socket = GoodSocket
    comptime Connect = Self.ConnectOp

    def __init__(out self):
        pass

    def connect(
        self,
        var options: WebSocketConnectOptions,
        mut context: RunContext,
        frames: PreparedMemory,
    ) raises MemoryError -> Self.Connect:
        return Self.make_connect()


def main():
    # expected-error: WebSocket close must retain its exact native defect channel
    check_websocket[
        Socket[Unit, Frame, WrongUnitError, Unit, unit, frame, wrong_unit_error]
    ]()
