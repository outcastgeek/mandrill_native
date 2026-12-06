"""Owned scoped MAX services and move-only dependency loader fixtures."""
from std.atomic import Atomic
from std.collections import Array
from max.gpu.host import DeviceContext
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from effect.core.computation import Effect, HasMemory, _GraphState
from effect.core.outcome import (
    Outcome,
    FailureReason,
    PrimaryOutcome,
    Defect,
    LibraryDefect,
)
from effect.memory.storage import (
    PreparedMemory,
    MemoryPlan,
    Partition,
    RegionKey,
    SharedSlot,
    MemoryError,
)
from effect.memory.buffer import PreparedValues
from effect.runtime.max_cpu import MAXCPUProvider, HasMAXTaskProvider
from effect.runtime.poll import PendingOperation, RunContext
from effect.scope.owner import ScopeOwner, HasScope, ScopeFinalization
from effect.time.schedule import Clock, HasClock, Duration
from effect.cache.shared import SharedValue
from effect.cache.dependency.errors import DependencyCacheError

comptime Domain = DependencyCacheError[Int]


@fieldwise_init
struct Payload(Movable):
    var number: Int


struct Stats(Movable):
    var factories: Atomic[Int64]
    var loads: Atomic[Int64]
    var allow: Atomic[Int64]
    var interrupts: Atomic[Int64]
    var now_ms: Atomic[Int64]

    def __init__(out self):
        self.factories = Atomic[Int64](0)
        self.loads = Atomic[Int64](0)
        self.allow = Atomic[Int64](1)
        self.interrupts = Atomic[Int64](0)
        self.now_ms = Atomic[Int64](0)


@fieldwise_init
struct SelectedClock(Clock):
    var stats: SharedSlot[Stats]

    def now(self) -> Duration:
        return Duration.from_milliseconds(
            UInt64(self.stats.value().now_ms.load())
        )


@fieldwise_init
struct Business(HasMemory):
    var frames: PreparedMemory
    var stats: SharedSlot[Stats]

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames


@fieldwise_init
struct Services(HasClock, HasMAXTaskProvider, HasMemory):
    comptime ClockType = SelectedClock
    comptime task_width = 2
    var frames: PreparedMemory
    var business: PreparedMemory
    var recipes: PreparedMemory
    var selected_clock: SelectedClock
    var selected_tasks: MAXCPUProvider[2]
    var stats: SharedSlot[Stats]

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames

    def clock(ref self) -> ref[self] SelectedClock:
        return self.selected_clock

    def task_provider(ref self) -> ref[self] MAXCPUProvider[2]:
        return self.selected_tasks


@fieldwise_init
struct Environment(HasMemory, HasScope):
    comptime E = SharedValue[Domain]
    var frames: PreparedMemory
    var owner: ScopeOwner[SharedValue[Domain]]
    var service: PreparedMemory
    var business: PreparedMemory
    var recipes: PreparedMemory
    var selected_tasks: MAXCPUProvider[2]
    var stats: SharedSlot[Stats]

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames

    def scope(ref self) -> ref[self] ScopeOwner[SharedValue[Domain]]:
        return self.owner


struct RunFrames:
    pass


struct ServiceFrames:
    pass


struct BusinessFrames:
    pass


struct RecipeFrames:
    pass


struct Counters:
    pass


def make_environment(plan: MemoryPlan) raises -> Environment:
    var frames = plan.partition(Partition[RunFrames](256, 16384))
    var services = plan.partition(Partition[ServiceFrames](256, 16384))
    var business = plan.partition(Partition[BusinessFrames](256, 16384))
    var recipes = plan.partition(Partition[RecipeFrames](512, 8192))
    var counters = plan.partition(Partition[Counters](1, 512))
    var stats = (
        counters.select(RegionKey[Counters]())
        .reserve[Stats]()
        .initialize(Stats())
        .share()
    )
    var contexts: Array[DeviceContext.CPU, 2] = [
        DeviceContext.CPU(api="cpu"),
        DeviceContext.CPU(api="cpu"),
    ]
    var tasks = MAXCPUProvider[2](
        contexts^, services.select(RegionKey[ServiceFrames]())
    )
    return Environment(
        frames.select(RegionKey[RunFrames]()).try_clone(),
        ScopeOwner[SharedValue[Domain]](suspending_releases=True),
        services.select(RegionKey[ServiceFrames]()).try_clone(),
        business.select(RegionKey[BusinessFrames]()).try_clone(),
        recipes.select(RegionKey[RecipeFrames]()).try_clone(),
        tasks^,
        stats^,
    )


