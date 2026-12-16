"""Cold WebSocket acquisition and scoped connection ownership."""
from std.builtin.rebind import rebind_var
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.computation import Effect, EffectConstruction, HasMemory, Exit
from ..core.outcome import (
    Outcome,
    FailureReason,
    PrimaryOutcome,
    Defect,
    LibraryDefect,
)
from ..memory.storage import PreparedMemory, MemoryError, SharedSlot
from ..memory.cleanup import PreparedCleanupConfig, PreparedCleanupReservation
from ..runtime.poll import PendingOperation, RunContext
from ..scope.owner import ResourceValue
from ..scope.execution import PreparedScopedExecution
from ..scope.resource import ResourceBinding
from ..http.construction import _send_context
from .transport import (
    WebSocket,
    HasWebSocketTransport,
    check_websocket_transport,
)
from .owner import OwnedWebSocket
from .metadata import WebSocketProtocols, WebSocketProtocolError
from .values import WebSocketConnectOptions, WebSocketLimits
from .errors import WebSocketError, WebSocketOperation
from .memory import WebSocketMemory, SocketReservation
from .connection import WebSocketConnection


@fieldwise_init
struct WebSocketResources[
    E: Movable & Deinitable, R: HasMemory & Deinitable, S: WebSocket
](Movable, UnsafeAuditedCapture):
    """Caller-selected construction, cleanup, transport and scoped authorities.
    """

    var storage: EffectConstruction[Self.E, Self.R]
    var cleanup: PreparedCleanupConfig[Self.E]
    var memory: WebSocketMemory[Self.S]
    var execution: PreparedScopedExecution[Self.E]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()
        require_owned_capture[Self.S]()

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.storage.try_clone(),
            self.cleanup.try_clone(),
            self.memory.try_clone(),
            self.execution.try_clone(),
        )


@fieldwise_init
struct _ConnectCapture[
    E: Movable & Deinitable, Mapper: def(var WebSocketError) -> E
](Movable, UnsafeAuditedCapture):
    var options: WebSocketConnectOptions
    var mapper: SharedSlot[Self.Mapper]
    var frames: PreparedMemory

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()
        require_owned_capture[Self.Mapper]()


@fieldwise_init
struct _ConnectOperation[
    S: WebSocket,
    Domain: Movable & Deinitable,
    Connect: PendingOperation,
    Mapper: def(var WebSocketError) -> Domain,
](PendingOperation, UnsafeAuditedCapture):
    comptime A = OwnedWebSocket[Self.S]
    comptime E = FailureReason[Self.Domain]
    var mapper: Optional[SharedSlot[Self.Mapper]]
    var protocols: Optional[WebSocketProtocols]
    var operation: Optional[Self.Connect]
    var initial: Optional[Outcome[Self.A, Self.E]]
    var done: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        comptime assert (
            Self.Connect.A == Self.A
        ), "connect must produce its exact preowned socket"
        comptime assert (
            Self.Connect.E == Defect
        ), "connect must retain its native defect channel"
        require_owned_capture[Self.S]()
        require_owned_capture[Self.Domain]()
        require_owned_capture[Self.Connect]()
        require_owned_capture[Self.Mapper]()

    def _map(
        mut self, var native: Outcome[Self.A, Defect]
    ) -> Outcome[Self.A, Self.E]:
        try:
            var socket = native^.take()
            return Outcome[Self.A, Self.E].success(
                socket^.negotiate(self.protocols.take())
            )
        except defect:
            return Outcome[Self.A, Self.E].failure(
                Self.E.expected(
                    self.mapper.value().value()(
                        WebSocketError.transport(
                            WebSocketOperation.Connect, defect^
                        )
                    )
                )
            )

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        if self.done:
            return None
        if self.initial:
            self.done = True
            return self.initial.take()
        var ready = self.operation.value().poll(context)
        if not ready:
            return None
        self.done = True
        return self._map(rebind_var[Outcome[Self.A, Defect]](ready.take()))

    def request_interrupt(mut self):
        if self.operation and not self.done:
            self.operation.value().request_interrupt()

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))

    def settle_driver_loss_outcome(mut self) -> Outcome[Self.A, Self.E]:
        if self.initial:
            self.done = True
            return self.initial.take()
        if self.operation and not self.done:
            self.operation.value().request_interrupt()
            var native = self.operation.value().settle_driver_loss_outcome()
            self.done = True
            return self._map(rebind_var[Outcome[Self.A, Defect]](native^))
        return Outcome[Self.A, Self.E].failure(self.driver_lost())

    def settle_driver_loss(mut self) -> Self.E:
        var outcome = self.settle_driver_loss_outcome()
        try:
            _ = outcome^.take()
        except reason:
            return reason^
        return self.driver_lost()

    def __deinit__(deinit self):
        if not self.done and self.operation:
            _ = self.settle_driver_loss()


