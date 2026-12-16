"""Cold, typed GPU buffer operations on the environment's MAX context.

Device allocations use MAX, while recipe, invocation and delivered host values
use PreparedMemory. The device-byte limit is an admission budget, not a claim
that MAX's allocator or kernel compiler uses prepared host storage.
"""
from max.gpu.host import DeviceContext
from std.atomic import Atomic
from std.utils.lock import BlockingScopedLock, BlockingSpinLock
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...core.computation import HasMemory
from ...memory.storage import PreparedMemory, MemoryError, SharedSlot


@fieldwise_init
struct GPUError(Copyable, Movable, Writable):
    """Typed preflight failure; runtime provider failures retain their channel.
    """

    var code: Int

    comptime unavailable = 1
    comptime closed = 2
    comptime busy = 3
    comptime device_budget = 4
    comptime invalid_budget = 5
    comptime completion_setup = 6


struct _GPUState(Movable, UnsafeAuditedCapture):
    """Shared admission metadata; never owns submitted work or its claims."""

    var gate: BlockingSpinLock
    var closed: Bool
    var active: Int
    var bytes: Int
    var maximum: Int
    var submissions: Atomic[Int64]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[BlockingSpinLock]()
        require_owned_capture[Bool]()
        require_owned_capture[Int]()
        require_owned_capture[Atomic[Int64]]()

    def __init__(out self, maximum: Int):
        self.gate = BlockingSpinLock()
        self.closed = False
        self.active = 0
        self.bytes = 0
        self.maximum = maximum
        self.submissions = Atomic(Int64(0))


struct _DeviceClaim(Movable, UnsafeAuditedCapture):
    """Affine authority for exactly one admitted count and byte charge."""

    var _state: Optional[SharedSlot[_GPUState]]
    var _bytes: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Optional[SharedSlot[_GPUState]]]()
        require_owned_capture[Int]()

    def __init__(
        out self, *, var unsafe_state: SharedSlot[_GPUState], bytes: Int
    ):
        """Unsafe: transfer the sole authority for an already committed charge.

        The state must already include exactly one count and `bytes` bytes for
        this claim. Only checked provider admission manufactures that authority.
        """
        self._state = unsafe_state^
        self._bytes = bytes

    def mark_submitted(self):
        if self._state:
            _ = (
                self._state.value()
                ._unsafe_mut_pointer()[]
                .submissions.fetch_add(1)
            )
        _ = self._state

    def retire(mut self):
        """Return this charge once, after the owner has settled its device work.
        """
        if self._state:
            var owner = self._state.take()
            var state = owner._unsafe_mut_pointer()
            with BlockingScopedLock(state[].gate):
                state[].active -= 1
                state[].bytes -= self._bytes
            # No owner destruction, factory, device operation or wait in gate.
            _ = owner^

    def __deinit__(deinit self):
        self.retire()


struct GPUProvider(Movable, UnsafeAuditedCapture):
    """An R-selected context with aggregate in-flight device-byte admission.

    The caller supplies the stock context. Clones share its admission budget;
    accepted claims retain the metadata independently of provider lifetime.
    """

    var _context: Optional[DeviceContext[]]
    var _state: SharedSlot[_GPUState]
    var _device_bytes: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        # SAFETY: the fixed stock MAX handle owns its upstream context; no
        # application reference is erased. All application metadata is audited.
        require_owned_capture[SharedSlot[_GPUState]]()
        require_owned_capture[Int]()

    def __init__(
        out self,
        var context: Optional[DeviceContext[]],
        memory: PreparedMemory,
        device_bytes: Int,
    ) raises MemoryError:
        if device_bytes < 0:
            raise MemoryError(MemoryError.InvalidLayout)
        self._state = (
            memory.reserve[_GPUState]()
            .initialize(_GPUState(device_bytes))
            .share()
        )
        self._context = context^
        self._device_bytes = device_bytes

    def __init__(
        out self,
        *,
        var unsafe_context: Optional[DeviceContext[]],
        var unsafe_state: SharedSlot[_GPUState],
        device_bytes: Int,
    ):
        """Unsafe: context/state must belong to the same checked provider."""
        self._context = unsafe_context^
        self._state = unsafe_state^
        self._device_bytes = device_bytes

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            unsafe_context=self._context,
            unsafe_state=self._state.try_clone(),
            device_bytes=self._device_bytes,
        )

    def close(mut self):
        var state = self._state._unsafe_mut_pointer()
        with BlockingScopedLock(state[].gate):
            state[].closed = True
        _ = self._state

    def active_count(self) -> Int:
        var state = self._state._unsafe_mut_pointer()
        var result: Int
        with BlockingScopedLock(state[].gate):
            result = state[].active
        _ = self._state
        return result

    def in_flight_bytes(self) -> Int:
        var state = self._state._unsafe_mut_pointer()
        var result: Int
        with BlockingScopedLock(state[].gate):
            result = state[].bytes
        _ = self._state
        return result

    def is_busy(self) -> Bool:
        return self.active_count() != 0

    def submissions(self) -> Int:
        var result = Int(self._state._unsafe_mut_pointer()[].submissions.load())
        _ = self._state
        return result

    def _claim(self, bytes: Int) raises GPUError -> _DeviceClaim:
        if not self._context:
            raise GPUError(GPUError.unavailable)
        # Retain before committing admission; a retain refusal changes no count.
        var owner: SharedSlot[_GPUState]
        try:
            owner = self._state.try_clone()
        except:
            raise GPUError(GPUError.busy)
        var state = owner._unsafe_mut_pointer()
        var refusal = 0
        with BlockingScopedLock(state[].gate):
            if state[].closed:
                refusal = GPUError.closed
            elif bytes < 0:
                refusal = GPUError.invalid_budget
            elif bytes > state[].maximum - state[].bytes:
                refusal = GPUError.device_budget
            elif state[].active == Int.max:
                refusal = GPUError.busy
            else:
                state[].active += 1
                state[].bytes += bytes
        if refusal != 0:
            raise GPUError(refusal)
        return _DeviceClaim(unsafe_state=owner^, bytes=bytes)


trait HasGPU(HasMemory):
    """Select both the device stream/budget and actual host-result storage."""

    def gpu(ref self) -> ref[self] GPUProvider:
        ...

    def gpu_memory(ref self) -> ref[self] PreparedMemory:
        ...
