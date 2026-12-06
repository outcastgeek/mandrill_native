"""Owned in-memory HTTP body operations for public Effect consumers."""
from std.atomic import Atomic
from effect.http.response import HttpBody, OwnedHttpBody
from effect.http.body import HttpBodyStorage, HttpBodyReadError
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from effect.core.computation import Effect, HasMemory, _GraphState
from effect.core.outcome import Outcome, FailureReason, Defect
from effect.memory.storage import PreparedMemory, SharedSlot, MemoryError
from effect.runtime.poll import PendingOperation, RunContext


struct Facts(Movable):
    var sends: Atomic[Int64]
    var reads: Atomic[Int64]
    var aborts: Atomic[Int64]
    var closes: Atomic[Int64]
    var close_mask: Atomic[Int64]
    var maps: Atomic[Int64]
    var error_code: Atomic[Int64]
    var requested: Atomic[Int64]
    var available: Atomic[Int64]
    var wrong_input: Atomic[Int64]

    def __init__(out self):
        self.sends = Atomic[Int64](0)
        self.reads = Atomic[Int64](0)
        self.aborts = Atomic[Int64](0)
        self.closes = Atomic[Int64](0)
        self.close_mask = Atomic[Int64](0)
        self.maps = Atomic[Int64](0)
        self.error_code = Atomic[Int64](0)
        self.requested = Atomic[Int64](0)
        self.available = Atomic[Int64](0)
        self.wrong_input = Atomic[Int64](0)


@fieldwise_init
struct Read(PendingOperation, UnsafeAuditedCapture):
    comptime A = HttpBodyStorage
    comptime E = HttpBodyReadError
    var destination: Optional[HttpBodyStorage]
    var facts: SharedSlot[Facts]
    var mode: Int
    var turn: Int

    @staticmethod
    def audit_capture():
        require_owned_capture[HttpBodyStorage]()
        require_owned_capture[SharedSlot[Facts]]()

    def cancelled(self) -> Self.E:
        return Self.E.from_defect(Defect(7101, "HTTP body interrupted"))

    def driver_lost(self) -> Self.E:
        return Self.E.from_defect(Defect(7102, "HTTP body driver lost"))

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        if self.turn == 0:
            self.turn = 1
            return None
        if context.interrupted():
            return Outcome[Self.A, Self.E].failure(self.cancelled())
        if self.mode == 2:
            return Outcome[Self.A, Self.E].failure(
                Self.E.from_defect(Defect(7103, "HTTP body provider failure"))
            )
        var destination = self.destination.take()
        try:
            if self.mode == 1:
                var invalid: Array[UInt8, 2] = [0xC3, 0x28]
                destination.append(Span(invalid).as_imm())
            elif self.mode == 3:
                var excessive: Array[UInt8, 9] = [1, 2, 3, 4, 5, 6, 7, 8, 9]
                destination.append(Span(excessive).as_imm())
            else:
                var text: Array[UInt8, 2] = [0x6F, 0x6B]
                destination.append(Span(text).as_imm())
            return Outcome[Self.A, Self.E].success(destination^)
        except error:
            return Outcome[Self.A, Self.E].failure(Self.E.from_memory(error^))


@fieldwise_init
struct Close(PendingOperation, UnsafeAuditedCapture):
    comptime A = NoneType
    comptime E = Defect
    var facts: SharedSlot[Facts]
    var mode: Int
    var turn: Int

    @staticmethod
    def audit_capture():
        require_owned_capture[SharedSlot[Facts]]()

    def cancelled(self) -> Self.E:
        return Defect(7201, "HTTP close interrupted")

    def driver_lost(self) -> Self.E:
        return Defect(7202, "HTTP close driver lost")

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        if self.turn == 0:
            self.turn = 1
            return None
        _ = self.facts._unsafe_mut_pointer()[].closes.fetch_add(1)
        self.facts._unsafe_mut_pointer()[].close_mask.store(
            Int64(context.mask_depth)
        )
        if self.mode == 5:
            return Outcome[Self.A, Self.E].failure(
                Defect(7302, "HTTP close failure")
            )
        return Outcome[Self.A, Self.E].success(None)


@fieldwise_init
struct Body(HttpBody, UnsafeAuditedCapture):
    comptime Read = Read
    comptime Close = Close
    var facts: SharedSlot[Facts]
    var mode: Int

    @staticmethod
    def audit_capture():
        require_owned_capture[SharedSlot[Facts]]()

    def read(
        self,
        var destination: HttpBodyStorage,
        memory: PreparedMemory,
        mut context: RunContext,
    ) raises MemoryError -> Self.Read:
        _ = self.facts._unsafe_mut_pointer()[].reads.fetch_add(1)
        return Self.Read(destination^, self.facts.try_clone(), self.mode, 0)

    def abort(self) -> Outcome[NoneType, Defect]:
        _ = self.facts._unsafe_mut_pointer()[].aborts.fetch_add(1)
        if self.mode == 5:
            return Outcome[NoneType, Defect].failure(
                Defect(7301, "HTTP abort failure")
            )
        return Outcome[NoneType, Defect].success(None)


