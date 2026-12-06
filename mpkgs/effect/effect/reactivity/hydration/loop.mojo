"""Owned hydration iteration reuses the stock child cursor and full Exit path."""
from std.utils.lock import BlockingScopedLock
from .description import HydrationRuntimeError
from .types import HydrationError
from .environment import HydrationEnvironment, provide
from .operations import InputCell, memory_error
from ...core.computation import Effect, EffectConstruction, HasMemory
from ...core.iteration import iterate
from ...core.outcome import Outcome
from ...memory.storage import MemoryError, SharedSlot


trait HydrationLoop(Deinitable, Movable):
    comptime Value: Movable & Deinitable
    comptime Error: HydrationRuntimeError
    comptime Result: Movable & Deinitable

    def remaining(self) -> Bool:
        ...

    def next(
        mut self,
    ) raises Self.Error -> Tuple[
        Effect[Self.Value, Self.Error, HydrationEnvironment],
        HydrationEnvironment,
    ]:
        ...

    def accept(mut self, var value: Self.Value) raises Self.Error:
        ...

    def finish(deinit self) -> Self.Result:
        ...


@fieldwise_init
struct _Advance[S: HydrationLoop, R: HasMemory](Movable):
    var state: SharedSlot[InputCell[Self.S]]
    var construction: EffectConstruction[Self.S.Error, Self.R]


def _advance[
    S: HydrationLoop, R: HasMemory
](capture: _Advance[S, R], var value: S.Value, mut env: R) -> Effect[
    S, S.Error, R
]:
    var pointer = capture.state._unsafe_mut_pointer()
    var state: Optional[S] = None
    with BlockingScopedLock(Pointer(to=pointer[].gate)):
        if pointer[].value:
            state = pointer[].value.take()
    if not state:
        return .from_result_once_with_storage(
            capture.construction,
            .failure(S.Error.from_hydration(HydrationError.input_consumed())),
        )
    try:
        state.value().accept(value^)
    except error:
        return .from_result_once_with_storage(
            capture.construction, .failure(error^)
        )
    return .from_result_once_with_storage(
        capture.construction, .success(state.take())
    )


def _condition[S: HydrationLoop, R: HasMemory](state: S, env: R) -> Bool:
    return state.remaining()


def _step[
    S: HydrationLoop, R: HasMemory & Deinitable
](var state: S, mut env: R) -> Effect[S, S.Error, R]:
    var selected: EffectConstruction[S.Error, R]
    try:
        selected = EffectConstruction[S.Error, R].from_environment(
            env, memory_error[S.Error]
        )
    except error:
        return .refused(error^, memory_error[S.Error])
    var program: Effect[S.Value, S.Error, HydrationEnvironment]
    var inner: HydrationEnvironment
    try:
        program, inner = state.next()
    except error:
        return .from_result_once_with_storage(selected, .failure(error^))
    try:
        var holder = (
            selected.memory()
            .reserve[InputCell[S]]()
            .initialize(InputCell[S](state^))
            .share()
        )
        var next = _Advance[S, R](holder^, selected.try_clone())
        var provided = provide(program^, inner^, selected)
        return provided^.flat_map_with_storage[
            _Advance[S, R], S, _advance[S, R]
        ](selected, next^)
    except error:
        return .construction_refused(selected, error^)


def _finish[S: HydrationLoop](unused: NoneType, var state: S) -> S.Result:
    return state^.finish()


def run_loop[
    S: HydrationLoop, R: HasMemory & Deinitable
](
    var initial: Effect[S, S.Error, R],
    construction: EffectConstruction[S.Error, R],
) -> Effect[S.Result, S.Error, R]:
    try:
        var memory = construction.memory().try_clone()
        var loop = iterate[
            S, S.Error, R, _condition[S, R], _step[S, R], memory_error[S.Error]
        ](initial^, memory)
        return loop^.map_with_storage[NoneType, S.Result, _finish[S]](
            construction, None
        )
    except error:
        return .construction_refused(construction, error^)