def _connect_factory[
    E: Movable & Deinitable,
    R: HasMemory & HasWebSocketTransport,
    Mapper: def(var WebSocketError) -> E,
](
    capture: _ConnectCapture[E, Mapper], mut env: R, context: RunContext
) raises MemoryError -> _ConnectOperation[
    R.Transport.Socket, E, R.Transport.Connect, Mapper
]:
    check_websocket_transport[R.Transport]()
    comptime Op = _ConnectOperation[
        R.Transport.Socket, E, R.Transport.Connect, Mapper
    ]
    if context.interrupted():
        return Op(
            None,
            None,
            None,
            Exit[OwnedWebSocket[R.Transport.Socket], E].failure(
                FailureReason[E].interrupted()
            ),
            False,
        )
    var mapper = capture.mapper.try_clone()
    var native_context = _send_context(context, capture.frames)
    var protocols: Optional[WebSocketProtocols] = None
    try:
        # Rust's connection future reports retained option/protocol/frame
        # refusal as WebSocketError.Memory through the user's mapping.
        var options = capture.options.try_clone()
        protocols = options.subprotocols.try_clone()
        var frames = capture.frames.try_clone()
        var native = env.websocket_transport().connect(
            options^, native_context, frames
        )
        return Op(mapper^, protocols^, native^, None, False)
    except error:
        var failure = FailureReason[E].expected(
            mapper.value()(WebSocketError.memory(error^))
        )
        return Op(
            mapper^,
            protocols^,
            None,
            Exit[OwnedWebSocket[R.Transport.Socket], E].failure(failure^),
            False,
        )


def connect[
    E: Movable & Deinitable,
    R: HasMemory & HasWebSocketTransport,
    Mapper: def(var WebSocketError) -> E,
](
    construction: EffectConstruction[E, R],
    var options: WebSocketConnectOptions,
    var map_error: Mapper,
) -> Effect[OwnedWebSocket[R.Transport.Socket], E, R]:
    """Connect lazily and retain negotiation until scoped ownership validates it.
    """
    comptime Result = Effect[OwnedWebSocket[R.Transport.Socket], E, R]
    comptime Capture = _ConnectCapture[E, Mapper]
    comptime Op = _ConnectOperation[
        R.Transport.Socket, E, R.Transport.Connect, Mapper
    ]
    try:
        var memory = construction.memory().try_clone()
        var mapper = memory.reserve[Mapper]().initialize(map_error^).share()
        var capture = Capture(options^, mapper^, memory.try_clone())
        return Result.pending_reason_with_storage[
            Capture, Op, _connect_factory[E, R, Mapper]
        ](construction, capture^)
    except error:
        return Result.construction_refused(construction, error^)


@fieldwise_init
struct _Mapper[E: Movable & Deinitable, Mapper: def(var WebSocketError) -> E](
    Movable, UnsafeAuditedCapture, def(var WebSocketError) -> E
):
    var owner: SharedSlot[Self.Mapper]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Mapper]()

    def __call__(self, var error: WebSocketError) -> Self.E:
        return self.owner.value()(error^)


def _identity(var error: WebSocketError) -> WebSocketError:
    return error^


from .lifecycle import WebSocketRelease


@fieldwise_init
struct _OwnPlan[S: WebSocket](Movable, UnsafeAuditedCapture):
    var memory: WebSocketMemory[Self.S]
    var limits: WebSocketLimits

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.S]()


@fieldwise_init
struct _Adoption[S: WebSocket](Movable, UnsafeAuditedCapture):
    var reservation: SocketReservation[Self.S]
    var limits: WebSocketLimits

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.S]()

    def take_parts(
        deinit self,
    ) -> Tuple[SocketReservation[Self.S], WebSocketLimits]:
        return self.reservation^, self.limits


