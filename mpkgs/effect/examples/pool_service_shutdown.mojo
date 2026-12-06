"""An R-backed connection pool with awaited, typed asynchronous shutdown.

The library admits its shutdown authority while installing the pool. Application
code releases claims and joins shutdown; Connection has no task-spawning destructor.
"""
from max.gpu.host import DeviceContext
from std.runtime._asyncrt import create_raising_task
from std.time import monotonic
from effect import (
    Effect,
    HasMemory,
    MemoryError,
    MemoryPlan,
    Partition,
    PreparedMemory,
    RegionKey,
    SharedSlot,
    Outcome,
    FailurePolicy,
    Refusal,
    ProviderFailure,
    Defect,
    Finalization,
)
from effect.pool.managed import make
from effect.pool.resource import (
    PoolCapacity,
    HasPoolScope,
    acquire,
    release,
    shutdown,
)
from effect.runtime.async_run import start_effect, drive_run
from effect.runtime.max_cpu import HasMAXTaskProvider, MAXCPUProvider
from effect.runtime.poll import PendingOperation, RunContext
from effect.scope.owner import ScopeOwner
from effect.time.schedule import HasClock
from effect.time.clock import MonotonicClock


struct Frames:
    pass


struct ServicesStorage:
    pass


struct BusinessStorage:
    pass


struct Recipes:
    pass


struct Connections:
    pass


@fieldwise_init
struct Connection(Movable):
    var identifier: Int


@fieldwise_init
struct Business(HasMemory):
    var storage: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.storage


@fieldwise_init
struct Services(HasClock, HasMAXTaskProvider, HasMemory):
    comptime ClockType = MonotonicClock
    comptime task_width = 2
    var storage: PreparedMemory
    var business: PreparedMemory
    var selected_clock: MonotonicClock
    var tasks: MAXCPUProvider[2]

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.storage

    def clock(ref self) -> ref[self] MonotonicClock:
        return self.selected_clock

    def task_provider(ref self) -> ref[self] MAXCPUProvider[2]:
        return self.tasks


@fieldwise_init
struct Application(HasPoolScope):
    comptime E = Int
    var storage: PreparedMemory
    var owner: ScopeOwner[Int]

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.storage

    def scope(ref self) -> ref[self] ScopeOwner[Int]:
        return self.owner


struct Errors(FailurePolicy):
    comptime E = Int

    def __init__(out self):
        pass

    def refusal(self, var reason: Refusal) -> Int:
        return reason.code

    def interruption(self) -> Int:
        return -1

    def provider_failure(self, reason: ProviderFailure) -> Int:
        return -2

    def defect(self, var reason: Defect) -> Int:
        return reason.code

    def finalization(self, var reason: Finalization[Int]) -> Int:
        print("connection cleanup failures:", reason.cleanups.count())
        return -3


def memory_error(error: MemoryError) -> Int:
    return error.code


def make_business(services: Services) raises MemoryError -> Business:
    return Business(services.business.try_clone())


def connect(unused: NoneType, mut env: Business) -> Outcome[Connection, Int]:
    return Outcome[Connection, Int].success(Connection(42))


def validate(unused: Int, mut env: Business) -> Outcome[Bool, Int]:
    return Outcome[Bool, Int].success(True)


@fieldwise_init
struct Closing(Movable):
    var connection: Optional[Connection]
    var deadline: Int


@fieldwise_init
struct AwaitClose(PendingOperation):
    comptime A = NoneType
    comptime E = Int
    var owner: Optional[SharedSlot[Closing]]

    def poll(
        mut self,
        mut context: RunContext,
    ) -> Optional[Outcome[NoneType, Int]]:
        guard case .some(owner) = self.owner else:
            return Outcome[NoneType, Int].failure(-4)
        var closing = owner._unsafe_mut_pointer()
        # A real monotonic deadline keeps the connection owned across Pending.
        # drive_run yields to upstream AsyncRT between cooperative polls.
        if monotonic() < closing[].deadline:
            return None
        if closing[].connection:
            print("closed connection:", closing[].connection.value().identifier)
            _ = closing[].connection.take()
        return Outcome[NoneType, Int].success(None)

    def cancelled(self) -> Int:
        return -1

    def driver_lost(self) -> Int:
        return -2


