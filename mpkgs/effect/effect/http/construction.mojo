"""Post-acquisition metadata refusal retains the completed body retirement."""
from ..core.defect import LibraryDefect
from effect.core.outcome import Outcome, FailureReason, Defect
from effect.memory.storage import PreparedMemory, Reservation, MemoryError
from effect.runtime.poll import PendingOperation, RunContext
from effect.http.headers import (
    HttpHeaders,
    HttpHeadersMemory,
    HttpHeadersBuilder,
)
from effect.http.body import HttpBodyMemory
from effect.http.request import HttpStatus
from effect.http.response import (
    HttpBody,
    OwnedHttpBody,
    HttpResponse,
    HttpResponseStorage,
    HttpResponseClose,
    _settle_http_operation,
)


from std.utils import Variant


struct HttpResponseRejectionCause(Movable):
    comptime Memory = 1
    comptime Panic = 2
    comptime Arm = Variant[MemoryError, Defect]
    var _arm: Self.Arm

    def __init__(out self, var arm: Self.Arm):
        self._arm = arm^

    @staticmethod
    def from_memory(var error: MemoryError) -> Self:
        return Self(Self.Arm(error^))

    @staticmethod
    def from_defect(var error: Defect) -> Self:
        """Provider supplies a defect; a Mojo process abort is not caught."""
        return Self(Self.Arm(error^))

    def kind(self) -> Int:
        return Self.Memory if self._arm.isa[MemoryError]() else Self.Panic

    def memory_error(self) -> Optional[MemoryError]:
        if self._arm.isa[MemoryError]():
            return self._arm[MemoryError].copy()
        return None

    def with_defect[
        A: Movable, Inspect: def(Defect) -> A
    ](self, inspect: Inspect) -> Optional[A]:
        if self._arm.isa[Defect]():
            return inspect(self._arm[Defect])
        return None

    def into_memory(deinit self) raises Self -> MemoryError:
        if self._arm.isa[MemoryError]():
            return self._arm^.unwrap[MemoryError]()
        raise self^

    def into_defect(deinit self) raises Self -> Defect:
        if self._arm.isa[Defect]():
            return self._arm^.unwrap[Defect]()
        raise self^

    def take_arm(deinit self) -> Self.Arm:
        return self._arm^


@fieldwise_init
struct HttpResponseRejection[E: Movable & Deinitable](Movable):
    var _cause: HttpResponseRejectionCause
    var _retirement: Outcome[NoneType, FailureReason[Defect]]

    def cause(self) -> ref[self] HttpResponseRejectionCause:
        return self._cause

    def retirement(self) -> ref[self] Outcome[NoneType, FailureReason[Defect]]:
        return self._retirement

    def unpack(
        deinit self,
    ) -> Tuple[
        HttpResponseRejectionCause, Outcome[NoneType, FailureReason[Defect]]
    ]:
        return self._cause^, self._retirement^


struct HttpTransportError[E: Movable & Deinitable](Movable):
    comptime Native = 1
    comptime Rejected = 2
    comptime Arm = Variant[Defect, HttpResponseRejection[Self.E]]
    var _arm: Self.Arm

    def __init__(out self, var arm: Self.Arm):
        self._arm = arm^

    @staticmethod
    def from_defect(var error: Defect) -> Self:
        return Self(Self.Arm(error^))

    @staticmethod
    def from_rejection(var rejection: HttpResponseRejection[Self.E]) -> Self:
        return Self(Self.Arm(rejection^))

    def kind(self) -> Int:
        return Self.Native if self._arm.isa[Defect]() else Self.Rejected

    def with_defect[
        A: Movable, Inspect: def(Defect) -> A
    ](self, inspect: Inspect) -> Optional[A]:
        if self._arm.isa[Defect]():
            return inspect(self._arm[Defect])
        return None

    def into_defect(deinit self) raises Self -> Defect:
        if self._arm.isa[Defect]():
            return self._arm^.unwrap[Defect]()
        raise self^

    def into_rejection(
        deinit self,
    ) raises Self -> HttpResponseRejection[Self.E]:
        if self._arm.isa[HttpResponseRejection[Self.E]]():
            return self._arm^.unwrap[HttpResponseRejection[Self.E]]()
        raise self^

    def take_arm(deinit self) -> Self.Arm:
        return self._arm^


