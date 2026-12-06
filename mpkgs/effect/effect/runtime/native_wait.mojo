"""Origin-bound native awaiting over the existing pending engine."""

from ..core.outcome import Outcome
from ..memory.storage import MemoryError, PreparedMemory
from ..runtime.poll import PendingOperation, RunContext, _poll_operation
from ..runtime.wake import _RunWake


@fieldwise_init
struct _NativeAwait[Op: PendingOperation, origin: MutOrigin](Movable):
    var _operation: Pointer[Self.Op, Self.origin]
    var _context: RunContext
    var _wake: Optional[_RunWake]
    var _failure: Optional[Self.Op.E]

    @staticmethod
    def prepare[
        on_memory: def(MemoryError) thin -> Self.Op.E,
    ](
        operation: Pointer[Self.Op, Self.origin],
        memory: PreparedMemory,
    ) -> Self:
        """Admit readiness before entering the borrowed operation or factory."""
        var context = RunContext()
        var wake: Optional[_RunWake] = None
        var failure: Optional[Self.Op.E] = None
        try:
            var admitted = _RunWake.prepare(memory)
            context._wake = admitted.try_clone()
            wake = admitted^
        except error:
            failure = on_memory(error)
        return Self(operation, context^, wake^, failure^)

    @inline(.always)
    def __await__(deinit self) -> Outcome[Self.Op.A, Self.Op.E]:
        """Consume this token, retaining its borrow through native settlement.
        """
        if self._failure:
            return Outcome[Self.Op.A, Self.Op.E].failure(self._failure.take())
        while True:
            var observed = _poll_operation(self._operation[], self._context)
            if observed:
                return observed.take()
            # Successful preparation owns this channel and its context alias.
            # Queue poll registers the alias before returning pending.
            _ = self._wake.value().__await__()
