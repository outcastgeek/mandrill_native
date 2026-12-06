"""Compile-only application-owned WebSocket shutdown workflow.

This native Mojo backend models an already adopted socket, with one cooperative
pending turn before disposal. It performs no network I/O. All Effect-owned
storage comes from one application MemoryPlan; no example binary is executed.
"""
from std.collections.string import StringSpan
from effect.core.computation import Effect, EffectConstruction, HasMemory
from effect.core.outcome import (
    Outcome,
    FailurePolicy,
    Refusal,
    ProviderFailure,
    Defect,
    Finalization,
)
from effect.memory.storage import (
    MemoryPlan,
    Partition,
    RegionKey,
    PreparedMemory,
    SlotLease,
    MemoryError,
)
from effect.memory.cleanup import PreparedCleanupPool, PreparedCleanupConfig
from effect.memory.frames import RunFrames
from effect.runtime.poll import PendingOperation, RunContext
from effect.scope.owner import ResourceValue
from effect.scope.prepared import PreparedScopePool, PreparedScopeLimits
from effect.scope.execution import PreparedScopedExecution
from effect.websocket.transport import WebSocket
from effect.websocket.owner import OwnedWebSocket
from effect.websocket.connection import WebSocketConnection
from effect.websocket.construction import (
    WebSocketResources,
    with_socket_map_error,
    own_socket,
)
from effect.websocket.memory import WebSocketMemory, WebSocketMemoryCapacity
from effect.websocket.metadata import (
    WebSocketTextStorage,
    WebSocketMetadataMemory,
    WebSocketMetadataCapacity,
)
from effect.websocket.values import (
    WebSocketMessage,
    WebSocketFrame,
    WebSocketLimits,
)
from effect.websocket.errors import WebSocketError, WebSocketTransportError
from effect.time.schedule import Duration


@fieldwise_init
struct Completion(PendingOperation):
    comptime A = NoneType
    comptime E = Defect
    var pending: Bool
    var fail: Bool

    def cancelled(self) -> Defect:
        return Defect(9101, "backend interrupted")

    def driver_lost(self) -> Defect:
        return Defect(9102, "backend driver lost")

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[NoneType, Defect]]:
        if self.pending:
            self.pending = False
            return None
        if self.fail:
            return Outcome[NoneType, Defect].failure(
                Defect(9103, "backend disposal failed")
            )
        return Outcome[NoneType, Defect].success(None)


@fieldwise_init
struct Receiving(PendingOperation):
    comptime A = WebSocketFrame
    comptime E = WebSocketTransportError

    def cancelled(self) -> Self.E:
        return Self.E.from_defect(Defect(9104, "receive interrupted"))

    def driver_lost(self) -> Self.E:
        return self.cancelled()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        return Outcome[Self.A, Self.E].failure(self.cancelled())


@fieldwise_init
struct NativeSocket(WebSocket):
    comptime Send = Completion
    comptime Receive = Receiving
    comptime Close = Completion
    comptime Dispose = Completion
    var handle: SlotLease[Int]
    var abort_failure: Bool

    def send(
        self,
        var message: WebSocketMessage,
        mut context: RunContext,
        frames: PreparedMemory,
    ) raises MemoryError -> Self.Send:
        return Completion(True, False)

    def receive(
        self,
        buffer: Int,
        mut context: RunContext,
        frames: PreparedMemory,
        var description: WebSocketTextStorage,
    ) raises MemoryError -> Self.Receive:
        return Receiving()

    def close(
        self, mut context: RunContext, frames: PreparedMemory
    ) raises MemoryError -> Self.Close:
        return Completion(True, False)

    def abort(self) -> Outcome[NoneType, Defect]:
        if self.abort_failure:
            return Outcome[NoneType, Defect].failure(
                Defect(9105, "backend abort failed")
            )
        return Outcome[NoneType, Defect].success(None)

    def subprotocol(ref self) -> Optional[StringSpan[origin_of(self)]]:
        return None


@fieldwise_init
struct Application(HasMemory):
    var frames: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames


def capacity(error: MemoryError) -> WebSocketError:
    return WebSocketError.memory(error.copy())


def identity(var error: WebSocketError) -> WebSocketError:
    return error^


struct Errors(FailurePolicy):
    comptime E = WebSocketError

    def __init__(out self):
        pass

    def refusal(self, var reason: Refusal) -> Self.E:
        return Self.E.closed()

    def interruption(self) -> Self.E:
        return Self.E.closed()

    def provider_failure(self, reason: ProviderFailure) -> Self.E:
        return Self.E.closed()

    def defect(self, var reason: Defect) -> Self.E:
        return Self.E.transport(.Dispose, reason^)

    def finalization(self, var reason: Finalization[Self.E]) -> Self.E:
        print("shutdown cleanup errors:", reason.cleanups.count())
        return Self.E.closed()


