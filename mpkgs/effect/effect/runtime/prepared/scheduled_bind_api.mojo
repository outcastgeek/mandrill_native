"""Cold authoring and checked literal composition for scheduled successors."""

from ...core.computation import (
    Effect,
    CompositionRefusal,
    PreparedSyncDescription,
    StoredPreparedGraphDescription,
    _PreparedGraphRecipe,
)
from ...memory.layout import MemoryLayout
from ...memory.storage import (
    HasMemory,
    MemoryError,
    PreparedMemory,
    Reservation,
)
from ..max_cpu import HasMAXTaskProvider
from ..native_context import FutureFactory
from ..prepared_protocol import Description, PreparedGraphWitness
from .scheduled_bind import PreparedScheduledBind
from .scheduled_successor import _ScheduledInput


def scheduled_callback_recipe_layout[
    F: Movable & Deinitable,
    V: Movable & Deinitable,
]() -> MemoryLayout:
    """Actual preadmitted capture/value pair, independent of the future type."""
    return MemoryLayout.of[_ScheduledInput[F, V]]()


comptime ScheduledBind[
    D: Description,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & HasMAXTaskProvider & Deinitable,
    F: Movable & Deinitable,
    G: FutureFactory & Deinitable,
    project: def(R) thin raises MemoryError -> R,
    pool: def(R) thin raises MemoryError -> PreparedMemory,
    factory: def(var F, var D.Value) thin -> G,
    on_capacity: def(MemoryError) thin -> E,
] = PreparedScheduledBind[
    StoredPreparedGraphDescription[D],
    B,
    E,
    R,
    F,
    G,
    project,
    pool,
    factory,
    on_capacity,
]


comptime ReservedScheduledBind[
    A: Movable & Deinitable,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & HasMAXTaskProvider & Deinitable,
    F: Movable & Deinitable,
    G: FutureFactory & Deinitable,
    project: def(R) thin raises MemoryError -> R,
    pool: def(R) thin raises MemoryError -> PreparedMemory,
    factory: def(var F, var A) thin -> G,
    on_capacity: def(MemoryError) thin -> E,
] = PreparedScheduledBind[
    PreparedSyncDescription[A, E, R],
    B,
    E,
    R,
    F,
    G,
    project,
    pool,
    factory,
    on_capacity,
]


def bind_scheduled[
    L: Description,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & HasMAXTaskProvider & Deinitable,
    F: Movable & Deinitable,
    G: FutureFactory & Deinitable,
    project: def(R) thin raises MemoryError -> R,
    pool: def(R) thin raises MemoryError -> PreparedMemory,
    factory: def(var F, var L.Value) thin -> G,
    on_capacity: def(MemoryError) thin -> E,
](var left: L, var capture: F) -> PreparedScheduledBind[
    L, B, E, R, F, G, project, pool, factory, on_capacity
]:
    """Admit successor storage before L; build the native future only on success.
    """
    comptime Bound = PreparedScheduledBind[
        L, B, E, R, F, G, project, pool, factory, on_capacity
    ]
    Bound.audit_capture()
    return Bound(left^, capture^)


def scheduled_bind_recipe_layout[
    D: Description,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & HasMAXTaskProvider & Deinitable,
    F: Movable & Deinitable,
    G: FutureFactory & Deinitable,
    project: def(R) thin raises MemoryError -> R,
    pool: def(R) thin raises MemoryError -> PreparedMemory,
    factory: def(var F, var D.Value) thin -> G,
    on_capacity: def(MemoryError) thin -> E,
]() -> MemoryLayout:
    comptime assert (
        D.Error == E
    ), "scheduled bind predecessor error must equal E"
    comptime assert (
        D.Environment == R
    ), "scheduled bind predecessor environment must equal R"
    comptime Bound = ScheduledBind[
        D, B, E, R, F, G, project, pool, factory, on_capacity
    ]
    Bound.audit_capture()
    return MemoryLayout.of[_PreparedGraphRecipe[Bound]]()


def scheduled_bind_witness[
    D: Description,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & HasMAXTaskProvider & Deinitable,
    F: Movable & Deinitable,
    G: FutureFactory & Deinitable,
    project: def(R) thin raises MemoryError -> R,
    pool: def(R) thin raises MemoryError -> PreparedMemory,
    factory: def(var F, var D.Value) thin -> G,
    on_capacity: def(MemoryError) thin -> E,
]() -> PreparedGraphWitness[
    ScheduledBind[D, B, E, R, F, G, project, pool, factory, on_capacity]
]:
    comptime assert (
        D.Error == E
    ), "scheduled bind predecessor error must equal E"
    comptime assert (
        D.Environment == R
    ), "scheduled bind predecessor environment must equal R"
    comptime Bound = ScheduledBind[
        D, B, E, R, F, G, project, pool, factory, on_capacity
    ]
    Bound.audit_capture()
    return PreparedGraphWitness[Bound]()


