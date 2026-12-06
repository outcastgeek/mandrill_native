"""Owned weak-key, payload and scoped MAX environment for public consumers."""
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
from effect.runtime.max_cpu import MAXCPUProvider, HasMAXTaskProvider
from effect.runtime.poll import PendingOperation, RunContext
from effect.scope.owner import ScopeOwner, HasScope, ScopeFinalization
from effect.time.schedule import Clock, HasClock, Duration
from effect.cache.shared import SharedValue


@fieldwise_init
struct Key(Movable):
    var label: Int


struct Stats(Movable):
    var factories: Atomic[Int64]
    var loads: Atomic[Int64]
    var allow: Atomic[Int64]
    var interrupts: Atomic[Int64]
    var drops: Atomic[Int64]

    def __init__(out self):
        self.factories = Atomic[Int64](0)
        self.loads = Atomic[Int64](0)
        self.allow = Atomic[Int64](1)
        self.interrupts = Atomic[Int64](0)
        self.drops = Atomic[Int64](0)


@fieldwise_init
struct Payload(Movable):
    var number: Int
    var stats: SharedSlot[Stats]
    var key: Optional[SharedValue[Key]]

    def __deinit__(deinit self):
        _ = self.stats._unsafe_mut_pointer()[].drops.fetch_add(1)


@fieldwise_init
struct SelectedClock(Clock):
    def now(self) -> Duration:
        return Duration()


@fieldwise_init
struct Services(HasClock, HasMAXTaskProvider, HasMemory):
    comptime ClockType = SelectedClock
    comptime task_width = 2
    var frames: PreparedMemory
    var selected_clock: SelectedClock
    var tasks: MAXCPUProvider[2]

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames

    def clock(ref self) -> ref[self] SelectedClock:
        return self.selected_clock

    def task_provider(ref self) -> ref[self] MAXCPUProvider[2]:
        return self.tasks


@fieldwise_init
struct Environment(HasMemory, HasScope):
    comptime E = SharedValue[Int]
    var frames: PreparedMemory
    var owner: ScopeOwner[SharedValue[Int]]
    var service: PreparedMemory
    var recipes: PreparedMemory
    var tasks: MAXCPUProvider[2]
    var stats: SharedSlot[Stats]

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames

    def scope(ref self) -> ref[self] ScopeOwner[SharedValue[Int]]:
        return self.owner


struct RunFrames:
    pass


struct ServiceFrames:
    pass


struct RecipeFrames:
    pass


struct Counters:
    pass


def make_environment(plan: MemoryPlan) raises -> Environment:
    var frames = plan.partition(Partition[RunFrames](512, 16384))
    var services = plan.partition(Partition[ServiceFrames](256, 16384))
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
        ScopeOwner[SharedValue[Int]](suspending_releases=True),
        services.select(RegionKey[ServiceFrames]()).try_clone(),
        recipes.select(RegionKey[RecipeFrames]()).try_clone(),
        tasks^,
        stats^,
    )


def retain_services(environment: Environment) raises MemoryError -> Services:
    return Services(
        environment.service.try_clone(),
        SelectedClock(),
        environment.tasks.try_clone(),
    )


@fieldwise_init
struct Business(HasMemory):
    var frames: PreparedMemory
    var recipes: PreparedMemory
    var stats: SharedSlot[Stats]

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames


def make_business(environment: Environment) raises MemoryError -> Business:
    return Business(
        environment.frames.try_clone(),
        environment.recipes.try_clone(),
        environment.stats.try_clone(),
    )


def retain_business(environment: Business) raises MemoryError -> Business:
    return Business(
        environment.frames.try_clone(),
        environment.recipes.try_clone(),
        environment.stats.try_clone(),
    )


@fieldwise_init
struct LoadInput(Movable, UnsafeAuditedCapture):
    var number: Int
    var key: Optional[SharedValue[Key]]

    @staticmethod
    def audit_capture():
        require_owned_capture[SharedValue[Key]]()


