"""MAX queue completion notification with separately joined native custody.

Effect polling observes the prepared worker's native completion receipt. The
worker joins queue custody before acknowledging retirement; callback data-ready
publication alone never permits state release. Reported native errors remain
distinct from hardware-fault qualification evidence.
"""
from max.gpu.host import DeviceContext, DeviceEvent
from std.atomic import Atomic, Ordering
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...core.outcome import Outcome
from ...memory.storage import PreparedMemory, MemoryError, SharedSlot
from ..poll import RunContext
from ..service_driver import _ServiceDriver
from .provider import GPUError


struct _CompletionState(Movable, UnsafeAuditedCapture):
    var gpu: DeviceContext[]
    var event: DeviceEvent
    var completed: Atomic[Int64]
    var failure: Atomic[Int64]
    var submitted: Bool
    var recorded: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        # These exact MAX handles own upstream refcounted contexts/events. The
        # remaining fields are inline synchronization metadata, with no R borrow.
        require_owned_capture[Atomic[Int64]]()
        require_owned_capture[Bool]()

    def __init__(out self, gpu: DeviceContext[], event: DeviceEvent):
        self.gpu = gpu
        self.event = event
        self.completed = Atomic[Int64](0)
        self.failure = Atomic[Int64](0)
        self.submitted = False
        self.recorded = False


def _retire_once(
    state: SharedSlot[_CompletionState], mut context: RunContext
) -> Bool:
    var pointer = state._unsafe_mut_pointer()
    if not pointer[].submitted:
        return True
    # Queue retirement belongs to this dispatched native worker, never to an
    # ordinary Effect poll. Synchronize the recorded GPU frontier event (or
    # context fallback) directly on this worker without cross-API CPU streams
    # that abort on Metal backends.
    try:
        if pointer[].recorded:
            pointer[].event.synchronize()
        else:
            pointer[].gpu.synchronize()
    except:
        pointer[].failure.store(1)
    pointer[].completed.store[ordering=Ordering.release](1)
    return True


struct _GPUCompletion(Movable, UnsafeAuditedCapture):
    comptime Driver = _ServiceDriver[_CompletionState, _retire_once]
    var _state: SharedSlot[_CompletionState]
    var _driver: Optional[Self.Driver]
    var _joined: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[SharedSlot[_CompletionState]]()
        require_owned_capture[Self.Driver]()

    def __init__(
        out self,
        *,
        var unsafe_state: SharedSlot[_CompletionState],
        var unsafe_driver: Self.Driver,
    ):
        """Unsafe: transfer this exact state and its constructor-paired worker.
        """
        self._state = unsafe_state^
        self._driver = unsafe_driver^
        self._joined = False

    @staticmethod
    def prepare(
        memory: PreparedMemory, context: DeviceContext[]
    ) raises MemoryError -> Outcome[Self, GPUError]:
        """Admit all Effect control custody before the business enqueue starts.
        """
        var slot = memory.reserve[_CompletionState]()
        var event: DeviceEvent
        try:
            event = context.create_event()
        except:
            return Outcome[Self, GPUError].failure(
                GPUError(GPUError.completion_setup)
            )
        var state = slot^.initialize(_CompletionState(context, event)).share()
        var driver = Self.Driver.prepare(memory, state.try_clone())
        return Outcome[Self, GPUError].success(
            Self(unsafe_state=state^, unsafe_driver=driver^)
        )

    def after_submit(mut self):
        var pointer = self._state._unsafe_mut_pointer()
        if pointer[].submitted:
            return
        pointer[].submitted = True
        try:
            pointer[].gpu.stream().record_event(pointer[].event)
            pointer[].recorded = True
        except:
            pointer[].failure.store(1)
        _ = self._state
        # Success and failure both retire through the same preadmitted worker.
        self._driver.value().start()

    def register_waiter(mut self, mut context: RunContext):
        if self._joined or not self._driver:
            context._wake_armed = False
            return
        self._driver.value().register_waiter(context)

    def ready(self) -> Bool:
        if self._joined:
            return True
        return self._driver.value().ready()

    def failed(self) -> Bool:
        var result = (
            self._state.value().failure.load[ordering=Ordering.acquire]() != 0
        )
        _ = self._state
        return result

    def join(mut self):
        """Join the native receipt before state release.

        Explicit driver loss may wait for accepted work. Normal completion has
        already retired that work and only joins the final native handoff.
        """
        if self._joined:
            return
        if self._driver:
            if self._driver.value().discard_if_cold():
                self._driver = None
            else:
                self._driver.take().finish()
        self._joined = True
        _ = self._state

    def __deinit__(deinit self):
        self.join()
