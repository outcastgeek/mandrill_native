"""Release and final-owner destruction join actual native disposal suspension."""
from std.atomic import Atomic
from std.collections.string import StringSpan
from std.os import abort
from std.time import monotonic, sleep
from std.utils.lock import BlockingSpinLock
from std.builtin._coroutine import _suspend_async
from std.runtime._asyncrt import create_raising_task
from std.testing import assert_equal, assert_true
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from effect.core.computation import _GraphState
from effect.core.outcome import (
    Outcome,
    FailureReason,
    Defect,
    Finalization,
    Refusal,
    ProviderFailure,
)
from effect.memory.storage import (
    MemoryPlan,
    PreparedMemory,
    SharedSlot,
    MemoryError,
)
from effect.memory.cleanup import PreparedCleanupPool, PreparedCleanupConfig
from effect.runtime.poll import PendingOperation, RunContext
from effect.runtime.wake import _RunWake, _schedule_resume
from effect.websocket.connection import WebSocketConnection
from effect.websocket.transport import WebSocket
from effect.websocket.owner import OwnedWebSocket
from effect.websocket.memory import WebSocketMemory, WebSocketMemoryCapacity
from effect.websocket.metadata import (
    WebSocketMetadataMemory,
    WebSocketMetadataCapacity,
    WebSocketTextStorage,
)
from effect.websocket.values import (
    WebSocketMessage,
    WebSocketText,
    WebSocketFrame,
    WebSocketLimits,
)
from effect.websocket.errors import WebSocketError, WebSocketOperation
from effect.time.schedule import Duration
from support import Facts, ReceiveOperation, Environment, environment, success


struct Gate(Movable, UnsafeAuditedCapture):
    var lock: BlockingSpinLock
    var waiter: Optional[_RunWake]
    var entered: Atomic[Int64]
    var released: Atomic[Int64]
    var finished: Atomic[Int64]
    var socket_drops: Atomic[Int64]
    var socket_address: Atomic[Int64]
    var context_address: Atomic[Int64]
    var stable: Atomic[Int64]
    var masked: Atomic[Int64]
    var io_entered: Atomic[Int64]
    var io_ready: Atomic[Int64]
    var io_finished: Atomic[Int64]
    var ordered: Atomic[Int64]
    var fail_dispose: Bool

    @staticmethod
    def audit_capture():
        pass

    def __init__(out self, fail_dispose: Bool):
        self.lock = BlockingSpinLock()
        self.waiter = None
        self.entered = Atomic[Int64](0)
        self.released = Atomic[Int64](0)
        self.finished = Atomic[Int64](0)
        self.socket_drops = Atomic[Int64](0)
        self.socket_address = Atomic[Int64](0)
        self.context_address = Atomic[Int64](0)
        self.stable = Atomic[Int64](1)
        self.masked = Atomic[Int64](1)
        self.io_entered = Atomic[Int64](0)
        self.io_ready = Atomic[Int64](0)
        self.io_finished = Atomic[Int64](0)
        self.ordered = Atomic[Int64](1)
        self.fail_dispose = fail_dispose


@fieldwise_init
struct BackendOperation(PendingOperation, UnsafeAuditedCapture):
    comptime A = NoneType
    comptime E = Defect
    var gate: SharedSlot[Gate]
    var disposal: Bool
    var message: Optional[WebSocketMessage]
    var address: Int

    @staticmethod
    def audit_capture():
        require_owned_capture[SharedSlot[Gate]]()
        require_owned_capture[WebSocketMessage]()

    def cancelled(self) -> Defect:
        return Defect(8701, "application socket operation interrupted")

    def driver_lost(self) -> Defect:
        return Defect(8702, "application socket driver lost")

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[NoneType, Defect]]:
        var cell = self.gate._unsafe_mut_pointer()
        if not self.disposal:
            cell[].io_entered.store(1)
            if cell[].io_ready.load() == 0:
                return None
            self.message = None
            cell[].io_finished.store(1)
            return Outcome[NoneType, Defect].success(None)
        var current = Int(Pointer(to=self))
        if self.address == 0:
            self.address = current
        elif self.address != current:
            cell[].stable.store(0)
        var context_address = Int64(Int(Pointer(to=context)))
        if cell[].context_address.load() == 0:
            cell[].context_address.store(context_address)
        elif cell[].context_address.load() != context_address:
            cell[].stable.store(0)
        if context.mask_depth < 1:
            cell[].masked.store(0)
        if cell[].io_entered.load() != 0 and cell[].io_finished.load() == 0:
            cell[].ordered.store(0)
        cell[].lock.lock(1)
        if cell[].released.load() == 0:
            try:
                context._arm_wake(cell[].waiter)
            except:
                _ = cell[].lock.unlock(1)
                abort("native fixture disposal wake admission refused")
            cell[].entered.store(1)
            _ = cell[].lock.unlock(1)
            return None
        _ = cell[].lock.unlock(1)
        cell[].finished.store(1)
        if cell[].fail_dispose:
            return Outcome[NoneType, Defect].failure(
                Defect(8723, "application backend disposal rejected")
            )
        return Outcome[NoneType, Defect].success(None)


