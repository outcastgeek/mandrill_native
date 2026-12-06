"""Typed dependent blocking descriptions and checked stored-graph composition."""

from ...core.capture import require_owned_capture
from ...core.computation import (
    Effect,
    CompositionRefusal,
    StoredPreparedGraphDescription,
    _PreparedGraphRecipe,
)
from ...core.outcome import Outcome
from ...memory.layout import MemoryLayout
from ...memory.storage import (
    HasMemory,
    MemoryError,
    PreparedMemory,
    Reservation,
)
from ..max_cpu import HasMAXBlockingProvider
from ..prepared_protocol import Description, PreparedGraphWitness
from .blocking_bind import PreparedBlockingBind


comptime BlockingBind[
    D: Description,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & HasMAXBlockingProvider & Deinitable,
    F: Movable & Deinitable,
    G: Movable & Deinitable,
    project: def(R) thin raises MemoryError -> R,
    callback_pool: def(R) thin raises MemoryError -> PreparedMemory,
    factory: def(var F, var D.Value) thin -> G,
    invoke: def(G, mut R) thin -> Outcome[B, E],
    on_capacity: def(MemoryError) thin -> E,
] = PreparedBlockingBind[
    StoredPreparedGraphDescription[D],
    B,
    E,
    R,
    F,
    G,
    project,
    callback_pool,
    factory,
    invoke,
    on_capacity,
    False,
]


comptime RetiringBlockingBind[
    D: Description,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & HasMAXBlockingProvider & Deinitable,
    F: Movable & Deinitable,
    G: Movable & Deinitable,
    project: def(R) thin raises MemoryError -> R,
    callback_pool: def(R) thin raises MemoryError -> PreparedMemory,
    factory: def(var F, var D.Value) thin -> G,
    invoke: def(G, mut R) thin -> Outcome[B, E],
    on_capacity: def(MemoryError) thin -> E,
] = PreparedBlockingBind[
    StoredPreparedGraphDescription[D],
    B,
    E,
    R,
    F,
    G,
    project,
    callback_pool,
    factory,
    invoke,
    on_capacity,
    True,
]


def bind_blocking[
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
](var left: L, var capture: F) -> PreparedBlockingBind[
    L, B, E, R, F, G, project, pool, factory, invoke, on_capacity, False
]:
    """Describe a dependent callback whose storage is admitted before L runs."""
    comptime assert L.Error == E, "prepared blocking errors must match"
    comptime assert (
        L.Environment == R
    ), "prepared blocking environments must match"
    require_owned_capture[F]()
    comptime Bound = PreparedBlockingBind[
        L, B, E, R, F, G, project, pool, factory, invoke, on_capacity, False
    ]
    Bound.audit_capture()
    return Bound(left^, capture^)


def unsafe_bind_blocking_retiring[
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
](var left: L, var capture: F) -> PreparedBlockingBind[
    L, B, E, R, F, G, project, pool, factory, invoke, on_capacity, True
]:
    """Describe a callback that cannot escape its retiring worker authority.

    The caller guarantees that incoming owners survive worker teardown, and
    neither the result nor side effects depend on the retired projected R cell.
    """
    comptime Bound = PreparedBlockingBind[
        L, B, E, R, F, G, project, pool, factory, invoke, on_capacity, True
    ]
    Bound.audit_capture()
    return Bound(left^, capture^)


def blocking_bind_recipe_layout[
    D: Description,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & HasMAXBlockingProvider & Deinitable,
    F: Movable & Deinitable,
    G: Movable & Deinitable,
    project: def(R) thin raises MemoryError -> R,
    callback_pool: def(R) thin raises MemoryError -> PreparedMemory,
    factory: def(var F, var D.Value) thin -> G,
    invoke: def(G, mut R) thin -> Outcome[B, E],
    on_capacity: def(MemoryError) thin -> E,
    retiring: Bool = False,
]() -> MemoryLayout:
    """Exact stored composite cell geometry; no callback or selector runs."""
    comptime assert D.Error == E, "blocking bind predecessor error must equal E"
    comptime assert (
        D.Environment == R
    ), "blocking bind predecessor environment must equal R"
    comptime Bound = PreparedBlockingBind[
        StoredPreparedGraphDescription[D],
        B,
        E,
        R,
        F,
        G,
        project,
        callback_pool,
        factory,
        invoke,
        on_capacity,
        retiring,
    ]
    Bound.audit_capture()
    return MemoryLayout.of[_PreparedGraphRecipe[Bound]]()


