"""One native prepared handler exchanges the same admitted canonical wire."""
from std.utils import Variant
from std.builtin.rebind import rebind_var
from ...runtime.poll import PendingOperation, RunContext
from ...core.outcome import (
    Outcome,
    FailureReason,
    Defect,
    LibraryDefect,
    _Success,
    _Failure,
)
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...memory.storage import MemoryError, SharedSlot
from ...schema.issue import SchemaIssue
from ...schema.owned_writer import JsonWriter
from ..server import RpcServerError
from ..wire import RpcEnvelopePolicy, RpcEnvelopeKind
from .client import (
    PreparedRpcPayloadCodec,
    PreparedRpcOperation,
    PreparedRpcChannel,
    check_frame_storage,
)
from .memory import PreparedRpcExchange
from .wire import (
    PreparedRpcWire,
    PreparedRpcDecoder,
    PreparedRpcEncoder,
    PreparedRpcEnvelope,
    PreparedRpcHeader,
    PreparedRpcWireError,
    _Wire,
    _Payload,
    _Missing,
    _Extra,
)


trait PreparedRpcHandler(Deinitable, Movable):
    comptime Request: Movable & Deinitable
    comptime Success: Movable & Deinitable
    comptime DomainError: Movable & Deinitable
    comptime Operation: PendingOperation

    def handle(
        self, var request: Self.Request, envelope: PreparedRpcEnvelope
    ) -> Self.Operation:
        ...


struct _NoHandlerError(Movable):
    pass


@fieldwise_init
struct _Memory(Movable):
    var error: MemoryError

    def take(deinit self) -> MemoryError:
        return self.error^


@fieldwise_init
struct _Server(Movable):
    var error: RpcServerError[_NoHandlerError]

    def take(deinit self) -> RpcServerError[_NoHandlerError]:
        return self.error^


@fieldwise_init
struct _Correlation(ImplicitlyCopyable):
    pass


struct PreparedRpcServerError(Movable, UnsafeAuditedCapture):
    comptime ServerError = RpcServerError[_NoHandlerError]
    comptime Arm = Variant[_Memory, _Server, _Correlation]
    var _arm: Self.Arm

    def __init__(out self, var arm: Self.Arm):
        self._arm = arm^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.ServerError]()

    @staticmethod
    def memory(error: MemoryError) -> Self:
        return Self(_Memory(error.copy()))

    @staticmethod
    def server(var error: Self.ServerError) -> Self:
        return Self(_Server(error^))

    @staticmethod
    def correlation_mismatch() -> Self:
        return Self(_Correlation())

    def is_memory(self) -> Bool:
        return self._arm.isa[_Memory]()

    def is_server(self) -> Bool:
        return self._arm.isa[_Server]()

    def is_correlation_mismatch(self) -> Bool:
        return self._arm.isa[_Correlation]()

    def take_server(deinit self) raises Self -> Self.ServerError:
        if not self.is_server():
            raise self^
        return self._arm^.unwrap[_Server]().take()

    @staticmethod
    def from_wire(var error: PreparedRpcWireError, response: Bool) -> Self:
        var arm = error^.into_parts()
        if arm.isa[MemoryError]():
            return Self.memory(arm^.unwrap[MemoryError]())
        if arm.isa[_Wire]():
            return Self.server(
                Self.ServerError.wire(arm^.unwrap[_Wire]().take())
            )
        if arm.isa[_Payload]():
            var issue = arm^.unwrap[_Payload]().take()
            if response:
                return Self.server(Self.ServerError.response_schema(issue^))
            return Self.server(Self.ServerError.request_schema(issue^))
        if arm.isa[_Missing]():
            return Self.server(Self.ServerError.missing_request())
        return Self.server(Self.ServerError.extra_requests())


@fieldwise_init
struct PreparedInProcessAdmission[
    C: PreparedRpcPayloadCodec, H: PreparedRpcHandler
](Movable):
    var decoder: PreparedRpcDecoder
    var encoder: PreparedRpcEncoder
    var operation: SharedSlot[PreparedRpcOperation[Self.C]]
    var handler: SharedSlot[Self.H]

    def into_parts(
        deinit self,
    ) -> Tuple[
        PreparedRpcDecoder,
        PreparedRpcEncoder,
        SharedSlot[PreparedRpcOperation[Self.C]],
        SharedSlot[Self.H],
    ]:
        return self.decoder^, self.encoder^, self.operation^, self.handler^


