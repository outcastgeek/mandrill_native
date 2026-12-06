from effect.runtime.async_run import (
    EffectOperation,
    RunObserver,
    RunDriver,
    PendingOperation,
    RunContext,
    drive_run,
    start_effect,
)
from std.builtin._coroutine import _coro_resume_fn
from std.runtime._asyncrt import create_raising_task
from effect.core.computation import Effect, HasMemory
from effect.memory.storage import (
    PreparedMemory,
    MemoryError,
    Reservation,
    SharedSlot,
)
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from effect.core.outcome import (
    Outcome,
    FailurePolicy,
    Refusal,
    Defect,
    ProviderFailure,
    Finalization,
    FailureReason,
    CleanupFailure,
    CleanupRecord,
    PrimaryOutcome,
    ReadyCleanup,
)
from std.testing import assert_equal, assert_true, TestSuite
from std.time import monotonic, sleep


@fieldwise_init
struct Calls(Movable):
    var count: Int
    var gate: Int
    var polls: Int


@fieldwise_init
struct Environment(HasMemory):
    var backing: PreparedMemory
    var calls: SharedSlot[Calls]

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.backing


def work(value: Int, mut environment: Environment) -> Outcome[Int, Int]:
    environment.calls._unsafe_mut_pointer()[].count += 1
    return Outcome[Int, Int].success(value)


def on_memory(error: MemoryError) -> Int:
    return -100 - error.code


def recipe_memory_error(error: MemoryError) -> Int:
    return 400 + error.code


def on_cancel() -> Int:
    return -1


def on_driver_loss() -> Int:
    return -2


struct Errors(FailurePolicy):
    comptime E = Int
    var cancellation_code: Int

    def __init__(out self, cancellation_code: Int = -1):
        self.cancellation_code = cancellation_code

    def interruption(self) -> Int:
        return self.cancellation_code

    def refusal(self, var reason: Refusal) -> Int:
        return -100 - reason.code

    def provider_failure(self, reason: ProviderFailure) -> Int:
        return -200 - reason.code

    def defect(self, var reason: Defect) -> Int:
        return self.cancellation_code * 2

    def finalization(self, var reason: Finalization[Int]) -> Int:
        var primary = reason.primary.visit(
            lambda () -> Int: 0,
            lambda (error: Int) -> Int: 0,
            lambda (defect: Defect) -> Int: 0,
            lambda () -> Int: -1,
            lambda (refusal: Refusal) -> Int: refusal.code,
            lambda (provider: ProviderFailure) -> Int: 0,
        )
        # Root-switch settlement preserves its original interruption and cleanup.
        if primary == -1 and reason.cleanups.count() == 1:
            var cleanup = reason.cleanups.pop()
            if case .some(var failure) = cleanup^:
                return failure.visit(
                    lambda (error: Int) -> Int: error,
                    lambda (defect: Defect) -> Int: 0,
                    lambda () -> Int: 0,
                    lambda (refusal: Refusal) -> Int: 0,
                    lambda (provider: ProviderFailure) -> Int: 0,
                )
        return -300


def test_effect_driver_bridge() raises:
    var construction = PreparedMemory(8, 1024)
    var control = construction.reserve[Calls]()
    var calls = control^.initialize(Calls(0, 0, 0)).share()
    var pointer = calls._unsafe_mut_pointer()
    var recipe = Effect[Int, Int, Environment].leaf[Int, work, on_memory](
        42, construction
    )
    var environment = Environment(PreparedMemory(8, 1024), calls.try_clone())
    var admitted = start_effect(Errors(), recipe^, environment^)
    var (driver, observer) = admitted^.take()
    assert_equal(pointer[].count, 0)
    assert_true(driver.poll())
    var result = observer.poll()
    if case .some(var outcome) = result^:
        assert_equal(outcome^.take(), 42)
    else:
        raise Error("missing effect result")
    assert_equal(pointer[].count, 1)
    _ = calls


