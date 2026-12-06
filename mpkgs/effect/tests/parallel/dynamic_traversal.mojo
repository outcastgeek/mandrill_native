"""Runtime-sized MAX traversal keeps bounded workers and ordered affine inputs."""
from std.atomic import Atomic
from std.time import monotonic, sleep
from std.testing import assert_equal, assert_true
from max.gpu.host import DeviceContext
from effect.core.computation import Effect, EffectConstruction, EffectIterator
from effect.core.outcome import (
    Outcome,
    FailureReason,
    FailurePolicy,
    Refusal,
    ProviderFailure,
    Defect,
    Finalization,
    LibraryDefect,
)
from effect.memory.storage import (
    PreparedMemory,
    MemoryPlan,
    MemoryError,
    SharedSlot,
)
from effect.memory.buffer import PreparedValues
from effect.memory.frames import RunFrames
from effect.memory.cleanup import PreparedCleanupPool, PreparedCleanupConfig
from effect.runtime.poll import PendingOperation, RunContext
from effect.runtime.parallel import PositiveWidth
from effect.runtime.max_cpu import MAXCPUProvider, HasMAXTaskProvider
from effect.runtime.shared_fork import HasTaskEnvironment
from effect.scope.execution import PreparedScopedExecution
from effect.scope.prepared import PreparedScopePool, PreparedScopeLimits
from effect.runtime.traversal.source import _Values
from effect.runtime.traversal.coordinator import _Capture, _Traversal
from effect.runtime.traversal.api import (
    for_each_concurrent_shared,
    for_each_concurrent_queue,
)


@fieldwise_init
struct Counts(Movable):
    var mapped: Atomic[Int64]
    var entered: Atomic[Int64]
    var active: Atomic[Int64]
    var maximum: Atomic[Int64]
    var second_finished: Atomic[Int64]
    var first_finished: Atomic[Int64]
    var input_drops: Atomic[Int64]
    var environments: Atomic[Int64]
    var mapping_start: Atomic[Int64]
    var mapping_serial: Atomic[Int64]


@fieldwise_init
struct Env(HasMAXTaskProvider, HasTaskEnvironment):
    comptime task_width = 2
    var records: PreparedMemory
    var provider: MAXCPUProvider[2]
    var counts: SharedSlot[Counts]

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.records

    def task_provider(ref self) -> ref[self] MAXCPUProvider[2]:
        return self.provider

    def task_environment(self) raises MemoryError -> Self:
        _ = self.counts._unsafe_mut_pointer()[].environments.fetch_add(1)
        return Self(
            self.records.try_clone(),
            self.provider.try_clone(),
            self.counts.try_clone(),
        )


def project(env: Env) raises MemoryError -> Env:
    return env.task_environment()


@fieldwise_init
struct Input(Movable):
    var number: Int
    var counts: SharedSlot[Counts]

    def __deinit__(deinit self):
        _ = self.counts._unsafe_mut_pointer()[].input_drops.fetch_add(1)


@fieldwise_init
struct Inputs(EffectIterator):
    comptime Item = Input
    var values: PreparedValues[Input]

    def next(mut self) -> Optional[Input]:
        return self.values.pop_front()


@fieldwise_init
struct Output(Movable):
    var number: Int


@fieldwise_init
struct Request(Movable):
    var number: Int
    var counts: SharedSlot[Counts]


@fieldwise_init
struct Child(PendingOperation):
    comptime A = Output
    comptime E = FailureReason[Int]
    var number: Int
    var counts: SharedSlot[Counts]
    var entered: Bool
    var yielded: Bool

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Output, Self.E]]:
        var gate = self.counts._unsafe_mut_pointer()
        if context.interrupted():
            if self.entered:
                _ = gate[].active.fetch_sub(1)
                self.entered = False
            return Outcome[Output, Self.E].failure(Self.E.interrupted())
        if not self.entered:
            self.entered = True
            var live = gate[].active.fetch_add(1) + 1
            var maximum = gate[].maximum.load()
            while live > maximum:
                if gate[].maximum.compare_exchange(maximum, live):
                    break
            _ = gate[].entered.fetch_add(1)
        if not self.yielded:
            self.yielded = True
            return None
        if self.number == 0 and gate[].second_finished.load() == 0:
            return None
        if self.number == 1:
            gate[].second_finished.store(1)
        var unclaimed = Int64(-1)
        _ = gate[].first_finished.compare_exchange(
            unclaimed, Int64(self.number)
        )
        _ = gate[].active.fetch_sub(1)
        return Outcome[Output, Self.E].success(Output(self.number * 2))

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.interrupted()


def make_child(
    request: Request, mut env: Env, context: RunContext
) raises MemoryError -> Child:
    return Child(request.number, request.counts.try_clone(), False, False)


