"""Prepared graph success installs a dependent callback in preadmitted storage.

This public consumer is compiled during implementation, never executed here.
"""
from std.atomic import Atomic
from std.testing import assert_equal, assert_true
from effect.core.computation import (
    Effect,
    EffectConstruction,
    HasMemory,
    Exit,
    StoredPreparedGraphDescription,
    PreparedSyncDescription,
)
from effect.core.outcome import (
    Outcome,
    FailurePolicy,
    Refusal,
    ProviderFailure,
    Defect,
    Finalization,
)
from effect.memory.storage import PreparedMemory, MemoryError, SharedSlot
from effect.runtime.prepared_graph import Ready, bind_sync, lower
from effect.runtime.prepared_protocol import PreparedGraphWitness
from effect.runtime.prepared_bind import PreparedSyncBind


@fieldwise_init
struct Value(Movable):
    var number: Int


@fieldwise_init
struct Output(Movable):
    var number: Int


@fieldwise_init
struct Problem(Movable):
    var code: Int


@fieldwise_init
struct Input(Movable):
    var number: Int
    var fail: Bool


@fieldwise_init
struct Capture(Movable):
    var calls: SharedSlot[Atomic[Int]]
    var offset: Int

    def into_parts(deinit self) -> Tuple[SharedSlot[Atomic[Int]], Int]:
        return self.calls^, self.offset


@fieldwise_init
struct Callback(Movable):
    var value: Value
    var offset: Int


@fieldwise_init
struct Environment(HasMemory):
    var recipes: PreparedMemory
    var composites: PreparedMemory
    var callbacks: PreparedMemory
    var work: PreparedMemory
    var factories: SharedSlot[Atomic[Int]]
    var left_calls: Int
    var right_calls: Int

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.work


struct Policy(FailurePolicy):
    comptime E = Problem

    def __init__(out self):
        pass

    def refusal(self, var reason: Refusal) -> Problem:
        return Problem(2000 + reason.code)

    def interruption(self) -> Problem:
        return Problem(3001)

    def provider_failure(self, reason: ProviderFailure) -> Problem:
        return Problem(3002)

    def defect(self, var reason: Defect) -> Problem:
        return Problem(3003)

    def finalization(self, var reason: Finalization[Problem]) -> Problem:
        return Problem(3004)


def capacity(error: MemoryError) -> Problem:
    return Problem(1000 + error.code)


def consumed() -> Problem:
    return Problem(777)


def recipe_pool(env: Environment) raises MemoryError -> PreparedMemory:
    return env.recipes.try_clone()


def composite_pool(env: Environment) raises MemoryError -> PreparedMemory:
    return env.composites.try_clone()


def callback_pool(env: Environment) raises MemoryError -> PreparedMemory:
    return env.callbacks.try_clone()


def left_business(
    var input: Input, mut env: Environment
) -> Exit[Value, Problem]:
    env.left_calls += 1
    if input.fail:
        return .failure(.expected(Problem(17)))
    return .success(Value(input.number + 1))


def other_business(
    var input: Input, mut env: Environment
) -> Exit[Value, Problem]:
    env.left_calls += 100
    return .success(Value(input.number + 100))


comptime Left = Ready[Input, Value, Problem, Environment, left_business]
comptime WrongLeft = Ready[Input, Value, Problem, Environment, other_business]


def left_graph(var input: Input) -> Left:
    return Left(input^)


def factory(var capture: Capture, var value: Value) -> Callback:
    var calls, offset = capture^.into_parts()
    _ = calls._unsafe_mut_pointer()[].fetch_add(1)
    return Callback(value^, offset)


def invoke(
    callback: Callback, mut env: Environment
) -> Outcome[Output, Problem]:
    env.right_calls += 1
    return .success(Output((callback.value.number + callback.offset) * 2))


def environment() raises MemoryError -> Environment:
    var recipe = Effect[
        Value, Problem, Environment
    ].prepared_graph_recipe_layout[Input, Left, left_graph]()
    recipe = recipe.maximum(
        Effect[Value, Problem, Environment].sync_recipe_layout[Input]()
    )
    var composite = Effect[
        Value, Problem, Environment
    ].prepared_graph_sync_bind_recipe_layout[
        Output,
        Left,
        Capture,
        Callback,
        callback_pool,
        factory,
        invoke,
        capacity,
    ]()
    var callback = Effect[
        Output, Problem, Environment
    ].dependent_sync_recipe_layout[Callback]()
    var work = PreparedMemory(128, 16384)
    var calls = work.reserve[Atomic[Int]]().initialize(Atomic(0)).share()
    return Environment(
        PreparedMemory(4, recipe.size(), recipe.alignment()),
        PreparedMemory(1, composite.size(), composite.alignment()),
        PreparedMemory(1, callback.size(), callback.alignment()),
        work^,
        calls^,
        0,
        0,
    )


