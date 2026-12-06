"""Literal and checked dependent blocking binds use owned MAX R views.

This consumer is compile-only during implementation; it is never launched here.
"""
from std.atomic import Atomic
from std.testing import assert_equal, assert_true
from max.gpu.host import DeviceContext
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
from effect.memory.storage import (
    PreparedMemory,
    MemoryPlan,
    Partition,
    RegionKey,
    MemoryError,
    SharedSlot,
    SlotLease,
    _checked_add,
)
from effect.memory.layout import MemoryLayout
from effect.runtime.max_cpu import MAXCPUProvider, HasMAXBlockingProvider
from effect.runtime.prepared_protocol import Ready, Then, PreparedGraphWitness
from effect.runtime.prepared_graph import lower, then
from effect.runtime.prepared.blocking_bind import PreparedBlockingBind
from effect.runtime.prepared.blocking_bind_api import (
    BlockingBind,
    RetiringBlockingBind,
    bind_blocking,
    unsafe_bind_blocking_retiring,
    try_bind_stored_blocking,
    unsafe_try_bind_stored_blocking_retiring,
    blocking_bind_recipe_layout,
    blocking_bind_witness,
)


@fieldwise_init
struct Value(Movable):
    var cell: SlotLease[Int]


@fieldwise_init
struct Receipt(Movable):
    var cell: SlotLease[Int]


@fieldwise_init
struct Problem(Movable):
    var code: Int


@fieldwise_init
struct Input(Movable):
    var number: Int
    var fail: Bool


@fieldwise_init
struct Services(Movable):
    var projections: Atomic[Int]
    var left: Atomic[Int]
    var factories: Atomic[Int]
    var business: Atomic[Int]
    var value: Atomic[Int]
    var views: Atomic[Int]
    var drops: Atomic[Int]
    var admitted: Atomic[Int]
    var continuations: Atomic[Int]


@fieldwise_init
struct Capture(Movable):
    var services: SharedSlot[Services]
    var fail: Bool

    def into_parts(deinit self) -> Tuple[SharedSlot[Services], Bool]:
        return self.services^, self.fail


@fieldwise_init
struct Callback(Movable):
    var value: Value
    var fail: Bool


@fieldwise_init
struct Environment(HasMAXBlockingProvider, HasMemory):
    comptime blocking_width = 1
    var frames: PreparedMemory
    var recipes: PreparedMemory
    var composites: PreparedMemory
    var callbacks: PreparedMemory
    var selected: MAXCPUProvider[1]
    var services: SharedSlot[Services]
    var projected: Bool

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames

    def blocking_provider(ref self) -> ref[self] MAXCPUProvider[1]:
        return self.selected

    def __deinit__(deinit self):
        if self.projected:
            _ = self.services._unsafe_mut_pointer()[].views.fetch_sub(1)
            _ = self.services._unsafe_mut_pointer()[].drops.fetch_add(1)


struct Policy(FailurePolicy):
    comptime E = Problem

    def __init__(out self):
        pass

    def refusal(self, var reason: Refusal) -> Problem:
        return Problem(1000 + reason.code)

    def interruption(self) -> Problem:
        return Problem(3001)

    def provider_failure(self, reason: ProviderFailure) -> Problem:
        return Problem(2000 + reason.code)

    def defect(self, var reason: Defect) -> Problem:
        return Problem(4000 + reason.code)

    def finalization(self, var reason: Finalization[Problem]) -> Problem:
        return Problem(5000)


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


def project(env: Environment) raises MemoryError -> Environment:
    _ = env.services._unsafe_mut_pointer()[].projections.fetch_add(1)
    var frames = env.frames.try_clone()
    var recipes = env.recipes.try_clone()
    var composites = env.composites.try_clone()
    var callbacks = env.callbacks.try_clone()
    var provider = env.selected.try_clone()
    var services = env.services.try_clone()
    _ = services._unsafe_mut_pointer()[].views.fetch_add(1)
    return Environment(
        frames^, recipes^, composites^, callbacks^, provider^, services^, True
    )


