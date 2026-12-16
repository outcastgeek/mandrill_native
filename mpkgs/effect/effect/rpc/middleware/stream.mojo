"""Lazy typed stream transformations reuse opening and pull Effect graphs."""
from std.utils import Variant
from ...core.computation import Effect, EffectConstruction, HasMemory
from ...core.outcome import Outcome
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...memory.storage import MemoryError, SharedSlot
from ...schema.codec_parts.boxed import BoxedPureCodec
from ...schema.json import JsonValue
from ..streaming.handler import RpcStreamHandler, RpcStreamContext
from ..streaming.producer import RpcStreamProducer, RpcProduced
from .server import _Before, _Domain


@fieldwise_init
struct _Chunk[M: Movable & Deinitable](Movable):
    var value: Self.M


@fieldwise_init
struct _Terminal[M: Movable & Deinitable](Movable):
    var value: Self.M


struct RpcStreamMiddlewareError[
    E: Movable & Deinitable, M: Movable & Deinitable
](Movable, UnsafeAuditedCapture):
    comptime Arms = Variant[
        _Before[Self.M], _Domain[Self.E], _Chunk[Self.M], _Terminal[Self.M]
    ]
    var _arm: Self.Arms

    def __init__(out self, var arm: Self.Arms):
        self._arm = arm^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()
        require_owned_capture[Self.M]()

    @staticmethod
    def before(var error: Self.M) -> Self:
        return Self(_Before[Self.M](error^))

    @staticmethod
    def domain(var error: Self.E) -> Self:
        return Self(_Domain[Self.E](error^))

    @staticmethod
    def chunk(var error: Self.M) -> Self:
        return Self(_Chunk[Self.M](error^))

    @staticmethod
    def terminal(var error: Self.M) -> Self:
        return Self(_Terminal[Self.M](error^))

    def kind(self) -> Int:
        if self._arm.isa[_Before[Self.M]]():
            return 1
        if self._arm.isa[_Domain[Self.E]]():
            return 2
        if self._arm.isa[_Chunk[Self.M]]():
            return 3
        return 4

    def visit[
        A: Movable & Deinitable,
        B: def(Self.M) -> A,
        D: def(Self.E) -> A,
        C: def(Self.M) -> A,
        T: def(Self.M) -> A,
    ](self, before: B, domain: D, chunk: C, terminal: T) -> A:
        if self._arm.isa[_Before[Self.M]]():
            return before(self._arm[_Before[Self.M]].value)
        if self._arm.isa[_Domain[Self.E]]():
            return domain(self._arm[_Domain[Self.E]].value)
        if self._arm.isa[_Chunk[Self.M]]():
            return chunk(self._arm[_Chunk[Self.M]].value)
        return terminal(self._arm[_Terminal[Self.M]].value)

    def into_parts(deinit self) -> Self.Arms:
        return self._arm^


def _before[
    E: Movable & Deinitable, M: Movable & Deinitable
](unused: NoneType, var error: M) -> RpcStreamMiddlewareError[E, M]:
    return .before(error^)


def _domain[
    E: Movable & Deinitable, M: Movable & Deinitable
](unused: NoneType, var error: E) -> RpcStreamMiddlewareError[E, M]:
    return .domain(error^)


def _chunk_error[
    E: Movable & Deinitable, M: Movable & Deinitable
](unused: NoneType, var error: M) -> RpcStreamMiddlewareError[E, M]:
    return .chunk(error^)


def _terminal_error[
    E: Movable & Deinitable, M: Movable & Deinitable
](unused: NoneType, var error: M) -> RpcStreamMiddlewareError[E, M]:
    return .terminal(error^)


def _chunk[
    C: Movable & Deinitable, T: Movable & Deinitable
](unused: NoneType, var value: C) -> RpcProduced[C, T]:
    return .chunk(value^)


def _terminal[
    C: Movable & Deinitable, T: Movable & Deinitable
](unused: NoneType, var value: T) -> RpcProduced[C, T]:
    return .terminal(value^)


