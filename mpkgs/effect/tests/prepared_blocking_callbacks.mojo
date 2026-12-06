"""Reserved callbacks run against an explicitly projected owning blocking R.

Compile-only during implementation; no worker or executable is launched here.
"""
from std.atomic import Atomic
from std.testing import assert_equal, assert_true
from max.gpu.host import DeviceContext
from effect.core.computation import Effect, EffectConstruction, HasMemory, Exit
from effect.core.outcome import (
    Outcome,
    FailurePolicy,
    Refusal,
    ProviderFailure,
    Defect,
    Finalization,
    classify,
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
from effect.runtime.prepared.blocking_callbacks import (
    blocking_reserved,
    unsafe_retiring_blocking_reserved,
    ReservedBlocking,
    RetiringReservedBlocking,
)
from effect.runtime.prepared_protocol import Ready, Then
from effect.runtime.prepared_graph import lower, then
from effect.runtime.poll import RunContext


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
    var business: Atomic[Int]
    var value: Atomic[Int]
    var views: Atomic[Int]
    var drops: Atomic[Int]
    var continuations: Atomic[Int]


@fieldwise_init
struct Environment(HasMAXBlockingProvider, HasMemory):
    comptime blocking_width = 1
    var frames: PreparedMemory
    var recipes: PreparedMemory
    var constrained: PreparedMemory
    var selected: MAXCPUProvider[1]
    var services: SharedSlot[Services]
    var projected: Bool
    var foreign: Optional[PreparedMemory]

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


def recipe_pool(env: Environment) raises MemoryError -> PreparedMemory:
    return env.recipes.try_clone()


def capture_input(var input: Input) -> Input:
    return input^


def project(env: Environment) raises MemoryError -> Environment:
    _ = env.services._unsafe_mut_pointer()[].projections.fetch_add(1)
    var frames = env.frames.try_clone()
    var recipes = env.recipes.try_clone()
    var constrained = env.constrained.try_clone()
    var provider = env.selected.try_clone()
    var services = env.services.try_clone()
    var foreign: Optional[PreparedMemory] = None
    if case .some(ref selected) = env.foreign:
        foreign = selected.try_clone()
    _ = services._unsafe_mut_pointer()[].views.fetch_add(1)
    return Environment(
        frames^, recipes^, constrained^, provider^, services^, True, foreign^
    )


def project_wrong_root(env: Environment) raises MemoryError -> Environment:
    var view = project(env)
    if not env.foreign:
        raise MemoryError(MemoryError.InvalidLayout)
    view.frames = env.foreign.value().try_clone()
    return view^


def business(input: Input, mut env: Environment) -> Outcome[Receipt, Problem]:
    _ = env.services._unsafe_mut_pointer()[].business.fetch_add(1)
    var value = (
        env.services._unsafe_mut_pointer()[].value.fetch_add(input.number)
        + input.number
    )
    if input.fail:
        return .failure(Problem(17))
    try:
        return .success(Receipt(env.frames.reserve[Int]().initialize(value)))
    except refusal:
        return .failure(capacity(refusal))


comptime Blocking = ReservedBlocking[Receipt, Problem, Environment, project]
comptime Retiring = RetiringReservedBlocking[
    Receipt, Problem, Environment, project
]
comptime WrongRoot = ReservedBlocking[
    Receipt, Problem, Environment, project_wrong_root
]


def verify_retired(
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
    Receipt, Receipt, Problem, Environment, verify_retired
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


struct Constrained:
    pass


def environment() raises -> Environment:
    var execution = Blocking.execution_layout()
    execution = execution.maximum(Retiring.execution_layout()).maximum(
        WrongRoot.execution_layout()
    )
    execution = execution.maximum(
        Effect[Receipt, Problem, Environment].prepared_graph_execution_layout[
            Blocking
        ]()
    )
    execution = execution.maximum(
        Effect[Receipt, Problem, Environment].prepared_graph_execution_layout[
            RetiringSequence
        ]()
    )
    execution = execution.maximum(MAXCPUProvider[1].control_layout()).maximum(
        MemoryLayout.of[Services]()
    )
    var recipe = Effect[Receipt, Problem, Environment].sync_recipe_layout[
        Input
    ]()
    var work_shape = Partition[Work](
        128, execution.size(), alignment=execution.alignment()
    )
    var recipes_shape = Partition[Recipes](
        8, recipe.size(), alignment=recipe.alignment()
    )
    var constrained_shape = Partition[Constrained](
        1, execution.size(), alignment=execution.alignment()
    )
    var alignment = max(64, max(execution.alignment(), recipe.alignment()))
    var bytes = _checked_add(
        PreparedMemory.storage_bytes(0, 0, alignment),
        work_shape.storage_bytes(),
    )
    bytes = _checked_add(bytes, recipes_shape.storage_bytes())
    bytes = _checked_add(bytes, constrained_shape.storage_bytes())
    bytes = _checked_add(bytes, 3 * alignment)
    var plan = MemoryPlan(bytes, alignment=alignment)
    var work = plan.partition(work_shape)
    var recipes = plan.partition(recipes_shape)
    var constrained = plan.partition(constrained_shape)
    var sealed = plan^.seal()
    var frames = work.select(RegionKey[Work]()).try_clone()
    var services = (
        frames.reserve[Services]()
        .initialize(
            Services(
                Atomic(0), Atomic(0), Atomic(0), Atomic(0), Atomic(0), Atomic(0)
            )
        )
        .share()
    )
    var contexts: Array[DeviceContext.CPU, 1] = [DeviceContext.CPU(api="cpu")]
    var provider = MAXCPUProvider[1](contexts^, frames)
    var result = Environment(
        frames^,
        recipes.select(RegionKey[Recipes]()).try_clone(),
        constrained.select(RegionKey[Constrained]()).try_clone(),
        provider^,
        services^,
        False,
        None,
    )
    _ = sealed^
    return result^


def source(
    env: Environment, fail: Bool = False
) raises MemoryError -> Effect[Receipt, Problem, Environment]:
    return Effect[Receipt, Problem, Environment].try_sync_in[
        Input, Input, recipe_pool, capture_input, business, capacity
    ](env, Input(21, fail))


def converted(
    var original: Effect[Receipt, Problem, Environment]
) raises -> Blocking:
    try:
        return blocking_reserved[Receipt, Problem, Environment, project](
            original^
        )
    except refusal:
        _ = refusal^
        raise Error("reserved callback conversion refused")


def direct(fail: Bool) raises:
    var env = environment()
    var description = converted(source(env, fail))
    assert_equal(env.services.value().projections.load(), 0)
    assert_equal(env.services.value().business.load(), 0)
    var program = lower(
        description^,
        EffectConstruction[Problem, Environment](
            env.frames.try_clone(), capacity
        ),
    )
    assert_equal(env.services.value().projections.load(), 0)
    var code = 0
    var receipt: Optional[Receipt] = None
    try:
        receipt = program.run(env, Policy()).take()
    except error:
        code = error.code
    assert_equal(code, 17 if fail else 0)
    if receipt:
        assert_equal(receipt.value().cell.value(), 21)
    assert_equal(env.services.value().value.load(), 21)
    assert_equal(env.services.value().projections.load(), 1)
    assert_equal(env.services.value().business.load(), 1)
    assert_equal(env.services.value().views.load(), 0)
    assert_equal(env.services.value().drops.load(), 1)


def admission_refusal() raises:
    var env = environment()
    var occupied = env.constrained.allocate_bytes(1)
    var context = RunContext()
    var code = 0
    try:
        var admission = Blocking.admit(env.constrained, env, context)
        _ = admission^
    except failure:
        code = classify[Policy](failure^, Policy()).code
    assert_equal(code, 1000 + MemoryError.NoSlot)
    assert_equal(env.services.value().projections.load(), 0)
    assert_equal(env.services.value().business.load(), 0)
    _ = occupied^


def wrong_projection_root() raises:
    var env = environment()
    var layout = WrongRoot.execution_layout()
    env.foreign = PreparedMemory(1, layout.size(), layout.alignment())
    var context = RunContext()
    var code = 0
    try:
        var admission = WrongRoot.admit(env.frames, env, context)
        _ = admission^
    except failure:
        code = classify[Policy](failure^, Policy()).code
    assert_equal(code, 1000 + MemoryError.InvalidLayout)
    assert_equal(env.services.value().projections.load(), 1)
    assert_equal(env.services.value().business.load(), 0)
    assert_equal(env.services.value().views.load(), 0)


def unsupported_source() raises:
    var env = environment()
    var original = Effect[Receipt, Problem, Environment].leaf[
        Input, business, capacity
    ](Input(21, False), env.recipes)
    var unchanged: Optional[Effect[Receipt, Problem, Environment]] = None
    try:
        _ = blocking_reserved[Receipt, Problem, Environment, project](original^)
    except refusal:
        var error, preserved = refusal^.into_parts()
        assert_equal(error.code, MemoryError.UnsupportedRunContract)
        unchanged = preserved^
    assert_true(Bool(unchanged))
    assert_equal(env.services.value().projections.load(), 0)
    var receipt: Optional[Receipt] = None
    try:
        receipt = unchanged.take().run(env, Policy()).take()
    except failure:
        _ = failure^
        raise Error("ordinary source was not preserved")
    assert_equal(receipt.value().cell.value(), 21)
    assert_equal(env.services.value().business.load(), 1)
    assert_equal(env.services.value().projections.load(), 0)


def retained_receipt() raises -> Receipt:
    var env = environment()
    var description = converted(source(env))
    var program = lower(
        description^,
        EffectConstruction[Problem, Environment](
            env.frames.try_clone(), capacity
        ),
    )
    var receipt: Optional[Receipt] = None
    try:
        receipt = program.run(env, Policy()).take()
    except failure:
        _ = failure^
        raise Error("owned callback receipt failed")
    assert_equal(env.services.value().views.load(), 0)
    assert_equal(env.services.value().drops.load(), 1)
    # Returning this actual owner leaves no plan, R, recipe, or service handle.
    return receipt.take()


def retiring() raises:
    var env = environment()
    var original = source(env)
    var description: Retiring
    try:
        description = unsafe_retiring_blocking_reserved[
            Receipt, Problem, Environment, project
        ](original^)
    except refusal:
        _ = refusal^
        raise Error("retiring reserved callback conversion refused")
    # Receipt owns its own cell/root; it neither borrows nor retains the R cell.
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
        raise Error(
            "retiring callback did not release its R before continuation"
        )
    assert_equal(receipt.value().cell.value(), 21)
    assert_equal(env.services.value().continuations.load(), 1)
    assert_equal(env.services.value().views.load(), 0)


def main() raises:
    comptime assert not conforms_to(Environment, Copyable)
    comptime assert not conforms_to(Receipt, Copyable)
    direct(False)
    direct(True)
    admission_refusal()
    wrong_projection_root()
    unsupported_source()
    var receipt = retained_receipt()
    assert_equal(receipt.cell.value(), 21)
    retiring()
