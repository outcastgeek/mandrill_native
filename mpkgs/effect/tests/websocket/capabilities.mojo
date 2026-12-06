"""Exact native/regional socket owners, prebound disposal and protocol negotiation."""
from std.atomic import Atomic
from std.collections.string import StringSpan
from std.memory import ArcPointer
from std.testing import assert_equal, assert_true, assert_false
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from effect.core.outcome import Outcome, Defect, LibraryDefect
from effect.memory.storage import (
    PreparedMemory,
    MemoryPlan,
    SharedSlot,
    MemoryError,
)
from effect.runtime.poll import PendingOperation, RunContext
from effect.http.transport import PreparedTransportFuture, TransportFuture
from effect.websocket.transport import (
    WebSocket,
    check_websocket,
    check_websocket_transport,
)
from effect.websocket.owner import SocketHandle, OwnedWebSocket
from effect.websocket.values import (
    WebSocketMessage,
    WebSocketFrame,
    WebSocketBytes,
    WebSocketFragmentKind,
)
from effect.websocket.metadata import (
    WebSocketMetadataMemory,
    WebSocketMetadataCapacity,
    WebSocketTextStorage,
    WebSocketProtocols,
    WebSocketProtocolError,
)
from support import (
    Socket as ScriptedSocket,
    UnitOperation,
    ReceiveOperation,
    Facts,
    Transport,
    environment,
)


@fieldwise_init
struct DisposeInput(Movable):
    var facts: SharedSlot[Facts]
    var calls: SharedSlot[Atomic[Int64]]

    def into_parts(
        deinit self,
    ) -> Tuple[SharedSlot[Facts], SharedSlot[Atomic[Int64]]]:
        return self.facts^, self.calls^


def dispose_factory(var input: DisposeInput) -> UnitOperation:
    var facts, calls = input^.into_parts()
    _ = calls._unsafe_mut_pointer()[].fetch_add(1)
    return UnitOperation(facts^, 2, 0, None)


def lost() -> Defect:
    return Defect.library(LibraryDefect.RunDriverDropped)


comptime Disposal = TransportFuture[
    DisposeInput, UnitOperation, dispose_factory, lost, lost
]
comptime PreparedDisposal = PreparedTransportFuture[
    DisposeInput, UnitOperation, dispose_factory, lost, lost
]


@fieldwise_init
struct Socket(UnsafeAuditedCapture, WebSocket):
    comptime Send = UnitOperation
    comptime Receive = ReceiveOperation
    comptime Close = UnitOperation
    comptime Dispose = Disposal
    var script: ScriptedSocket
    var selected: Bool
    var drops: SharedSlot[Atomic[Int64]]

    @staticmethod
    def audit_capture():
        require_owned_capture[ScriptedSocket]()

    def send(
        self,
        var message: WebSocketMessage,
        mut context: RunContext,
        frames: PreparedMemory,
    ) raises MemoryError -> Self.Send:
        return self.script.send(message^, context, frames)

    def receive(
        self,
        buffer: Int,
        mut context: RunContext,
        frames: PreparedMemory,
        var description: WebSocketTextStorage,
    ) raises MemoryError -> Self.Receive:
        return self.script.receive(buffer, context, frames, description^)

    def close(
        self, mut context: RunContext, frames: PreparedMemory
    ) raises MemoryError -> Self.Close:
        return self.script.close(context, frames)

    def abort(self) -> Outcome[NoneType, Defect]:
        return self.script.abort()

    def subprotocol(ref self) -> Optional[StringSpan[origin_of(self)]]:
        if self.selected:
            var name: StaticString = "chat"
            var bytes = name.as_bytes()
            return StringSpan(
                unsafe_from_utf8=Span(
                    unsafe_ptr=Pointer[UInt8, origin_of(self)](
                        unsafe_from_address=Int(bytes.unsafe_ptr())
                    ),
                    length=len(bytes),
                )
            )
        return None

    def __deinit__(deinit self):
        _ = self.drops._unsafe_mut_pointer()[].fetch_add(1)


