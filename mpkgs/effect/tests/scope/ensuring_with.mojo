"""Primary-aware cleanup preserves previous reports and settles under cancellation."""
from effect.scope.finalization import (
    ensuring,
    on_interrupt,
    ensuring_with,
    ensuring_with_storage,
    ensuring_with_unclassified,
    ensuring_execution_layout,
    ensuring_with_execution_layout,
)
from effect.core.computation import Effect, EffectConstruction, HasMemory
from effect.runtime.async_run import start_effect
from effect.runtime.async_run import EffectOperation
from effect.runtime.framed import try_owned_run_with_frames
from effect.memory.frames import RunFrames
from effect.memory.layout import MemoryLayout
from effect.runtime.poll import PendingOperation, RunContext
from effect.core.outcome import (
    Outcome,
    FailureReason,
    PrimaryOutcome,
    FailurePolicy,
    Finalization,
    Defect,
    Refusal,
    ProviderFailure,
)
from effect.memory.storage import PreparedMemory, MemoryError, SharedSlot
from std.atomic import Atomic
from std.testing import assert_equal


@fieldwise_init
struct Controls(Movable):
    var ready: Atomic[Int64]
    var factories: Atomic[Int64]
    var releases: Atomic[Int64]
    var primary: Atomic[Int64]


comptime Control = SharedSlot[Controls]


@fieldwise_init
struct Env(HasMemory):
    var storage: PreparedMemory
    var control: Control

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.storage


def primary_value(primary: PrimaryOutcome[Int]) -> Int:
    return primary.visit(
        lambda () -> Int: 0,
        lambda (error: Int) -> Int: error,
        lambda (defect: Defect) -> Int: -40,
        lambda () -> Int: -20,
        lambda (refusal: Refusal) -> Int: -1,
        lambda (provider: ProviderFailure) -> Int: -30,
    )


@fieldwise_init
struct Policy(FailurePolicy):
    comptime E = Int

    def refusal(self, var reason: Refusal) -> Int:
        return -reason.code

    def interruption(self) -> Int:
        return -20

    def defect(self, var reason: Defect) -> Int:
        return -40

    def provider_failure(self, reason: ProviderFailure) -> Int:
        return -30

    def finalization(self, var reason: Finalization[Int]) -> Int:
        var result = primary_value(reason.primary)
        while reason.cleanups.count():
            var entry = reason.cleanups.pop()
            result = result * 100 + entry.take().fold(
                lambda (var error: Int) -> Int: error,
                lambda (var defect: Defect) -> Int: -40,
                lambda () -> Int: -20,
                lambda (refusal: Refusal) -> Int: -1,
                lambda (provider: ProviderFailure) -> Int: -30,
            )
        return result


@fieldwise_init
struct Cleanup(PendingOperation):
    comptime A = NoneType
    comptime E = FailureReason[Int]
    var control: Optional[Control]

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.expected(74)

    def request_interrupt(mut self):
        pass

    def settle_driver_loss(mut self) -> Self.E:
        return self.driver_lost()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[NoneType, Self.E]]:
        if not self.control:
            return Outcome[NoneType, Self.E].failure(Self.E.expected(98))
        if context.interrupted():
            return Outcome[NoneType, Self.E].failure(Self.E.expected(99))
        if self.control.value().value().ready.load() == 0:
            return None
        _ = self.control.value()._unsafe_mut_pointer()[].releases.fetch_add(1)
        return Outcome[NoneType, Self.E].failure(Self.E.expected(19))


def make_cleanup(
    control: Control, primary: PrimaryOutcome[Int], mut env: Env
) raises FailureReason[Int] -> Cleanup:
    _ = control._unsafe_mut_pointer()[].factories.fetch_add(1)
    control._unsafe_mut_pointer()[].primary.store(Int64(primary_value(primary)))
    try:
        return Cleanup(control.try_clone())
    except error:
        raise FailureReason[Int].refused(
            Refusal(error.requested, error.available, 0, error.code)
        )


def body(input: NoneType, mut env: Env) -> Outcome[Int, Int]:
    return Outcome[Int, Int].failure(7)


def first_cleanup(input: NoneType, mut env: Env) -> Outcome[NoneType, Int]:
    return Outcome[NoneType, Int].failure(11)


def refusal(error: MemoryError) -> Int:
    return -error.code


def selected_refusal(error: MemoryError) -> Int:
    return 700 + error.code


def counted_body(input: NoneType, mut env: Env) -> Outcome[Int, Int]:
    _ = env.control._unsafe_mut_pointer()[].ready.fetch_add(1)
    return .success(42)


def counted_cleanup(input: NoneType, mut env: Env) -> Outcome[NoneType, Int]:
    _ = env.control._unsafe_mut_pointer()[].releases.fetch_add(1)
    return .success(None)


