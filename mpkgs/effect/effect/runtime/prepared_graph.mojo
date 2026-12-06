"""Prepared descriptor authoring and lowering through the Effect cursor."""
from .prepared_protocol import (
    Description,
    PreparedGraphWitness,
    Ready,
    Then,
    _ThenOperation,
)
from ..core.capture import require_owned_capture
from ..core.computation import (
    Effect,
    Exit,
    EffectConstruction,
    StoredPreparedGraphDescription,
    _PreparedGraphRecipe,
)
from ..core.outcome import Outcome, CleanupCustody
from ..memory.storage import HasMemory, PreparedMemory, MemoryError, SlotLease
from .prepared_bind import PreparedSyncBind
from .prepared_then_bind import PreparedThenBind
from .prepared_blocking import PreparedBlocking
from .prepared import (
    OwnedBlocking,
    ReservedBlocking,
    RetiringReservedBlocking,
    blocking_reserved,
    unsafe_retiring_blocking_reserved,
    BlockingBind,
    RetiringBlockingBind,
    bind_blocking,
    unsafe_bind_blocking_retiring,
    blocking_bind_recipe_layout,
    blocking_bind_witness,
    try_bind_stored_blocking,
    unsafe_try_bind_stored_blocking_retiring,
    PreparedScheduledBind,
    ScheduledBind,
    ReservedScheduledBind,
    bind_scheduled,
    scheduled_bind_recipe_layout,
    scheduled_bind_witness,
    try_bind_stored_scheduled,
    try_bind_reserved_scheduled_in,
    reserved_scheduled_bind_recipe_layout,
    reserved_scheduled_bind_witness,
    scheduled_callback_recipe_layout,
)
from .max_cpu import HasMAXBlockingProvider
from .parallel import ParallelJob, ParallelReport
from std.collections import Array
from ..memory.layout import MemoryLayout


def lower_recipe_layout[D: Description]() -> MemoryLayout:
    """Maximum cell geometry of lower's three construction reservations.

    The description already owns its captures. Provider inventories and
    descriptor-specific admission requirements remain separately selected.
    """
    from ..core.computation import (
        _Node,
        _StoredPendingCapture,
        _PreparedGraphOperation,
    )

    comptime Stored = StoredPreparedGraphDescription[D]
    comptime Operation = _PreparedGraphOperation[D]
    return (
        MemoryLayout.of[_PreparedGraphRecipe[D]]()
        .maximum(MemoryLayout.of[_Node[D.Environment]]())
        .maximum(
            MemoryLayout.of[
                _StoredPendingCapture[Stored, Operation, D.Error, D.Environment]
            ]()
        )
    )


def lower_recipe_slots() -> Int:
    """One description, one owned pending capture and one graph node."""
    return 3


def ready[
    C: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    apply: def(var C, mut R) thin -> Exit[A, E],
](var capture: C) -> Ready[C, A, E, R, apply]:
    require_owned_capture[C]()
    return Ready[C, A, E, R, apply](capture^)


def then[
    L: Description,
    N: Description,
    F: Movable & Deinitable,
    factory: def(var F, var L.Value) thin -> N,
](var left: L, var capture: F) -> Then[L, N, F, factory]:
    _ThenOperation[L, N, F, factory].audit_capture()
    return Then[L, N, F, factory](left^, capture^)


def bind_sync[
    L: Description,
    B: Movable & Deinitable,
    F: Movable & Deinitable,
    G: Movable & Deinitable,
    select: def(L.Environment) thin raises MemoryError -> PreparedMemory,
    factory: def(var F, var L.Value) thin -> G,
    invoke: def(G, mut L.Environment) thin -> Outcome[B, L.Error],
    on_capacity: def(MemoryError) thin -> L.Error,
](var left: L, var capture: F) -> PreparedSyncBind[
    L, B, F, G, select, factory, invoke, on_capacity
]:
    """Author a dependent callback through the same admitted Then sequence."""
    comptime Bound = PreparedSyncBind[
        L, B, F, G, select, factory, invoke, on_capacity
    ]
    Bound.audit_capture()
    return Bound(left^, capture^)


def bind_then[
    L: Description,
    N: Description,
    F: Movable & Deinitable,
    select: def(N.Environment) thin raises MemoryError -> PreparedMemory,
    factory: def(var F, var L.Value) thin -> N,
    on_capacity: def(MemoryError) thin -> N.Error,
](var left: L, var capture: F) -> PreparedThenBind[
    L, N, F, select, factory, on_capacity
]:
    """Author a dependent prepared successor through the admitted Then sequence.
    """
    comptime Bound = PreparedThenBind[L, N, F, select, factory, on_capacity]
    Bound.audit_capture()
    return Bound(left^, capture^)


def blocking[
    C: Movable & Deinitable,
    J: ParallelJob,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & HasMAXBlockingProvider,
    prepare: def(var C, R) thin -> J,
    finish: def(var SlotLease[Array[J, 1]], ParallelReport) thin -> Outcome[
        B, E
    ],
    cleanup: def(
        mut SlotLease[Array[J, 1]], ParallelReport
    ) thin -> CleanupCustody[E],
](var capture: C) -> PreparedBlocking[C, J, B, E, R, prepare, finish, cleanup]:
    """Author an owned blocking job for the selected MAX provider."""
    comptime Bound = PreparedBlocking[C, J, B, E, R, prepare, finish, cleanup]
    Bound.audit_capture()
    return Bound(capture^)


def lower[
    D: Description
](
    var description: D, construction: EffectConstruction[D.Error, D.Environment]
) -> Effect[D.Value, D.Error, D.Environment]:
    require_owned_capture[D]()
    try:
        var owner = (
            construction.memory()
            .reserve[_PreparedGraphRecipe[D]]()
            .initialize(_PreparedGraphRecipe[D](description^, None))
            ._unsafe_erase()
        )
        var stored = StoredPreparedGraphDescription[D](unsafe_owner=owner^)
        return stored^.lower(construction)
    except error:
        return Effect[D.Value, D.Error, D.Environment].refused(
            error^, construction._on_memory
        )