def await_close(owner: SharedSlot[Closing], mut env: Business) -> AwaitClose:
    try:
        return AwaitClose(owner.try_clone())
    except _:
        return AwaitClose(None)


def identify(connection: Connection) -> Int:
    return connection.identifier


def main() raises:
    var plan = MemoryPlan(16 * 1024 * 1024)
    var frames = plan.partition(Partition[Frames](128, 16384))
    var service_region = plan.partition(Partition[ServicesStorage](256, 16384))
    var business_region = plan.partition(Partition[BusinessStorage](128, 16384))
    var recipes = plan.partition(Partition[Recipes](128, 16384))
    var resources = plan.partition(
        Partition[Connections](2, 512, bounded=False)
    )
    ref controls = frames.select(RegionKey[Frames]())
    ref service = service_region.select(RegionKey[ServicesStorage]())
    ref business = business_region.select(RegionKey[BusinessStorage]())
    ref construction = recipes.select(RegionKey[Recipes]())
    var contexts: Array[DeviceContext.CPU, 2] = [
        DeviceContext.CPU(api="cpu"),
        DeviceContext.CPU(api="cpu"),
    ]
    var services = Services(
        service.try_clone(),
        business.try_clone(),
        MonotonicClock(),
        MAXCPUProvider[2](contexts^, service),
    )
    var validation_storage = construction.try_clone()
    var disposal_storage = construction.try_clone()

    def validation(
        connection: Connection,
    ) {var validation_storage^} -> Effect[Bool, Int, Business]:
        try:
            var memory = validation_storage.try_clone()
            return Effect[Bool, Int, Business].leaf[
                Int, validate, memory_error
            ](connection.identifier, memory)
        except error:
            return Effect[Bool, Int, Business].refused(error^, memory_error)

    def disposal(
        var connection: Connection,
    ) {var disposal_storage^} -> Effect[NoneType, Int, Business]:
        try:
            var memory = disposal_storage.try_clone()
            var owner = (
                memory.reserve[Closing]()
                .initialize(Closing(connection^, monotonic() + 5_000_000))
                .share()
            )
            return Effect[NoneType, Int, Business].pending[
                SharedSlot[Closing], AwaitClose, await_close, memory_error
            ](owner^, memory)
        except error:
            return Effect[NoneType, Int, Business].refused(error^, memory_error)

    var creating = Effect[Connection, Int, Business].leaf[
        NoneType, connect, memory_error
    ](None, construction)
    var installing = make[
        Connection,
        Services,
        Business,
        Application,
        Connections,
        type_of(validation),
        type_of(disposal),
        make_business,
        memory_error,
    ](
        resources^,
        controls,
        services^,
        PoolCapacity.bounded(2),
        None,
        creating^,
        validation^,
        disposal^,
        construction,
    )
    var env = Application(
        controls.try_clone(), ScopeOwner[Int](suspending_releases=True)
    )
    var backing = plan^.seal()
    var pool = installing.run(env, Errors()).take()
    var acquiring = acquire[Connection, Application, memory_error](
        pool, construction
    )
    var lease = acquiring.run(env, Errors()).take()
    print("using connection:", lease.with_value(identify).or_else(-1))
    var returning = release[Connection, Int, Application, memory_error](
        lease, construction
    )
    _ = returning.run(env, Errors()).take()
    print("claim returned; idle connection remains owned by the pool")
    var ending = shutdown[Connection, Int, Application, memory_error](
        pool, construction
    )
    var driver, observer = start_effect(
        Errors(), ending^, env^, wake=True
    ).take()
    # Native ownership is explicit: join the task before dropping driver/observer.
    var task = create_raising_task(drive_run(driver))
    _ = task^.wait()
    if case .some(var result) = observer.poll():
        try:
            _ = result^.take()
            print("pool shutdown settled")
        except error:
            print("typed shutdown error:", error)
    _ = backing
