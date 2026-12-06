"""Reusable effectful unit loops and fresh iterator traversal on the graph cursor."""
from ..memory.storage import PreparedMemory, MemoryError, SharedSlot, HasMemory
from .capture import require_owned_capture
from .outcome import Outcome, FailureReason
from .computation import Effect, Exit, EffectIterator
from .iteration import iterate


def _retain[
    C: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    on_memory: def(MemoryError) thin -> E,
](capture: SharedSlot[C], mut env: R) -> Outcome[SharedSlot[C], E]:
    try:
        return Outcome[SharedSlot[C], E].success(capture.try_clone())
    except error:
        return Outcome[SharedSlot[C], E].failure(on_memory(error))


def _guard[
    C: Movable & Deinitable, R: HasMemory, condition: def(C, R) thin -> Bool
](capture: SharedSlot[C], env: R) -> Bool:
    return condition(capture.value(), env)


def _advance[
    C: Movable & Deinitable,
    E: Movable & Deinitable,
    on_memory: def(MemoryError) thin -> E,
](capture: SharedSlot[C], var source: Exit[NoneType, E]) -> Exit[
    SharedSlot[C], E
]:
    try:
        _ = source^.take()
    except reason:
        return Exit[SharedSlot[C], E].failure(reason^)
    try:
        return Exit[SharedSlot[C], E].success(capture.try_clone())
    except error:
        return Exit[SharedSlot[C], E].failure(
            FailureReason[E].expected(on_memory(error))
        )


def _body[
    C: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    body: def(C, mut R) thin -> Effect[NoneType, E, R],
    on_memory: def(MemoryError) thin -> E,
](var capture: SharedSlot[C], mut env: R) -> Effect[SharedSlot[C], E, R]:
    var operation = body(capture.value(), env)
    return operation^.fold_exit_with[
        SharedSlot[C], SharedSlot[C], E, _advance[C, E, on_memory], on_memory
    ](capture^, env.memory())


def _done[S: Movable & Deinitable](var state: S) -> NoneType:
    return None


def while_loop[
    C: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    condition: def(C, R) thin -> Bool,
    body: def(C, mut R) thin -> Effect[NoneType, E, R],
    on_memory: def(MemoryError) thin -> E,
](var capture: C, mut storage: PreparedMemory) -> Effect[NoneType, E, R]:
    """Evaluate a lazy guard, then settle one fresh body before reevaluating it.
    """
    require_owned_capture[C]()
    try:
        var shared = storage.reserve[C]().initialize(capture^).share()
        var initial = Effect[SharedSlot[C], E, R].leaf[
            SharedSlot[C], _retain[C, E, R, on_memory], on_memory
        ](shared^, storage)
        var looping = iterate[
            SharedSlot[C],
            E,
            R,
            _guard[C, R, condition],
            _body[C, E, R, body, on_memory],
            on_memory,
        ](initial^, storage)
        return looping^.map[NoneType, _done[SharedSlot[C]], on_memory](storage)
    except error:
        return Effect[NoneType, E, R].refused(error^, on_memory)


@fieldwise_init
struct _Walk[C: Movable & Deinitable, It: EffectIterator](Movable):
    var capture: SharedSlot[Self.C]
    var iterator: Self.It
    var current: Optional[Self.It.Item]

    def into_parts(
        deinit self,
    ) -> Tuple[SharedSlot[Self.C], Self.It, Optional[Self.It.Item]]:
        return (self.capture^, self.iterator^, self.current^)


def _make_walk[
    C: Movable & Deinitable,
    It: EffectIterator,
    E: Movable & Deinitable,
    R: HasMemory,
    factory: def(C, R) thin -> It,
    on_memory: def(MemoryError) thin -> E,
](capture: SharedSlot[C], mut env: R) -> Outcome[_Walk[C, It], E]:
    var retained: SharedSlot[C]
    try:
        retained = capture.try_clone()
    except error:
        return Outcome[_Walk[C, It], E].failure(on_memory(error))
    var iterator = factory(retained.value(), env)
    var current = iterator.next()
    return Outcome[_Walk[C, It], E].success(
        _Walk[C, It](retained^, iterator^, current^)
    )


def _walk_guard[
    C: Movable & Deinitable, It: EffectIterator, R: HasMemory
](state: _Walk[C, It], env: R) -> Bool:
    return Bool(state.current)


def _walk_next[
    C: Movable & Deinitable, It: EffectIterator
](var pair: Tuple[NoneType, Tuple[SharedSlot[C], It]]) -> _Walk[C, It]:
    var _, state = pair^
    var capture, iterator = state^
    var current = iterator.next()
    return _Walk[C, It](capture^, iterator^, current^)


def _walk_body[
    C: Movable & Deinitable,
    It: EffectIterator,
    E: Movable & Deinitable,
    R: HasMemory,
    body: def(C, var It.Item, mut R) thin -> Effect[NoneType, E, R],
    on_memory: def(MemoryError) thin -> E,
](var state: _Walk[C, It], mut env: R) -> Effect[_Walk[C, It], E, R]:
    var capture, iterator, current = state^.into_parts()
    if not current:
        return Effect[_Walk[C, It], E, R].refused(
            MemoryError(MemoryError.InvalidLayout), on_memory
        )
    var operation = body(capture.value(), current.take(), env)
    var rest = Effect[Tuple[SharedSlot[C], It], E, R].succeed_once[on_memory](
        (capture^, iterator^), env.memory()
    )
    var paired = operation^.zip[Tuple[SharedSlot[C], It], on_memory](
        rest^, env.memory()
    )
    return paired^.map[_Walk[C, It], _walk_next[C, It], on_memory](env.memory())


def for_each_sequential[
    C: Movable & Deinitable,
    It: EffectIterator,
    E: Movable & Deinitable,
    R: HasMemory,
    factory: def(C, R) thin -> It,
    body: def(C, var It.Item, mut R) thin -> Effect[NoneType, E, R],
    on_memory: def(MemoryError) thin -> E,
](var capture: C, mut storage: PreparedMemory) -> Effect[NoneType, E, R]:
    """Create a fresh owned iterator per run; settle bodies before advancing it.
    """
    require_owned_capture[C]()
    require_owned_capture[It]()
    require_owned_capture[It.Item]()
    try:
        var shared = storage.reserve[C]().initialize(capture^).share()
        var initial = Effect[_Walk[C, It], E, R].leaf[
            SharedSlot[C],
            _make_walk[C, It, E, R, factory, on_memory],
            on_memory,
        ](shared^, storage)
        var walking = iterate[
            _Walk[C, It],
            E,
            R,
            _walk_guard[C, It, R],
            _walk_body[C, It, E, R, body, on_memory],
            on_memory,
        ](initial^, storage)
        return walking^.map[NoneType, _done[_Walk[C, It]], on_memory](storage)
    except error:
        return Effect[NoneType, E, R].refused(error^, on_memory)
