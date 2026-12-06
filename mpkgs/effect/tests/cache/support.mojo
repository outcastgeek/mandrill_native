"""Selected business, clock and MAX capabilities for cache integration cases."""
from effect.core.computation import Effect, HasMemory, _GraphState
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from effect.core.outcome import Outcome, FailureReason, PrimaryOutcome
from effect.memory.storage import (
    PreparedMemory,
    MemoryPlan,
    Partition,
    RegionKey,
    MemoryError,
    SharedSlot,
)
from effect.cache.entry import EntryKey
from effect.cache.shared import SharedValue
from effect.runtime.max_cpu import HasMAXTaskProvider, MAXCPUProvider
from effect.runtime.poll import PendingOperation, RunContext
from effect.scope.owner import HasScope, ScopeOwner, ScopeFinalization
from effect.time.schedule import Clock, HasClock, Duration
from std.atomic import Atomic
from std.os import abort
from std.collections import Array
from max.gpu.host import DeviceContext


struct Stats(Movable):
    var factories: Atomic[Int64]
    var loads: Atomic[Int64]
    var allow: Atomic[Int64]
    var interrupts: Atomic[Int64]
    var now_ms: Atomic[Int64]
    var memory_refusals: Atomic[Int64]
    var last_memory_code: Atomic[Int64]
    var last_memory_requested: Atomic[Int64]
    var last_memory_available: Atomic[Int64]
    var active_refusals: Atomic[Int64]

    def __init__(out self):
        self.factories = Atomic[Int64](0)
        self.loads = Atomic[Int64](0)
        self.allow = Atomic[Int64](1)
        self.interrupts = Atomic[Int64](0)
        self.now_ms = Atomic[Int64](0)
        self.memory_refusals = Atomic[Int64](0)
        self.last_memory_code = Atomic[Int64](0)
        self.last_memory_requested = Atomic[Int64](0)
        self.last_memory_available = Atomic[Int64](0)
        self.active_refusals = Atomic[Int64](0)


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
    comptime E = SharedValue[Int]
    var frames: PreparedMemory
    var owner: ScopeOwner[SharedValue[Int]]
    var service: PreparedMemory
    var business: PreparedMemory
    var recipes: PreparedMemory
    var selected_tasks: MAXCPUProvider[2]
    var stats: SharedSlot[Stats]

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames

    def scope(ref self) -> ref[self] ScopeOwner[SharedValue[Int]]:
        return self.owner


struct RunFrames:
    pass


struct ServiceFrames:
    pass


struct BusinessFrames:
    pass


struct RecipeFrames:
    pass


struct CounterFrames:
    pass


