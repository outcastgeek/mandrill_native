"""Scoped HTTP response ownership, exact read admission, and native retirement."""
from ..core.defect import LibraryDefect
from std.atomic import Atomic
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from effect.core.computation import Effect, EffectConstruction, HasMemory, Exit
from effect.core.defect import (
    PreparedPanicPool,
    PreparedPanicReservation,
    PreparedUtf8DiagnosticPool,
    PreparedUtf8DiagnosticReservation,
    Utf8Diagnostic,
    LibraryDefect,
)
from effect.scope.owner import ResourceValue
from effect.core.outcome import (
    Outcome,
    FailureReason,
    CleanupFailure,
    CleanupRecord,
    CleanupCustody,
    ReadyCleanup,
    Defect,
)
from effect.runtime.poll import PendingOperation, RunContext
from effect.memory.storage import (
    PreparedMemory,
    Reservation,
    SharedSlot,
    PoolLease,
    MemoryError,
)
from effect.memory.cleanup import (
    PreparedCleanupConfig,
    PreparedCleanupAccumulator,
)
from effect.http.body import (
    HttpBodyMemory,
    HttpBodyStorage,
    HttpBodyReadError,
    ReadAuthority,
    HttpBodyText,
    TextFailure,
)
from effect.http.headers import (
    HttpHeaders,
)
from effect.http.request import HttpStatus
from .memory import (
    HttpResponseMemory,
    HttpReadAdmission,
    HttpProviderDrain,
    HttpAdmissionPermit,
    HttpCapacityPermit,
    HttpDriverPermit,
)
from .construction import FetchFailure


from .lifecycle import (
    HttpBody,
    OwnedHttpBody,
    _check_body,
    _ResponseState,
    _ReadPermit,
    _CloseState,
    HttpResponseClose,
    _settle_http_operation,
)


@fieldwise_init
struct HttpBodyRead[B: HttpBody, ErrorType: Movable & Deinitable](
    PendingOperation, UnsafeAuditedCapture
):
    comptime A = HttpBodyStorage
    comptime E = HttpBodyReadError
    var _operation: Optional[Self.B.Read]
    var _context: RunContext
    var _authority: ReadAuthority
    var _permit: _ReadPermit[Self.B, Self.ErrorType]
    var _done: Bool
    var _abort: Optional[Reservation[CleanupRecord[Defect]]]
    var _aborted: Bool
    var _destination: Optional[HttpBodyStorage]
    var _memory: PreparedMemory
    var _initial: Optional[HttpBodyReadError]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.B]()
        require_owned_capture[Self.B.Read]()
        require_owned_capture[Self.ErrorType]()

    def cancelled(self) -> Self.E:
        return Self.E.from_defect(
            Defect.library(LibraryDefect.HttpReadInterrupted)
        )

    def driver_lost(self) -> Self.E:
        return Self.E.from_defect(
            Defect.library(LibraryDefect.RunDriverDropped)
        )

    def request_interrupt(mut self):
        if self._done:
            return
        self._context.request_cancel()
        if not self._operation:
            return
        self._operation.value().request_interrupt()
        var state = self._permit.owner._unsafe_mut_pointer()
        with BlockingScopedLock(state[].gate):
            state[].lifetime.request_cancel()
        if not self._aborted and state[].phase.load() == 0:
            self._aborted = True
            var aborted = state[].body.abort()
            try:
                _ = aborted^.take()
            except defect:
                state[].record_read_failure(defect^, self._abort)

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        comptime assert (
            Self.B.Read.A == HttpBodyStorage
            and Self.B.Read.E == HttpBodyReadError
        )
        if self._done:
            return None
        if self._initial:
            self._done = True
            self._destination = None
            self._permit.retire()
            return Outcome[Self.A, Self.E].failure(self._initial.take())
        if not self._operation:
            try:
                if not self._context._wake and context._wake:
                    self._context._wake = context._wake.value().try_clone()
                    self._context._owns_wake_cancellation = False
                # Readiness shares the requester driver; provider cancellation
                # belongs to the response lifetime and the unmasked selector.
                self._context._observes_wake_cancellation = False
                self._operation = (
                    self._permit.owner._unsafe_mut_pointer()[].body.read(
                        self._destination.take(), self._memory, self._context
                    )
                )
            except error:
                self._done = True
                self._permit.retire()
                return Outcome[Self.A, Self.E].failure(
                    Self.E.from_memory(error^)
                )
        if context.interrupted() or self._context.cancellation_requested:
            self.request_interrupt()
        elif self._permit.owner._unsafe_mut_pointer()[].phase.load() != 0:
            self._context.request_cancel()
            self._operation.value().request_interrupt()
        self._context._wake_armed = False
        var ready = self._operation.value().poll(self._context)
        context._inherit_readiness(self._context)
        if not ready:
            return None
        self._done = True
        self._operation = None
        self._permit.retire()
        var outcome = rebind_var[Outcome[Self.A, Self.E]](ready.take())
        try:
            var body = outcome^.take()
            if not self._authority.accepts(body):
                return Outcome[Self.A, Self.E].failure(
                    Self.E.from_memory(
                        MemoryError(MemoryError.UnsupportedRunContract)
                    )
                )
            return Outcome[Self.A, Self.E].success(body^)
        except error:
            return Outcome[Self.A, Self.E].failure(error^)

    def settle_driver_loss(mut self) -> Self.E:
        _check_body[Self.B]()
        if self._done:
            return self.driver_lost()
        if not self._operation:
            self._destination = None
            self._done = True
            self._permit.retire()
            return self.driver_lost()
        self.request_interrupt()
        var reason = rebind_var[Self.E](
            self._operation.value().settle_driver_loss()
        )
        self._done = True
        self._operation = None
        self._permit.retire()
        return reason^

    def __deinit__(deinit self):
        if not self._done:
            _ = self.settle_driver_loss()