def try_bind_stored_scheduled[
    A: Movable & Deinitable,
    D: Description,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & HasMAXTaskProvider & Deinitable,
    F: Movable & Deinitable,
    G: FutureFactory & Deinitable,
    composite_pool: def(R) thin raises MemoryError -> PreparedMemory,
    project: def(R) thin raises MemoryError -> R,
    pool: def(R) thin raises MemoryError -> PreparedMemory,
    factory: def(var F, var D.Value) thin -> G,
    on_capacity: def(MemoryError) thin -> E,
    on_consumed: def() thin -> E,
](
    var source: Effect[A, E, R],
    witness: PreparedGraphWitness[D],
    environment: R,
    var capture: F,
) raises CompositionRefusal[Effect[A, E, R]] -> Effect[B, E, R]:
    """Check identity before selecting storage, then reserve before transfer."""
    comptime assert (
        D.Value == A
    ), "scheduled bind predecessor value must equal A"
    comptime assert (
        D.Error == E
    ), "scheduled bind predecessor error must equal E"
    comptime assert (
        D.Environment == R
    ), "scheduled bind predecessor environment must equal R"
    comptime Source = Effect[A, E, R]
    comptime Result = Effect[B, E, R]
    comptime Bound = ScheduledBind[
        D, B, E, R, F, G, project, pool, factory, on_capacity
    ]
    Result.audit_capture()
    Bound.audit_capture()
    var refusal = source._prepared_graph_refusal[D]()
    if refusal:
        var error = refusal.take()
        raise CompositionRefusal[Source](error^, source^)
    var reservation: Reservation[_PreparedGraphRecipe[Bound]]
    try:
        var memory = composite_pool(environment)
        reservation = memory.reserve[_PreparedGraphRecipe[Bound]]()
    except error:
        raise CompositionRefusal[Source](error^, source^)
    var predecessor = source^.into_prepared_graph_with_witness[D](witness)
    return Result._install_prepared_graph[Bound, on_consumed](
        reservation^, Bound(predecessor^, capture^), on_capacity
    )


def try_bind_reserved_scheduled_in[
    A: Movable & Deinitable,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & HasMAXTaskProvider & Deinitable,
    F: Movable & Deinitable,
    G: FutureFactory & Deinitable,
    composite_pool: def(R) thin raises MemoryError -> PreparedMemory,
    project: def(R) thin raises MemoryError -> R,
    pool: def(R) thin raises MemoryError -> PreparedMemory,
    factory: def(var F, var A) thin -> G,
    on_capacity: def(MemoryError) thin -> E,
    on_consumed: def() thin -> E,
](
    var source: Effect[A, E, R],
    environment: R,
    var capture: F,
) raises CompositionRefusal[Effect[A, E, R]] -> Effect[B, E, R]:
    """Bind a reserved leaf without starting it or constructing its future.

    Lower the resulting literal using the exact Bound witness through the
    standard into_prepared_graph_with_witness interpreter boundary.
    """
    comptime Source = Effect[A, E, R]
    comptime Result = Effect[B, E, R]
    comptime Bound = ReservedScheduledBind[
        A, B, E, R, F, G, project, pool, factory, on_capacity
    ]
    Result.audit_capture()
    Bound.audit_capture()
    var refusal = source._prepared_sync_refusal()
    if refusal:
        var error = refusal.take()
        raise CompositionRefusal[Source](error^, source^)
    var reservation: Reservation[_PreparedGraphRecipe[Bound]]
    try:
        var memory = composite_pool(environment)
        reservation = memory.reserve[_PreparedGraphRecipe[Bound]]()
    except error:
        raise CompositionRefusal[Source](error^, source^)
    var predecessor = source^.into_prepared_sync()
    return Result._install_prepared_graph[Bound, on_consumed](
        reservation^, Bound(predecessor^, capture^), on_capacity
    )


def reserved_scheduled_bind_recipe_layout[
    A: Movable & Deinitable,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & HasMAXTaskProvider & Deinitable,
    F: Movable & Deinitable,
    G: FutureFactory & Deinitable,
    project: def(R) thin raises MemoryError -> R,
    pool: def(R) thin raises MemoryError -> PreparedMemory,
    factory: def(var F, var A) thin -> G,
    on_capacity: def(MemoryError) thin -> E,
]() -> MemoryLayout:
    comptime Bound = ReservedScheduledBind[
        A, B, E, R, F, G, project, pool, factory, on_capacity
    ]
    Bound.audit_capture()
    return MemoryLayout.of[_PreparedGraphRecipe[Bound]]()


def reserved_scheduled_bind_witness[
    A: Movable & Deinitable,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & HasMAXTaskProvider & Deinitable,
    F: Movable & Deinitable,
    G: FutureFactory & Deinitable,
    project: def(R) thin raises MemoryError -> R,
    pool: def(R) thin raises MemoryError -> PreparedMemory,
    factory: def(var F, var A) thin -> G,
    on_capacity: def(MemoryError) thin -> E,
]() -> PreparedGraphWitness[
    ReservedScheduledBind[A, B, E, R, F, G, project, pool, factory, on_capacity]
]:
    comptime Bound = ReservedScheduledBind[
        A, B, E, R, F, G, project, pool, factory, on_capacity
    ]
    Bound.audit_capture()
    return PreparedGraphWitness[Bound]()