@fieldwise_init
struct Socket(UnsafeAuditedCapture, WebSocket):
    comptime Send = BackendOperation
    comptime Receive = ReceiveOperation
    comptime Close = BackendOperation
    comptime Dispose = BackendOperation
    var gate: SharedSlot[Gate]
    var facts: SharedSlot[Facts]

    @staticmethod
    def audit_capture():
        require_owned_capture[SharedSlot[Gate]]()
        require_owned_capture[SharedSlot[Facts]]()

    def __deinit__(deinit self):
        _ = self.gate._unsafe_mut_pointer()[].socket_drops.fetch_add(1)

    def send(
        self,
        var message: WebSocketMessage,
        mut context: RunContext,
        memory: PreparedMemory,
    ) raises MemoryError -> Self.Send:
        return BackendOperation(self.gate.try_clone(), False, message^, 0)

    def receive(
        self,
        buffer: Int,
        mut context: RunContext,
        memory: PreparedMemory,
        var description: WebSocketTextStorage,
    ) raises MemoryError -> Self.Receive:
        return ReceiveOperation(self.facts.try_clone(), description^, 0)

    def close(
        self, mut context: RunContext, memory: PreparedMemory
    ) raises MemoryError -> Self.Close:
        return BackendOperation(self.gate.try_clone(), False, None, 0)

    def abort(self) -> Outcome[NoneType, Defect]:
        if self.gate.value().socket_address.load() != Int64(
            Int(Pointer(to=self))
        ):
            self.gate._unsafe_mut_pointer()[].stable.store(0)
        _ = self.facts._unsafe_mut_pointer()[].aborts.fetch_add(1)
        return Outcome[NoneType, Defect].success(None)

    def subprotocol(ref self) -> Optional[StringSpan[origin_of(self)]]:
        self.gate._unsafe_mut_pointer()[].socket_address.store(
            Int64(Int(Pointer(to=self)))
        )
        return None


def identity(var error: WebSocketError) -> WebSocketError:
    return error^


__async def unblock_native(gate: SharedSlot[Gate]) raises -> Bool:
    var cell = gate._unsafe_mut_pointer()
    var deadline = monotonic() + 5_000_000_000
    var parked = False
    while not parked and monotonic() < deadline:
        cell[].lock.lock(1)
        if case .some(ref wake) = cell[].waiter:
            var native = wake._owner._unsafe_mut_pointer()
            native[].gate.lock(1)
            parked = Bool(native[].waiter)
            _ = native[].gate.unlock(1)
        _ = cell[].lock.unlock(1)
        if not parked:
            _suspend_async(_schedule_resume)
    cell[].lock.lock(1)
    var retained = (
        cell[].socket_drops.load() == 0 and cell[].finished.load() == 0
    )
    cell[].released.store(1)
    var wake: Optional[_RunWake] = None
    if cell[].waiter:
        wake = cell[].waiter.take()
    _ = cell[].lock.unlock(1)
    if case .some(ref selected) = wake:
        selected.notify()
    return parked and retained


def check_report(
    var outcome: Outcome[NoneType, FailureReason[WebSocketError]], failed: Bool
) raises:
    var reason: Optional[FailureReason[WebSocketError]] = None
    try:
        _ = outcome^.take()
    except error:
        reason = error^
    assert_equal(Bool(reason), failed)
    if not failed:
        return
    var details: Optional[Finalization[WebSocketError]] = None
    try:
        _ = reason.take().into_primary()
    except report:
        details = report^
    guard case .some(var report) = details^ else:
        raise Error("native disposal cleanup custody missing")
    assert_true(report.primary.is_success())
    assert_equal(report.cleanups.count(), 1)
    var record = report.cleanups.pop()
    var code = record.take().visit[Int](
        lambda (error: WebSocketError) -> Int: error.with_transport(
            lambda (
                operation: WebSocketOperation, cause: Defect
            ) -> Int: cause.code if operation.code()
            == WebSocketOperation.Dispose.code() else -1
        ).or_else(-1),
        lambda (error: Defect) -> Int: error.code,
        lambda () -> Int: -1,
        lambda (error: Refusal) -> Int: error.code,
        lambda (error: ProviderFailure) -> Int: error.code,
    )
    assert_equal(code, 8723)