def test_effect_prestart_cancel() raises:
    var construction = PreparedMemory(8, 1024)
    var control = construction.reserve[Calls]()
    var calls = control^.initialize(Calls(0, 0, 0)).share()
    var pointer = calls._unsafe_mut_pointer()
    var recipe = Effect[Int, Int, Environment].leaf[Int, work, on_memory](
        42, construction
    )
    var environment = Environment(PreparedMemory(8, 1024), calls.try_clone())
    var admitted = start_effect(Errors(-7), recipe^, environment^)
    var (driver, observer) = admitted^.take()
    driver.request_cancel()
    assert_true(driver.poll())
    var result = observer.poll()
    if case .some(var outcome) = result^:
        var failed = False
        try:
            _ = outcome^.take()
        except error:
            assert_equal(error, -7)
            failed = True
        assert_true(failed)
    else:
        raise Error("missing cancelled result")
    assert_equal(pointer[].count, 0)
    _ = calls


__async def await_effect(
    mut input: Optional[Tuple[Effect[Int, Int, Environment], Environment]],
) raises -> Outcome[Int, Int]:
    var recipe, environment = input.take()
    var admitted = start_effect(Errors(), recipe^, environment^)
    comptime Driver = RunDriver[EffectOperation[Int, Environment, Errors]]
    var pair: Tuple[Driver, RunObserver[Int, Int]]
    try:
        pair = admitted^.take()
    except error:
        return Outcome[Int, Int].failure(error)
    var driver, observer = pair^
    var task = create_raising_task(drive_run(driver))
    var settled = __await observer
    _ = task^.wait()
    guard case .some(var outcome) = settled^ else:
        raise Error("effect driver settled without an outcome")
    return outcome^


def test_effect_admission_typed_refusal() raises:
    var construction = PreparedMemory(8, 1024)
    var control = construction.reserve[Calls]()
    var calls = control^.initialize(Calls(0, 0, 0)).share()
    var pointer = calls._unsafe_mut_pointer()
    var recipe = Effect[Int, Int, Environment].leaf[
        Int, work, recipe_memory_error
    ](42, construction)
    var empty = Environment(PreparedMemory(0, 1024), calls.try_clone())
    var sync_error = 0
    try:
        _ = recipe.run(empty, Errors()).take()
    except error:
        sync_error = error
    assert_equal(sync_error, 400 + MemoryError.NoSlot)
    var startup_memory = PreparedMemory(1, 1024)
    var environment = Environment(startup_memory.try_clone(), calls.try_clone())
    var input: Optional[Tuple[Effect[Int, Int, Environment], Environment]] = (
        recipe^,
        environment^,
    )
    var task = create_raising_task(await_effect(input))
    var outcome = task^.wait()
    var failed = False
    try:
        _ = outcome^.take()
    except error:
        assert_equal(error, sync_error)
        failed = True
    assert_true(failed)
    assert_equal(startup_memory.usage().active, 0)
    var refused = Effect[Int, Int, Environment].refused(
        MemoryError(MemoryError.Closed), recipe_memory_error
    )
    var refused_start = start_effect(Errors(), refused^, empty^)
    var refused_code = 0
    try:
        _ = refused_start^.take()
    except error:
        refused_code = error
    assert_equal(refused_code, 400 + MemoryError.Closed)
    assert_equal(pointer[].count, 0)
    _ = calls


@fieldwise_init
struct PendingLeaf(PendingOperation, UnsafeAuditedCapture):
    comptime A = Int
    comptime E = FailureReason[Int]
    var state: Optional[SharedSlot[Calls]]
    var refusal: Optional[MemoryError]

    @staticmethod
    def audit_capture():
        # The optional representation owns only a checked counted Calls slot
        # and bounded MemoryError facts; it contains no borrowed control pointer.
        require_owned_capture[Calls]()
        require_owned_capture[MemoryError]()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Int, Self.E]]:
        guard case .some(held) = self.state else:
            if case .some(error) = self.refusal:
                return Outcome[Int, Self.E].failure(
                    Self.E.refused(
                        Refusal(error.requested, error.available, 0, error.code)
                    )
                )
            return Outcome[Int, Self.E].failure(
                Self.E.defected(Defect(1, "missing admitted counter owner"))
            )
        var pointer = held._unsafe_mut_pointer()
        pointer[].polls += 1
        if pointer[].gate == 0:
            return None
        if context.interrupted():
            return Outcome[Int, Self.E].failure(Self.E.interrupted())
        return Outcome[Int, Self.E].success(42)

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect(1, "pending bridge driver lost"))


