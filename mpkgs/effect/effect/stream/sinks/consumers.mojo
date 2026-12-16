"""Reusable effectful consumers driven by the existing iteration kernel."""
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...core.computation import Effect, EffectConstruction, Exit, HasMemory
from ...core.iteration import iterate_with_storage
from ...core.outcome import (
    Outcome,
    FailureReason,
    Defect,
    LibraryDefect,
    Refusal,
)
from ...memory.storage import SharedSlot, MemoryError
from ...memory.buffer import PreparedValues
from ..cold import StreamReader, Chunk
from .core import Sink


@fieldwise_init
struct _Recipe[
    A: Movable & Deinitable,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    C: Movable & Deinitable,
](Movable, UnsafeAuditedCapture):
    var capture: SharedSlot[Self.C]
    var construction: EffectConstruction[Self.E, Self.R]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.B]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.C]()


@fieldwise_init
struct _Seed[
    A: Movable & Deinitable,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    C: Movable & Deinitable,
](Movable, UnsafeAuditedCapture):
    var recipe: _Recipe[Self.A, Self.B, Self.E, Self.R, Self.C]
    var reader: StreamReader[Self.A, Self.E, Self.R]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[_Recipe[Self.A, Self.B, Self.E, Self.R, Self.C]]()


@fieldwise_init
struct _State[
    A: Movable & Deinitable,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    C: Movable & Deinitable,
](Movable, UnsafeAuditedCapture):
    var recipe: _Recipe[Self.A, Self.B, Self.E, Self.R, Self.C]
    var reader: StreamReader[Self.A, Self.E, Self.R]
    var accumulator: Optional[Self.B]
    var chunk: Optional[Chunk[Self.A]]
    var ended: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[_Recipe[Self.A, Self.B, Self.E, Self.R, Self.C]]()


def _unit[
    E: Movable & Deinitable, R: HasMemory
](capture: NoneType, mut env: R) -> Outcome[NoneType, E]:
    return .success(None)


def _begin[
    A: Movable & Deinitable,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    C: Movable & Deinitable,
    initial: def(C) thin -> B,
](seed: _Seed[A, B, E, R, C], var ready: NoneType, mut env: R) -> Effect[
    SharedSlot[_State[A, B, E, R, C]], E, R
]:
    comptime State = _State[A, B, E, R, C]
    comptime Result = Effect[SharedSlot[State], E, R]
    ref construction = seed.recipe.construction
    try:
        var reservation = env.memory().reserve[State]()
        var capture = seed.recipe.capture.try_clone()
        var selected = construction.try_clone()
        var reader = seed.reader.try_clone()
        var value = initial(capture.value())
        var state = (
            reservation
            ^.initialize(
                State(
                    _Recipe[A, B, E, R, C](capture^, selected^),
                    reader^,
                    value^,
                    None,
                    False,
                )
            ).share()
        )
        return Result.from_exit_once_with_storage(
            construction, .success(state^)
        )
    except error:
        return Result.construction_refused(construction, error^)


def _continuing[
    A: Movable & Deinitable,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    C: Movable & Deinitable,
](state: SharedSlot[_State[A, B, E, R, C]], env: R) -> Bool:
    return not state.value().ended


def _ready[
    A: Movable & Deinitable,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    C: Movable & Deinitable,
](state: SharedSlot[_State[A, B, E, R, C]]) -> Effect[
    SharedSlot[_State[A, B, E, R, C]], E, R
]:
    comptime Result = Effect[SharedSlot[_State[A, B, E, R, C]], E, R]
    ref construction = state.value().recipe.construction
    try:
        return Result.from_exit_once_with_storage(
            construction, .success(state.try_clone())
        )
    except error:
        return Result.construction_refused(construction, error^)


