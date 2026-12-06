"""Inferred resource authoring through the existing Effect and scope operators."""
from ..core.computation import Effect, EffectConstruction, HasMemory
from ..core.outcome import FailureReason
from ..memory.storage import MemoryError, PreparedMemory
from ..scope.execution import PreparedScopedExecution
from ..scope.layer import Layer, provide_layer as _provide_layer
from ..scope.finalization import (
    ensuring as _ensuring,
    on_interrupt as _on_interrupt,
)
from ..scope.scoped import scoped_with_storage
from ..scope.shared import SharedScope


def provide_some[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    Inner: HasMemory & Deinitable,
    Outer: HasMemory & Deinitable,
    C: Movable & Deinitable,
    //,
    project: def(C, Outer) thin raises MemoryError -> Inner,
](
    construction: EffectConstruction[E, Outer],
    var program: Effect[A, E, Inner],
    var capture: C,
) -> Effect[A, E, Outer]:
    """Infer both environments and capture; retain the existing owning projection.
    """
    return program^.provide_some_with_storage[C, Outer, project](
        construction, capture^
    )


def provide_layer[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    I: HasMemory & Deinitable,
    O: HasMemory & Deinitable,
    //,
    on_memory: def(MemoryError) thin -> E,
    wrong_memory: def() thin -> E,
](
    var layer: Layer[I, E, O],
    var program: Effect[A, E, O],
    mut storage: PreparedMemory,
    registration_capacity: Int = Int.max,
) -> Effect[A, E, I]:
    """Infer service roles while preserving scoped layer construction and release.
    """
    return _provide_layer[A, E, I, O, on_memory, wrong_memory](
        layer^, program^, storage, registration_capacity
    )


def scoped[
    C: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    //,
    make: def(C, SharedScope[E], mut R) thin raises FailureReason[E] -> Effect[
        A, E, R
    ],
](
    construction: EffectConstruction[E, R],
    var capture: C,
    registration_capacity: Int,
    var execution: Optional[PreparedScopedExecution[E]] = None,
) -> Effect[A, E, R]:
    """Infer the factory roles and use the existing per-run shared scope."""
    return scoped_with_storage[C, A, E, R, make](
        construction, capture^, registration_capacity, execution^
    )


def ensuring[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    //,
    on_memory: def(MemoryError) thin -> E,
](
    var body: Effect[A, E, R],
    var cleanup: Effect[NoneType, E, R],
    mut storage: PreparedMemory,
) -> Effect[A, E, R]:
    """Infer the common environment and run the existing protected cleanup."""
    return _ensuring[A, E, R, on_memory](body^, cleanup^, storage)


def on_interrupt[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    //,
    on_memory: def(MemoryError) thin -> E,
](
    var body: Effect[A, E, R],
    var cleanup: Effect[NoneType, E, R],
    mut storage: PreparedMemory,
) -> Effect[A, E, R]:
    """Infer cleanup roles while preserving interruption-only finalization."""
    return _on_interrupt[A, E, R, on_memory](body^, cleanup^, storage)


def uninterruptible[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    //,
](
    construction: EffectConstruction[E, R], var program: Effect[A, E, R]
) -> Effect[A, E, R]:
    """Infer the source roles and preserve the existing cancellation mask."""
    return program^.uninterruptible_with_storage(construction)