@fieldwise_init
struct HttpResponseConstruction[B: HttpBody, ErrorType: Movable & Deinitable](
    PendingOperation
):
    comptime A = HttpResponse[Self.B, Self.ErrorType]
    comptime E = HttpTransportError[Self.ErrorType]
    var _response: Optional[Self.A]
    var _close: Optional[HttpResponseClose[Self.B, Self.ErrorType]]
    var _cause: Optional[HttpResponseRejectionCause]
    var _done: Bool

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        if self._done:
            return None
        if self._response:
            self._done = True
            return Outcome[Self.A, Self.E].success(self._response.take())
        if case .some(ref closing) = self._close:
            var retired = closing.poll(context)
            if retired:
                _ = self._close.take()
                self._done = True
                return Outcome[Self.A, Self.E].failure(
                    Self.E.from_rejection(
                        HttpResponseRejection[Self.ErrorType](
                            self._cause.take(), retired.take()
                        )
                    )
                )
        return None

    def cancelled(self) -> Self.E:
        return Self.E.from_defect(
            Defect.library(LibraryDefect.HttpConstructionCancelled)
        )

    def driver_lost(self) -> Self.E:
        return Self.E.from_defect(
            Defect.library(LibraryDefect.RunDriverDropped)
        )

    def request_interrupt(mut self):
        # A rejected acquired body must finish masked retirement even when
        # its consumer is cancelled. Close already stops/aborts native reads.
        pass

    def settle_driver_loss(mut self) -> Self.E:
        if self._response:
            self._close = self._response.take().close()
            self._cause = HttpResponseRejectionCause.from_defect(
                Defect.library(LibraryDefect.RunDriverDropped)
            )
        var context = RunContext()
        context.mask_depth = 1
        if not self._done:
            var ready = _settle_http_operation(self, context)
            try:
                _ = ready^.take()
            except error:
                return error^
        return self.driver_lost()


@fieldwise_init
struct PreparedHttpResponse[B: HttpBody, E: Movable & Deinitable](Movable):
    """Every header owner and native-retirement record precedes acquisition."""

    var _storage: HttpResponseStorage[Self.B, Self.E]
    var _builder: HttpHeadersBuilder
    var _header_owner: Reservation[HttpHeadersBuilder]

    @staticmethod
    def reserve(
        memory: PreparedMemory,
        bodies: HttpBodyMemory,
        headers: HttpHeadersMemory,
        concurrent_reads: Int,
    ) raises MemoryError -> Self:
        var storage = HttpResponseStorage[Self.B, Self.E].reserve(
            memory, bodies, concurrent_reads
        )
        var builder = headers.builder()
        var header_owner = memory.reserve[HttpHeadersBuilder]()
        return Self(storage^, builder^, header_owner^)

    @staticmethod
    def reserve(
        memory: PreparedMemory, selected: HttpResponseMemory
    ) raises MemoryError -> Self:
        """Admit the selected response, diagnostics and complete header owner.
        """
        var storage = HttpResponseStorage[Self.B, Self.E].reserve(
            memory, selected
        )
        var builder = selected.headers.builder()
        var header_owner = memory.reserve[HttpHeadersBuilder]()
        return Self(storage^, builder^, header_owner^)

    @staticmethod
    def reserve(
        memory: PreparedMemory,
        failures: PreparedCleanupConfig[Defect],
        selected: HttpResponseMemory,
    ) raises MemoryError -> Self:
        """Reserve the caller-selected native retirement ledger before send."""
        var storage = HttpResponseStorage[Self.B, Self.E].reserve(
            memory, failures, selected
        )
        var builder = selected.headers.builder()
        var header_owner = memory.reserve[HttpHeadersBuilder]()
        return Self(storage^, builder^, header_owner^)

    def bind[
        C: Movable & Deinitable,
        fill: def(var C, mut HttpHeadersBuilder) thin -> Outcome[
            NoneType, HttpResponseRejectionCause
        ],
    ](
        deinit self,
        status: HttpStatus,
        var metadata: C,
        var body: OwnedHttpBody[Self.B],
    ) -> HttpResponseConstruction[Self.B, Self.E]:
        var filled = fill(metadata^, self._builder)
        try:
            _ = filled^.take()
        except cause:
            var response = self._storage^.bind(status, HttpHeaders(), body^)
            return HttpResponseConstruction[Self.B, Self.E](
                None, response^.close(), cause^, False
            )
        var headers = self._builder^.seal_reserved(self._header_owner^)
        return HttpResponseConstruction[Self.B, Self.E](
            self._storage^.bind(status, headers^, body^), None, None, False
        )