def left_business(
    var input: Input, mut env: Environment
) -> Exit[Value, Problem]:
    _ = env.services._unsafe_mut_pointer()[].left.fetch_add(1)
    env.services._unsafe_mut_pointer()[].admitted.store(
        env.callbacks.usage().active
    )
    if env.services.value().factories.load() != 0:
        return .failure(.expected(Problem(90)))
    if input.fail:
        return .failure(.expected(Problem(17)))
    try:
        return .success(
            Value(env.frames.reserve[Int]().initialize(input.number + 1))
        )
    except failure:
        return .failure(.refused(Refusal.from_memory(failure)))


def wrong_business(
    var input: Input, mut env: Environment
) -> Exit[Value, Problem]:
    _ = env.services._unsafe_mut_pointer()[].left.fetch_add(100)
    try:
        return .success(
            Value(env.frames.reserve[Int]().initialize(input.number + 100))
        )
    except failure:
        return .failure(.refused(Refusal.from_memory(failure)))


comptime Left = Ready[Input, Value, Problem, Environment, left_business]
comptime WrongLeft = Ready[Input, Value, Problem, Environment, wrong_business]


def graph(var input: Input) -> Left:
    return Left(input^)


def factory(var capture: Capture, var value: Value) -> Callback:
    var services, fail = capture^.into_parts()
    _ = services._unsafe_mut_pointer()[].factories.fetch_add(1)
    return Callback(value^, fail)


def invoke(
    callback: Callback, mut env: Environment
) -> Outcome[Receipt, Problem]:
    _ = env.services._unsafe_mut_pointer()[].business.fetch_add(1)
    var number = callback.value.cell.value()
    var value = (
        env.services._unsafe_mut_pointer()[].value.fetch_add(number) + number
    )
    if callback.fail:
        return .failure(Problem(29))
    try:
        return .success(Receipt(env.frames.reserve[Int]().initialize(value)))
    except failure:
        return .failure(capacity(failure))


comptime Direct = PreparedBlockingBind[
    Left,
    Receipt,
    Problem,
    Environment,
    Capture,
    Callback,
    project,
    callback_pool,
    factory,
    invoke,
    capacity,
]
comptime Retiring = PreparedBlockingBind[
    Left,
    Receipt,
    Problem,
    Environment,
    Capture,
    Callback,
    project,
    callback_pool,
    factory,
    invoke,
    capacity,
    True,
]
comptime Stored = BlockingBind[
    Left,
    Receipt,
    Problem,
    Environment,
    Capture,
    Callback,
    project,
    callback_pool,
    factory,
    invoke,
    capacity,
]
comptime StoredRetiring = RetiringBlockingBind[
    Left,
    Receipt,
    Problem,
    Environment,
    Capture,
    Callback,
    project,
    callback_pool,
    factory,
    invoke,
    capacity,
]


def after_retirement(
    var receipt: Receipt, mut env: Environment
) -> Exit[Receipt, Problem]:
    if (
        env.services.value().views.load() != 0
        or env.services.value().drops.load() != 1
    ):
        return .failure(.expected(Problem(91)))
    _ = env.services._unsafe_mut_pointer()[].continuations.fetch_add(1)
    return .success(receipt^)


comptime Continuation = Ready[
    Receipt, Receipt, Problem, Environment, after_retirement
]


def continue_after(var unused: NoneType, var receipt: Receipt) -> Continuation:
    return Continuation(receipt^)


comptime RetiringSequence = Then[
    Retiring, Continuation, NoneType, continue_after
]


struct Work:
    pass


struct Recipes:
    pass


struct Composites:
    pass


struct Callbacks:
    pass