@fieldwise_init
struct _Config[
    Q: Movable & Deinitable,
    C: Movable & Deinitable,
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    M: Movable & Deinitable,
    R: HasMemory & Deinitable,
    B: def(var Q) -> Effect[Q, M, R],
    F: def(var C) -> Effect[C, M, R],
    G: def(var T) -> Effect[T, M, R],
](Movable):
    var handler: RpcStreamHandler[Self.Q, Self.C, Self.T, Self.E, Self.R]
    var before: Self.B
    var chunk: Self.F
    var terminal: Self.G
    var construction: EffectConstruction[
        RpcStreamMiddlewareError[Self.E, Self.M], Self.R
    ]

    @staticmethod
    def transform(
        config: SharedSlot[Self],
        var produced: RpcProduced[Self.C, Self.T],
        mut env: Self.R,
    ) -> Effect[
        RpcProduced[Self.C, Self.T],
        RpcStreamMiddlewareError[Self.E, Self.M],
        Self.R,
    ]:
        comptime Error = RpcStreamMiddlewareError[Self.E, Self.M]
        if produced.is_chunk():
            var value = produced^.take_chunk()
            var program = config.value().chunk(value.take())
            var mapped = program^.map_error_with_storage[
                NoneType, Error, _chunk_error[Self.E, Self.M]
            ](config.value().construction, None)
            return mapped^.map_with_storage[
                NoneType, RpcProduced[Self.C, Self.T], _chunk[Self.C, Self.T]
            ](config.value().construction, None)
        var value = produced^.take_terminal()
        var program = config.value().terminal(value.take())
        var mapped = program^.map_error_with_storage[
            NoneType, Error, _terminal_error[Self.E, Self.M]
        ](config.value().construction, None)
        return mapped^.map_with_storage[
            NoneType, RpcProduced[Self.C, Self.T], _terminal[Self.C, Self.T]
        ](config.value().construction, None)

    @staticmethod
    def opened(
        config: SharedSlot[Self],
        var producer: RpcStreamProducer[Self.C, Self.T, Self.E, Self.R],
        mut env: Self.R,
    ) -> Effect[
        RpcStreamProducer[
            Self.C, Self.T, RpcStreamMiddlewareError[Self.E, Self.M], Self.R
        ],
        RpcStreamMiddlewareError[Self.E, Self.M],
        Self.R,
    ]:
        comptime Result = RpcStreamProducer[
            Self.C, Self.T, RpcStreamMiddlewareError[Self.E, Self.M], Self.R
        ]
        try:
            var result = Result.new(
                _Pull[
                    Self.Q,
                    Self.C,
                    Self.T,
                    Self.E,
                    Self.M,
                    Self.R,
                    Self.B,
                    Self.F,
                    Self.G,
                ](producer^, config.try_clone()),
                config.value().construction.memory(),
            )
            return Effect[
                Result, RpcStreamMiddlewareError[Self.E, Self.M], Self.R
            ].from_result_once_with_storage(
                config.value().construction,
                Outcome[
                    Result, RpcStreamMiddlewareError[Self.E, Self.M]
                ].success(result^),
            )
        except error:
            return .construction_refused(config.value().construction, error^)


@fieldwise_init
struct _Pull[
    Q: Movable & Deinitable,
    C: Movable & Deinitable,
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    M: Movable & Deinitable,
    R: HasMemory & Deinitable,
    B: def(var Q) -> Effect[Q, M, R],
    F: def(var C) -> Effect[C, M, R],
    G: def(var T) -> Effect[T, M, R],
](
    Movable,
    def() -> Effect[RpcProduced[C, T], RpcStreamMiddlewareError[E, M], R],
):
    comptime Config = _Config[
        Self.Q, Self.C, Self.T, Self.E, Self.M, Self.R, Self.B, Self.F, Self.G
    ]
    var producer: RpcStreamProducer[Self.C, Self.T, Self.E, Self.R]
    var config: SharedSlot[Self.Config]

    def __call__(
        self,
    ) -> Effect[
        RpcProduced[Self.C, Self.T],
        RpcStreamMiddlewareError[Self.E, Self.M],
        Self.R,
    ]:
        comptime Error = RpcStreamMiddlewareError[Self.E, Self.M]
        try:
            var config = self.config.try_clone()
            var source = self.producer.pull()
            var mapped = source^.map_error_with_storage[
                NoneType, Error, _domain[Self.E, Self.M]
            ](self.config.value().construction, None)
            return mapped^.flat_map_with_storage[
                SharedSlot[Self.Config],
                RpcProduced[Self.C, Self.T],
                Self.Config.transform,
            ](self.config.value().construction, config^)
        except error:
            return .construction_refused(
                self.config.value().construction, error^
            )