from effect.core.computation import Effect, EffectConstruction, HasMemory, Exit
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from effect.core.outcome import LibraryDefect
from effect.memory.storage import SharedSlot
from effect.memory.cleanup import (
    PreparedCleanupConfig,
    PreparedCleanupReservation,
)
from effect.http.request import HttpRequest
from effect.http.memory import HttpResponseMemory
from effect.http.transport import HasHttpTransport, check_http_transport
from effect.http.lifecycle import append_retirement
from std.builtin.rebind import rebind_var


@fieldwise_init
struct _FetchTransport(Movable):
    var defect: Defect

    def take(deinit self) -> Defect:
        return self.defect^


@fieldwise_init
struct _FetchDecode(Movable):
    var defect: Defect

    def take(deinit self) -> Defect:
        return self.defect^


struct FetchFailure(Movable, UnsafeAuditedCapture):
    """Four owned variants, preserving the source failure without payload copies.
    """

    comptime Memory = 1
    comptime Transport = 2
    comptime Http = 3
    comptime Decode = 4
    comptime Arm = Variant[
        MemoryError, _FetchTransport, HttpStatus, _FetchDecode
    ]
    var _arm: Self.Arm

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, var arm: Self.Arm):
        self._arm = arm^

    @staticmethod
    def memory(var error: MemoryError) -> Self:
        return Self(Self.Arm(error^))

    @staticmethod
    def transport(var defect: Defect) -> Self:
        return Self(Self.Arm(_FetchTransport(defect^)))

    @staticmethod
    def http(status: HttpStatus) -> Self:
        return Self(Self.Arm(status))

    @staticmethod
    def decode(var defect: Defect) -> Self:
        return Self(Self.Arm(_FetchDecode(defect^)))

    def kind(self) -> Int:
        if self._arm.isa[MemoryError]():
            return Self.Memory
        if self._arm.isa[_FetchTransport]():
            return Self.Transport
        if self._arm.isa[HttpStatus]():
            return Self.Http
        return Self.Decode

    def memory_error(self) -> Optional[MemoryError]:
        if self._arm.isa[MemoryError]():
            return self._arm[MemoryError].copy()
        return None

    def status(self) -> Optional[HttpStatus]:
        if self._arm.isa[HttpStatus]():
            return self._arm[HttpStatus]
        return None

    def with_defect[
        A: Movable, Inspect: def(Defect) -> A
    ](self, inspect: Inspect) -> Optional[A]:
        if self._arm.isa[_FetchTransport]():
            return inspect(self._arm[_FetchTransport].defect)
        if self._arm.isa[_FetchDecode]():
            return inspect(self._arm[_FetchDecode].defect)
        return None

    def into_memory(deinit self) raises Self -> MemoryError:
        if self._arm.isa[MemoryError]():
            return self._arm^.unwrap[MemoryError]()
        raise self^

    def into_defect(deinit self) raises Self -> Defect:
        if self._arm.isa[_FetchTransport]():
            return self._arm^.unwrap[_FetchTransport]().take()
        if self._arm.isa[_FetchDecode]():
            return self._arm^.unwrap[_FetchDecode]().take()
        raise self^


@fieldwise_init
struct HttpResponseContext[E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    """Selected response inventories and the caller's rejection cleanup ledger.

    This owning configuration retains both selected domains. Its native
    response storage reserves the response's own defect-only retirement cells.
    """

    var cleanup: PreparedCleanupConfig[Self.E]
    var response_failures: PreparedCleanupConfig[Defect]
    var memory: HttpResponseMemory

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.cleanup.try_clone(),
            self.response_failures.try_clone(),
            self.memory.try_clone(),
        )


