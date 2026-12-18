"""Pre-admitted ownership handoff for arbitrary, possibly pending acquisition.

The ordinary graph interpreter still drives the source. Only its terminal
success handoff is protected until the infallible adopter installs ownership.
"""
from std.memory import Pointer
from .capture import UnsafeAuditedCapture, require_owned_capture
from .computation import Effect, EffectConstruction, Exit, HasMemory
from .outcome import FailureReason, Defect, LibraryDefect
from ..memory.storage import MemoryError
from ..runtime.poll import PendingOperation, RunContext
from ..scope.acquisition import _EffectAcquire


@fieldwise_init
struct _AdoptionRecipe[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    C: Movable & Deinitable,
](Movable, UnsafeAuditedCapture):
    var source: Effect[Self.A, Self.E, Self.R]
    var capture: Self.C

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.C]()


@fieldwise_init
struct _AdoptAcquired[
    SourceValue: Movable & Deinitable,
    B: Movable & Deinitable,
    Domain: Movable & Deinitable,
    R: HasMemory,
    Reservation: Movable & Deinitable,
    adopt: def(var Reservation, var SourceValue) thin -> B,
](PendingOperation, UnsafeAuditedCapture):
    comptime A = Self.B
    comptime E = FailureReason[Self.Domain]
    var acquisition: _EffectAcquire[Self.SourceValue, Self.Domain, Self.R]
    var reservation: Optional[Self.Reservation]
    var loss_context: RunContext
    var done: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        # SAFETY: the canonical pending node retains its source recipe and
        # borrowed run environment until this child cursor has retired. The
        # exact typed pointers are constructed together in _start_adoption.
        require_owned_capture[Self.SourceValue]()
        require_owned_capture[Self.B]()
        require_owned_capture[Self.Domain]()
        require_owned_capture[Self.R]()
        require_owned_capture[Self.Reservation]()

    def _accept(
        mut self, var outcome: Exit[Self.SourceValue, Self.Domain]
    ) -> Exit[Self.B, Self.Domain]:
        self.done = True
        try:
            var value = outcome^.take()
            return Exit[Self.B, Self.Domain].success(
                Self.adopt(self.reservation.take(), value^)
            )
        except reason:
            self.reservation = None
            return Exit[Self.B, Self.Domain].failure(reason^)

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Exit[Self.B, Self.Domain]]:
        if self.done:
            return None
        var ready = self.acquisition.poll(context)
        if not ready:
            return None
        var result = self._accept(ready.take())
        if result.is_success():
            context._preserve_terminal_success = True
        return result^

    def request_interrupt(mut self):
        if not self.done:
            self.acquisition.request_interrupt()

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))

    def settle_driver_loss_outcome(mut self) -> Exit[Self.B, Self.Domain]:
        if not self.done:
            self.acquisition.request_interrupt()
            # Keep the selected trace/frame authorities, but driver loss must
            # cancel remaining business continuations. The graph still honors
            # its lexical masks and protects the terminal ownership handoff.
            self.loss_context.mask_depth = 0
            self.loss_context.request_cancel()
            var ready = (
                self.acquisition._state._unsafe_settle_acquisition_driver_loss(
                    self.acquisition._unsafe_program[],
                    self.acquisition._unsafe_env[],
                    self.loss_context,
                )
            )
            if ready:
                return self._accept(ready.take())
            self.done = True
            self.reservation = None
        return Exit[Self.B, Self.Domain].failure(self.driver_lost())

    def settle_driver_loss(mut self) -> Self.E:
        var settled = self.settle_driver_loss_outcome()
        try:
            # Even when the driver cannot publish success, adopt it first so
            # its new owner performs the normal resource retirement.
            _ = settled^.take()
        except reason:
            return reason^
        return self.driver_lost()

    def __deinit__(deinit self):
        if not self.done:
            _ = self.settle_driver_loss()


def _start_adoption[
    A: Movable & Deinitable,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    C: Movable & Deinitable,
    Reservation: Movable & Deinitable,
    reserve: def(C, mut R) thin raises MemoryError -> Reservation,
    adopt: def(var Reservation, var A) thin -> B,
](
    recipe: _AdoptionRecipe[A, E, R, C], mut env: R, context: RunContext
) raises MemoryError -> _AdoptAcquired[A, B, E, R, Reservation, adopt]:
    var loss_context = context._cleanup_context()
    var reservation = reserve(recipe.capture, env)
    # SAFETY: the pending-node capture owns recipe.source; the parent driver
    # retains env through operation settlement. No pointer escapes that node.
    var acquisition = _EffectAcquire[A, E, R](
        unsafe_program=Pointer[Effect[A, E, R], ImmUnsafeUntrackedOrigin](
            unsafe_from_address=Int(Pointer(to=recipe.source))
        ),
        unsafe_env=Pointer[R, MutUnsafeUntrackedOrigin](
            unsafe_from_address=Int(Pointer(to=env))
        ),
    )
    return _AdoptAcquired[A, B, E, R, Reservation, adopt](
        acquisition^, reservation^, loss_context^, False
    )


def adopt_acquired[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    //,
    C: Movable & Deinitable,
    B: Movable & Deinitable,
    Reservation: Movable & Deinitable,
    reserve: def(C, mut R) thin raises MemoryError -> Reservation,
    adopt: def(var Reservation, var A) thin -> B,
](
    var source: Effect[A, E, R],
    construction: EffectConstruction[E, R],
    var capture: C,
) -> Effect[B, E, R]:
    comptime Recipe = _AdoptionRecipe[A, E, R, C]
    comptime Op = _AdoptAcquired[A, B, E, R, Reservation, adopt]
    var bound = source._unsafe_cleanup_bound
    var result = Effect[B, E, R].pending_reason_with_storage[
        Recipe, Op, _start_adoption[A, B, E, R, C, Reservation, reserve, adopt]
    ](construction, Recipe(source^, capture^))
    result._unsafe_cleanup_bound = bound
    return result^
