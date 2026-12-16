"""Prepared socket ownership, FIFO gates and distinct operation admission."""
from std.sys import size_of, align_of
from std.utils import Variant
from std.utils.lock import BlockingScopedLock
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.outcome import Outcome
from ..memory.storage import (
    CACHE_LINE_ALIGNMENT,
    MemoryPlan,
    PreparedMemory,
    Partition,
    SlotPool,
    PoolLease,
    Reservation,
    MemoryError,
    _checked_add,
    _checked_mul,
)
from ..memory.buffer import PreparedValues
from ..memory.cleanup import PreparedCleanupConfig
from ..runtime.poll import PendingOperation, RunContext
from ..runtime.cancellation import Cancellation, OwnedCancellationWait
from ..concurrent.semaphore import (
    PreparedSemaphore,
    PositiveWeight,
    PreparedSemaphorePermit,
    PreparedSemaphoreAcquire,
    SemaphoreError,
    _State as _SemaphoreState,
    _WaitRecord as _SemaphoreWaitRecord,
)
from ..http.memory import HttpReadAdmission
from ..cache.index import _prepare_rows, _row_bytes
from .metadata import WebSocketMetadataMemory
from .values import WebSocketLimits
from .errors import WebSocketError
from .transport import WebSocket
from .connection import _Inner
from .close_driver import _Shutdown


@fieldwise_init
struct _GateClosed(ImplicitlyCopyable):
    pass


@fieldwise_init
struct _GateInterrupted(ImplicitlyCopyable):
    pass


struct GateError(Movable, UnsafeAuditedCapture):
    comptime Closed = 1
    comptime Interrupted = 2
    comptime Memory = 3
    var _arm: Variant[MemoryError, _GateClosed, _GateInterrupted]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        *,
        var unsafe_arm: Variant[MemoryError, _GateClosed, _GateInterrupted],
    ):
        self._arm = unsafe_arm^

    @staticmethod
    def closed() -> Self:
        return Self(
            unsafe_arm=Variant[MemoryError, _GateClosed, _GateInterrupted](
                _GateClosed()
            )
        )

    @staticmethod
    def interrupted() -> Self:
        return Self(
            unsafe_arm=Variant[MemoryError, _GateClosed, _GateInterrupted](
                _GateInterrupted()
            )
        )

    @staticmethod
    def memory(var error: MemoryError) -> Self:
        return Self(
            unsafe_arm=Variant[MemoryError, _GateClosed, _GateInterrupted](
                error^
            )
        )

    def kind(self) -> Int:
        if self._arm.isa[MemoryError]():
            return Self.Memory
        if self._arm.isa[_GateClosed]():
            return Self.Closed
        return Self.Interrupted

    def memory_error(self) -> Optional[MemoryError]:
        if self._arm.isa[MemoryError]():
            return self._arm[MemoryError].copy()
        return None

    def into_parts(
        deinit self,
    ) -> Variant[MemoryError, _GateClosed, _GateInterrupted]:
        return self._arm^


def _gate_error(error: SemaphoreError) -> GateError:
    if error.code == SemaphoreError.closed:
        return GateError.closed()
    if (
        error.code == SemaphoreError.interrupted
        or error.code == SemaphoreError.driver_lost
    ):
        return GateError.interrupted()
    if error.memory:
        return GateError.memory(error.memory.value().copy())
    return GateError.memory(MemoryError(MemoryError.UnsupportedRunContract))


struct _GateStateRegion:
    pass


struct _GateWaitersRegion:
    pass


struct _ControlsRegion:
    pass


struct _OwnersRegion:
    pass


struct _MessagesRegion:
    pass