def consume[
    A: Movable & Deinitable, E: Movable & Deinitable
](var outcome: Outcome[A, E]) raises -> A:
    try:
        return outcome^.take()
    except:
        raise Error("expected successful native completion")


def settle[
    Op: PendingOperation
](mut operation: Op, mut context: RunContext) -> Outcome[Op.A, Op.E]:
    while True:
        var ready = operation.poll(context)
        if ready:
            return ready.take()


def metadata(plan: MemoryPlan) raises MemoryError -> WebSocketMetadataMemory:
    return WebSocketMetadataMemory.prepare(
        plan, WebSocketMetadataCapacity(1, 32, 4, 2, 16, 2, 32)
    )


def regional(
    facts: SharedSlot[Facts],
    owners: PreparedMemory,
    frames: PreparedMemory,
    calls: SharedSlot[Atomic[Int64]],
    drops: SharedSlot[Atomic[Int64]],
    selected: Bool,
) raises MemoryError -> OwnedWebSocket[Socket]:
    var input = DisposeInput(facts.try_clone(), calls.try_clone())
    var admitted = PreparedDisposal.reserve(frames)
    var socket = Socket(
        ScriptedSocket(facts.try_clone()), selected, drops.try_clone()
    )
    var slot = owners.reserve[Socket]().initialize(socket^).share()
    return OwnedWebSocket[Socket].from_regional(slot^, admitted^.bind(input^))


def native(
    facts: SharedSlot[Facts],
    frames: PreparedMemory,
    calls: SharedSlot[Atomic[Int64]],
    drops: SharedSlot[Atomic[Int64]],
    selected: Bool,
) raises MemoryError -> OwnedWebSocket[Socket]:
    var input = DisposeInput(facts.try_clone(), calls.try_clone())
    var admitted = PreparedDisposal.reserve(frames)
    var socket = Socket(
        ScriptedSocket(facts.try_clone()), selected, drops.try_clone()
    )
    var owner = ArcPointer[Socket](socket^)
    return OwnedWebSocket[Socket].new(owner^, admitted^.bind(input^))


def regional_forwarding_and_retention() raises:
    var plan = MemoryPlan(4 * 1024 * 1024)
    var descriptions = metadata(plan)
    var frames: List[WebSocketFrame] = [
        WebSocketFrame.data(
            WebSocketFragmentKind.Binary, WebSocketBytes.empty(), True
        )
    ]
    var env, facts = environment(frames^)
    var owners = PreparedMemory(1, 4096)
    var futures = PreparedMemory(1, 4096)
    var counters = PreparedMemory(2, 128)
    var calls = (
        counters.reserve[Atomic[Int64]]().initialize(Atomic(Int64(0))).share()
    )
    var drops = (
        counters.reserve[Atomic[Int64]]().initialize(Atomic(Int64(0))).share()
    )
    var owned = regional(facts, owners, futures, calls, drops, False)
    assert_equal(calls.value().load(), 0)
    assert_equal(owners.usage().active, 1)
    var socket, disposing, negotiation = owned^.unpack()
    var selected = consume(negotiation^)
    assert_false(Bool(selected))
    var alias = socket.try_clone()
    _ = socket^
    assert_equal(drops.value().load(), 0)
    var context = RunContext()
    var sending = alias.send(
        WebSocketMessage.binary(WebSocketBytes.empty()), context, env.frames
    )
    _ = consume(settle(sending, context))
    var receiving = alias.receive(
        16, context, env.frames, descriptions.reserve_close_description()
    )
    var frame = consume(settle(receiving, context))
    _ = frame^
    var closing = alias.close(context, env.frames)
    _ = consume(settle(closing, context))
    _ = consume(alias.abort())
    assert_equal(facts.value().sends.load(), 1)
    assert_equal(facts.value().receives.load(), 1)
    assert_equal(facts.value().closes.load(), 1)
    assert_equal(facts.value().aborts.load(), 1)
    assert_equal(calls.value().load(), 0)
    _ = consume(settle(disposing, context))
    assert_equal(calls.value().load(), 1)
    assert_equal(facts.value().disposes.load(), 1)
    _ = disposing^
    _ = alias^
    assert_equal(drops.value().load(), 1)
    assert_equal(owners.usage().active, 0)
    assert_equal(futures.usage().active, 0)


