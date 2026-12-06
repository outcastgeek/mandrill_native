"""Physically admitted compound references backed by the Mojo stdlib lock."""
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from std.sys import size_of, align_of
from ..memory.storage import (
    PreparedMemory,
    MemoryError,
    SharedSlot,
    Reservation,
)
from ..core.outcome import Outcome


struct _Cell[T: Movable & Deinitable](Movable):
    var gate: BlockingSpinLock
    var value: Optional[Self.T]

    def __init__(out self, var initial: Self.T):
        self.gate = BlockingSpinLock()
        self.value = initial^

    def replace_locked(mut self, var replacement: Self.T) -> Self.T:
        """Caller holds gate; self gives ownership moves a concrete origin."""
        var previous = self.value.take()
        self.value = replacement^
        return previous^


@fieldwise_init
struct ReferenceRefusal[T: Movable & Deinitable](Movable):
    """Physical refusal retains the original, uninstalled input."""

    var reason: MemoryError
    var initial: Self.T

    def take_initial(deinit self) -> Self.T:
        """Consume the refusal and transfer its unchanged original input."""
        return self.initial^


struct AtomicRef[T: Movable & Deinitable](Movable):
    """One retained mutable cell; callbacks under its gate must not reenter it.

    Inspection borrows T. Returned values own their data. Callback allocation
    behavior belongs to the application; the reference does not allocate when
    reading, replacing, or modifying admitted storage.
    """

    var _unsafe_cell: SharedSlot[_Cell[Self.T]]

    def __init__(out self, *, var unsafe_cell: SharedSlot[_Cell[Self.T]]):
        """Unsafe: transfer an owner of a fully initialized cell containing T.
        """
        self._unsafe_cell = unsafe_cell^

    @staticmethod
    def storage_bytes() -> Int:
        """Inline cell size, excluding slab metadata/padding and T-owned pointees.
        """
        return size_of[_Cell[Self.T]]()

    @staticmethod
    def storage_alignment() -> Int:
        """Alignment required by the actual lock/value cell."""
        return align_of[_Cell[Self.T]]()

    @staticmethod
    def prepare(
        memory: PreparedMemory, var initial: Self.T
    ) -> Outcome[Self, ReferenceRefusal[Self.T]]:
        """Admit backing or return the refusal with the original input unchanged.
        """
        var reservation: Reservation[_Cell[Self.T]]
        try:
            reservation = memory.reserve[_Cell[Self.T]]()
        except error:
            return Outcome[Self, ReferenceRefusal[Self.T]].failure(
                ReferenceRefusal[Self.T](error^, initial^)
            )
        var cell = reservation^.initialize(_Cell[Self.T](initial^)).share()
        return Outcome[Self, ReferenceRefusal[Self.T]].success(
            Self(unsafe_cell=cell^)
        )

    def try_clone(self) raises MemoryError -> Self:
        """Retain the same physical state; refusal leaves it unchanged."""
        return Self(unsafe_cell=self._unsafe_cell.try_clone())

    def with_now[
        B: Movable, Inspect: def(Self.T) -> B
    ](self, inspect: Inspect) -> B:
        """Borrow under the gate; the result cannot borrow the callback input.
        """
        var cell = self._unsafe_cell._unsafe_mut_pointer()
        var gate_scope = BlockingScopedLock(Pointer(to=cell[].gate))
        with gate_scope:
            return inspect(cell[].value.value())

    def modify_now[
        B: Movable, Update: def(Self.T) -> Tuple[B, Self.T]
    ](self, update: Update) -> B:
        """Compute and commit atomically, then destroy the old T outside the gate.
        """
        var cell = self._unsafe_cell._unsafe_mut_pointer()
        var gate_scope = BlockingScopedLock(Pointer(to=cell[].gate))
        var result: B
        var previous: Self.T
        with gate_scope:
            var (output, replacement) = update(cell[].value.value())
            result = output^
            previous = cell[].replace_locked(replacement^)
        _ = previous^
        return result^

    def try_modify_now[
        B: Movable,
        E: Movable & Deinitable,
        Update: def(Self.T) -> Outcome[Tuple[B, Self.T], E],
    ](self, update: Update,) -> Outcome[B, E]:
        """Leave installed state unchanged on expected callback failure."""
        var cell = self._unsafe_cell._unsafe_mut_pointer()
        var gate_scope = BlockingScopedLock(Pointer(to=cell[].gate))
        var result: B
        var previous: Self.T
        with gate_scope:
            var candidate = update(cell[].value.value())
            try:
                var (output, replacement) = candidate^.take()
                result = output^
                previous = cell[].replace_locked(replacement^)
            except error:
                return Outcome[B, E].failure(error^)
        _ = previous^
        return Outcome[B, E].success(result^)

    def modify_in_place_now[
        B: Movable, Update: def(mut Self.T) -> B
    ](self, update: Update) -> B:
        """Mutate existing storage under the gate, without rollback semantics.
        """
        var cell = self._unsafe_cell._unsafe_mut_pointer()
        var gate_scope = BlockingScopedLock(Pointer(to=cell[].gate))
        with gate_scope:
            return update(cell[].value.value())

    def replace_now(self, var replacement: Self.T) -> Self.T:
        """Install a prepared replacement and transfer the previous T to caller.
        """
        var cell = self._unsafe_cell._unsafe_mut_pointer()
        var gate_scope = BlockingScopedLock(Pointer(to=cell[].gate))
        with gate_scope:
            return cell[].replace_locked(replacement^)

    def set_with_now[Factory: def() -> Self.T](self, factory: Factory):
        """Run the factory before locking; retire the replaced value after unlock.
        """
        var replacement = factory()
        var previous = self.replace_now(replacement^)
        _ = previous^


