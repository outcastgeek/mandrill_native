"""Scoped construction admits owners before native acquisition and always releases."""
from std.atomic import Atomic
from std.collections import Array
from std.collections.string import StringSpan
from std.testing import assert_equal, assert_true
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from effect.core.computation import Effect, EffectConstruction, _GraphState
from effect.core.outcome import Outcome, FailureReason, Defect
from effect.memory.storage import (
    MemoryPlan,
    PreparedMemory,
    SharedSlot,
    MemoryError,
)
from effect.memory.cleanup import PreparedCleanupPool, PreparedCleanupConfig
from effect.memory.frames import RunFrames
from effect.scope.owner import ResourceValue
from effect.scope.prepared import PreparedScopePool, PreparedScopeLimits
from effect.scope.execution import PreparedScopedExecution
from effect.http.headers import HttpHeaders
from effect.websocket.construction import (
    WebSocketResources,
    with_socket,
    with_socket_map_error,
    with_connection,
    with_connection_map_error,
)
from effect.websocket.connection import WebSocketConnection
from effect.websocket.memory import WebSocketMemory
from effect.websocket.owner import OwnedWebSocket
from effect.websocket.values import (
    WebSocketFrame,
    WebSocketConnectOptions,
    WebSocketLimits,
)
from effect.websocket.errors import WebSocketError, WebSocketOperation
from effect.time.schedule import Duration
from effect.runtime.poll import RunContext
from scoped_acquisition import AcquireControl, pending
from support import (
    Socket,
    Environment,
    Facts,
    environment,
    owned_socket,
    run,
    success,
    expected,
)
from runtime import memory


struct Calls(Movable):
    var acquired: Atomic[Int64]
    var used: Atomic[Int64]
    var mapped: Atomic[Int64]

    def __init__(out self):
        self.acquired = Atomic[Int64](0)
        self.used = Atomic[Int64](0)
        self.mapped = Atomic[Int64](0)


def capacity(error: MemoryError) -> WebSocketError:
    return WebSocketError.memory(error.copy())


@fieldwise_init
struct DomainError(Movable, UnsafeAuditedCapture):
    var original: WebSocketError

    @staticmethod
    def audit_capture():
        require_owned_capture[WebSocketError]()


def domain_capacity(error: MemoryError) -> DomainError:
    return DomainError(WebSocketError.memory(error.copy()))


@fieldwise_init
struct Mapper(
    Movable, UnsafeAuditedCapture, def(var WebSocketError) -> DomainError
):
    var calls: SharedSlot[Calls]

    @staticmethod
    def audit_capture():
        require_owned_capture[SharedSlot[Calls]]()

    def __call__(self, var error: WebSocketError) -> DomainError:
        _ = self.calls._unsafe_mut_pointer()[].mapped.fetch_add(1)
        return DomainError(error^)


@fieldwise_init
struct Acquire(Movable, UnsafeAuditedCapture):
    var facts: SharedSlot[Facts]
    var calls: SharedSlot[Calls]

    @staticmethod
    def audit_capture():
        require_owned_capture[SharedSlot[Facts]]()
        require_owned_capture[SharedSlot[Calls]]()


def acquire(
    capture: Acquire, mut env: Environment
) -> Outcome[OwnedWebSocket[Socket], WebSocketError]:
    _ = capture.calls._unsafe_mut_pointer()[].acquired.fetch_add(1)
    try:
        return Outcome[OwnedWebSocket[Socket], WebSocketError].success(
            owned_socket(capture.facts, env.memory())
        )
    except error:
        return Outcome[OwnedWebSocket[Socket], WebSocketError].failure(
            capacity(error)
        )


def acquire_domain(
    capture: Acquire, mut env: Environment
) -> Outcome[OwnedWebSocket[Socket], DomainError]:
    var source = acquire(capture, env)
    try:
        return Outcome[OwnedWebSocket[Socket], DomainError].success(
            source^.take()
        )
    except error:
        return Outcome[OwnedWebSocket[Socket], DomainError].failure(
            DomainError(error^)
        )