def pending_factory(
    capture: SharedSlot[Calls], mut environment: Environment
) -> PendingLeaf:
    try:
        var retained = capture.try_clone()
        environment.calls._unsafe_mut_pointer()[].count += 1
        return PendingLeaf(retained^, None)
    except error:
        return PendingLeaf(None, error^)


__async def await_pending(
    mut observer: RunObserver[Int, Int], mut observed: Int
) raises:
    var result = __await observer
    if case .some(var value) = result^:
        try:
            observed = value^.take()
        except error:
            observed = error


def test_pending_effect_native_await() raises:
    var construction = PreparedMemory(8, 1024)
    var control = construction.reserve[Calls]()
    var calls = control^.initialize(Calls(0, 0, 0)).share()
    var pointer = calls._unsafe_mut_pointer()
    var recipe = Effect[Int, Int, Environment].pending_reason[
        SharedSlot[Calls],
        PendingLeaf,
        pending_factory,
        on_memory,
    ](calls.try_clone(), construction)
    var environment = Environment(PreparedMemory(16, 2048), calls.try_clone())
    var admitted = start_effect(Errors(), recipe^, environment^)
    var (driver, observer) = admitted^.take()
    assert_equal(pointer[].count, 0)
    assert_true(not driver.poll())
    assert_equal(pointer[].count, 1)
    var observed = 0
    var task = create_raising_task(await_pending(observer, observed))
    var deadline = monotonic() + 5_000_000_000
    while not observer.is_waiting() and monotonic() < deadline:
        sleep(0.000001)
    var parked = observer.is_waiting()
    var suspended_value = observed
    pointer[].gate = 1
    var completed = driver.poll()
    _ = task^.wait()
    assert_true(parked)
    assert_equal(suspended_value, 0)
    assert_true(completed)
    assert_equal(observed, 42)
    assert_equal(pointer[].count, 1)
    assert_equal(pointer[].polls, 2)
    _ = calls


def discard_effect_driver(
    var driver: RunDriver[EffectOperation[Int, Environment, Errors]]
):
    pass


def test_effect_stateful_driver_loss() raises:
    var construction = PreparedMemory(8, 1024)
    var control = construction.reserve[Calls]()
    var calls = control^.initialize(Calls(0, 0, 0)).share()
    var pointer = calls._unsafe_mut_pointer()
    var recipe = Effect[Int, Int, Environment].leaf[Int, work, on_memory](
        42, construction
    )
    var environment = Environment(PreparedMemory(8, 1024), calls.try_clone())
    var admitted = start_effect(Errors(-7), recipe^, environment^)
    var (driver, observer) = admitted^.take()
    discard_effect_driver(driver^)
    var result = observer.poll()
    var failed = False
    if case .some(var outcome) = result^:
        try:
            _ = outcome^.take()
        except error:
            assert_equal(error, -14)
            failed = True
    assert_true(failed)
    assert_equal(pointer[].count, 0)
    _ = calls


@fieldwise_init
struct RootSwitch(PendingOperation):
    comptime A = Int
    comptime E = FailureReason[Int]
    var calls: Optional[SharedSlot[Calls]]
    var cleanup: Optional[Reservation[CleanupRecord[Int]]]

    def request_interrupt(mut self):
        if case .some(ref calls) = self.calls:
            calls._unsafe_mut_pointer()[].count += 1

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Int, Self.E]]:
        if case .some(ref calls) = self.calls:
            var state = calls._unsafe_mut_pointer()
            state[].polls += 1
            if state[].gate == 0:
                return None
        if not context.interrupted():
            return Outcome[Int, Self.E].success(42)
        return Outcome[Int, Self.E].failure(self.settle_driver_loss())

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(
            Defect(1, "pending root-switch probe lost its driver")
        )

    def settle_driver_loss(mut self) -> Self.E:
        if self.cleanup:
            var slot = self.cleanup.take()
            return Self.E.finalization_failed(
                Finalization(
                    PrimaryOutcome[Int].interrupted(),
                    ReadyCleanup(slot^, CleanupFailure[Int].failure(73)),
                )
            )
        return self.driver_lost()