@fieldwise_init
struct HttpResponseStorage[B: HttpBody, E: Movable & Deinitable](Movable):
    var _state: Reservation[_ResponseState[Self.B, Self.E]]
    var _close: Reservation[_CloseState[Self.B, Self.E]]
    var _abort_failure: Reservation[CleanupRecord[Defect]]
    var _close_failure: Reservation[CleanupRecord[Defect]]
    var _lifetime: RunContext
    var _bodies: HttpBodyMemory
    var _read_limit: Int
    var _panics: Optional[PreparedPanicPool]
    var _utf8: Optional[PreparedUtf8DiagnosticPool]
    var _reads: Optional[PoolLease[HttpReadAdmission]]
    var _draining: Optional[HttpProviderDrain]
    var _abort_panic: Optional[PreparedPanicReservation]
    var _close_panic: Optional[PreparedPanicReservation]
    var _frames: PreparedMemory
    var _read_failures: Optional[PreparedCleanupAccumulator[NoneType, Defect]]

    @staticmethod
    def reserve(
        memory: PreparedMemory, bodies: HttpBodyMemory, concurrent_reads: Int
    ) raises MemoryError -> Self:
        _check_body[Self.B]()
        if concurrent_reads <= 0:
            raise MemoryError(MemoryError.InvalidLayout)
        var state = memory.reserve[_ResponseState[Self.B, Self.E]]()
        var close = memory.reserve[_CloseState[Self.B, Self.E]]()
        var abort_failure = memory.reserve[CleanupRecord[Defect]]()
        var close_failure = memory.reserve[CleanupRecord[Defect]]()
        var lifetime = RunContext()
        _ = lifetime._fork(memory)
        return Self(
            state^,
            close^,
            abort_failure^,
            close_failure^,
            lifetime^,
            bodies.try_clone(),
            concurrent_reads,
            None,
            None,
            None,
            None,
            None,
            None,
            memory.try_clone(),
            None,
        )

    @staticmethod
    def reserve(
        memory: PreparedMemory, selected: HttpResponseMemory
    ) raises MemoryError -> Self:
        _check_body[Self.B]()
        var state = memory.reserve[_ResponseState[Self.B, Self.E]]()
        var close = memory.reserve[_CloseState[Self.B, Self.E]]()
        var abort_failure = memory.reserve[CleanupRecord[Defect]]()
        var close_failure = memory.reserve[CleanupRecord[Defect]]()
        var reads = selected.reads.try_checkout()
        reads.value().reset_idle()
        var draining = reads.value().admit_drain()
        var lifetime = RunContext()
        lifetime._cancellation = selected.lifetimes.reserve()
        return Self(
            state^,
            close^,
            abort_failure^,
            close_failure^,
            lifetime^,
            selected.bodies.try_clone(),
            Int.max,
            selected.panics.try_clone(),
            selected.utf8.try_clone(),
            reads^,
            draining^,
            selected.panics.try_reserve(),
            selected.panics.try_reserve(),
            memory.try_clone(),
            None,
        )

    @staticmethod
    def reserve(
        memory: PreparedMemory,
        failures: PreparedCleanupConfig[Defect],
        selected: HttpResponseMemory,
    ) raises MemoryError -> Self:
        var storage = Self.reserve(memory, selected)
        storage._read_failures = failures.reserve_failures(
            memory
        ).into_accumulator()
        return storage^

    def bind(
        deinit self,
        status: HttpStatus,
        var headers: HttpHeaders,
        var body: OwnedHttpBody[Self.B],
    ) -> HttpResponse[Self.B, Self.E]:
        """Transfer acquired ownership using only preadmitted physical records.
        """
        var native, closing = body^.unpack()
        var state = (
            self._state
            ^.initialize(
                _ResponseState[Self.B, Self.E](
                    native^,
                    closing^,
                    self._lifetime^,
                    Atomic(Int64(0)),
                    self._read_limit,
                    Atomic(Int64(0)),
                    Atomic(Int64(0)),
                    CleanupCustody[Defect](),
                    BlockingSpinLock(),
                    self._abort_failure^,
                    self._close_failure^,
                    self._close^,
                    self._reads^,
                    self._draining^,
                    self._abort_panic^,
                    self._close_panic^,
                    self._read_failures^,
                )
            ).share()
        )
        return HttpResponse[Self.B, Self.E](
            state^,
            status,
            headers^,
            self._bodies^,
            self._panics^,
            self._utf8^,
            self._frames^,
        )