@fieldwise_init
struct Use(
    Movable,
    UnsafeAuditedCapture,
    def(
        var ResourceValue[WebSocketConnection[Socket]],
    ) -> Effect[Int, WebSocketError, Environment],
):
    var storage: EffectConstruction[WebSocketError, Environment]
    var calls: SharedSlot[Calls]
    var fail: Bool

    @staticmethod
    def audit_capture():
        require_owned_capture[SharedSlot[Calls]]()

    def __call__(
        self, var connection: ResourceValue[WebSocketConnection[Socket]]
    ) -> Effect[Int, WebSocketError, Environment]:
        _ = self.calls._unsafe_mut_pointer()[].used.fetch_add(1)
        var result = Outcome[Int, FailureReason[WebSocketError]].success(41)
        if self.fail:
            result = Outcome[Int, FailureReason[WebSocketError]].failure(
                FailureReason[WebSocketError].expected(WebSocketError.closed())
            )
        return Effect[
            Int, WebSocketError, Environment
        ].from_exit_once_with_storage(self.storage, result^)


@fieldwise_init
struct DomainUse(
    Movable,
    UnsafeAuditedCapture,
    def(
        var ResourceValue[WebSocketConnection[Socket]],
    ) -> Effect[Int, DomainError, Environment],
):
    var storage: EffectConstruction[DomainError, Environment]
    var calls: SharedSlot[Calls]

    @staticmethod
    def audit_capture():
        require_owned_capture[SharedSlot[Calls]]()

    def __call__(
        self, var connection: ResourceValue[WebSocketConnection[Socket]]
    ) -> Effect[Int, DomainError, Environment]:
        _ = self.calls._unsafe_mut_pointer()[].used.fetch_add(1)
        return Effect[
            Int, DomainError, Environment
        ].from_exit_once_with_storage(
            self.storage, Outcome[Int, FailureReason[DomainError]].success(47)
        )


def cleanup[
    E: Movable & Deinitable
](plan: MemoryPlan) raises MemoryError -> PreparedCleanupConfig[E]:
    return PreparedCleanupConfig[E].new(
        PreparedCleanupPool[E].prepare(plan, 16, 2), PreparedMemory(32, 16384)
    )


def execution[
    E: Movable & Deinitable
](
    plan: MemoryPlan, cleanup: PreparedCleanupConfig[E]
) raises MemoryError -> PreparedScopedExecution[E]:
    var work = PreparedMemory(128, 32768)
    var scopes = PreparedScopePool[E].prepare(
        plan, 1, PreparedScopeLimits(1, 0), work.try_clone()
    )
    scopes = scopes^.with_cleanup(cleanup.try_clone())
    return PreparedScopedExecution[E].try_new(
        scopes, RunFrames(work^, PreparedMemory(128, 32768))
    )


def limits(maximum: Int = 8) raises MemoryError -> WebSocketLimits:
    return WebSocketLimits(maximum, 4, Duration.from_milliseconds(10))


def options(
    selected: WebSocketMemory[Socket],
) raises MemoryError -> WebSocketConnectOptions:
    var offered: Array[StringSpan[ImmStaticOrigin], 1] = ["chat"]
    return WebSocketConnectOptions(
        selected.metadata.uri("ws://example.test"),
        HttpHeaders(),
        selected.metadata.protocols(Span(offered).as_imm()),
        limits(),
    )


def fixed_socket(refuse_owner: Bool = False, body_failure: Bool = False) raises:
    var plan = MemoryPlan(64 * 1024 * 1024)
    var frames = List[WebSocketFrame]()
    var env, facts = environment(frames^)
    var calls = env.frames.reserve[Calls]().initialize(Calls()).share()
    var storage = EffectConstruction[WebSocketError, Environment](
        PreparedMemory(128, 32768), capacity
    )
    var selected = memory(plan)
    var cleanup_memory = cleanup[WebSocketError](plan)
    var scoped = execution(plan, cleanup_memory)
    var acquiring = Effect[
        OwnedWebSocket[Socket], WebSocketError, Environment
    ]._leaf_with_storage[Acquire, acquire](
        storage, Acquire(facts.try_clone(), calls.try_clone())
    )
    var program = with_socket[Int, Environment, Use](
        storage,
        cleanup_memory,
        selected,
        scoped,
        limits(9 if refuse_owner else 8),
        acquiring^,
        Use(storage.try_clone(), calls.try_clone(), body_failure),
    )
    assert_equal(calls.value().acquired.load(), 0)
    if refuse_owner or body_failure:
        var error = expected(run(program, env))
        assert_equal(
            error.kind(),
            WebSocketError.Memory if refuse_owner else WebSocketError.Closed,
        )
    else:
        assert_equal(success(run(program, env)), 41)
        assert_equal(success(run(program, env)), 41)
    assert_equal(
        calls.value().acquired.load(),
        Int64(0 if refuse_owner else (1 if body_failure else 2)),
    )
    assert_equal(
        calls.value().used.load(),
        Int64(0 if refuse_owner else (1 if body_failure else 2)),
    )
    assert_equal(
        facts.value().disposes.load(),
        Int64(0 if refuse_owner else (1 if body_failure else 2)),
    )
    assert_equal(scoped.scopes.active(), 0)