def _reserve_socket[
    S: WebSocket, R: HasMemory
](capture: _OwnPlan[S], mut env: R) raises MemoryError -> _Adoption[S]:
    return _Adoption[S](capture.memory.reserve(capture.limits), capture.limits)


def _adopt[
    S: WebSocket
](
    var admitted: _Adoption[S], var socket: OwnedWebSocket[S]
) -> WebSocketConnection[S]:
    var reservation, limits = admitted^.take_parts()
    return WebSocketConnection[S].new(socket^, limits, reservation^)


def own_socket[
    S: WebSocket, E: Movable & Deinitable, R: HasMemory & Deinitable
](
    construction: EffectConstruction[E, R],
    memory: WebSocketMemory[S],
    var acquire: Effect[OwnedWebSocket[S], E, R],
    limits: WebSocketLimits,
) -> Effect[WebSocketConnection[S], E, R]:
    """Admit the connection before acquisition and bind raw success infallibly.
    """
    try:
        var capture = _OwnPlan[S](memory.try_clone(), limits)
        return acquire^.adopt_acquired_with_storage[
            _OwnPlan[S],
            WebSocketConnection[S],
            _Adoption[S],
            _reserve_socket[S, R],
            _adopt[S],
        ](construction, capture^)
    except error:
        return Effect[WebSocketConnection[S], E, R].construction_refused(
            construction, error^
        )


@fieldwise_init
struct _CloseBuffer[
    E: Movable & Deinitable, Mapper: def(var WebSocketError) -> E
](Movable, UnsafeAuditedCapture):
    var gate: BlockingSpinLock
    var reservation: Optional[PreparedCleanupReservation[Self.E]]
    var mapper: Optional[SharedSlot[Self.Mapper]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()
        require_owned_capture[Self.Mapper]()


def _release[
    S: WebSocket, E: Movable & Deinitable, Mapper: def(var WebSocketError) -> E
](
    capture: SharedSlot[_CloseBuffer[E, Mapper]],
    var connection: WebSocketConnection[S],
    primary: PrimaryOutcome[E],
) raises FailureReason[E] -> WebSocketRelease[S, E, _Mapper[E, Mapper]]:
    var reservation: Optional[PreparedCleanupReservation[E]] = None
    var mapper: Optional[SharedSlot[Mapper]] = None
    var state = capture._unsafe_mut_pointer()
    with BlockingScopedLock(state[].gate):
        if state[].reservation:
            reservation = state[].reservation.take()
        if state[].mapper:
            mapper = state[].mapper.take()
    if not reservation or not mapper:
        raise FailureReason[E].defected(
            Defect.library(LibraryDefect.ResourceReleasedTwice)
        )
    return connection^.release[E, _Mapper[E, Mapper]](
        reservation.take(), _Mapper[E, Mapper](mapper.take())
    )


@fieldwise_init
struct _ReserveClose[E: Movable & Deinitable, R: HasMemory](
    Movable, UnsafeAuditedCapture
):
    var cleanup: PreparedCleanupConfig[Self.E]
    var construction: EffectConstruction[Self.E, Self.R]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()


def _reserve_close[
    E: Movable & Deinitable, R: HasMemory
](capture: _ReserveClose[E, R], mut env: R) -> Outcome[
    PreparedCleanupReservation[E], E
]:
    try:
        return Outcome[PreparedCleanupReservation[E], E].success(
            capture.cleanup.reserve_failures(capture.construction.memory())
        )
    except error:
        return Outcome[PreparedCleanupReservation[E], E].failure(
            capture.construction.capacity_error(error)
        )


@fieldwise_init
struct _Callbacks[
    S: WebSocket,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    Mapper: def(var WebSocketError) -> E,
    Use: def(var ResourceValue[WebSocketConnection[S]]) -> Effect[A, E, R],
](Movable, UnsafeAuditedCapture):
    var mapper: SharedSlot[Self.Mapper]
    var use: Self.Use
    var construction: EffectConstruction[Self.E, Self.R]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.S]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.Mapper]()
        require_owned_capture[Self.Use]()


@fieldwise_init
struct _UsePlan[
    S: WebSocket,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    Mapper: def(var WebSocketError) -> E,
    Use: def(var ResourceValue[WebSocketConnection[S]]) -> Effect[A, E, R],
](Movable, UnsafeAuditedCapture):
    var acquire: Effect[WebSocketConnection[Self.S], Self.E, Self.R]
    var callbacks: SharedSlot[
        _Callbacks[Self.S, Self.A, Self.E, Self.R, Self.Mapper, Self.Use]
    ]
    var construction: EffectConstruction[Self.E, Self.R]
    var execution: PreparedScopedExecution[Self.E]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.S]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.Mapper]()
        require_owned_capture[Self.Use]()


