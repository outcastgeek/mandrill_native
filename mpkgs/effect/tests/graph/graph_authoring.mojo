from effect.core.infallible import Infallible
from effect.core.computation import Effect, HasMemory, Exit
from effect.memory.storage import PreparedMemory, MemoryError, SharedSlot
from effect.core.outcome import (
    Outcome,
    FailurePolicy,
    FailureReason,
    Refusal,
    ProviderFailure,
    Defect,
    Finalization,
)
from std.testing import assert_equal


def materialized_error(var impossible: Infallible) -> Int:
    # The domain is empty; no expected error can invoke this mapper.
    return 0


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


from effect.core.computation import EffectConstruction, _GraphState
from effect.runtime.poll import PendingOperation, RunContext


@fieldwise_init
struct Metrics(Movable):
    var clones: Int
    var calls: Int
    var observations: Int
    var selections: Int


@fieldwise_init
struct Inner(HasMemory):
    var storage: PreparedMemory
    var service: Int
    var metrics: SharedSlot[Metrics]

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.storage


@fieldwise_init
struct Outer(HasMemory):
    var storage: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.storage


def refusal(error: MemoryError) -> Int:
    return -error.code


def select_storage(environment: Inner) raises MemoryError -> PreparedMemory:
    # SAFETY: this fixture is single-threaded and metrics owns its cell.
    environment.metrics._unsafe_mut_pointer()[].selections += 1
    return environment.memory().try_clone()


def clone_environment(environment: Inner) raises Int -> Inner:
    # SAFETY: this fixture is single-threaded and metrics owns its cell.
    environment.metrics._unsafe_mut_pointer()[].clones += 1
    if environment.service < 0:
        raise environment.service
    try:
        return Inner(
            environment.storage.try_clone(),
            environment.service,
            environment.metrics.try_clone(),
        )
    except error:
        raise refusal(error)


def read(value: Int, mut environment: Inner) -> Outcome[Int, Int]:
    # SAFETY: this fixture is single-threaded and metrics owns its cell.
    environment.metrics._unsafe_mut_pointer()[].calls += 1
    return Outcome[Int, Int].success(value + environment.service)


def observe(value: Int, mut environment: Inner) -> Effect[NoneType, Int, Inner]:
    # SAFETY: this fixture is single-threaded and metrics owns its cell.
    environment.metrics._unsafe_mut_pointer()[].observations += value
    return Effect[NoneType, Int, Inner].succeed_once[refusal](
        None, environment.memory()
    )


def defect_error(reason: Defect) -> Int:
    return 100 + reason.code


@fieldwise_init
struct Pending(PendingOperation):
    comptime A = Int
    comptime E = FailureReason[Int]
    var value: Int
    var suspended: Bool

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Int, FailureReason[Int]]]:
        if context.interrupted():
            return Outcome[Int, FailureReason[Int]].failure(
                FailureReason[Int].interrupted()
            )
        if not self.suspended:
            self.suspended = True
            return None
        return Outcome[Int, FailureReason[Int]].success(self.value)

    def cancelled(self) -> FailureReason[Int]:
        return FailureReason[Int].interrupted()

    def driver_lost(self) -> FailureReason[Int]:
        return FailureReason[Int].defected(Defect(1, "provided lost"))


def pending(capture: NoneType, mut environment: Inner) -> Pending:
    return Pending(environment.service, False)


