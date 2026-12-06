"""Runtime-length bounded MAX traversal over owned or shared finite sources."""
from ...core.capture import require_owned_capture
from ...core.computation import (
    Effect,
    EffectConstruction,
    EffectIterator,
    HasMemory,
)
from ...memory.storage import SharedSlot, MemoryError
from ...memory.buffer import PreparedValues
from ...scope.execution import PreparedScopedExecution
from ..max_cpu import HasMAXTaskProvider
from ..parallel import PositiveWidth
from .source import _Programs, _Values, _Queue
from .coordinator import concurrent


def all_concurrent[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & HasMAXTaskProvider & Deinitable,
    project: def(R) thin raises MemoryError -> R,
](
    construction: EffectConstruction[E, R],
    execution: PreparedScopedExecution[E],
    width: PositiveWidth,
    var programs: PreparedValues[Effect[A, E, R]],
) -> Effect[PreparedValues[A], E, R]:
    """Share owned descriptions once; results preserve input index order."""
    require_owned_capture[A]()
    require_owned_capture[E]()
    require_owned_capture[R]()
    try:
        var owner = (
            construction.memory()
            .reserve[PreparedValues[Effect[A, E, R]]]()
            .initialize(programs^)
            .share()
        )
        return concurrent[_Programs[A, E, R], project](
            construction, execution, width, _Programs[A, E, R](owner^)
        )
    except error:
        return Effect[PreparedValues[A], E, R].construction_refused(
            construction, error^
        )


def all_concurrent_shared[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & HasMAXTaskProvider & Deinitable,
    project: def(R) thin raises MemoryError -> R,
](
    construction: EffectConstruction[E, R],
    execution: PreparedScopedExecution[E],
    width: PositiveWidth,
    var programs: SharedSlot[PreparedValues[Effect[A, E, R]]],
) -> Effect[PreparedValues[A], E, R]:
    """Retain an existing immutable description allocation without copying it.
    """
    require_owned_capture[A]()
    require_owned_capture[E]()
    require_owned_capture[R]()
    return concurrent[_Programs[A, E, R], project](
        construction, execution, width, _Programs[A, E, R](programs^)
    )


def for_each_concurrent[
    T: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & HasMAXTaskProvider & Deinitable,
    C: Movable & Deinitable,
    transform: def(C, T, EffectConstruction[E, R]) thin -> Effect[A, E, R],
    project: def(R) thin raises MemoryError -> R,
](
    construction: EffectConstruction[E, R],
    execution: PreparedScopedExecution[E],
    width: PositiveWidth,
    var values: PreparedValues[T],
    var capture: C,
) -> Effect[PreparedValues[A], E, R]:
    """Borrow each immutable input on a worker; no input or output Clone bound.
    """
    require_owned_capture[T]()
    require_owned_capture[C]()
    require_owned_capture[A]()
    require_owned_capture[E]()
    require_owned_capture[R]()
    try:
        var owner = (
            construction.memory()
            .reserve[PreparedValues[T]]()
            .initialize(values^)
            .share()
        )
        return for_each_concurrent_shared[T, A, E, R, C, transform, project](
            construction, execution, width, owner^, capture^
        )
    except error:
        return Effect[PreparedValues[A], E, R].construction_refused(
            construction, error^
        )


def for_each_concurrent_shared[
    T: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & HasMAXTaskProvider & Deinitable,
    C: Movable & Deinitable,
    transform: def(C, T, EffectConstruction[E, R]) thin -> Effect[A, E, R],
    project: def(R) thin raises MemoryError -> R,
](
    construction: EffectConstruction[E, R],
    execution: PreparedScopedExecution[E],
    width: PositiveWidth,
    var values: SharedSlot[PreparedValues[T]],
    var capture: C,
) -> Effect[PreparedValues[A], E, R]:
    """Reuse the input allocation and lazily invoke transforms outside locks."""
    require_owned_capture[T]()
    require_owned_capture[C]()
    require_owned_capture[A]()
    require_owned_capture[E]()
    require_owned_capture[R]()
    comptime Source = _Values[T, A, E, R, C, transform]
    try:
        var owner = (
            construction.memory().reserve[C]().initialize(capture^).share()
        )
        return concurrent[Source, project](
            construction, execution, width, Source(values^, owner^)
        )
    except error:
        return Effect[PreparedValues[A], E, R].construction_refused(
            construction, error^
        )


def for_each_concurrent_queue[
    It: EffectIterator,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & HasMAXTaskProvider & Deinitable,
    C: Movable & Deinitable,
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
    """Consume a declared-count owned iterator; transforms receive owned items.

    The iterator is shared once by the description. Its cursor is one-shot;
    reservation removes a ticket before its worker invokes business callbacks.
    """
    require_owned_capture[It]()
    require_owned_capture[It.Item]()
    require_owned_capture[C]()
    require_owned_capture[A]()
    require_owned_capture[E]()
    require_owned_capture[R]()
    comptime Source = _Queue[It, A, E, R, C, transform]
    try:
        if count < 0:
            raise MemoryError(MemoryError.InvalidRange)
        var owner = (
            construction.memory().reserve[C]().initialize(capture^).share()
        )
        return concurrent[Source, project](
            construction,
            execution,
            width,
            Source(count, iterator^, owner^, construction),
        )
    except error:
        return Effect[PreparedValues[A], E, R].construction_refused(
            construction, error^
        )
