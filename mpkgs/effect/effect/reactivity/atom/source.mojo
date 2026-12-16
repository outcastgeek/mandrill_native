"""Typed source view of derived status with separate read and observation errors."""
from .runtime import Atom
from .errors import AtomError
from ..source import ReactiveStateSource
from ..async_result import AsyncResult
from ...concurrent.pub_sub import PayloadView, PubSubError
from ...core.computation import Effect, EffectConstruction, HasMemory
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...memory.storage import MemoryError
from ...memory.cleanup import PreparedCleanupConfig
from ...stream.cold import Stream


@fieldwise_init
struct AtomSource[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](ReactiveStateSource, UnsafeAuditedCapture):
    comptime Snapshot = PayloadView[AsyncResult[Self.A, AtomError[Self.E]]]
    comptime ReadError = AtomError[Self.E]
    comptime StreamError = PubSubError
    comptime Environment = Self.R
    var atom: Atom[Self.A, Self.E, Self.R]
    var construction: EffectConstruction[Self.ReadError, Self.R]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Atom[Self.A, Self.E, Self.R]]()

    @staticmethod
    def new(
        var atom: Atom[Self.A, Self.E, Self.R],
        var construction: EffectConstruction[Self.ReadError, Self.R],
    ) -> Self:
        Self.audit_capture()
        return Self(atom^, construction^)

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.atom.try_clone(), self.construction.try_clone())

    def read(self) -> Effect[Self.Snapshot, Self.ReadError, Self.R]:
        try:
            var memory = self.construction.memory().try_clone()
            return self.atom.read(memory)
        except error:
            return .construction_refused(self.construction, error^)

    def changes(
        self,
        construction: EffectConstruction[PubSubError, Self.R],
        cleanup: PreparedCleanupConfig[PubSubError],
    ) -> Stream[Self.Snapshot, PubSubError, Self.R]:
        return self.atom.stream(construction, cleanup)
