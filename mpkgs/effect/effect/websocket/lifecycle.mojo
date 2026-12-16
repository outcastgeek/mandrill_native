"""Socket abort, handshake close and protected native disposal ownership."""
from std.builtin.rebind import rebind_var, rebind
from std.utils.lock import BlockingScopedLock
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.computation import Effect, EffectConstruction, HasMemory
from ..core.outcome import (
    Outcome,
    FailureReason,
    Defect,
    LibraryDefect,
    CleanupRecord,
    Refusal,
)
from ..memory.storage import (
    PreparedMemory,
    MemoryError,
    SharedSlot,
    Reservation,
)
from ..memory.cleanup import PreparedCleanupReservation
from ..runtime.poll import PendingOperation, RunContext
from .transport import WebSocket
from .errors import WebSocketError, WebSocketOperation
from .connection import _Inner
from .close_driver import _ShutdownResult


def _memory(error: MemoryError) -> WebSocketError:
    return WebSocketError.memory(error.copy())


def _abort_inner[
    S: WebSocket
](mut state: _Inner[S]) -> Outcome[NoneType, WebSocketError]:
    state.ended.store(1)
    state.controls.value().sending.close()
    state.controls.value().receiving.close()
    var aborted = state.socket.abort()
    try:
        _ = aborted^.take()
    except defect:
        return Outcome[NoneType, WebSocketError].failure(
            WebSocketError.transport(WebSocketOperation.Abort, defect^)
        )
    return Outcome[NoneType, WebSocketError].success(None)


def abort_now[
    S: WebSocket
](owner: SharedSlot[_Inner[S]]) -> Outcome[NoneType, WebSocketError]:
    var result = _abort_inner(owner._unsafe_mut_pointer()[])
    _ = owner
    return result^


def _claim_shutdown[S: WebSocket](mut state: _Inner[S]) -> Bool:
    # Claim before abort: a duplicate release must not touch native ownership.
    with BlockingScopedLock(state.gate):
        return state.shutdown.claim()


def _activate_shutdown[S: WebSocket](mut state: _Inner[S]):
    var error: Optional[WebSocketError] = None
    var aborted = _abort_inner(state)
    try:
        _ = aborted^.take()
    except cause:
        error = cause^
    state.controls.value().closing.close()
    state.controls.value().operations.stop_now()
    # The worker owns independent shutdown metadata, never this _Inner.
    state.shutdown.begin(error^)


def _begin_shutdown[S: WebSocket](mut state: _Inner[S]) -> Bool:
    if not _claim_shutdown(state):
        return False
    _activate_shutdown(state)
    return True


def _abort[
    S: WebSocket, R: HasMemory
](owner: SharedSlot[_Inner[S]], mut env: R) -> Outcome[
    NoneType, WebSocketError
]:
    return abort_now(owner)


def abort[
    S: WebSocket, R: HasMemory
](owner: SharedSlot[_Inner[S]]) -> Effect[NoneType, WebSocketError, R]:
    try:
        var construction = EffectConstruction[WebSocketError, R](
            owner.value().recipes.try_clone(), _memory
        )
        var recipe = Effect[NoneType, WebSocketError, R]._leaf_with_storage[
            SharedSlot[_Inner[S]], _abort[S, R]
        ](construction, owner.try_clone())
        var memory = construction.memory().try_clone()
        return recipe^.uninterruptible(memory)
    except error:
        return Effect[NoneType, WebSocketError, R].refused(error^, _memory)