def source(
    env: Environment, fail: Bool = False
) raises MemoryError -> Effect[Value, Problem, Environment]:
    return Effect[Value, Problem, Environment].try_prepared_graph_in[
        Input, Left, recipe_pool, left_graph, capacity, consumed
    ](env, Input(41, fail))


def result(
    var program: Effect[Output, Problem, Environment], mut env: Environment
) raises -> Int:
    try:
        return program.run(env, Policy()).take().number
    except error:
        raise Error(
            "prepared dependent sync unexpectedly failed: " + String(error.code)
        )


def original(
    var program: Effect[Value, Problem, Environment], mut env: Environment
) raises -> Int:
    var stored: StoredPreparedGraphDescription[Left]
    try:
        stored = program^.into_prepared_graph_with_witness[Left](
            PreparedGraphWitness[Left]()
        )
    except failure:
        _ = failure^
        raise Error("preserved predecessor could not lower")
    var construction = EffectConstruction[Problem, Environment](
        env.work.try_clone(), capacity
    )
    try:
        return stored^.lower(construction).run(env, Policy()).take().number
    except failure:
        _ = failure^
        raise Error("preserved predecessor could not run")


def direct_description() raises:
    var env = environment()
    var construction = EffectConstruction[Problem, Environment](
        env.work.try_clone(), capacity
    )
    var description = bind_sync[
        Left,
        Output,
        Capture,
        Callback,
        callback_pool,
        factory,
        invoke,
        capacity,
    ](Left(Input(41, False)), Capture(env.factories.try_clone(), 3))
    var program = lower(description^, construction)
    assert_equal(env.left_calls, 0)
    assert_equal(env.factories.value().load(), 0)
    assert_equal(result(program^, env), 90)
    assert_equal(env.left_calls, 1)
    assert_equal(env.right_calls, 1)
    assert_equal(env.factories.value().load(), 1)
    assert_equal(env.callbacks.usage().active, 0)


def callback_admission() raises:
    var env = environment()
    var occupied = env.callbacks.allocate_bytes(1)
    var construction = EffectConstruction[Problem, Environment](
        env.work.try_clone(), capacity
    )
    var description = Effect[Output, Problem, Environment].bind_prepared_sync[
        Left, Capture, Callback, callback_pool, factory, invoke, capacity
    ](Left(Input(41, False)), Capture(env.factories.try_clone(), 3))
    var program = lower(description^, construction)
    var code = 0
    try:
        _ = program.run(env, Policy()).take()
    except error:
        code = error.code
    assert_equal(code, 1000 + MemoryError.NoSlot)
    assert_equal(env.left_calls, 0)
    assert_equal(env.right_calls, 0)
    assert_equal(env.factories.value().load(), 0)
    assert_equal(env.callbacks.usage().active, 1)
    _ = occupied^
    assert_equal(env.callbacks.usage().active, 0)


def failed_predecessor() raises:
    var env = environment()
    var construction = EffectConstruction[Problem, Environment](
        env.work.try_clone(), capacity
    )
    var description = Effect[Output, Problem, Environment].bind_prepared_sync[
        Left, Capture, Callback, callback_pool, factory, invoke, capacity
    ](Left(Input(41, True)), Capture(env.factories.try_clone(), 3))
    var program = lower(description^, construction)
    var code = 0
    try:
        _ = program.run(env, Policy()).take()
    except error:
        code = error.code
    assert_equal(code, 17)
    assert_equal(env.left_calls, 1)
    assert_equal(env.right_calls, 0)
    assert_equal(env.factories.value().load(), 0)
    assert_equal(env.callbacks.usage().active, 0)


def composite_refusal() raises:
    var env = environment()
    var occupied = env.composites.allocate_bytes(1)
    var left = source(env)
    var preserved: Optional[Effect[Value, Problem, Environment]] = None
    var capture = Capture(env.factories.try_clone(), 3)
    try:
        _ = left^.try_bind_prepared_graph_sync_in[
            Output,
            Left,
            Capture,
            Callback,
            composite_pool,
            callback_pool,
            factory,
            invoke,
            capacity,
            consumed,
        ](PreparedGraphWitness[Left](), env, capture^)
    except failure:
        var error, unchanged = failure^.into_parts()
        assert_equal(error.code, MemoryError.NoSlot)
        preserved = unchanged^
    assert_true(Bool(preserved))
    assert_equal(env.left_calls, 0)
    assert_equal(env.factories.value().load(), 0)
    assert_equal(original(preserved.take(), env), 42)
    _ = occupied^


