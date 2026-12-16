"""Prepared unary calls preadmit transport and both wire roles before encoding."""
from std.utils import Variant
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...core.computation import Effect, EffectConstruction, HasMemory, Exit
from ...core.outcome import (
    Outcome,
    FailureReason,
    Defect,
    LibraryDefect,
    RuntimeErrorMapTarget,
    Refusal,
)
from ...memory.storage import (
    PreparedMemory,
    MemoryError,
    SharedSlot,
    Reservation,
    _checked_add,
)
from ...memory.buffer import PreparedValues
from ...runtime.poll import PendingOperation, RunContext
from ...schema.json import PreparedJsonValue
from ...schema.owned_writer import JsonWriter
from ...schema.context import ParseLimits
from ...schema.issue import SchemaIssue, SchemaIssueKind
from ...encoding.frame import FRAME_HEADER_LENGTH
from ..definition import RpcOperationSpec, RpcOperationKind, RpcCallId
from ..wire import RpcEnvelopePolicy, RpcEnvelopeKind
from .memory import (
    PreparedRpcMemory,
    PreparedRpcExchange,
    PreparedRpcExchangeId,
)


trait PreparedRpcPayloadCodec(Deinitable, Movable):
    comptime Request: Movable & Deinitable
    comptime Success: Movable & Deinitable
    comptime DomainError: Movable & Deinitable

    def write_request(
        self, value: Self.Request, mut to: JsonWriter
    ) raises SchemaIssue:
        ...

    def read_request[
        origin: ImmOrigin
    ](
        self, from_: PreparedJsonValue[origin]
    ) raises SchemaIssue -> Self.Request:
        ...

    def write_success(
        self, value: Self.Success, mut to: JsonWriter
    ) raises SchemaIssue:
        ...

    def read_success[
        origin: ImmOrigin
    ](
        self, from_: PreparedJsonValue[origin]
    ) raises SchemaIssue -> Self.Success:
        ...

    def write_error(
        self, value: Self.DomainError, mut to: JsonWriter
    ) raises SchemaIssue:
        ...

    def read_error[
        origin: ImmOrigin
    ](
        self, from_: PreparedJsonValue[origin]
    ) raises SchemaIssue -> Self.DomainError:
        ...


@fieldwise_init
struct PreparedRpcOperation[C: PreparedRpcPayloadCodec](
    Movable, UnsafeAuditedCapture
):
    var _spec: RpcOperationSpec
    var _limits: ParseLimits
    var _codec: Self.C

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.C]()

    @staticmethod
    def new(
        var spec: RpcOperationSpec, limits: ParseLimits, var codec: Self.C
    ) raises MemoryError -> Self:
        if spec.kind != RpcOperationKind.Unary:
            raise MemoryError(MemoryError.UnsupportedRunContract)
        return Self(spec^, limits, codec^)

    def spec(ref self) -> ref[self] RpcOperationSpec:
        return self._spec

    def limits(self) -> ParseLimits:
        return self._limits

    def codec(ref self) -> ref[self] Self.C:
        return self._codec


trait PreparedRpcChannel(Deinitable, Movable):
    comptime Reservation: Movable & Deinitable
    comptime Error: Movable & Deinitable
    comptime Operation: PendingOperation

    def try_reserve(
        self, exchange: PreparedRpcExchange
    ) raises MemoryError -> Self.Reservation:
        ...

    def exchange(
        self,
        var reservation: Self.Reservation,
        var exchange: PreparedRpcExchange,
    ) -> Self.Operation:
        ...


def check_frame_storage(
    capacity: Int, policy: RpcEnvelopePolicy
) raises MemoryError:
    var requested = _checked_add(
        min(policy.frame.maximum_payload, policy.json.bytes),
        FRAME_HEADER_LENGTH,
    )
    if requested > capacity:
        raise MemoryError(MemoryError.ValueTooLarge, requested, capacity)


from ..client import RpcClientError
from .wire import (
    PreparedRpcWire,
    PreparedRpcEncoder,
    PreparedRpcDecoder,
    PreparedRpcEnvelope,
    PreparedRpcHeader,
    PreparedRpcWireError,
    PreparedRpcMetadataEntry,
    _Wire as _WireFailure,
    _Payload as _PayloadFailure,
    _Missing as _MissingFrame,
)
from std.builtin.rebind import rebind_var