def switch_pending(backing: PreparedMemory, mut env: Environment) -> RootSwitch:
    try:
        var slot = env.backing.reserve[CleanupRecord[Int]]()
        var calls = env.calls.try_clone()
        env.backing = backing.try_clone()
        return RootSwitch(calls^, slot^)
    except:
        return RootSwitch(None, None)


def next_after_switch(
    var value: Int, mut env: Environment
) -> Effect[Int, Int, Environment]:
    env.calls._unsafe_mut_pointer()[].count += 100
    return Effect[Int, Int, Environment].leaf[Int, work, on_memory](
        value, env.backing
    )


def test_pending_factory_cannot_move_run_to_foreign_root() raises:
    for lose_driver in [False, True]:
        var recipes = PreparedMemory(8, 2048)
        var frames = PreparedMemory(16, 2048)
        var foreign = PreparedMemory(8, 2048)
        var control = frames.reserve[Calls]()
        var calls = control^.initialize(Calls(0, 0, 0)).share()
        var env = Environment(frames.try_clone(), calls.try_clone())
        var pending = Effect[Int, Int, Environment].pending_reason[
            PreparedMemory, RootSwitch, switch_pending, on_memory
        ](foreign.try_clone(), recipes)
        var recipe = pending^.bind[Int, next_after_switch, on_memory](recipes)
        var driver, observer = start_effect(Errors(), recipe^, env^).take()
        assert_equal(driver.poll(), False)
        assert_equal(observer.is_ready(), False)
        assert_equal(calls.value().count, 1)
        if lose_driver:
            discard_effect_driver(driver^)
        else:
            calls._unsafe_mut_pointer()[].gate = 1
            assert_true(driver.poll())
            _ = driver^
        guard case .some(var result) = observer.poll() else:
            raise Error("pending root change did not publish settlement")
        var error = 0
        try:
            _ = result^.take()
        except reason:
            error = reason
        assert_equal(error, 73)
        assert_equal(calls.value().count, 1)
        assert_equal(foreign.usage().attempts, 0)
        _ = observer^
        _ = calls^
        assert_equal(frames.usage().active, 0)


@fieldwise_init
struct SelectableEnvironment(HasMemory):
    var primary: PreparedMemory
    var alternate: PreparedMemory
    var calls: SharedSlot[Calls]

    def memory(ref self) -> ref[self] PreparedMemory:
        if self.calls.value().gate != 0:
            return self.alternate
        return self.primary


def selectable_work(
    value: Int, mut env: SelectableEnvironment
) -> Outcome[Int, Int]:
    env.calls._unsafe_mut_pointer()[].count += 1
    return Outcome[Int, Int].success(value)


def test_async_run_keeps_its_admitted_root_before_first_poll() raises:
    var construction = PreparedMemory(8, 2048)
    var backing = PreparedMemory(8, 2048)
    var alternate = PreparedMemory(8, 2048)
    var control = construction.reserve[Calls]()
    var calls = control^.initialize(Calls(0, 0, 0)).share()
    var env = SelectableEnvironment(
        backing.try_clone(), alternate.try_clone(), calls.try_clone()
    )
    var recipe = Effect[Int, Int, SelectableEnvironment].leaf[
        Int, selectable_work, on_memory
    ](42, construction)
    var driver, observer = start_effect(
        Errors(), recipe^, env^, wake=True
    ).take()

    calls._unsafe_mut_pointer()[].gate = 1
    assert_true(driver.poll())
    guard case .some(var result) = observer.poll() else:
        raise Error("admitted driver did not publish its refusal")
    var code = 0
    try:
        _ = result^.take()
    except error:
        code = error
    assert_equal(code, on_memory(MemoryError(MemoryError.InvalidLayout)))
    assert_equal(calls.value().count, 0)
    assert_equal(alternate.usage().attempts, 0)
    assert_equal(observer.publication_count(), 1)
    _ = observer^
    assert_equal(backing.usage().active, 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
