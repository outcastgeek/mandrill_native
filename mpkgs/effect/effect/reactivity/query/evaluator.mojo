"""A retained exact callback remains inert until an evaluation stage."""
from ...core.computation import Effect, HasMemory
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...memory.storage import SharedErasedLease, Reservation, MemoryError


@fieldwise_init
struct QueryEvaluator[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](Movable, UnsafeAuditedCapture):
    var owner: SharedErasedLease
    var invoke: def(SharedErasedLease) thin -> Effect[Self.A, Self.E, Self.R]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()

    @staticmethod
    def new[
        F: def() -> Effect[Self.A, Self.E, Self.R]
    ](var frame: Reservation[F], var evaluate: F) -> Self:
        require_owned_capture[F]()
        return Self(
            frame^.initialize(evaluate^).erase().share(), Self._invoke[F]
        )

    @staticmethod
    def _invoke[
        F: def() -> Effect[Self.A, Self.E, Self.R]
    ](owner: SharedErasedLease) -> Effect[Self.A, Self.E, Self.R]:
        return owner._unsafe_data().unsafe_bitcast[F]()[]()

    def call(self) -> Effect[Self.A, Self.E, Self.R]:
        return self.invoke(self.owner)

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.owner.try_clone(), self.invoke)