def _check[
    S: WebSocket
](connection: WebSocketConnection[S]) -> Outcome[
    NoneType, WebSocketProtocolError
]:
    return connection.check_protocol()


def _use[
    S: WebSocket,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    Mapper: def(var WebSocketError) -> E,
    Use: def(var ResourceValue[WebSocketConnection[S]]) -> Effect[A, E, R],
](
    capture: SharedSlot[_Callbacks[S, A, E, R, Mapper, Use]],
    var connection: ResourceValue[WebSocketConnection[S]],
    mut env: R,
) -> Effect[A, E, R]:
    comptime Result = Effect[A, E, R]
    var validation = connection.with_value(_check[S])
    if not validation:
        return Result.from_exit_once_with_storage(
            capture.value().construction,
            Exit[A, E].failure(
                FailureReason[E].defected(
                    Defect.library(LibraryDefect.ResourceReleasedTwice)
                )
            ),
        )
    var checked = validation.take()
    try:
        _ = checked^.take()
    except error:
        var failure = capture.value().mapper.value()(
            WebSocketError.invalid_protocol(error^)
        )
        return Result.from_exit_once_with_storage(
            capture.value().construction,
            Exit[A, E].failure(FailureReason[E].expected(failure^)),
        )
    return capture.value().use(connection^)


def _bind_use[
    S: WebSocket,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    Mapper: def(var WebSocketError) -> E,
    Use: def(var ResourceValue[WebSocketConnection[S]]) -> Effect[A, E, R],
](
    plan: SharedSlot[_UsePlan[S, A, E, R, Mapper, Use]],
    var reservation: PreparedCleanupReservation[E],
    mut env: R,
) -> Effect[A, E, R]:
    comptime Release = WebSocketRelease[S, E, _Mapper[E, Mapper]]
    comptime Binding = ResourceBinding[
        SharedSlot[_CloseBuffer[E, Mapper]],
        WebSocketConnection[S],
        E,
        R,
        Release,
        _release[S, E, Mapper],
    ]
    comptime Callbacks = SharedSlot[_Callbacks[S, A, E, R, Mapper, Use]]
    try:
        var memory = plan.value().construction.memory().try_clone()
        # Both the complete close ledger and its mapper alias precede the
        # acquisition body; release only transfers these admitted owners.
        var close = (
            memory.reserve[_CloseBuffer[E, Mapper]]()
            .initialize(
                _CloseBuffer[E, Mapper](
                    BlockingSpinLock(),
                    reservation^,
                    plan.value().callbacks.value().mapper.try_clone(),
                )
            )
            .share()
        )
        var binding = Binding.new(
            plan.value().acquire.try_clone_shared(), close^, memory
        )
        return binding.use_with_storage[
            Callbacks, A, _use[S, A, E, R, Mapper, Use]
        ](
            plan.value().construction,
            plan.value().callbacks.try_clone(),
            plan.value().execution,
        )
    except error:
        return Effect[A, E, R].construction_refused(
            plan.value().construction, error^
        )


def with_socket_map_error[
    S: WebSocket,
    //,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    Mapper: def(var WebSocketError) -> E,
    Use: def(var ResourceValue[WebSocketConnection[S]]) -> Effect[A, E, R],
](
    resources: WebSocketResources[E, R, S],
    limits: WebSocketLimits,
    var acquire: Effect[OwnedWebSocket[S], E, R],
    var map_error: Mapper,
    var use_connection: Use,
) -> Effect[A, E, R]:
    """Own first, validate negotiation under scope ownership, then invoke use.
    """
    comptime Result = Effect[A, E, R]
    comptime Callbacks = _Callbacks[S, A, E, R, Mapper, Use]
    comptime Plan = _UsePlan[S, A, E, R, Mapper, Use]
    try:
        var memory = resources.storage.memory().try_clone()
        var mapper = memory.reserve[Mapper]().initialize(map_error^).share()
        var callbacks = (
            memory.reserve[Callbacks]()
            .initialize(
                Callbacks(
                    mapper^, use_connection^, resources.storage.try_clone()
                )
            )
            .share()
        )
        var owned = own_socket[S, E, R](
            resources.storage, resources.memory, acquire^, limits
        )
        var shared = owned._try_clone_preserving_refusal(memory)
        var plan = (
            memory.reserve[Plan]()
            .initialize(
                Plan(
                    shared^,
                    callbacks^,
                    resources.storage.try_clone(),
                    resources.execution.try_clone(),
                )
            )
            .share()
        )
        var close = Effect[
            PreparedCleanupReservation[E], E, R
        ]._leaf_with_storage[_ReserveClose[E, R], _reserve_close[E, R]](
            resources.storage,
            _ReserveClose[E, R](
                resources.cleanup.try_clone(), resources.storage.try_clone()
            ),
        )
        return close^.flat_map_with_storage[
            SharedSlot[Plan], A, _bind_use[S, A, E, R, Mapper, Use]
        ](resources.storage, plan^)
    except error:
        return Result.construction_refused(resources.storage, error^)