def prepare_cleanup[
    E: Movable & Deinitable
](
    plan: MemoryPlan, frames: PreparedMemory
) raises MemoryError -> PreparedCleanupConfig[E]:
    return PreparedCleanupConfig[E].new(
        PreparedCleanupPool[E].prepare(plan, 8, 2), frames.try_clone()
    )


def prepare_execution[
    E: Movable & Deinitable
](
    plan: MemoryPlan, frames: PreparedMemory, cleanup: PreparedCleanupConfig[E]
) raises MemoryError -> PreparedScopedExecution[E]:
    var scopes = PreparedScopePool[E].prepare(
        plan, 1, PreparedScopeLimits(1, 0), frames
    )
    scopes = scopes^.with_cleanup(cleanup.try_clone())
    var cleanup_frames = plan.partition(Partition[CleanupFrames](64, 32768))
    return PreparedScopedExecution[E].try_new(
        scopes,
        RunFrames(
            frames.try_clone(),
            cleanup_frames.select(RegionKey[CleanupFrames]()).try_clone(),
        ),
    )


def prepare_connections(
    plan: MemoryPlan,
    frames: PreparedMemory,
    cleanup: PreparedCleanupConfig[WebSocketError],
) raises MemoryError -> WebSocketMemory[NativeSocket]:
    var metadata = WebSocketMetadataMemory.prepare(
        plan, WebSocketMetadataCapacity(2, 64, 2, 2, 16, 4, 32)
    )
    return WebSocketMemory[NativeSocket].prepare(
        plan,
        WebSocketMemoryCapacity(2, 4, 2, 2, 2, 4, 2, 8),
        frames,
        cleanup,
        metadata,
    )


def limits() raises MemoryError -> WebSocketLimits:
    return WebSocketLimits(8, 4, Duration.from_milliseconds(10))


def acquire(
    fail: Bool, mut app: Application
) -> Outcome[OwnedWebSocket[NativeSocket], WebSocketError]:
    try:
        # The disposal value exists before the native resource factory runs.
        var disposal = Completion(True, fail)
        var handle = app.memory().reserve[Int]().initialize(42)
        var native = (
            app.memory()
            .reserve[NativeSocket]()
            .initialize(NativeSocket(handle^, fail))
            .share()
        )
        return Outcome[OwnedWebSocket[NativeSocket], WebSocketError].success(
            OwnedWebSocket[NativeSocket].from_regional(native^, disposal^)
        )
    except error:
        return Outcome[OwnedWebSocket[NativeSocket], WebSocketError].failure(
            capacity(error)
        )


struct Frames:
    pass


struct CleanupFrames:
    pass


def workflow(fail_shutdown: Bool, scoped: Bool) raises:
    var plan = MemoryPlan(32 * 1024 * 1024)
    var region = plan.partition(Partition[Frames](512, 32768))
    ref frames = region.select(RegionKey[Frames]())
    var app = Application(frames.try_clone())
    var construction = EffectConstruction[WebSocketError, Application](
        frames.try_clone(), capacity
    )
    var cleanup = prepare_cleanup[WebSocketError](plan, frames)
    var connections = prepare_connections(plan, frames, cleanup)
    var execution = prepare_execution(plan, frames, cleanup)
    var acquiring = Effect[
        OwnedWebSocket[NativeSocket], WebSocketError, Application
    ].leaf[Bool, acquire, capacity](fail_shutdown, frames)
    if scoped:
        var selected = construction.try_clone()

        def use(
            var resource: ResourceValue[WebSocketConnection[NativeSocket]],
        ) {var selected^} -> Effect[Int, WebSocketError, Application]:
            return Effect[
                Int, WebSocketError, Application
            ].from_exit_once_with_storage(selected, .success(42))

        var resources = WebSocketResources[
            WebSocketError, Application, NativeSocket
        ](
            construction.try_clone(),
            cleanup.try_clone(),
            connections.try_clone(),
            execution.try_clone(),
        )
        var program = with_socket_map_error[
            Int, WebSocketError, Application, type_of(identity), type_of(use)
        ](resources, limits(), acquiring^, identity, use^)
        var backing = plan^.seal()
        try:
            print("scoped result:", program.run(app, Errors()).take())
        except error:
            print("typed scoped shutdown error:", error)
        _ = backing
    else:
        # Adoption reserves shutdown authority before the acquisition leaf runs.
        var program = own_socket(
            construction, connections, acquiring^, limits()
        )
        var backing = plan^.seal()
        var connection = program.run(app, Errors()).take()
        # Last-owner destruction joins the already admitted disposal driver.
        _ = connection^
        _ = backing


def main() raises:
    workflow(False, True)
    workflow(True, True)
    workflow(False, False)
