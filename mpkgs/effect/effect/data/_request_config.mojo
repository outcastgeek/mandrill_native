"""Owned prepared index plus the caller's checked capacity-error mapper."""
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..memory.storage import PreparedMemory, SharedErasedLease, MemoryError
from .request_index import PreparedResolverIndex
from ._request_roles import RequestResolverError


struct _PreparedConfiguration[
    Q: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](Movable, UnsafeAuditedCapture):
    var index: PreparedResolverIndex[Self.Q, Self.A, Self.E]
    var capture: SharedErasedLease
    var map_error: def(
        Pointer[UInt8, MutUnsafeUntrackedOrigin], var MemoryError
    ) thin -> RequestResolverError[Self.E]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[PreparedResolverIndex[Self.Q, Self.A, Self.E]]()

    def __init__(
        out self,
        var index: PreparedResolverIndex[Self.Q, Self.A, Self.E],
        var capture: SharedErasedLease,
        map_error: def(
            Pointer[UInt8, MutUnsafeUntrackedOrigin], var MemoryError
        ) thin -> RequestResolverError[Self.E],
    ):
        self.index = index^
        self.capture = capture^
        self.map_error = map_error

    @staticmethod
    def make[
        C: Movable & Deinitable,
        map_error: def(C, var MemoryError) thin -> RequestResolverError[Self.E],
    ](
        index: PreparedResolverIndex[Self.Q, Self.A, Self.E],
        var capture: C,
        control: PreparedMemory,
    ) raises MemoryError -> Self:
        require_owned_capture[C]()
        var owner = control.reserve[C]().initialize(capture^).erase().share()
        return Self(index.try_clone(), owner^, Self._invoke[C, map_error])

    @staticmethod
    def _invoke[
        C: Movable & Deinitable,
        mapper: def(C, var MemoryError) thin -> RequestResolverError[Self.E],
    ](
        capture: Pointer[UInt8, MutUnsafeUntrackedOrigin], var error: MemoryError
    ) -> RequestResolverError[Self.E]:
        return mapper(capture.unsafe_bitcast[C]()[], error^)

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.index.try_clone(), self.capture.try_clone(), self.map_error
        )

    def capacity_error(
        self, var error: MemoryError
    ) -> RequestResolverError[Self.E]:
        var result = self.map_error(self.capture._unsafe_data(), error^)
        _ = self.capture
        return result^
