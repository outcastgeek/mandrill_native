"""Cold synchronized-reference operations using the canonical graph cursor."""
from .synchronized_ref import (
    SynchronizedRef,
    SynchronizedRefMemory,
    SynchronizedRefReservation,
    SynchronizedRefError,
    SynchronizedRefAcquire,
    SynchronizedRefWrite,
    Snapshot,
)
from ..core.computation import Effect, Exit, _GraphState
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.outcome import (
    Outcome,
    FailureReason,
    Defect,
    LibraryDefect,
    PrimaryOutcome,
    Finalization,
    CleanupFailure,
    CleanupRecord,
    ReadyCleanup,
)
from ..memory.storage import HasMemory, PreparedMemory, MemoryError, Reservation
from ..runtime.poll import ComposedOperation, RunContext, _poll_operation


trait HasSynchronizedRef(HasMemory):
    comptime Value: Movable & Deinitable

    def synchronized_ref(ref self) -> ref[self] SynchronizedRef[Self.Value]:
        ...


trait HasSynchronizedRefMemory(HasMemory):
    comptime Value: Movable & Deinitable

    def synchronized_ref_memory(
        ref self,
    ) -> ref[self] SynchronizedRefMemory[Self.Value]:
        ...


def _make[
    R: HasSynchronizedRefMemory,
    E: Movable & Deinitable,
    initial: def(mut R) thin -> Outcome[R.Value, E],
    on_error: def(SynchronizedRefError) thin -> E,
](unused: NoneType, mut environment: R) -> Outcome[SynchronizedRef[R.Value], E]:
    var reservation: SynchronizedRefReservation[R.Value]
    try:
        reservation = environment.synchronized_ref_memory().reserve()
    except error:
        return Outcome[SynchronizedRef[R.Value], E].failure(on_error(error))
    try:
        var prepared = initial(environment)
        return Outcome[SynchronizedRef[R.Value], E].success(
            reservation^.initialize(prepared^.take())
        )
    except error:
        return Outcome[SynchronizedRef[R.Value], E].failure(error^)


def make_synchronized_ref[
    R: HasSynchronizedRefMemory,
    E: Movable & Deinitable,
    initial: def(mut R) thin -> Outcome[R.Value, E],
    on_error: def(SynchronizedRefError) thin -> E,
    on_memory: def(MemoryError) thin -> E,
](mut construction: PreparedMemory) -> Effect[SynchronizedRef[R.Value], E, R]:
    """Reserve instance, initial version and gate before invoking the factory.
    """
    return Effect[SynchronizedRef[R.Value], E, R].leaf[
        NoneType, _make[R, E, initial, on_error], on_memory
    ](None, construction)


def _read[
    R: HasSynchronizedRef,
    E: Movable & Deinitable,
    on_memory: def(MemoryError) thin -> E,
](unused: NoneType, mut environment: R) -> Outcome[Snapshot[R.Value], E]:
    try:
        return Outcome[Snapshot[R.Value], E].success(
            environment.synchronized_ref().read_now()
        )
    except error:
        return Outcome[Snapshot[R.Value], E].failure(on_memory(error))


def read_synchronized_ref[
    R: HasSynchronizedRef,
    E: Movable & Deinitable,
    on_memory: def(MemoryError) thin -> E,
](mut construction: PreparedMemory) -> Effect[Snapshot[R.Value], E, R]:
    """Retain the current immutable version without waiting for a writer."""
    return Effect[Snapshot[R.Value], E, R].leaf[
        NoneType, _read[R, E, on_memory], on_memory
    ](None, construction)


