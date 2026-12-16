"""Scoped connection identity and serialized native send/receive operations."""
from std.atomic import Atomic
from std.utils.lock import BlockingSpinLock
from std.builtin.rebind import rebind_var
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.computation import Effect, EffectConstruction, HasMemory
from ..core.outcome import (
    Outcome,
    FailureReason,
    Defect,
    LibraryDefect,
    _Success,
)
from ..memory.storage import (
    PreparedMemory,
    MemoryError,
    SharedSlot,
    SlotPool,
    PoolLease,
)
from ..memory.buffer import PreparedValues
from ..memory.cleanup import PreparedCleanupConfig, PreparedCleanupReservation
from ..runtime.poll import PendingOperation, RunContext
from ..concurrent.semaphore import PreparedSemaphorePermit
from ..http.memory import HttpAdmissionPermit
from ..time.schedule import HasClock
from ..time.sleep_clock import SleepingClock
from .transport import WebSocket, check_websocket
from .owner import SocketHandle, OwnedWebSocket
from .metadata import (
    WebSocketMetadataMemory,
    WebSocketProtocol,
    WebSocketProtocolError,
)
from .values import (
    WebSocketMessage,
    WebSocketFrame,
    WebSocketDataFrame,
    WebSocketReceive,
    WebSocketCloseInfo,
    WebSocketFragmentKind,
    WebSocketLimits,
    MessageBuffer,
    append_message_fragment,
    finish_message,
)
from .errors import WebSocketError, WebSocketOperation, WebSocketTransportError
from .memory import (
    SocketControls,
    SocketReservation,
    SocketGateEnter,
    GateError,
)
from .close_driver import _Shutdown
import effect.websocket.lifecycle as _lifecycle


def _memory(error: MemoryError) -> WebSocketError:
    return WebSocketError.memory(error.copy())


def _gate_failure(var error: GateError) -> FailureReason[WebSocketError]:
    if error.kind() == GateError.Interrupted:
        return FailureReason[WebSocketError].interrupted()
    if error.kind() == GateError.Closed:
        return FailureReason[WebSocketError].expected(WebSocketError.closed())
    var memory = error.memory_error()
    return FailureReason[WebSocketError].expected(
        WebSocketError.memory(memory.take())
    )


@fieldwise_init
struct _Inner[S: WebSocket](Movable, UnsafeAuditedCapture):
    var metadata: WebSocketMetadataMemory
    var negotiation: Outcome[
        Optional[WebSocketProtocol], WebSocketProtocolError
    ]
    var socket: SocketHandle[Self.S]
    var shutdown: _Shutdown[Self.S]
    var limits: WebSocketLimits
    var controls: PoolLease[SocketControls]
    var recipes: PreparedMemory
    var cleanup: PreparedCleanupConfig[WebSocketError]
    var messages: SlotPool[PreparedValues[UInt8]]
    var ended: Atomic[Int64]
    var gate: BlockingSpinLock

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.S]()
        require_owned_capture[Self.S.Dispose]()

    def __deinit__(deinit self):
        _lifecycle.drop_inner(self)


@fieldwise_init
struct _SendCapture[S: WebSocket](Movable, UnsafeAuditedCapture):
    var owner: SharedSlot[_Inner[Self.S]]
    var message: WebSocketMessage

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.S]()


