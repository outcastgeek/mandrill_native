"""Canonical close retains native cleanup, affine errors and resource custody."""
from effect.core.computation import Effect, HasMemory, _GraphState
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from effect.core.outcome import Outcome, FailureReason, PrimaryOutcome
from effect.memory.storage import PreparedMemory, MemoryError, SharedSlot
from effect.runtime.poll import PendingOperation, RunContext
from effect.runtime.native_future import FutureFactory, FutureContext
from effect.runtime.trace import SpanId
from effect.runtime.wake import _schedule_resume
from effect.scope.shared import (
    SharedScope,
    ScopeClosedWait,
    ScopeCloseStatus,
    _SharedScopeGate,
)
from std.atomic import Atomic
from std.builtin._coroutine import Coroutine, AnyCoroutine, _suspend_async
from std.runtime._asyncrt import create_task
from std.utils.lock import BlockingSpinLock
from std.os import abort
from std.time import sleep
from std.testing import assert_equal, assert_true


struct Gate(Movable, UnsafeAuditedCapture):
    var lock: BlockingSpinLock
    var handle: Optional[AnyCoroutine]
    var entered: Atomic[Int64]
    var finished: Atomic[Int64]
    var resource_drops: Atomic[Int64]
    var environment_drops: Atomic[Int64]
    var error_drops: Atomic[Int64]
    var contexts: Atomic[Int64]

    @staticmethod
    def audit_capture():
        pass

    def __init__(out self):
        self.lock = BlockingSpinLock()
        self.handle = None
        self.entered = Atomic(Int64(0))
        self.finished = Atomic(Int64(0))
        self.resource_drops = Atomic(Int64(0))
        self.environment_drops = Atomic(Int64(0))
        self.error_drops = Atomic(Int64(0))
        self.contexts = Atomic(Int64(0))


comptime Control = SharedSlot[Gate]


@fieldwise_init
struct DomainError(Movable):
    var code: Int
    var control: Optional[Control]

    def __deinit__(deinit self):
        if case .some(ref held) = self.control:
            _ = held._unsafe_mut_pointer()[].error_drops.fetch_add(1)


@fieldwise_init
struct Resource(Movable):
    var control: Control

    def __deinit__(deinit self):
        _ = self.control._unsafe_mut_pointer()[].resource_drops.fetch_add(1)


@fieldwise_init
struct Environment(HasMemory):
    var backing: PreparedMemory
    var control: Control

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.backing

    def __deinit__(deinit self):
        _ = self.control._unsafe_mut_pointer()[].environment_drops.fetch_add(1)


def refusal(error: MemoryError) -> DomainError:
    return DomainError(-error.code, None)


__async def native_release(control: Control) -> NoneType:
    @inline(.always)
    def register(handle: AnyCoroutine) {control}:
        var cell = control._unsafe_mut_pointer()
        cell[].lock.lock(1)
        cell[].handle = handle
        cell[].entered.store(1)
        _ = cell[].lock.unlock(1)

    _suspend_async(register)
    control._unsafe_mut_pointer()[].finished.store(1)
    return None


@fieldwise_init
struct Factory(FutureFactory):
    comptime Value = NoneType
    comptime Environment = Environment
    var control: Control
    var cleanup: PreparedMemory

    def make(
        ref self, ref environment: Environment, mut context: FutureContext
    ) raises MemoryError -> Coroutine[
        NoneType, origin_of(self, environment, context)._mlir_origin
    ]:
        var span = context.trace.span_text()
        if (
            context.work.same_backing(self.cleanup)
            and context.cleanup.same_backing(self.cleanup)
            and span
        ):
            if String(span.value()) == "canonical-native-close":
                self.control._unsafe_mut_pointer()[].contexts.store(1)
        return native_release(self.control)


@fieldwise_init
struct Capture(Movable):
    var recipe: Effect[NoneType, DomainError, Environment]
    var environment: Environment
    var resource: Resource


@fieldwise_init
struct Release(PendingOperation, UnsafeAuditedCapture):
    comptime A = NoneType
    comptime E = FailureReason[DomainError]
    var capture: SharedSlot[Capture]
    var graph: _GraphState[NoneType, DomainError, Environment]

    @staticmethod
    def audit_capture():
        require_owned_capture[Capture]()
        # The private graph cursor borrows only this retained capture cell.

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.interrupted()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[NoneType, Self.E]]:
        if context.interrupted() or context.mask_depth < 1:
            return Outcome[NoneType, Self.E].failure(Self.E.interrupted())
        var cell = self.capture._unsafe_mut_pointer()
        var result = self.graph._unsafe_poll(
            cell[].recipe, cell[].environment, context
        )
        if not result:
            return None
        try:
            _ = result.take().take()
        except reason:
            return Outcome[NoneType, Self.E].failure(reason^)
        try:
            return Outcome[NoneType, Self.E].failure(
                Self.E.expected(
                    DomainError(29, cell[].resource.control.try_clone())
                )
            )
        except:
            return Outcome[NoneType, Self.E].failure(Self.E.interrupted())

    def settle_driver_loss(mut self) -> Self.E:
        # Native completion is joined while the captured R and resource live.
        var protected = RunContext()
        protected.mask_depth = 1
        while True:
            var result = self.poll(protected)
            if result:
                try:
                    _ = result.take().take()
                except reason:
                    return reason^
                return self.driver_lost()
            sleep(0.0001)


