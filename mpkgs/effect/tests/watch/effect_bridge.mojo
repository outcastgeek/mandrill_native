from std.testing import assert_equal, assert_true, assert_false
from effect.concurrent.watch import (
    HasWatch,
    WatchReceiver,
    WatchSender,
    WatchError,
    prepared_watch,
    changed_effect,
    borrow_and_update_effect,
)
from effect.core.computation import _GraphState
from effect.core.outcome import (
    FailurePolicy,
    FailureReason,
    Refusal,
    Defect,
    ProviderFailure,
    Finalization,
)
from effect.memory.storage import PreparedMemory, MemoryError
from effect.runtime.poll import RunContext


@fieldwise_init
struct Environment(HasWatch):
    comptime Item = Int
    var frames: PreparedMemory
    var receiver: WatchReceiver[Int]

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames

    def watch_receiver[
        origin: MutOrigin
    ](ref[origin] self) -> ref[origin] WatchReceiver[Int]:
        return self.receiver


struct Policy(FailurePolicy):
    comptime E = WatchError

    def __init__(out self):
        pass

    def refusal(self, var reason: Refusal) -> WatchError:
        return WatchError(-reason.code)

    def interruption(self) -> WatchError:
        return WatchError(WatchError.Interrupted)

    def defect(self, var reason: Defect) -> WatchError:
        return WatchError(-100 - reason.code)

    def provider_failure(self, reason: ProviderFailure) -> WatchError:
        return WatchError(-200 - reason.code)

    def finalization(self, var reason: Finalization[WatchError]) -> WatchError:
        return WatchError(-300)


def on_memory(error: MemoryError) -> WatchError:
    return WatchError(-error.code)


def publish(sender: WatchSender[Int], value: Int) raises:
    var result = sender.publish_retained(value)
    try:
        _ = result^.take()
    except error:
        raise Error("watch publication refused")


def main() raises:
    var control = PreparedMemory(1, 2048)
    var listeners = PreparedMemory(1, 128)
    var versions = PreparedMemory(3, 128)
    var prepared = prepared_watch(control, listeners, versions, 1)
    var sender: WatchSender[Int]
    var receiver: WatchReceiver[Int]
    try:
        sender, receiver = prepared^.take()
    except error:
        raise Error("watch preparation refused")
    var frames = PreparedMemory(8, 2048)
    var env = Environment(frames.try_clone(), receiver^)
    var construction = PreparedMemory(4, 2048)
    var changed = changed_effect[Environment, on_memory](construction)
    var snapshot = borrow_and_update_effect[Environment, on_memory](
        construction
    )
    var context = RunContext()
    var first = _GraphState[NoneType, WatchError, Environment]()
    assert_false(Bool(first._unsafe_poll(changed, env, context)))
    assert_equal(listeners.usage().active, 1)
    publish(sender, 2)
    publish(sender, 3)
    var observed = first._unsafe_poll(changed, env, context)
    assert_true(Bool(observed))
    assert_true(observed.take().is_success())
    var next = _GraphState[NoneType, WatchError, Environment]()
    assert_false(Bool(next._unsafe_poll(changed, env, context)))
    next._request_interrupt()
    var stopped = next._unsafe_poll(changed, env, context)
    var interrupted = False
    try:
        _ = stopped.take().take()
    except reason:
        interrupted = reason.is_interrupted()
    assert_true(interrupted)
    assert_equal(context.interrupted(), False)
    assert_equal(listeners.usage().active, 1)
    publish(sender, 4)
    var ready = snapshot.run(env, Policy())
    try:
        var current = ready^.take()
        var view = current.take()
        assert_equal(view.value(), 4)
    except error:
        _ = error
        raise Error("watch snapshot failed")
    _ = sender^
    var closed = changed.run(env, Policy())
    var code = 0
    try:
        _ = closed^.take()
    except error:
        code = error.code
    assert_equal(code, WatchError.Closed)
    _ = first^
    _ = next^
    assert_equal(frames.usage().active, 0)
    _ = env^
    assert_equal(control.usage().active, 0)
    assert_equal(listeners.usage().active, 0)
    assert_equal(versions.usage().active, 0)
    print(
        "watch Effect: R-selected same cursor, coalescing, cancellation"
        " preserves receiver, latest view and closure passed"
    )