def mapped_socket_protocol_refusal() raises:
    var plan = MemoryPlan(64 * 1024 * 1024)
    var frames = List[WebSocketFrame]()
    var env, facts = environment(frames^)
    facts._unsafe_mut_pointer()[].protocol = 1
    var calls = env.frames.reserve[Calls]().initialize(Calls()).share()
    var storage = EffectConstruction[DomainError, Environment](
        PreparedMemory(128, 32768), domain_capacity
    )
    var selected = memory(plan)
    var cleanup_memory = cleanup[DomainError](plan)
    var scoped = execution(plan, cleanup_memory)
    var resources = WebSocketResources[DomainError, Environment, Socket](
        storage.try_clone(),
        cleanup_memory.try_clone(),
        selected.try_clone(),
        scoped.try_clone(),
    )
    var acquiring = Effect[
        OwnedWebSocket[Socket], DomainError, Environment
    ]._leaf_with_storage[Acquire, acquire_domain](
        storage, Acquire(facts.try_clone(), calls.try_clone())
    )
    var program = with_socket_map_error[
        Int, DomainError, Environment, Mapper, DomainUse
    ](
        resources,
        limits(),
        acquiring^,
        Mapper(calls.try_clone()),
        DomainUse(storage.try_clone(), calls.try_clone()),
    )
    var error = expected(run(program, env))
    assert_equal(error.original.kind(), WebSocketError.InvalidProtocol)
    assert_equal(calls.value().acquired.load(), 1)
    assert_equal(calls.value().used.load(), 0)
    assert_equal(calls.value().mapped.load(), 1)
    assert_equal(facts.value().aborts.load(), 1)
    assert_equal(facts.value().disposes.load(), 1)


def fixed_connection() raises:
    var plan = MemoryPlan(64 * 1024 * 1024)
    var frames = List[WebSocketFrame]()
    var env, facts = environment(frames^)
    facts._unsafe_mut_pointer()[].protocol = 1
    var calls = env.frames.reserve[Calls]().initialize(Calls()).share()
    var storage = EffectConstruction[WebSocketError, Environment](
        PreparedMemory(128, 32768), capacity
    )
    var selected = memory(plan)
    var cleanup_memory = cleanup[WebSocketError](plan)
    var scoped = execution(plan, cleanup_memory)
    var settings = options(selected)
    var program = with_connection[Int, Environment, Use](
        storage,
        cleanup_memory,
        selected,
        scoped,
        settings^,
        Use(storage.try_clone(), calls.try_clone(), False),
    )
    assert_equal(facts.value().connects.load(), 0)
    assert_equal(success(run(program, env)), 41)
    assert_equal(facts.value().connects.load(), 1)
    assert_equal(facts.value().aborts.load(), 1)
    assert_equal(facts.value().disposes.load(), 1)