def environment() raises -> Environment:
    var execution = Direct.execution_layout().maximum(
        Retiring.execution_layout()
    )
    execution = execution.maximum(Stored.execution_layout()).maximum(
        StoredRetiring.execution_layout()
    )
    execution = execution.maximum(
        Effect[Receipt, Problem, Environment].prepared_graph_execution_layout[
            Direct
        ]()
    )
    execution = execution.maximum(
        Effect[Receipt, Problem, Environment].prepared_graph_execution_layout[
            RetiringSequence
        ]()
    )
    execution = execution.maximum(
        Effect[Receipt, Problem, Environment].prepared_graph_execution_layout[
            Stored
        ]()
    )
    execution = execution.maximum(
        Effect[Receipt, Problem, Environment].prepared_graph_execution_layout[
            StoredRetiring
        ]()
    )
    execution = execution.maximum(MAXCPUProvider[1].control_layout()).maximum(
        MemoryLayout.of[Services]()
    )
    var recipe = Effect[
        Value, Problem, Environment
    ].prepared_graph_recipe_layout[Input, Left, graph]()
    var composite = blocking_bind_recipe_layout[
        Left,
        Receipt,
        Problem,
        Environment,
        Capture,
        Callback,
        project,
        callback_pool,
        factory,
        invoke,
        capacity,
    ]()
    composite = composite.maximum(
        blocking_bind_recipe_layout[
            Left,
            Receipt,
            Problem,
            Environment,
            Capture,
            Callback,
            project,
            callback_pool,
            factory,
            invoke,
            capacity,
            True,
        ]()
    )
    var callback = Effect[
        Receipt, Problem, Environment
    ].dependent_sync_recipe_layout[Callback]()
    var work_shape = Partition[Work](
        128, execution.size(), alignment=execution.alignment()
    )
    var recipe_shape = Partition[Recipes](
        4, recipe.size(), alignment=recipe.alignment()
    )
    var composite_shape = Partition[Composites](
        1, composite.size(), alignment=composite.alignment()
    )
    var callback_shape = Partition[Callbacks](
        1, callback.size(), alignment=callback.alignment()
    )
    var alignment = max(
        64,
        max(
            execution.alignment(),
            max(
                recipe.alignment(),
                max(composite.alignment(), callback.alignment()),
            ),
        ),
    )
    var bytes = _checked_add(
        PreparedMemory.storage_bytes(0, 0, alignment),
        work_shape.storage_bytes(),
    )
    bytes = _checked_add(bytes, recipe_shape.storage_bytes())
    bytes = _checked_add(bytes, composite_shape.storage_bytes())
    bytes = _checked_add(bytes, callback_shape.storage_bytes())
    bytes = _checked_add(bytes, 4 * alignment)
    var plan = MemoryPlan(bytes, alignment=alignment)
    var work = plan.partition(work_shape)
    var recipes = plan.partition(recipe_shape)
    var composites = plan.partition(composite_shape)
    var callbacks = plan.partition(callback_shape)
    var sealed = plan^.seal()
    var frames = work.select(RegionKey[Work]()).try_clone()
    var services = (
        frames.reserve[Services]()
        .initialize(
            Services(
                Atomic(0),
                Atomic(0),
                Atomic(0),
                Atomic(0),
                Atomic(0),
                Atomic(0),
                Atomic(0),
                Atomic(0),
                Atomic(0),
            )
        )
        .share()
    )
    var contexts: Array[DeviceContext.CPU, 1] = [DeviceContext.CPU(api="cpu")]
    var provider = MAXCPUProvider[1](contexts^, frames)
    var result = Environment(
        frames^,
        recipes.select(RegionKey[Recipes]()).try_clone(),
        composites.select(RegionKey[Composites]()).try_clone(),
        callbacks.select(RegionKey[Callbacks]()).try_clone(),
        provider^,
        services^,
        False,
    )
    _ = sealed^
    return result^


def literal(left_fail: Bool, callback_fail: Bool) raises:
    var env = environment()
    var description = bind_blocking[
        Left,
        Receipt,
        Problem,
        Environment,
        Capture,
        Callback,
        project,
        callback_pool,
        factory,
        invoke,
        capacity,
    ](
        Left(Input(20, left_fail)),
        Capture(env.services.try_clone(), callback_fail),
    )
    var program = lower(
        description^,
        EffectConstruction[Problem, Environment](
            env.frames.try_clone(), capacity
        ),
    )
    assert_equal(env.services.value().projections.load(), 0)
    assert_equal(env.services.value().left.load(), 0)
    assert_equal(env.services.value().factories.load(), 0)
    var code = 0
    var receipt: Optional[Receipt] = None
    try:
        receipt = program.run(env, Policy()).take()
    except failure:
        code = failure.code
    assert_equal(code, 17 if left_fail else 29 if callback_fail else 0)
    if receipt:
        assert_equal(receipt.value().cell.value(), 21)
    assert_equal(env.services.value().left.load(), 1)
    assert_equal(env.services.value().admitted.load(), 1)
    assert_equal(env.services.value().factories.load(), 0 if left_fail else 1)
    assert_equal(env.services.value().business.load(), 0 if left_fail else 1)
    assert_equal(env.services.value().value.load(), 0 if left_fail else 21)
    assert_equal(env.callbacks.usage().active, 0)