struct _Send[S: WebSocket](PendingOperation, UnsafeAuditedCapture):
    comptime A = NoneType
    comptime E = FailureReason[WebSocketError]
    var owner: Optional[SharedSlot[_Inner[Self.S]]]
    var message: Optional[WebSocketMessage]
    var admission: Optional[HttpAdmissionPermit]
    var entering: Optional[SocketGateEnter]
    var sending: Optional[PreparedSemaphorePermit]
    var native: Optional[Self.S.Send]
    var context: RunContext
    var initial: Optional[Self.E]
    var prepared: Bool
    var done: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.S]()
        require_owned_capture[Self.S.Send]()

    def __init__(out self, capture: _SendCapture[Self.S], context: RunContext):
        check_websocket[Self.S]()
        self.owner = None
        self.message = None
        self.admission = None
        self.entering = None
        self.sending = None
        self.native = None
        self.context = RunContext()
        self.initial = None
        self.prepared = False
        self.context.mask_depth = context.mask_depth
        self.context.cancellation_requested = context.cancellation_requested
        self.done = False
        try:
            self.message = capture.message.try_clone()
            self.owner = capture.owner.try_clone()
            ref root = self.owner.value().value()
            if len(self.message.value()) > root.limits.max_message_bytes:
                self.initial = Self.E.expected(
                    WebSocketError.message_too_large(
                        root.limits.max_message_bytes
                    )
                )
                return
            try:
                self.admission = root.controls.value().operations.admit()
            except error:
                self.initial = Self.E.expected(
                    WebSocketError.closed()
                ) if error.code == MemoryError.Closed else Self.E.expected(
                    WebSocketError.memory(error^)
                )
                return
        except error:
            self.initial = Self.E.expected(WebSocketError.memory(error^))

    @staticmethod
    def make[
        R: HasMemory
    ](
        capture: _SendCapture[Self.S], mut env: R, context: RunContext
    ) raises MemoryError -> Self:
        return Self(capture, context)

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))

    def request_interrupt(mut self):
        self.context.request_cancel()
        if self.native:
            self.native.value().request_interrupt()

    def _retire(mut self):
        self.native = None
        self.entering = None
        self.sending = None
        self.admission = None
        self.message = None
        self.done = True

    def _native_result(
        mut self, var result: Outcome[NoneType, Defect]
    ) -> Outcome[Self.A, Self.E]:
        self._retire()
        try:
            _ = result^.take()
            return Outcome[Self.A, Self.E].success(None)
        except defect:
            return Outcome[Self.A, Self.E].failure(
                Self.E.expected(
                    WebSocketError.transport(WebSocketOperation.Send, defect^)
                )
            )

    def settle_driver_loss_outcome(mut self) -> Outcome[Self.A, Self.E]:
        if self.native:
            self.request_interrupt()
            var result = rebind_var[Outcome[NoneType, Defect]](
                self.native.value().settle_driver_loss_outcome()
            )
            return self._native_result(result^)
        self._retire()
        return Outcome[Self.A, Self.E].failure(self.driver_lost())

    def settle_driver_loss(mut self) -> Self.E:
        var result = self.settle_driver_loss_outcome()
        try:
            _ = result^.take()
        except reason:
            return reason^
        return self.driver_lost()

    def __deinit__(deinit self):
        if not self.done:
            _ = self.settle_driver_loss_outcome()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        if self.done:
            return None
        if self.initial:
            var reason = self.initial.take()
            self._retire()
            return Outcome[Self.A, Self.E].failure(reason^)
        ref root = self.owner.value().value()
        if not self.prepared:
            var mask = self.context.mask_depth
            var interrupted = self.context.cancellation_requested
            try:
                self.context = context.try_capture(root.recipes)
                self.context.mask_depth = mask
                if interrupted:
                    self.context.request_cancel()
                self.entering = root.controls.value().sending.enter(
                    self.context
                )
            except error:
                self._retire()
                return Outcome[Self.A, Self.E].failure(
                    Self.E.expected(WebSocketError.memory(error^))
                )
            self.prepared = True
        self.context._wake_armed = False
        if not self.sending:
            var entered = self.entering.value().poll(self.context)
            context._inherit_readiness(self.context)
            if not entered:
                return None
            var result = entered.take()
            try:
                self.sending = result^.take()
            except error:
                self._retire()
                return Outcome[Self.A, Self.E].failure(_gate_failure(error^))
            self.entering = None
            if root.ended.load() != 0:
                self._retire()
                return Outcome[Self.A, Self.E].failure(
                    Self.E.expected(WebSocketError.closed())
                )
            # The protocol gate honors masking; native methods receive the
            # original raw cancellation token, as in the provider contract.
            self.context.mask_depth = 0
            try:
                self.native = root.socket.send(
                    self.message.take(), self.context, root.recipes
                )
            except error:
                self._retire()
                return Outcome[Self.A, Self.E].failure(
                    Self.E.expected(WebSocketError.memory(error^))
                )
        if self.context.interrupted():
            self.native.value().request_interrupt()
        var pending = self.native.value().poll(self.context)
        context._inherit_readiness(self.context)
        if not pending:
            return None
        var outcome = self._native_result(
            rebind_var[Outcome[NoneType, Defect]](pending.take())
        )
        if outcome.is_success():
            context._preserve_terminal_success = True
        return outcome^


