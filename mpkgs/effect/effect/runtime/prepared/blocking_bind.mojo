"""Dependent blocking callbacks through the existing admitted sequence."""

from ..prepared_protocol import Description, Then
from ..poll import RunContext
from ..max_cpu import HasMAXBlockingProvider
from ...core.capture import require_owned_capture
from ...core.outcome import Outcome, FailureReason
from ...memory.storage import HasMemory, PreparedMemory, MemoryError
from ...memory.layout import MemoryLayout
from .blocking_successor import BlockingSuccessor


def _blocking_bind_make_next[
    V: Movable & Deinitable,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & HasMAXBlockingProvider & Deinitable,
    F: Movable & Deinitable,
    G: Movable & Deinitable,
    project: def(R) thin raises MemoryError -> R,
    pool: def(R) thin raises MemoryError -> PreparedMemory,
    factory: def(var F, var V) thin -> G,
    invoke: def(G, mut R) thin -> Outcome[B, E],
    on_capacity: def(MemoryError) thin -> E,
    retiring: Bool,
](var capture: F, var value: V) -> BlockingSuccessor[
    V, F, G, B, E, R, project, pool, factory, invoke, on_capacity, retiring
]:
    return BlockingSuccessor[
        V, F, G, B, E, R, project, pool, factory, invoke, on_capacity, retiring
    ](capture^, value^)


@fieldwise_init
struct PreparedBlockingBind[
    L: Description,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & HasMAXBlockingProvider & Deinitable,
    F: Movable & Deinitable,
    G: Movable & Deinitable,
    project: def(R) thin raises MemoryError -> R,
    pool: def(R) thin raises MemoryError -> PreparedMemory,
    factory: def(var F, var L.Value) thin -> G,
    invoke: def(G, mut R) thin -> Outcome[B, E],
    on_capacity: def(MemoryError) thin -> E,
    retiring: Bool = False,
](Description):
    comptime Successor = BlockingSuccessor[
        Self.L.Value,
        Self.F,
        Self.G,
        Self.B,
        Self.E,
        Self.R,
        Self.project,
        Self.pool,
        Self.factory,
        Self.invoke,
        Self.on_capacity,
        Self.retiring,
    ]
    comptime Sequence = Then[
        Self.L,
        Self.Successor,
        Self.F,
        _blocking_bind_make_next[
            Self.L.Value,
            Self.B,
            Self.E,
            Self.R,
            Self.F,
            Self.G,
            Self.project,
            Self.pool,
            Self.factory,
            Self.invoke,
            Self.on_capacity,
            Self.retiring,
        ],
    ]
    comptime Value = Self.B
    comptime Error = Self.L.Error
    comptime Environment = Self.L.Environment
    comptime Admission = Self.Sequence.Admission
    comptime Operation = Self.Sequence.Operation
    var left: Self.L
    var factory_capture: Self.F

    @staticmethod
    @inline(.always)
    def audit_capture():
        comptime assert (
            Self.L.Error == Self.E
        ), "prepared blocking errors must match"
        comptime assert (
            Self.L.Environment == Self.R
        ), "prepared blocking environments must match"
        require_owned_capture[Self.L]()
        require_owned_capture[Self.L.Value]()
        require_owned_capture[Self.B]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.R]()
        require_owned_capture[Self.F]()
        require_owned_capture[Self.G]()
        Self.Sequence.audit_capture()

    @staticmethod
    def execution_layout() raises MemoryError -> MemoryLayout:
        return (
            Self.Successor.execution_layout()
            .maximum(MemoryLayout.of[Self.Sequence]())
            .maximum(MemoryLayout.of[Self.Admission]())
            .maximum(MemoryLayout.of[Self.Operation]())
        )

    @staticmethod
    def admit(
        memory: PreparedMemory,
        environment: Self.Environment,
        context: RunContext,
    ) raises FailureReason[Self.Error] -> Self.Admission:
        return Self.Sequence.admit(memory, environment, context)

    def take_parts(deinit self) -> Tuple[Self.L, Self.F]:
        return self.left^, self.factory_capture^

    def start(
        deinit self,
        var admission: Self.Admission,
        mut environment: Self.Environment,
        context: RunContext,
    ) -> Self.Operation:
        var left, capture = self^.take_parts()
        var sequence = Self.Sequence(left^, capture^)
        return sequence^.start(admission^, environment, context)
