"""Preadmitted, cold provider operations shared by transport capabilities."""
from effect.memory.storage import (
    PreparedMemory,
    Reservation,
    SlotLease,
    MemoryError,
)
from effect.runtime.poll import PendingOperation, RunContext
from effect.core.outcome import Outcome
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from std.builtin.rebind import rebind_var
from effect.http.request import HttpRequest
from effect.http.response import HttpBody, HttpResponse
from effect.http.construction import PreparedHttpResponse, HttpTransportError


trait HttpTransport(Deinitable, Movable):
    """Application-selected provider; accepted native work stays in Send.

    send may refuse physical admission before work. An accepted Send must own
    every retained native handle and settle it before returning a failure.
    """

    comptime Body: HttpBody
    comptime Error: Movable & Deinitable
    comptime Send: PendingOperation

    def send(
        self,
        var request: HttpRequest,
        mut cancellation: RunContext,
        var response_storage: PreparedHttpResponse[Self.Body, Self.Error],
        memory: PreparedMemory,
    ) raises MemoryError -> Self.Send:
        ...


trait HasHttpTransport:
    comptime Transport: HttpTransport

    def http_transport(ref self) -> ref[self] Self.Transport:
        ...


def check_http_transport[T: HttpTransport]():
    """Validate the provider's exact typed response and transport channel."""
    comptime assert (
        T.Send.A == HttpResponse[T.Body, T.Error]
    ), "HTTP send must return its owned response"
    comptime assert (
        T.Send.E == HttpTransportError[T.Error]
    ), "HTTP send must preserve typed rejection"


trait TransportFactory(Deinitable, Movable):
    """Owned once callback consumed before its provider is pinned."""

    comptime Input: Movable & Deinitable
    comptime Operation: PendingOperation

    def create(deinit self, var input: Self.Input) -> Self.Operation:
        ...


struct _ThinFactory[
    I: Movable & Deinitable,
    Op: PendingOperation,
    factory: Optional[def(var I) thin -> Op],
](TransportFactory, UnsafeAuditedCapture):
    comptime Input = Self.I
    comptime Operation = Self.Op

    def __init__(out self):
        pass

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def create(deinit self, var input: Self.I) -> Self.Op:
        comptime assert Bool(
            Self.factory
        ), "transport reservation requires a provider factory"
        return Self.factory.value()(input^)


@fieldwise_init
struct _TransportState[
    I: Movable & Deinitable,
    Op: PendingOperation,
    Factory: TransportFactory,
    on_cancel: def() thin -> Op.E,
    on_loss: def() thin -> Op.E,
](Movable):
    var input: Optional[Self.I]
    var factory: Optional[Self.Factory]
    var operation: Optional[Self.Op]
    var done: Bool
    var interrupt_requested: Bool
    var interrupt_delivered: Bool

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.Op.A, Self.Op.E]]:
        if self.done:
            return None
        if context.interrupted():
            self.request_interrupt()
        if not self.operation:
            # Input and callback move before the provider acquires its stable
            # address; the initialized operation never leaves this field.
            comptime assert (
                Self.Factory.Input == Self.I
            ), "transport factory input must match its acquired input"
            comptime assert (
                Self.Factory.Operation == Self.Op
            ), "transport factory must return its exact provider operation"
            var factory = self.factory.take()
            var input = self.input.take()
            var operation = factory^.create(
                rebind_var[Self.Factory.Input](input^)
            )
            self.operation = rebind_var[Self.Op](operation^)
        if self.interrupt_requested and not self.interrupt_delivered:
            self.operation.value().request_interrupt()
            self.interrupt_delivered = True
        var outcome = self.operation.value().poll(context)
        self.done = Bool(outcome)
        return outcome^

    def cancelled(self) -> Self.Op.E:
        if case .some(ref operation) = self.operation:
            return operation.cancelled()
        return Self.on_cancel()

    def driver_lost(self) -> Self.Op.E:
        if case .some(ref operation) = self.operation:
            return operation.driver_lost()
        return Self.on_loss()

    def request_interrupt(mut self):
        if self.done:
            return
        self.interrupt_requested = True
        if self.operation and not self.interrupt_delivered:
            self.operation.value().request_interrupt()
            self.interrupt_delivered = True

    def settle_driver_loss(mut self) -> Self.Op.E:
        if self.done:
            return self.driver_lost()
        self.done = True
        if case .some(ref operation) = self.operation:
            return operation.settle_driver_loss()
        # No provider exists yet. Retire the acquired input and callback
        # directly, without invoking a cold factory during abandonment.
        self.input = None
        self.factory = None
        return Self.on_loss()

    def __deinit__(deinit self):
        if not self.done:
            if case .some(ref operation) = self.operation:
                _ = operation.settle_driver_loss()
            else:
                _ = self.input^
                _ = self.factory^
        # Keep an initialized provider at its admitted address through its
        # automatic in-place field destruction, including after settlement.