def callback_refusal() raises:
    var env = environment()
    var occupied = env.callbacks.allocate_bytes(1)
    var description = bind_blocking[
        Left,
        Receipt,
        Problem,
        Environment,
        Capture,
        Callback,
        project,
        callback_pool,
        factory,
        invoke,
        capacity,
    ](Left(Input(20, False)), Capture(env.services.try_clone(), False))
    var program = lower(
        description^,
        EffectConstruction[Problem, Environment](
            env.frames.try_clone(), capacity
        ),
    )
    var code = 0
    try:
        _ = program.run(env, Policy()).take()
    except failure:
        code = failure.code
    assert_equal(code, 1000 + MemoryError.NoSlot)
    assert_equal(env.services.value().left.load(), 0)
    assert_equal(env.services.value().factories.load(), 0)
    assert_equal(env.services.value().business.load(), 0)
    assert_equal(env.callbacks.usage().active, 1)
    _ = occupied^


def source(
    env: Environment,
) raises MemoryError -> Effect[Value, Problem, Environment]:
    return Effect[Value, Problem, Environment].try_prepared_graph_in[
        Input, Left, recipe_pool, graph, capacity, consumed
    ](env, Input(20, False))


def check_original(
    var original: Effect[Value, Problem, Environment], mut env: Environment
) raises:
    var stored: StoredPreparedGraphDescription[Left]
    try:
        stored = original^.into_prepared_graph_with_witness[Left](
            PreparedGraphWitness[Left]()
        )
    except failure:
        _ = failure^
        raise Error("predecessor identity was not preserved")
    var program = stored^.lower(
        EffectConstruction[Problem, Environment](
            env.frames.try_clone(), capacity
        )
    )
    var value: Optional[Value] = None
    try:
        value = program.run(env, Policy()).take()
    except failure:
        _ = failure^
        raise Error("preserved predecessor failed")
    assert_equal(value.value().cell.value(), 21)


def construction_refusal() raises:
    var env = environment()
    var occupied = env.composites.allocate_bytes(1)
    var original = source(env)
    var capture = Capture(env.services.try_clone(), False)
    var unchanged: Optional[Effect[Value, Problem, Environment]] = None
    try:
        _ = try_bind_stored_blocking[
            Value,
            Left,
            Receipt,
            Problem,
            Environment,
            Capture,
            Callback,
            composite_pool,
            project,
            callback_pool,
            factory,
            invoke,
            capacity,
            consumed,
        ](original^, PreparedGraphWitness[Left](), env, capture^)
    except failure:
        var error, preserved = failure^.into_parts()
        assert_equal(error.code, MemoryError.NoSlot)
        unchanged = preserved^
    assert_true(Bool(unchanged))
    assert_equal(env.services.value().left.load(), 0)
    assert_equal(env.services.value().factories.load(), 0)
    check_original(unchanged.take(), env)
    _ = occupied^


def wrong_witness() raises:
    var env = environment()
    var original = source(env)
    var capture = Capture(env.services.try_clone(), False)
    var attempts = env.composites.usage().attempts
    var unchanged: Optional[Effect[Value, Problem, Environment]] = None
    try:
        _ = try_bind_stored_blocking[
            Value,
            WrongLeft,
            Receipt,
            Problem,
            Environment,
            Capture,
            Callback,
            composite_pool,
            project,
            callback_pool,
            factory,
            invoke,
            capacity,
            consumed,
        ](original^, PreparedGraphWitness[WrongLeft](), env, capture^)
    except failure:
        var error, preserved = failure^.into_parts()
        assert_equal(error.code, MemoryError.UnsupportedRunContract)
        unchanged = preserved^
    assert_true(Bool(unchanged))
    assert_equal(env.composites.usage().attempts, attempts)
    assert_equal(env.services.value().left.load(), 0)
    check_original(unchanged.take(), env)