def wrong_witness() raises:
    var env = environment()
    var left = source(env)
    var attempts = env.composites.usage().attempts
    var preserved: Optional[Effect[Value, Problem, Environment]] = None
    var capture = Capture(env.factories.try_clone(), 3)
    try:
        _ = left^.try_bind_prepared_graph_sync_in[
            Output,
            WrongLeft,
            Capture,
            Callback,
            composite_pool,
            callback_pool,
            factory,
            invoke,
            capacity,
            consumed,
        ](PreparedGraphWitness[WrongLeft](), env, capture^)
    except failure:
        var error, unchanged = failure^.into_parts()
        assert_equal(error.code, MemoryError.UnsupportedRunContract)
        preserved = unchanged^
    assert_true(Bool(preserved))
    assert_equal(env.composites.usage().attempts, attempts)
    assert_equal(env.left_calls, 0)
    assert_equal(env.factories.value().load(), 0)
    assert_equal(original(preserved.take(), env), 42)


def checked_one_shot() raises:
    var env = environment()
    var left = source(env)
    var capture = Capture(env.factories.try_clone(), 3)
    var combined: Effect[Output, Problem, Environment]
    try:
        combined = left^.try_bind_prepared_graph_sync_in[
            Output,
            Left,
            Capture,
            Callback,
            composite_pool,
            callback_pool,
            factory,
            invoke,
            capacity,
            consumed,
        ](PreparedGraphWitness[Left](), env, capture^)
    except failure:
        _ = failure^
        raise Error("prepared composite construction refused")
    var peer = combined.try_clone_shared()
    var attempts = env.composites.usage().attempts
    var layout = Effect[
        Value, Problem, Environment
    ].prepared_graph_sync_bind_recipe_layout[
        Output,
        Left,
        Capture,
        Callback,
        callback_pool,
        factory,
        invoke,
        capacity,
    ]()
    var witness = Effect[
        Value, Problem, Environment
    ].prepared_graph_sync_bind_recipe_witness[
        Output,
        Left,
        Capture,
        Callback,
        callback_pool,
        factory,
        invoke,
        capacity,
    ]()
    assert_true(layout.size() > 0)
    assert_equal(env.composites.usage().attempts, attempts)
    assert_equal(env.left_calls, 0)
    assert_equal(env.factories.value().load(), 0)
    var construction = EffectConstruction[Problem, Environment](
        env.work.try_clone(), capacity
    )
    comptime Composite = PreparedSyncBind[
        StoredPreparedGraphDescription[Left],
        Output,
        Capture,
        Callback,
        callback_pool,
        factory,
        invoke,
        capacity,
    ]
    var stored: StoredPreparedGraphDescription[Composite]
    try:
        stored = combined^.into_prepared_graph_with_witness(witness)
    except failure:
        _ = failure^
        raise Error("prepared composite witness rejected")
    assert_equal(result(stored^.lower(construction), env), 90)
    var repeated: StoredPreparedGraphDescription[Composite]
    try:
        repeated = Effect[
            Value, Problem, Environment
        ].into_prepared_graph_sync_bind[
            Output,
            Left,
            Capture,
            Callback,
            callback_pool,
            factory,
            invoke,
            capacity,
        ](
            peer^
        )
    except failure:
        _ = failure^
        raise Error("prepared composite checked lowering rejected")
    var code = 0
    try:
        _ = repeated^.lower(construction).run(env, Policy()).take()
    except error:
        code = error.code
    assert_equal(code, 777)
    assert_equal(env.left_calls, 1)
    assert_equal(env.right_calls, 1)
    assert_equal(env.factories.value().load(), 1)
    assert_equal(env.callbacks.usage().active, 0)


def main() raises:
    comptime assert not conforms_to(Value, Copyable)
    comptime assert not conforms_to(Output, Copyable)
    comptime assert not conforms_to(Problem, Copyable)
    comptime assert not conforms_to(Capture, Copyable)
    direct_description()
    reserved_predecessor()
    callback_admission()
    failed_predecessor()
    composite_refusal()
    wrong_witness()
    checked_one_shot()


def capture_input(var input: Input) -> Input:
    return input^


def reserved_business(
    input: Input, mut env: Environment
) -> Outcome[Value, Problem]:
    env.left_calls += 1
    if input.fail:
        return .failure(Problem(17))
    return .success(Value(input.number + 1))


def reserved_predecessor() raises:
    var env = environment()
    var left = Effect[Value, Problem, Environment].try_sync_in[
        Input, Input, recipe_pool, capture_input, reserved_business, capacity
    ](env, Input(41, False))
    var description: PreparedSyncDescription[Value, Problem, Environment]
    try:
        description = left^.into_prepared_sync()
    except failure:
        _ = failure^
        raise Error("reserved predecessor lowering rejected")
    var dependent = Effect[Output, Problem, Environment].bind_prepared_sync[
        type_of(description),
        Capture,
        Callback,
        callback_pool,
        factory,
        invoke,
        capacity,
    ](description^, Capture(env.factories.try_clone(), 3))
    var construction = EffectConstruction[Problem, Environment](
        env.work.try_clone(), capacity
    )
    assert_equal(env.left_calls, 0)
    assert_equal(result(lower(dependent^, construction), env), 90)
    assert_equal(env.left_calls, 1)
    assert_equal(env.right_calls, 1)
    assert_equal(env.factories.value().load(), 1)
