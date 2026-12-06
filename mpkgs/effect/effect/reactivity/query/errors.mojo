"""Infrastructure errors remain separate from evaluator outcomes."""
from std.utils import Variant
from ..invalidation import InvalidationError
from ...memory.storage import MemoryError


@fieldwise_init
struct _ConcurrentPull(Movable):
    pass


@fieldwise_init
struct _GenerationExhausted(Movable):
    pass


@fieldwise_init
struct _SubscriptionEnded(Movable):
    pass


struct ReactiveQueryError(Movable, Writable):
    comptime Memory = 1
    comptime Invalidation = 2
    comptime ConcurrentPull = 3
    comptime GenerationExhausted = 4
    comptime SubscriptionEnded = 5
    var _arm: Variant[
        MemoryError,
        InvalidationError,
        _ConcurrentPull,
        _GenerationExhausted,
        _SubscriptionEnded,
    ]

    def __init__(
        out self,
        var arm: Variant[
            MemoryError,
            InvalidationError,
            _ConcurrentPull,
            _GenerationExhausted,
            _SubscriptionEnded,
        ],
    ):
        self._arm = arm^

    @staticmethod
    def memory(var error: MemoryError) -> Self:
        return Self(
            Variant[
                MemoryError,
                InvalidationError,
                _ConcurrentPull,
                _GenerationExhausted,
                _SubscriptionEnded,
            ](error^)
        )

    @staticmethod
    def invalidation(var error: InvalidationError) -> Self:
        return Self(
            Variant[
                MemoryError,
                InvalidationError,
                _ConcurrentPull,
                _GenerationExhausted,
                _SubscriptionEnded,
            ](error^)
        )

    @staticmethod
    def concurrent_pull() -> Self:
        return Self(
            Variant[
                MemoryError,
                InvalidationError,
                _ConcurrentPull,
                _GenerationExhausted,
                _SubscriptionEnded,
            ](_ConcurrentPull())
        )

    @staticmethod
    def generation_exhausted() -> Self:
        return Self(
            Variant[
                MemoryError,
                InvalidationError,
                _ConcurrentPull,
                _GenerationExhausted,
                _SubscriptionEnded,
            ](_GenerationExhausted())
        )

    @staticmethod
    def subscription_ended() -> Self:
        return Self(
            Variant[
                MemoryError,
                InvalidationError,
                _ConcurrentPull,
                _GenerationExhausted,
                _SubscriptionEnded,
            ](_SubscriptionEnded())
        )

    def code(self) -> Int:
        if self._arm.isa[MemoryError]():
            return Self.Memory
        if self._arm.isa[InvalidationError]():
            return Self.Invalidation
        if self._arm.isa[_ConcurrentPull]():
            return Self.ConcurrentPull
        if self._arm.isa[_GenerationExhausted]():
            return Self.GenerationExhausted
        return Self.SubscriptionEnded

    def take_memory(deinit self) -> Optional[MemoryError]:
        if self._arm.isa[MemoryError]():
            return self._arm^.unwrap[MemoryError]()
        return None

    def take_invalidation(deinit self) -> Optional[InvalidationError]:
        if self._arm.isa[InvalidationError]():
            return self._arm^.unwrap[InvalidationError]()
        return None

    def write_to(self, mut writer: Some[Writer]):
        writer.write("reactive query error ", self.code())