@fieldwise_init
struct SocketGate(Movable, UnsafeAuditedCapture):
    var semaphore: PreparedSemaphore

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @staticmethod
    def storage_bytes(waiters: Int) raises MemoryError -> Int:
        if waiters < 0:
            raise MemoryError(MemoryError.InvalidRange)
        return _checked_add(
            PreparedMemory.storage_bytes(1, size_of[_SemaphoreState]()),
            PreparedMemory.storage_bytes(
                waiters, size_of[_SemaphoreWaitRecord]()
            ),
        )

    @staticmethod
    def prepare(plan: MemoryPlan, waiters: Int) raises MemoryError -> Self:
        _ = Self.storage_bytes(waiters)
        var states = plan.partition(
            Partition[_GateStateRegion](1, size_of[_SemaphoreState]())
        )
        var listeners = plan.partition(
            Partition[_GateWaitersRegion](
                waiters, size_of[_SemaphoreWaitRecord]()
            )
        )
        var semaphore: PreparedSemaphore
        try:
            semaphore = PreparedSemaphore(states._memory, PositiveWeight(1), 1)
        except error:
            if error.memory:
                raise error.memory.value().copy()
            raise MemoryError(MemoryError.UnsupportedRunContract)
        semaphore._waiters = listeners._memory.try_clone()
        return Self(semaphore^)

    def reset(self) raises MemoryError:
        if not self.semaphore._unsafe_state.is_unique():
            raise MemoryError(MemoryError.Busy)
        var state = self.semaphore._unsafe_state._unsafe_mut_pointer()
        with BlockingScopedLock(state[].gate):
            if (
                Bool(state[].head)
                or Bool(state[].tail)
                or state[].available != 1
            ):
                raise MemoryError(MemoryError.Busy)
            state[].closed = False
        _ = self.semaphore

    def close(self):
        _ = self.semaphore.close_now()

    def enter(self, context: RunContext) raises MemoryError -> SocketGateEnter:
        var masked = context.mask_depth > 0
        if not masked and context.interrupted():
            return SocketGateEnter(
                None, None, masked, Optional(GateError.interrupted()), False
            )
        var cancellation: Optional[OwnedCancellationWait] = None
        if not masked:
            if context._external_cancellation:
                cancellation = (
                    context._external_cancellation.value().reserve_wait_owned()
                )
            elif context._cancellation:
                cancellation = (
                    context._cancellation.value().reserve_wait_owned()
                )
        return self._enter(cancellation^, masked)

    def enter(
        self, cancellation: Cancellation, masked: Bool = False
    ) raises MemoryError -> SocketGateEnter:
        if not masked and cancellation.is_requested():
            return SocketGateEnter(
                None, None, masked, Optional(GateError.interrupted()), False
            )
        var observer: Optional[OwnedCancellationWait] = None
        if not masked:
            observer = cancellation.reserve_wait_owned()
        return self._enter(observer^, masked)

    def _enter(
        self, var cancellation: Optional[OwnedCancellationWait], masked: Bool
    ) raises MemoryError -> SocketGateEnter:
        try:
            var acquisition = self.semaphore.acquire(
                PositiveWeight(1), self.semaphore._waiters.value()
            )
            return SocketGateEnter(
                Optional(acquisition^), cancellation^, masked, None, False
            )
        except error:
            if error.code == SemaphoreError.memory_refused and Bool(
                error.memory
            ):
                raise error.memory.value().copy()
            return SocketGateEnter(
                None, cancellation^, masked, Optional(_gate_error(error)), False
            )


