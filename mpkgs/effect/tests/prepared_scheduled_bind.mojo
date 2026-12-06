"""Prepared predecessors schedule an actual native Outcome future on selected MAX task lanes.

This consumer is compile-only during implementation; it is never launched here.
"""
from std.atomic import Atomic
from std.builtin._coroutine import Coroutine
from std.builtin.rebind import rebind, rebind_var
from std.collections import Array
from effect.runtime.native_future import FutureFactory, FutureContext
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
from effect.runtime.max_cpu import MAXCPUProvider, HasMAXTaskProvider
from effect.runtime.prepared_protocol import (
    Ready,
    Description,
    PreparedGraphWitness,
)
from effect.runtime.poll import RunContext
from effect.runtime.prepared_graph import lower, then
from effect.runtime.prepared.scheduled_bind import PreparedScheduledBind
from effect.runtime.prepared.scheduled_bind_api import (
    ScheduledBind,
    ReservedScheduledBind,
    bind_scheduled,
    try_bind_stored_scheduled,
    try_bind_reserved_scheduled_in,
    scheduled_bind_recipe_layout,
    scheduled_bind_witness,
    reserved_scheduled_bind_recipe_layout,
    reserved_scheduled_bind_witness,
    scheduled_callback_recipe_layout,
)


@fieldwise_init
struct GateValue(Movable):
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
    var makes: Atomic[Int]


@fieldwise_init
struct Capture(Movable):
    var services: SharedSlot[Services]
    var fail: Bool

    def into_parts(deinit self) -> Tuple[SharedSlot[Services], Bool]:
        return self.services^, self.fail


@fieldwise_init
struct AsyncCallback(FutureFactory):
    comptime Value = Outcome[Receipt, Problem]
    comptime Environment = Application
    var value: GateValue
    var fail: Bool

    def make(
        ref self, ref environment: Application, mut context: FutureContext
    ) raises MemoryError -> Coroutine[
        Self.Value, origin_of(self, environment, context)._mlir_origin
    ]:
        _ = environment.services._unsafe_mut_pointer()[].makes.fetch_add(1)
        return native_body(self, environment, context)


@fieldwise_init
struct Application(HasMAXTaskProvider, HasMemory):
    comptime task_width = 1
    var frames: PreparedMemory
    var recipes: PreparedMemory
    var composites: PreparedMemory
    var pairs: PreparedMemory
    var selected: MAXCPUProvider[1]
    var services: SharedSlot[Services]
    var projected: Bool

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames

    def task_provider(ref self) -> ref[self] MAXCPUProvider[1]:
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


def recipe_pool(env: Application) raises MemoryError -> PreparedMemory:
    return env.recipes.try_clone()


def composite_pool(env: Application) raises MemoryError -> PreparedMemory:
    return env.composites.try_clone()


def pair_pool(env: Application) raises MemoryError -> PreparedMemory:
    return env.pairs.try_clone()


def project(env: Application) raises MemoryError -> Application:
    _ = env.services._unsafe_mut_pointer()[].projections.fetch_add(1)
    var frames = env.frames.try_clone()
    var recipes = env.recipes.try_clone()
    var composites = env.composites.try_clone()
    var pairs = env.pairs.try_clone()
    var provider = env.selected.try_clone()
    var services = env.services.try_clone()
    _ = services._unsafe_mut_pointer()[].views.fetch_add(1)
    return Application(
        frames^, recipes^, composites^, pairs^, provider^, services^, True
    )


def left_business(
    var input: Input, mut env: Application
) -> Exit[GateValue, Problem]:
    _ = env.services._unsafe_mut_pointer()[].left.fetch_add(1)
    env.services._unsafe_mut_pointer()[].admitted.store(
        env.pairs.usage().active
    )
    if env.services.value().factories.load() != 0:
        return .failure(.expected(Problem(90)))
    if input.fail:
        return .failure(.expected(Problem(17)))
    try:
        return .success(
            GateValue(env.frames.reserve[Int]().initialize(input.number + 1))
        )
    except failure:
        return .failure(.refused(Refusal.from_memory(failure)))


def wrong_business(
    var input: Input, mut env: Application
) -> Exit[GateValue, Problem]:
    _ = env.services._unsafe_mut_pointer()[].left.fetch_add(100)
    try:
        return .success(
            GateValue(env.frames.reserve[Int]().initialize(input.number + 100))
        )
    except failure:
        return .failure(.refused(Refusal.from_memory(failure)))