@fieldwise_init
struct _Open[
    Q: Movable & Deinitable,
    C: Movable & Deinitable,
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    M: Movable & Deinitable,
    R: HasMemory & Deinitable,
    B: def(var Q) -> Effect[Q, M, R],
    F: def(var C) -> Effect[C, M, R],
    G: def(var T) -> Effect[T, M, R],
](Movable):
    comptime Config = _Config[
        Self.Q, Self.C, Self.T, Self.E, Self.M, Self.R, Self.B, Self.F, Self.G
    ]
    var config: SharedSlot[Self.Config]
    var context: RpcStreamContext

    @staticmethod
    def call(
        capture: Self, var request: Self.Q, mut env: Self.R
    ) -> Effect[
        RpcStreamProducer[Self.C, Self.T, Self.E, Self.R],
        RpcStreamMiddlewareError[Self.E, Self.M],
        Self.R,
    ]:
        try:
            var source = capture.config.value().handler.call(
                request^, capture.context.try_clone()
            )
            return source^.map_error_with_storage[
                NoneType,
                RpcStreamMiddlewareError[Self.E, Self.M],
                _domain[Self.E, Self.M],
            ](capture.config.value().construction, None)
        except error:
            return .construction_refused(
                capture.config.value().construction, error^
            )


@fieldwise_init
struct _Wrapped[
    Q: Movable & Deinitable,
    C: Movable & Deinitable,
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    M: Movable & Deinitable,
    R: HasMemory & Deinitable,
    B: def(var Q) -> Effect[Q, M, R],
    F: def(var C) -> Effect[C, M, R],
    G: def(var T) -> Effect[T, M, R],
](
    Movable,
    def(
        var Q, var RpcStreamContext
    ) -> Effect[
        RpcStreamProducer[C, T, RpcStreamMiddlewareError[E, M], R],
        RpcStreamMiddlewareError[E, M],
        R,
    ],
):
    comptime Config = _Config[
        Self.Q, Self.C, Self.T, Self.E, Self.M, Self.R, Self.B, Self.F, Self.G
    ]
    var config: SharedSlot[Self.Config]

    def __call__(
        self, var request: Self.Q, var context: RpcStreamContext
    ) -> Effect[
        RpcStreamProducer[
            Self.C, Self.T, RpcStreamMiddlewareError[Self.E, Self.M], Self.R
        ],
        RpcStreamMiddlewareError[Self.E, Self.M],
        Self.R,
    ]:
        comptime Error = RpcStreamMiddlewareError[Self.E, Self.M]
        comptime Open = _Open[
            Self.Q,
            Self.C,
            Self.T,
            Self.E,
            Self.M,
            Self.R,
            Self.B,
            Self.F,
            Self.G,
        ]
        try:
            var opening = Open(self.config.try_clone(), context^)
            var config = self.config.try_clone()
            var source = self.config.value().before(request^)
            var before = source^.map_error_with_storage[
                NoneType, Error, _before[Self.E, Self.M]
            ](self.config.value().construction, None)
            var opened = before^.flat_map_with_storage[
                Open,
                RpcStreamProducer[Self.C, Self.T, Self.E, Self.R],
                Open.call,
            ](self.config.value().construction, opening^)
            return opened^.flat_map_with_storage[
                SharedSlot[Self.Config],
                RpcStreamProducer[Self.C, Self.T, Error, Self.R],
                Self.Config.opened,
            ](self.config.value().construction, config^)
        except error:
            return .construction_refused(
                self.config.value().construction, error^
            )


struct RpcStreamMiddleware:
    @staticmethod
    def wrap[
        Q: Movable & Deinitable,
        C: Movable & Deinitable,
        T: Movable & Deinitable,
        E: Movable & Deinitable,
        M: Movable & Deinitable,
        R: HasMemory & Deinitable,
        B: def(var Q) -> Effect[Q, M, R],
        F: def(var C) -> Effect[C, M, R],
        G: def(var T) -> Effect[T, M, R],
    ](
        var handler: RpcStreamHandler[Q, C, T, E, R],
        var error_codec: BoxedPureCodec[
            RpcStreamMiddlewareError[E, M], JsonValue
        ],
        var before: B,
        var chunk: F,
        var terminal: G,
        construction: EffectConstruction[RpcStreamMiddlewareError[E, M], R],
    ) raises MemoryError -> RpcStreamHandler[
        Q, C, T, RpcStreamMiddlewareError[E, M], R
    ]:
        comptime Config = _Config[Q, C, T, E, M, R, B, F, G]
        var operation = handler.operation().with_error_codec(error_codec^)
        var config = (
            construction.memory()
            .reserve[Config]()
            .initialize(
                Config(
                    handler^,
                    before^,
                    chunk^,
                    terminal^,
                    construction.try_clone(),
                )
            )
            .share()
        )
        return RpcStreamHandler[Q, C, T, RpcStreamMiddlewareError[E, M], R].new(
            operation^,
            _Wrapped[Q, C, T, E, M, R, B, F, G](config^),
            construction.memory(),
        )
