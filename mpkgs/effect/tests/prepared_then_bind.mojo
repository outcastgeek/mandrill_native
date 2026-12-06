"""Checked graph-to-successor composition uses the existing prepared cursor.

The consumer is compiled during implementation; it is not executed here.
"""
from std.atomic import Atomic
from std.testing import assert_equal, assert_true
from effect.core.computation import (
    Effect,
    EffectConstruction,
    HasMemory,
    Exit,
    StoredPreparedGraphDescription,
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
from effect.runtime.prepared_graph import (
    Ready,
    bind_then,
    lower as lower_description,
)
from effect.runtime.prepared_protocol import PreparedGraphWitness
from effect.runtime.prepared_callback import PreparedCallback
from effect.runtime.prepared_then_bind import PreparedThenBind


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
    var fail: Bool

    def into_parts(deinit self) -> Tuple[SharedSlot[Atomic[Int]], Bool]:
        return self.calls^, self.fail


@fieldwise_init
struct Body(Movable):
    var value: Value
    var fail: Bool


@fieldwise_init
struct Environment(HasMemory):
    var recipes: PreparedMemory
    var composites: PreparedMemory
    var successors: PreparedMemory
    var admissions: PreparedMemory
    var work: PreparedMemory
    var factories: SharedSlot[Atomic[Int]]
    var left_calls: Int
    var right_calls: Int
    var admitted_recipe: Int
    var admitted_operation: Int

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


def successor_pool(env: Environment) raises MemoryError -> PreparedMemory:
    return env.successors.try_clone()


def admission_pool(env: Environment) raises MemoryError -> PreparedMemory:
    return env.admissions.try_clone()


def left_business(
    var input: Input, mut env: Environment
) -> Exit[Value, Problem]:
    env.left_calls += 1
    env.admitted_recipe = env.successors.usage().active
    env.admitted_operation = env.admissions.usage().active
    if input.fail:
        return .failure(.expected(Problem(17)))
    return .success(Value(input.number + 1))


def wrong_business(
    var input: Input, mut env: Environment
) -> Exit[Value, Problem]:
    env.left_calls += 100
    return .success(Value(input.number + 100))


def next_business(body: Body, mut env: Environment) -> Outcome[Output, Problem]:
    env.right_calls += 1
    if body.fail:
        return .failure(Problem(29))
    return .success(Output(body.value.number * 2))


comptime Left = Ready[Input, Value, Problem, Environment, left_business]
comptime WrongLeft = Ready[Input, Value, Problem, Environment, wrong_business]
comptime Next = PreparedCallback[
    Body, Output, Problem, Environment, admission_pool, next_business, capacity
]


def graph(var input: Input) -> Left:
    return Left(input^)


def factory(var capture: Capture, var value: Value) -> Next:
    var calls, fail = capture^.into_parts()
    _ = calls._unsafe_mut_pointer()[].fetch_add(1)
    return Next(Body(value^, fail))


comptime Bound = PreparedThenBind[
    StoredPreparedGraphDescription[Left],
    Next,
    Capture,
    successor_pool,
    factory,
    capacity,
]


def environment() raises MemoryError -> Environment:
    var source = Effect[
        Value, Problem, Environment
    ].prepared_graph_recipe_layout[Input, Left, graph]()
    var composite = Effect[
        Value, Problem, Environment
    ].prepared_graph_then_recipe_layout[
        Output, Left, Next, Capture, successor_pool, factory, capacity
    ]()
    var successor = Effect[
        Output, Problem, Environment
    ].prepared_successor_recipe_layout[Next]()
    var admission = Effect[
        Output, Problem, Environment
    ].dependent_sync_recipe_layout[Body]()
    var work = PreparedMemory(128, 16384)
    var calls = work.reserve[Atomic[Int]]().initialize(Atomic(0)).share()
    return Environment(
        PreparedMemory(2, source.size(), source.alignment()),
        PreparedMemory(1, composite.size(), composite.alignment()),
        PreparedMemory(1, successor.size(), successor.alignment()),
        PreparedMemory(1, admission.size(), admission.alignment()),
        work^,
        calls^,
        0,
        0,
        0,
        0,
    )


def source(
    env: Environment, fail: Bool = False
) raises MemoryError -> Effect[Value, Problem, Environment]:
    return Effect[Value, Problem, Environment].try_prepared_graph_in[
        Input, Left, recipe_pool, graph, capacity, consumed
    ](env, Input(41, fail))


def compose(
    var left: Effect[Value, Problem, Environment],
    env: Environment,
    fail: Bool = False,
) raises -> Effect[Output, Problem, Environment]:
    var capture = Capture(env.factories.try_clone(), fail)
    try:
        return left^.try_bind_prepared_graph_then_in[
            Output,
            Left,
            Next,
            Capture,
            composite_pool,
            successor_pool,
            factory,
            capacity,
            consumed,
        ](PreparedGraphWitness[Left](), env, capture^)
    except refusal:
        _ = refusal^
        raise Error("prepared successor construction unexpectedly refused")


def lower(
    var program: Effect[Output, Problem, Environment], env: Environment
) raises -> Effect[Output, Problem, Environment]:
    var witness = Effect[
        Value, Problem, Environment
    ].prepared_graph_then_recipe_witness[
        Output, Left, Next, Capture, successor_pool, factory, capacity
    ]()
    var stored: StoredPreparedGraphDescription[Bound]
    try:
        stored = program^.into_prepared_graph_with_witness(witness)
    except refusal:
        _ = refusal^
        raise Error("prepared successor witness rejected")
    return stored^.lower(
        EffectConstruction[Problem, Environment](env.work.try_clone(), capacity)
    )


def forwarding(left_fail: Bool, next_fail: Bool) raises:
    var env = environment()
    var operation = compose(source(env, left_fail), env, next_fail)
    var peer = operation.try_clone_shared()
    var attempts = env.composites.usage().attempts
    var layout = Effect[
        Value, Problem, Environment
    ].prepared_graph_then_recipe_layout[
        Output, Left, Next, Capture, successor_pool, factory, capacity
    ]()
    _ = Effect[Value, Problem, Environment].prepared_graph_then_recipe_witness[
        Output, Left, Next, Capture, successor_pool, factory, capacity
    ]()
    assert_true(layout.size() > 0)
    assert_equal(env.composites.usage().attempts, attempts)
    assert_equal(env.successors.usage().attempts, 0)
    assert_equal(env.admissions.usage().attempts, 0)
    assert_equal(env.left_calls, 0)
    assert_equal(env.factories.value().load(), 0)
    var program = lower(operation^, env)
    var code = 0
    var value = 0
    try:
        value = program.run(env, Policy()).take().number
    except failure:
        code = failure.code
    assert_equal(code, 17 if left_fail else 29 if next_fail else 0)
    assert_equal(value, 0 if left_fail or next_fail else 84)
    assert_equal(env.left_calls, 1)
    assert_equal(env.admitted_recipe, 1)
    assert_equal(env.admitted_operation, 1)
    assert_equal(env.factories.value().load(), 0 if left_fail else 1)
    assert_equal(env.right_calls, 0 if left_fail else 1)
    assert_equal(env.successors.usage().active, 0)
    assert_equal(env.admissions.usage().active, 0)
    if not left_fail and not next_fail:
        var repeated = lower(peer^, env)
        try:
            _ = repeated.run(env, Policy()).take()
        except failure:
            code = failure.code
        assert_equal(code, 777)
        assert_equal(env.left_calls, 1)
        assert_equal(env.right_calls, 1)
        assert_equal(env.factories.value().load(), 1)


def occupied_successor() raises:
    var env = environment()
    var occupied = env.successors.allocate_bytes(1)
    var operation = compose(source(env), env)
    var program = lower(operation^, env)
    var code = 0
    try:
        _ = program.run(env, Policy()).take()
    except failure:
        code = failure.code
    assert_equal(code, 1000 + MemoryError.NoSlot)
    assert_equal(env.left_calls, 0)
    assert_equal(env.factories.value().load(), 0)
    assert_equal(env.right_calls, 0)
    assert_equal(env.admissions.usage().active, 0)
    assert_equal(env.successors.usage().active, 1)
    _ = occupied^
    assert_equal(env.successors.usage().active, 0)


def preserved(
    var source: Effect[Value, Problem, Environment], mut env: Environment
) raises:
    var stored: StoredPreparedGraphDescription[Left]
    try:
        stored = source^.into_prepared_graph_with_witness[Left](
            PreparedGraphWitness[Left]()
        )
    except refusal:
        _ = refusal^
        raise Error("returned predecessor identity changed")
    var program = stored^.lower(
        EffectConstruction[Problem, Environment](env.work.try_clone(), capacity)
    )
    var number = 0
    try:
        number = program.run(env, Policy()).take().number
    except failure:
        _ = failure^
        raise Error("returned predecessor did not run")
    assert_equal(number, 42)


def composite_refusal() raises:
    var env = environment()
    var occupied = env.composites.allocate_bytes(1)
    var left = source(env)
    var capture = Capture(env.factories.try_clone(), False)
    var unchanged: Optional[Effect[Value, Problem, Environment]] = None
    try:
        _ = left^.try_bind_prepared_graph_then_in[
            Output,
            Left,
            Next,
            Capture,
            composite_pool,
            successor_pool,
            factory,
            capacity,
            consumed,
        ](PreparedGraphWitness[Left](), env, capture^)
    except refusal:
        var error, original = refusal^.into_parts()
        assert_equal(error.code, MemoryError.NoSlot)
        unchanged = original^
    assert_true(Bool(unchanged))
    assert_equal(env.left_calls, 0)
    assert_equal(env.factories.value().load(), 0)
    preserved(unchanged.take(), env)
    _ = occupied^


def wrong_witness() raises:
    var env = environment()
    var left = source(env)
    var capture = Capture(env.factories.try_clone(), False)
    var attempts = env.composites.usage().attempts
    var unchanged: Optional[Effect[Value, Problem, Environment]] = None
    try:
        _ = left^.try_bind_prepared_graph_then_in[
            Output,
            WrongLeft,
            Next,
            Capture,
            composite_pool,
            successor_pool,
            factory,
            capacity,
            consumed,
        ](PreparedGraphWitness[WrongLeft](), env, capture^)
    except refusal:
        var error, original = refusal^.into_parts()
        assert_equal(error.code, MemoryError.UnsupportedRunContract)
        unchanged = original^
    assert_true(Bool(unchanged))
    assert_equal(env.composites.usage().attempts, attempts)
    assert_equal(env.left_calls, 0)
    assert_equal(env.factories.value().load(), 0)
    preserved(unchanged.take(), env)


def main() raises:
    comptime assert not conforms_to(Value, Copyable)
    comptime assert not conforms_to(Output, Copyable)
    comptime assert not conforms_to(Problem, Copyable)
    comptime assert not conforms_to(Capture, Copyable)
    authoring_wrapper()
    forwarding(False, False)
    forwarding(True, False)
    forwarding(False, True)
    occupied_successor()
    composite_refusal()
    wrong_witness()


def authoring_wrapper() raises:
    var env = environment()
    var description = bind_then[
        Left, Next, Capture, successor_pool, factory, capacity
    ](Left(Input(41, False)), Capture(env.factories.try_clone(), False))
    var construction = EffectConstruction[Problem, Environment](
        env.work.try_clone(), capacity
    )
    var program = lower_description(description^, construction)
    var number = 0
    try:
        number = program.run(env, Policy()).take().number
    except failure:
        _ = failure^
        raise Error("prepared successor authoring failed")
    assert_equal(number, 84)
    assert_equal(env.left_calls, 1)
    assert_equal(env.right_calls, 1)
