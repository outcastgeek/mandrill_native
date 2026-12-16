"""A dependent synchronous callback composed with the admitted graph sequence."""
from .prepared_protocol import Description, Then
from .prepared_callback import PreparedCallback
from .poll import RunContext
from ..memory.storage import PreparedMemory, MemoryError
from ..core.capture import require_owned_capture
from ..core.outcome import Outcome, FailureReason


@fieldwise_init
struct PreparedSyncBind[
    L: Description,
    B: Movable & Deinitable,
    F: Movable & Deinitable,
    G: Movable & Deinitable,
    select: def(L.Environment) thin raises MemoryError -> PreparedMemory,
    factory: def(var F, var L.Value) thin -> G,
    invoke: def(G, mut L.Environment) thin -> Outcome[B, L.Error],
    on_capacity: def(MemoryError) thin -> L.Error,
](Description):
    comptime Callback = PreparedCallback[
        Self.G,
        Self.B,
        Self.L.Error,
        Self.L.Environment,
        Self.select,
        Self.invoke,
        Self.on_capacity,
    ]
    comptime Sequence = Then[Self.L, Self.Callback, Self.F, Self._make_callback]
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
        require_owned_capture[Self.L]()
        require_owned_capture[Self.F]()
        require_owned_capture[Self.G]()
        Self.Sequence.audit_capture()

    @staticmethod
    def _make_callback(
        var capture: Self.F, var value: Self.L.Value
    ) -> Self.Callback:
        return Self.Callback(Self.factory(capture^, value^))

    @staticmethod
    def admit(
        memory: PreparedMemory,
        environment: Self.Environment,
        context: RunContext,
    ) raises FailureReason[Self.Error] -> Self.Admission:
        # Then admits the callback's typed reservation before dispatching left.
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