@fieldwise_init
struct _Memory(Movable):
    var error: MemoryError


@fieldwise_init
struct _ResponseMemory(Movable):
    var call: RpcCallId
    var error: MemoryError


@fieldwise_init
struct _CallError[E: Movable & Deinitable, B: Movable & Deinitable](Movable):
    var error: RpcClientError[Self.E, Self.B]

    def take(deinit self) -> RpcClientError[Self.E, Self.B]:
        return self.error^


struct PreparedRpcClientError[E: Movable & Deinitable, B: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    comptime Arm = Variant[_Memory, _ResponseMemory, _CallError[Self.E, Self.B]]
    var _arm: Self.Arm

    def __init__(out self, var arm: Self.Arm):
        self._arm = arm^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()
        require_owned_capture[Self.B]()

    @staticmethod
    def memory(error: MemoryError) -> Self:
        return Self(_Memory(error.copy()))

    @staticmethod
    def response_memory(var call: RpcCallId, error: MemoryError) -> Self:
        return Self(_ResponseMemory(call^, error.copy()))

    @staticmethod
    def call(var error: RpcClientError[Self.E, Self.B]) -> Self:
        return Self(_CallError(error^))

    def is_memory(self) -> Bool:
        return self._arm.isa[_Memory]()

    def is_response_memory(self) -> Bool:
        return self._arm.isa[_ResponseMemory]()

    def is_call(self) -> Bool:
        return self._arm.isa[_CallError[Self.E, Self.B]]()

    def take_call(deinit self) raises Self -> RpcClientError[Self.E, Self.B]:
        if not self.is_call():
            raise self^
        return self._arm^.unwrap[_CallError[Self.E, Self.B]]().take()


@fieldwise_init
struct PreparedRpcClient[C: PreparedRpcPayloadCodec](
    Movable, UnsafeAuditedCapture
):
    var operation: SharedSlot[PreparedRpcOperation[Self.C]]
    var policy: RpcEnvelopePolicy
    var wire: PreparedRpcWire
    var memory: PreparedRpcMemory

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.C]()

    @staticmethod
    def new(
        var operation: SharedSlot[PreparedRpcOperation[Self.C]],
        policy: RpcEnvelopePolicy,
        var wire: PreparedRpcWire,
        var memory: PreparedRpcMemory,
    ) -> Self:
        return Self(operation^, policy.copy(), wire^, memory^)

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.operation.try_clone(),
            self.policy.copy(),
            self.wire.try_clone(),
            self.memory.try_clone(),
        )

    def call[
        R: HasMemory, T: PreparedRpcChannel
    ](
        self,
        construction: EffectConstruction[
            PreparedRpcClientError[Self.C.DomainError, T.Error], R
        ],
        channel: SharedSlot[T],
        request: SharedSlot[Self.C.Request],
        call: RpcCallId,
        metadata: SharedSlot[PreparedValues[PreparedRpcMetadataEntry]],
    ) -> Effect[
        Self.C.Success, PreparedRpcClientError[Self.C.DomainError, T.Error], R
    ]:
        comptime assert (
            T.Operation.A == PreparedRpcExchange
        ), "prepared transport must return the admitted exchange"
        comptime assert (
            T.Operation.E == FailureReason[T.Error]
        ), "prepared transport must preserve full provider causes"
        # Captures own their actual R backing; neither the request codec nor the
        # provider runs while the cold description is constructed.
        require_owned_capture[T]()
        require_owned_capture[Self.C.Request]()
        try:
            var capture = _Start[Self.C, T](
                self.try_clone(),
                channel.try_clone(),
                request.try_clone(),
                call.try_clone(),
                metadata.try_clone(),
                construction.memory().try_clone(),
            )
            return Effect[
                Self.C.Success,
                PreparedRpcClientError[Self.C.DomainError, T.Error],
                R,
            ].pending_reason_with_storage[
                _Start[Self.C, T], _Pending[Self.C, T], _start[Self.C, T, R]
            ](
                construction, capture^
            )
        except error:
            return .construction_refused(construction, error^)


@fieldwise_init
struct _TransportFailure[B: Movable & Deinitable](Movable):
    var call: RpcCallId
    var outcome: Exit[PreparedRpcExchange, Self.B]