def retain_services(environment: Environment) raises MemoryError -> Services:
    return Services(
        environment.service.try_clone(),
        environment.business.try_clone(),
        environment.recipes.try_clone(),
        SelectedClock(environment.stats.try_clone()),
        environment.selected_tasks.try_clone(),
        environment.stats.try_clone(),
    )


def make_business(services: Services) raises MemoryError -> Business:
    return Business(services.business.try_clone(), services.stats.try_clone())


comptime Loaded = Tuple[Payload, PreparedValues[Int]]


struct Loading(PendingOperation):
    comptime A = Loaded
    comptime E = FailureReason[Int]
    var key: Int
    var memory: PreparedMemory
    var stats: SharedSlot[Stats]
    var started: Bool
    var interrupted: Bool

    def __init__(
        out self,
        key: Int,
        var memory: PreparedMemory,
        var stats: SharedSlot[Stats],
    ):
        self.key = key
        self.memory = memory^
        self.stats = stats^
        self.started = False
        self.interrupted = False

    def request_interrupt(mut self):
        if not self.interrupted:
            _ = self.stats._unsafe_mut_pointer()[].interrupts.fetch_add(1)
        self.interrupted = True

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Loaded, Self.E]]:
        if not self.started:
            _ = self.stats._unsafe_mut_pointer()[].loads.fetch_add(1)
            self.started = True
        if context.interrupted():
            self.request_interrupt()
        if self.interrupted:
            return Outcome[Loaded, Self.E].failure(Self.E.interrupted())
        if self.stats.value().allow.load() == 0:
            return None
        if self.key < 0:
            return Outcome[Loaded, Self.E].failure(Self.E.expected(-self.key))
        try:
            var count = 0 if self.key == 0 else (3 if self.key == 99 else 1)
            var dependencies = PreparedValues[Int](self.memory, count)
            for position in range(count):
                dependencies.append(self.key * 10 + position)
            return Outcome[Loaded, Self.E].success(
                (Payload(self.key * 10), dependencies^)
            )
        except error:
            return Outcome[Loaded, Self.E].failure(Self.E.expected(-error.code))


def loading(
    key: Int, mut environment: Business, context: RunContext
) raises MemoryError -> Loading:
    return Loading(
        key, environment.frames.try_clone(), environment.stats.try_clone()
    )


def memory_code(error: MemoryError) -> Int:
    return -error.code


def load_number(
    key: Int, recipes: PreparedMemory, stats: SharedSlot[Stats]
) -> Effect[Loaded, Int, Business]:
    _ = stats._unsafe_mut_pointer()[].factories.fetch_add(1)
    try:
        var memory = recipes.try_clone()
        return Effect[Loaded, Int, Business].pending_reason_fallible[
            Int, Loading, loading, memory_code
        ](key, memory)
    except error:
        return Effect[Loaded, Int, Business].refused(error^)


def run[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](recipe: Effect[A, E, R], mut environment: R) -> Outcome[A, FailureReason[E]]:
    var graph = _GraphState[A, E, R]()
    var context = RunContext()
    while True:
        if case .some(var terminal) = graph._unsafe_poll(
            recipe, environment, context
        ):
            return terminal^


def success[
    A: Movable & Deinitable, E: Movable & Deinitable
](var outcome: Outcome[A, FailureReason[E]]) raises -> A:
    try:
        return outcome^.take()
    except reason:
        raise Error("expected successful dependency cache effect")


def expected[
    A: Movable & Deinitable, E: Movable & Deinitable
](var outcome: Outcome[A, FailureReason[E]]) raises -> E:
    try:
        _ = outcome^.take()
    except reason:
        try:
            return reason^.take_expected()
        except preserved:
            raise Error("expected typed dependency cache failure")
    raise Error("expected failed dependency cache effect")


