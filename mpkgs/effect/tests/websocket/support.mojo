"""Bounded, in-memory native socket operations for WebSocket consumers."""
from std.atomic import Atomic
from std.collections.string import StringSpan
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from effect.core.computation import Effect, HasMemory, _GraphState
from effect.core.outcome import Outcome, FailureReason, Defect
from effect.memory.storage import PreparedMemory, SharedSlot, MemoryError
from effect.runtime.poll import PendingOperation, RunContext
from effect.time.schedule import HasClock, Duration
from effect.time.clock_wait import PreparedClock
from effect.time.sleep_clock import PreparedSleepClock
from effect.websocket.transport import (
    WebSocket,
    WebSocketTransport,
    HasWebSocketTransport,
)
from effect.websocket.owner import OwnedWebSocket
from effect.websocket.values import (
    WebSocketFrame,
    WebSocketMessage,
    WebSocketConnectOptions,
    WebSocketBytes,
)
from effect.websocket.errors import WebSocketTransportError
from effect.websocket.metadata import WebSocketTextStorage


struct Facts(Movable):
    var sends: Atomic[Int64]
    var receives: Atomic[Int64]
    var closes: Atomic[Int64]
    var aborts: Atomic[Int64]
    var disposes: Atomic[Int64]
    var connects: Atomic[Int64]
    var send_ready: Atomic[Int64]
    var receive_ready: Atomic[Int64]
    var close_ready: Atomic[Int64]
    var dispose_ready: Atomic[Int64]
    var aborted: Atomic[Int64]
    var now: Atomic[Int64]
    var sent_bytes: Atomic[Int64]
    var close_mask: Atomic[Int64]
    var protocol: Int
    var connect_failure: Int
    var close_result: Int
    var abort_result: Int
    var dispose_result: Int
    var send_result: Int
    var receive_result: Int
    var frames: List[WebSocketFrame]

    def __init__(out self, var frames: List[WebSocketFrame]):
        self.sends = Atomic[Int64](0)
        self.receives = Atomic[Int64](0)
        self.closes = Atomic[Int64](0)
        self.aborts = Atomic[Int64](0)
        self.disposes = Atomic[Int64](0)
        self.connects = Atomic[Int64](0)
        self.send_ready = Atomic[Int64](1)
        self.receive_ready = Atomic[Int64](1)
        self.close_ready = Atomic[Int64](1)
        self.dispose_ready = Atomic[Int64](1)
        self.aborted = Atomic[Int64](0)
        self.now = Atomic[Int64](0)
        self.sent_bytes = Atomic[Int64](0)
        self.close_mask = Atomic[Int64](0)
        self.protocol = 0
        self.connect_failure = 0
        self.close_result = 0
        self.abort_result = 0
        self.dispose_result = 0
        self.send_result = 0
        self.receive_result = 0
        self.frames = frames^


@fieldwise_init
struct UnitOperation(PendingOperation, UnsafeAuditedCapture):
    comptime A = NoneType
    comptime E = Defect
    var facts: SharedSlot[Facts]
    var kind: Int
    var turn: Int
    var message: Optional[WebSocketMessage]

    @staticmethod
    def audit_capture():
        require_owned_capture[SharedSlot[Facts]]()
        require_owned_capture[WebSocketMessage]()

    def cancelled(self) -> Defect:
        return Defect(8101, "socket operation interrupted")

    def driver_lost(self) -> Defect:
        return Defect(8102, "socket operation driver lost")

    def settle_driver_loss_outcome(mut self) -> Outcome[NoneType, Defect]:
        var context = RunContext()
        context.mask_depth = 1
        while True:
            if case .some(var outcome) = self.poll(context):
                return outcome^

    def settle_driver_loss(mut self) -> Defect:
        var outcome = self.settle_driver_loss_outcome()
        try:
            _ = outcome^.take()
        except error:
            return error^
        return self.driver_lost()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[NoneType, Defect]]:
        if self.turn == 0:
            self.turn = 1
            return None
        var ptr = self.facts._unsafe_mut_pointer()
        var ready = ptr[].send_ready.load()
        if self.kind == 1:
            ready = ptr[].close_ready.load()
        elif self.kind == 2:
            ready = ptr[].dispose_ready.load()
        if ready == 0 and ptr[].aborted.load() == 0:
            return None
        if self.kind == 0 and ptr[].send_result == 1:
            return Outcome[NoneType, Defect].failure(
                Defect(8103, "native send refused")
            )
        if self.kind == 0 and self.message:
            ptr[].sent_bytes.store(Int64(len(self.message.value())))
            self.message = None
        elif self.kind == 1:
            ptr[].close_mask.store(Int64(context.mask_depth))
            if ptr[].close_result != 0:
                return Outcome[NoneType, Defect].failure(
                    Defect(8403, "native close failed")
                )
        elif self.kind == 2:
            _ = ptr[].disposes.fetch_add(1)
            if ptr[].dispose_result != 0:
                return Outcome[NoneType, Defect].failure(
                    Defect(8503, "native dispose failed")
                )
        return Outcome[NoneType, Defect].success(None)