@fieldwise_init
struct _Start[C: PreparedRpcPayloadCodec, T: PreparedRpcChannel](Movable):
    var client: PreparedRpcClient[Self.C]
    var channel: SharedSlot[Self.T]
    var request: SharedSlot[Self.C.Request]
    var call: RpcCallId
    var metadata: SharedSlot[PreparedValues[PreparedRpcMetadataEntry]]
    var frames: PreparedMemory


@fieldwise_init
struct _WriteRequest[C: PreparedRpcPayloadCodec](
    Movable, def(mut JsonWriter) raises SchemaIssue -> None
):
    var operation: SharedSlot[PreparedRpcOperation[Self.C]]
    var request: SharedSlot[Self.C.Request]

    def __call__(self, mut writer: JsonWriter) raises SchemaIssue:
        self.operation.value()._codec.write_request(
            self.request.value(), writer
        )


struct _Running[C: PreparedRpcPayloadCodec, T: PreparedRpcChannel](
    PendingOperation, UnsafeAuditedCapture
):
    comptime A = Self.C.Success
    comptime Error = PreparedRpcClientError[Self.C.DomainError, Self.T.Error]
    comptime E = FailureReason[Self.Error]
    var operation: Optional[Self.T.Operation]
    var decoder: Optional[PreparedRpcDecoder]
    var client_operation: SharedSlot[PreparedRpcOperation[Self.C]]
    var memory: PreparedRpcMemory
    var call: Optional[RpcCallId]
    var response_call: Optional[RpcCallId]
    var identity: PreparedRpcExchangeId
    var frames: PreparedMemory
    var original: Optional[Reservation[_TransportFailure[Self.T.Error]]]
    var initial: Optional[Self.E]

    def __init__(
        out self,
        var operation: Optional[Self.T.Operation],
        var decoder: Optional[PreparedRpcDecoder],
        var client_operation: SharedSlot[PreparedRpcOperation[Self.C]],
        var memory: PreparedRpcMemory,
        var call: Optional[RpcCallId],
        var response_call: Optional[RpcCallId],
        identity: PreparedRpcExchangeId,
        var frames: PreparedMemory,
        var original: Optional[Reservation[_TransportFailure[Self.T.Error]]],
        var initial: Optional[Self.E],
    ):
        self.operation = operation^
        self.decoder = decoder^
        self.client_operation = client_operation^
        self.memory = memory^
        self.call = call^
        self.response_call = response_call^
        self.identity = identity
        self.frames = frames^
        self.original = original^
        self.initial = initial^

    @staticmethod
    @inline(.always)
    def audit_capture():
        comptime assert (
            Self.T.Operation.A == PreparedRpcExchange
        ), "prepared transport must return the admitted exchange"
        comptime assert (
            Self.T.Operation.E == FailureReason[Self.T.Error]
        ), "prepared transport must preserve full provider causes"
        require_owned_capture[Self.T.Operation]()
        require_owned_capture[Self.C]()

    def cancelled(self) -> Self.E:
        return .interrupted()

    def driver_lost(self) -> Self.E:
        return .defected(Defect.library(LibraryDefect.RunDriverDropped))

    def request_interrupt(mut self):
        if self.operation:
            self.operation.value().request_interrupt()

    def settle_driver_loss(mut self) -> Self.E:
        if not self.operation:
            return self.driver_lost()
        var cause = rebind_var[FailureReason[Self.T.Error]](
            self.operation.value().settle_driver_loss()
        )
        self.operation = None
        return self._transport_failure(cause^)

    def _transport_failure(
        mut self, var cause: FailureReason[Self.T.Error]
    ) -> Self.E:
        var target: RuntimeErrorMapTarget[Self.Error]
        try:
            target = RuntimeErrorMapTarget[Self.Error](
                self.frames, cause.cleanup_count()
            )
        except error:
            if self.original and self.call:
                var held = (
                    self.original.take()
                    .initialize(
                        _TransportFailure(
                            self.call.take(),
                            Exit[PreparedRpcExchange, Self.T.Error].failure(
                                cause^
                            ),
                        )
                    )
                    .erase()
                )
                return .refused(
                    Refusal.with_source_cause(
                        error.requested,
                        error.available,
                        0,
                        error.code,
                        unsafe_source=held^,
                    )
                )
            return .defected(
                Defect.library(LibraryDefect.MissingInterpreterOutcome)
            )

        def uncertain(var source: Self.T.Error) {self} -> Self.Error:
            var call: Outcome[RpcCallId, MemoryError]
            try:
                call = .success(self.call.value().try_clone())
            except error:
                call = .failure(error^)
            return Self.Error.call(
                RpcClientError[Self.C.DomainError, Self.T.Error].uncertain(
                    call^, source^
                )
            )

        return cause^._unsafe_map_error_target_with(target, uncertain)

    def _response_memory(mut self, error: MemoryError) -> Self.Error:
        return Self.Error.response_memory(self.response_call.take(), error)

    def _schema(mut self, var issue: SchemaIssue) -> Self.Error:
        if issue.memory:
            return self._response_memory(issue.memory.value())
        return Self.Error.call(
            RpcClientError[Self.C.DomainError, Self.T.Error].response_schema(
                issue^
            )
        )

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        from ...core.outcome import PrimaryOutcome, Finalization

        Self.audit_capture()
        if self.initial:
            return Outcome[Self.A, Self.E].failure(self.initial.take())
        if not self.operation:
            return None
        # Rust call_in polls cancellation before dispatch. Keep accepted work
        # until its actual terminal outcome, then honor that entry decision.
        var cancelled_at_entry = context.interrupted()
        if cancelled_at_entry:
            self.request_interrupt()
        var polled = rebind_var[
            Optional[Outcome[PreparedRpcExchange, FailureReason[Self.T.Error]]]
        ](self.operation.value().poll(context))
        if not polled:
            return None
        if cancelled_at_entry:
            self.operation = None
            var terminal = polled.take()
            try:
                _ = terminal^.take()
            except cause:
                if cause.cleanup_count() > 0:
                    var report: Finalization[Self.T.Error]
                    try:
                        report = cause^.take_finalization()
                    except preserved:
                        return Outcome[Self.A, Self.E].failure(
                            self._transport_failure(preserved^)
                        )
                    report.primary = PrimaryOutcome[Self.T.Error].interrupted()
                    return Outcome[Self.A, Self.E].failure(
                        self._transport_failure(
                            FailureReason[Self.T.Error].finalization_failed(
                                report^
                            )
                        )
                    )
            return Outcome[Self.A, Self.E].failure(.interrupted())
        var exchange: PreparedRpcExchange
        try:
            exchange = polled.take().take()
        except cause:
            self.operation = None
            return Outcome[Self.A, Self.E].failure(
                self._transport_failure(cause^)
            )
        self.operation = None
        if not self.memory.matches_exchange(self.identity, exchange):
            return Outcome[Self.A, Self.E].failure(
                .expected(
                    Self.Error.call(
                        RpcClientError[
                            Self.C.DomainError, Self.T.Error
                        ].correlation_mismatch()
                    )
                )
            )
        var response: PreparedRpcEnvelope
        try:
            response = self.decoder.take().decode(exchange.response())
        except error:
            return Outcome[Self.A, Self.E].failure(
                .expected(
                    _wire_error[Self.C.DomainError, Self.T.Error](
                        error^, True, self.response_call
                    )
                )
            )
        var header = response.header()
        var kind = header.kind.copy()
        if header.call != self.call.value().as_str():
            return Outcome[Self.A, Self.E].failure(
                .expected(
                    Self.Error.call(
                        RpcClientError[
                            Self.C.DomainError, Self.T.Error
                        ].correlation_mismatch()
                    )
                )
            )
        ref operation = self.client_operation.value()
        if (
            header.operation != operation._spec.id.as_str()
            or header.version != operation._spec.version
        ):
            return Outcome[Self.A, Self.E].failure(
                .expected(
                    Self.Error.call(
                        RpcClientError[
                            Self.C.DomainError, Self.T.Error
                        ].operation_mismatch()
                    )
                )
            )
        if not kind.is_success() and not kind.is_domain_error():
            return Outcome[Self.A, Self.E].failure(
                .expected(
                    Self.Error.call(
                        RpcClientError[
                            Self.C.DomainError, Self.T.Error
                        ].unexpected_kind(kind.copy())
                    )
                )
            )
        try:
            response.check_payload()
        except issue:
            return Outcome[Self.A, Self.E].failure(
                .expected(self._schema(issue^))
            )
        if kind.is_success():
            var value: Self.A
            try:
                value = operation._codec.read_success(response.payload())
            except issue:
                return Outcome[Self.A, Self.E].failure(
                    .expected(self._schema(issue^))
                )
            return Outcome[Self.A, Self.E].success(value^)
        var domain: Self.C.DomainError
        try:
            domain = operation._codec.read_error(response.payload())
        except issue:
            return Outcome[Self.A, Self.E].failure(
                .expected(self._schema(issue^))
            )
        return Outcome[Self.A, Self.E].failure(
            .expected(
                Self.Error.call(
                    RpcClientError[Self.C.DomainError, Self.T.Error].domain(
                        domain^
                    )
                )
            )
        )