def main() raises:
    var construction = PreparedMemory(128, 2048)
    var counters = PreparedMemory(1, 512)
    var metrics = (
        counters.reserve[Metrics]().initialize(Metrics(0, 0, 0, 0)).share()
    )
    var environment = Inner(PreparedMemory(64, 2048), 41, metrics.try_clone())
    var selected = EffectConstruction[Int, Inner].from_environment(
        environment, refusal
    )
    var explicit_selection = EffectConstruction[
        Int, Inner
    ].from_selected_environment[select_storage](environment, refusal)
    assert_equal(metrics.value().selections, 1)
    var retained_selection = explicit_selection.try_clone()
    var changed_policy = retained_selection.with_capacity[Int](refusal)
    assert_equal(metrics.value().selections, 1)
    assert_equal(
        changed_policy.capacity_error(MemoryError(MemoryError.NoSlot)),
        -MemoryError.NoSlot,
    )
    var held = selected.capture(7)
    assert_equal(environment.storage.usage().active, 1)
    assert_equal(held.value(), 7)
    assert_equal(
        selected.capacity_error(MemoryError(MemoryError.NoSlot)),
        -MemoryError.NoSlot,
    )
    _ = held^
    assert_equal(environment.storage.usage().active, 0)
    var source = Effect[Int, Int, Inner].leaf[Int, read, refusal](
        1, construction
    )
    var provided = source^.provide[
        Outer=Outer, clone_environment=clone_environment, on_memory=refusal
    ](environment^, construction)
    assert_equal(metrics.value().clones, 0)
    var outer = Outer(PreparedMemory(16, 2048))
    assert_equal(provided.run(outer, Policy()).take(), 42)
    assert_equal(provided.run(outer, Policy()).take(), 42)
    assert_equal(metrics.value().clones, 2)
    assert_equal(metrics.value().calls, 2)
    var starved = Outer(PreparedMemory(0, 2048))
    var code = 0
    try:
        _ = provided.run(starved, Policy()).take()
    except error:
        code = error
    assert_equal(code, -MemoryError.NoSlot)
    assert_equal(metrics.value().clones, 2)
    var bad_source = Effect[Int, Int, Inner].leaf[Int, read, refusal](
        1, construction
    )
    var bad = bad_source^.provide[
        Outer=Outer, clone_environment=clone_environment, on_memory=refusal
    ](Inner(PreparedMemory(32, 2048), -77, metrics.try_clone()), construction)
    try:
        _ = bad.run(outer, Policy()).take()
    except error:
        code = error
    assert_equal(code, -77)
    assert_equal(metrics.value().calls, 2)
    var tapped_source = Effect[Int, Int, Inner].succeed[on_memory=refusal](
        17, construction
    )
    var tapped = tapped_source^.tap[observe, refusal](construction)
    var tapped_environment = Inner(
        PreparedMemory(64, 2048), 41, metrics.try_clone()
    )
    assert_equal(metrics.value().observations, 0)
    assert_equal(tapped.run(tapped_environment, Policy()).take(), 17)
    assert_equal(metrics.value().observations, 17)
    var broken = Effect[Int, Int, Inner].defect[refusal](
        Defect(9, "sandbox"), construction
    )
    var sandboxed = broken^.sandbox[defect_error, refusal](construction)
    try:
        _ = sandboxed.run(tapped_environment, Policy()).take()
    except error:
        code = error
    assert_equal(code, 109)
    var captured = Effect[Int, Int, Inner].defect[refusal](
        Defect(9, "materialize"), construction
    )
    var raw_materialized = captured^.materialize_exit(construction)
    var materialized = raw_materialized^.map_error[
        Int, materialized_error, refusal, cleanup_bound=0
    ](construction)
    var data = materialized.run(tapped_environment, Policy()).take()
    var defect_code = 0
    try:
        _ = data^.take()
    except reason:
        try:
            defect_code = reason^.take_defect().code
        except other:
            defect_code = -1
    assert_equal(defect_code, 9)
    var suspended_source = Effect[Int, Int, Inner].pending_reason[
        NoneType, Pending, pending, refusal
    ](None, construction)
    var suspended = suspended_source^.provide[
        Outer=Outer, clone_environment=clone_environment, on_memory=refusal
    ](Inner(PreparedMemory(32, 2048), 42, metrics.try_clone()), construction)
    var state = _GraphState[Int, Int, Outer]()
    var context = RunContext()
    assert_equal(Bool(state._unsafe_poll(suspended, outer, context)), False)
    context.request_cancel()
    var publication = state._unsafe_poll(suspended, outer, context)
    var outcome = publication.take()
    var cancelled = False
    try:
        _ = outcome^.take()
    except reason:
        cancelled = reason.is_interrupted()
    assert_equal(cancelled, True)
    assert_equal(outer.storage.usage().active, 0)
    assert_equal(tapped_environment.storage.usage().active, 0)
    print(
        "authoring: supplied environment, construction selection, tap, sandbox,"
        " exit data passed"
    )