@fieldwise_init
struct SocketGateEnter(PendingOperation, UnsafeAuditedCapture):
    comptime A = PreparedSemaphorePermit
    comptime E = GateError
    var acquisition: Optional[PreparedSemaphoreAcquire]
    var cancellation: Optional[OwnedCancellationWait]
    var masked: Bool
    var failure: Optional[GateError]
    var interrupted: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def cancelled(self) -> GateError:
        return GateError.interrupted()

    def driver_lost(self) -> GateError:
        return GateError.interrupted()

    def request_interrupt(mut self):
        if not self.masked:
            self.interrupted = True

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[PreparedSemaphorePermit, GateError]]:
        if self.failure:
            return Outcome[PreparedSemaphorePermit, GateError].failure(
                self.failure.take()
            )
        if not self.acquisition:
            return None
        if not self.masked and (
            self.interrupted
            or (
                Bool(self.cancellation) and self.cancellation.value().is_ready()
            )
        ):
            self.acquisition = None
            return Outcome[PreparedSemaphorePermit, GateError].failure(
                GateError.interrupted()
            )
        if Bool(self.cancellation) and Bool(context._wake):
            try:
                _ = self.cancellation.value().arm_driver(context._wake.value())
                context._wake_armed = True
            except error:
                self.acquisition = None
                return Outcome[PreparedSemaphorePermit, GateError].failure(
                    GateError.memory(error^)
                )
        var depth = context.mask_depth
        context.mask_depth = max(1, depth) if self.masked else 0
        var pending = self.acquisition.value().poll(context)
        context.mask_depth = depth
        if not pending:
            return None
        self.acquisition = None
        var permit: PreparedSemaphorePermit
        try:
            permit = pending.take().take()
        except error:
            return Outcome[PreparedSemaphorePermit, GateError].failure(
                _gate_error(error)
            )
        if (
            not self.masked
            and Bool(self.cancellation)
            and self.cancellation.value().is_ready()
        ):
            _ = permit^
            return Outcome[PreparedSemaphorePermit, GateError].failure(
                GateError.interrupted()
            )
        return Outcome[PreparedSemaphorePermit, GateError].success(permit^)


@fieldwise_init
struct SocketControls(Movable, UnsafeAuditedCapture):
    var sending: SocketGate
    var receiving: SocketGate
    var closing: SocketGate
    var operations: HttpReadAdmission

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass


@fieldwise_init
struct WebSocketMemoryCapacity(ImplicitlyCopyable):
    var connections: Int
    var operations: Int
    var send_waiters: Int
    var receive_waiters: Int
    var close_waiters: Int
    var drain_listeners: Int
    var retained_messages: Int
    var message_bytes: Int

    def validate(self) raises MemoryError:
        if (
            self.connections < 0
            or self.operations <= 0
            or self.send_waiters < 0
            or self.receive_waiters < 0
            or self.close_waiters < 0
            or self.drain_listeners < 0
            or self.retained_messages < 0
            or self.message_bytes < 0
        ):
            raise MemoryError(MemoryError.InvalidRange)