@fieldwise_init
struct _Pending[C: PreparedRpcPayloadCodec, T: PreparedRpcChannel](
    PendingOperation, UnsafeAuditedCapture
):
    comptime A = Self.C.Success
    comptime E = FailureReason[
        PreparedRpcClientError[Self.C.DomainError, Self.T.Error]
    ]
    var running: Optional[_Running[Self.C, Self.T]]
    var initial: Optional[Self.E]

    @staticmethod
    @inline(.always)
    def audit_capture():
        _Running[Self.C, Self.T].audit_capture()

    def cancelled(self) -> Self.E:
        return .interrupted()

    def driver_lost(self) -> Self.E:
        return .defected(Defect.library(LibraryDefect.RunDriverDropped))

    def request_interrupt(mut self):
        if self.running:
            self.running.value().request_interrupt()

    def settle_driver_loss(mut self) -> Self.E:
        if self.running:
            return self.running.value().settle_driver_loss()
        if self.initial:
            return self.initial.take()
        return self.driver_lost()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        if self.initial:
            return Outcome[Self.A, Self.E].failure(self.initial.take())
        if self.running:
            return self.running.value().poll(context)
        return None


@fieldwise_init
struct _Encoded[C: PreparedRpcPayloadCodec, T: PreparedRpcChannel](Movable):
    var exchange: PreparedRpcExchange
    var decoder: PreparedRpcDecoder
    var provider: Self.T.Reservation
    var operation: SharedSlot[PreparedRpcOperation[Self.C]]
    var memory: PreparedRpcMemory
    var call: RpcCallId
    var response_call: RpcCallId
    var frames: PreparedMemory
    var original: Reservation[_TransportFailure[Self.T.Error]]

    def into_pending(deinit self, channel: Self.T) -> _Running[Self.C, Self.T]:
        var id = self.exchange.id()
        var pending = channel.exchange(self.provider^, self.exchange^)
        return _Running[Self.C, Self.T](
            Optional(pending^),
            Optional(self.decoder^),
            self.operation^,
            self.memory^,
            Optional(self.call^),
            Optional(self.response_call^),
            id,
            self.frames^,
            Optional(self.original^),
            None,
        )