comptime Left = Ready[Input, GateValue, Problem, Application, left_business]
comptime WrongLeft = Ready[
    Input, GateValue, Problem, Application, wrong_business
]


def graph(var input: Input) -> Left:
    return Left(input^)


def factory(var capture: Capture, var value: GateValue) -> AsyncCallback:
    var services, fail = capture^.into_parts()
    _ = services._unsafe_mut_pointer()[].factories.fetch_add(1)
    return AsyncCallback(value^, fail)


__async def native_body(
    callback: AsyncCallback,
    environment: Application,
    mut context: FutureContext,
) -> Outcome[Receipt, Problem]:
    _ = environment.services._unsafe_mut_pointer()[].business.fetch_add(1)
    if context.cancellation.is_requested():
        return .failure(Problem(31))
    var number = callback.value.cell.value()
    var value = (
        environment.services._unsafe_mut_pointer()[].value.fetch_add(number)
        + number
    )
    if callback.fail:
        return .failure(Problem(29))
    try:
        return .success(
            Receipt(environment.frames.reserve[Int]().initialize(value))
        )
    except failure:
        return .failure(capacity(failure))


comptime Direct = PreparedScheduledBind[
    Left,
    Receipt,
    Problem,
    Application,
    Capture,
    AsyncCallback,
    project,
    pair_pool,
    factory,
    capacity,
]
comptime Stored = ScheduledBind[
    Left,
    Receipt,
    Problem,
    Application,
    Capture,
    AsyncCallback,
    project,
    pair_pool,
    factory,
    capacity,
]
comptime Reserved = ReservedScheduledBind[
    GateValue,
    Receipt,
    Problem,
    Application,
    Capture,
    AsyncCallback,
    project,
    pair_pool,
    factory,
    capacity,
]


struct Work:
    pass


struct Recipes:
    pass


struct Composites:
    pass


struct AsyncCallbacks:
    pass


