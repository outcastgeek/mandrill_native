"""Inferred Effect roles over the existing serial and MAX traversal operators."""
from std.collections import Array
from ..core.computation import (
    Effect,
    EffectConstruction,
    EffectIterator,
    HasMemory,
)
from ..core.sequential import for_each_sequential as _walk
from ..memory.storage import PreparedMemory, MemoryError, SharedSlot
from ..memory.buffer import PreparedValues
from ..runtime.max_cpu import HasMAXTaskProvider
from ..runtime.shared_fork import HasTaskEnvironment
from ..runtime.parallel import PositiveWidth
from ..runtime.effect_race import race_effects_with_storage
from ..runtime.traversal.api import (
    all_concurrent as _all_concurrent,
    all_concurrent_shared as _all_concurrent_shared,
    for_each_concurrent as _for_each_concurrent,
    for_each_concurrent_shared as _for_each_concurrent_shared,
    for_each_concurrent_queue as _for_each_concurrent_queue,
)
from ..scope.execution import PreparedScopedExecution
from ..scope.shared import SharedScope


def race[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasTaskEnvironment & HasMAXTaskProvider & Deinitable,
    //,
](
    construction: EffectConstruction[E, R],
    scope: SharedScope[E],
    var left: Effect[A, E, R],
    var right: Effect[A, E, R],
) -> Effect[A, E, R]:
    """Infer roles from the two recipes; preserve existing loser settlement."""
    return race_effects_with_storage(construction, scope, left^, right^)


def all[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    count: Int,
    //,
    on_memory: def(MemoryError) thin -> E,
](
    var programs: Array[Effect[A, E, R], count], mut storage: PreparedMemory
) -> Effect[Array[A, count], E, R]:
    """Infer result, error, environment and count from the inert descriptions.
    """
    return Effect[A, E, R].all[on_memory=on_memory](programs^, storage)


def for_each[
    T: Copyable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    count: Int,
    //,
    body: def(var T, mut R) thin -> Effect[A, E, R],
    on_memory: def(MemoryError) thin -> E,
](var values: Array[T, count], mut storage: PreparedMemory) -> Effect[
    Array[A, count], E, R
]:
    """Infer callback roles and delegate ordered lazy fixed-input traversal."""
    return Effect[A, E, R].for_each[body=body, on_memory=on_memory](
        values^, storage
    )


def for_each_sequential[
    C: Movable & Deinitable,
    It: EffectIterator,
    E: Movable & Deinitable,
    R: HasMemory,
    //,
    factory: def(C, R) thin -> It,
    body: def(C, var It.Item, mut R) thin -> Effect[NoneType, E, R],
    on_memory: def(MemoryError) thin -> E,
](var capture: C, mut storage: PreparedMemory) -> Effect[NoneType, E, R]:
    """Infer producer and callback roles for fresh ordered owned iterators."""
    return _walk[C, It, E, R, factory, body, on_memory](capture^, storage)


def all_concurrent[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & HasMAXTaskProvider & Deinitable,
    //,
    project: def(R) thin raises MemoryError -> R,
](
    construction: EffectConstruction[E, R],
    execution: PreparedScopedExecution[E],
    width: PositiveWidth,
    var programs: PreparedValues[Effect[A, E, R]],
) -> Effect[PreparedValues[A], E, R]:
    return _all_concurrent[A, E, R, project](
        construction, execution, width, programs^
    )


def all_concurrent_shared[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & HasMAXTaskProvider & Deinitable,
    //,
    project: def(R) thin raises MemoryError -> R,
](
    construction: EffectConstruction[E, R],
    execution: PreparedScopedExecution[E],
    width: PositiveWidth,
    var programs: SharedSlot[PreparedValues[Effect[A, E, R]]],
) -> Effect[PreparedValues[A], E, R]:
    return _all_concurrent_shared[A, E, R, project](
        construction, execution, width, programs^
    )


def for_each_concurrent[
    T: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & HasMAXTaskProvider & Deinitable,
    C: Movable & Deinitable,
    //,
    transform: def(C, T, EffectConstruction[E, R]) thin -> Effect[A, E, R],
    project: def(R) thin raises MemoryError -> R,
](
    construction: EffectConstruction[E, R],
    execution: PreparedScopedExecution[E],
    width: PositiveWidth,
    var values: PreparedValues[T],
    var capture: C,
) -> Effect[PreparedValues[A], E, R]:
    """Supply callback names only; collection and callback infer every role."""
    return _for_each_concurrent[T, A, E, R, C, transform, project](
        construction, execution, width, values^, capture^
    )


def for_each_concurrent_shared[
    T: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & HasMAXTaskProvider & Deinitable,
    C: Movable & Deinitable,
    //,
    transform: def(C, T, EffectConstruction[E, R]) thin -> Effect[A, E, R],
    project: def(R) thin raises MemoryError -> R,
](
    construction: EffectConstruction[E, R],
    execution: PreparedScopedExecution[E],
    width: PositiveWidth,
    var values: SharedSlot[PreparedValues[T]],
    var capture: C,
) -> Effect[PreparedValues[A], E, R]:
    return _for_each_concurrent_shared[T, A, E, R, C, transform, project](
        construction, execution, width, values^, capture^
    )


def for_each_concurrent_queue[
    It: EffectIterator,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & HasMAXTaskProvider & Deinitable,
    C: Movable & Deinitable,
    //,
    transform: def(C, var It.Item, EffectConstruction[E, R]) thin -> Effect[
        A, E, R
    ],
    project: def(R) thin raises MemoryError -> R,
](
    construction: EffectConstruction[E, R],
    execution: PreparedScopedExecution[E],
    width: PositiveWidth,
    count: Int,
    var iterator: It,
    var capture: C,
) -> Effect[PreparedValues[A], E, R]:
    return _for_each_concurrent_queue[It, A, E, R, C, transform, project](
        construction, execution, width, count, iterator^, capture^
    )
