"""State-source contracts preserve separate snapshot and stream error domains.

A changes provider promising an initial value must acquire its own subscription
boundary inside the stream opener. Reading first and subscribing afterwards is
not an atomic observation protocol. EffectStreamSource never synthesizes that
sequence or replaces the authority retained by its supplied stream factory.
"""
from ..core.computation import Effect, EffectConstruction, HasMemory
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..memory.storage import PreparedMemory, MemoryError, SharedErasedLease
from ..memory.cleanup import PreparedCleanupConfig
from ..stream.cold import Stream


trait ReactiveStateSource(Deinitable, Movable):
    comptime Snapshot: Movable & Deinitable
    comptime ReadError: Movable & Deinitable
    comptime StreamError: Movable & Deinitable
    comptime Environment: HasMemory

    def read(self) -> Effect[Self.Snapshot, Self.ReadError, Self.Environment]:
        ...

    def changes(
        self,
        construction: EffectConstruction[Self.StreamError, Self.Environment],
        cleanup: PreparedCleanupConfig[Self.StreamError],
    ) -> Stream[Self.Snapshot, Self.StreamError, Self.Environment]:
        ...


struct EffectStreamSource[
    A: Movable & Deinitable,
    ReadE: Movable & Deinitable,
    StreamE: Movable & Deinitable,
    R: HasMemory,
](ReactiveStateSource, UnsafeAuditedCapture):
    comptime Snapshot = Self.A
    comptime ReadError = Self.ReadE
    comptime StreamError = Self.StreamE
    comptime Environment = Self.R
    var _read: SharedErasedLease
    var _changes: SharedErasedLease
    var _read_callback: def(Pointer[UInt8, MutUnsafeUntrackedOrigin]) thin -> Effect[
        Self.A, Self.ReadE, Self.R
    ]
    var _changes_callback: def(
        Pointer[UInt8, MutUnsafeUntrackedOrigin]
    ) thin -> Stream[Self.A, Self.StreamE, Self.R]

    @staticmethod
    @inline(.always)
    def audit_capture():
        # Each function is constructor-paired with its checked owned factory.
        require_owned_capture[Self.A]()
        require_owned_capture[Self.ReadE]()
        require_owned_capture[Self.StreamE]()

    def __init__(
        out self,
        *,
        var unsafe_read: SharedErasedLease,
        var unsafe_changes: SharedErasedLease,
        unsafe_read_callback: def(
            Pointer[UInt8, MutUnsafeUntrackedOrigin]
        ) thin -> Effect[Self.A, Self.ReadE, Self.R],
        unsafe_changes_callback: def(
            Pointer[UInt8, MutUnsafeUntrackedOrigin]
        ) thin -> Stream[Self.A, Self.StreamE, Self.R],
    ):
        self._read = unsafe_read^
        self._changes = unsafe_changes^
        self._read_callback = unsafe_read_callback
        self._changes_callback = unsafe_changes_callback

    @staticmethod
    def new[
        Read: def() -> Effect[Self.A, Self.ReadE, Self.R],
        Changes: def() -> Stream[Self.A, Self.StreamE, Self.R],
    ](
        var read: Read, var changes: Changes, controls: PreparedMemory
    ) raises MemoryError -> Self:
        require_owned_capture[Read]()
        require_owned_capture[Changes]()
        Self.audit_capture()
        var reading = controls.reserve[Read]().initialize(read^).share().erase()
        var changing = (
            controls.reserve[Changes]().initialize(changes^).share().erase()
        )
        return Self(
            unsafe_read=reading^,
            unsafe_changes=changing^,
            unsafe_read_callback=Self._call_read[Read],
            unsafe_changes_callback=Self._call_changes[Changes],
        )

    @staticmethod
    def _call_read[
        Read: def() -> Effect[Self.A, Self.ReadE, Self.R]
    ](pointer: Pointer[UInt8, MutUnsafeUntrackedOrigin]) -> Effect[
        Self.A, Self.ReadE, Self.R
    ]:
        return pointer.unsafe_bitcast[Read]()[]()

    @staticmethod
    def _call_changes[
        Changes: def() -> Stream[Self.A, Self.StreamE, Self.R]
    ](pointer: Pointer[UInt8, MutUnsafeUntrackedOrigin]) -> Stream[
        Self.A, Self.StreamE, Self.R
    ]:
        return pointer.unsafe_bitcast[Changes]()[]()

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            unsafe_read=self._read.try_clone(),
            unsafe_changes=self._changes.try_clone(),
            unsafe_read_callback=self._read_callback,
            unsafe_changes_callback=self._changes_callback,
        )

    def read(self) -> Effect[Self.A, Self.ReadE, Self.R]:
        return self._read_callback(self._read._unsafe_data())

    def changes(
        self,
        construction: EffectConstruction[Self.StreamE, Self.R],
        cleanup: PreparedCleanupConfig[Self.StreamE],
    ) -> Stream[Self.A, Self.StreamE, Self.R]:
        return self.stream()

    def changes(self) -> Stream[Self.A, Self.StreamE, Self.R]:
        return self.stream()

    def stream(self) -> Stream[Self.A, Self.StreamE, Self.R]:
        """Use the factory's already selected construction/cleanup authority."""
        return self._changes_callback(self._changes._unsafe_data())