def map_input(
    counts: SharedSlot[Counts],
    input: Input,
    storage: EffectConstruction[Int, Env],
) -> Effect[Output, Int, Env]:
    _ = counts._unsafe_mut_pointer()[].mapped.fetch_add(1)
    if input.number == 0:
        var target = counts.value().mapping_start.load() + 2
        var deadline = monotonic() + 5_000_000_000
        while counts.value().mapped.load() < target and monotonic() < deadline:
            sleep(0.000001)
        if counts.value().mapped.load() < target:
            counts._unsafe_mut_pointer()[].mapping_serial.store(1)
    try:
        return Effect[Output, Int, Env].pending_reason_with_storage[
            Request, Child, make_child
        ](storage, Request(input.number, counts.try_clone()))
    except error:
        return Effect[Output, Int, Env].construction_refused(storage, error^)


def map_owned(
    counts: SharedSlot[Counts],
    var input: Input,
    storage: EffectConstruction[Int, Env],
) -> Effect[Output, Int, Env]:
    return map_input(counts, input, storage)


struct Policy(Copyable, FailurePolicy):
    comptime E = Int

    def __init__(out self):
        pass

    def refusal(self, var reason: Refusal) -> Int:
        return 90

    def interruption(self) -> Int:
        return 91

    def provider_failure(self, reason: ProviderFailure) -> Int:
        return 100 + reason.code

    def defect(self, var reason: Defect) -> Int:
        return 200 + reason.code

    def finalization(self, var reason: Finalization[Int]) -> Int:
        return 300


def capacity(error: MemoryError) -> Int:
    return -error.code


def success[T: Movable & Deinitable](var result: Outcome[T, Int]) raises -> T:
    try:
        return result^.take()
    except:
        raise Error("expected ordered dynamic traversal success")


def inputs(
    count: Int, memory: PreparedMemory, counts: SharedSlot[Counts]
) raises MemoryError -> PreparedValues[Input]:
    var values = PreparedValues[Input](memory, count)
    for index in range(count):
        values.append(Input(index, counts.try_clone()))
    return values^


def execution(
    plan: MemoryPlan,
    work: PreparedMemory,
    registrations: Int = 2,
) raises MemoryError -> PreparedScopedExecution[Int]:
    var cleanup = PreparedCleanupConfig[Int].new(
        PreparedCleanupPool[Int].prepare(plan, 32, 8), PreparedMemory(64, 16384)
    )
    var scopes = PreparedScopePool[Int].prepare(
        plan,
        2,
        PreparedScopeLimits(registrations, 0),
        PreparedMemory(128, 16384),
    )
    scopes = scopes^.with_cleanup(cleanup^)
    var frames = RunFrames(work.try_clone(), PreparedMemory(256, 16384))
    return PreparedScopedExecution[Int].try_new(scopes, frames)


def verify(values: PreparedValues[Output], count: Int) raises:
    assert_equal(len(values), count)
    for index in range(count):
        assert_equal(values.get(index).number, index * 2)


def reset_order(counts: SharedSlot[Counts]):
    counts._unsafe_mut_pointer()[].second_finished.store(0)
    counts._unsafe_mut_pointer()[].first_finished.store(-1)
    counts._unsafe_mut_pointer()[].mapping_start.store(
        counts.value().mapped.load()
    )


def exercise(
    mut env: Env,
    storage: EffectConstruction[Int, Env],
    execution: PreparedScopedExecution[Int],
    count: Int,
    bound: Int = 2,
) raises:
    var width = PositiveWidth(bound)
    var source = (
        env.records.reserve[PreparedValues[Input]]()
        .initialize(inputs(count, env.records, env.counts))
        .share()
    )
    var shared = for_each_concurrent_shared[
        Input, Output, Int, Env, SharedSlot[Counts], map_input, project
    ](storage, execution, width, source.try_clone(), env.counts.try_clone())
    assert_equal(env.counts.value().mapped.load(), 0)
    assert_equal(env.provider.submitted(), 0)
    var ordered = success(shared.run(env, Policy()))
    verify(ordered, count)
    assert_equal(len(source.value()), count)
    assert_equal(env.counts.value().first_finished.load(), 1)
    assert_equal(env.counts.value().active.load(), 0)
    assert_equal(env.counts.value().mapping_serial.load(), 0)
    assert_true(env.counts.value().maximum.load() <= Int64(width.value()))
    assert_equal(env.counts.value().mapped.load(), Int64(count))
    assert_equal(env.counts.value().input_drops.load(), 0)
    _ = ordered^
    reset_order(env.counts)
    var repeated = success(shared.run(env, Policy()))
    verify(repeated, count)
    _ = repeated^
    _ = shared^
    _ = source^
    assert_equal(env.counts.value().input_drops.load(), Int64(count))
    reset_order(env.counts)
    var before_queue = env.counts.value().mapped.load()
    var queue = for_each_concurrent_queue[
        Inputs, Output, Int, Env, SharedSlot[Counts], map_owned, project
    ](
        storage,
        execution,
        width,
        count,
        Inputs(inputs(count, env.records, env.counts)),
        env.counts.try_clone(),
    )
    assert_equal(env.counts.value().mapped.load(), before_queue)
    var owned = success(queue.run(env, Policy()))
    verify(owned, count)
    assert_equal(env.counts.value().mapped.load(), before_queue + Int64(count))
    assert_equal(env.counts.value().input_drops.load(), Int64(count * 2))
    assert_equal(env.counts.value().active.load(), 0)
    assert_equal(env.counts.value().mapping_serial.load(), 0)
    assert_true(env.counts.value().maximum.load() <= Int64(width.value()))


