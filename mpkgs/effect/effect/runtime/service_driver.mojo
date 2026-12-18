"""Preadmitted native join for a service's host lifecycle authority.

Effect wake/control ownership uses the selected R storage. Compiler coroutine
frames and the standard AsyncRT chain retain their upstream allocator
boundary; this adapter does not replace or route those native allocations.
"""

from std.atomic import Atomic, Ordering
from std.runtime._asyncrt import (
    _AsyncContext,
    _Chain,
    _init_asyncrt_chain,
    _del_asyncrt_chain,
    _async_complete,
    _async_wait,
    _async_execute,
)
from std.builtin._coroutine import (
    AnyCoroutine,
    _coro_destroy_fn,
    _suspend_async,
)
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..memory.storage import PreparedMemory, MemoryError, SharedSlot
from ..runtime.poll import RunContext
from ..runtime.wake import _RunWake, _schedule_resume


struct _DrainState[S: Movable & Deinitable](Movable):
    var state: SharedSlot[Self.S]
    var start: _RunWake
    var context: RunContext
    var progress: _RunWake
    var result: NoneType
    var chain: _Chain
    var chain_initialized: Bool
    var native_done: Atomic[Int64]
    var callback_owner: Optional[SharedSlot[Self]]
    var wake_gate: BlockingSpinLock
    var on_complete: Optional[_RunWake]

    def __init__(
        out self,
        var state: SharedSlot[Self.S],
        var start: _RunWake,
        var context: RunContext,
        var progress: _RunWake,
    ):
        self.state = state^
        self.start = start^
        self.context = context^
        self.progress = progress^
        self.result = None
        self.chain = _Chain()
        self.chain_initialized = False
        self.native_done = Atomic[Int64](0)
        self.callback_owner = None
        self.wake_gate = BlockingSpinLock()
        self.on_complete = None

    def __deinit__(deinit self):
        if self.chain_initialized:
            _del_asyncrt_chain(Pointer(to=self.chain))


def _complete_drain[S: Movable & Deinitable](payload: _Chain):
    var pointer = payload.storage.value().unsafe_bitcast[_DrainState[S]]()
    # Retain callback_owner across completion publication and wake delivery so
    # pointer[].chain is always marked available before _DrainState can drop.
    var owner: Optional[SharedSlot[_DrainState[S]]] = None
    if pointer[].callback_owner:
        owner = pointer[].callback_owner.take()
    var listener: Optional[_RunWake] = None
    with BlockingScopedLock(pointer[].wake_gate):
        pointer[].native_done.store[ordering=Ordering.release](1)
        if pointer[].on_complete:
            listener = pointer[].on_complete.take()
    _async_complete(Pointer(to=pointer[].chain))
    if case .some(ref wake) = listener:
        wake.notify()
    _ = owner^


__async def _drain_services[
    S: Movable & Deinitable,
    poll: def(SharedSlot[S], mut RunContext) thin -> Bool,
](payload: Pointer[_DrainState[S], MutUnsafeUntrackedOrigin]) -> NoneType:
    # The service owner keeps the lifecycle callback target alive through wait.
    _ = __await payload[].start
    while True:
        payload[].context._wake_armed = False
        if poll(payload[].state, payload[].context):
            break
        if payload[].context._wake_armed:
            payload[].context._wake_armed = False
            _ = __await payload[].context._wake.value()
        else:
            _suspend_async(_schedule_resume)
    return None


