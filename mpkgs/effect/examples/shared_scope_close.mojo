"""One bounded application budget for shared scope resources and close custody.

Status observers never consume the enclosing owner's report. A release owns its
connection across Pending; dropping a started owning close joins native cleanup.
"""
from std.time import monotonic, sleep
from effect.memory import MemoryPlan, Partition, RegionKey, PreparedMemory
from effect.memory.storage import SharedSlot
from effect.core.computation import HasMemory
from effect.core.outcome import (
    Outcome,
    PrimaryOutcome,
    FailureReason,
    Defect,
    Refusal,
    ProviderFailure,
)
from effect.runtime.poll import PendingOperation, RunContext
from effect.scope import SharedScope, ScopeClosedWait, ScopeCloseStatus


struct ApplicationStorage:
    pass


@fieldwise_init
struct Application(HasMemory):
    var storage: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.storage


@fieldwise_init
struct Connection(Movable):
    var identifier: Int

    def __deinit__(deinit self):
        print("connection storage retired:", self.identifier)


@fieldwise_init
struct ReleaseCapture(Movable):
    var connection: SharedSlot[Connection]


@fieldwise_init
struct AwaitRelease(PendingOperation):
    comptime A = NoneType
    comptime E = FailureReason[Int]
    var connection: Optional[SharedSlot[Connection]]
    var deadline: Int

    def poll(
        mut self,
        mut context: RunContext,
    ) -> Optional[Outcome[NoneType, Self.E]]:
        if monotonic() < self.deadline:
            return None
        if case .some(var connection) = self.connection^:
            self.connection = None
            print(
                "asynchronous release settled:", connection.value().identifier
            )
            return Outcome[NoneType, Self.E].failure(Self.E.expected(19))
        self.connection = None
        return Outcome[NoneType, Self.E].success(None)

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.expected(74)


def release_connection(
    capture: ReleaseCapture,
    primary: PrimaryOutcome[Int],
) -> AwaitRelease:
    try:
        return AwaitRelease(
            capture.connection.try_clone(), monotonic() + 5_000_000
        )
    except _:
        return AwaitRelease(None, 0)


def register_connection(
    application: Application,
    scope: SharedScope[Int],
    identifier: Int,
) raises:
    var connection = (
        application.storage.reserve[Connection]()
        .initialize(Connection(identifier))
        .share()
    )
    var registering = scope.register_release[
        ReleaseCapture, AwaitRelease, release_connection
    ](application.storage, ReleaseCapture(connection^))
    var context = RunContext()
    guard case .some(var accepted) = registering.poll(context) else:
        raise Error("registration unexpectedly pending")
    try:
        _ = accepted^.take()
    except _:
        raise Error("connection registration rejected")


def primary_code(primary: PrimaryOutcome[Int]) -> Int:
    return primary.visit(
        lambda () -> Int: 0,
        lambda (error: Int) -> Int: error,
        lambda (error: Defect) -> Int: -1,
        lambda () -> Int: -2,
        lambda (error: Refusal) -> Int: -3,
        lambda (error: ProviderFailure) -> Int: -4,
    )


def print_report(scope: SharedScope[Int]):
    # This function represents the enclosing owner, not a status observer.
    if case .some(var report) = scope._unsafe_take_report():
        print("first primary:", primary_code(report.primary))
        print("retained cleanup errors:", report.cleanups.count())


def await_observer(
    mut observer: ScopeClosedWait[Int],
) raises -> ScopeCloseStatus:
    var context = RunContext()
    var limit = monotonic() + 5_000_000_000
    while monotonic() < limit:
        if case .some(var observed) = observer.poll(context):
            try:
                return observed^.take()
            except _:
                raise Error("close observer failed")
        sleep(0.0001)
    raise Error("close observer did not settle")


def explicit_close(application: Application) raises:
    var scope = SharedScope[Int].prepare(application.storage, 1)
    register_connection(application, scope, 1)
    var observer = scope.closed_wait(application.storage)
    var close = scope.close_operation(application.storage)
    var context = RunContext()
    var limit = monotonic() + 5_000_000_000
    var settled = False
    while monotonic() < limit:
        if case .some(var acknowledgement) = close.poll(context):
            try:
                print("explicit close status:", acknowledgement^.take().kind)
            except _:
                raise Error("explicit close failed")
            settled = True
            break
        sleep(0.0001)
    if not settled:
        raise Error("explicit close did not settle")
    print("independent observer status:", await_observer(observer).kind)
    print_report(scope)


def first_body_failure(application: Application) raises:
    var scope = SharedScope[Int].prepare(application.storage, 1)
    register_connection(application, scope, 2)
    var observer = scope.closed_wait(application.storage)
    # Here the enclosing owner explicitly drives its already-started drain.
    scope.begin_close(PrimaryOutcome[Int].failed(7))
    scope.begin_close(PrimaryOutcome[Int].failed(9))
    var context = RunContext()
    var limit = monotonic() + 5_000_000_000
    var settled = False
    while monotonic() < limit:
        if scope.poll_close(context):
            settled = True
            break
        sleep(0.0001)
    if not settled:
        raise Error("body-failure close did not settle")
    print("body-failure observer status:", await_observer(observer).kind)
    print_report(scope)


def drop_owning_close(application: Application) raises:
    var scope = SharedScope[Int].prepare(application.storage, 1)
    register_connection(application, scope, 3)
    var observer = scope.closed_wait(application.storage)
    var close = scope.close_operation(application.storage)
    var context = RunContext()
    _ = close.poll(context)
    # The admitted native driver continues protected cleanup; this joins it.
    _ = close^
    print("observer after owning close drop:", await_observer(observer).kind)
    print_report(scope)


def main() raises:
    var plan = MemoryPlan(2 * 1024 * 1024)
    var region = plan.partition(Partition[ApplicationStorage](96, 8192))
    var application = Application(
        region.select(RegionKey[ApplicationStorage]()).try_clone()
    )
    var backing = plan^.seal()
    explicit_close(application)
    first_body_failure(application)
    drop_owning_close(application)
    print(
        "application records still active:", application.storage.usage().active
    )
    _ = application^
    _ = region^
    _ = backing^
