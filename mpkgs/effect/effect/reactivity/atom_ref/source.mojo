"""Environment-typed state-source view; the view never retains an environment."""
from .runtime import AtomRef
from .errors import AtomRefError
from ..source import ReactiveStateSource
from ...concurrent.pub_sub import PayloadView, PubSubError
from ...core.computation import Effect, EffectConstruction, HasMemory
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...memory.storage import MemoryError
from ...memory.cleanup import PreparedCleanupConfig
from ...stream.cold import Stream


@fieldwise_init
struct AtomRefSource[A: Movable & Deinitable, R: HasMemory](
    ReactiveStateSource, UnsafeAuditedCapture
):
    comptime Snapshot = PayloadView[Self.A]
    comptime ReadError = AtomRefError
    comptime StreamError = PubSubError
    comptime Environment = Self.R
    var reference: AtomRef[Self.A]
    var construction: EffectConstruction[AtomRefError, Self.R]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[AtomRef[Self.A]]()

    @staticmethod
    def new(
        var reference: AtomRef[Self.A],
        var construction: EffectConstruction[AtomRefError, Self.R],
    ) -> Self:
        Self.audit_capture()
        return Self(reference^, construction^)

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.reference.try_clone(), self.construction.try_clone())

    def read(self) -> Effect[Self.Snapshot, AtomRefError, Self.R]:
        return self.reference._read_held[Self.R](self.construction)

    def changes(
        self,
        construction: EffectConstruction[PubSubError, Self.R],
        cleanup: PreparedCleanupConfig[PubSubError],
    ) -> Stream[Self.Snapshot, PubSubError, Self.R]:
        return self.reference.stream[Self.R](construction, cleanup)