def environment() raises -> Application:
    var execution = (
        Direct.execution_layout()
        .maximum(Stored.execution_layout())
        .maximum(Reserved.execution_layout())
    )
    execution = execution.maximum(
        Effect[Receipt, Problem, Application].prepared_graph_execution_layout[
            Direct
        ]()
    )
    execution = execution.maximum(
        Effect[Receipt, Problem, Application].prepared_graph_execution_layout[
            Reserved
        ]()
    )
    execution = execution.maximum(
        Effect[Receipt, Problem, Application].prepared_graph_execution_layout[
            Stored
        ]()
    )
    execution = execution.maximum(MAXCPUProvider[1].control_layout()).maximum(
        MemoryLayout.of[Services]()
    )
    var recipe = (
        Effect[GateValue, Problem, Application]
        .prepared_graph_recipe_layout[Input, Left, graph]()
        .maximum(
            Effect[GateValue, Problem, Application].sync_recipe_layout[Input]()
        )
    )
    var composite = scheduled_bind_recipe_layout[
        Left,
        Receipt,
        Problem,
        Application,
        Capture,
        AsyncCallback,
        project,
        pair_pool,
        factory,
        capacity,
    ]()
    composite = composite.maximum(
        reserved_scheduled_bind_recipe_layout[
            GateValue,
            Receipt,
            Problem,
            Application,
            Capture,
            AsyncCallback,
            project,
            pair_pool,
            factory,
            capacity,
        ]()
    )
    var callback = scheduled_callback_recipe_layout[Capture, GateValue]()
    var work_shape = Partition[Work](
        128, execution.size(), alignment=execution.alignment()
    )
    var recipe_shape = Partition[Recipes](
        4, recipe.size(), alignment=recipe.alignment()
    )
    var composite_shape = Partition[Composites](
        1, composite.size(), alignment=composite.alignment()
    )
    var callback_shape = Partition[AsyncCallbacks](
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
    var pairs = plan.partition(callback_shape)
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
    var result = Application(
        frames^,
        recipes.select(RegionKey[Recipes]()).try_clone(),
        composites.select(RegionKey[Composites]()).try_clone(),
        pairs.select(RegionKey[AsyncCallbacks]()).try_clone(),
        provider^,
        services^,
        False,
    )
    _ = sealed^
    return result^


def literal(left_fail: Bool, callback_fail: Bool) raises:
    var env = environment()
    var description = bind_scheduled[
        Left,
        Receipt,
        Problem,
        Application,
        Capture,
        AsyncCallback,
        project,
        pair_pool,
        factory,
        capacity,
    ](
        Left(Input(20, left_fail)),
        Capture(env.services.try_clone(), callback_fail),
    )
    var program = lower(
        description^,
        EffectConstruction[Problem, Application](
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
    assert_equal(env.pairs.usage().active, 0)


def callback_refusal() raises:
    var env = environment()
    var occupied = env.pairs.allocate_bytes(1)
    var description = bind_scheduled[
        Left,
        Receipt,
        Problem,
        Application,
        Capture,
        AsyncCallback,
        project,
        pair_pool,
        factory,
        capacity,
    ](Left(Input(20, False)), Capture(env.services.try_clone(), False))
    var program = lower(
        description^,
        EffectConstruction[Problem, Application](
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
    assert_equal(env.pairs.usage().active, 1)
    _ = occupied^


def source(
    env: Application,
) raises MemoryError -> Effect[GateValue, Problem, Application]:
    return Effect[GateValue, Problem, Application].try_prepared_graph_in[
        Input, Left, recipe_pool, graph, capacity, consumed
    ](env, Input(20, False))


def check_original(
    var original: Effect[GateValue, Problem, Application], mut env: Application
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
        EffectConstruction[Problem, Application](
            env.frames.try_clone(), capacity
        )
    )
    var value: Optional[GateValue] = None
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
    var unchanged: Optional[Effect[GateValue, Problem, Application]] = None
    try:
        _ = try_bind_stored_scheduled[
            GateValue,
            Left,
            Receipt,
            Problem,
            Application,
            Capture,
            AsyncCallback,
            composite_pool,
            project,
            pair_pool,
            factory,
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
    var unchanged: Optional[Effect[GateValue, Problem, Application]] = None
    try:
        _ = try_bind_stored_scheduled[
            GateValue,
            WrongLeft,
            Receipt,
            Problem,
            Application,
            Capture,
            AsyncCallback,
            composite_pool,
            project,
            pair_pool,
            factory,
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


def checked[reserved: Bool]() raises:
    var env = environment()
    var original: Effect[GateValue, Problem, Application]
    comptime if reserved:
        original = Effect[GateValue, Problem, Application].try_sync_in[
            Input,
            Input,
            recipe_pool,
            capture_input,
            reserved_business,
            capacity,
        ](env, Input(20, False))
    else:
        original = source(env)
    var capture = Capture(env.services.try_clone(), False)
    var combined: Effect[Receipt, Problem, Application]
    try:
        comptime if reserved:
            combined = try_bind_reserved_scheduled_in[
                GateValue,
                Receipt,
                Problem,
                Application,
                Capture,
                AsyncCallback,
                composite_pool,
                project,
                pair_pool,
                factory,
                capacity,
                consumed,
            ](original^, env, capture^)
        else:
            combined = try_bind_stored_scheduled[
                GateValue,
                Left,
                Receipt,
                Problem,
                Application,
                Capture,
                AsyncCallback,
                composite_pool,
                project,
                pair_pool,
                factory,
                capacity,
                consumed,
            ](original^, PreparedGraphWitness[Left](), env, capture^)
    except failure:
        _ = failure^
        raise Error("checked scheduled bind construction refused")
    var peer = combined.try_clone_shared()
    var attempts = env.composites.usage().attempts
    comptime if reserved:
        _ = reserved_scheduled_bind_recipe_layout[
            GateValue,
            Receipt,
            Problem,
            Application,
            Capture,
            AsyncCallback,
            project,
            pair_pool,
            factory,
            capacity,
        ]()
        var witness = reserved_scheduled_bind_witness[
            GateValue,
            Receipt,
            Problem,
            Application,
            Capture,
            AsyncCallback,
            project,
            pair_pool,
            factory,
            capacity,
        ]()
        checked_run[True](combined^, peer^, env)
    else:
        _ = scheduled_bind_recipe_layout[
            Left,
            Receipt,
            Problem,
            Application,
            Capture,
            AsyncCallback,
            project,
            pair_pool,
            factory,
            capacity,
        ]()
        var witness = scheduled_bind_witness[
            Left,
            Receipt,
            Problem,
            Application,
            Capture,
            AsyncCallback,
            project,
            pair_pool,
            factory,
            capacity,
        ]()
        checked_run[False](combined^, peer^, env)
    assert_equal(env.composites.usage().attempts, attempts)


def checked_run[
    reserved: Bool
](
    var combined: Effect[Receipt, Problem, Application],
    var peer: Effect[Receipt, Problem, Application],
    mut env: Application,
) raises:
    comptime D = Reserved if reserved else Stored
    comptime assert (
        D.Value == Receipt
        and D.Error == Problem
        and D.Environment == Application
    )
    var witness = PreparedGraphWitness[D]()
    assert_equal(env.services.value().projections.load(), 0)
    assert_equal(env.services.value().left.load(), 0)
    assert_equal(env.services.value().factories.load(), 0)
    var stored: StoredPreparedGraphDescription[D]
    try:
        stored = combined^.into_prepared_graph_with_witness(witness)
    except failure:
        _ = failure^
        raise Error("checked scheduled witness rejected")
    var construction = EffectConstruction[Problem, Application](
        env.frames.try_clone(), capacity
    )
    var program = rebind_var[Effect[Receipt, Problem, Application]](
        stored
        ^.lower(
            rebind[EffectConstruction[D.Error, D.Environment]](construction)
        )
    )
    assert_equal(env.services.value().projections.load(), 0)
    assert_equal(env.services.value().makes.load(), 0)
    var receipt: Optional[Receipt] = None
    try:
        receipt = program.run(env, Policy()).take()
    except failure:
        _ = failure^
        raise Error("checked scheduled bind failed")
    assert_equal(receipt.value().cell.value(), 21)
    var duplicate: StoredPreparedGraphDescription[D]
    try:
        duplicate = peer^.into_prepared_graph_with_witness(witness)
    except failure:
        _ = failure^
        raise Error("checked scheduled peer witness rejected")
    var code = 0
    var duplicate_program = rebind_var[Effect[Receipt, Problem, Application]](
        duplicate
        ^.lower(
            rebind[EffectConstruction[D.Error, D.Environment]](construction)
        )
    )
    try:
        _ = duplicate_program.run(env, Policy()).take()
    except failure:
        code = failure.code
    assert_equal(code, 777)
    assert_equal(env.services.value().left.load(), 1)
    assert_equal(env.services.value().factories.load(), 1)
    assert_equal(env.services.value().makes.load(), 1)
    assert_equal(env.services.value().business.load(), 1)


def capture_input(var input: Input) -> Input:
    return input^


def reserved_business(
    input: Input, mut env: Application
) -> Outcome[GateValue, Problem]:
    _ = env.services._unsafe_mut_pointer()[].left.fetch_add(1)
    env.services._unsafe_mut_pointer()[].admitted.store(
        env.pairs.usage().active
    )
    if input.fail:
        return .failure(Problem(17))
    try:
        return .success(
            GateValue(env.frames.reserve[Int]().initialize(input.number + 1))
        )
    except failure:
        return .failure(capacity(failure))


def cancellation_before_factory() raises:
    var env = environment()
    var context = RunContext()
    var description = bind_scheduled[
        Left,
        Receipt,
        Problem,
        Application,
        Capture,
        AsyncCallback,
        project,
        pair_pool,
        factory,
        capacity,
    ](Left(Input(20, False)), Capture(env.services.try_clone(), False))
    var admission: Direct.Admission
    try:
        admission = Direct.admit(env.frames, env, context)
    except failure:
        _ = failure^
        raise Error("normal scheduled admission refused")
    context.request_cancel()
    var operation = description^.start(admission^, env, context)
    var terminal = operation.poll(context)
    assert_true(Bool(terminal))
    var interrupted = False
    try:
        _ = terminal.take()^.take()
    except failure:
        interrupted = failure.is_interrupted()
    assert_true(interrupted)
    assert_equal(env.services.value().factories.load(), 0)
    assert_equal(env.services.value().makes.load(), 0)
    assert_equal(env.services.value().business.load(), 0)
    _ = operation^
    assert_equal(env.pairs.usage().active, 0)


def main() raises:
    comptime assert not conforms_to(Application, Copyable)
    comptime assert not conforms_to(GateValue, Copyable)
    comptime assert not conforms_to(Receipt, Copyable)
    comptime assert not conforms_to(Problem, Copyable)
    comptime assert not conforms_to(Capture, Copyable)
    comptime assert not conforms_to(AsyncCallback, Copyable)
    literal(False, False)
    literal(True, False)
    literal(False, True)
    callback_refusal()
    construction_refusal()
    wrong_witness()
    checked[False]()
    checked[True]()
    cancellation_before_factory()