def empty(
    mut env: Env,
    storage: EffectConstruction[Int, Env],
    execution: PreparedScopedExecution[Int],
) raises:
    var before_submitted = env.provider.submitted()
    var before_environments = env.counts.value().environments.load()
    var before_mapped = env.counts.value().mapped.load()
    var source = (
        env.records.reserve[PreparedValues[Input]]()
        .initialize(PreparedValues[Input]())
        .share()
    )
    var recipe = for_each_concurrent_shared[
        Input, Output, Int, Env, SharedSlot[Counts], map_input, project
    ](storage, execution, PositiveWidth(2), source^, env.counts.try_clone())
    assert_equal(env.provider.submitted(), before_submitted)
    var result = success(recipe.run(env, Policy()))
    assert_equal(len(result), 0)
    assert_equal(env.provider.submitted(), before_submitted)
    assert_equal(env.counts.value().environments.load(), before_environments)
    assert_equal(env.counts.value().mapped.load(), before_mapped)


def prestart(
    mut env: Env,
    storage: EffectConstruction[Int, Env],
    execution: PreparedScopedExecution[Int],
    count: Int,
    cancel: Bool,
) raises:
    comptime Source = _Values[
        Input, Output, Int, Env, SharedSlot[Counts], map_input
    ]
    comptime Operation = _Traversal[Source, project]
    var values = (
        env.records.reserve[PreparedValues[Input]]()
        .initialize(inputs(count, env.records, env.counts))
        .share()
    )
    var capture = (
        env.records.reserve[SharedSlot[Counts]]()
        .initialize(env.counts.try_clone())
        .share()
    )
    var source = (
        env.records.reserve[Source]()
        .initialize(Source(values^, capture^))
        .share()
    )
    var scope = execution.scopes.checkout(application=env.records)
    var context = RunContext()
    var operation = Operation.make(
        _Capture[Source](
            source^, scope.handle(), storage.try_clone(), PositiveWidth(2)
        ),
        env,
        context,
    )
    var mapped = env.counts.value().mapped.load()
    var environments = env.counts.value().environments.load()
    var submitted = env.provider.submitted()
    if cancel:
        operation.request_interrupt()
    # Match driver retirement after construction but before its first poll.
    var reason = operation.settle_driver_loss()
    var code = reason.visit(
        lambda (error: Int) -> Int: -1,
        lambda (error: Refusal) -> Int: -2,
        lambda () -> Int: 91,
        lambda (error: ProviderFailure) -> Int: -3,
        lambda (error: Defect) -> Int: error.code,
        lambda (error: Finalization[Int]) -> Int: -4,
    )
    assert_equal(
        code,
        91 if cancel else Defect.library(LibraryDefect.RunDriverDropped).code,
    )
    assert_equal(env.counts.value().mapped.load(), mapped)
    assert_equal(env.counts.value().environments.load(), environments)
    assert_equal(env.provider.submitted(), submitted)


def configured(plan: MemoryPlan, bound: Int = 2) raises:
    var memory = PreparedMemory(512, 16384)
    var counts = (
        memory.reserve[Counts]()
        .initialize(
            Counts(
                Atomic(Int64(0)),
                Atomic(Int64(0)),
                Atomic(Int64(0)),
                Atomic(Int64(0)),
                Atomic(Int64(0)),
                Atomic(Int64(-1)),
                Atomic(Int64(0)),
                Atomic(Int64(0)),
                Atomic(Int64(0)),
                Atomic(Int64(0)),
            )
        )
        .share()
    )
    var contexts: Array[DeviceContext.CPU, 2] = [
        DeviceContext.CPU(api="cpu"),
        DeviceContext.CPU(api="cpu"),
    ]
    var env = Env(
        memory.try_clone(), MAXCPUProvider[2](contexts^, memory), counts^
    )
    var construction = EffectConstruction[Int, Env](
        PreparedMemory(128, 16384), capacity
    )
    var scoped = execution(plan, env.records, bound)
    assert_true(scoped.frames.work().same_backing(env.memory()))
    var runtime_count = 7
    exercise(env, construction, scoped, runtime_count, bound)
    empty(env, construction, scoped)
    prestart(env, construction, scoped, 0, False)
    prestart(env, construction, scoped, runtime_count, True)


def main() raises:
    var plan = MemoryPlan(32 * 1024 * 1024)
    configured(plan)
    configured(plan, 3)