def make_environment(
    plan: MemoryPlan, cache_owner_limit: Int = Int.max
) raises -> Environment:
    var frames = plan.partition(
        Partition[RunFrames](256, 16384, owner_limit=cache_owner_limit)
    )
    var service = plan.partition(Partition[ServiceFrames](256, 16384))
    var business = plan.partition(Partition[BusinessFrames](256, 16384))
    var recipes = plan.partition(Partition[RecipeFrames](512, 8192))
    var counters = plan.partition(Partition[CounterFrames](1, 512))
    var stats = (
        counters.select(RegionKey[CounterFrames]())
        .reserve[Stats]()
        .initialize(Stats())
        .share()
    )
    var contexts: Array[DeviceContext.CPU, 2] = [
        DeviceContext.CPU(api="cpu"),
        DeviceContext.CPU(api="cpu"),
    ]
    var provider = MAXCPUProvider[2](
        contexts^, service.select(RegionKey[ServiceFrames]())
    )
    return Environment(
        frames.select(RegionKey[RunFrames]()).try_clone(),
        ScopeOwner[SharedValue[Int]](suspending_releases=True),
        service.select(RegionKey[ServiceFrames]()).try_clone(),
        business.select(RegionKey[BusinessFrames]()).try_clone(),
        recipes.select(RegionKey[RecipeFrames]()).try_clone(),
        provider^,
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


@fieldwise_init
struct RefusalCapture(Movable):
    var memory_result: SharedValue[Int]
    var active_result: SharedValue[Int]
    var stats: SharedSlot[Stats]


def memory_refusal(
    capture: RefusalCapture, error: MemoryError
) -> SharedValue[Int]:
    _ = capture.stats._unsafe_mut_pointer()[].memory_refusals.fetch_add(1)
    capture.stats._unsafe_mut_pointer()[].last_memory_code.store(
        Int64(error.code)
    )
    capture.stats._unsafe_mut_pointer()[].last_memory_requested.store(
        Int64(error.requested)
    )
    capture.stats._unsafe_mut_pointer()[].last_memory_available.store(
        Int64(error.available)
    )
    try:
        return capture.memory_result.try_clone()
    except:
        abort()


def active_refusal(capture: RefusalCapture) -> SharedValue[Int]:
    _ = capture.stats._unsafe_mut_pointer()[].active_refusals.fetch_add(1)
    try:
        return capture.active_result.try_clone()
    except:
        abort()


def memory_code(error: MemoryError) -> Int:
    return error.code


struct Loading(PendingOperation):
    comptime A = Int
    comptime E = Int
    var key: Int
    var stats: Optional[SharedSlot[Stats]]
    var started: Bool
    var interrupted: Bool

    def __init__(out self, key: Int, var stats: Optional[SharedSlot[Stats]]):
        self.key = key
        self.stats = stats^
        self.started = False
        self.interrupted = False

    def poll(mut self, mut context: RunContext) -> Optional[Outcome[Int, Int]]:
        if context.interrupted():
            self.request_interrupt()
        guard case .some(stats) = self.stats else:
            return Outcome[Int, Int].failure(-109)
        if not self.started:
            _ = stats._unsafe_mut_pointer()[].loads.fetch_add(1)
            self.started = True
        if self.interrupted:
            return Outcome[Int, Int].failure(-101)
        if stats.value().allow.load() == 0:
            return None
        if self.key < 0:
            return Outcome[Int, Int].failure(-self.key)
        return Outcome[Int, Int].success(self.key * 10)

    def request_interrupt(mut self):
        if not self.interrupted:
            if case .some(stats) = self.stats:
                _ = stats._unsafe_mut_pointer()[].interrupts.fetch_add(1)
        self.interrupted = True

    def cancelled(self) -> Int:
        return -101

    def driver_lost(self) -> Int:
        return -102


def loading(key: Int, mut environment: Business) -> Loading:
    try:
        return Loading(key, environment.stats.try_clone())
    except error:
        return Loading(-error.code, None)


def load_number(
    key: Int, recipes: PreparedMemory, stats: SharedSlot[Stats]
) -> Effect[Int, Int, Business]:
    _ = stats._unsafe_mut_pointer()[].factories.fetch_add(1)
    try:
        var selected = recipes.try_clone()
        return Effect[Int, Int, Business].pending[
            Int, Loading, loading, memory_code
        ](key, selected)
    except error:
        return Effect[Int, Int, Business].refused(error^)


def load(
    key: EntryKey[Int], recipes: PreparedMemory, stats: SharedSlot[Stats]
) -> Effect[Int, Int, Business]:
    return load_number(key.value(), recipes, stats)


@fieldwise_init
struct Loader(Movable, UnsafeAuditedCapture):
    var recipes: PreparedMemory
    var stats: SharedSlot[Stats]

    @staticmethod
    def audit_capture():
        require_owned_capture[PreparedMemory]()
        require_owned_capture[SharedSlot[Stats]]()

    def __call__(self, key: EntryKey[Int]) -> Effect[Int, Int, Business]:
        return load(key, self.recipes, self.stats)


@fieldwise_init
struct MoveKey(Movable):
    var number: Int


@fieldwise_init
struct MoveValue(Movable):
    var number: Int


def equal_move(left: MoveKey, right: MoveKey) -> Bool:
    return left.number == right.number


def move_value(var value: Int) -> MoveValue:
    return MoveValue(value)


def load_move(
    key: EntryKey[MoveKey], recipes: PreparedMemory, stats: SharedSlot[Stats]
) -> Effect[MoveValue, Int, Business]:
    var original = load_number(key.value().number, recipes, stats)
    try:
        var selected = recipes.try_clone()
        return original^.map[MoveValue, move_value, memory_code](selected)
    except error:
        return Effect[MoveValue, Int, Business].refused(error^)


@fieldwise_init
struct MoveLoader(Movable, UnsafeAuditedCapture):
    var recipes: PreparedMemory
    var stats: SharedSlot[Stats]

    @staticmethod
    def audit_capture():
        require_owned_capture[PreparedMemory]()
        require_owned_capture[SharedSlot[Stats]]()

    def __call__(
        self, key: EntryKey[MoveKey]
    ) -> Effect[MoveValue, Int, Business]:
        return load_move(key, self.recipes, self.stats)


def run[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](recipe: Effect[A, E, R], mut environment: R) -> Outcome[A, FailureReason[E]]:
    var state = _GraphState[A, E, R]()
    var context = RunContext()
    while True:
        if case .some(var outcome) = state._unsafe_poll(
            recipe, environment, context
        ):
            return outcome^


def success[
    A: Movable & Deinitable, E: Movable & Deinitable
](var outcome: Outcome[A, FailureReason[E]]) raises -> A:
    try:
        return outcome^.take()
    except reason:
        raise Error("unexpected cache fixture failure")


def expected[
    A: Movable & Deinitable, E: Movable & Deinitable
](var outcome: Outcome[A, FailureReason[E]]) raises -> E:
    try:
        _ = outcome^.take()
    except reason:
        try:
            return reason^.take_expected()
        except preserved:
            raise Error("expected cache application error")
    raise Error("expected cache failure")
