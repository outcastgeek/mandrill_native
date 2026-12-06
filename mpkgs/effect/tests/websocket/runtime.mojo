"""Public message assembly, send bounds and retained receive ownership."""
from std.testing import assert_equal, assert_true
from effect.memory.storage import (
    MemoryPlan,
    PreparedMemory,
    SharedSlot,
    MemoryError,
)
from effect.memory.cleanup import PreparedCleanupPool, PreparedCleanupConfig
from effect.websocket.connection import WebSocketConnection
from effect.websocket.memory import WebSocketMemory, WebSocketMemoryCapacity
from effect.websocket.metadata import (
    WebSocketMetadataMemory,
    WebSocketMetadataCapacity,
)
from effect.websocket.values import (
    WebSocketLimits,
    WebSocketFragmentKind,
    WebSocketFrame,
    WebSocketMessage,
    WebSocketText,
    WebSocketBytes,
    WebSocketReceive,
    WebSocketCloseInfo,
)
from effect.websocket.errors import (
    WebSocketError,
    InvalidWebSocketMessage,
    WebSocketOperation,
)
from effect.core.outcome import Defect
from effect.time.schedule import Duration
from effect.runtime.poll import RunContext
from effect.core.computation import _GraphState
from support import (
    Socket,
    Environment,
    Facts,
    environment,
    owned_socket,
    bytes,
    run,
    success,
    expected,
)


def memory(
    plan: MemoryPlan, retained: Int = 2
) raises -> WebSocketMemory[Socket]:
    var metadata = WebSocketMetadataMemory.prepare(
        plan, WebSocketMetadataCapacity(2, 64, 2, 2, 16, 4, 32)
    )
    var cleanup = PreparedCleanupConfig[WebSocketError].new(
        PreparedCleanupPool[WebSocketError].prepare(plan, 8, 2),
        PreparedMemory(16, 16384),
    )
    return WebSocketMemory[Socket].prepare(
        plan,
        WebSocketMemoryCapacity(2, 4, 2, 2, 2, 4, retained, 8),
        PreparedMemory(128, 32768),
        cleanup,
        metadata,
    )


def connection(
    plan: MemoryPlan,
    env: Environment,
    facts: SharedSlot[Facts],
    retained: Int = 2,
) raises -> WebSocketConnection[Socket]:
    var selected = memory(plan, retained)
    var limits = WebSocketLimits(8, 4, Duration.from_milliseconds(10))
    var reservation = selected.reserve(limits)
    return WebSocketConnection[Socket].new(
        owned_socket(facts, env.memory()), limits, reservation^
    )


def send_bounds() raises:
    var plan = MemoryPlan(64 * 1024 * 1024)
    var frames = List[WebSocketFrame]()
    var env, facts = environment(frames^)
    var socket = connection(plan, env, facts)
    var alias = socket.try_clone()
    assert_true(not socket.subprotocol())
    var text = socket.send[Environment](
        WebSocketMessage.text(WebSocketText.from_owned(String("ok")))
    )
    _ = success(run(text, env))
    _ = success(run(text, env))
    assert_equal(facts.value().sends.load(), 2)
    assert_equal(facts.value().sent_bytes.load(), 2)
    var payload: List[UInt8] = [1, 2, 3]
    _ = success(
        run(
            alias.send[Environment](WebSocketMessage.binary(bytes(payload^))),
            env,
        )
    )
    assert_equal(facts.value().sent_bytes.load(), 3)
    var oversized: List[UInt8] = [1, 2, 3, 4, 5, 6, 7, 8, 9]
    var error = expected(
        run(
            socket.send[Environment](
                WebSocketMessage.binary(bytes(oversized^))
            ),
            env,
        )
    )
    assert_equal(error.kind(), WebSocketError.MessageTooLarge)
    assert_equal(error.limit().or_else(0), 8)
    assert_equal(facts.value().sends.load(), 3)
    _ = success(run(socket.abort[Environment](), env))
    var ended = expected(
        run(
            alias.send[Environment](
                WebSocketMessage.text(WebSocketText.from_owned(String("x")))
            ),
            env,
        )
    )
    assert_equal(ended.kind(), WebSocketError.Closed)
    finish(socket^, env, facts)


