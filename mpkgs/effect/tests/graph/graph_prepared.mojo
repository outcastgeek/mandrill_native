from effect.core.computation import (
    Effect,
    EffectConstruction,
    HasMemory,
    CompositionRefusal,
    PreparedSyncDescription,
    Exit,
    StoredPreparedGraphDescription,
)
from effect.memory.storage import PreparedMemory, MemoryError, SharedSlot
from effect.core.outcome import (
    Outcome,
    FailurePolicy,
    Refusal,
    ProviderFailure,
    Defect,
    Finalization,
)
from std.testing import assert_equal
from effect.runtime.prepared_graph import Ready
from effect.runtime.prepared_protocol import Description, PreparedGraphWitness


@fieldwise_init
struct Env(HasMemory):
    var recipes: PreparedMemory
    var work: PreparedMemory
    var calls: Int
    var callbacks: PreparedMemory
    var right_calls: Int
    var admitted: Int

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.work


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


def memory(error: MemoryError) -> Int:
    return -error.code


def select(environment: Env) raises MemoryError -> PreparedMemory:
    return environment.recipes.try_clone()


def build(var input: Int) -> Int:
    return input


def operation(input: Int, mut environment: Env) -> Outcome[Int, Int]:
    environment.calls += 1
    if input < 0:
        return Outcome[Int, Int].failure(7)
    if input == 21:
        environment.admitted = environment.callbacks.usage().active
        environment.callbacks.close()
    return Outcome[Int, Int].success(input + 1)


def pure(input: Int) -> Int:
    return input + 1


def mapped(var input: Int) -> Int:
    return input * 2


def lower(
    var source: Effect[Int, Int, Env]
) raises -> PreparedSyncDescription[Int, Int, Env]:
    try:
        return source^.into_prepared_sync()
    except failure:
        var error, _ = failure^.into_parts()
        raise Error("prepared sync admission refused: " + String(error.code))


def make_environment(
    recipes: PreparedMemory, callback_capacity: Int = 4
) raises -> Env:
    return Env(
        recipes.try_clone(),
        PreparedMemory(16, 4096),
        0,
        PreparedMemory(callback_capacity, 4096),
        0,
        0,
    )


def callback_pool(environment: Env) raises MemoryError -> PreparedMemory:
    return environment.callbacks.try_clone()


@fieldwise_init
struct Child(Movable):
    var value: Int


def child_factory(calls: SharedSlot[Int], var value: Int) -> Child:
    calls._unsafe_mut_pointer()[] += 1
    return Child(value + 1)


def child_operation(input: Child, mut environment: Env) -> Outcome[Int, Int]:
    environment.right_calls += 1
    return Outcome[Int, Int].success(input.value * 2)


def left_error(var error: Int) -> Int:
    return 100 + error


def child_capacity(error: MemoryError) -> Int:
    return 1000 + error.code


def bind_source(
    var source: Effect[Int, Int, Env], environment: Env, calls: SharedSlot[Int]
) raises -> Effect[Int, Int, Env]:
    var retained = calls.try_clone()
    try:
        return source^.try_bind_reserved_sync_in[
            Int,
            Int,
            SharedSlot[Int],
            Child,
            select,
            callback_pool,
            child_factory,
            child_operation,
            left_error,
            child_capacity,
        ](environment, retained^)
    except failure:
        var error, _ = failure^.into_parts()
        raise Error("reserved sync bind refused: " + String(error.code))