@fieldwise_init
struct _ReceiveCapture[S: WebSocket](Movable, UnsafeAuditedCapture):
    var owner: SharedSlot[_Inner[Self.S]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.S]()


struct _Receive[S: WebSocket](PendingOperation, UnsafeAuditedCapture):
    comptime A = WebSocketReceive
    comptime E = FailureReason[WebSocketError]
    var owner: Optional[SharedSlot[_Inner[Self.S]]]
    var admission: Optional[HttpAdmissionPermit]
    var entering: Optional[SocketGateEnter]
    var receiving: Optional[PreparedSemaphorePermit]
    var native: Optional[Self.S.Receive]
    var context: RunContext
    var bytes: Optional[MessageBuffer]
    var kind: Optional[WebSocketFragmentKind]
    var initial: Optional[Self.E]
    var prepared: Bool
    var done: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.S]()
        require_owned_capture[Self.S.Receive]()

    def __init__(
        out self, capture: _ReceiveCapture[Self.S], context: RunContext
    ):
        check_websocket[Self.S]()
        self.owner = None
        self.admission = None
        self.entering = None
        self.receiving = None
        self.native = None
        self.context = RunContext()
        self.bytes = None
        self.kind = None
        self.initial = None
        self.prepared = False
        self.context.mask_depth = context.mask_depth
        self.context.cancellation_requested = context.cancellation_requested
        self.done = False
        try:
            self.owner = capture.owner.try_clone()
            ref root = self.owner.value().value()
            try:
                self.admission = root.controls.value().operations.admit()
            except error:
                self.initial = Self.E.expected(
                    WebSocketError.closed()
                ) if error.code == MemoryError.Closed else Self.E.expected(
                    WebSocketError.memory(error^)
                )
                return
            self.bytes = MessageBuffer(root.messages.try_checkout())
        except error:
            self.initial = Self.E.expected(WebSocketError.memory(error^))

    @staticmethod
    def make[
        R: HasMemory
    ](
        capture: _ReceiveCapture[Self.S], mut env: R, context: RunContext
    ) raises MemoryError -> Self:
        return Self(capture, context)

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))

    def request_interrupt(mut self):
        self.context.request_cancel()
        if self.native:
            self.native.value().request_interrupt()

    def _retire(mut self):
        self.native = None
        self.entering = None
        self.receiving = None
        self.admission = None
        self.bytes = None
        self.done = True

    def _failure(mut self, var reason: Self.E) -> Outcome[Self.A, Self.E]:
        self._retire()
        return Outcome[Self.A, Self.E].failure(reason^)

    def _transport_failure(
        mut self, var error: WebSocketTransportError
    ) -> Outcome[Self.A, Self.E]:
        var arm = error^.into_parts()
        if arm.isa[MemoryError]():
            return self._failure(
                Self.E.expected(
                    WebSocketError.memory(arm^.unwrap[MemoryError]())
                )
            )
        return self._failure(
            Self.E.expected(
                WebSocketError.transport(
                    WebSocketOperation.Receive, arm^.unwrap[Defect]()
                )
            )
        )

    def settle_driver_loss_outcome(mut self) -> Outcome[Self.A, Self.E]:
        if self.native:
            self.request_interrupt()
            var joined = rebind_var[
                Outcome[WebSocketFrame, WebSocketTransportError]
            ](self.native.value().settle_driver_loss_outcome())
            self.native = None
            try:
                var frame = joined^.take()
                return self._frame(frame^)
            except error:
                return self._transport_failure(error^)
        return self._failure(self.driver_lost())

    def settle_driver_loss(mut self) -> Self.E:
        var result = self.settle_driver_loss_outcome()
        try:
            _ = result^.take()
        except reason:
            return reason^
        return self.driver_lost()

    def __deinit__(deinit self):
        if not self.done:
            _ = self.settle_driver_loss_outcome()

    def _frame(mut self, var frame: WebSocketFrame) -> Outcome[Self.A, Self.E]:
        var arm = frame^.into_parts()
        if arm.isa[WebSocketCloseInfo]():
            var info = arm^.unwrap[WebSocketCloseInfo]()
            self._retire()
            return Outcome[Self.A, Self.E].success(
                WebSocketReceive.closed(info^)
            )
        var data = arm^.unwrap[WebSocketDataFrame]()
        var kind, bytes, end = data^.into_parts()
        try:
            append_message_fragment(
                self.kind,
                kind,
                self.bytes.value(),
                bytes,
                self.owner.value().value().limits.max_message_bytes,
            )
        except error:
            return self._failure(Self.E.expected(error^))
        if end:
            var buffer = self.bytes.take()
            var outcome = finish_message(buffer^, self.kind)
            self._retire()
            return outcome^
        return self._failure(self.driver_lost())

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        if self.done:
            return None
        if self.initial:
            return self._failure(self.initial.take())
        ref root = self.owner.value().value()
        if not self.prepared:
            var mask = self.context.mask_depth
            var interrupted = self.context.cancellation_requested
            try:
                self.context = context.try_capture(root.recipes)
                self.context.mask_depth = mask
                if interrupted:
                    self.context.request_cancel()
                self.entering = root.controls.value().receiving.enter(
                    self.context
                )
            except error:
                return self._failure(
                    Self.E.expected(WebSocketError.memory(error^))
                )
            self.prepared = True
        self.context._wake_armed = False
        if not self.receiving:
            var entered = self.entering.value().poll(self.context)
            context._inherit_readiness(self.context)
            if not entered:
                return None
            var gate = entered.take()
            try:
                self.receiving = gate^.take()
            except error:
                return self._failure(_gate_failure(error^))
            self.entering = None
            if root.ended.load() != 0:
                return self._failure(Self.E.expected(WebSocketError.closed()))
            self.context.mask_depth = 0
        if not self.native:
            try:
                var description = root.metadata.reserve_close_description()
                self.native = root.socket.receive(
                    root.limits.receive_buffer_bytes,
                    self.context,
                    root.recipes,
                    description^,
                )
            except error:
                return self._failure(
                    Self.E.expected(WebSocketError.memory(error^))
                )
        if self.context.interrupted():
            self.native.value().request_interrupt()
        var pending = self.native.value().poll(self.context)
        context._inherit_readiness(self.context)
        if not pending:
            return None
        self.native = None
        var ready = rebind_var[
            Outcome[WebSocketFrame, WebSocketTransportError]
        ](pending.take())
        var frame: WebSocketFrame
        try:
            frame = ready^.take()
        except error:
            return self._transport_failure(error^)
        var arm = frame^.into_parts()
        if arm.isa[WebSocketCloseInfo]():
            var info = arm^.unwrap[WebSocketCloseInfo]()
            self._retire()
            context._preserve_terminal_success = True
            return Outcome[Self.A, Self.E].success(
                WebSocketReceive.closed(info^)
            )
        var data = arm^.unwrap[WebSocketDataFrame]()
        var kind, bytes, end = data^.into_parts()
        try:
            append_message_fragment(
                self.kind,
                kind,
                self.bytes.value(),
                bytes,
                root.limits.max_message_bytes,
            )
        except error:
            return self._failure(Self.E.expected(error^))
        if end:
            var outcome = finish_message(self.bytes.take(), self.kind)
            self._retire()
            if outcome.is_success():
                context._preserve_terminal_success = True
            return outcome^
        if context._wake:
            context._wake.value().notify()
            context._wake_armed = True
        return None