def _receive[
    A: Movable & Deinitable,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    C: Movable & Deinitable,
](
    state: SharedSlot[_State[A, B, E, R, C]], var chunk: Chunk[A], mut env: R
) -> Effect[SharedSlot[_State[A, B, E, R, C]], E, R]:
    var pointer = state._unsafe_mut_pointer()
    pointer[].ended = chunk.is_end()
    pointer[].chunk = chunk^
    return _ready(state)


def _stepped[
    A: Movable & Deinitable,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    C: Movable & Deinitable,
](state: SharedSlot[_State[A, B, E, R, C]], var value: B, mut env: R) -> Effect[
    SharedSlot[_State[A, B, E, R, C]], E, R
]:
    state._unsafe_mut_pointer()[].accumulator = value^
    return _ready(state)


def _body[
    A: Movable & Deinitable,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    C: Movable & Deinitable,
    step: def(C, var B, var A, EffectConstruction[E, R]) thin -> Effect[
        B, E, R
    ],
](var state: SharedSlot[_State[A, B, E, R, C]], mut env: R) -> Effect[
    SharedSlot[_State[A, B, E, R, C]], E, R
]:
    comptime Owner = SharedSlot[_State[A, B, E, R, C]]
    var pointer = state._unsafe_mut_pointer()
    ref construction = pointer[].recipe.construction
    if pointer[].chunk:
        var item = pointer[].chunk.value().take_next()
        if item:
            var child = step(
                pointer[].recipe.capture.value(),
                pointer[].accumulator.take(),
                item.take(),
                construction,
            )
            return child^.flat_map_with_storage[
                Owner, Owner, _stepped[A, B, E, R, C]
            ](construction, state^)
        pointer[].chunk = None
    var child = pointer[].reader.pull()
    return child^.flat_map_with_storage[Owner, Owner, _receive[A, B, E, R, C]](
        construction, state^
    )


def _finish[
    A: Movable & Deinitable,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    C: Movable & Deinitable,
](capture: NoneType, var state: SharedSlot[_State[A, B, E, R, C]]) -> B:
    var result = state._unsafe_mut_pointer()[].accumulator.take()
    _ = state^
    return result^


def _consume[
    A: Movable & Deinitable,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    C: Movable & Deinitable,
    initial: def(C) thin -> B,
    step: def(C, var B, var A, EffectConstruction[E, R]) thin -> Effect[
        B, E, R
    ],
](recipe: _Recipe[A, B, E, R, C], var reader: StreamReader[A, E, R]) -> Effect[
    B, E, R
]:
    comptime State = _State[A, B, E, R, C]
    comptime Owner = SharedSlot[State]
    comptime Seed = _Seed[A, B, E, R, C]
    ref construction = recipe.construction
    try:
        var seed = Seed(
            _Recipe[A, B, E, R, C](
                recipe.capture.try_clone(), construction.try_clone()
            ),
            reader^,
        )
        var unit = Effect[NoneType, E, R]._leaf_with_storage[
            NoneType, _unit[E, R]
        ](construction, None)
        var begun = unit^.flat_map_with_storage[
            Seed, Owner, _begin[A, B, E, R, C, initial]
        ](construction, seed^)
        var loop = iterate_with_storage[
            Owner, E, R, _continuing[A, B, E, R, C], _body[A, B, E, R, C, step]
        ](construction, begun^)
        return loop^.map_with_storage[NoneType, B, _finish[A, B, E, R, C]](
            construction, None
        )
    except error:
        return Effect[B, E, R].construction_refused(construction, error^)


def fold_sink[
    A: Movable & Deinitable,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    C: Movable & Deinitable,
    initial: def(C) thin -> B,
    step: def(C, var B, var A, EffectConstruction[E, R]) thin -> Effect[
        B, E, R
    ],
](var capture: C, construction: EffectConstruction[E, R]) -> Sink[A, B, E, R]:
    """Initialize lazily and run each effectful step in ordered chunk sequence.
    """
    require_owned_capture[C]()
    comptime Recipe = _Recipe[A, B, E, R, C]
    try:
        var owner = (
            construction.memory().reserve[C]().initialize(capture^).share()
        )
        return Sink[A, B, E, R].new[
            Recipe, _consume[A, B, E, R, C, initial, step]
        ](Recipe(owner^, construction.try_clone()), construction)
    except error:
        return Sink[A, B, E, R].refused(error^, construction._on_memory)


