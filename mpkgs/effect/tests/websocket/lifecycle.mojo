"""Socket handshake deadline, protected retirement and independent operation gates."""
from std.testing import assert_equal, assert_true
from effect.memory.storage import MemoryPlan
from effect.core.computation import _GraphState
from effect.core.outcome import FailureReason, Defect
from effect.runtime.poll import RunContext
from effect.time.schedule import Duration
from effect.websocket.errors import WebSocketError, WebSocketOperation
from effect.websocket.values import (
    WebSocketFrame,
    WebSocketMessage,
    WebSocketText,
)
from support import Environment, environment, success, expected, run
from runtime import connection, finish


def close_success_and_idempotence() raises:
    var plan = MemoryPlan(64 * 1024 * 1024)
    var env, facts = environment(List[WebSocketFrame]())
    var socket = connection(plan, env, facts)
    var closing = socket.close[Environment]()
    _ = success(run(closing, env))
    assert_equal(facts.value().closes.load(), 1)
    assert_equal(facts.value().close_mask.load(), 0)
    assert_equal(facts.value().aborts.load(), 0)
    assert_equal(env.clock_value.clock.pending(), 0)
    var repeated = expected(run(closing, env))
    assert_equal(repeated.kind(), WebSocketError.Closed)
    # Admission precedes the already-ended observation; the second future is cold.
    assert_equal(facts.value().closes.load(), 2)
    finish(socket^, env, facts)


def close_deadline(native_first: Bool) raises:
    var plan = MemoryPlan(64 * 1024 * 1024)
    var env, facts = environment(List[WebSocketFrame]())
    var socket = connection(plan, env, facts)
    facts._unsafe_mut_pointer()[].close_ready.store(0)
    var closing = socket.close[Environment]()
    var graph = _GraphState[NoneType, WebSocketError, Environment]()
    var context = RunContext()
    context.mask_depth = 1
    while facts.value().closes.load() == 0:
        assert_true(not graph._unsafe_poll(closing, env, context))
    assert_equal(env.clock_value.clock.pending(), 1)
    try:
        var advancing = env.clock_value.clock.advance(
            env.memory(), Duration.from_milliseconds(10)
        )
        assert_true(not advancing.poll())
        if native_first:
            facts._unsafe_mut_pointer()[].close_ready.store(1)
        while True:
            if case .some(var result) = graph._unsafe_poll(
                closing, env, context
            ):
                if native_first:
                    _ = success(result^)
                    assert_equal(facts.value().aborts.load(), 0)
                else:
                    var timeout = expected(result^)
                    assert_equal(timeout.kind(), WebSocketError.CloseTimeout)
                    assert_equal(facts.value().aborts.load(), 1)
                break
        assert_true(advancing.poll())
    except error:
        raise Error("expected admitted clock advancement")
    assert_equal(env.clock_value.clock.pending(), 0)
    finish(socket^, env, facts)


def release_drains_accepted_send() raises:
    var plan = MemoryPlan(64 * 1024 * 1024)
    var env, facts = environment(List[WebSocketFrame]())
    var socket = connection(plan, env, facts)
    facts._unsafe_mut_pointer()[].send_ready.store(0)
    var sending = socket.send[Environment](
        WebSocketMessage.text(WebSocketText.from_owned(String("held")))
    )
    var graph = _GraphState[NoneType, WebSocketError, Environment]()
    var context = RunContext()
    while facts.value().sends.load() == 0:
        assert_true(not graph._unsafe_poll(sending, env, context))
    _ = success(run(socket.abort[Environment](), env))
    while True:
        if case .some(var result) = graph._unsafe_poll(sending, env, context):
            _ = success(result^)
            break
    finish(socket^, env, facts)
    assert_true(facts.value().aborts.load() >= 1)
    assert_equal(facts.value().disposes.load(), 1)


def main() raises:
    close_success_and_idempotence()
    close_deadline(False)
    close_deadline(True)
    release_drains_accepted_send()
    provider_clock_failure(0)
    provider_clock_failure(1)
    provider_clock_failure(2)
    timeout_cleanup_order()
    release_cleanup_and_drain()
    accepted_close_loss_keeps_native_failure()
    release_loss_keeps_cleanup()


from effect.core.capture import UnsafeAuditedCapture
from effect.core.computation import HasMemory
from effect.core.outcome import Outcome, LibraryDefect
from effect.memory.storage import PreparedMemory, MemoryError
from effect.runtime.poll import PendingOperation
from effect.time.schedule import HasClock
from effect.time.clock_wait import ClockTick
from effect.time.sleep_clock import SleepingClock, ClockError