@fieldwise_init
struct Loading(PendingOperation):
    comptime A = Payload
    comptime E = FailureReason[Int]
    var number: Int
    var stats: SharedSlot[Stats]
    var key: Optional[SharedValue[Key]]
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
    ) -> Optional[Outcome[Payload, Self.E]]:
        if not self.started:
            _ = self.stats._unsafe_mut_pointer()[].loads.fetch_add(1)
            self.started = True
        if context.interrupted():
            self.request_interrupt()
        if self.interrupted:
            return Outcome[Payload, Self.E].failure(Self.E.interrupted())
        if self.stats.value().allow.load() == 0:
            return None
        if self.number < 0:
            return Outcome[Payload, Self.E].failure(
                Self.E.expected(-self.number)
            )
        try:
            var key: Optional[SharedValue[Key]] = None
            if self.key:
                key = self.key.value().try_clone()
            return Outcome[Payload, Self.E].success(
                Payload(self.number, self.stats.try_clone(), key^)
            )
        except error:
            return Outcome[Payload, Self.E].failure(
                Self.E.expected(-error.code)
            )


def loading(
    input: LoadInput, mut environment: Business, context: RunContext
) raises MemoryError -> Loading:
    var key: Optional[SharedValue[Key]] = None
    if input.key:
        key = input.key.value().try_clone()
    return Loading(
        input.number, environment.stats.try_clone(), key^, False, False
    )


def memory_code(error: MemoryError) -> Int:
    return -error.code


def load_number(
    number: Int,
    stats: SharedSlot[Stats],
    recipes: PreparedMemory,
    var key: Optional[SharedValue[Key]] = None,
) -> Effect[Payload, Int, Business]:
    _ = stats._unsafe_mut_pointer()[].factories.fetch_add(1)
    try:
        var memory = recipes.try_clone()
        return Effect[Payload, Int, Business].pending_reason_fallible[
            LoadInput, Loading, loading, memory_code
        ](LoadInput(number, key^), memory)
    except error:
        return Effect[Payload, Int, Business].refused(error^)


def run[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](recipe: Effect[A, E, R], mut environment: R) -> Outcome[A, FailureReason[E]]:
    var graph = _GraphState[A, E, R]()
    var context = RunContext()
    while True:
        if case .some(var outcome) = graph._unsafe_poll(
            recipe, environment, context
        ):
            return outcome^


def success[
    A: Movable & Deinitable, E: Movable & Deinitable
](var outcome: Outcome[A, FailureReason[E]]) raises -> A:
    try:
        return outcome^.take()
    except reason:
        raise Error("expected successful weak cache effect")


def expected[
    A: Movable & Deinitable, E: Movable & Deinitable
](var outcome: Outcome[A, FailureReason[E]]) raises -> E:
    try:
        _ = outcome^.take()
    except reason:
        try:
            return reason^.take_expected()
        except preserved:
            raise Error("expected typed weak cache error")
    raise Error("expected weak cache failure")


def close_scope(
    mut environment: Environment,
) -> ScopeFinalization[SharedValue[Int]]:
    var report = ScopeFinalization[SharedValue[Int]](
        PrimaryOutcome[SharedValue[Int]].succeeded()
    )
    var context = RunContext()
    while not environment.owner.poll_close(report, context):
        pass
    return report^


def payload_number(value: Payload) -> Int:
    return value.number


def number(value: Int) -> Int:
    return value


@fieldwise_init
struct Factory(
    Movable, UnsafeAuditedCapture, def() -> Effect[Payload, Int, Business]
):
    var value: Int
    var stats: SharedSlot[Stats]
    var recipes: PreparedMemory
    var key: Optional[SharedValue[Key]]

    @staticmethod
    def audit_capture():
        require_owned_capture[SharedSlot[Stats]]()
        require_owned_capture[PreparedMemory]()
        require_owned_capture[SharedValue[Key]]()

    def __call__(self) -> Effect[Payload, Int, Business]:
        try:
            var key: Optional[SharedValue[Key]] = None
            if self.key:
                key = self.key.value().try_clone()
            return load_number(self.value, self.stats, self.recipes, key^)
        except error:
            return Effect[Payload, Int, Business].refused(error^)


def factory(
    value: Int,
    environment: Business,
    var key: Optional[SharedValue[Key]] = None,
) raises MemoryError -> Factory:
    return Factory(
        value,
        environment.stats.try_clone(),
        environment.recipes.try_clone(),
        key^,
    )