def assembled_messages() raises:
    var plan = MemoryPlan(64 * 1024 * 1024)
    var frames = List[WebSocketFrame]()
    var lead: List[UInt8] = [0xE2, 0x82]
    var tail: List[UInt8] = [0xAC]
    frames.append(
        WebSocketFrame.data(WebSocketFragmentKind.Text, bytes(lead^), False)
    )
    frames.append(
        WebSocketFrame.data(
            WebSocketFragmentKind.Continuation, bytes(tail^), True
        )
    )
    var first: List[UInt8] = [4, 5]
    var last: List[UInt8] = [6]
    frames.append(
        WebSocketFrame.data(WebSocketFragmentKind.Binary, bytes(first^), False)
    )
    frames.append(
        WebSocketFrame.data(
            WebSocketFragmentKind.Continuation, bytes(last^), True
        )
    )
    frames.append(WebSocketFrame.close(WebSocketCloseInfo(UInt16(1000), None)))
    var env, facts = environment(frames^)
    var socket = connection(plan, env, facts)
    var received = success(run(socket.receive[Environment](), env))
    var event = received^.into_parts()
    assert_true(event.isa[WebSocketMessage]())
    var text_message = event^.unwrap[WebSocketMessage]()
    var message = text_message^.into_parts()
    assert_true(message.isa[WebSocketText]())
    assert_equal(message[WebSocketText].as_str(), "€")
    _ = message^
    var binary = success(run(socket.receive[Environment](), env))
    var binary_event = binary^.into_parts()
    var binary_message = binary_event^.unwrap[WebSocketMessage]()
    var content = binary_message^.into_parts()
    assert_true(content.isa[WebSocketBytes]())
    assert_equal(len(content[WebSocketBytes]), 3)
    assert_equal(content[WebSocketBytes].as_span()[2], 6)
    var retained = content[WebSocketBytes].try_clone()
    _ = content^
    var closed = success(run(socket.receive[Environment](), env))
    var close_event = closed^.into_parts()
    assert_true(close_event.isa[WebSocketCloseInfo]())
    assert_equal(close_event[WebSocketCloseInfo].status.or_else(0), 1000)
    assert_equal(facts.value().receives.load(), 5)
    _ = success(run(socket.abort[Environment](), env))
    finish(socket^, env, facts)
    assert_equal(retained.as_span()[0], 4)


def invalid_fragments(mode: Int, wanted: InvalidWebSocketMessage) raises:
    var plan = MemoryPlan(64 * 1024 * 1024)
    var frames = List[WebSocketFrame]()
    var payload: List[UInt8] = [0xFF]
    if mode == 0:
        frames.append(
            WebSocketFrame.data(
                WebSocketFragmentKind.Continuation, bytes(payload^), True
            )
        )
    elif mode == 1:
        frames.append(
            WebSocketFrame.data(
                WebSocketFragmentKind.Text, WebSocketBytes.empty(), False
            )
        )
        frames.append(
            WebSocketFrame.data(
                WebSocketFragmentKind.Binary, bytes(payload^), True
            )
        )
    else:
        frames.append(
            WebSocketFrame.data(
                WebSocketFragmentKind.Text, bytes(payload^), True
            )
        )
    var env, facts = environment(frames^)
    var socket = connection(plan, env, facts)
    var error = expected(run(socket.receive[Environment](), env))
    assert_equal(error.kind(), WebSocketError.InvalidMessage)
    assert_equal(error.invalid_reason().value(), wanted)
    finish(socket^, env, facts)


def receive_bound() raises:
    var plan = MemoryPlan(64 * 1024 * 1024)
    var frames = List[WebSocketFrame]()
    var first: List[UInt8] = [1, 2, 3, 4]
    var middle: List[UInt8] = [5, 6, 7, 8]
    var last: List[UInt8] = [9]
    frames.append(
        WebSocketFrame.data(WebSocketFragmentKind.Binary, bytes(first^), False)
    )
    frames.append(
        WebSocketFrame.data(
            WebSocketFragmentKind.Continuation, bytes(middle^), False
        )
    )
    frames.append(
        WebSocketFrame.data(
            WebSocketFragmentKind.Continuation, bytes(last^), True
        )
    )
    var env, facts = environment(frames^)
    var socket = connection(plan, env, facts)
    var error = expected(run(socket.receive[Environment](), env))
    assert_equal(error.kind(), WebSocketError.MessageTooLarge)
    assert_equal(error.limit().or_else(0), 8)
    assert_equal(facts.value().receives.load(), 3)
    finish(socket^, env, facts)


def main() raises:
    send_bounds()
    assembled_messages()
    invalid_fragments(0, InvalidWebSocketMessage.UnexpectedContinuation)
    invalid_fragments(1, InvalidWebSocketMessage.UnexpectedMessageStart)
    invalid_fragments(2, InvalidWebSocketMessage.InvalidUtf8)
    receive_bound()
    retained_message_admission()
    serialized_sends()
    native_failures()