def checked[retiring: Bool]() raises:
    var env = environment()
    var original = source(env)
    var capture = Capture(env.services.try_clone(), False)
    var combined: Effect[Receipt, Problem, Environment]
    try:
        comptime if retiring:
            combined = unsafe_try_bind_stored_blocking_retiring[
                Value,
                Left,
                Receipt,
                Problem,
                Environment,
                Capture,
                Callback,
                composite_pool,
                project,
                callback_pool,
                factory,
                invoke,
                capacity,
                consumed,
            ](original^, PreparedGraphWitness[Left](), env, capture^)
        else:
            combined = try_bind_stored_blocking[
                Value,
                Left,
                Receipt,
                Problem,
                Environment,
                Capture,
                Callback,
                composite_pool,
                project,
                callback_pool,
                factory,
                invoke,
                capacity,
                consumed,
            ](original^, PreparedGraphWitness[Left](), env, capture^)
    except failure:
        _ = failure^
        raise Error("checked blocking bind construction refused")
    var peer = combined.try_clone_shared()
    var attempts = env.composites.usage().attempts
    _ = blocking_bind_recipe_layout[
        Left,
        Receipt,
        Problem,
        Environment,
        Capture,
        Callback,
        project,
        callback_pool,
        factory,
        invoke,
        capacity,
        retiring,
    ]()
    var witness = blocking_bind_witness[
        Left,
        Receipt,
        Problem,
        Environment,
        Capture,
        Callback,
        project,
        callback_pool,
        factory,
        invoke,
        capacity,
        retiring,
    ]()
    assert_equal(env.composites.usage().attempts, attempts)
    assert_equal(env.services.value().left.load(), 0)
    assert_equal(env.services.value().factories.load(), 0)
    comptime Descriptor = PreparedBlockingBind[
        StoredPreparedGraphDescription[Left],
        Receipt,
        Problem,
        Environment,
        Capture,
        Callback,
        project,
        callback_pool,
        factory,
        invoke,
        capacity,
        retiring,
    ]
    var stored: StoredPreparedGraphDescription[Descriptor]
    try:
        stored = combined^.into_prepared_graph_with_witness(witness)
    except failure:
        _ = failure^
        raise Error("checked blocking bind witness rejected")
    var construction = EffectConstruction[Problem, Environment](
        env.frames.try_clone(), capacity
    )
    var program = stored^.lower(construction)
    var receipt: Optional[Receipt] = None
    try:
        receipt = program.run(env, Policy()).take()
    except failure:
        _ = failure^
        raise Error("checked blocking bind execution failed")
    assert_equal(receipt.value().cell.value(), 21)
    var duplicate: StoredPreparedGraphDescription[Descriptor]
    try:
        duplicate = peer^.into_prepared_graph_with_witness(witness)
    except failure:
        _ = failure^
        raise Error("checked peer witness rejected")
    var code = 0
    try:
        _ = duplicate^.lower(construction).run(env, Policy()).take()
    except failure:
        code = failure.code
    assert_equal(code, 777)
    assert_equal(env.services.value().left.load(), 1)
    assert_equal(env.services.value().factories.load(), 1)
    assert_equal(env.services.value().business.load(), 1)


def retiring_literal() raises:
    var env = environment()
    var description = unsafe_bind_blocking_retiring[
        Left,
        Receipt,
        Problem,
        Environment,
        Capture,
        Callback,
        project,
        callback_pool,
        factory,
        invoke,
        capacity,
    ](Left(Input(20, False)), Capture(env.services.try_clone(), False))
    # All captures, values and results own their cells independently of the R cell.
    var sequence = then[Retiring, Continuation, NoneType, continue_after](
        description^, None
    )
    var program = lower(
        sequence^,
        EffectConstruction[Problem, Environment](
            env.frames.try_clone(), capacity
        ),
    )
    var receipt: Optional[Receipt] = None
    try:
        receipt = program.run(env, Policy()).take()
    except failure:
        _ = failure^
        raise Error("retiring bind did not retire its R before continuation")
    assert_equal(receipt.value().cell.value(), 21)
    assert_equal(env.services.value().continuations.load(), 1)
    assert_equal(env.callbacks.usage().active, 0)


def main() raises:
    comptime assert not conforms_to(Value, Copyable)
    comptime assert not conforms_to(Receipt, Copyable)
    comptime assert not conforms_to(Problem, Copyable)
    comptime assert not conforms_to(Capture, Copyable)
    comptime assert not conforms_to(Callback, Copyable)
    literal(False, False)
    literal(True, False)
    literal(False, True)
    callback_refusal()
    construction_refusal()
    wrong_witness()
    checked[False]()
    checked[True]()
    retiring_literal()