@fieldwise_init
struct _CollectConfig(ImplicitlyCopyable, Movable):
    var limit: Optional[Int]


def _empty[
    A: Movable & Deinitable
](config: _CollectConfig) -> PreparedValues[A]:
    return PreparedValues[A]()


@fieldwise_init
struct _Append[A: Movable & Deinitable](Movable):
    var values: PreparedValues[Self.A]
    var item: Self.A
    var limit: Optional[Int]

    def take_parts(
        deinit self,
    ) -> Tuple[PreparedValues[Self.A], Self.A, Optional[Int]]:
        return self.values^, self.item^, self.limit


def _append[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](var input: _Append[A], mut env: R) -> Exit[PreparedValues[A], E]:
    var values, item, selected_limit = input^.take_parts()
    if case .some(limit) = selected_limit:
        if len(values) >= limit:
            return .failure(
                FailureReason[E].defected(
                    Defect.library(LibraryDefect.StreamCollectionLimitExceeded)
                )
            )
    try:
        if len(values) == values.capacity():
            var current = values.capacity()
            if current == Int.max:
                raise MemoryError(MemoryError.ArithmeticOverflow)
            var required = current + 1
            var capacity = (
                max(required, current * 2) if current
                <= Int.max // 2 else required
            )
            if case .some(limit) = selected_limit:
                if capacity > limit:
                    capacity = limit
            try:
                values.reserve_capacity(env.memory(), capacity)
            except error:
                if capacity > required:
                    values.reserve_capacity(env.memory(), required)
                else:
                    raise error^
        values.append(item^)
        return .success(values^)
    except error:
        return .failure(
            FailureReason[E].refused(
                Refusal(error.requested, error.available, 0, error.code)
            )
        )


def _collect_step[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](
    config: _CollectConfig,
    var values: PreparedValues[A],
    var item: A,
    construction: EffectConstruction[E, R],
) -> Effect[PreparedValues[A], E, R]:
    return Effect[PreparedValues[A], E, R].leaf_once_reason_with_storage[
        _Append[A], _append[A, E, R]
    ](construction, _Append[A](values^, item^, config.limit))


def collect_sink[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](limit: Optional[Int], construction: EffectConstruction[E, R]) -> Sink[
    A, PreparedValues[A], E, R
]:
    """Grow owned output through R; None imposes no arbitrary item quota."""
    if case .some(bound) = limit:
        if bound < 0:
            return Sink[A, PreparedValues[A], E, R].refused(
                MemoryError(MemoryError.InvalidRange), construction._on_memory
            )
    return fold_sink[
        A,
        PreparedValues[A],
        E,
        R,
        _CollectConfig,
        _empty[A],
        _collect_step[A, E, R],
    ](_CollectConfig(limit), construction)


def _nothing[C: Movable & Deinitable](capture: C) -> NoneType:
    return None


def _each[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    C: Movable & Deinitable,
    consume: def(C, var A, EffectConstruction[E, R]) thin -> Effect[
        NoneType, E, R
    ],
](
    capture: C,
    var state: NoneType,
    var item: A,
    construction: EffectConstruction[E, R],
) -> Effect[NoneType, E, R]:
    return consume(capture, item^, construction)


def for_each_sink[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    C: Movable & Deinitable,
    consume: def(C, var A, EffectConstruction[E, R]) thin -> Effect[
        NoneType, E, R
    ],
](var capture: C, construction: EffectConstruction[E, R]) -> Sink[
    A, NoneType, E, R
]:
    """Run one item effect at a time, preserving failures and scoped cleanup."""
    return fold_sink[
        A, NoneType, E, R, C, _nothing[C], _each[A, E, R, C, consume]
    ](capture^, construction)