comptime PreparedAtomicRef[T: Movable & Deinitable] = AtomicRef[T]


from ..core.computation import Effect, HasMemory, Exit
from ..core.outcome import FailureReason, Refusal


trait HasAtomicRef(HasMemory):
    """Select the shared typed cell from the current invocation's R."""

    comptime Value: Movable & Deinitable

    def reference(ref self) -> ref[self] AtomicRef[Self.Value]:
        ...


def _inspect_reference[
    R: HasAtomicRef,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    inspect: def(R.Value) thin -> Outcome[B, E],
](unused: NoneType, mut env: R) -> Outcome[B, E]:
    def apply(value: R.Value) -> Outcome[B, E]:
        return inspect(value)

    return env.reference().with_now(apply)


def inspect_reference[
    R: HasAtomicRef,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    inspect: def(R.Value) thin -> Outcome[B, E],
    on_memory: def(MemoryError) thin -> E,
](mut construction: PreparedMemory) -> Effect[B, E, R]:
    """Build a cold borrowed read; output refusal skips the inspection callback.
    """
    return Effect[B, E, R].leaf[
        NoneType, _inspect_reference[R, B, E, inspect], on_memory
    ](None, construction)


def _modify_reference[
    R: HasAtomicRef,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    update: def(R.Value) thin -> Outcome[Tuple[B, R.Value], E],
](unused: NoneType, mut env: R) -> Outcome[B, E]:
    def apply(value: R.Value) -> Outcome[Tuple[B, R.Value], E]:
        return update(value)

    return env.reference().try_modify_now(apply)


def modify_reference[
    R: HasAtomicRef,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    update: def(R.Value) thin -> Outcome[Tuple[B, R.Value], E],
    on_memory: def(MemoryError) thin -> E,
](mut construction: PreparedMemory) -> Effect[B, E, R]:
    """Atomically update R's cell; expected failure preserves installed state.
    """
    return Effect[B, E, R].leaf[
        NoneType, _modify_reference[R, B, E, update], on_memory
    ](None, construction)


def _make_reference[
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    initial: def(mut R) thin -> Outcome[T, E],
](unused: NoneType, mut env: R) -> Exit[AtomicRef[T], E]:
    var reservation: Reservation[_Cell[T]]
    try:
        reservation = env.memory().reserve[_Cell[T]]()
    except error:
        return Exit[AtomicRef[T], E].failure(
            FailureReason[E].refused(
                Refusal(error.requested, error.available, 0, error.code)
            )
        )
    try:
        var candidate = initial(env)
        var value = candidate^.take()
        var cell = reservation^.initialize(_Cell[T](value^)).share()
        return Exit[AtomicRef[T], E].success(AtomicRef[T](unsafe_cell=cell^))
    except error:
        return Exit[AtomicRef[T], E].failure(FailureReason[E].expected(error^))


def make_reference[
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    initial: def(mut R) thin -> Outcome[T, E],
    on_memory: def(MemoryError) thin -> E,
](mut construction: PreparedMemory) -> Effect[AtomicRef[T], E, R]:
    """Admit a new independent cell per run before invoking its initial factory.

    Physical refusal stays a structured runtime reason until the run boundary;
    an expected factory E remains the same E. No payload copying is required.
    """
    return Effect[AtomicRef[T], E, R].leaf_reason[
        NoneType, _make_reference[T, E, R, initial], on_memory
    ](None, construction)


def _set_reference[
    R: HasAtomicRef,
    E: Movable & Deinitable,
    factory: def(mut R) thin -> Outcome[R.Value, E],
](unused: NoneType, mut env: R) -> Outcome[NoneType, E]:
    try:
        var candidate = factory(env)
        var previous = env.reference().replace_now(candidate^.take())
        _ = previous^
        return Outcome[NoneType, E].success(None)
    except error:
        return Outcome[NoneType, E].failure(error^)


def set_reference_with[
    R: HasAtomicRef,
    E: Movable & Deinitable,
    factory: def(mut R) thin -> Outcome[R.Value, E],
    on_memory: def(MemoryError) thin -> E,
](mut construction: PreparedMemory) -> Effect[NoneType, E, R]:
    """Create the replacement through R before acquiring the selected cell gate.
    """
    return Effect[NoneType, E, R].leaf[
        NoneType, _set_reference[R, E, factory], on_memory
    ](None, construction)
