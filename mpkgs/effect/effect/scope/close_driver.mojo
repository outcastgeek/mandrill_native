"""Preadmitted close custody backed by the common native service driver."""

from std.atomic import Atomic
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..memory.layout import MemoryLayout
from ..memory.storage import PreparedMemory, MemoryError, SharedSlot
from ..runtime.poll import RunContext
from ..runtime.service_driver import _ServiceDriver, _DrainState
from ..runtime.wake import _WakeCell
from .owner import _ScopeMetadata, _poll_metadata_close


struct _ScopeCloseControl[E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var metadata: SharedSlot[_ScopeMetadata[Self.E]]
    var mode: Atomic[Int64]
    var context: Optional[RunContext]

    def __init__(out self, var metadata: SharedSlot[_ScopeMetadata[Self.E]]):
        self.metadata = metadata^
        self.mode = Atomic[Int64](0)
        self.context = None

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()


def _poll_scope_close[
    E: Movable & Deinitable
](control: SharedSlot[_ScopeCloseControl[E]], mut context: RunContext,) -> Bool:
    var pointer = control._unsafe_mut_pointer()
    var mode = pointer[].mode.load()
    if mode == 0:
        return True
    # Only the worker accesses context after the mode publication. Keep its
    # native readiness channel while adopting the admitted cleanup authority.
    if pointer[].context:
        var wake = context._wake.take()
        context = pointer[].context.take()
        context._wake = wake^
    var settled = _poll_metadata_close(pointer[].metadata, context, mode != 2)
    _ = control
    return settled


struct _ScopeCloseDriver[E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    comptime Control = _ScopeCloseControl[Self.E]
    comptime Driver = _ServiceDriver[Self.Control, _poll_scope_close[Self.E]]
    var control: SharedSlot[Self.Control]
    var driver: Optional[Self.Driver]

    def __init__(
        out self, var control: SharedSlot[Self.Control], var driver: Self.Driver
    ):
        self.control = control^
        self.driver = driver^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()

    @staticmethod
    def prepare(
        metadata: SharedSlot[_ScopeMetadata[Self.E]], memory: PreparedMemory
    ) raises MemoryError -> Self:
        var control = (
            memory.reserve[Self.Control]()
            .initialize(Self.Control(metadata.try_clone()))
            .share()
        )
        var worker = Self.Driver.prepare(memory, control.try_clone())
        return Self(control^, worker^)

    @staticmethod
    def layout() -> MemoryLayout:
        return (
            MemoryLayout.of[Self.Control]()
            .maximum(MemoryLayout.of[_DrainState[Self.Control]]())
            .maximum(MemoryLayout.of[_WakeCell]())
        )

    def capture_context(mut self, context: RunContext) raises MemoryError:
        self.control._unsafe_mut_pointer()[].context = (
            context._cleanup_context()
        )

    def activate(mut self):
        self.control._unsafe_mut_pointer()[].mode.store(1)
        self.driver.value().start()

    def request_loss(mut self):
        var pointer = self.control._unsafe_mut_pointer()
        if pointer[].mode.load() != 0:
            pointer[].mode.store(2)
            if self.driver:
                self.driver.value().notify()

    def finish(mut self):
        if self.driver:
            if self.driver.value().discard_if_cold():
                self.driver = None
            else:
                self.driver.take().finish()

    def __deinit__(deinit self):
        self.request_loss()
        self.finish()