@fieldwise_init
struct ReceiveOperation(PendingOperation, UnsafeAuditedCapture):
    comptime A = WebSocketFrame
    comptime E = WebSocketTransportError
    var facts: SharedSlot[Facts]
    var description: WebSocketTextStorage
    var turn: Int

    @staticmethod
    def audit_capture():
        require_owned_capture[SharedSlot[Facts]]()
        require_owned_capture[WebSocketTextStorage]()

    def cancelled(self) -> Self.E:
        return Self.E.from_defect(Defect(8201, "socket receive interrupted"))

    def driver_lost(self) -> Self.E:
        return Self.E.from_defect(Defect(8202, "socket receive driver lost"))

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        if self.turn == 0:
            self.turn = 1
            return None
        var ptr = self.facts._unsafe_mut_pointer()
        if ptr[].aborted.load() != 0 or context.interrupted():
            return Outcome[Self.A, Self.E].failure(self.cancelled())
        if ptr[].receive_result == 1:
            return Outcome[Self.A, Self.E].failure(
                Self.E.from_defect(Defect(8203, "native receive failed"))
            )
        if ptr[].receive_result == 2:
            return Outcome[Self.A, Self.E].failure(
                Self.E.from_memory(MemoryError(MemoryError.NoSlot, 1, 0))
            )
        if ptr[].receive_ready.load() == 0 or len(ptr[].frames) == 0:
            return None
        return Outcome[Self.A, Self.E].success(ptr[].frames.pop(0))


@fieldwise_init
struct Socket(UnsafeAuditedCapture, WebSocket):
    comptime Send = UnitOperation
    comptime Receive = ReceiveOperation
    comptime Close = UnitOperation
    comptime Dispose = UnitOperation
    var facts: SharedSlot[Facts]

    @staticmethod
    def audit_capture():
        require_owned_capture[SharedSlot[Facts]]()

    def send(
        self,
        var message: WebSocketMessage,
        mut context: RunContext,
        memory: PreparedMemory,
    ) raises MemoryError -> Self.Send:
        _ = self.facts._unsafe_mut_pointer()[].sends.fetch_add(1)
        return UnitOperation(self.facts.try_clone(), 0, 0, message^)

    def receive(
        self,
        buffer: Int,
        mut context: RunContext,
        memory: PreparedMemory,
        var description: WebSocketTextStorage,
    ) raises MemoryError -> Self.Receive:
        if buffer <= 0:
            raise MemoryError(MemoryError.InvalidRange)
        _ = self.facts._unsafe_mut_pointer()[].receives.fetch_add(1)
        return ReceiveOperation(self.facts.try_clone(), description^, 0)

    def close(
        self, mut context: RunContext, memory: PreparedMemory
    ) raises MemoryError -> Self.Close:
        _ = self.facts._unsafe_mut_pointer()[].closes.fetch_add(1)
        return UnitOperation(self.facts.try_clone(), 1, 0, None)

    def abort(self) -> Outcome[NoneType, Defect]:
        _ = self.facts._unsafe_mut_pointer()[].aborts.fetch_add(1)
        self.facts._unsafe_mut_pointer()[].aborted.store(1)
        if self.facts.value().abort_result != 0:
            return Outcome[NoneType, Defect].failure(
                Defect(8603, "native abort failed")
            )
        return Outcome[NoneType, Defect].success(None)

    def subprotocol(ref self) -> Optional[StringSpan[origin_of(self)]]:
        if self.facts.value().protocol != 0:
            var name: StaticString = (
                "chat" if self.facts.value().protocol == 1 else "other"
            )
            var data = name.as_bytes()
            return StringSpan(
                unsafe_from_utf8=Span(
                    unsafe_ptr=Pointer[UInt8, origin_of(self)](
                        unsafe_from_address=Int(data.unsafe_ptr())
                    ),
                    length=len(data),
                )
            )
        return None