@fieldwise_init
struct HttpResponse[B: HttpBody, E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var _state: Optional[SharedSlot[_ResponseState[Self.B, Self.E]]]
    var status: HttpStatus
    var headers: HttpHeaders
    var _bodies: HttpBodyMemory
    var _panics: Optional[PreparedPanicPool]
    var _utf8: Optional[PreparedUtf8DiagnosticPool]
    var _frames: PreparedMemory

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.B]()
        require_owned_capture[Self.B.Close]()
        require_owned_capture[Self.E]()

    def try_clone(self) raises MemoryError -> Self:
        var owner = self._state.value().try_clone()
        var panics: Optional[PreparedPanicPool] = None
        var utf8: Optional[PreparedUtf8DiagnosticPool] = None
        if self._panics:
            panics = self._panics.value().try_clone()
        if self._utf8:
            utf8 = self._utf8.value().try_clone()
        return Self(
            owner^,
            self.status,
            self.headers.try_clone(),
            self._bodies.try_clone(),
            panics^,
            utf8^,
            self._frames.try_clone(),
        )

    def _read_text(
        self,
    ) raises MemoryError -> Tuple[
        HttpBodyRead[Self.B, Self.E],
        PreparedPanicReservation,
        PreparedUtf8DiagnosticReservation,
    ]:
        if not self._panics or not self._utf8:
            raise MemoryError(MemoryError.UnsupportedRunContract)
        var panic = self._panics.value().try_reserve()
        var utf8 = self._utf8.value().try_reserve()
        return self.read(self._frames), panic^, utf8^

    def read(
        self, memory: PreparedMemory
    ) raises MemoryError -> HttpBodyRead[Self.B, Self.E]:
        comptime assert (
            Self.B.Read.A == HttpBodyStorage
            and Self.B.Read.E == HttpBodyReadError
        )
        var owner = self._state.value().try_clone()
        var destination, authority = self._bodies.reserve_read()
        var state = owner._unsafe_mut_pointer()
        var has_ledger: Bool
        with BlockingScopedLock(state[].gate):
            has_ledger = Bool(state[].read_failures)
        var abort_record: Optional[Reservation[CleanupRecord[Defect]]] = None
        if not has_ledger:
            abort_record = memory.reserve[CleanupRecord[Defect]]()
        var selected = memory.try_clone()
        var context = RunContext()
        var failure: Optional[MemoryError] = None
        var initial: Optional[HttpBodyReadError] = None
        var active = False
        var capacity: Optional[HttpCapacityPermit] = None
        var driver: Optional[HttpDriverPermit] = None
        with BlockingScopedLock(state[].gate):
            if state[].phase.load() != 0:
                initial = HttpBodyReadError.from_defect(
                    Defect.library(LibraryDefect.HttpReadsClosed)
                )
            elif not state[].reads and state[].active.load() >= Int64(
                state[].read_limit
            ):
                failure = MemoryError(MemoryError.NoSlot)
            else:
                try:
                    if state[].reads:
                        var admission: Optional[HttpAdmissionPermit] = None
                        try:
                            admission = state[].reads.value().value().admit()
                        except error:
                            if error.code == MemoryError.Closed:
                                initial = HttpBodyReadError.from_defect(
                                    Defect.library(
                                        LibraryDefect.HttpReadsClosed
                                    )
                                )
                            else:
                                failure = error^
                        if admission:
                            var admitted_capacity, admitted_driver = (
                                admission.take().split()
                            )
                            capacity = admitted_capacity^
                            driver = admitted_driver^
                            context = state[].lifetime.try_capture(memory)
                            _ = state[].active.fetch_add(1)
                            active = True
                    else:
                        context = state[].lifetime._fork(memory)
                        _ = state[].active.fetch_add(1)
                        active = True
                except error:
                    failure = error^
        if failure:
            raise failure.take()
        var permit = _ReadPermit[Self.B, Self.E](
            owner^, active, capacity^, driver^
        )
        return HttpBodyRead[Self.B, Self.E](
            None,
            context^,
            authority^,
            permit^,
            False,
            abort_record^,
            False,
            destination^,
            selected^,
            initial^,
        )

    def close(deinit self) -> HttpResponseClose[Self.B, Self.E]:
        var owner = self._state.take()
        var state = owner._unsafe_mut_pointer()
        var expected = Int64(0)
        if not state[].phase.compare_exchange(expected, 1):
            return HttpResponseClose[Self.B, Self.E](None)
        with BlockingScopedLock(state[].gate):
            state[].lifetime.request_cancel()
        var frame = state[].close_frame.take()
        return HttpResponseClose[Self.B, Self.E](
            frame
            ^.initialize(
                _CloseState[Self.B, Self.E](
                    owner^, None, CleanupCustody[Defect](), False, False
                )
            )
        )