def native_and_negotiated_metadata() raises:
    var plan = MemoryPlan(4 * 1024 * 1024)
    var names = metadata(plan)
    var frames: List[WebSocketFrame] = []
    var env, facts = environment(frames^)
    var owners = PreparedMemory(1, 4096)
    var futures = PreparedMemory(2, 4096)
    var counters = PreparedMemory(2, 128)
    var calls = (
        counters.reserve[Atomic[Int64]]().initialize(Atomic(Int64(0))).share()
    )
    var drops = (
        counters.reserve[Atomic[Int64]]().initialize(Atomic(Int64(0))).share()
    )
    var original = native(facts, futures, calls, drops, True)
    var socket, disposing, negotiation = original^.unpack()
    var unoffered = False
    try:
        _ = negotiation^.take()
    except error:
        unoffered = error.kind() == WebSocketProtocolError.Unoffered
    assert_true(unoffered)
    var selected = socket.subprotocol()
    assert_true(Bool(selected))
    assert_equal(String(selected.value()), "chat")
    var alias = socket.try_clone()
    _ = socket^
    assert_equal(drops.value().load(), 0)
    var context = RunContext()
    _ = consume(settle(disposing, context))
    _ = disposing^
    _ = alias^
    assert_equal(drops.value().load(), 1)
    var offered: Array[StaticString, 2] = ["other", "chat"]
    var protocols = names.protocols(offered)
    var pending = regional(facts, owners, futures, calls, drops, True)
    var accepted = pending^.negotiate(protocols^)
    var accepted_socket, accepted_disposal, accepted_negotiation = (
        accepted^.unpack()
    )
    var protocol = consume(accepted_negotiation^)
    assert_true(Bool(protocol))
    assert_equal(String(protocol.value().as_str()), "chat")
    _ = consume(settle(accepted_disposal, context))
    _ = accepted_disposal^
    _ = accepted_socket^
    _ = protocol^
    assert_equal(drops.value().load(), 2)
    assert_equal(calls.value().load(), 2)
    assert_equal(futures.usage().active, 0)
    _ = env^


def disposal_admission_before_native_acquisition() raises:
    var frames: List[WebSocketFrame] = []
    var env, facts = environment(frames^)
    var owners = PreparedMemory(2, 4096)
    var futures = PreparedMemory(1, 4096)
    var counters = PreparedMemory(2, 128)
    var calls = (
        counters.reserve[Atomic[Int64]]().initialize(Atomic(Int64(0))).share()
    )
    var drops = (
        counters.reserve[Atomic[Int64]]().initialize(Atomic(Int64(0))).share()
    )
    var first = regional(facts, owners, futures, calls, drops, False)
    var refused = False
    try:
        _ = native(facts, futures, calls, drops, False)
    except error:
        refused = error.code == MemoryError.NoSlot
    assert_true(refused)
    assert_equal(drops.value().load(), 0)
    assert_equal(calls.value().load(), 0)
    assert_equal(owners.usage().active, 1)
    var socket, disposing, negotiation = first^.unpack()
    _ = consume(negotiation^)
    var context = RunContext()
    _ = consume(settle(disposing, context))
    _ = disposing^
    _ = socket^
    assert_equal(drops.value().load(), 1)
    assert_equal(futures.usage().active, 0)
    var second = regional(facts, owners, futures, calls, drops, False)
    var next_socket, next_disposal, next_negotiation = second^.unpack()
    _ = consume(next_negotiation^)
    _ = consume(settle(next_disposal, context))
    _ = next_disposal^
    _ = next_socket^
    assert_equal(calls.value().load(), 2)
    assert_equal(drops.value().load(), 2)
    assert_equal(owners.usage().active, 0)
    assert_equal(futures.usage().active, 0)
    _ = env^


def main() raises:
    check_websocket[Socket]()
    check_websocket[SocketHandle[Socket]]()
    check_websocket_transport[Transport]()
    regional_forwarding_and_retention()
    native_and_negotiated_metadata()
    disposal_admission_before_native_acquisition()
