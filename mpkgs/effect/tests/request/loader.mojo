"""Cold owned loader graph, real suspension, cancellation and native driver settlement."""
from std.runtime._asyncrt import create_raising_task
from std.testing import assert_equal, assert_true, assert_false
from effect.data._request_loader import _PreparedLoader, _request_context
from effect.data.request_batch import (
    PreparedRequestBatch,
    PreparedResolvedBatch,
)
from effect.data.request_resolver import RequestResolverError
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from effect.core.computation import Effect, HasMemory, Exit
from effect.core.outcome import Outcome, FailureReason, Refusal, Defect
from effect.memory.storage import (
    PreparedMemory,
    SharedSlot,
    MemoryError,
    MemoryPlan,
)
from effect.runtime.poll import PendingOperation, RunContext
from effect.runtime.trace import SpanId
from effect.runtime.wake import _RunWake
from effect.memory.frames import RunFrames
from effect.runtime.async_run import owned_run, drive_run

comptime Writer = PreparedRequestBatch[Int, Int, Int]


@fieldwise_init
struct Env(HasMemory):
    var frames: PreparedMemory
    var recipes: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames


@fieldwise_init
struct State(Movable, UnsafeAuditedCapture):
    var writer: Optional[Writer]
    var turn: Int

    @staticmethod
    def audit_capture():
        require_owned_capture[Writer]()

    def poll(mut self, context: RunContext) -> Optional[Exit[Writer, Int]]:
        if self.turn == 0:
            self.turn = 1
            return None
        if context.interrupted():
            self.writer = None
            return Exit[Writer, Int].failure(FailureReason[Int].interrupted())
        var writer = self.writer.take()
        while True:
            var item = writer.next_request()
            if not item:
                break
            try:
                writer.push(Exit[Int, Int].success(item.take() * 2))
            except error:
                return Exit[Writer, Int].failure(
                    FailureReason[Int].refused(
                        Refusal(error.requested, error.available, 1, error.code)
                    )
                )
        return Exit[Writer, Int].success(writer^)


@fieldwise_init
struct Pending(PendingOperation, UnsafeAuditedCapture):
    comptime A = Writer
    comptime E = FailureReason[Int]
    var state: Optional[SharedSlot[State]]
    var refusal: Optional[MemoryError]

    @staticmethod
    def audit_capture():
        require_owned_capture[State]()

    def poll(mut self, mut context: RunContext) -> Optional[Exit[Writer, Int]]:
        if not self.state:
            ref error = self.refusal.value()
            return Exit[Writer, Int].failure(
                Self.E.refused(
                    Refusal(error.requested, error.available, 1, error.code)
                )
            )
        var result = self.state.value()._unsafe_mut_pointer()[].poll(context)
        _ = self.state
        return result^

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect(1, "fixture accepted loader lost"))


def pending(capture: SharedSlot[State], mut env: Env) -> Pending:
    try:
        return Pending(capture.try_clone(), None)
    except error:
        return Pending(None, error^)


def on_memory(error: MemoryError) -> Int:
    return -error.code


def make(var input: Writer, mut env: Env) -> Effect[Writer, Int, Env]:
    try:
        var state = (
            env.frames.reserve[State]().initialize(State(input^, 0)).share()
        )
        return Effect[Writer, Int, Env].pending_reason[
            SharedSlot[State], Pending, pending, on_memory
        ](state^, env.recipes)
    except error:
        return Effect[Writer, Int, Env].refused(error^, on_memory)


def success[
    A: Movable & Deinitable, E: Movable & Deinitable
](var value: Outcome[A, E]) raises -> A:
    try:
        return value^.take()
    except reason:
        raise Error("unexpected typed failure")