def _send_context(
    context: RunContext, memory: PreparedMemory
) raises MemoryError -> RunContext:
    """Retain native cancellation/readiness ownership without a context borrow.
    """
    var selected = RunContext()
    selected.mask_depth = context.mask_depth
    selected.cancellation_requested = context.cancellation_requested
    selected.trace = context.trace.try_clone()
    if context.mask_depth == 0:
        if context._upstream:
            selected._upstream = context._upstream.value().try_clone()
        if context._external_cancellation:
            selected._external_cancellation = (
                context._external_cancellation.value().try_clone()
            )
        if context._cancellation:
            selected._cancellation = context._cancellation.value().try_clone()
    if context._wake:
        selected._wake = context._wake.value().try_clone()
        selected._observes_wake_cancellation = (
            context._observes_wake_cancellation
        )
    selected._work_frames = context.work_memory(memory)
    selected._cleanup_frames = context.cleanup_memory(memory)
    return selected^


@fieldwise_init
struct _RequestCapture[
    E: Movable & Deinitable, Mapper: def(var FetchFailure) -> E
](Movable, UnsafeAuditedCapture):
    var request: HttpRequest
    var mapper: SharedSlot[Self.Mapper]
    var response: HttpResponseContext[Self.E]
    var provider_frames: PreparedMemory

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()
        require_owned_capture[Self.Mapper]()


@fieldwise_init
struct _RequestOperation[
    B: HttpBody,
    Domain: Movable & Deinitable,
    NativeError: Movable & Deinitable,
    Send: PendingOperation,
    Mapper: def(var FetchFailure) -> Domain,
](PendingOperation, UnsafeAuditedCapture):
    comptime A = HttpResponse[Self.B, Self.NativeError]
    comptime E = FailureReason[Self.Domain]
    var mapper: Optional[SharedSlot[Self.Mapper]]
    var translation: Optional[PreparedCleanupReservation[Self.Domain]]
    var sending: Optional[Self.Send]
    var initial: Optional[Outcome[Self.A, Self.E]]
    var done: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        comptime assert (
            Self.Send.A == Self.A
        ), "HTTP request send success must match response"
        comptime assert (
            Self.Send.E == HttpTransportError[Self.NativeError]
        ), "HTTP request send error must match rejection domain"
        require_owned_capture[Self.B]()
        require_owned_capture[Self.Domain]()
        require_owned_capture[Self.Send]()
        require_owned_capture[Self.Mapper]()

    def _translate(
        mut self,
        var native: Outcome[Self.A, HttpTransportError[Self.NativeError]],
    ) -> Outcome[Self.A, Self.E]:
        try:
            return Outcome[Self.A, Self.E].success(native^.take())
        except error:
            var native_error = error^.take_arm()
            if native_error.isa[Defect]():
                return Outcome[Self.A, Self.E].failure(
                    Self.E.expected(
                        self.mapper.value().value()(
                            FetchFailure.transport(
                                native_error^.unwrap[Defect]()
                            )
                        )
                    )
                )
            var rejection = (
                native_error^.unwrap[HttpResponseRejection[Self.NativeError]]()
            )
            var cause, retirement = rejection^.unpack()
            var reason = cause^.take_arm()
            var primary: Outcome[Self.A, Self.E]
            if reason.isa[MemoryError]():
                primary = Outcome[Self.A, Self.E].failure(
                    Self.E.expected(
                        self.mapper.value().value()(
                            FetchFailure.memory(reason^.unwrap[MemoryError]())
                        )
                    )
                )
            else:
                # Metadata processing defects remain defects; they do not pass
                # through the application's transport/decode failure mapper.
                primary = Outcome[Self.A, Self.E].failure(
                    Self.E.defected(reason^.unwrap[Defect]())
                )
            var reserved = self.translation.take()
            return append_retirement[Self.A, Self.Domain](
                reserved^, primary^, retirement^
            )

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        if self.done:
            return None
        if self.initial:
            self.done = True
            return self.initial.take()
        var ready = self.sending.value().poll(context)
        if not ready:
            return None
        var native = ready.take()
        var exact = rebind_var[
            Outcome[Self.A, HttpTransportError[Self.NativeError]]
        ](native^)
        self.done = True
        return self._translate(exact^)

    def request_interrupt(mut self):
        if self.sending and not self.done:
            self.sending.value().request_interrupt()

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))

    def settle_driver_loss(mut self) -> Self.E:
        if self.initial:
            self.done = True
            var initial = self.initial.take()
            try:
                _ = initial^.take()
            except reason:
                return reason^
        if self.sending and not self.done:
            self.sending.value().request_interrupt()
            var settled = self.sending.value().settle_driver_loss_outcome()
            var exact = rebind_var[
                Outcome[Self.A, HttpTransportError[Self.NativeError]]
            ](settled^)
            self.done = True
            var outcome = self._translate(exact^)
            var response: Self.A
            try:
                response = outcome^.take()
            except reason:
                return reason^
            # A send may complete acquisition while its driver is lost. Close
            # that exact response and keep its full retirement with the loss.
            var closing = response^.close()
            var context = RunContext()
            context.mask_depth = 1
            var retired = _settle_http_operation(closing, context)
            var reserved = self.translation.take()
            var primary = Outcome[NoneType, Self.E].failure(self.driver_lost())
            var report = append_retirement[NoneType, Self.Domain](
                reserved^, primary^, retired^
            )
            try:
                _ = report^.take()
            except reason:
                return reason^
        return self.driver_lost()

    def __deinit__(deinit self):
        if not self.done and self.sending:
            _ = self.settle_driver_loss()