def dependent_bind(construction: PreparedMemory) raises:
    var controls = PreparedMemory(1, 64)
    var factories = controls.reserve[Int]().initialize(0).share()
    var environment = make_environment(construction)
    var source = Effect[Int, Int, Env].try_sync_in[
        Int, Int, select, build, operation, memory
    ](environment, 41)
    var combined = bind_source(source^, environment, factories)
    assert_equal(environment.calls, 0)
    assert_equal(factories.value(), 0)
    var description = lower(combined^)
    var capability = EffectConstruction[Int, Env](
        construction.try_clone(), memory
    )
    var runnable = description^.lower(capability)
    assert_equal(runnable.run(environment, Policy()).take(), 86)
    assert_equal(environment.calls, 1)
    assert_equal(environment.right_calls, 1)
    assert_equal(factories.value(), 1)
    assert_equal(environment.callbacks.usage().active, 0)
    var denied = make_environment(construction, 0)
    var blocked_source = Effect[Int, Int, Env].try_sync_in[
        Int, Int, select, build, operation, memory
    ](denied, 41)
    var blocked = bind_source(blocked_source^, denied, factories)
    var code = 0
    try:
        _ = blocked.run(denied, Policy()).take()
    except error:
        code = error
    assert_equal(code, 1000 + MemoryError.NoSlot)
    assert_equal(denied.calls, 0)
    assert_equal(denied.right_calls, 0)
    assert_equal(factories.value(), 1)
    var failing = make_environment(construction)
    var failed_source = Effect[Int, Int, Env].try_sync_in[
        Int, Int, select, build, operation, memory
    ](failing, -1)
    var failed = bind_source(failed_source^, failing, factories)
    try:
        _ = failed.run(failing, Policy()).take()
    except error:
        code = error
    assert_equal(code, 107)
    assert_equal(failing.calls, 1)
    assert_equal(failing.right_calls, 0)
    assert_equal(factories.value(), 1)
    assert_equal(failing.callbacks.usage().active, 0)
    var closing = make_environment(construction)
    var closing_source = Effect[Int, Int, Env].try_sync_in[
        Int, Int, select, build, operation, memory
    ](closing, 21)
    var accepted = bind_source(closing_source^, closing, factories)
    assert_equal(accepted.run(closing, Policy()).take(), 46)
    assert_equal(closing.admitted, 1)
    assert_equal(closing.callbacks.usage().closed, True)
    assert_equal(closing.callbacks.usage().active, 0)
    assert_equal(closing.right_calls, 1)
    assert_equal(factories.value(), 2)


def ready_body(var input: Int, mut environment: Env) -> Exit[Int, Int]:
    environment.calls += 1
    return Exit[Int, Int].success(input + 1)


def wrong_ready_body(var input: Int, mut environment: Env) -> Exit[Int, Int]:
    environment.calls += 100
    return Exit[Int, Int].success(input + 2)


comptime D = Ready[Int, Int, Int, Env, ready_body]
comptime WrongD = Ready[Int, Int, Int, Env, wrong_ready_body]


@fieldwise_init
struct GraphInput(Movable):
    var value: Int
    var factories: SharedSlot[Int]

    def take_parts(deinit self) -> Tuple[Int, SharedSlot[Int]]:
        return (self.value, self.factories^)


def graph_factory(var input: GraphInput) -> D:
    var value, count = input^.take_parts()
    count._unsafe_mut_pointer()[] += 1
    return D(value)


def consumed() -> Int:
    return 777


def checked_graph[
    K: Description
](
    var source: Effect[Int, Int, Env], witness: PreparedGraphWitness[K]
) raises -> StoredPreparedGraphDescription[K]:
    try:
        return source^.into_prepared_graph_with_witness[K](witness)
    except failure:
        var error, _ = failure^.into_parts()
        raise Error("stored graph lowering refused: " + String(error.code))