def context_authorities() raises:
    var plan = MemoryPlan(8 * 1024 * 1024)
    var memory = PreparedMemory(16, 2048)
    var selected = RunFrames(PreparedMemory(32, 4096), PreparedMemory(32, 4096))
    selected = selected^.with_cancellation(plan, 16, 4)
    selected = selected^.with_child_cancellation_groups(plan, 32, 4, 8, 4)
    var source = RunContext()
    selected._configure_context(source)
    source.trace.span = SpanId("request-owned-loader", memory)
    source._wake = _RunWake.prepare(memory)
    var work = selected.work().identity()
    var cleanup = selected.cleanup().identity()
    var roots = (
        selected._cancellations.value()._children._unsafe_memory.identity()
    )
    var children = (
        selected._child_cancellations.value()._children._unsafe_memory.identity()
    )
    var captured = _request_context(source)
    source.request_cancel()
    _ = source^
    _ = selected^
    assert_false(captured.interrupted())
    assert_false(Bool(captured._wake))
    assert_false(Bool(captured._cancellation))
    assert_equal(captured.work_memory(memory).identity(), work)
    assert_equal(captured.cleanup_memory(memory).identity(), cleanup)
    assert_equal(
        captured._root_cancellations.value()._children._unsafe_memory.identity(),
        roots,
    )
    assert_equal(
        captured._child_cancellations.value()._children._unsafe_memory.identity(),
        children,
    )
    assert_equal(
        String(captured.trace.span_text().value()), "request-owned-loader"
    )
    _ = captured^
    assert_equal(memory.usage().active, 0)


def main() raises:
    context_authorities()
    var memory = PreparedMemory(64, 8192)
    var recipes = PreparedMemory(4, 8192)
    var control = PreparedMemory(3, 8192)
    var input = Writer(memory, 2, 0)
    input._install(7)
    input._install(9)
    comptime Loader = _PreparedLoader[Int, Int, Int, Env, make]
    var operation = Loader(
        input^, Env(memory.try_clone(), recipes.try_clone()), memory, 0
    )
    assert_equal(recipes.usage().active, 0)
    var driver, observer = owned_run(control, operation^)
    assert_false(driver.poll())
    var task = create_raising_task(drive_run(driver))
    task^.wait()
    var available = observer.poll()
    var output = success(available.take())
    assert_equal(len(output), 2)
    var first = output.pop_front()
    var value = success(first.take())
    assert_equal(value.value(), 14)
    _ = value^
    var second = output.pop_front()
    var last = success(second.take())
    assert_equal(last.value(), 18)
    _ = last^
    _ = output^
    _ = driver^
    _ = observer^
    assert_equal(memory.usage().active, 0)
    assert_equal(recipes.usage().active, 0)
    assert_equal(control.usage().active, 0)
    var stopped_input = Writer(memory, 1, 0)
    stopped_input._install(5)
    var stopped = Loader(
        stopped_input^, Env(memory.try_clone(), recipes.try_clone()), memory, 0
    )
    stopped.request_interrupt()
    var before_make = recipes.usage().attempts
    var before_context = RunContext()
    var stopped_result = stopped.poll(before_context)
    var interrupted_before_make = False
    try:
        var stopped_outcome = stopped_result.take()
        _ = stopped_outcome^.take()
    except reason:
        interrupted_before_make = reason.is_interrupted()
    assert_true(interrupted_before_make)
    assert_equal(recipes.usage().attempts, before_make)
    _ = stopped^
    assert_equal(memory.usage().active, 0)
    var cancel_input = Writer(memory, 1, 0)
    cancel_input._install(10)
    var cancel_loader = Loader(
        cancel_input^, Env(memory.try_clone(), recipes.try_clone()), memory, 0
    )
    var context = RunContext()
    assert_false(cancel_loader.poll(context))
    context.request_cancel()
    cancel_loader.request_interrupt()
    var terminal = cancel_loader.poll(context)
    var cancelled = terminal.take()
    try:
        _ = cancelled^.take()
        raise FailureReason[RequestResolverError[Int]].expected(
            RequestResolverError[Int].uncompleted()
        )
    except reason:
        assert_true(reason.is_interrupted())
    _ = cancel_loader^
    assert_equal(memory.usage().active, 0)
    assert_equal(recipes.usage().active, 0)
    var lost_input = Writer(memory, 1, 0)
    lost_input._install(20)
    var lost_loader = Loader(
        lost_input^, Env(memory.try_clone(), recipes.try_clone()), memory, 0
    )
    var lost_driver, lost_observer = owned_run(control, lost_loader^)
    assert_false(lost_driver.poll())
    _ = lost_driver^
    var loss = lost_observer.poll()
    var lost = loss.take()
    assert_true(lost.is_failure())
    var defect = False
    try:
        _ = lost^.take()
    except reason:
        try:
            var facts = reason^.take_defect()
            defect = facts.code == 1
        except other:
            defect = False
    assert_true(defect)
    _ = lost_observer^
    assert_equal(memory.usage().active, 0)
    assert_equal(recipes.usage().active, 0)
    assert_equal(control.usage().active, 0)
    print(
        "request loader: cold raw graph, pending native driver, ordered results"
        " and cancel settlement: PASS"
    )
