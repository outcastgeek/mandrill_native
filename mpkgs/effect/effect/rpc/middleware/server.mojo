"""Typed unary transformations over the existing Effect failure mapper."""
from std.utils import Variant
from ...core.computation import Effect, EffectConstruction, HasMemory
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...memory.storage import PreparedMemory, MemoryError, SharedSlot
from ...schema.codec_parts.boxed import BoxedPureCodec
from ...schema.json import JsonValue
from ..typed_handler import RpcHandler


@fieldwise_init
struct _Before[M: Movable & Deinitable](Movable):
    var value: Self.M


@fieldwise_init
struct _Domain[E: Movable & Deinitable](Movable):
    var value: Self.E


@fieldwise_init
struct _After[M: Movable & Deinitable](Movable):
    var value: Self.M


struct RpcServerMiddlewareError[
    E: Movable & Deinitable, M: Movable & Deinitable
](Movable, UnsafeAuditedCapture):
    comptime Arms = Variant[_Before[Self.M], _Domain[Self.E], _After[Self.M]]
    var _arm: Self.Arms

    def __init__(out self, var arm: Self.Arms):
        self._arm = arm^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()
        require_owned_capture[Self.M]()

    @staticmethod
    def before(var value: Self.M) -> Self:
        return Self(_Before[Self.M](value^))

    @staticmethod
    def domain(var value: Self.E) -> Self:
        return Self(_Domain[Self.E](value^))

    @staticmethod
    def after(var value: Self.M) -> Self:
        return Self(_After[Self.M](value^))

    def kind(self) -> Int:
        if self._arm.isa[_Before[Self.M]]():
            return 1
        if self._arm.isa[_Domain[Self.E]]():
            return 2
        return 3

    def into_parts(deinit self) -> Self.Arms:
        return self._arm^

    def visit[
        A: Movable & Deinitable,
        B: def(Self.M) -> A,
        D: def(Self.E) -> A,
        F: def(Self.M) -> A,
    ](self, before: B, domain: D, after: F) -> A:
        if self._arm.isa[_Before[Self.M]]():
            return before(self._arm[_Before[Self.M]].value)
        if self._arm.isa[_Domain[Self.E]]():
            return domain(self._arm[_Domain[Self.E]].value)
        return after(self._arm[_After[Self.M]].value)


def _before[
    E: Movable & Deinitable, M: Movable & Deinitable
](unused: NoneType, var error: M) -> RpcServerMiddlewareError[E, M]:
    return .before(error^)


def _domain[
    E: Movable & Deinitable, M: Movable & Deinitable
](unused: NoneType, var error: E) -> RpcServerMiddlewareError[E, M]:
    return .domain(error^)


def _after[
    E: Movable & Deinitable, M: Movable & Deinitable
](unused: NoneType, var error: M) -> RpcServerMiddlewareError[E, M]:
    return .after(error^)


@fieldwise_init
struct _Config[
    Q: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    M: Movable & Deinitable,
    R: HasMemory,
    B: def(var Q) -> Effect[Q, M, R],
    F: def(var A) -> Effect[A, M, R],
](Movable):
    var handler: RpcHandler[Self.Q, Self.A, Self.E, Self.R]
    var before: Self.B
    var after: Self.F
    var construction: EffectConstruction[
        RpcServerMiddlewareError[Self.E, Self.M], Self.R
    ]


def _run_handler[
    Q: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    M: Movable & Deinitable,
    R: HasMemory,
    B: def(var Q) -> Effect[Q, M, R],
    F: def(var A) -> Effect[A, M, R],
](
    config: SharedSlot[_Config[Q, A, E, M, R, B, F]], var request: Q, mut env: R
) -> Effect[A, RpcServerMiddlewareError[E, M], R]:
    var program = config.value().handler.call(request^)
    return program^.map_error_with_storage[
        NoneType, RpcServerMiddlewareError[E, M], _domain[E, M]
    ](config.value().construction, None)


def _run_after[
    Q: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    M: Movable & Deinitable,
    R: HasMemory,
    B: def(var Q) -> Effect[Q, M, R],
    F: def(var A) -> Effect[A, M, R],
](
    config: SharedSlot[_Config[Q, A, E, M, R, B, F]], var value: A, mut env: R
) -> Effect[A, RpcServerMiddlewareError[E, M], R]:
    var program = config.value().after(value^)
    return program^.map_error_with_storage[
        NoneType, RpcServerMiddlewareError[E, M], _after[E, M]
    ](config.value().construction, None)


@fieldwise_init
struct _Wrapped[
    Q: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    M: Movable & Deinitable,
    R: HasMemory,
    B: def(var Q) -> Effect[Q, M, R],
    F: def(var A) -> Effect[A, M, R],
](Movable, def(var Q) -> Effect[A, RpcServerMiddlewareError[E, M], R]):
    var config: SharedSlot[
        _Config[Self.Q, Self.A, Self.E, Self.M, Self.R, Self.B, Self.F]
    ]

    def __call__(
        self, var request: Self.Q
    ) -> Effect[Self.A, RpcServerMiddlewareError[Self.E, Self.M], Self.R]:
        comptime C = _Config[
            Self.Q, Self.A, Self.E, Self.M, Self.R, Self.B, Self.F
        ]
        comptime Error = RpcServerMiddlewareError[Self.E, Self.M]
        try:
            # Hold both continuations before consuming the before input.
            var handler = self.config.try_clone()
            var after = self.config.try_clone()
            var before = self.config.value().before(request^)
            var mapped = before^.map_error_with_storage[
                NoneType, Error, _before[Self.E, Self.M]
            ](self.config.value().construction, None)
            var called = mapped^.flat_map_with_storage[
                SharedSlot[C],
                Self.A,
                _run_handler[
                    Self.Q, Self.A, Self.E, Self.M, Self.R, Self.B, Self.F
                ],
            ](self.config.value().construction, handler^)
            return called^.flat_map_with_storage[
                SharedSlot[C],
                Self.A,
                _run_after[
                    Self.Q, Self.A, Self.E, Self.M, Self.R, Self.B, Self.F
                ],
            ](self.config.value().construction, after^)
        except error:
            return .refused(error^, self.config.value().construction._on_memory)


struct RpcServerMiddleware:
    @staticmethod
    def wrap[
        Q: Movable & Deinitable,
        A: Movable & Deinitable,
        E: Movable & Deinitable,
        M: Movable & Deinitable,
        R: HasMemory,
        B: def(var Q) -> Effect[Q, M, R],
        F: def(var A) -> Effect[A, M, R],
    ](
        var handler: RpcHandler[Q, A, E, R],
        var error_codec: BoxedPureCodec[
            RpcServerMiddlewareError[E, M], JsonValue
        ],
        var before: B,
        var after: F,
        construction: EffectConstruction[RpcServerMiddlewareError[E, M], R],
    ) raises MemoryError -> RpcHandler[Q, A, RpcServerMiddlewareError[E, M], R]:
        var operation = handler.operation().with_error_codec(error_codec^)
        comptime C = _Config[Q, A, E, M, R, B, F]
        var config = (
            construction.memory()
            .reserve[C]()
            .initialize(C(handler^, before^, after^, construction.try_clone()))
            .share()
        )
        return RpcHandler[Q, A, RpcServerMiddlewareError[E, M], R].new(
            operation^,
            _Wrapped[Q, A, E, M, R, B, F](config^),
            construction.memory(),
        )
