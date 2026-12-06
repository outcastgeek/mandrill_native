"""HTTP close loss transfers read custody or joins preadmitted native cleanup."""
from std.atomic import Atomic
from effect import (
    MemoryPlan,
    Partition,
    RegionKey,
    PreparedMemory,
    MemoryError,
    SharedSlot,
    SlotLease,
)
from effect import Outcome, Defect, LibraryDefect
from effect.runtime.poll import PendingOperation, RunContext
from effect.runtime.service_driver import _ServiceDriver
from effect.http.response import HttpResponseStorage
from effect.http.lifecycle import HttpBody, OwnedHttpBody
from effect.http.body import (
    HttpBodyMemory,
    HttpBodyMemoryCapacity,
    HttpBodyStorage,
    HttpBodyReadError,
)
from effect.http.request import HttpStatus
from effect.http.headers import HttpHeaders


struct ApplicationStorage:
    pass


@fieldwise_init
struct Connection(Movable):
    var identifier: Int

    def __deinit__(deinit self):
        print("native connection payload retired:", self.identifier)


@fieldwise_init
struct NativeCloseState(Movable):
    var connection: Optional[SlotLease[Connection]]
    var finished: Atomic[Int64]


def close_native(
    state: SharedSlot[NativeCloseState], mut context: RunContext
) -> Bool:
    var pointer = state._unsafe_mut_pointer()
    pointer[].connection = None
    pointer[].finished.store(1)
    _ = state
    return True


comptime Driver = _ServiceDriver[NativeCloseState, close_native]


@fieldwise_init
struct NativeClose(PendingOperation):
    comptime A = NoneType
    comptime E = Defect
    var state: SharedSlot[NativeCloseState]
    var driver: Optional[Driver]

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[NoneType, Defect]]:
        if self.driver:
            self.driver.value().start()
        if self.state.value().finished.load() == 0:
            return None
        if self.driver:
            self.driver.take().finish()
        return Outcome[NoneType, Defect].success(None)

    def cancelled(self) -> Defect:
        return Defect.library(LibraryDefect.RunDriverDropped)

    def driver_lost(self) -> Defect:
        return Defect.library(LibraryDefect.RunDriverDropped)

    def settle_driver_loss_outcome(mut self) -> Outcome[NoneType, Defect]:
        # This handle was physically admitted before the response acquired its
        # body. Its supported native wait joins the exact accepted cleanup.
        if self.driver:
            self.driver.take().finish()
        return Outcome[NoneType, Defect].success(None)

    def settle_driver_loss(mut self) -> Defect:
        _ = self.settle_driver_loss_outcome()
        return self.driver_lost()


@fieldwise_init
struct EmptyRead(PendingOperation):
    comptime A = HttpBodyStorage
    comptime E = HttpBodyReadError
    var destination: Optional[HttpBodyStorage]

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        return Outcome[Self.A, Self.E].success(self.destination.take())

    def cancelled(self) -> Self.E:
        return Self.E.from_defect(
            Defect.library(LibraryDefect.RunDriverDropped)
        )

    def driver_lost(self) -> Self.E:
        return self.cancelled()


@fieldwise_init
struct EmptyBody(HttpBody):
    comptime Read = EmptyRead
    comptime Close = NativeClose

    def read(
        self,
        var destination: HttpBodyStorage,
        memory: PreparedMemory,
        mut context: RunContext,
    ) raises MemoryError -> EmptyRead:
        return EmptyRead(destination^)

    def abort(self) -> Outcome[NoneType, Defect]:
        return Outcome[NoneType, Defect].success(None)


def prepare_close(
    memory: PreparedMemory, identifier: Int
) raises MemoryError -> Tuple[NativeClose, SharedSlot[NativeCloseState]]:
    var connection = memory.reserve[Connection]().initialize(
        Connection(identifier)
    )
    var state = (
        memory.reserve[NativeCloseState]()
        .initialize(NativeCloseState(connection^, Atomic(Int64(0))))
        .share()
    )
    var driver = Driver.prepare(memory, state.try_clone())
    return NativeClose(state.try_clone(), driver^), state^


def main() raises:
    var plan = MemoryPlan(4 * 1024 * 1024)
    var region = plan.partition(Partition[ApplicationStorage](128, 8192))
    var memory = region.select(RegionKey[ApplicationStorage]()).try_clone()
    var bodies = HttpBodyMemory.prepare(plan, HttpBodyMemoryCapacity(1, 64))
    var backing = plan^.seal()
    var closing, observed = prepare_close(memory, 1)
    var storage = HttpResponseStorage[EmptyBody, Int].reserve(memory, bodies, 1)
    var response = storage^.bind(
        HttpStatus(200), HttpHeaders(), OwnedHttpBody(EmptyBody(), closing^)
    )
    var retained_read = response.read(memory)
    var close = response^.close()
    var loss = close.settle_driver_loss()
    _ = loss^
    _ = close^
    print(
        "independent read still owns retirement; native close finished:",
        observed.value().finished.load(),
    )
    # Losing a close observer does not force-release another owner's read.
    # The final read owner returns its permit, then the response joins its
    # already-prepared native close without creating a destructor-time task.
    _ = retained_read^
    print(
        "native acknowledgement after final read release:",
        observed.value().finished.load(),
    )
    _ = observed^
    var direct_close, direct_observed = prepare_close(memory, 2)
    var direct_storage = HttpResponseStorage[EmptyBody, Int].reserve(
        memory, bodies, 1
    )
    var direct_response = direct_storage^.bind(
        HttpStatus(200),
        HttpHeaders(),
        OwnedHttpBody(EmptyBody(), direct_close^),
    )
    var direct = direct_response^.close()
    var direct_loss = direct.settle_driver_loss()
    _ = direct_loss^
    print(
        "started native close joined before loss report:",
        direct_observed.value().finished.load(),
    )
    _ = direct^
    _ = direct_observed^
    _ = bodies^
    _ = memory^
    _ = region^
    _ = backing^