def stored_graph(construction: PreparedMemory) raises:
    var controls = PreparedMemory(1, 64)
    var factories = controls.reserve[Int]().initialize(0).share()
    var environment = make_environment(construction)
    var source = Effect[Int, Int, Env].try_prepared_graph_in[
        GraphInput, D, select, graph_factory, memory, consumed
    ](environment, GraphInput(41, factories.try_clone()))
    assert_equal(factories.value(), 1)
    assert_equal(environment.calls, 0)
    var before = construction.usage().attempts
    var witness = Effect[Int, Int, Env].prepared_graph_recipe_witness[
        GraphInput, D, graph_factory
    ]()
    var layout = Effect[Int, Int, Env].prepared_graph_recipe_layout[
        GraphInput, D, graph_factory
    ]()
    var execution = Effect[Int, Int, Env].prepared_graph_execution_layout[D]()
    assert_equal(layout.size() > 0, True)
    assert_equal(execution.size() > 0, True)
    assert_equal(construction.usage().attempts, before)
    assert_equal(factories.value(), 1)
    var code = 0
    try:
        _ = source.run(environment, Policy()).take()
    except error:
        code = error
    assert_equal(code, -MemoryError.UnsupportedRunContract)
    assert_equal(environment.calls, 0)
    var peer = source.try_clone_shared()
    var preserved: Optional[Effect[Int, Int, Env]] = None
    var rejected = False
    try:
        _ = peer^.into_prepared_graph_with_witness[WrongD](
            PreparedGraphWitness[WrongD]()
        )
    except failure:
        var error, original = failure^.into_parts()
        assert_equal(error.code, MemoryError.UnsupportedRunContract)
        preserved = original^
        rejected = True
    assert_equal(rejected, True)
    var description = checked_graph(source^, witness)
    var capability = EffectConstruction[Int, Env](
        construction.try_clone(), memory
    )
    var runnable = description^.lower(capability)
    var starved = Env(
        construction.try_clone(),
        PreparedMemory(1, 4096),
        0,
        PreparedMemory(4, 4096),
        0,
        0,
    )
    try:
        _ = runnable.run(starved, Policy()).take()
    except error:
        code = error
    assert_equal(code, -MemoryError.NoSlot)
    assert_equal(starved.calls, 0)
    assert_equal(runnable.run(environment, Policy()).take(), 42)
    assert_equal(environment.calls, 1)
    var second = checked_graph(preserved.take(), witness)
    var repeated = second^.lower(capability)
    try:
        _ = repeated.run(environment, Policy()).take()
    except error:
        code = error
    assert_equal(code, 777)
    assert_equal(environment.calls, 1)
    var empty = PreparedMemory(0, 4096)
    var refused = make_environment(empty)
    var captured = factories.try_clone()
    try:
        _ = Effect[Int, Int, Env].try_prepared_graph_in[
            GraphInput, D, select, graph_factory, memory, consumed
        ](refused, GraphInput(99, captured^))
    except error:
        code = error.code
    assert_equal(code, MemoryError.NoSlot)
    assert_equal(factories.value(), 1)
    assert_equal(environment.work.usage().active, 0)
    assert_equal(starved.work.usage().active, 0)


def main() raises:
    var construction = PreparedMemory(96, 4096)
    var environment = make_environment(construction)
    var capability = EffectConstruction[Int, Env](
        construction.try_clone(), memory
    )
    var source = Effect[Int, Int, Env].try_sync_in[
        Int, Int, select, build, operation, memory
    ](environment, 41)
    var before = construction.usage().attempts
    var description = lower(source^)
    assert_equal(environment.calls, 0)
    assert_equal(construction.usage().attempts, before)
    var copy = description.try_clone()
    var lowered = description^.lower(capability)
    assert_equal(environment.calls, 0)
    assert_equal(lowered.run(environment, Policy()).take(), 42)
    var again = copy^.lower(capability)
    assert_equal(again.run(environment, Policy()).take(), 42)
    assert_equal(environment.calls, 2)
    var reserved = Effect[Int, Int, Env].sync_with_storage[Int, pure](
        capability, 41
    )
    var peer = reserved.try_clone_recipe(construction)
    var shared_description = lower(peer^)
    var shared_lowered = shared_description^.lower(capability)
    assert_equal(shared_lowered.run(environment, Policy()).take(), 42)
    assert_equal(reserved.run(environment, Policy()).take(), 42)
    var ordinary = Effect[Int, Int, Env].sync[Int, pure, memory](
        41, construction
    )
    var rejected = False
    try:
        _ = ordinary^.into_prepared_sync()
    except failure:
        var error, original = failure^.into_parts()
        assert_equal(error.code, MemoryError.UnsupportedRunContract)
        assert_equal(original.run(environment, Policy()).take(), 42)
        rejected = True
    assert_equal(rejected, True)
    var combined = Effect[Int, Int, Env].sync_with_storage[Int, pure](
        capability, 41
    )
    var mapped_source = combined^.map[Int, mapped, memory](construction)
    rejected = False
    try:
        _ = mapped_source^.into_prepared_sync()
    except failure:
        var error, original = failure^.into_parts()
        assert_equal(error.code, MemoryError.UnsupportedRunContract)
        assert_equal(original.run(environment, Policy()).take(), 84)
        rejected = True
    assert_equal(rejected, True)
    assert_equal(environment.work.usage().active, 0)
    dependent_bind(construction)
    stored_graph(construction)
    print(
        "prepared sync: typed retained callback, no execution/readmission at"
        " lowering, checked clone, unsupported source preserved PASS"
    )