def owned_body(
    facts: SharedSlot[Facts], mode: Int
) raises MemoryError -> OwnedHttpBody[Body]:
    return OwnedHttpBody(
        Body(facts.try_clone(), mode), Close(facts.try_clone(), mode, 0)
    )


def run[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](recipe: Effect[A, E, R], mut environment: R) -> Outcome[A, FailureReason[E]]:
    var graph = _GraphState[A, E, R]()
    var context = RunContext()
    while True:
        if case .some(var outcome) = graph._unsafe_poll(
            recipe, environment, context
        ):
            return outcome^


def success[
    A: Movable & Deinitable, E: Movable & Deinitable
](var outcome: Outcome[A, FailureReason[E]]) raises -> A:
    try:
        return outcome^.take()
    except reason:
        raise Error("expected successful HTTP Effect")


def expected[
    A: Movable & Deinitable, E: Movable & Deinitable
](var outcome: Outcome[A, FailureReason[E]]) raises -> E:
    try:
        _ = outcome^.take()
    except reason:
        try:
            return reason^.take_expected()
        except preserved:
            raise Error("expected typed HTTP failure")
    raise Error("expected HTTP failure")


from effect.http.transport import HttpTransport, HasHttpTransport
from effect.http.construction import (
    PreparedHttpResponse,
    HttpResponseConstruction,
    HttpResponseRejectionCause,
    HttpTransportError,
)
from effect.http.headers import HttpHeadersBuilder
from effect.http.request import HttpRequest, HttpStatus, HttpMethod
from effect.http.response import HttpResponse


def fill_headers(
    var mode: Int, mut headers: HttpHeadersBuilder
) -> Outcome[NoneType, HttpResponseRejectionCause]:
    try:
        headers.insert("x", "metadata-too-wide" if mode == 7 else "ok")
        return Outcome[NoneType, HttpResponseRejectionCause].success(None)
    except error:
        return Outcome[NoneType, HttpResponseRejectionCause].failure(
            HttpResponseRejectionCause.from_memory(error^)
        )


@fieldwise_init
struct Send(PendingOperation, UnsafeAuditedCapture):
    comptime A = HttpResponse[Body, Int]
    comptime E = HttpTransportError[Int]
    var request: Optional[HttpRequest]
    var operation: Optional[HttpResponseConstruction[Body, Int]]
    var failure: Optional[Self.E]
    var turn: Int

    @staticmethod
    def audit_capture():
        require_owned_capture[HttpRequest]()
        require_owned_capture[HttpResponseConstruction[Body, Int]]()

    def cancelled(self) -> Self.E:
        return Self.E.from_defect(Defect(7401, "HTTP send interrupted"))

    def driver_lost(self) -> Self.E:
        return Self.E.from_defect(Defect(7402, "HTTP send driver lost"))

    def request_interrupt(mut self):
        if self.operation:
            self.operation.value().request_interrupt()

    def settle_driver_loss(mut self) -> Self.E:
        if self.operation:
            return self.operation.value().settle_driver_loss()
        return self.driver_lost()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        if self.turn == 0:
            self.turn = 1
            return None
        if self.failure:
            return Outcome[Self.A, Self.E].failure(self.failure.take())
        if self.operation:
            return self.operation.value().poll(context)
        return None


@fieldwise_init
struct Transport(HttpTransport, UnsafeAuditedCapture):
    comptime Body = Body
    comptime Error = Int
    comptime Send = Send
    var facts: SharedSlot[Facts]
    var mode: Int
    var status: Int
    var admission: PreparedMemory

    @staticmethod
    def audit_capture():
        require_owned_capture[SharedSlot[Facts]]()
        require_owned_capture[PreparedMemory]()

    def send(
        self,
        var request: HttpRequest,
        mut cancellation: RunContext,
        var response_storage: PreparedHttpResponse[Self.Body, Self.Error],
        memory: PreparedMemory,
    ) raises MemoryError -> Self.Send:
        _ = self.facts._unsafe_mut_pointer()[].sends.fetch_add(1)
        if (
            request.url.as_str() != "https://example.test/item"
            or request.options.method != HttpMethod.post()
        ):
            self.facts._unsafe_mut_pointer()[].wrong_input.store(1)
        if not request.options.body or len(request.options.body.value()) != 2:
            self.facts._unsafe_mut_pointer()[].wrong_input.store(1)
        elif (
            request.options.body.value().as_span()[0] != 7
            or request.options.body.value().as_span()[1] != 11
        ):
            self.facts._unsafe_mut_pointer()[].wrong_input.store(1)
        if self.mode == 8:
            _ = self.admission.reserve[Int]()
        if self.mode == 6:
            return Self.Send(
                request^,
                None,
                HttpTransportError[Int].from_defect(
                    Defect(7403, "HTTP transport provider failure")
                ),
                0,
            )
        var body = owned_body(self.facts, self.mode)
        var constructing = response_storage^.bind[Int, fill_headers](
            HttpStatus(UInt16(self.status)), self.mode, body^
        )
        return Self.Send(request^, constructing^, None, 0)