def close_scope(
    mut environment: Environment,
) -> ScopeFinalization[SharedValue[Domain]]:
    var report = ScopeFinalization[SharedValue[Domain]](
        PrimaryOutcome[SharedValue[Domain]].succeeded()
    )
    var context = RunContext()
    while not environment.owner.poll_close(report, context):
        pass
    return report^


def payload_number(value: Payload) -> Int:
    return value.number


def error_facts(value: Domain) -> Tuple[Int, Int, Int]:
    return (value.kind(), value.maximum(), value.observed())


def error_load(value: Domain) -> Int:
    return value.with_load(lambda (number: Int) -> Int: number).or_else(-1)


def equal(left: Int, right: Int) -> Bool:
    return left == right


def keep(error: Int) -> Bool:
    return error > 0


from effect.cache.dependency.prepared_values import PreparedDependencyWriter
from effect.scope.finalization import ensuring

comptime Written = Tuple[Payload, PreparedDependencyWriter[Int]]


@fieldwise_init
struct PreparedInput(Movable, UnsafeAuditedCapture):
    var key: Int
    var writer: Optional[PreparedDependencyWriter[Int]]
    var stats: SharedSlot[Stats]

    @staticmethod
    def audit_capture():
        require_owned_capture[PreparedDependencyWriter[Int]]()
        require_owned_capture[SharedSlot[Stats]]()


@fieldwise_init
struct Writing(PendingOperation):
    comptime A = Written
    comptime E = FailureReason[Int]
    var key: Int
    var writer: Optional[PreparedDependencyWriter[Int]]
    var stats: SharedSlot[Stats]
    var started: Bool
    var interrupted: Bool

    def request_interrupt(mut self):
        if not self.interrupted:
            _ = self.stats._unsafe_mut_pointer()[].interrupts.fetch_add(1)
        self.interrupted = True

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Written, Self.E]]:
        if not self.started:
            _ = self.stats._unsafe_mut_pointer()[].loads.fetch_add(1)
            self.started = True
        if self.interrupted or context.interrupted():
            return Outcome[Written, Self.E].failure(Self.E.interrupted())
        if self.stats.value().allow.load() == 0:
            return None
        if self.key < 0:
            return Outcome[Written, Self.E].failure(Self.E.expected(-self.key))
        if not self.writer:
            return Outcome[Written, Self.E].failure(Self.E.expected(-109))
        var writer = self.writer.take()
        var count = 0 if self.key == 0 else (3 if self.key == 99 else 1)
        for offset in range(count):
            try:
                writer.push(self.key * 10 + offset)
            except error:
                # The library validates the returned writer's recorded refusal.
                _ = error^
        return Outcome[Written, Self.E].success(
            (Payload(self.key * 10), writer^)
        )


def writing(
    input: SharedSlot[PreparedInput],
    mut environment: Business,
    context: RunContext,
) raises MemoryError -> Writing:
    return Writing(
        input.value().key,
        input._unsafe_mut_pointer()[].writer.take(),
        input.value().stats.try_clone(),
        False,
        False,
    )


def load_writer(
    key: Int,
    var writer: PreparedDependencyWriter[Int],
    recipes: PreparedMemory,
    stats: SharedSlot[Stats],
) -> Effect[Written, Int, Business]:
    _ = stats._unsafe_mut_pointer()[].factories.fetch_add(1)
    try:
        var memory = recipes.try_clone()
        var input = (
            memory.reserve[PreparedInput]()
            .initialize(PreparedInput(key, writer^, stats.try_clone()))
            .share()
        )
        var body = Effect[Written, Int, Business].pending_reason_fallible[
            SharedSlot[PreparedInput], Writing, writing, memory_code
        ](input^, memory)
        if key == 42:
            var cleanup = Effect[NoneType, Int, Business].fail[memory_code](
                83, memory
            )
            return ensuring[Written, Int, Business, memory_code](
                body^, cleanup^, memory
            )
        return body^
    except error:
        return Effect[Written, Int, Business].refused(error^)