def mapped_connection(native_failure: Bool) raises:
    var plan = MemoryPlan(64 * 1024 * 1024)
    var frames = List[WebSocketFrame]()
    var env, facts = environment(frames^)
    facts._unsafe_mut_pointer()[].protocol = 2
    facts._unsafe_mut_pointer()[].connect_failure = Int(native_failure)
    var calls = env.frames.reserve[Calls]().initialize(Calls()).share()
    var storage = EffectConstruction[DomainError, Environment](
        PreparedMemory(128, 32768), domain_capacity
    )
    var selected = memory(plan)
    var cleanup_memory = cleanup[DomainError](plan)
    var scoped = execution(plan, cleanup_memory)
    var settings = options(selected)
    var program = with_connection_map_error[
        Int, DomainError, Environment, Mapper, DomainUse
    ](
        storage,
        cleanup_memory,
        selected,
        scoped,
        settings^,
        Mapper(calls.try_clone()),
        DomainUse(storage.try_clone(), calls.try_clone()),
    )
    var error = expected(run(program, env))
    assert_equal(
        error.original.kind(),
        WebSocketError.Transport if native_failure else WebSocketError.InvalidProtocol,
    )
    assert_equal(calls.value().used.load(), 0)
    assert_equal(calls.value().mapped.load(), 1)
    assert_equal(facts.value().connects.load(), 1)
    assert_equal(facts.value().aborts.load(), Int64(0 if native_failure else 1))
    assert_equal(
        facts.value().disposes.load(), Int64(0 if native_failure else 1)
    )


def arbitrary_pending(mode: Int) raises:
    var plan = MemoryPlan(64 * 1024 * 1024)
    var frames = List[WebSocketFrame]()
    var env, facts = environment(frames^)
    var calls = env.frames.reserve[Calls]().initialize(Calls()).share()
    var control = (
        env.frames.reserve[AcquireControl]()
        .initialize(AcquireControl())
        .share()
    )
    if mode != 1:
        control._unsafe_mut_pointer()[].ready.store(1)
    if mode == 2:
        control._unsafe_mut_pointer()[].fail.store(1)
    var storage = EffectConstruction[WebSocketError, Environment](
        PreparedMemory(128, 32768), capacity
    )
    var selected = memory(plan)
    var cleanup_memory = cleanup[WebSocketError](plan)
    var scoped = execution(plan, cleanup_memory)
    var acquiring = pending(storage, facts, control)
    var program = with_socket[Int, Environment, Use](
        storage,
        cleanup_memory,
        selected,
        scoped,
        limits(),
        acquiring^,
        Use(storage.try_clone(), calls.try_clone(), False),
    )
    if mode == 0:
        assert_equal(success(run(program, env)), 41)
        assert_equal(success(run(program, env)), 41)
        assert_equal(control.value().started.load(), 2)
        assert_equal(calls.value().used.load(), 2)
        assert_equal(facts.value().aborts.load(), 2)
        assert_equal(facts.value().disposes.load(), 2)
    elif mode == 2:
        var failure = expected(run(program, env))
        assert_equal(failure.kind(), WebSocketError.Closed)
        assert_equal(calls.value().used.load(), 0)
        assert_equal(facts.value().aborts.load(), 0)
        assert_equal(facts.value().disposes.load(), 0)
    else:
        var graph = _GraphState[Int, WebSocketError, Environment]()
        var context = RunContext()
        while control.value().started.load() == 0:
            assert_true(not graph._unsafe_poll(program, env, context))
        context.request_cancel()
        control._unsafe_mut_pointer()[].ready.store(1)
        var terminal: Optional[
            Outcome[Int, FailureReason[WebSocketError]]
        ] = None
        while not terminal:
            terminal = graph._unsafe_poll(program, env, context)
        var interrupted = False
        var outcome = terminal.take()
        try:
            _ = outcome^.take()
        except reason:
            interrupted = reason.is_interrupted()
        assert_true(interrupted)
        assert_equal(calls.value().used.load(), 0)
        assert_equal(facts.value().aborts.load(), 1)
        assert_equal(facts.value().disposes.load(), 1)
    assert_equal(scoped.scopes.active(), 0)


def main() raises:
    fixed_socket()
    fixed_socket(True)
    fixed_socket(False, True)
    mapped_socket_protocol_refusal()
    fixed_connection()
    mapped_connection(False)
    mapped_connection(True)
    arbitrary_pending(0)
    arbitrary_pending(1)
    arbitrary_pending(2)
    print(
        "Scoped WebSocket owned acquisition, negotiation, domain mapping and"
        " disposal: PASS"
    )
