"""Invocation-local native atom bindings over the canonical graph lane."""
from ..atom_program import AtomProgram
from ..atom_ref.observations import AtomReadContext
from ...runtime.graph_future.context import GraphFutureContext
from ...runtime.graph_future.binding import Binding
from ...runtime.poll import PendingOperation
from ...core.computation import Effect, HasMemory, Exit
from ...core.outcome import FailureReason, PrimaryOutcome
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...memory.storage import MemoryError
from ...scope.resource import ResourceBinding
from ...scope.owner import ResourceValue


@fieldwise_init
struct NativeAtomProgramContext[E: Movable & Deinitable, R: HasMemory](
    Movable, UnsafeAuditedCapture
):
    """Own graph/tracking authorities; bind admits a cold owned request.

    Binding construction never submits work or executes the bound program.
    Submission occurs only when the returned Binding is awaited.
    """

    var graph: GraphFutureContext[Self.E, Self.R]
    var tracking: AtomReadContext

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[GraphFutureContext[Self.E, Self.R]]()
        require_owned_capture[AtomReadContext]()

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.graph.try_clone(), self.tracking.try_clone())

    def bind[
        A: Movable & Deinitable
    ](ref self, var program: AtomProgram[A, Self.E, Self.R]) -> Binding[
        A, Self.E, Self.R
    ]:
        try:
            var scope = self.graph.scope()
            var tracking = self.tracking.try_clone()
            var converted = program^.in_context(
                tracking^, scope, self.graph.construction
            )
            return self.graph.bind(converted^)
        except error:
            return Binding[A, Self.E, Self.R].refused(
                error^, self.graph.construction._on_memory
            )

    def bind[
        A: Movable & Deinitable
    ](ref self, var program: Effect[A, Self.E, Self.R]) -> Binding[
        A, Self.E, Self.R
    ]:
        try:
            var scope = self.graph.scope()
            var tracking = self.tracking.try_clone()
            var converted = program^.in_context(
                tracking^, scope, self.graph.construction
            )
            return self.graph.bind(converted^)
        except error:
            return Binding[A, Self.E, Self.R].refused(
                error^, self.graph.construction._on_memory
            )

    def bind[
        C: Movable & Deinitable,
        T: Movable & Deinitable,
        Release: PendingOperation,
        release: def(
            C, var T, PrimaryOutcome[Self.E]
        ) thin raises FailureReason[Self.E] -> Release,
    ](
        ref self,
        var program: ResourceBinding[C, T, Self.E, Self.R, Release, release],
    ) -> Binding[ResourceValue[T], Self.E, Self.R] where conforms_to(
        Self.R, HasMemory & Deinitable
    ):
        try:
            var scope = self.graph.scope()
            var tracking = self.tracking.try_clone()
            var converted = program^.in_context(
                tracking^, scope, self.graph.construction
            )
            comptime Converted = type_of(converted)
            comptime assert (
                Converted.A == ResourceValue[T]
            ), "resource binding must preserve its owned value"
            comptime assert (
                Converted.E == Self.E
            ), "resource binding must preserve its error role"
            comptime assert (
                Converted.R == Self.R
            ), "resource binding must preserve its environment identity"
            # ResourceBinding refines this same R with Deinitable. Normalize
            # the Effect description, without converting or retaining R.
            return self.graph.bind(
                rebind_var[Effect[ResourceValue[T], Self.E, Self.R]](converted^)
            )
        except error:
            return Binding[ResourceValue[T], Self.E, Self.R].refused(
                error^, self.graph.construction._on_memory
            )

    def cooperate(ref self) -> Binding[NoneType, Self.E, Self.R]:
        return self.graph.cooperate()
