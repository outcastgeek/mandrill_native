"""Author a projected, scoped sensor workflow and cancel its admitted wait."""
from effect import (
    Effect,
    EffectConstruction,
    HasMemory,
    Outcome,
    FailureReason,
    PrimaryOutcome,
)
from effect import (
    RaisingLeaf,
    leaf,
    MemoryPlan,
    Partition,
    RegionKey,
    PreparedMemory,
    MemoryError,
    SharedSlot,
)
from effect import FailurePolicy, Refusal, ProviderFailure, Defect, Finalization
from effect import (
    SharedScope,
    PreparedScopePool,
    PreparedScopeLimits,
    PreparedScopedExecution,
)
from effect import (
    PreparedCleanupPool,
    PreparedCleanupConfig,
    Schedule,
    Duration,
    ScheduledEnvironment,
)
from effect.authoring import provide_some, scoped, repeat
from effect.memory.frames import RunFrames
from effect.runtime.async_run import start_effect
from effect.time.clock_wait import PreparedClock, HasPreparedClock


struct Work:
    pass


struct Cleanup:
    pass


def retain_clock(clock: PreparedClock) raises MemoryError -> PreparedClock:
    try:
        return clock.try_clone()
    except error:
        raise MemoryError(error.memory_code, error.requested, error.available)


@fieldwise_init
struct Calibration(ImplicitlyCopyable):
    var gain: Int


@fieldwise_init
struct Services(HasPreparedClock, ScheduledEnvironment):
    comptime ClockType = PreparedClock
    var storage: PreparedMemory
    var timing: PreparedClock
    var calibration: Calibration

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.storage

    def clock(ref self) -> ref[self] PreparedClock:
        return self.timing

    def wait_clock(ref self) -> ref[self] PreparedClock:
        return self.timing

    def retain(self) raises MemoryError -> Self:
        return Self(
            self.storage.try_clone(),
            retain_clock(self.timing),
            self.calibration,
        )


@fieldwise_init
struct Application(HasMemory):
    var storage: PreparedMemory
    var timing: PreparedClock
    var calibration: Calibration

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.storage

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.storage.try_clone(),
            retain_clock(self.timing),
            self.calibration,
        )


def select_services(
    unused: NoneType, application: Application
) raises MemoryError -> Services:
    return Services(
        application.storage.try_clone(),
        retain_clock(application.timing),
        application.calibration,
    )


def capacity(error: MemoryError) -> Int:
    return 100 + error.code


struct Errors(FailurePolicy):
    comptime E = Int

    def __init__(out self):
        pass

    def refusal(self, var reason: Refusal) -> Int:
        return 100 + reason.code

    def interruption(self) -> Int:
        return 200

    def provider_failure(self, reason: ProviderFailure) -> Int:
        return 300 + reason.code

    def defect(self, var reason: Defect) -> Int:
        return 400 + reason.code

    def finalization(self, var reason: Finalization[Int]) -> Int:
        return 500 + reason.cleanups.count()


@fieldwise_init
struct Session(Movable):
    var sensor: Int

    def __deinit__(deinit self):
        print("session storage retired:", self.sensor)


@fieldwise_init
struct ReleaseSession(
    Movable, def(PrimaryOutcome[Int]) raises FailureReason[Int] -> None
):
    var session: SharedSlot[Session]

    def __call__(self, primary: PrimaryOutcome[Int]) raises FailureReason[Int]:
        print(
            "released sensor; primary interrupted:",
            self.session.value().sensor,
            primary.is_interrupted(),
        )


@fieldwise_init
struct ReadSensor(RaisingLeaf):
    comptime A = Int
    comptime E = Int
    comptime R = Services
    var session: SharedSlot[Session]

    def apply(self, mut services: Services) raises Int -> Int:
        var value = self.session.value().sensor * services.calibration.gain
        print("read using projected calibration:", value)
        return value


def session_program(
    sensor: Int, scope: SharedScope[Int], mut services: Services
) raises FailureReason[Int] -> Effect[Int, Int, Services]:
    var session: SharedSlot[Session]
    var release: ReleaseSession
    var memory: PreparedMemory
    try:
        session = (
            services.memory()
            .reserve[Session]()
            .initialize(Session(sensor))
            .share()
        )
        release = ReleaseSession(session.try_clone())
        memory = services.memory().try_clone()
    except error:
        raise FailureReason[Int].refused(
            Refusal(error.requested, error.available, 0, error.code)
        )
    scope.add_finalizer(memory, release^)
    # The named author supplies A/E/R; this capture-free inline bind stays thin.
    comptime reading = leaf[ReadSensor]().bind[
        next_step=lambda (var value: Int, mut services: Services) -> Outcome[
            Int, Int
        ]: Outcome[Int, Int].success(value + 1)
    ]()
    var body = reading.bind_input_once[capacity](ReadSensor(session^), memory)
    try:
        return repeat[capacity](body^, Schedule.spaced(Duration(1)), memory)
    except error:
        raise FailureReason[Int].refused(
            Refusal(error.requested, error.available, 0, error.code)
        )


def workflow(
    storage: EffectConstruction[Int, Application],
    execution: PreparedScopedExecution[Int],
) raises MemoryError -> Effect[Int, Int, Application]:
    var inner = EffectConstruction[Int, Services](
        storage.memory().try_clone(), capacity
    )
    var session = scoped[session_program](
        inner, 21, 1, Optional(execution.try_clone())
    )
    return provide_some[select_services](storage, session^, None)


def require[A: Movable](var result: Outcome[A, Int]) raises -> A:
    try:
        return result^.take()
    except error:
        raise Error(String(t"workflow admission failed with code {error}"))


def main() raises:
    var plan = MemoryPlan(16 * 1024 * 1024)
    var work = plan.partition(Partition[Work](128, 32768))
    var cleanup = plan.partition(Partition[Cleanup](64, 32768))
    var memory = work.select(RegionKey[Work]()).try_clone()
    var application = Application(
        memory.try_clone(), PreparedClock(memory), Calibration(2)
    )
    var storage = EffectConstruction[Int, Application](
        memory.try_clone(), capacity
    )
    var frames = RunFrames(
        memory.try_clone(), cleanup.select(RegionKey[Cleanup]()).try_clone()
    )
    var diagnostics = PreparedCleanupConfig[Int].new(
        PreparedCleanupPool[Int].prepare(plan, 8, 4),
        cleanup.select(RegionKey[Cleanup]()).try_clone(),
    )
    var scopes = (
        PreparedScopePool[Int]
        .prepare(plan, 1, PreparedScopeLimits(1, 0), memory)
        .with_cleanup(diagnostics^)
    )
    var execution = PreparedScopedExecution[Int].try_new(scopes, frames)
    var backing = plan^.seal()
    var program = workflow(storage, execution)
    print("workflow constructed; projection, acquisition and reads remain cold")
    var started = start_effect(Errors(), program^, application.try_clone())
    var driver, observer = require(started^)
    # Observe a real registered timer before requesting cancellation. The open
    # session remains owned while the existing scope drains protected release.
    while application.timing.pending() == 0:
        if driver.poll():
            raise Error("workflow ended before its scheduled wait")
    driver.request_cancel()
    while not driver.poll():
        pass
    guard case .some(var result) = observer.poll() else:
        raise Error("workflow driver settled without an outcome")
    result.visit(
        lambda (value: Int): print("workflow value:", value),
        lambda (error: Int): print("settled status (200 interruption):", error),
    )
    _ = backing^