struct WebSocketRelease[
    S: WebSocket,
    Domain: Movable & Deinitable,
    Mapper: def(var WebSocketError) -> Domain,
](PendingOperation, UnsafeAuditedCapture):
    comptime A = NoneType
    comptime E = FailureReason[Self.Domain]
    var owner: SharedSlot[_Inner[Self.S]]
    var reservation: Optional[PreparedCleanupReservation[Self.Domain]]
    var mapper: Self.Mapper
    var primary: Optional[Self.E]
    var started: Bool
    var done: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.S]()
        require_owned_capture[Self.S.Dispose]()
        require_owned_capture[Self.Domain]()
        require_owned_capture[Self.Mapper]()

    def __init__(
        out self,
        var owner: SharedSlot[_Inner[Self.S]],
        var reservation: PreparedCleanupReservation[Self.Domain],
        var mapper: Self.Mapper,
    ):
        self.owner = owner^
        self.reservation = reservation^
        self.mapper = mapper^
        self.primary = None
        self.started = False
        self.done = False

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))

    def request_interrupt(mut self):
        # Acquired socket retirement remains protected through actual disposal.
        pass

    def _start(mut self, mut context: RunContext, capture: Bool = True) -> Bool:
        if self.started:
            return True
        var state = self.owner._unsafe_mut_pointer()
        if not _claim_shutdown(state[]):
            self.done = True
            return False
        if capture:
            try:
                state[].shutdown.capture_context(context)
            except error:
                # Accepted ownership still drains using its preadmitted
                # protected context before this refusal becomes observable.
                self.primary = Self.E.refused(
                    Refusal(error.requested, error.available, 0, error.code)
                )
        _activate_shutdown(state[])
        self.started = True
        return True

    def _released_twice(self) -> Outcome[NoneType, Self.E]:
        return Outcome[NoneType, Self.E].failure(
            Self.E.defected(Defect.library(LibraryDefect.ResourceReleasedTwice))
        )

    def _finish(
        mut self, var report: _ShutdownResult
    ) -> Outcome[NoneType, Self.E]:
        self.done = True
        var primary = Outcome[NoneType, Self.E].success(None)
        if self.primary:
            primary = Outcome[NoneType, Self.E].failure(self.primary.take())
        var cleanup = self.reservation.take().into_accumulator(primary^)
        var fallback: Optional[Reservation[CleanupRecord[Self.Domain]]] = None
        if report.abort_error:
            cleanup._unsafe_append_reason(
                Self.E.expected(self.mapper(report.abort_error.take())),
                fallback,
            )
        if report.dispose_error:
            cleanup._unsafe_append_reason(
                Self.E.expected(
                    self.mapper(
                        WebSocketError.transport(
                            WebSocketOperation.Dispose,
                            report.dispose_error.take(),
                        )
                    )
                ),
                fallback,
            )
        return cleanup^.finish()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[NoneType, Self.E]]:
        if self.done:
            return None
        if not self._start(context):
            return self._released_twice()
        var report = self.owner._unsafe_mut_pointer()[].shutdown.poll(context)
        guard case .some(var terminal) = report^ else:
            return None
        return self._finish(terminal^)

    def settle_driver_loss_outcome(mut self) -> Outcome[NoneType, Self.E]:
        if self.done:
            return Outcome[NoneType, Self.E].failure(self.driver_lost())
        var context = RunContext()
        if not self._start(context, False):
            return self._released_twice()
        # Standard Task wait joins the preadmitted independent worker. Disposal
        # remains at its stable address through accepted I/O drain and terminal.
        var report = self.owner._unsafe_mut_pointer()[].shutdown.join()
        guard case .some(var terminal) = report^ else:
            self.done = True
            return self._released_twice()
        var result = self._finish(terminal^)
        if result.is_success():
            return Outcome[NoneType, Self.E].failure(self.driver_lost())
        return result^

    def settle_driver_loss(mut self) -> Self.E:
        var result = self.settle_driver_loss_outcome()
        try:
            _ = result^.take()
        except reason:
            return reason^
        return self.driver_lost()


def release[
    S: WebSocket, E: Movable & Deinitable, Mapper: def(var WebSocketError) -> E
](
    var owner: SharedSlot[_Inner[S]],
    var reservation: PreparedCleanupReservation[E],
    var mapper: Mapper,
) -> WebSocketRelease[S, E, Mapper]:
    return WebSocketRelease[S, E, Mapper](owner^, reservation^, mapper^)


def drop_inner[S: WebSocket](mut state: _Inner[S]):
    # Keep socket/control authorities alive until actual native completion.
    # Starting and joining use storage admitted before the socket factory.
    _ = _begin_shutdown(state)
    _ = state.shutdown.join()


def _drop_inner[S: WebSocket](mut state: _Inner[S]):
    drop_inner(state)


from ..time.schedule import HasClock
from ..time.sleep_clock import SleepingClock, ClockError
from ..time.clock_wait import ClockTick
from ..http.memory import HttpAdmissionPermit
from ..concurrent.semaphore import PreparedSemaphorePermit
from .memory import SocketGateEnter, GateError


@fieldwise_init
struct _CloseCapture[S: WebSocket](Movable, UnsafeAuditedCapture):
    var owner: SharedSlot[_Inner[Self.S]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.S]()