@fieldwise_init
struct PreparedInProcessRpcChannel[
    C: PreparedRpcPayloadCodec, H: PreparedRpcHandler
](PreparedRpcChannel, UnsafeAuditedCapture):
    comptime Reservation = PreparedInProcessAdmission[Self.C, Self.H]
    comptime Error = PreparedRpcServerError
    comptime Operation = _Local[Self.C, Self.H]
    var operation: SharedSlot[PreparedRpcOperation[Self.C]]
    var handler: SharedSlot[Self.H]
    var policy: RpcEnvelopePolicy
    var wire: PreparedRpcWire

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.C]()
        require_owned_capture[Self.H]()

    @staticmethod
    def new(
        var operation: SharedSlot[PreparedRpcOperation[Self.C]],
        var handler: SharedSlot[Self.H],
        policy: RpcEnvelopePolicy,
        var wire: PreparedRpcWire,
    ) -> Self:
        comptime assert (
            Self.H.Request == Self.C.Request
            and Self.H.Success == Self.C.Success
            and Self.H.DomainError == Self.C.DomainError
        ), "prepared handler must match its exact operation roles"
        comptime assert (
            Self.H.Operation.A == Outcome[Self.C.Success, Self.C.DomainError]
            and Self.H.Operation.E == Defect
        ), "native handler settles a domain result or a defect"
        return Self(operation^, handler^, policy.copy(), wire^)

    def try_reserve(
        self, exchange: PreparedRpcExchange
    ) raises MemoryError -> Self.Reservation:
        check_frame_storage(exchange.response_capacity(), self.policy)
        var operation = self.operation.try_clone()
        var handler = self.handler.try_clone()
        var decoder = self.wire.reserve_decode(
            self.policy, self.operation.value().limits()
        )
        var encoder = self.wire.reserve_encode(
            self.policy, self.operation.value().limits()
        )
        return Self.Reservation(decoder^, encoder^, operation^, handler^)

    def exchange(
        self,
        var reservation: Self.Reservation,
        var exchange: PreparedRpcExchange,
    ) -> Self.Operation:
        return Self.Operation(reservation^, exchange^)


@fieldwise_init
struct _WriteReply[
    C: PreparedRpcPayloadCodec,
    codec_origin: ImmOrigin,
    result_origin: ImmOrigin,
](Movable, def(mut JsonWriter) raises SchemaIssue -> NoneType):
    var codec: Pointer[Self.C, Self.codec_origin]
    var result: Pointer[
        Outcome[Self.C.Success, Self.C.DomainError], Self.result_origin
    ]

    def __call__(self, mut writer: JsonWriter) raises SchemaIssue:
        if self.result[].is_success():
            self.codec[].write_success(
                self.result[]._arm[_Success[Self.C.Success]].value, writer
            )
        else:
            self.codec[].write_error(
                self.result[]._arm[_Failure[Self.C.DomainError]].error, writer
            )


