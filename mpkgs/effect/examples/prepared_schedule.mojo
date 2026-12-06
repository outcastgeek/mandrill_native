"""Reuse one prepared series-state cell with the existing native run driver."""
from std.runtime._asyncrt import create_raising_task
from effect import (
    HasMemory,
    MemoryPlan,
    Partition,
    RegionKey,
    PreparedMemory,
    MemoryError,
)
from effect import Outcome, FailureReason, Defect, LibraryDefect
from effect.runtime.poll import PendingOperation, RunContext
from effect.runtime.async_run import owned_run, drive_run, observe_run
from effect.time.schedule import Duration
from effect.time.clock_wait import PreparedClock
from effect import (
    PreparedSchedule,
    PreparedScheduleAttempt,
    PreparedScheduleTransition,
)


struct Work:
    pass


@fieldwise_init
struct Initial(Movable, def() -> Int):
    def __call__(self) -> Int:
        print("accepted series constructs initial state")
        return 0


@fieldwise_init
struct Capacity(Movable, def(MemoryError) -> Int):
    def __call__(self, error: MemoryError) -> Int:
        return -error.code


@fieldwise_init
struct Repeat(
    Movable, def(Int, Int, Duration) -> PreparedScheduleTransition[Int, Int]
):
    def __call__(
        self, state: Int, input: Int, elapsed: Duration
    ) -> PreparedScheduleTransition[Int, Int]:
        if state == 1:
            return .success((input, Optional[Tuple[Duration, Int]]()))
        return .success((input, Optional((Duration(), state + 1))))


@fieldwise_init
struct OneAttempt(PendingOperation):
    comptime A = Int
    comptime E = FailureReason[Int]
    var value: Int

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Int, Self.E]]:
        if context.interrupted():
            return Outcome[Int, Self.E].failure(self.cancelled())
        return Outcome[Int, Self.E].success(self.value)

    def cancelled(self) -> Self.E:
        return .interrupted()

    def driver_lost(self) -> Self.E:
        return .defected(Defect.library(LibraryDefect.RunDriverDropped))


@fieldwise_init
struct Attempts(PreparedScheduleAttempt):
    comptime A = Int
    comptime E = Int
    comptime Operation = OneAttempt
    var next: Int

    def attempt(
        mut self, mut context: RunContext
    ) raises MemoryError -> OneAttempt:
        self.next += 1
        print("business attempt created:", self.next)
        return OneAttempt(self.next)


comptime Policy = PreparedSchedule[Int, Int, Int, Repeat]


@fieldwise_init
struct Application(HasMemory):
    var storage: PreparedMemory
    var clock: PreparedClock
    var policy: Policy

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.storage


def native_reuse(application: Application) raises:
    var series = application.policy.repeat(
        application.clock,
        application.memory(),
        Initial(),
        Attempts(0),
        Capacity(),
    )
    var driver, observer = owned_run(application.memory(), series^)
    # These are the existing owned AsyncRT driver and observer, not an executor
    # created by the schedule. Both tasks are consumed through their native wait.
    var driving = create_raising_task(drive_run(driver))
    var observing = create_raising_task(observe_run(observer))
    var transport_failure: Optional[Error] = None
    try:
        _ = driving^.wait()
    except error:
        transport_failure = error^
    var result = observing^.wait()
    if case .some(var failure) = transport_failure^:
        raise failure^
    guard case .some(var completed) = result^ else:
        raise Error("native driver returned without a prepared series outcome")
    try:
        print("native reused series result:", completed^.take())
    except reason:
        raise Error("native prepared series failed")


def main() raises:
    var plan = MemoryPlan(2 * 1024 * 1024)
    var work = plan.partition(Partition[Work](64, 8192))
    var memory = work.select(RegionKey[Work]()).try_clone()
    var application = Application(
        memory.try_clone(),
        PreparedClock(memory),
        Policy.prepare(plan, 1, Repeat()),
    )
    var backing = plan^.seal()
    var held = application.policy.repeat(
        application.clock,
        application.memory(),
        Initial(),
        Attempts(0),
        Capacity(),
    )
    var context = RunContext()
    _ = held.poll(context)
    var refused = application.policy.repeat(
        application.clock,
        application.memory(),
        Initial(),
        Attempts(0),
        Capacity(),
    )
    guard case .some(var rejection) = refused.poll(context) else:
        raise Error("full prepared state inventory did not return a result")
    try:
        _ = rejection^.take()
    except reason:
        try:
            print(
                "state capacity refusal before initializer/attempt:",
                reason^.take_expected(),
            )
        except preserved:
            raise Error("unexpected prepared state failure")
    while True:
        if case .some(var completed) = held.poll(context):
            try:
                print("first series result:", completed^.take())
            except reason:
                raise Error("first series failed")
            break
    native_reuse(application)
    print(
        "prepared state cells still active:", application.policy.usage().active
    )
    _ = application^
    _ = memory^
    _ = work^
    _ = backing^