@fieldwise_init
struct PreparedTransportFuture[
    I: Movable & Deinitable,
    Op: PendingOperation,
    factory: Optional[def(var I) thin -> Op],
    on_cancel: def() thin -> Op.E,
    on_loss: def() thin -> Op.E,
    Factory: TransportFactory = _ThinFactory[I, Op, factory],
](Movable):
    """Admit one stable provider record before acquiring its native input.

    Existing thin factories remain a convenience. A runtime factory is an
    audited owned callback retained by this same affine reservation.
    """

    comptime State = _TransportState[
        Self.I, Self.Op, Self.Factory, Self.on_cancel, Self.on_loss
    ]
    comptime Future = TransportFuture[
        Self.I,
        Self.Op,
        Self.factory,
        Self.on_cancel,
        Self.on_loss,
        Self.Factory,
    ]
    var _reservation: Reservation[Self.State]
    var _factory: Self.Factory

    @staticmethod
    def reserve(memory: PreparedMemory) raises MemoryError -> Self:
        comptime assert (
            Self.Factory == _ThinFactory[Self.I, Self.Op, Self.factory]
        ), "supply the owned runtime factory when reserving this transport"
        var callback = _ThinFactory[Self.I, Self.Op, Self.factory]()
        return Self.reserve(memory, rebind_var[Self.Factory](callback^))

    @staticmethod
    def reserve(
        memory: PreparedMemory, var callback: Self.Factory
    ) raises MemoryError -> Self:
        Self.Future.audit_capture()
        return Self(memory.reserve[Self.State](), callback^)

    @staticmethod
    def reserve_with_factory[
        F: TransportFactory
    ](
        memory: PreparedMemory, var callback: F
    ) raises MemoryError -> PreparedTransportFuture[
        Self.I, Self.Op, None, Self.on_cancel, Self.on_loss, F
    ]:
        return PreparedTransportFuture[
            Self.I, Self.Op, None, Self.on_cancel, Self.on_loss, F
        ].reserve(memory, callback^)

    def bind(deinit self, var input: Self.I) -> Self.Future:
        """Transfer acquired ownership without allocation or factory invocation.
        """
        return Self.Future(
            self._reservation
            ^.initialize(
                Self.State(input^, self._factory^, None, False, False, False)
            )
        )


@fieldwise_init
struct TransportFuture[
    I: Movable & Deinitable,
    Op: PendingOperation,
    factory: Optional[def(var I) thin -> Op],
    on_cancel: def() thin -> Op.E,
    on_loss: def() thin -> Op.E,
    Factory: TransportFactory = _ThinFactory[I, Op, factory],
](PendingOperation, UnsafeAuditedCapture):
    """An owned provider whose factory remains cold until the first poll.

    Moving this handle moves only its admitted slot owner. Ordinary owned_run
    and RunObserver native await drive it through the existing pending kernel.
    """

    comptime A = Self.Op.A
    comptime E = Self.Op.E
    comptime State = _TransportState[
        Self.I, Self.Op, Self.Factory, Self.on_cancel, Self.on_loss
    ]
    comptime Prepared = PreparedTransportFuture[
        Self.I,
        Self.Op,
        Self.factory,
        Self.on_cancel,
        Self.on_loss,
        Self.Factory,
    ]
    var _state: SlotLease[Self.State]

    @staticmethod
    @inline(.always)
    def audit_capture():
        comptime assert (
            Self.Factory.Input == Self.I
        ), "transport factory input must match its acquired input"
        comptime assert (
            Self.Factory.Operation == Self.Op
        ), "transport factory must return its exact provider operation"
        require_owned_capture[Self.I]()
        require_owned_capture[Self.Op]()
        require_owned_capture[Self.Factory]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()

    @staticmethod
    def prepare(memory: PreparedMemory) raises MemoryError -> Self:
        comptime assert (
            Self.I == NoneType
        ), "a no-input transport factory requires unit input"
        var prepared = Self.Prepared.reserve(memory)
        return prepared^.bind(rebind_var[Self.I](None))

    @staticmethod
    def prepare(
        memory: PreparedMemory, var input: Self.I
    ) raises MemoryError -> Self:
        var prepared = Self.Prepared.reserve(memory)
        return prepared^.bind(input^)

    @staticmethod
    def prepare(
        memory: PreparedMemory, var input: Self.I, var callback: Self.Factory
    ) raises MemoryError -> Self:
        var prepared = Self.Prepared.reserve(memory, callback^)
        return prepared^.bind(input^)

    @staticmethod
    def prepare_with_factory[
        F: TransportFactory
    ](
        memory: PreparedMemory, var callback: F
    ) raises MemoryError -> TransportFuture[
        Self.I, Self.Op, None, Self.on_cancel, Self.on_loss, F
    ]:
        comptime assert (
            Self.I == NoneType
        ), "a no-input transport factory requires unit input"
        var prepared = Self.Prepared.reserve_with_factory(memory, callback^)
        return prepared^.bind(rebind_var[Self.I](None))

    @staticmethod
    def prepare_with_factory[
        F: TransportFactory
    ](
        memory: PreparedMemory, var input: Self.I, var callback: F
    ) raises MemoryError -> TransportFuture[
        Self.I, Self.Op, None, Self.on_cancel, Self.on_loss, F
    ]:
        var prepared = Self.Prepared.reserve_with_factory(memory, callback^)
        return prepared^.bind(input^)

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        return self._state.value().poll(context)

    def cancelled(self) -> Self.E:
        return self._state.value().cancelled()

    def driver_lost(self) -> Self.E:
        return self._state.value().driver_lost()

    def request_interrupt(mut self):
        self._state.value().request_interrupt()

    def settle_driver_loss(mut self) -> Self.E:
        return self._state.value().settle_driver_loss()