struct _Local[C: PreparedRpcPayloadCodec, H: PreparedRpcHandler](
    PendingOperation
):
    comptime A = PreparedRpcExchange
    comptime E = FailureReason[PreparedRpcServerError]
    var operation: SharedSlot[PreparedRpcOperation[Self.C]]
    var handler: SharedSlot[Self.H]
    var decoder: Optional[PreparedRpcDecoder]
    var encoder: Optional[PreparedRpcEncoder]
    var exchange: Optional[PreparedRpcExchange]
    var envelope: Optional[PreparedRpcEnvelope]
    var native: Optional[Self.H.Operation]
    var done: Bool
    var interrupted: Bool

    def __init__(
        out self,
        var reservation: PreparedInProcessAdmission[Self.C, Self.H],
        var exchange: PreparedRpcExchange,
    ):
        var decoder, encoder, operation, handler = reservation^.into_parts()
        self.operation = operation^
        self.handler = handler^
        self.decoder = decoder^
        self.encoder = encoder^
        self.exchange = exchange^
        self.envelope = None
        self.native = None
        self.done = False
        self.interrupted = False

    def _fail(mut self, var reason: Self.E) -> Outcome[Self.A, Self.E]:
        self.done = True
        return .failure(reason^)

    def _reply(
        mut self, var result: Outcome[Self.C.Success, Self.C.DomainError]
    ) -> Outcome[Self.A, Self.E]:
        var exchange = self.exchange.take()
        var encoder = self.encoder.take()
        var kind = (
            RpcEnvelopeKind.success() if result.is_success() else RpcEnvelopeKind.domain_error()
        )
        var operation = self.operation.value().spec().id.as_str()
        var call = self.envelope.value().header().call
        # Both immutable text ranges are retained by this operation's owners.
        var operation_address = Int(operation.as_bytes().unsafe_ptr())
        var call_address = Int(call.as_bytes().unsafe_ptr())
        var operation_length = operation.byte_length()
        var call_length = call.byte_length()
        comptime Borrow = ImmOrigin(origin_of(self))
        var op_view = StringSpan(
            unsafe_from_utf8=Span(
                unsafe_ptr=Pointer[UInt8, Borrow](
                    unsafe_from_address=operation_address
                ),
                length=operation_length,
            )
        )
        var call_view = StringSpan(
            unsafe_from_utf8=Span(
                unsafe_ptr=Pointer[UInt8, Borrow](
                    unsafe_from_address=call_address
                ),
                length=call_length,
            )
        )
        var header = PreparedRpcHeader[Borrow](
            op_view,
            self.operation.value().spec().version,
            call_view,
            kind^,
            None,
        )
        var writer = _WriteReply[Self.C, Borrow, origin_of(result)](
            Pointer[Self.C, Borrow](
                unsafe_from_address=Int(
                    Pointer(to=self.operation.value().codec())
                )
            ),
            Pointer(to=result),
        )
        try:
            encoder^.encode_borrowed(
                header,
                self.envelope.value().metadata(),
                exchange.response_mut(),
                writer^,
            )
        except error:
            return self._fail(
                .expected(PreparedRpcServerError.from_wire(error^, True))
            )
        self.done = True
        return .success(exchange^)

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        comptime assert Self.H.Request == Self.C.Request
        comptime assert (
            Self.H.Operation.A == Outcome[Self.C.Success, Self.C.DomainError]
            and Self.H.Operation.E == Defect
        )
        if self.done:
            return None
        if not self.envelope:
            if self.interrupted or context.interrupted():
                return self._fail(.interrupted())
            var decoder = self.decoder.take()
            try:
                self.envelope = decoder^.decode(self.exchange.value().request())
            except error:
                return self._fail(
                    .expected(PreparedRpcServerError.from_wire(error^, False))
                )
            var header = self.envelope.value().header()
            ref operation = self.operation.value()
            if (
                header.operation != operation.spec().id.as_str()
                or header.version != operation.spec().version
            ):
                return self._fail(
                    .expected(
                        PreparedRpcServerError.server(.operation_mismatch())
                    )
                )
            if not header.kind.is_request():
                return self._fail(
                    .expected(
                        PreparedRpcServerError.server(
                            .unexpected_request_kind(header.kind.copy())
                        )
                    )
                )
            if header.call != self.exchange.value().call().as_str():
                return self._fail(
                    .expected(PreparedRpcServerError.correlation_mismatch())
                )
            var request: Self.C.Request
            try:
                self.envelope.value().check_payload()
                request = operation.codec().read_request(
                    self.envelope.value().payload()
                )
            except issue:
                return self._fail(
                    .expected(
                        PreparedRpcServerError.server(.request_schema(issue^))
                    )
                )
            self.native = self.handler.value().handle(
                rebind_var[Self.H.Request](request^), self.envelope.value()
            )
        if context.interrupted():
            self.request_interrupt()
        var next = self.native.value().poll(context)
        if not next:
            return None
        var terminal = next.take()
        var result: Outcome[Self.C.Success, Self.C.DomainError]
        try:
            result = rebind_var[Outcome[Self.C.Success, Self.C.DomainError]](
                terminal^.take()
            )
        except defect:
            return self._fail(.defected(rebind_var[Defect](defect^)))
        return self._reply(result^)

    def request_interrupt(mut self):
        self.interrupted = True
        if self.native:
            self.native.value().request_interrupt()

    def cancelled(self) -> Self.E:
        return .interrupted()

    def driver_lost(self) -> Self.E:
        return .defected(Defect.library(LibraryDefect.RunDriverDropped))

    def settle_driver_loss_outcome(mut self) -> Outcome[Self.A, Self.E]:
        comptime assert (
            Self.H.Operation.A == Outcome[Self.C.Success, Self.C.DomainError]
            and Self.H.Operation.E == Defect
        )
        self.request_interrupt()
        if self.native and not self.done:
            var terminal = self.native.value().settle_driver_loss_outcome()
            var result: Outcome[Self.C.Success, Self.C.DomainError]
            try:
                result = rebind_var[
                    Outcome[Self.C.Success, Self.C.DomainError]
                ](terminal^.take())
            except defect:
                return self._fail(.defected(rebind_var[Defect](defect^)))
            return self._reply(result^)
        return self._fail(self.driver_lost())

    def settle_driver_loss(mut self) -> Self.E:
        var outcome = self.settle_driver_loss_outcome()
        try:
            _ = outcome^.take()
        except reason:
            return reason^
        return self.driver_lost()

    def __deinit__(deinit self):
        if self.native and not self.done:
            _ = self.settle_driver_loss_outcome()
        _ = self.native^
        _ = self.envelope^
        _ = self.exchange^
        _ = self.encoder^
        _ = self.decoder^
        _ = self.handler^
        _ = self.operation^
