"""Prepared blocking work uses the selected MAX blocking capability and one R.

Compile-only during implementation: no worker or example is launched here.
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
    CleanupCustody,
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
from effect.runtime.parallel import (
    ParallelJob,
    CancellationView,
    TaskStatus,
    ParallelReport,
)
from effect.runtime.max_cpu import (
    MAXCPUProvider,
    HasMAXBlockingProvider,
    HasMAXCPUProvider,
    empty_cleanup,
)
from effect.runtime.prepared_blocking import PreparedBlocking
from effect.runtime.prepared_then_bind import PreparedThenBind
from effect.runtime.prepared_protocol import Ready
from effect.runtime.prepared_graph import blocking, lower
from effect.runtime.poll import RunContext


@fieldwise_init
struct Output(Movable):
    var number: Int


@fieldwise_init
struct Value(Movable):
    var number: Int


@fieldwise_init
struct Problem(Movable):
    var code: Int


@fieldwise_init
struct Services(Movable):
    var preparations: Atomic[Int]
    var jobs: Atomic[Int]
    var factories: Atomic[Int]
    var left: Atomic[Int]
    var cleanup: Atomic[Int]


@fieldwise_init
struct Capture(Movable):
    var services: SharedSlot[Services]
    var number: Int
    var fail: Bool

    def into_parts(deinit self) -> Tuple[SharedSlot[Services], Int, Bool]:
        return self.services^, self.number, self.fail


@fieldwise_init
struct Job(ParallelJob):
    var services: SharedSlot[Services]
    var number: Int
    var factor: Int
    var fail: Bool
    var output: Optional[Outcome[Output, Problem]]

    def execute[
        origin: ImmOrigin
    ](mut self, cancellation: CancellationView[origin]) -> TaskStatus:
        if cancellation.is_requested():
            return .interrupted
        _ = self.services._unsafe_mut_pointer()[].jobs.fetch_add(1)
        if self.fail:
            self.output = Outcome[Output, Problem].failure(Problem(17))
            return .job_failed
        self.output = Outcome[Output, Problem].success(
            Output((self.number + 1) * self.factor)
        )
        return .success


@fieldwise_init
struct Environment(HasMAXBlockingProvider, HasMemory):
    comptime blocking_width = 1
    var frames: PreparedMemory
    var recipes: PreparedMemory
    var successors: PreparedMemory
    var constrained: PreparedMemory
    var services: SharedSlot[Services]
    var selected: MAXCPUProvider[1]
    var factor: Int

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames

    def blocking_provider(ref self) -> ref[self] MAXCPUProvider[1]:
        return self.selected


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


def prepare(var capture: Capture, env: Environment) -> Job:
    var services, number, fail = capture^.into_parts()
    _ = services._unsafe_mut_pointer()[].preparations.fetch_add(1)
    return Job(services^, number, env.factor, fail, None)


def finish(
    var jobs: SlotLease[Array[Job, 1]], report: ParallelReport
) -> Outcome[Output, Problem]:
    if jobs.value()[0].output:
        return jobs.value()[0].output.take()
    return .failure(Problem(6000))


def cleanup(
    mut jobs: SlotLease[Array[Job, 1]], report: ParallelReport
) -> CleanupCustody[Problem]:
    _ = jobs.value()[0].services._unsafe_mut_pointer()[].cleanup.fetch_add(1)
    return empty_cleanup[Job, Problem, 1](jobs, report)


comptime Blocking = PreparedBlocking[
    Capture, Job, Output, Problem, Environment, prepare, finish, cleanup
]


def blocking_graph(var capture: Capture) -> Blocking:
    return blocking[
        Capture, Job, Output, Problem, Environment, prepare, finish, cleanup
    ](capture^)


def left_business(
    var number: Int, mut env: Environment
) -> Exit[Value, Problem]:
    _ = env.services._unsafe_mut_pointer()[].left.fetch_add(1)
    return .success(Value(number + 1))


comptime Left = Ready[Int, Value, Problem, Environment, left_business]


def successor_pool(env: Environment) raises MemoryError -> PreparedMemory:
    return env.successors.try_clone()


def dependent(var capture: Capture, var value: Value) -> Blocking:
    var services, unused, fail = capture^.into_parts()
    _ = services._unsafe_mut_pointer()[].factories.fetch_add(1)
    return blocking_graph(Capture(services^, value.number, fail))


comptime Composite = PreparedThenBind[
    Left, Blocking, Capture, successor_pool, dependent, capacity
]


struct Work:
    pass


struct Recipes:
    pass


struct Successors:
    pass


struct Constrained:
    pass


def environment() raises -> Environment:
    var execution = Effect[
        Output, Problem, Environment
    ].prepared_blocking_execution_layout[
        Capture, Job, prepare, finish, cleanup
    ]()
    execution = execution.maximum(
        Effect[Output, Problem, Environment].prepared_graph_execution_layout[
            Blocking
        ]()
    )
    execution = execution.maximum(
        Effect[Output, Problem, Environment].prepared_graph_execution_layout[
            Composite
        ]()
    )
    execution = execution.maximum(MAXCPUProvider[1].control_layout()).maximum(
        MemoryLayout.of[Services]()
    )
    var recipe = Effect[
        Output, Problem, Environment
    ].prepared_graph_recipe_layout[Capture, Blocking, blocking_graph]()
    var successor = Effect[
        Output, Problem, Environment
    ].prepared_successor_recipe_layout[Blocking]()
    var work_shape = Partition[Work](
        128, execution.size(), alignment=execution.alignment()
    )
    var recipe_shape = Partition[Recipes](
        4, recipe.size(), alignment=recipe.alignment()
    )
    var successor_shape = Partition[Successors](
        1, successor.size(), alignment=successor.alignment()
    )
    var constrained_shape = Partition[Constrained](
        1, execution.size(), alignment=execution.alignment()
    )
    var alignment = max(
        64,
        max(
            execution.alignment(),
            max(recipe.alignment(), successor.alignment()),
        ),
    )
    var bytes = _checked_add(
        PreparedMemory.storage_bytes(0, 0, alignment),
        work_shape.storage_bytes(),
    )
    bytes = _checked_add(bytes, recipe_shape.storage_bytes())
    bytes = _checked_add(bytes, successor_shape.storage_bytes())
    bytes = _checked_add(bytes, constrained_shape.storage_bytes())
    bytes = _checked_add(bytes, 4 * alignment)
    var plan = MemoryPlan(bytes, alignment=alignment)
    var work = plan.partition(work_shape)
    var recipes = plan.partition(recipe_shape)
    var successors = plan.partition(successor_shape)
    var constrained = plan.partition(constrained_shape)
    var sealed = plan^.seal()
    var memory = work.select(RegionKey[Work]()).try_clone()
    var services = (
        memory.reserve[Services]()
        .initialize(
            Services(Atomic(0), Atomic(0), Atomic(0), Atomic(0), Atomic(0))
        )
        .share()
    )
    var contexts: Array[DeviceContext.CPU, 1] = [DeviceContext.CPU(api="cpu")]
    var provider = MAXCPUProvider[1](contexts^, memory)
    var result = Environment(
        memory^,
        recipes.select(RegionKey[Recipes]()).try_clone(),
        successors.select(RegionKey[Successors]()).try_clone(),
        constrained.select(RegionKey[Constrained]()).try_clone(),
        services^,
        provider^,
        2,
    )
    _ = sealed^
    return result^


def direct(fail: Bool) raises:
    var env = environment()
    var capture = Capture(env.services.try_clone(), 21, fail)
    var attempts = env.frames.usage().attempts
    _ = Effect[Output, Problem, Environment].prepared_blocking_execution_layout[
        Capture, Job, prepare, finish, cleanup
    ]()
    assert_equal(env.frames.usage().attempts, attempts)
    var description = blocking_graph(capture^)
    var construction = EffectConstruction[Problem, Environment](
        env.frames.try_clone(), capacity
    )
    var program = lower(description^, construction)
    assert_equal(env.services.value().preparations.load(), 0)
    assert_equal(env.services.value().jobs.load(), 0)
    var number = 0
    var code = 0
    try:
        number = program.run(env, Policy()).take().number
    except failure:
        code = failure.code
    assert_equal(code, 17 if fail else 0)
    assert_equal(number, 0 if fail else 44)
    assert_equal(env.services.value().preparations.load(), 1)
    assert_equal(env.services.value().jobs.load(), 1)


def admission_refusal() raises:
    var env = environment()
    var occupied = env.constrained.allocate_bytes(1)
    var context = RunContext()
    var code = 0
    try:
        var admitted = Blocking.admit(env.constrained, env, context)
        _ = admitted^
    except failure:
        var mapped = classify[Policy](failure^, Policy())
        code = mapped.code
    assert_equal(code, 1000 + MemoryError.NoSlot)
    assert_equal(env.services.value().preparations.load(), 0)
    assert_equal(env.services.value().jobs.load(), 0)
    _ = occupied^


def successor() raises:
    var env = environment()
    var description = Composite(
        Left(20), Capture(env.services.try_clone(), 0, False)
    )
    var construction = EffectConstruction[Problem, Environment](
        env.frames.try_clone(), capacity
    )
    var program = lower(description^, construction)
    assert_equal(env.services.value().factories.load(), 0)
    assert_equal(env.services.value().preparations.load(), 0)
    var number = 0
    try:
        number = program.run(env, Policy()).take().number
    except failure:
        _ = failure^
        raise Error("prepared blocking successor failed")
    assert_equal(number, 44)
    assert_equal(env.services.value().left.load(), 1)
    assert_equal(env.services.value().factories.load(), 1)
    assert_equal(env.services.value().preparations.load(), 1)
    assert_equal(env.services.value().jobs.load(), 1)
    assert_equal(env.successors.usage().active, 0)


def main() raises:
    comptime assert conforms_to(Environment, HasMAXBlockingProvider)
    comptime assert not conforms_to(Environment, HasMAXCPUProvider)
    comptime assert not conforms_to(Output, Copyable)
    comptime assert not conforms_to(Problem, Copyable)
    direct(False)
    direct(True)
    admission_refusal()
    successor()
    cancellation_before_start()
    queued_interrupt()


def admit(env: Environment, context: RunContext) raises -> Blocking.Admission:
    try:
        return Blocking.admit(env.frames, env, context)
    except failure:
        _ = failure^
        raise Error("normal prepared blocking admission refused")


def cancellation_before_start() raises:
    var env = environment()
    var context = RunContext()
    var before = env.frames.usage().active
    var admission = admit(env, context)
    context.request_cancel()
    var description = blocking_graph(
        Capture(env.services.try_clone(), 21, False)
    )
    var operation = description^.start(admission^, env, context)
    assert_equal(env.services.value().preparations.load(), 0)
    var terminal = operation.poll(context)
    assert_true(Bool(terminal))
    var interrupted = False
    try:
        _ = terminal.take()^.take()
    except failure:
        interrupted = failure.is_interrupted()
    assert_true(interrupted)
    assert_equal(env.services.value().preparations.load(), 0)
    assert_equal(env.services.value().jobs.load(), 0)
    assert_equal(env.frames.usage().active, before)


def queued_interrupt() raises:
    var env = environment()
    var context = RunContext()
    var before = env.frames.usage().active
    var admission = admit(env, context)
    var description = blocking_graph(
        Capture(env.services.try_clone(), 21, False)
    )
    var operation = description^.start(admission^, env, context)
    assert_equal(env.services.value().preparations.load(), 1)
    assert_equal(env.services.value().jobs.load(), 0)
    operation.request_interrupt()
    assert_true(not context.interrupted())
    var terminal = operation.poll(context)
    assert_true(Bool(terminal))
    var interrupted = False
    try:
        _ = terminal.take()^.take()
    except failure:
        interrupted = failure.is_interrupted()
    assert_true(interrupted)
    assert_equal(env.services.value().jobs.load(), 0)
    assert_equal(env.services.value().cleanup.load(), 1)
    assert_equal(env.frames.usage().active, before)