@fieldwise_init
struct WebSocketMemory[S: WebSocket](Movable, UnsafeAuditedCapture):
    var metadata: WebSocketMetadataMemory
    var controls: SlotPool[SocketControls]
    var owners: PreparedMemory
    var recipes: PreparedMemory
    var cleanup: PreparedCleanupConfig[WebSocketError]
    var messages: SlotPool[PreparedValues[UInt8]]
    var message_bytes: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.S]()

    @staticmethod
    def storage_bytes(
        capacity: WebSocketMemoryCapacity,
    ) raises MemoryError -> Int:
        capacity.validate()
        var control = SocketGate.storage_bytes(capacity.send_waiters)
        control = _checked_add(
            control, SocketGate.storage_bytes(capacity.receive_waiters)
        )
        control = _checked_add(
            control, SocketGate.storage_bytes(capacity.close_waiters)
        )
        control = _checked_add(
            control, HttpReadAdmission.storage_bytes(capacity.drain_listeners)
        )
        var total = PreparedMemory.storage_bytes(
            capacity.connections, size_of[SocketControls]()
        )
        total = _checked_add(total, _checked_mul(capacity.connections, control))
        total = _checked_add(
            total,
            PreparedMemory.storage_bytes(
                capacity.connections,
                size_of[_Inner[Self.S]](),
                max(CACHE_LINE_ALIGNMENT, align_of[_Inner[Self.S]]()),
            ),
        )
        return _checked_add(
            total,
            _row_bytes[UInt8](
                capacity.retained_messages, capacity.message_bytes
            ),
        )

    @staticmethod
    def prepare(
        plan: MemoryPlan,
        capacity: WebSocketMemoryCapacity,
        recipes: PreparedMemory,
        cleanup: PreparedCleanupConfig[WebSocketError],
        metadata: WebSocketMetadataMemory,
    ) raises MemoryError -> Self:
        _ = Self.storage_bytes(capacity)
        var rows = plan.partition(
            Partition[_ControlsRegion](
                capacity.connections, size_of[SocketControls]()
            )
        )

        def initialize(
            index: Int,
        ) raises MemoryError {plan, capacity} -> SocketControls:
            return SocketControls(
                SocketGate.prepare(plan, capacity.send_waiters),
                SocketGate.prepare(plan, capacity.receive_waiters),
                SocketGate.prepare(plan, capacity.close_waiters),
                HttpReadAdmission.prepare(
                    plan, capacity.operations, capacity.drain_listeners
                ),
            )

        var controls = rows^.prepare_pool[SocketControls](initialize)
        var owners = plan.partition(
            Partition[_OwnersRegion](
                capacity.connections,
                size_of[_Inner[Self.S]](),
                max(CACHE_LINE_ALIGNMENT, align_of[_Inner[Self.S]]()),
            )
        )
        var messages = _prepare_rows[UInt8, _MessagesRegion](
            plan, capacity.retained_messages, capacity.message_bytes
        )
        return Self(
            metadata.try_clone(),
            controls^,
            owners^._seal_backing(),
            recipes.try_clone(),
            cleanup.try_clone(),
            messages^,
            capacity.message_bytes,
        )

    def transport_frames(self) raises MemoryError -> PreparedMemory:
        return self.recipes.try_clone()

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.metadata.try_clone(),
            self.controls.try_clone(),
            self.owners.try_clone(),
            self.recipes.try_clone(),
            self.cleanup.try_clone(),
            self.messages.try_clone(),
            self.message_bytes,
        )

    def reserve(
        self, limits: WebSocketLimits
    ) raises MemoryError -> SocketReservation[Self.S]:
        if limits.max_message_bytes <= 0 or limits.receive_buffer_bytes <= 0:
            raise MemoryError(MemoryError.InvalidRange)
        if limits.max_message_bytes > self.message_bytes:
            raise MemoryError(
                MemoryError.ValueTooLarge,
                limits.max_message_bytes,
                self.message_bytes,
            )
        var frame = self.owners.reserve[_Inner[Self.S]]()
        var controls = self.controls.try_checkout()
        controls.value().sending.reset()
        controls.value().receiving.reset()
        controls.value().closing.reset()
        controls.value().operations.reset_idle()
        var draining = controls.value().operations.admit_drain()
        var metadata = self.metadata.try_clone()
        var recipes = self.recipes.try_clone()
        var cleanup = self.cleanup.try_clone()
        var messages = self.messages.try_clone()
        var shutdown = _Shutdown[Self.S].prepare(recipes, draining^)
        return SocketReservation[Self.S](
            metadata^,
            frame^,
            controls^,
            shutdown^,
            recipes^,
            cleanup^,
            messages^,
        )


@fieldwise_init
struct SocketReservation[S: WebSocket](Movable, UnsafeAuditedCapture):
    var metadata: WebSocketMetadataMemory
    var frame: Reservation[_Inner[Self.S]]
    var controls: PoolLease[SocketControls]
    var shutdown: _Shutdown[Self.S]
    var recipes: PreparedMemory
    var cleanup: PreparedCleanupConfig[WebSocketError]
    var messages: SlotPool[PreparedValues[UInt8]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.S]()

    def unpack(
        deinit self,
    ) -> Tuple[
        WebSocketMetadataMemory,
        Reservation[_Inner[Self.S]],
        PoolLease[SocketControls],
        _Shutdown[Self.S],
        PreparedMemory,
        PreparedCleanupConfig[WebSocketError],
        SlotPool[PreparedValues[UInt8]],
    ]:
        return (
            self.metadata^,
            self.frame^,
            self.controls^,
            self.shutdown^,
            self.recipes^,
            self.cleanup^,
            self.messages^,
        )