struct _ServiceDriver[
    S: Movable & Deinitable,
    poll: def(SharedSlot[S], mut RunContext) thin -> Bool,
](Movable, UnsafeAuditedCapture):
    var payload: Optional[SharedSlot[_DrainState[Self.S]]]
    var handle: Optional[AnyCoroutine]
    var _started: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        # Worker owns metadata only; the enclosing service joins before its
        # constructor-paired lifecycle target can be destroyed.
        require_owned_capture[Self.S]()

    @staticmethod
    def prepare(
        memory: PreparedMemory, var state: SharedSlot[Self.S]
    ) raises MemoryError -> Self:
        var start = _RunWake.prepare(memory)
        var context = RunContext()
        context._wake = _RunWake.prepare(memory)
        # The worker may temporarily lend context._wake to nested cleanup.
        # External notifications retain a separate immutable owning alias.
        var progress = context._wake.value().try_clone()
        var payload = (
            memory.reserve[_DrainState[Self.S]]()
            .initialize(
                _DrainState[Self.S](state^, start^, context^, progress^)
            )
            .share()
        )
        var callback_owner = payload.try_clone()
        var pointer = payload._unsafe_mut_pointer()
        _init_asyncrt_chain(Pointer(to=pointer[].chain))
        pointer[].chain_initialized = True
        pointer[].callback_owner = callback_owner^
        var future = _drain_services[Self.S, Self.poll](pointer)
        var callback = future._get_ctx[_AsyncContext]()
        callback[].callback = _complete_drain[Self.S]
        callback[].chain.storage = pointer.unsafe_bitcast[Int]()
        future._set_result_slot(Pointer(to=pointer[].result))
        return Self(payload^, future^._take_handle())

    def __init__(
        out self,
        var payload: SharedSlot[_DrainState[Self.S]],
        handle: AnyCoroutine,
    ):
        self.payload = payload^
        self.handle = handle
        self._started = False

    def start(mut self):
        """Activate the prepared worker without waiting for its completion."""
        if not self.handle or self._started:
            return
        self._started = True
        self.payload.value().value().start.notify()
        _async_execute[NoneType](self.handle.value(), -1)

    def notify(mut self):
        """Notify the worker without reading its concurrently lent context."""
        if self.payload:
            self.payload.value().value().progress.notify()

    def ready(self) -> Bool:
        """Observe body/control retirement; the native chain handoff may remain.
        """
        if not self.payload:
            return True
        if (
            self.payload.value()
            .value()
            .native_done.load[ordering=Ordering.acquire]()
            == 0
        ):
            return False
        return self.payload.value().is_unique()

    def register_waiter(mut self, mut context: RunContext):
        """Arm the caller's native wake so awaiting drivers suspend instead of spinning.
        """
        if not self.payload or not context._wake:
            context._wake_armed = False
            return
        var pointer = self.payload.value()._unsafe_mut_pointer()
        var armed = False
        with BlockingScopedLock(pointer[].wake_gate):
            if pointer[].native_done.load[ordering=Ordering.acquire]() == 0:
                try:
                    context._arm_wake(pointer[].on_complete)
                    armed = True
                except:
                    armed = False
        if not armed:
            context._wake_armed = False

    def discard_if_cold(mut self) -> Bool:
        """Retire a never-dispatched coroutine without activating or waiting."""
        if self._started:
            return False
        if self.handle:
            var state_owner = self.payload.take()
            var pointer = state_owner._unsafe_mut_pointer()
            var owner: Optional[SharedSlot[_DrainState[Self.S]]] = None
            if pointer[].callback_owner:
                owner = pointer[].callback_owner.take()
            # As in native_future's prepared abort, release the unused chain.
            _async_complete(Pointer(to=pointer[].chain))
            _coro_destroy_fn(self.handle.take())
            _ = owner^
            _ = state_owner^
        self.payload = None
        return True

    def _close(mut self):
        if self.handle:
            self.start()
            # Keep state_owner live across _async_wait and _coro_destroy_fn;
            # assigning self.payload = None otherwise lets ASAP destruction
            # drop _DrainState (and its _Chain) before _async_wait runs.
            var state_owner = self.payload.take()
            var pointer = state_owner._unsafe_mut_pointer()
            _async_wait(Pointer(to=pointer[].chain))
            _coro_destroy_fn(self.handle.take())
            _ = state_owner^
        self.payload = None

    def finish(deinit self):
        self._close()

    def __deinit__(deinit self):
        self._close()