def release(
    capture: SharedSlot[Capture], primary: PrimaryOutcome[DomainError]
) -> Release:
    try:
        return Release(
            capture.try_clone(),
            _GraphState[NoneType, DomainError, Environment](),
        )
    except:
        abort("release capture owner limit")


__async def observe(mut waiter: ScopeClosedWait[DomainError]) -> Int:
    return (__await waiter).kind


__async def release_when_parked(control: Control) -> Bool:
    var cell = control._unsafe_mut_pointer()
    while cell[].entered.load() == 0:
        _suspend_async(_schedule_resume)
    cell[].lock.lock(1)
    var held = (
        cell[].resource_drops.load() == 0
        and cell[].environment_drops.load() == 0
        and cell[].error_drops.load() == 0
    )
    var handle = cell[].handle.take()
    _ = cell[].lock.unlock(1)
    _schedule_resume(handle)
    return held


def exercise[lose_closer: Bool]() raises:
    var memory = PreparedMemory(96, 16384)
    var cleanup = PreparedMemory(48, 16384)
    var construction = PreparedMemory(16, 16384)
    var control = memory.reserve[Gate]().initialize(Gate()).share()
    var scope = SharedScope[DomainError].prepare(memory, 1)
    var source = RunContext()
    source._cleanup_frames = cleanup.try_clone()
    source.trace.span = SpanId("canonical-native-close", memory)
    scope._capture_cleanup_context(source)
    var recipe = Effect[NoneType, DomainError, Environment].from_future[
        Factory, refusal
    ](Factory(control.try_clone(), cleanup.try_clone()), construction)
    var registration = scope.register_release[
        SharedSlot[Capture], Release, release
    ](
        memory,
        memory.reserve[Capture]()
        .initialize(
            Capture(
                recipe^,
                Environment(memory.try_clone(), control.try_clone()),
                Resource(control.try_clone()),
            )
        )
        .share(),
    )
    _ = registration.poll(source)
    _ = registration^
    _ = source^
    var cold = scope.close_operation(memory)
    _ = cold^
    var abandoned = scope.closed_wait(memory)
    _ = abandoned^
    assert_true(scope.is_open())
    var waiter = scope.closed_wait(memory)
    var task = create_task(observe(waiter))
    var registered = False
    while not registered:
        var gate = _SharedScopeGate(Pointer(to=scope._state))
        registered = Bool(waiter._record.value().handle)
        _ = gate^
        if not registered:
            sleep(0.0001)
    var closer = scope.close_operation(memory)
    var close_wake = (
        closer._driver.driver.value()
        .payload.value()
        .value()
        .context._wake.value()
        .try_clone()
    )
    comptime if not lose_closer:
        scope.begin_close(
            PrimaryOutcome[DomainError].failed(
                DomainError(17, control.try_clone())
            )
        )
    var polling = RunContext()
    comptime if lose_closer:
        _ = closer.poll(polling)
    else:
        _ = scope.poll_close(polling)
    # A close acknowledgement and a native observer may disappear independently.
    var joining = scope.close_operation(memory)
    _ = joining.poll(polling)
    _ = joining^
    while control.value().entered.load() == 0:
        sleep(0.0001)
    comptime if lose_closer:
        var parked = False
        while not parked:
            var wake = close_wake._owner._unsafe_mut_pointer()
            wake[].gate.lock(1)
            parked = Bool(wake[].waiter)
            _ = wake[].gate.unlock(1)
            if not parked:
                sleep(0.0001)
    var release_task = create_task(release_when_parked(control))
    comptime if lose_closer:
        _ = closer^
    else:
        while not scope.poll_close(polling):
            sleep(0.0001)
        _ = closer^
    var retained = release_task.wait()
    var status = task.wait()
    assert_true(retained)
    assert_equal(status, ScopeCloseStatus.Failed)
    assert_equal(control.value().contexts.load(), Int64(1))
    assert_equal(control.value().finished.load(), Int64(1))
    assert_equal(control.value().resource_drops.load(), Int64(1))
    assert_equal(control.value().environment_drops.load(), Int64(1))
    assert_equal(control.value().error_drops.load(), Int64(0))
    # Status-only observers leave both affine errors in canonical custody.
    assert_equal(scope._state.value().report.value().cleanups.count(), 1)
    assert_equal(
        scope._state.value().report.value().primary.is_failure(),
        not lose_closer,
    )
    _ = waiter^
    _ = scope^
    assert_equal(
        control.value().error_drops.load(), Int64(1 if lose_closer else 2)
    )
    _ = close_wake^
    _ = polling^
    _ = control^
    assert_equal(memory.usage().active, 0)
    assert_equal(cleanup.usage().active, 0)
    assert_equal(construction.usage().active, 0)


def main() raises:
    exercise[False]()
    exercise[True]()
