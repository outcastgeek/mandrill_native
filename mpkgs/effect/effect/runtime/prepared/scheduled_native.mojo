"""Cold native admission and worker-only launch using the existing AsyncRT adapter."""
from std.builtin.rebind import rebind_var
from ..native_context import FutureFactory, FutureContext
from ..native_future import _NativeOperation, _FutureRecipe, _NativeState
from ..poll import RunContext
from ..wake import _RunWake
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...core.computation import Exit
from ...core.outcome import Outcome, FailureReason, Defect, LibraryDefect
from ...memory.storage import PreparedMemory, MemoryError, ErasedLease
from ...memory.layout import MemoryLayout


struct AdmittedScheduledNative[
    G: FutureFactory & Deinitable,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
](Movable, UnsafeAuditedCapture):
    comptime R = Self.G.Environment
    comptime Native = _NativeOperation[
        Self.G, NoneType, Self.B, Self.E, Self._transform
    ]
    var operation: Optional[Self.Native]
    var launched: Bool
    var done: Bool

    def __init__(out self, var operation: Self.Native):
        self.operation = operation^
        self.launched = False
        self.done = False

    @staticmethod
    @inline(.always)
    def audit_capture():
        comptime assert (
            Self.G.Value == Outcome[Self.B, Self.E]
        ), "scheduled factory value must be the exact Outcome role"
        require_owned_capture[Self.G]()
        require_owned_capture[Self.B]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.R]()
        Self.Native.audit_capture()

    @staticmethod
    def execution_layout() -> MemoryLayout:
        return (
            Self.Native.execution_layout()
            .maximum(MemoryLayout.of[Self.G]())
            .maximum(MemoryLayout.of[Self.G.Value]())
            .maximum(MemoryLayout.of[_NativeState[Self.G.Value]]())
            .maximum(MemoryLayout.of[_FutureRecipe[Self.G, NoneType, Self.E]]())
            .maximum(MemoryLayout.of[FutureContext]())
            .maximum(MemoryLayout.of[_RunWake]())
            .maximum(MemoryLayout.of[NoneType]())
        )

    @staticmethod
    def prepare(
        memory: PreparedMemory,
        mut environment: Self.R,
        context: RunContext,
        on_capacity: def(MemoryError) thin -> Self.E,
    ) raises MemoryError -> Self:
        Self.audit_capture()
        return Self(
            Self.Native.prepare_empty(
                memory, environment, context, on_capacity, None
            )
        )

    @staticmethod
    def _transform(
        var mapper: ErasedLease, var value: Self.G.Value
    ) -> Exit[Self.B, Self.E]:
        comptime assert (
            Self.G.Value == Outcome[Self.B, Self.E]
        ), "scheduled factory value must match"
        var result = rebind_var[Outcome[Self.B, Self.E]](value^)
        try:
            return .success(result^.take())
        except error:
            return .failure(FailureReason[Self.E].expected(error^))

    def launch(
        mut self, var factory: Self.G, ref environment: Self.R
    ) raises MemoryError:
        if self.launched or self.done:
            raise MemoryError(MemoryError.Closed)
        self.launched = True
        try:
            self.operation.value().start_prepared(factory^, environment)
        except error:
            self.done = True
            raise error^

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Exit[Self.B, Self.E]]:
        if self.done or not self.launched:
            return None
        var result = self.operation.value().poll(context)
        if result:
            self.done = True
            return result.take()
        return None

    def request_interrupt(mut self):
        if self.operation:
            self.operation.value().request_interrupt()

    def settle_driver_loss_outcome(mut self) -> Exit[Self.B, Self.E]:
        if not self.launched or self.done:
            self.operation = None
            self.done = True
            return .failure(
                FailureReason[Self.E].defected(
                    Defect.library(LibraryDefect.RunDriverDropped)
                )
            )
        var result = self.operation.value().settle_driver_loss_outcome()
        self.done = True
        return result^

    def settle_driver_loss(mut self) -> FailureReason[Self.E]:
        var result = self.settle_driver_loss_outcome()
        try:
            _ = result^.take()
        except reason:
            return reason^
        return .defected(Defect.library(LibraryDefect.RunDriverDropped))

    def __deinit__(deinit self):
        # NativeOperation aborts an unlaunched chain and joins a launched frame
        # before releasing the recipe's factory and externally pinned R borrow.
        _ = self.operation^
