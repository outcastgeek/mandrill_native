"""Caller-owned scope rows and independent interpreter-frame authorities."""
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.defect import PreparedPanicReservation
from ..memory.cleanup import PreparedCleanupConfig
from ..memory.frames import RunFrames
from ..memory.storage import MemoryError
from .prepared import PreparedScopePool


@fieldwise_init
struct PreparedScopedExecution[E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var scopes: PreparedScopePool[Self.E]
    var frames: RunFrames

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()
        require_owned_capture[PreparedScopePool[Self.E]]()
        require_owned_capture[RunFrames]()

    @staticmethod
    def try_new(
        scopes: PreparedScopePool[Self.E], frames: RunFrames
    ) raises MemoryError -> Self:
        var retained_scopes = scopes.try_clone()
        var retained_frames = frames.try_clone()
        return Self(retained_scopes^, retained_frames^)

    def try_clone(self) raises MemoryError -> Self:
        return Self.try_new(self.scopes, self.frames)

    def reserve_panic(
        self,
    ) raises MemoryError -> Optional[PreparedPanicReservation]:
        return self.scopes.reserve_panic()

    def cleanup_config(
        ref self,
    ) raises MemoryError -> ref[self] PreparedCleanupConfig[Self.E]:
        return self.scopes.cleanup_config()

    def run_frames(ref self) -> ref[self] RunFrames:
        return self.frames