def with_socket[
    S: WebSocket,
    //,
    A: Movable & Deinitable,
    R: HasMemory & Deinitable,
    Use: def(var ResourceValue[WebSocketConnection[S]]) -> Effect[
        A, WebSocketError, R
    ],
](
    construction: EffectConstruction[WebSocketError, R],
    cleanup: PreparedCleanupConfig[WebSocketError],
    memory: WebSocketMemory[S],
    execution: PreparedScopedExecution[WebSocketError],
    limits: WebSocketLimits,
    var acquire: Effect[OwnedWebSocket[S], WebSocketError, R],
    var use_connection: Use,
) -> Effect[A, WebSocketError, R]:
    try:
        var resources = WebSocketResources[WebSocketError, R, S](
            construction.try_clone(),
            cleanup.try_clone(),
            memory.try_clone(),
            execution.try_clone(),
        )
        return with_socket_map_error[
            A, WebSocketError, R, type_of(_identity), Use
        ](resources, limits, acquire^, _identity, use_connection^)
    except error:
        return Effect[A, WebSocketError, R].construction_refused(
            construction, error^
        )


def with_connection_map_error[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & HasWebSocketTransport & Deinitable,
    Mapper: def(var WebSocketError) -> E,
    Use: def(
        var ResourceValue[WebSocketConnection[R.Transport.Socket]]
    ) -> Effect[A, E, R],
](
    construction: EffectConstruction[E, R],
    cleanup: PreparedCleanupConfig[E],
    memory: WebSocketMemory[R.Transport.Socket],
    execution: PreparedScopedExecution[E],
    var options: WebSocketConnectOptions,
    var map_error: Mapper,
    var use_connection: Use,
) -> Effect[A, E, R]:
    comptime Result = Effect[A, E, R]
    try:
        var frames = construction.memory().try_clone()
        var mapper = frames.reserve[Mapper]().initialize(map_error^).share()
        var limits = options.limits
        var acquire = connect[E, R, _Mapper[E, Mapper]](
            construction, options^, _Mapper[E, Mapper](mapper.try_clone())
        )
        var resources = WebSocketResources[E, R, R.Transport.Socket](
            construction.try_clone(),
            cleanup.try_clone(),
            memory.try_clone(),
            execution.try_clone(),
        )
        return with_socket_map_error[A, E, R, _Mapper[E, Mapper], Use](
            resources,
            limits,
            acquire^,
            _Mapper[E, Mapper](mapper^),
            use_connection^,
        )
    except error:
        return Result.construction_refused(construction, error^)


def with_connection[
    A: Movable & Deinitable,
    R: HasMemory & HasWebSocketTransport & Deinitable,
    Use: def(
        var ResourceValue[WebSocketConnection[R.Transport.Socket]]
    ) -> Effect[A, WebSocketError, R],
](
    construction: EffectConstruction[WebSocketError, R],
    cleanup: PreparedCleanupConfig[WebSocketError],
    memory: WebSocketMemory[R.Transport.Socket],
    execution: PreparedScopedExecution[WebSocketError],
    var options: WebSocketConnectOptions,
    var use_connection: Use,
) -> Effect[A, WebSocketError, R]:
    return with_connection_map_error[
        A, WebSocketError, R, type_of(_identity), Use
    ](
        construction,
        cleanup,
        memory,
        execution,
        options^,
        _identity,
        use_connection^,
    )