@fieldwise_init
struct ClockFailure(PendingOperation, UnsafeAuditedCapture):
    comptime A = ClockTick
    comptime E = ClockError
    var kind: Int
    var done: Bool

    @staticmethod
    def audit_capture():
        pass

    def cancelled(self) -> ClockError:
        return ClockError.interrupted()

    def driver_lost(self) -> ClockError:
        return ClockError.defect(Defect(8702))

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[ClockTick, ClockError]]:
        if self.done:
            return None
        self.done = True
        if self.kind == 0:
            return Outcome[ClockTick, ClockError].failure(
                ClockError.interrupted()
            )
        if self.kind == 1:
            return Outcome[ClockTick, ClockError].failure(ClockError.overflow())
        return Outcome[ClockTick, ClockError].failure(
            ClockError.defect(Defect(8703, "selected provider clock failure"))
        )


@fieldwise_init
struct FailingClock(SleepingClock, UnsafeAuditedCapture):
    comptime Sleep = ClockFailure
    var kind: Int

    @staticmethod
    def audit_capture():
        pass

    def now(self) -> Duration:
        return Duration()

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.kind)

    def sleep(
        self, duration: Duration, context: RunContext, memory: PreparedMemory
    ) raises MemoryError -> ClockFailure:
        return ClockFailure(self.kind, False)


@fieldwise_init
struct FailingClockEnvironment(HasClock, HasMemory):
    comptime ClockType = FailingClock
    var memory_value: PreparedMemory
    var clock_value: FailingClock

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.memory_value

    def clock(ref self) -> ref[self] FailingClock:
        return self.clock_value


def provider_clock_failure(kind: Int) raises:
    var plan = MemoryPlan(64 * 1024 * 1024)
    var env, facts = environment(List[WebSocketFrame]())
    var socket = connection(plan, env, facts)
    facts._unsafe_mut_pointer()[].close_ready.store(0)
    var selected = FailingClockEnvironment(
        env.memory().try_clone(), FailingClock(kind)
    )
    var closing = socket.close[FailingClockEnvironment]()
    var result = run(closing, selected)
    try:
        _ = result^.take()
    except reason:
        assert_equal(reason.cleanup_count(), 0)
        if kind == 0:
            assert_true(reason.is_interrupted())
        else:
            var defect: Defect
            try:
                defect = reason^.take_defect()
            except other:
                raise Error("expected selected clock defect")
            if kind == 1:
                assert_equal(
                    defect.code, LibraryDefect.ClockDeadlineOverflow.code()
                )
            else:
                assert_equal(defect.code, 8703)
    assert_equal(facts.value().aborts.load(), 1)
    finish(socket^, env, facts)


from effect.core.outcome import (
    CleanupFailure,
    Refusal,
    ProviderFailure,
    Finalization,
)
from effect.memory.cleanup import PreparedCleanupConfig, PreparedCleanupPool
from runtime import identity


def cleanup_code(reason: CleanupFailure[WebSocketError]) -> Int:
    return reason.visit(
        lambda (error: WebSocketError) -> Int: error.with_transport(
            lambda (op: WebSocketOperation, defect: Defect) -> Int: defect.code
        ).or_else(-1),
        lambda (defect: Defect) -> Int: defect.code,
        lambda () -> Int: -2,
        lambda (refusal: Refusal) -> Int: -3,
        lambda (provider: ProviderFailure) -> Int: -4,
    )


def report(
    var result: Outcome[NoneType, FailureReason[WebSocketError]]
) raises -> Finalization[WebSocketError]:
    try:
        _ = result^.take()
    except reason:
        try:
            return reason^.take_finalization()
        except other:
            raise Error("expected compound socket retirement")
    raise Error("expected socket retirement failures")


def timeout_cleanup_order() raises:
    var plan = MemoryPlan(64 * 1024 * 1024)
    var env, facts = environment(List[WebSocketFrame]())
    var socket = connection(plan, env, facts)
    facts._unsafe_mut_pointer()[].close_ready.store(0)
    facts._unsafe_mut_pointer()[].abort_result = 1
    facts._unsafe_mut_pointer()[].close_result = 1
    var selected = FailingClockEnvironment(
        env.memory().try_clone(), FailingClock(2)
    )
    var closing = socket.close[FailingClockEnvironment]()
    var finished = report(run(closing, selected))
    assert_true(finished.primary.is_defect())
    assert_equal(finished.cleanups.count(), 2)
    var first = finished.cleanups.pop()
    assert_equal(cleanup_code(first.value()), 8603)
    var second = finished.cleanups.pop()
    assert_equal(cleanup_code(second.value()), 8403)
    facts._unsafe_mut_pointer()[].abort_result = 0
    finish(socket^, env, facts)