def owned_socket(
    facts: SharedSlot[Facts], memory: PreparedMemory
) raises MemoryError -> OwnedWebSocket[Socket]:
    var disposal = UnitOperation(facts.try_clone(), 2, 0, None)
    var socket = (
        memory.reserve[Socket]().initialize(Socket(facts.try_clone())).share()
    )
    return OwnedWebSocket[Socket].from_regional(socket^, disposal^)


@fieldwise_init
struct ConnectOperation(PendingOperation, UnsafeAuditedCapture):
    comptime A = OwnedWebSocket[Socket]
    comptime E = Defect
    var socket: Optional[Self.A]
    var options: Optional[WebSocketConnectOptions]
    var turn: Int
    var failure: Bool

    @staticmethod
    def audit_capture():
        require_owned_capture[OwnedWebSocket[Socket]]()
        require_owned_capture[WebSocketConnectOptions]()

    def cancelled(self) -> Defect:
        return Defect(8301, "socket connect interrupted")

    def driver_lost(self) -> Defect:
        return Defect(8302, "socket connect driver lost")

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        if self.turn == 0:
            self.turn = 1
            return None
        if self.failure:
            return Outcome[Self.A, Self.E].failure(
                Defect(8303, "native connect failed")
            )
        return Outcome[Self.A, Self.E].success(self.socket.take())


@fieldwise_init
struct Transport(UnsafeAuditedCapture, WebSocketTransport):
    comptime Socket = Socket
    comptime Connect = ConnectOperation
    var facts: SharedSlot[Facts]

    @staticmethod
    def audit_capture():
        require_owned_capture[SharedSlot[Facts]]()

    def connect(
        self,
        var options: WebSocketConnectOptions,
        mut context: RunContext,
        memory: PreparedMemory,
    ) raises MemoryError -> Self.Connect:
        _ = self.facts._unsafe_mut_pointer()[].connects.fetch_add(1)
        if self.facts.value().connect_failure != 0:
            return ConnectOperation(None, options^, 0, True)
        return ConnectOperation(
            owned_socket(self.facts, memory), options^, 0, False
        )


@fieldwise_init
struct Environment(
    HasClock, HasMemory, HasWebSocketTransport, UnsafeAuditedCapture
):
    comptime ClockType = PreparedSleepClock
    comptime Transport = Transport
    var frames: PreparedMemory
    var clock_value: PreparedSleepClock
    var provider: Transport

    @staticmethod
    def audit_capture():
        require_owned_capture[PreparedMemory]()
        require_owned_capture[PreparedSleepClock]()
        require_owned_capture[Transport]()

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames

    def clock(ref self) -> ref[self] Self.ClockType:
        return self.clock_value

    def websocket_transport(ref self) -> ref[self] Self.Transport:
        return self.provider


def environment(
    var frames: List[WebSocketFrame],
) raises -> Tuple[Environment, SharedSlot[Facts]]:
    var memory = PreparedMemory(512, 32768)
    var facts = memory.reserve[Facts]().initialize(Facts(frames^)).share()
    var clock: PreparedClock
    try:
        clock = PreparedClock(memory)
    except error:
        raise Error("expected admitted prepared clock")
    return (
        Environment(
            memory^, PreparedSleepClock(clock^), Transport(facts.try_clone())
        ),
        facts^,
    )


def bytes(var values: List[UInt8]) -> WebSocketBytes:
    return WebSocketBytes.from_owned(values^)


def run[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](recipe: Effect[A, E, R], mut env: R) -> Outcome[A, FailureReason[E]]:
    var graph = _GraphState[A, E, R]()
    var context = RunContext()
    while True:
        if case .some(var outcome) = graph._unsafe_poll(recipe, env, context):
            return outcome^


def success[
    A: Movable & Deinitable, E: Movable & Deinitable
](var outcome: Outcome[A, FailureReason[E]]) raises -> A:
    try:
        return outcome^.take()
    except reason:
        raise Error("expected successful WebSocket Effect")


def expected[
    A: Movable & Deinitable, E: Movable & Deinitable
](var outcome: Outcome[A, FailureReason[E]]) raises -> E:
    try:
        _ = outcome^.take()
    except reason:
        try:
            return reason^.take_expected()
        except other:
            raise Error("expected typed WebSocket failure")
    raise Error("expected WebSocket failure")