def retained_message_admission() raises:
    var plan = MemoryPlan(64 * 1024 * 1024)
    var frames = List[WebSocketFrame]()
    var first: List[UInt8] = [7]
    var next: List[UInt8] = [8]
    frames.append(
        WebSocketFrame.data(WebSocketFragmentKind.Binary, bytes(first^), True)
    )
    frames.append(
        WebSocketFrame.data(WebSocketFragmentKind.Binary, bytes(next^), True)
    )
    var env, facts = environment(frames^)
    var socket = connection(plan, env, facts, 1)
    var received = success(run(socket.receive[Environment](), env))
    var event = received^.into_parts()
    var retained_message = event^.unwrap[WebSocketMessage]()
    var content = retained_message^.into_parts()
    var alias = content[WebSocketBytes].try_clone()
    _ = content^
    var refused = expected(run(socket.receive[Environment](), env))
    assert_equal(refused.kind(), WebSocketError.Memory)
    assert_equal(refused.memory_error().value().code, MemoryError.NoSlot)
    assert_equal(facts.value().receives.load(), 1)
    assert_equal(alias.as_span()[0], 7)
    _ = alias^
    var retried = success(run(socket.receive[Environment](), env))
    var next_event = retried^.into_parts()
    var next_message = next_event^.unwrap[WebSocketMessage]()
    var next_content = next_message^.into_parts()
    assert_equal(next_content[WebSocketBytes].as_span()[0], 8)
    assert_equal(facts.value().receives.load(), 2)
    finish(socket^, env, facts)


def identity(var error: WebSocketError) -> WebSocketError:
    return error^


def finish(
    var socket: WebSocketConnection[Socket],
    env: Environment,
    facts: SharedSlot[Facts],
) raises:
    var plan = MemoryPlan(1024 * 1024)
    var cleanup = PreparedCleanupConfig[WebSocketError].new(
        PreparedCleanupPool[WebSocketError].prepare(plan, 1, 2),
        PreparedMemory(4, 16384),
    )
    var releasing = socket^.release(
        cleanup.reserve_failures(env.memory()), identity
    )
    var context = RunContext()
    while True:
        if case .some(var outcome) = releasing.poll(context):
            _ = success(outcome^)
            break
    assert_equal(facts.value().disposes.load(), 1)


def serialized_sends() raises:
    var plan = MemoryPlan(64 * 1024 * 1024)
    var env, facts = environment(List[WebSocketFrame]())
    var socket = connection(plan, env, facts)
    facts._unsafe_mut_pointer()[].send_ready.store(0)
    var first = socket.send[Environment](
        WebSocketMessage.text(WebSocketText.from_owned(String("first")))
    )
    var next = socket.send[Environment](
        WebSocketMessage.text(WebSocketText.from_owned(String("next")))
    )
    var first_graph = _GraphState[NoneType, WebSocketError, Environment]()
    var next_graph = _GraphState[NoneType, WebSocketError, Environment]()
    var first_context = RunContext()
    var next_context = RunContext()
    while facts.value().sends.load() == 0:
        assert_true(not first_graph._unsafe_poll(first, env, first_context))
    assert_true(not next_graph._unsafe_poll(next, env, next_context))
    assert_equal(facts.value().sends.load(), 1)
    facts._unsafe_mut_pointer()[].send_ready.store(1)
    while True:
        if case .some(var outcome) = first_graph._unsafe_poll(
            first, env, first_context
        ):
            _ = success(outcome^)
            break
    while True:
        if case .some(var outcome) = next_graph._unsafe_poll(
            next, env, next_context
        ):
            _ = success(outcome^)
            break
    assert_equal(facts.value().sends.load(), 2)
    finish(socket^, env, facts)


def native_failures() raises:
    var plan = MemoryPlan(64 * 1024 * 1024)
    var env, facts = environment(List[WebSocketFrame]())
    var socket = connection(plan, env, facts)
    facts._unsafe_mut_pointer()[].send_result = 1
    var sending = expected(
        run(
            socket.send[Environment](
                WebSocketMessage.text(WebSocketText.from_owned(String("x")))
            ),
            env,
        )
    )
    assert_equal(sending.kind(), WebSocketError.Transport)
    assert_equal(
        sending.with_transport(
            lambda (
                operation: WebSocketOperation, cause: Defect
            ) -> Int: operation.code()
        ).or_else(-1),
        WebSocketOperation.Send.code(),
    )
    assert_equal(
        sending.with_transport(
            lambda (
                operation: WebSocketOperation, cause: Defect
            ) -> Int: cause.code
        ).or_else(-1),
        8103,
    )
    facts._unsafe_mut_pointer()[].receive_result = 1
    var receiving = expected(run(socket.receive[Environment](), env))
    assert_equal(receiving.kind(), WebSocketError.Transport)
    assert_equal(
        receiving.with_transport(
            lambda (
                operation: WebSocketOperation, cause: Defect
            ) -> Int: operation.code()
        ).or_else(-1),
        WebSocketOperation.Receive.code(),
    )
    assert_equal(
        receiving.with_transport(
            lambda (
                operation: WebSocketOperation, cause: Defect
            ) -> Int: cause.code
        ).or_else(-1),
        8203,
    )
    facts._unsafe_mut_pointer()[].receive_result = 2
    var physical = expected(run(socket.receive[Environment](), env))
    assert_equal(physical.kind(), WebSocketError.Memory)
    assert_equal(physical.memory_error().value().code, MemoryError.NoSlot)
    assert_equal(physical.memory_error().value().requested, 1)
    assert_equal(physical.memory_error().value().available, 0)
    finish(socket^, env, facts)
