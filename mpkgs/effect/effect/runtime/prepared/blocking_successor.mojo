"""Dependent blocking callbacks installed in their pre-admitted typed cell."""
from .owned_description import OwnedBlocking
from ..prepared_protocol import Description
from ..poll import RunContext
from ..max_cpu import HasMAXBlockingProvider
from ...core.capture import require_owned_capture
from ...core.outcome import Outcome, FailureReason
from ...memory.storage import (
    HasMemory,
    PreparedMemory,
    MemoryError,
    Reservation,
)
from ...memory.layout import MemoryLayout


@fieldwise_init
struct _BlockingInput[
    F: Movable & Deinitable,
    V: Movable & Deinitable,
    G: Movable & Deinitable,
](Movable):
    var factory_capture: Self.F
    var value: Self.V
    var reserved: Reservation[Self.G]

    def take_parts(deinit self) -> Tuple[Self.F, Self.V, Reservation[Self.G]]:
        return self.factory_capture^, self.value^, self.reserved^


def _blocking_successor_apply[
    V: Movable & Deinitable,
    F: Movable & Deinitable,
    G: Movable & Deinitable,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & HasMAXBlockingProvider & Deinitable,
    factory: def(var F, var V) thin -> G,
    invoke: def(G, mut R) thin -> Outcome[B, E],
](var input: _BlockingInput[F, V, G], mut environment: R) -> Outcome[B, E]:
    # OwnedBlocking invokes this only on its MAX worker and owned R view.
    var capture, value, reserved = input^.take_parts()
    var callback = reserved^.initialize(factory(capture^, value^))
    return invoke(callback.value(), environment)


@fieldwise_init
struct BlockingSuccessor[
    V: Movable & Deinitable,
    F: Movable & Deinitable,
    G: Movable & Deinitable,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & HasMAXBlockingProvider & Deinitable,
    project: def(R) thin raises MemoryError -> R,
    pool: def(R) thin raises MemoryError -> PreparedMemory,
    factory: def(var F, var V) thin -> G,
    invoke: def(G, mut R) thin -> Outcome[B, E],
    on_capacity: def(MemoryError) thin -> E,
    retiring: Bool = False,
](Description):
    comptime Value = Self.B
    comptime Error = Self.E
    comptime Environment = Self.R
    comptime Input = _BlockingInput[Self.F, Self.V, Self.G]
    comptime Owned = OwnedBlocking[
        Self.Input,
        Self.B,
        Self.E,
        Self.R,
        Self.project,
        _blocking_successor_apply[
            Self.V,
            Self.F,
            Self.G,
            Self.B,
            Self.E,
            Self.R,
            Self.factory,
            Self.invoke,
        ],
        Self.retiring,
    ]
    comptime Admission = Tuple[Self.Owned.Admission, Reservation[Self.G]]
    comptime Operation = Self.Owned.Operation
    var factory_capture: Self.F
    var value: Self.V

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.F]()
        require_owned_capture[Self.V]()
        require_owned_capture[Self.G]()
        require_owned_capture[Self.B]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.R]()
        Self.Owned.audit_capture()

    @staticmethod
    def execution_layout() raises MemoryError -> MemoryLayout:
        return (
            Self.Owned.execution_layout()
            .maximum(MemoryLayout.of[Self.G]())
            .maximum(MemoryLayout.of[Self.Input]())
            .maximum(MemoryLayout.of[Self.Admission]())
        )

    @staticmethod
    def admit(
        memory: PreparedMemory, environment: Self.R, context: RunContext
    ) raises FailureReason[Self.E] -> Self.Admission:
        var owned = Self.Owned.admit(memory, environment, context)
        var callback: Reservation[Self.G]
        try:
            var selected = Self.pool(environment)
            callback = selected.reserve[Self.G]()
        except error:
            # Owned admission rolls back without entering either the factory
            # or callback when the actual callback cell cannot be admitted.
            raise FailureReason[Self.E].expected(Self.on_capacity(error))
        return owned^, callback^

    def take_parts(deinit self) -> Tuple[Self.F, Self.V]:
        return self.factory_capture^, self.value^

    def start(
        deinit self,
        var admission: Self.Admission,
        mut environment: Self.R,
        context: RunContext,
    ) -> Self.Operation:
        var owned, callback = admission^
        var capture, value = self^.take_parts()
        var input = Self.Input(capture^, value^, callback^)
        var description = Self.Owned(input^)
        return description^.start(owned^, environment, context)