def blocking_bind_witness[
    D: Description,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & HasMAXBlockingProvider & Deinitable,
    F: Movable & Deinitable,
    G: Movable & Deinitable,
    project: def(R) thin raises MemoryError -> R,
    callback_pool: def(R) thin raises MemoryError -> PreparedMemory,
    factory: def(var F, var D.Value) thin -> G,
    invoke: def(G, mut R) thin -> Outcome[B, E],
    on_capacity: def(MemoryError) thin -> E,
    retiring: Bool = False,
]() -> PreparedGraphWitness[
    PreparedBlockingBind[
        StoredPreparedGraphDescription[D],
        B,
        E,
        R,
        F,
        G,
        project,
        callback_pool,
        factory,
        invoke,
        on_capacity,
        retiring,
    ]
]:
    comptime assert D.Error == E, "blocking bind predecessor error must equal E"
    comptime assert (
        D.Environment == R
    ), "blocking bind predecessor environment must equal R"
    comptime Bound = PreparedBlockingBind[
        StoredPreparedGraphDescription[D],
        B,
        E,
        R,
        F,
        G,
        project,
        callback_pool,
        factory,
        invoke,
        on_capacity,
        retiring,
    ]
    Bound.audit_capture()
    return PreparedGraphWitness[Bound]()


def _try_bind_stored_blocking[
    A: Movable & Deinitable,
    D: Description,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & HasMAXBlockingProvider & Deinitable,
    F: Movable & Deinitable,
    G: Movable & Deinitable,
    composite_pool: def(R) thin raises MemoryError -> PreparedMemory,
    project: def(R) thin raises MemoryError -> R,
    callback_pool: def(R) thin raises MemoryError -> PreparedMemory,
    factory: def(var F, var D.Value) thin -> G,
    invoke: def(G, mut R) thin -> Outcome[B, E],
    on_capacity: def(MemoryError) thin -> E,
    on_consumed: def() thin -> E,
    retiring: Bool,
](
    var source: Effect[A, E, R],
    witness: PreparedGraphWitness[D],
    environment: R,
    var capture: F,
) raises CompositionRefusal[Effect[A, E, R]] -> Effect[B, E, R]:
    comptime assert D.Value == A, "blocking bind predecessor value must equal A"
    comptime assert D.Error == E, "blocking bind predecessor error must equal E"
    comptime assert (
        D.Environment == R
    ), "blocking bind predecessor environment must equal R"
    comptime Source = Effect[A, E, R]
    comptime Result = Effect[B, E, R]
    comptime Bound = PreparedBlockingBind[
        StoredPreparedGraphDescription[D],
        B,
        E,
        R,
        F,
        G,
        project,
        callback_pool,
        factory,
        invoke,
        on_capacity,
        retiring,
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


def try_bind_stored_blocking[
    A: Movable & Deinitable,
    D: Description,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & HasMAXBlockingProvider & Deinitable,
    F: Movable & Deinitable,
    G: Movable & Deinitable,
    composite_pool: def(R) thin raises MemoryError -> PreparedMemory,
    project: def(R) thin raises MemoryError -> R,
    callback_pool: def(R) thin raises MemoryError -> PreparedMemory,
    factory: def(var F, var D.Value) thin -> G,
    invoke: def(G, mut R) thin -> Outcome[B, E],
    on_capacity: def(MemoryError) thin -> E,
    on_consumed: def() thin -> E,
](
    var source: Effect[A, E, R],
    witness: PreparedGraphWitness[D],
    environment: R,
    var capture: F,
) raises CompositionRefusal[Effect[A, E, R]] -> Effect[B, E, R]:
    """Reserve a composite before transferring the witnessed source graph."""
    return _try_bind_stored_blocking[
        A,
        D,
        B,
        E,
        R,
        F,
        G,
        composite_pool,
        project,
        callback_pool,
        factory,
        invoke,
        on_capacity,
        on_consumed,
        False,
    ](source^, witness, environment, capture^)


def unsafe_try_bind_stored_blocking_retiring[
    A: Movable & Deinitable,
    D: Description,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & HasMAXBlockingProvider & Deinitable,
    F: Movable & Deinitable,
    G: Movable & Deinitable,
    composite_pool: def(R) thin raises MemoryError -> PreparedMemory,
    project: def(R) thin raises MemoryError -> R,
    callback_pool: def(R) thin raises MemoryError -> PreparedMemory,
    factory: def(var F, var D.Value) thin -> G,
    invoke: def(G, mut R) thin -> Outcome[B, E],
    on_capacity: def(MemoryError) thin -> E,
    on_consumed: def() thin -> E,
](
    var source: Effect[A, E, R],
    witness: PreparedGraphWitness[D],
    environment: R,
    var capture: F,
) raises CompositionRefusal[Effect[A, E, R]] -> Effect[B, E, R]:
    """Checked stored bind under the retiring callback non-escape contract."""
    return _try_bind_stored_blocking[
        A,
        D,
        B,
        E,
        R,
        F,
        G,
        composite_pool,
        project,
        callback_pool,
        factory,
        invoke,
        on_capacity,
        on_consumed,
        True,
    ](source^, witness, environment, capture^)