def exercise[mode: Int](failed: Bool, accepted_io: Bool = False) raises:
    var plan = MemoryPlan(64 * 1024 * 1024)
    var env, facts = environment(List[WebSocketFrame]())
    var backing = env.memory().try_clone()
    var gate = backing.reserve[Gate]().initialize(Gate(failed)).share()
    var metadata = WebSocketMetadataMemory.prepare(
        plan, WebSocketMetadataCapacity(2, 64, 2, 2, 16, 4, 32)
    )
    var cleanup = PreparedCleanupConfig[WebSocketError].new(
        PreparedCleanupPool[WebSocketError].prepare(plan, 8, 2),
        PreparedMemory(16, 16384),
    )
    var recipes = PreparedMemory(128, 32768)
    var selected = WebSocketMemory[Socket].prepare(
        plan,
        WebSocketMemoryCapacity(2, 4, 2, 2, 2, 4, 2, 8),
        recipes,
        cleanup,
        metadata,
    )
    var limits = WebSocketLimits(8, 4, Duration.from_milliseconds(10))
    var reservation = selected.reserve(limits)
    var native = (
        backing.reserve[Socket]()
        .initialize(Socket(gate.try_clone(), facts.try_clone()))
        .share()
    )
    var owned = OwnedWebSocket[Socket].from_regional(
        native^, BackendOperation(gate.try_clone(), True, None, 0)
    )
    var socket = WebSocketConnection[Socket].new(owned^, limits, reservation^)
    var context = RunContext()
    comptime if mode == 3:
        var task = create_raising_task(unblock_native(gate))
        _ = socket^
        assert_true(task^.wait())
    else:
        var sending = socket.send[Environment](
            WebSocketMessage.text(WebSocketText.from_owned(String("x")))
        )
        var graph = _GraphState[NoneType, WebSocketError, Environment]()
        var io_context = RunContext()
        if accepted_io:
            while gate.value().io_entered.load() == 0:
                assert_true(not graph._unsafe_poll(sending, env, io_context))
        var release = socket^.release(
            cleanup.reserve_failures(backing), identity
        )
        assert_true(not release.poll(context))
        if accepted_io:
            assert_equal(gate.value().entered.load(), 0)
            assert_equal(gate.value().finished.load(), 0)
            gate._unsafe_mut_pointer()[].io_ready.store(1)
            while True:
                if case .some(var result) = graph._unsafe_poll(
                    sending, env, io_context
                ):
                    _ = success(result^)
                    break
        _ = graph^
        _ = sending^
        _ = io_context^
        var task = create_raising_task(unblock_native(gate))
        var terminal: Optional[
            Outcome[NoneType, FailureReason[WebSocketError]]
        ] = None
        comptime if mode == 0:
            while True:
                if case .some(var result) = release.poll(context):
                    terminal = result^
                    break
                sleep(0.00001)
            _ = release^
        elif mode == 1:
            terminal = release.settle_driver_loss_outcome()
            _ = release^
        else:
            _ = release^
        assert_true(task^.wait())
        comptime if mode == 0:
            check_report(terminal.take(), failed)
        elif mode == 1:
            if failed:
                check_report(terminal.take(), True)
            else:
                var lost = False
                try:
                    _ = terminal.take().take()
                except reason:
                    try:
                        lost = reason^.into_primary().is_defect()
                    except:
                        raise Error("unexpected composite driver-loss reason")
                assert_true(lost)
    assert_equal(gate.value().finished.load(), 1)
    assert_equal(gate.value().socket_drops.load(), 1)
    assert_equal(gate.value().stable.load(), 1)
    assert_equal(gate.value().masked.load(), 1)
    assert_equal(gate.value().ordered.load(), 1)
    assert_equal(facts.value().aborts.load(), 1)
    _ = context^
    _ = selected^
    _ = cleanup^
    _ = metadata^
    assert_equal(recipes.usage().active, 0)
    _ = env^
    _ = facts^
    _ = gate^
    assert_equal(backing.usage().active, 0)


def main() raises:
    exercise[0](False, True)
    exercise[0](True, True)
    exercise[1](False)
    exercise[1](True)
    exercise[2](False)
    exercise[2](True)
    exercise[3](False)
    exercise[3](True)