def release_cleanup_and_drain() raises:
    var plan = MemoryPlan(64 * 1024 * 1024)
    var env, facts = environment(List[WebSocketFrame]())
    var socket = connection(plan, env, facts)
    facts._unsafe_mut_pointer()[].send_ready.store(0)
    var sending = socket.send[Environment](
        WebSocketMessage.text(WebSocketText.from_owned(String("held")))
    )
    var graph = _GraphState[NoneType, WebSocketError, Environment]()
    var context = RunContext()
    while facts.value().sends.load() == 0:
        assert_true(not graph._unsafe_poll(sending, env, context))
    facts._unsafe_mut_pointer()[].abort_result = 1
    facts._unsafe_mut_pointer()[].dispose_result = 1
    var cleanup = PreparedCleanupConfig[WebSocketError].new(
        PreparedCleanupPool[WebSocketError].prepare(plan, 1, 2),
        PreparedMemory(4, 16384),
    )
    var releasing = socket^.release(
        cleanup.reserve_failures(env.memory()), identity
    )
    assert_true(not releasing.poll(context))
    assert_equal(facts.value().disposes.load(), 0)
    while True:
        if case .some(var sent) = graph._unsafe_poll(sending, env, context):
            _ = success(sent^)
            break
    while True:
        if case .some(var result) = releasing.poll(context):
            var finished = report(result^)
            assert_true(finished.primary.is_success())
            assert_equal(finished.cleanups.count(), 2)
            var first = finished.cleanups.pop()
            assert_equal(cleanup_code(first.value()), 8603)
            var second = finished.cleanups.pop()
            assert_equal(cleanup_code(second.value()), 8503)
            break
    assert_equal(facts.value().disposes.load(), 1)
    assert_true(not releasing.poll(context))


from effect.time.sleep_clock import PreparedSleepClock
from effect.websocket.lifecycle import WebSocketClose, _CloseCapture
from support import Socket


def accepted_close_loss_keeps_native_failure() raises:
    var plan = MemoryPlan(64 * 1024 * 1024)
    var env, facts = environment(List[WebSocketFrame]())
    var socket = connection(plan, env, facts)
    var context = RunContext()
    var closing = WebSocketClose[Socket, PreparedSleepClock].make[Environment](
        _CloseCapture[Socket](socket._inner.try_clone()), env, context
    )
    assert_true(not closing.poll(context))
    assert_equal(facts.value().closes.load(), 1)
    facts._unsafe_mut_pointer()[].close_result = 1
    var lost = closing.settle_driver_loss()
    var error: WebSocketError
    try:
        error = lost^.take_expected()
    except other:
        raise Error("expected actual close failure after owned join")
    assert_equal(
        error.with_transport(
            lambda (op: WebSocketOperation, defect: Defect) -> Int: defect.code
        ).or_else(-1),
        8403,
    )
    assert_equal(env.clock_value.clock.pending(), 0)
    assert_true(not closing.poll(context))
    finish(socket^, env, facts)


def release_loss_keeps_cleanup() raises:
    var plan = MemoryPlan(64 * 1024 * 1024)
    var env, facts = environment(List[WebSocketFrame]())
    var socket = connection(plan, env, facts)
    facts._unsafe_mut_pointer()[].abort_result = 1
    facts._unsafe_mut_pointer()[].dispose_result = 1
    var cleanup = PreparedCleanupConfig[WebSocketError].new(
        PreparedCleanupPool[WebSocketError].prepare(plan, 1, 2),
        PreparedMemory(4, 16384),
    )
    var releasing = socket^.release(
        cleanup.reserve_failures(env.memory()), identity
    )
    var context = RunContext()
    assert_true(not releasing.poll(context))
    var lost = releasing.settle_driver_loss()
    var finished: Finalization[WebSocketError]
    try:
        finished = lost^.take_finalization()
    except other:
        raise Error("expected retained retirement failures")
    assert_true(finished.primary.is_success())
    assert_equal(finished.cleanups.count(), 2)
    var first = finished.cleanups.pop()
    assert_equal(cleanup_code(first.value()), 8603)
    var second = finished.cleanups.pop()
    assert_equal(cleanup_code(second.value()), 8503)
    assert_equal(facts.value().disposes.load(), 1)
