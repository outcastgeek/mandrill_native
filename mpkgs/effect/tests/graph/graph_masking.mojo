from effect.core.computation import Effect, Exit, HasMemory, _GraphState
from effect.memory.storage import PreparedMemory, MemoryError, SharedSlot
from effect.core.outcome import (
    Outcome,
    FailureReason,
    FailurePolicy,
    Refusal,
    ProviderFailure,
    Defect,
    Finalization,
    classify,
)
from effect.runtime.poll import RunContext, PendingOperation
from std.testing import assert_equal, assert_false


@fieldwise_init
struct Env(HasMemory):
    var storage: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.storage


@fieldwise_init
struct Value(Movable):
    var value: Int
    var maps: SharedSlot[Int]


@fieldwise_init
struct Capture(Movable):
    var calls: Pointer[Int, MutUnsafeUntrackedOrigin]
    var depth: Pointer[Int, MutUnsafeUntrackedOrigin]
    var maps: SharedSlot[Int]
    var fail: Bool


@fieldwise_init
struct Protected(PendingOperation):
    comptime A = Value
    comptime E = FailureReason[Int]
    var depth: Pointer[Int, MutUnsafeUntrackedOrigin]
    var maps: Optional[SharedSlot[Int]]
    var step: Int
    var fail: Bool

    def request_interrupt(mut self):
        self.depth[] = -1

    def poll(mut self, mut context: RunContext) -> Optional[Exit[Value, Int]]:
        self.depth[] = context.mask_depth
        if self.step < 2:
            self.step += 1
            context.request_cancel()
            return None
        if self.fail:
            return Exit[Value, Int].failure(FailureReason[Int].expected(7))
        return Exit[Value, Int].success(Value(42, self.maps.take()))

    def cancelled(self) -> FailureReason[Int]:
        return FailureReason[Int].interrupted()

    def driver_lost(self) -> FailureReason[Int]:
        return FailureReason[Int].defected(Defect(-21, "lost"))


@fieldwise_init
struct Policy(FailurePolicy):
    comptime E = Int

    def refusal(self, var reason: Refusal) -> Int:
        return -reason.code

    def interruption(self) -> Int:
        return -20

    def provider_failure(self, reason: ProviderFailure) -> Int:
        return -30

    def defect(self, var reason: Defect) -> Int:
        return -40

    def finalization(self, var reason: Finalization[Int]) -> Int:
        return -50


def factory(
    capture: Capture, mut env: Env, context: RunContext
) raises MemoryError -> Protected:
    capture.calls[] += 1
    return Protected(capture.depth, capture.maps.try_clone(), 0, capture.fail)


def inside(var value: Value) -> Value:
    value.maps._unsafe_mut_pointer()[] += 1
    return value^


def outside(var value: Value) -> Value:
    value.maps._unsafe_mut_pointer()[] += 100
    return value^


def refusal(error: MemoryError) -> Int:
    return -error.code


def pointer(mut value: Int) -> Pointer[Int, MutUnsafeUntrackedOrigin]:
    return Pointer[Int, MutUnsafeUntrackedOrigin](
        unsafe_from_address=Int(Pointer(to=value))
    )


def finish(var terminal: Optional[Exit[Value, Int]]) raises -> Int:
    if not terminal:
        raise Error("expected terminal poll")
    var exit = terminal.take()
    try:
        var value = exit^.take()
        return value.value
    except reason:
        return classify[Policy](reason^, Policy())