def check_cleanup_admission[variant: Int]() raises:
    var demand = (
        ensuring_execution_layout[Int, Int, Env]()
        .maximum(
            ensuring_with_execution_layout[
                Control, Int, Int, Env, Cleanup, make_cleanup
            ]()
        )
        .maximum(ensuring_execution_layout[Int, Int, Env, True]())
        .maximum(MemoryLayout.of[EffectOperation[Int, Env, Policy]]())
        .maximum(MemoryLayout.of[RunContext]())
    )
    var work = PreparedMemory(
        40, max(8192, demand.size()), alignment=max(64, demand.alignment())
    )
    var cleanup_memory = PreparedMemory(0, 8192)
    var frames = RunFrames(work.try_clone(), cleanup_memory.try_clone())
    var counters = PreparedMemory(1, 1024)
    var control = (
        counters.reserve[Controls]()
        .initialize(
            Controls(
                Atomic[Int64](0),
                Atomic[Int64](0),
                Atomic[Int64](0),
                Atomic[Int64](0),
            )
        )
        .share()
    )
    var construction = PreparedMemory(16, 4096)
    var root = PreparedMemory(0, 8)
    var env = Env(root.try_clone(), control.try_clone())
    var work_body = Effect[Int, Int, Env].leaf[NoneType, counted_body, refusal](
        None, construction
    )
    var program: Effect[Int, Int, Env]
    comptime if variant < 2:
        var cleanup = Effect[NoneType, Int, Env].leaf[
            NoneType, counted_cleanup, refusal
        ](None, construction)
        comptime if variant == 0:
            program = ensuring[Int, Int, Env, selected_refusal](
                work_body^, cleanup^, construction
            )
        else:
            program = on_interrupt[Int, Int, Env, selected_refusal](
                work_body^, cleanup^, construction
            )
    elif variant == 2:
        program = ensuring_with[
            Control, Int, Int, Env, Cleanup, make_cleanup, selected_refusal
        ](work_body^, control.try_clone(), construction)
    elif variant == 3:
        var selected = EffectConstruction[Int, Env](
            construction.try_clone(), selected_refusal
        )
        program = ensuring_with_storage[
            Control, Int, Int, Env, Cleanup, make_cleanup
        ](selected, work_body^, control.try_clone())
    else:
        program = ensuring_with_unclassified[
            Control, Int, Int, Env, Cleanup, make_cleanup
        ](work_body^, control.try_clone(), construction)
    var driver, observer = try_owned_run_with_frames(
        frames, Policy(), program^, env^
    )
    assert_equal(driver.poll(), True)
    var result = observer.poll()
    var expected = (
        -MemoryError.NoSlot if variant == 4 else 700 + MemoryError.NoSlot
    )
    assert_equal(
        result.value().visit(
            lambda (value: Int) -> Int: value, lambda (error: Int) -> Int: error
        ),
        expected,
    )
    assert_equal(control.value().ready.load(), Int64(0))
    assert_equal(control.value().factories.load(), Int64(0))
    assert_equal(control.value().releases.load(), Int64(0))
    assert_equal(root.usage().attempts, 0)
    _ = result^
    _ = driver^
    _ = observer^
    _ = frames^
    _ = control^
    assert_equal(work.usage().active, 0)
    assert_equal(cleanup_memory.usage().active, 0)
    assert_equal(counters.usage().active, 0)
    assert_equal(construction.usage().active, 0)


def main() raises:
    check_cleanup_admission[0]()
    check_cleanup_admission[1]()
    check_cleanup_admission[2]()
    check_cleanup_admission[3]()
    check_cleanup_admission[4]()
    var memory = PreparedMemory(40, 8192)
    var construction = PreparedMemory(16, 4096)
    var control = (
        memory.reserve[Controls]()
        .initialize(
            Controls(
                Atomic[Int64](0),
                Atomic[Int64](0),
                Atomic[Int64](0),
                Atomic[Int64](0),
            )
        )
        .share()
    )
    var work = Effect[Int, Int, Env].leaf[NoneType, body, refusal](
        None, construction
    )
    var first = Effect[NoneType, Int, Env].leaf[
        NoneType, first_cleanup, refusal
    ](None, construction)
    var inner = ensuring[Int, Int, Env, refusal](work^, first^, construction)
    var outer = ensuring_with[
        Control, Int, Int, Env, Cleanup, make_cleanup, refusal
    ](inner^, control.try_clone(), construction)
    var env = Env(memory.try_clone(), control.try_clone())
    var driver, observer = start_effect(Policy(), outer^, env^).take()
    assert_equal(driver.poll(), False)
    assert_equal(control.value().factories.load(), Int64(1))
    assert_equal(control.value().primary.load(), Int64(7))
    driver.request_cancel()
    assert_equal(driver.poll(), False)
    assert_equal(control.value().releases.load(), Int64(0))
    control._unsafe_mut_pointer()[].ready.store(1)
    assert_equal(driver.poll(), True)
    var result = observer.poll()
    assert_equal(
        result.value().visit(
            lambda (value: Int) -> Int: value, lambda (error: Int) -> Int: error
        ),
        71119,
    )
    assert_equal(control.value().factories.load(), Int64(1))
    assert_equal(control.value().releases.load(), Int64(1))
    _ = result^
    _ = driver^
    _ = observer^
    _ = control^
    assert_equal(memory.usage().active, 0)
    assert_equal(construction.usage().active, 0)