def _request_factory[
    E: Movable & Deinitable,
    R: HasMemory & HasHttpTransport,
    Mapper: def(var FetchFailure) -> E,
](
    capture: _RequestCapture[E, Mapper], mut env: R, context: RunContext
) raises MemoryError -> _RequestOperation[
    R.Transport.Body, E, R.Transport.Error, R.Transport.Send, Mapper
]:
    check_http_transport[R.Transport]()
    comptime Op = _RequestOperation[
        R.Transport.Body, E, R.Transport.Error, R.Transport.Send, Mapper
    ]
    if context.interrupted():
        return Op(
            None,
            None,
            None,
            Exit[HttpResponse[R.Transport.Body, R.Transport.Error], E].failure(
                FailureReason[E].interrupted()
            ),
            False,
        )
    # Every descriptor, mapper alias, response record and cleanup destination
    # is admitted before send can acquire an external response body.
    var mapper = capture.mapper.try_clone()
    var request = capture.request.try_clone()
    var frames = capture.provider_frames.try_clone()
    var rest = capture.response.cleanup.reserve_failures(frames)
    # Native response retirement and caller errors retain independent roles.
    var metadata = PreparedHttpResponse[
        R.Transport.Body, R.Transport.Error
    ].reserve(
        frames, capture.response.response_failures, capture.response.memory
    )
    var native_context = _send_context(context, frames)
    try:
        var native = env.http_transport().send(
            request^, native_context, metadata^, frames
        )
        return Op(mapper^, rest^, native^, None, False)
    except error:
        var failure = FailureReason[E].expected(
            mapper.value()(FetchFailure.memory(error^))
        )
        return Op(
            mapper^,
            rest^,
            None,
            Exit[HttpResponse[R.Transport.Body, R.Transport.Error], E].failure(
                failure^
            ),
            False,
        )


def http_request[
    E: Movable & Deinitable,
    R: HasMemory & HasHttpTransport,
    Mapper: def(var FetchFailure) -> E,
](
    construction: EffectConstruction[E, R],
    response: HttpResponseContext[E],
    var request: HttpRequest,
    var on_error: Mapper,
) -> Effect[HttpResponse[R.Transport.Body, R.Transport.Error], E, R]:
    """Execute a cold reusable request through R's selected native transport.

    Recipe, metadata and translation admission use construction.on_capacity.
    A send refusal or retired metadata refusal maps FetchFailure.Memory; a
    native provider failure maps Transport. Rejection panics remain defects.
    """
    comptime Result = Effect[
        HttpResponse[R.Transport.Body, R.Transport.Error], E, R
    ]
    comptime Capture = _RequestCapture[E, Mapper]
    comptime Op = _RequestOperation[
        R.Transport.Body, E, R.Transport.Error, R.Transport.Send, Mapper
    ]
    try:
        var frames = construction.memory().try_clone()
        var mapper = frames.reserve[Mapper]().initialize(on_error^).share()
        var capture = Capture(
            request^, mapper^, response.try_clone(), frames.try_clone()
        )
        return Result.pending_reason_with_storage[
            Capture, Op, _request_factory[E, R, Mapper]
        ](construction, capture^)
    except error:
        return Result.refused(error^, construction._on_memory)