def main() raises:
    var construction = PreparedMemory(40, 1024)
    var layout = Effect[Value, Int, Env].pending_execution_layout[Protected]()
    var env = Env(
        PreparedMemory(
            20, max(1024, layout.size()), max(64, layout.alignment())
        )
    )
    var calls = 0
    var depth = 0
    var counters = PreparedMemory(1, 64)
    var maps = counters.reserve[Int]().initialize(0).share()
    var source = Effect[
        Value, Int, Env
    ]._unsafe_pending_reason_fallible_context[
        Capture, Protected, factory, refusal
    ](
        Capture(pointer(calls), pointer(depth), maps.try_clone(), False),
        construction,
    )
    var within = source^.map[Value, inside, refusal](construction)
    var protected = within^.uninterruptible(construction)
    var program = protected^.map[Value, outside, refusal](construction)
    var state = _GraphState[Value, Int, Env]()
    var context = RunContext()
    assert_false(Bool(state._unsafe_poll(program, env, context)))
    assert_equal(context.mask_depth, 0)
    assert_equal(depth, 1)
    state._request_interrupt()
    assert_equal(depth, 1)
    assert_false(Bool(state._unsafe_poll(program, env, context)))
    assert_equal(context.mask_depth, 0)
    assert_equal(finish(state._unsafe_poll(program, env, context)), -20)
    assert_equal(maps.value(), 1)
    assert_equal(calls, 1)
    assert_equal(context.mask_depth, 0)
    var precancelled = _GraphState[Value, Int, Env]()
    var before = RunContext()
    before.request_cancel()
    assert_equal(finish(precancelled._unsafe_poll(program, env, before)), -20)
    assert_equal(calls, 1)
    assert_equal(before.mask_depth, 0)
    var terminal_source = Effect[
        Value, Int, Env
    ]._unsafe_pending_reason_fallible_context[
        Capture, Protected, factory, refusal
    ](
        Capture(pointer(calls), pointer(depth), maps.try_clone(), False),
        construction,
    )
    var terminal_program = terminal_source^.uninterruptible(construction)
    var terminal_state = _GraphState[Value, Int, Env]()
    var terminal_context = RunContext()
    assert_false(
        Bool(
            terminal_state._unsafe_poll(terminal_program, env, terminal_context)
        )
    )
    assert_false(
        Bool(
            terminal_state._unsafe_poll(terminal_program, env, terminal_context)
        )
    )
    assert_equal(
        finish(
            terminal_state._unsafe_poll(terminal_program, env, terminal_context)
        ),
        42,
    )
    assert_equal(terminal_context.mask_depth, 0)
    var nested_source = Effect[
        Value, Int, Env
    ]._unsafe_pending_reason_fallible_context[
        Capture, Protected, factory, refusal
    ](
        Capture(pointer(calls), pointer(depth), maps.try_clone(), False),
        construction,
    )
    var nested_inner = nested_source^.uninterruptible(construction)
    var nested = nested_inner^.uninterruptible(construction)
    var ambient = RunContext()
    ambient.mask_depth = 3
    ambient.request_cancel()
    var child = _GraphState[Value, Int, Env]()
    assert_false(Bool(child._unsafe_poll(nested, env, ambient)))
    assert_equal(ambient.mask_depth, 3)
    assert_equal(depth, 5)
    assert_false(Bool(child._unsafe_poll(nested, env, ambient)))
    assert_equal(ambient.mask_depth, 3)
    assert_equal(finish(child._unsafe_poll(nested, env, ambient)), 42)
    assert_equal(ambient.mask_depth, 3)
    var failing = Effect[
        Value, Int, Env
    ]._unsafe_pending_reason_fallible_context[
        Capture, Protected, factory, refusal
    ](
        Capture(pointer(calls), pointer(depth), maps.try_clone(), True),
        construction,
    )
    var protected_failure = failing^.uninterruptible(construction)
    var failed = _GraphState[Value, Int, Env]()
    var failure_context = RunContext()
    assert_false(
        Bool(failed._unsafe_poll(protected_failure, env, failure_context))
    )
    assert_false(
        Bool(failed._unsafe_poll(protected_failure, env, failure_context))
    )
    assert_equal(
        finish(failed._unsafe_poll(protected_failure, env, failure_context)), 7
    )
    assert_equal(failure_context.mask_depth, 0)
    assert_equal(env.storage.usage().active, 0)
    print(
        "graph masking: pre-cancel skip, pending masks, nested ambient"
        " restoration, protected failure retained"
    )