struct WebSocketClose[S: WebSocket, C: SleepingClock](
    PendingOperation, UnsafeAuditedCapture
):
    comptime A = NoneType
    comptime E = FailureReason[WebSocketError]
    var owner: SharedSlot[_Inner[Self.S]]
    var clock: Optional[Self.C]
    var rest: Optional[PreparedCleanupReservation[WebSocketError]]
    var frames: Optional[PreparedMemory]
    var admission: Optional[HttpAdmissionPermit]
    var entering: Optional[SocketGateEnter]
    var permit: Optional[PreparedSemaphorePermit]
    var native: Optional[Self.S.Close]
    var timer: Optional[Self.C.Sleep]
    var gate_context: RunContext
    var provider_context: RunContext
    var timer_context: RunContext
    var primary: Optional[Self.E]
    var aborted: Optional[WebSocketError]
    var initial: Optional[Self.E]
    var prepared: Bool
    var captured: Bool
    var done: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.S]()
        require_owned_capture[Self.S.Close]()
        require_owned_capture[Self.C]()
        require_owned_capture[Self.C.Sleep]()
        comptime assert (
            Self.C.Sleep.A == ClockTick
        ), "SleepingClock.Sleep.A must be ClockTick"
        comptime assert (
            Self.C.Sleep.E == ClockError
        ), "SleepingClock.Sleep.E must be ClockError"

    def __init__(out self, var owner: SharedSlot[_Inner[Self.S]]):
        self.owner = owner^
        self.clock = None
        self.rest = None
        self.frames = None
        self.admission = None
        self.entering = None
        self.permit = None
        self.native = None
        self.timer = None
        self.gate_context = RunContext()
        self.provider_context = RunContext()
        self.timer_context = RunContext()
        self.primary = None
        self.aborted = None
        self.initial = None
        self.prepared = False
        self.captured = False
        self.done = False

    @staticmethod
    def make[
        R: HasMemory & HasClock
    ](
        capture: _CloseCapture[Self.S], mut env: R, context: RunContext
    ) raises MemoryError -> Self where (R.ClockType == Self.C):
        comptime assert (
            Self.C.Sleep.A == ClockTick
        ), "SleepingClock.Sleep.A must be ClockTick"
        comptime assert (
            Self.C.Sleep.E == ClockError
        ), "SleepingClock.Sleep.E must be ClockError"
        var result = Self(capture.owner.try_clone())
        ref root = result.owner.value()
        result.frames = context.work_memory(root.recipes)
        result.rest = root.cleanup.reserve_failures(result.frames.value())
        result.clock = rebind[Self.C](env.clock()).try_clone()
        result.gate_context.mask_depth = context.mask_depth
        result.gate_context.cancellation_requested = (
            context.cancellation_requested
        )
        try:
            result.admission = root.controls.value().operations.admit()
        except error:
            result.initial = Self.E.expected(
                WebSocketError.closed()
            ) if error.code == MemoryError.Closed else Self.E.expected(
                WebSocketError.memory(error^)
            )
        return result^

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))

    def request_interrupt(mut self):
        self.gate_context.request_cancel()
        self.provider_context.request_cancel()
        self.timer_context.request_cancel()
        if self.native:
            self.native.value().request_interrupt()
        if self.timer:
            self.timer.value().request_interrupt()

    def _retire(mut self):
        self.native = None
        self.timer = None
        self.entering = None
        self.permit = None
        self.admission = None
        self.clock = None
        self.done = True

    def _failure(mut self, var reason: Self.E) -> Outcome[NoneType, Self.E]:
        self._retire()
        return Outcome[NoneType, Self.E].failure(reason^)

    def _finish(
        mut self, var native: Outcome[NoneType, Defect]
    ) -> Outcome[NoneType, Self.E]:
        var failed: Optional[Defect] = None
        try:
            _ = native^.take()
        except defect:
            failed = defect^
        if not self.primary:
            self._retire()
            if failed:
                return Outcome[NoneType, Self.E].failure(
                    Self.E.expected(
                        WebSocketError.transport(
                            WebSocketOperation.Close, failed.take()
                        )
                    )
                )
            return Outcome[NoneType, Self.E].success(None)
        var primary = Outcome[NoneType, Self.E].failure(self.primary.take())
        var cleanup = self.rest.take().into_accumulator(primary^)
        var fallback: Optional[
            Reservation[CleanupRecord[WebSocketError]]
        ] = None
        if self.aborted:
            cleanup._unsafe_append_reason(
                Self.E.expected(self.aborted.take()), fallback
            )
        if failed:
            cleanup._unsafe_append_reason(
                Self.E.expected(
                    WebSocketError.transport(
                        WebSocketOperation.Close, failed.take()
                    )
                ),
                fallback,
            )
        self._retire()
        return cleanup^.finish()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[NoneType, Self.E]]:
        if self.done:
            return None
        if self.initial:
            return self._failure(self.initial.take())
        ref root = self.owner.value()
        if not self.prepared:
            if not self.captured:
                var requested = self.gate_context.cancellation_requested
                try:
                    self.gate_context = context.try_capture(root.recipes)
                    self.provider_context = context.try_capture(root.recipes)
                    self.timer_context = context.try_capture(root.recipes)
                except error:
                    return self._failure(
                        Self.E.expected(WebSocketError.memory(error^))
                    )
                self.provider_context.mask_depth = 0
                self.timer_context.mask_depth = 0
                self.provider_context._owns_wake_cancellation = False
                self.timer_context._owns_wake_cancellation = False
                self.provider_context._observes_wake_cancellation = False
                self.timer_context._observes_wake_cancellation = False
                self.captured = True
                if requested:
                    self.request_interrupt()
            if not self.entering:
                try:
                    self.entering = root.controls.value().closing.enter(
                        self.gate_context
                    )
                except error:
                    return self._failure(
                        Self.E.expected(WebSocketError.memory(error^))
                    )
            var waiting = self.entering.value().poll(self.gate_context)
            context._inherit_readiness(self.gate_context)
            if not waiting:
                return None
            var granted = waiting.take()
            self.entering = None
            try:
                self.permit = granted^.take()
            except error:
                if error.kind() == GateError.Interrupted:
                    return self._failure(Self.E.interrupted())
                if error.kind() == GateError.Closed:
                    return self._failure(
                        Self.E.expected(WebSocketError.closed())
                    )
                var memory_error = error.memory_error()
                return self._failure(
                    Self.E.expected(WebSocketError.memory(memory_error.take()))
                )
            try:
                self.timer = self.clock.value().sleep(
                    root.limits.close_timeout,
                    self.timer_context,
                    self.frames.value(),
                )
                self.native = root.socket.close(
                    self.provider_context, root.recipes
                )
            except error:
                return self._failure(
                    Self.E.expected(WebSocketError.memory(error^))
                )
            var expected = Int64(0)
            if not self.owner._unsafe_mut_pointer()[].ended.compare_exchange(
                expected, 1
            ):
                return self._failure(Self.E.expected(WebSocketError.closed()))
            root.controls.value().sending.close()
            self.prepared = True
        if self.provider_context.interrupted():
            self.native.value().request_interrupt()
        var native = self.native.value().poll(self.provider_context)
        context._inherit_readiness(self.provider_context)
        if native:
            var result = self._finish(
                rebind_var[Outcome[NoneType, Defect]](native.take())
            )
            if result.is_success():
                context._preserve_terminal_success = True
            return result^
        if self.primary:
            return None
        var tick = self.timer.value().poll(self.timer_context)
        context._inherit_readiness(self.timer_context)
        if not tick:
            return None
        self.timer = None
        var timer = rebind_var[Outcome[ClockTick, ClockError]](tick.take())
        try:
            _ = timer^.take()
            self.primary = Self.E.expected(WebSocketError.close_timeout())
        except error:
            if error.kind() == ClockError.Interrupted:
                self.primary = Self.E.interrupted()
            elif error.kind() == ClockError.Overflow:
                self.primary = Self.E.defected(
                    Defect.library(LibraryDefect.ClockDeadlineOverflow)
                )
            else:
                var parts = error^.into_parts()
                self.primary = Self.E.defected(parts^.unwrap[Defect]())
        var aborted = abort_now(self.owner)
        try:
            _ = aborted^.take()
        except error:
            self.aborted = error^
        # After the timer wins the provider is still owned through terminal.
        self.provider_context.mask_depth = 1
        return None

    def settle_driver_loss_outcome(mut self) -> Outcome[NoneType, Self.E]:
        if self.done:
            return Outcome[NoneType, Self.E].failure(self.driver_lost())
        if not self.prepared:
            return self._failure(self.driver_lost())
        self.timer = None
        self.native.value().request_interrupt()
        var native = rebind_var[Outcome[NoneType, Defect]](
            self.native.value().settle_driver_loss_outcome()
        )
        var result = self._finish(native^)
        if result.is_success():
            return Outcome[NoneType, Self.E].failure(self.driver_lost())
        return result^

    def settle_driver_loss(mut self) -> Self.E:
        var result = self.settle_driver_loss_outcome()
        try:
            _ = result^.take()
        except error:
            return error^
        return self.driver_lost()

    def __deinit__(deinit self):
        if self.prepared and not self.done:
            _ = self.settle_driver_loss_outcome()


def close[
    S: WebSocket, R: HasMemory & HasClock
](owner: SharedSlot[_Inner[S]]) -> Effect[
    NoneType, WebSocketError, R
] where conforms_to(R.ClockType, SleepingClock):
    comptime Result = Effect[NoneType, WebSocketError, R]
    comptime Operation = WebSocketClose[S, R.ClockType]
    try:
        var construction = EffectConstruction[WebSocketError, R](
            owner.value().recipes.try_clone(), _memory
        )
        return Result.pending_reason_with_storage[
            _CloseCapture[S], Operation, Operation.make[R]
        ](construction, _CloseCapture[S](owner.try_clone()))
    except error:
        return Result.refused(error^, _memory)