def _encode[
    C: PreparedRpcPayloadCodec, T: PreparedRpcChannel
](capture: _Start[C, T]) raises PreparedRpcClientError[
    C.DomainError, T.Error
] -> _Encoded[C, T]:
    comptime Error = PreparedRpcClientError[C.DomainError, T.Error]
    var exchange: PreparedRpcExchange
    var encoder: PreparedRpcEncoder
    var decoder: PreparedRpcDecoder
    var provider: T.Reservation
    var operation: SharedSlot[PreparedRpcOperation[C]]
    var memory: PreparedRpcMemory
    var call: RpcCallId
    var response_call: RpcCallId
    var frames: PreparedMemory
    var original: Reservation[_TransportFailure[T.Error]]
    var write: _WriteRequest[C]
    # Admission follows the reference order. Every additional Mojo owner and
    # complete-cause carrier is also admitted before the first payload callback.
    try:
        exchange = capture.client.memory.try_admit(capture.call.try_clone())
        check_frame_storage(exchange.request_capacity(), capture.client.policy)
        check_frame_storage(exchange.response_capacity(), capture.client.policy)
        encoder = capture.client.wire.reserve_encode(
            capture.client.policy, capture.client.operation.value().limits()
        )
        decoder = capture.client.wire.reserve_decode(
            capture.client.policy, capture.client.operation.value().limits()
        )
        operation = capture.client.operation.try_clone()
        memory = capture.client.memory.try_clone()
        call = capture.call.try_clone()
        response_call = capture.call.try_clone()
        frames = capture.frames.try_clone()
        original = capture.frames.reserve[_TransportFailure[T.Error]]()
        write = _WriteRequest[C](
            capture.client.operation.try_clone(), capture.request.try_clone()
        )
        provider = capture.channel.value().try_reserve(exchange)
    except error:
        raise Error.memory(error)
    var operation_text = (
        capture.client.operation.value().spec().id.as_str().as_bytes()
    )
    var call_text = capture.call.as_str().as_bytes()
    # Both immutable byte owners are retained by this capture until encoding
    # returns. Their joint header view cannot outlive that capture.
    var header = PreparedRpcHeader[origin_of(capture)](
        StringSpan(
            unsafe_from_utf8=Span(
                unsafe_ptr=Pointer[UInt8, origin_of(capture)](
                    unsafe_from_address=Int(operation_text.unsafe_ptr())
                ),
                length=len(operation_text),
            )
        ),
        capture.client.operation.value().spec().version,
        StringSpan(
            unsafe_from_utf8=Span(
                unsafe_ptr=Pointer[UInt8, origin_of(capture)](
                    unsafe_from_address=Int(call_text.unsafe_ptr())
                ),
                length=len(call_text),
            )
        ),
        RpcEnvelopeKind.request(),
        None,
    )
    var unused_response_call: Optional[RpcCallId] = None
    try:
        encoder^.encode(
            header,
            capture.metadata.value().as_span(),
            exchange.request_mut(),
            write^,
        )
    except error:
        raise _wire_error[C.DomainError, T.Error](
            error^, False, unused_response_call
        )
    return _Encoded[C, T](
        exchange^,
        decoder^,
        provider^,
        operation^,
        memory^,
        call^,
        response_call^,
        frames^,
        original^,
    )


