"""R-funded requests polled exclusively by their enclosing Effect driver."""
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from ...memory.storage import (
    PreparedMemory,
    HasMemory,
    MemoryError,
    SharedSlot,
    SharedErasedLease,
    SlotLease,
)
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ..poll import RunContext
from ..wake import _RunWake


@fieldwise_init
struct _Node[R: HasMemory](Movable, UnsafeAuditedCapture):
    var owner: SharedErasedLease
    var poll: def(SharedErasedLease, mut Self.R, mut RunContext) thin -> Bool
    var loss: def(
        SharedErasedLease, mut Self.R, mut RunContext
    ) thin -> NoneType
    var next: Optional[SlotLease[Self]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass


struct _State[R: HasMemory](Movable, UnsafeAuditedCapture):
    var gate: BlockingSpinLock
    var head: Optional[SlotLease[_Node[Self.R]]]
    var tail: Optional[Pointer[_Node[Self.R], MutUnsafeUntrackedOrigin]]
    var closed: Bool
    var wake: Optional[_RunWake]

    def __init__(out self, var wake: Optional[_RunWake]):
        self.gate = BlockingSpinLock()
        self.head = None
        self.tail = None
        self.closed = False
        self.wake = wake^

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __deinit__(deinit self):
        while self.head:
            var node = self.head.take()
            if node.value().next:
                self.head = node.value().next.take()
            _ = node^
        _ = self.wake^


@fieldwise_init
struct GraphLane[R: HasMemory](Movable, UnsafeAuditedCapture):
    var _state: SharedSlot[_State[Self.R]]
    var _memory: PreparedMemory

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @staticmethod
    def prepare(
        memory: PreparedMemory, context: RunContext
    ) raises MemoryError -> Self:
        var wake: Optional[_RunWake] = None
        if context._wake:
            wake = context._wake.value().try_clone()
        var held = memory.try_clone()
        var state = (
            memory.reserve[_State[Self.R]]()
            .initialize(_State[Self.R](wake^))
            .share()
        )
        return Self(state^, held^)

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._state.try_clone(), self._memory.try_clone())

    def _unsafe_submit(
        self,
        var owner: SharedErasedLease,
        poll: def(SharedErasedLease, mut Self.R, mut RunContext) thin -> Bool,
        loss: def(
            SharedErasedLease, mut Self.R, mut RunContext
        ) thin -> NoneType,
    ) raises MemoryError:
        var node = self._unsafe_prepare_node(owner^, poll, loss)
        self._unsafe_submit_prepared(node^)

    def _unsafe_prepare_node(
        self,
        var owner: SharedErasedLease,
        poll: def(SharedErasedLease, mut Self.R, mut RunContext) thin -> Bool,
        loss: def(
            SharedErasedLease, mut Self.R, mut RunContext
        ) thin -> NoneType,
    ) raises MemoryError -> SlotLease[_Node[Self.R]]:
        # A cold binding owns this admitted node until its first await.
        # Only the typed request constructor installs this exact callback pair.
        return self._memory.reserve[_Node[Self.R]]().initialize(
            _Node[Self.R](owner^, poll, loss, None)
        )

    def _unsafe_submit_prepared(
        self, var node: SlotLease[_Node[Self.R]]
    ) raises MemoryError:
        var tail = Pointer[_Node[Self.R], MutUnsafeUntrackedOrigin](
            unsafe_from_address=Int(Pointer(to=node.value()))
        )
        var state = self._state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            if state[].closed:
                raise MemoryError(MemoryError.Closed)
            if state[].tail:
                state[].tail.value()[].next = node^
            else:
                state[].head = node^
            state[].tail = tail
        if self._state.value().wake:
            self._state.value().wake.value().notify()

    def poll(self, mut environment: Self.R, mut context: RunContext):
        var state = self._state._unsafe_mut_pointer()
        var entries: Optional[SlotLease[_Node[Self.R]]] = None
        with BlockingScopedLock(Pointer(to=state[].gate)):
            if state[].head:
                entries = state[].head.take()
            state[].tail = None
        var pending: Optional[SlotLease[_Node[Self.R]]] = None
        var tail: Optional[Pointer[_Node[Self.R], MutUnsafeUntrackedOrigin]] = None
        while entries:
            var node = entries.take()
            if node.value().next:
                entries = node.value().next.take()
            if node.value().poll(node.value().owner, environment, context):
                _ = node^
            else:
                var pointer = Pointer[_Node[Self.R], MutUnsafeUntrackedOrigin](
                    unsafe_from_address=Int(Pointer(to=node.value()))
                )
                if tail:
                    tail.value()[].next = node^
                else:
                    pending = node^
                tail = pointer
        if pending:
            with BlockingScopedLock(Pointer(to=state[].gate)):
                if state[].tail:
                    state[].tail.value()[].next = pending.take()
                else:
                    state[].head = pending.take()
                state[].tail = tail

    def close_and_settle(
        self, mut environment: Self.R, mut context: RunContext
    ):
        var state = self._state._unsafe_mut_pointer()
        var entries: Optional[SlotLease[_Node[Self.R]]] = None
        with BlockingScopedLock(Pointer(to=state[].gate)):
            state[].closed = True
            if state[].head:
                entries = state[].head.take()
            state[].tail = None
        while entries:
            var node = entries.take()
            if node.value().next:
                entries = node.value().next.take()
            node.value().loss(node.value().owner, environment, context)
            _ = node^
