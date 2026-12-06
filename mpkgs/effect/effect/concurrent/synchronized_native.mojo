"""Native update factories using the existing synchronized graph transaction."""
from .synchronized_ref import Snapshot, SynchronizedRefError
from .synchronized_effect import HasSynchronizedRef, modify_synchronized_ref
from ..core.computation import Effect
from ..core.outcome import Outcome
from ..memory.storage import PreparedMemory, MemoryError
from ..runtime.native_context import FutureFactory


def _expected[E: Movable & Deinitable](unused: NoneType, var error: E) -> E:
    return error^


def _update[
    R: HasSynchronizedRef,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    C: FutureFactory & Deinitable,
    factory: def(var Snapshot[R.Value], mut R) thin -> C,
    on_memory: def(MemoryError) thin -> E,
](var snapshot: Snapshot[R.Value], mut environment: R) -> Effect[
    Tuple[B, R.Value], E, R
] where (C.Environment == R) where (C.Value == Outcome[Tuple[B, R.Value], E]):
    var native = factory(snapshot^, environment)
    return Effect[Tuple[B, R.Value], E, R].try_future[
        C, E, NoneType, _expected[E], on_memory
    ](native^, None, environment.memory())


def modify_synchronized_ref_native[
    R: HasSynchronizedRef,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    C: FutureFactory & Deinitable,
    factory: def(var Snapshot[R.Value], mut R) thin -> C,
    on_error: def(SynchronizedRefError) thin -> E,
    on_memory: def(MemoryError) thin -> E,
](mut construction: PreparedMemory) -> Effect[B, E, R] where (
    C.Environment == R
) where (C.Value == Outcome[Tuple[B, R.Value], E]):
    """Admit the candidate and writer before entering the snapshot factory.

    The canonical native adapter admits native controls before calling make,
    retains the typed factory through native join and preserves expected E.
    The enclosing graph transaction holds the writer through that settlement;
    only successful, uninterrupted completion installs the returned value.
    """
    return modify_synchronized_ref[
        R, B, E, _update[R, B, E, C, factory, on_memory], on_error, on_memory
    ](construction)
