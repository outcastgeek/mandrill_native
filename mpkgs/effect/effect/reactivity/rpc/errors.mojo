"""Mutation failures retain whether the remote acknowledgement already occurred."""
from std.utils import Variant
from ..invalidation import InvalidationError
from ...memory.storage import MemoryError


@fieldwise_init
struct _Memory(Movable):
    var error: MemoryError

    def take(deinit self) -> MemoryError:
        return self.error^


@fieldwise_init
struct _Client[E: Movable & Deinitable](Movable):
    var error: Self.E

    def take(deinit self) -> Self.E:
        return self.error^


@fieldwise_init
struct _CommittedWithout(Movable):
    var error: InvalidationError

    def take(deinit self) -> InvalidationError:
        return self.error^


@fieldwise_init
struct _CommittedAfter[E: Movable & Deinitable](Movable):
    var error: Self.E

    def take(deinit self) -> Self.E:
        return self.error^


@fieldwise_init
struct _Consumed(Movable):
    pass


struct RpcMutationError[E: Movable & Deinitable](Movable):
    var _arm: Variant[_Memory, _Client[Self.E], _CommittedWithout, _Consumed]

    def __init__(
        out self,
        *,
        var unsafe_arm: Variant[
            _Memory, _Client[Self.E], _CommittedWithout, _Consumed
        ],
    ):
        self._arm = unsafe_arm^

    @staticmethod
    def memory(var error: MemoryError) -> Self:
        return Self(
            unsafe_arm=Variant[
                _Memory, _Client[Self.E], _CommittedWithout, _Consumed
            ](_Memory(error^))
        )

    @staticmethod
    def client(var error: Self.E) -> Self:
        return Self(
            unsafe_arm=Variant[
                _Memory, _Client[Self.E], _CommittedWithout, _Consumed
            ](_Client[Self.E](error^))
        )

    @staticmethod
    def committed_without_invalidation(var error: InvalidationError) -> Self:
        return Self(
            unsafe_arm=Variant[
                _Memory, _Client[Self.E], _CommittedWithout, _Consumed
            ](_CommittedWithout(error^))
        )

    @staticmethod
    def input_consumed() -> Self:
        return Self(
            unsafe_arm=Variant[
                _Memory, _Client[Self.E], _CommittedWithout, _Consumed
            ](_Consumed())
        )

    def kind(self) -> Int:
        if self._arm.isa[_Memory]():
            return 0
        if self._arm.isa[_Client[Self.E]]():
            return 1
        if self._arm.isa[_CommittedWithout]():
            return 2
        return 3

    def take_memory(deinit self) raises Self -> MemoryError:
        var arm = self^.into_parts()
        if arm.isa[_Memory]():
            return arm^.unwrap[_Memory]().take()
        raise Self(unsafe_arm=arm^)

    def take_client(deinit self) raises Self -> Self.E:
        var arm = self^.into_parts()
        if arm.isa[_Client[Self.E]]():
            return arm^.unwrap[_Client[Self.E]]().take()
        raise Self(unsafe_arm=arm^)

    def take_invalidation(deinit self) raises Self -> InvalidationError:
        var arm = self^.into_parts()
        if arm.isa[_CommittedWithout]():
            return arm^.unwrap[_CommittedWithout]().take()
        raise Self(unsafe_arm=arm^)

    def into_parts(
        deinit self,
    ) -> Variant[_Memory, _Client[Self.E], _CommittedWithout, _Consumed]:
        return self._arm^


struct RpcMiddlewareMutationError[
    E: Movable & Deinitable, M: Movable & Deinitable
](Movable):
    var _arm: Variant[
        _Memory,
        _Client[Self.E],
        _CommittedAfter[Self.M],
        _CommittedWithout,
        _Consumed,
    ]

    def __init__(
        out self,
        *,
        var unsafe_arm: Variant[
            _Memory,
            _Client[Self.E],
            _CommittedAfter[Self.M],
            _CommittedWithout,
            _Consumed,
        ],
    ):
        self._arm = unsafe_arm^

    @staticmethod
    def memory(var error: MemoryError) -> Self:
        return Self(
            unsafe_arm=Variant[
                _Memory,
                _Client[Self.E],
                _CommittedAfter[Self.M],
                _CommittedWithout,
                _Consumed,
            ](_Memory(error^))
        )

    @staticmethod
    def client(var error: Self.E) -> Self:
        return Self(
            unsafe_arm=Variant[
                _Memory,
                _Client[Self.E],
                _CommittedAfter[Self.M],
                _CommittedWithout,
                _Consumed,
            ](_Client[Self.E](error^))
        )

    @staticmethod
    def committed_with_middleware_failure(var error: Self.M) -> Self:
        return Self(
            unsafe_arm=Variant[
                _Memory,
                _Client[Self.E],
                _CommittedAfter[Self.M],
                _CommittedWithout,
                _Consumed,
            ](_CommittedAfter[Self.M](error^))
        )

    @staticmethod
    def committed_without_invalidation(var error: InvalidationError) -> Self:
        return Self(
            unsafe_arm=Variant[
                _Memory,
                _Client[Self.E],
                _CommittedAfter[Self.M],
                _CommittedWithout,
                _Consumed,
            ](_CommittedWithout(error^))
        )

    @staticmethod
    def input_consumed() -> Self:
        return Self(
            unsafe_arm=Variant[
                _Memory,
                _Client[Self.E],
                _CommittedAfter[Self.M],
                _CommittedWithout,
                _Consumed,
            ](_Consumed())
        )

    def kind(self) -> Int:
        if self._arm.isa[_Memory]():
            return 0
        if self._arm.isa[_Client[Self.E]]():
            return 1
        if self._arm.isa[_CommittedAfter[Self.M]]():
            return 2
        if self._arm.isa[_CommittedWithout]():
            return 3
        return 4

    def take_memory(deinit self) raises Self -> MemoryError:
        var arm = self^.into_parts()
        if arm.isa[_Memory]():
            return arm^.unwrap[_Memory]().take()
        raise Self(unsafe_arm=arm^)

    def take_client(deinit self) raises Self -> Self.E:
        var arm = self^.into_parts()
        if arm.isa[_Client[Self.E]]():
            return arm^.unwrap[_Client[Self.E]]().take()
        raise Self(unsafe_arm=arm^)

    def take_invalidation(deinit self) raises Self -> InvalidationError:
        var arm = self^.into_parts()
        if arm.isa[_CommittedWithout]():
            return arm^.unwrap[_CommittedWithout]().take()
        raise Self(unsafe_arm=arm^)

    def take_after(deinit self) raises Self -> Self.M:
        var arm = self^.into_parts()
        if arm.isa[_CommittedAfter[Self.M]]():
            return arm^.unwrap[_CommittedAfter[Self.M]]().take()
        raise Self(unsafe_arm=arm^)

    def into_parts(
        deinit self,
    ) -> Variant[
        _Memory,
        _Client[Self.E],
        _CommittedAfter[Self.M],
        _CommittedWithout,
        _Consumed,
    ]:
        return self._arm^