@fieldwise_init
struct _TextCapture[
    B: HttpBody,
    NativeE: Movable & Deinitable,
    E: Movable & Deinitable,
    Mapper: def(var FetchFailure) -> E,
](Movable, UnsafeAuditedCapture):
    var response: ResourceValue[HttpResponse[Self.B, Self.NativeE]]
    var mapper: SharedSlot[Self.Mapper]
    var on_capacity: def(MemoryError) thin -> Self.E

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.B]()
        require_owned_capture[Self.NativeE]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.Mapper]()


struct _Text[
    B: HttpBody,
    NativeE: Movable & Deinitable,
    ErrorType: Movable & Deinitable,
    Mapper: def(var FetchFailure) -> ErrorType,
](PendingOperation, UnsafeAuditedCapture):
    comptime A = HttpBodyText
    comptime E = FailureReason[Self.ErrorType]
    var reading: Optional[HttpBodyRead[Self.B, Self.NativeE]]
    var mapper: Optional[SharedSlot[Self.Mapper]]
    var panic: Optional[PreparedPanicReservation]
    var utf8: Optional[PreparedUtf8DiagnosticReservation]
    var initial: Optional[Self.E]
    var on_capacity: def(MemoryError) thin -> Self.ErrorType
    var done: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.B]()
        require_owned_capture[Self.NativeE]()
        require_owned_capture[Self.ErrorType]()
        require_owned_capture[Self.Mapper]()

    def __init__(
        out self,
        capture: _TextCapture[
            Self.B, Self.NativeE, Self.ErrorType, Self.Mapper
        ],
    ):
        self.reading = None
        self.mapper = None
        self.panic = None
        self.utf8 = None
        self.initial = None
        self.on_capacity = capture.on_capacity
        self.done = False
        try:
            self.mapper = capture.mapper.try_clone()
        except error:
            self.initial = self._memory(error)
            return
        comptime Read = Tuple[
            HttpBodyRead[Self.B, Self.NativeE],
            PreparedPanicReservation,
            PreparedUtf8DiagnosticReservation,
        ]

        def access(
            response: HttpResponse[Self.B, Self.NativeE]
        ) -> Outcome[Read, MemoryError]:
            try:
                return Outcome[Read, MemoryError].success(response._read_text())
            except error:
                return Outcome[Read, MemoryError].failure(error^)

        var pinned = capture.response.with_value(access)
        if not pinned:
            self.initial = Self.E.defected(
                Defect.library(LibraryDefect.ResourceScopeEnded)
            )
            return
        var admitted = pinned.take()
        try:
            var reading, panic, utf8 = admitted^.take()
            self.reading = reading^
            self.panic = panic^
            self.utf8 = utf8^
        except error:
            self.initial = self._memory(error)

    @staticmethod
    def make[
        R: HasMemory
    ](
        capture: _TextCapture[
            Self.B, Self.NativeE, Self.ErrorType, Self.Mapper
        ],
        mut env: R,
        context: RunContext,
    ) raises MemoryError -> Self:
        return Self(capture)

    def _memory(self, error: MemoryError) -> Self.E:
        return Self.E.expected(self.on_capacity(error))

    def _decode(self, var defect: Defect) -> Self.E:
        return Self.E.expected(
            self.mapper.value().value()(FetchFailure.decode(defect^))
        )

    def _read_failure(self, var error: HttpBodyReadError) -> Self.E:
        var arm = error^.into_parts()
        if arm.isa[MemoryError]():
            return self._memory(arm^.unwrap[MemoryError]())
        return self._decode(arm^.unwrap[Defect]())

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))

    def request_interrupt(mut self):
        if self.reading:
            self.reading.value().request_interrupt()

    def settle_driver_loss(mut self) -> Self.E:
        self.done = True
        if self.reading:
            return self._read_failure(self.reading.value().settle_driver_loss())
        return self.driver_lost()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        if self.done:
            return None
        if self.initial:
            self.done = True
            return Outcome[Self.A, Self.E].failure(self.initial.take())
        var pending = self.reading.value().poll(context)
        if not pending:
            return None
        self.done = True
        var completed = pending.take()
        var body: HttpBodyStorage
        try:
            body = completed^.take()
        except error:
            return Outcome[Self.A, Self.E].failure(self._read_failure(error^))
        var decoded = body^.finish_text()
        try:
            var text_value = decoded^.take()
            context._preserve_terminal_success = True
            return Outcome[Self.A, Self.E].success(text_value^)
        except error:
            if error.kind == TextFailure.Memory:
                return Outcome[Self.A, Self.E].failure(
                    self._memory(error.memory.take())
                )
            if error.body:
                var diagnostic = Utf8Diagnostic.check(
                    error.body.value().as_span()
                )
                if diagnostic:
                    try:
                        var defect = self.utf8.take().capture(diagnostic.take())
                        return Outcome[Self.A, Self.E].failure(
                            self._decode(defect^)
                        )
                    except refusal:
                        return Outcome[Self.A, Self.E].failure(
                            self._memory(refusal)
                        )
            return Outcome[Self.A, Self.E].failure(
                self._memory(MemoryError(MemoryError.UnsupportedRunContract))
            )


def text[
    NativeE: Movable & Deinitable,
    //,
    B: HttpBody,
    E: Movable & Deinitable,
    R: HasMemory,
    Mapper: def(var FetchFailure) -> E,
](
    construction: EffectConstruction[E, R],
    response: ResourceValue[HttpResponse[B, NativeE]],
    var on_error: Mapper,
) -> Effect[HttpBodyText, E, R]:
    """Read the scoped body with its prepared quota and UTF-8 diagnostics."""
    comptime Capture = _TextCapture[B, NativeE, E, Mapper]
    comptime Op = _Text[B, NativeE, E, Mapper]
    comptime Result = Effect[HttpBodyText, E, R]
    try:
        var mapper = (
            construction.memory()
            .reserve[Mapper]()
            .initialize(on_error^)
            .share()
        )
        return Result.pending_reason_with_storage[Capture, Op, Op.make[R]](
            construction,
            Capture(response.try_clone(), mapper^, construction._on_memory),
        )
    except error:
        return Result.refused(error^, construction._on_memory)