@fieldwise_init
struct WebSocketConnection[S: WebSocket](Movable, UnsafeAuditedCapture):
    var _inner: SharedSlot[_Inner[Self.S]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.S]()

    @staticmethod
    def new(
        var socket: OwnedWebSocket[Self.S],
        limits: WebSocketLimits,
        var reservation: SocketReservation[Self.S],
    ) -> Self:
        check_websocket[Self.S]()
        var native, disposing, negotiation = socket^.unpack()
        var metadata, frame, controls, shutdown, recipes, cleanup, messages = (
            reservation^.unpack()
        )
        shutdown.bind(disposing^)
        var inner = (
            frame
            ^.initialize(
                _Inner[Self.S](
                    metadata^,
                    negotiation^,
                    native^,
                    shutdown^,
                    limits,
                    controls^,
                    recipes^,
                    cleanup^,
                    messages^,
                    Atomic[Int64](0),
                    BlockingSpinLock(),
                )
            ).share()
        )
        return Self(inner^)

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._inner.try_clone())

    def construction[
        R: HasMemory
    ](self) raises MemoryError -> EffectConstruction[WebSocketError, R]:
        return EffectConstruction[WebSocketError, R](
            self._inner.value().recipes.try_clone(), _memory
        )

    def check_protocol(self) -> Outcome[NoneType, WebSocketProtocolError]:
        return self._inner.value().negotiation.visit(
            lambda (selected: Optional[WebSocketProtocol]) -> Outcome[
                NoneType, WebSocketProtocolError
            ]: .success(None),
            lambda (error: WebSocketProtocolError) -> Outcome[
                NoneType, WebSocketProtocolError
            ]: .failure(error.copy()),
        )

    def subprotocol(self) -> Optional[StringSpan[origin_of(self)]]:
        ref negotiation = self._inner.value().negotiation
        if negotiation._arm.isa[_Success[Optional[WebSocketProtocol]]]():
            ref selected = negotiation._arm[
                _Success[Optional[WebSocketProtocol]]
            ].value
            if selected:
                var name = selected.value().as_str()
                return StringSpan(
                    unsafe_from_utf8=Span(
                        unsafe_ptr=Pointer[UInt8, origin_of(self)](
                            unsafe_from_address=Int(name.unsafe_ptr())
                        ),
                        length=name.byte_length(),
                    )
                )
        return None

    def send[
        R: HasMemory
    ](self, var message: WebSocketMessage) -> Effect[
        NoneType, WebSocketError, R
    ]:
        comptime Result = Effect[NoneType, WebSocketError, R]
        try:
            var admitted = message^.admit(self._inner.value().recipes)
            var construction = self.construction[R]()
            return Result.pending_reason_with_storage[
                _SendCapture[Self.S], _Send[Self.S], _Send[Self.S].make[R]
            ](
                construction,
                _SendCapture[Self.S](self._inner.try_clone(), admitted^),
            )
        except error:
            return Result.refused(error^, _memory)

    def receive[
        R: HasMemory
    ](self) -> Effect[WebSocketReceive, WebSocketError, R]:
        comptime Result = Effect[WebSocketReceive, WebSocketError, R]
        try:
            var construction = self.construction[R]()
            return Result.pending_reason_with_storage[
                _ReceiveCapture[Self.S],
                _Receive[Self.S],
                _Receive[Self.S].make[R],
            ](construction, _ReceiveCapture[Self.S](self._inner.try_clone()))
        except error:
            return Result.refused(error^, _memory)

    def abort[R: HasMemory](self) -> Effect[NoneType, WebSocketError, R]:
        return _lifecycle.abort[Self.S, R](self._inner)

    def close[
        R: HasMemory & HasClock
    ](self) -> Effect[NoneType, WebSocketError, R] where conforms_to(
        R.ClockType, SleepingClock
    ):
        return _lifecycle.close[Self.S, R](self._inner)

    def release[
        E: Movable & Deinitable, Mapper: def(var WebSocketError) -> E
    ](
        deinit self, var rest: PreparedCleanupReservation[E], var mapper: Mapper
    ) -> _lifecycle.WebSocketRelease[Self.S, E, Mapper]:
        return _lifecycle.release[Self.S, E, Mapper](
            self._inner^, rest^, mapper^
        )