def _start[
    C: PreparedRpcPayloadCodec, T: PreparedRpcChannel, R: HasMemory
](
    capture: _Start[C, T], mut env: R, context: RunContext
) raises MemoryError -> _Pending[C, T]:
    if context.interrupted():
        return _Pending[C, T](
            None,
            FailureReason[
                PreparedRpcClientError[C.DomainError, T.Error]
            ].interrupted(),
        )
    var encoded: _Encoded[C, T]
    try:
        encoded = _encode(capture)
    except error:
        return _Pending[C, T](
            None,
            FailureReason[
                PreparedRpcClientError[C.DomainError, T.Error]
            ].expected(error^),
        )
    # A codec may have observed/requested cancellation while encoding. No
    # provider exchange starts if cancellation won this pre-dispatch boundary.
    if context.interrupted():
        return _Pending[C, T](
            None,
            FailureReason[
                PreparedRpcClientError[C.DomainError, T.Error]
            ].interrupted(),
        )
    return _Pending[C, T](encoded^.into_pending(capture.channel.value()), None)


def _wire_error[
    E: Movable & Deinitable, B: Movable & Deinitable
](
    var error: PreparedRpcWireError,
    response: Bool,
    mut call: Optional[RpcCallId],
) -> PreparedRpcClientError[E, B]:
    comptime Result = PreparedRpcClientError[E, B]
    comptime Call = RpcClientError[E, B]
    var parts = error^.into_parts()
    if parts.isa[MemoryError]():
        var memory = parts^.unwrap[MemoryError]()
        if response:
            return Result.response_memory(call.take(), memory)
        return Result.memory(memory)
    if parts.isa[_WireFailure]():
        return Result.call(Call.wire(parts^.unwrap[_WireFailure]().take()))
    if parts.isa[_PayloadFailure]():
        var issue = parts^.unwrap[_PayloadFailure]().take()
        if response:
            return Result.call(Call.response_schema(issue^))
        return Result.call(Call.request_schema(issue^))
    if parts.isa[_MissingFrame]():
        return Result.call(Call.missing_response())
    return Result.call(Call.extra_response())