struct _Modify[
    R: HasSynchronizedRef,
    B: Movable & Deinitable,
    ErrorType: Movable & Deinitable,
    update: def(var Snapshot[R.Value], mut R) thin -> Effect[
        Tuple[B, R.Value], ErrorType, R
    ],
    on_error: def(SynchronizedRefError) thin -> ErrorType,
    on_memory: def(MemoryError) thin -> ErrorType,
](ComposedOperation, UnsafeAuditedCapture):
    comptime A = Self.B
    comptime E = FailureReason[Self.ErrorType]
    var acquisition: Optional[SynchronizedRefAcquire[Self.R.Value]]
    var write: Optional[SynchronizedRefWrite[Self.R.Value]]
    var program: Optional[
        Effect[Tuple[Self.B, Self.R.Value], Self.ErrorType, Self.R]
    ]
    var state: _GraphState[Tuple[Self.B, Self.R.Value], Self.ErrorType, Self.R]
    var failure: Optional[Self.E]
    var cleanup: Optional[Reservation[CleanupRecord[Self.ErrorType]]]
    var _unsafe_environment: Pointer[Self.R, MutUnsafeUntrackedOrigin]
    var interrupted: Bool
    var done: Bool
    var loss_context: Optional[RunContext]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.R]()
        require_owned_capture[Self.B]()
        require_owned_capture[Self.ErrorType]()
        # The enclosing pending frame retires before its invocation's R. The
        # pointer is used exclusively by the parent driver, never by a worker.

    def __init__(out self, mut environment: Self.R):
        self.acquisition = None
        self.write = None
        self.program = None
        self.state = _GraphState[
            Tuple[Self.B, Self.R.Value], Self.ErrorType, Self.R
        ]()
        self.failure = None
        self.cleanup = None
        self._unsafe_environment = Pointer[Self.R, MutUnsafeUntrackedOrigin](
            unsafe_from_address=Int(Pointer(to=environment))
        )
        self.interrupted = False
        self.done = False
        self.loss_context = None
        try:
            self.cleanup = environment.memory().reserve[
                CleanupRecord[Self.ErrorType]
            ]()
        except error:
            self.failure = Self.E.expected(Self.on_memory(error))
            return
        try:
            self.acquisition = environment.synchronized_ref().begin_write()
        except error:
            self.failure = Self.E.expected(Self.on_error(error))

    def _finish(
        mut self, var primary: Optional[Self.E] = None
    ) -> Optional[Self.E]:
        self.state = _GraphState[
            Tuple[Self.B, Self.R.Value], Self.ErrorType, Self.R
        ]()
        self.program = None
        self.acquisition = None
        self.done = True
        if self.write:
            try:
                self.write.take().abort()
            except error:
                var ready = ReadyCleanup[Self.ErrorType](
                    self.cleanup.take(),
                    CleanupFailure[Self.ErrorType].failure(
                        Self.on_error(error)
                    ),
                )
                var base = PrimaryOutcome[Self.ErrorType].succeeded()
                if primary:
                    try:
                        base = primary.take().into_primary()
                    except details:
                        details.append_cleanup(ready^)
                        return Self.E.finalization_failed(details^)
                return Self.E.finalization_failed(
                    Finalization[Self.ErrorType](base^, ready^)
                )
        self.cleanup = None
        return primary^

    def _fail(mut self, var reason: Self.E) -> Outcome[Self.A, Self.E]:
        var finished = self._finish(reason^)
        return Outcome[Self.A, Self.E].failure(finished.take())

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        if self.done:
            return None
        if self.failure:
            var reason = self.failure.take()
            return self._fail(reason^)
        if not self.loss_context:
            try:
                self.loss_context = context.try_capture(
                    self._unsafe_environment[].memory()
                )
            except error:
                return self._fail(Self.E.expected(Self.on_memory(error)))
        if not self.program:
            if self.interrupted or context.interrupted():
                return self._fail(Self.E.interrupted())
            var granted = _poll_operation(self.acquisition.value(), context)
            if not granted:
                return None
            try:
                var terminal = granted.take()
                self.write = terminal^.take()
            except error:
                if self.interrupted or context.interrupted():
                    return self._fail(Self.E.interrupted())
                return self._fail(Self.E.expected(Self.on_error(error)))
            self.acquisition = None
            if self.interrupted or context.interrupted():
                return self._fail(Self.E.interrupted())
            var current: Snapshot[Self.R.Value]
            try:
                current = self.write.value().snapshot()
            except error:
                return self._fail(Self.E.expected(Self.on_memory(error)))
            if self.interrupted or context.interrupted():
                return self._fail(Self.E.interrupted())
            self.program = Self.update(current^, self._unsafe_environment[])
        if self.interrupted:
            context.request_cancel()
        var ready = self.state._unsafe_poll(
            self.program.value(), self._unsafe_environment[], context
        )
        if not ready:
            return None
        var output: Self.B
        var replacement: Self.R.Value
        try:
            var terminal = ready.take()
            var pair = terminal^.take()
            output, replacement = pair^
        except reason:
            return self._fail(reason^)
        if self.interrupted or context.interrupted():
            return self._fail(Self.E.interrupted())
        try:
            var previous = self.write.value().commit(replacement^)
            _ = previous^
        except error:
            return self._fail(Self.E.expected(Self.on_error(error)))
        var released = self._finish()
        if released:
            return Outcome[Self.A, Self.E].failure(released.take())
        return Outcome[Self.A, Self.E].success(output^)

    def request_interrupt(mut self):
        self.interrupted = True
        if self.acquisition:
            self.acquisition.value().request_interrupt()
        self.state._request_interrupt()

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))

    def settle_driver_loss(mut self) -> Self.E:
        var reason: Optional[Self.E] = None
        if self.program:
            self.loss_context.value().mask_depth = 0
            self.loss_context.value().request_cancel()
            reason = self.state._unsafe_settle_driver_loss(
                self.program.value(),
                self._unsafe_environment[],
                self.loss_context.value(),
            )
        if not reason:
            reason = self.driver_lost()
        reason = self._finish(reason^)
        if reason:
            return reason.take()
        return self.driver_lost()


def _modify[
    R: HasSynchronizedRef,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    update: def(var Snapshot[R.Value], mut R) thin -> Effect[
        Tuple[B, R.Value], E, R
    ],
    on_error: def(SynchronizedRefError) thin -> E,
    on_memory: def(MemoryError) thin -> E,
](unused: NoneType, mut environment: R) -> _Modify[
    R, B, E, update, on_error, on_memory
]:
    return _Modify[R, B, E, update, on_error, on_memory](environment)


def modify_synchronized_ref[
    R: HasSynchronizedRef,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    update: def(var Snapshot[R.Value], mut R) thin -> Effect[
        Tuple[B, R.Value], E, R
    ],
    on_error: def(SynchronizedRefError) thin -> E,
    on_memory: def(MemoryError) thin -> E,
](mut construction: PreparedMemory) -> Effect[B, E, R]:
    """Hold the admitted writer across actual child settlement, then commit once.

    Callback E, interruption and driver loss leave the installed version intact.
    The canonical child cursor owns all suspension and cleanup transitions.
    """
    return Effect[B, E, R].pending_reason[
        NoneType,
        _Modify[R, B, E, update, on_error, on_memory],
        _modify[R, B, E, update, on_error, on_memory],
        on_memory,
    ](None, construction)
