"""Cold bounded iterables whose fresh invocation values may be move-only."""
from std.collections import Array
from ..memory.buffer import PreparedValues
from ..core.capture import require_owned_capture, UnsafeAuditedCapture
from ..core.computation import HasMemory, Exit
from ..core.outcome import FailureReason
from ..runtime.poll import RunContext
from .pull import PreparedStreamPull
from .stream_transform import StreamPlan


struct IterablePull[
    A: Movable & Deinitable, E: Movable & Deinitable, count: Int
](PreparedStreamPull, UnsafeAuditedCapture):
    comptime Item = Self.A
    comptime Error = Self.E
    var _items: Array[Optional[Self.A], Self.count]
    var _next: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()

    def __init__(out self, var items: Array[Self.A, Self.count]):
        Self.audit_capture()
        self._items = Array[Optional[Self.A], Self.count]()
        self._next = 0
        var index = 0
        for item in items^:
            self._items[index] = item^
            index += 1

    @staticmethod
    def make[
        I: Movable & Deinitable,
        R: HasMemory,
        factory: def(I, mut R) thin -> Exit[Array[Self.A, Self.count], Self.E],
    ](input: I, mut env: R) -> Exit[Self, Self.E]:
        var created = factory(input, env)
        try:
            return Exit[Self, Self.E].success(Self(created^.take()))
        except reason:
            return Exit[Self, Self.E].failure(reason^)

    def poll_next(
        mut self, mut context: RunContext
    ) -> Optional[Exit[Optional[Self.A], Self.E]]:
        if context.interrupted():
            return Exit[Optional[Self.A], Self.E].failure(
                FailureReason[Self.E].interrupted()
            )
        if self._next == Self.count:
            return Exit[Optional[Self.A], Self.E].success(None)
        var item = self._items[self._next].take()
        self._next += 1
        return Exit[Optional[Self.A], Self.E].success(item^)

    def poll_close(
        mut self, mut context: RunContext
    ) -> Optional[Exit[NoneType, Self.E]]:
        while self._next < Self.count:
            self._items[self._next] = None
            self._next += 1
        return Exit[NoneType, Self.E].success(None)


def from_iterable[
    I: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    count: Int,
    factory: def(I, mut R) thin -> Exit[Array[A, count], E],
]() -> StreamPlan[
    I,
    IterablePull[A, E, count],
    R,
    IterablePull[A, E, count].make[I, R, factory],
]:
    """Make fresh owned values per run, after stream/source storage admission.

    The fixed bound is part of the actual source layout. No element is cloned;
    each successful pull transfers one value and close retires unread values.
    """
    require_owned_capture[I]()
    require_owned_capture[A]()
    require_owned_capture[E]()
    return StreamPlan[
        I,
        IterablePull[A, E, count],
        R,
        IterablePull[A, E, count].make[I, R, factory],
    ]()


trait OwnedStreamIterator(Deinitable, Movable):
    """Synchronous iterator whose retained state/items satisfy owned capture."""

    comptime Item: Movable & Deinitable

    def next(mut self) -> Optional[Self.Item]:
        ...


struct PreparedIterator[T: Movable & Deinitable](
    OwnedStreamIterator, UnsafeAuditedCapture
):
    comptime Item = Self.T
    var _values: PreparedValues[Self.T]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()
        require_owned_capture[PreparedValues[Self.T]]()

    def __init__(out self, var values: PreparedValues[Self.T]):
        Self.audit_capture()
        self._values = values^

    def next(mut self) -> Optional[Self.T]:
        return self._values.pop_front()


struct IteratorPull[Iterator: OwnedStreamIterator, E: Movable & Deinitable](
    PreparedStreamPull, UnsafeAuditedCapture
):
    comptime Item = Self.Iterator.Item
    comptime Error = Self.E
    var _iterator: Optional[Self.Iterator]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Iterator]()
        require_owned_capture[Self.Item]()
        require_owned_capture[Self.E]()

    def __init__(out self, var iterator: Self.Iterator):
        Self.audit_capture()
        self._iterator = iterator^

    @staticmethod
    def make[
        I: Movable & Deinitable,
        R: HasMemory,
        factory: def(I, mut R) thin -> Exit[Self.Iterator, Self.E],
    ](input: I, mut env: R) -> Exit[Self, Self.E]:
        var created = factory(input, env)
        try:
            return Exit[Self, Self.E].success(Self(created^.take()))
        except reason:
            return Exit[Self, Self.E].failure(reason^)

    def poll_next(
        mut self, mut context: RunContext
    ) -> Optional[Exit[Optional[Self.Item], Self.E]]:
        if context.interrupted():
            return Exit[Optional[Self.Item], Self.E].failure(
                FailureReason[Self.E].interrupted()
            )
        if not self._iterator:
            return Exit[Optional[Self.Item], Self.E].success(None)
        var value = self._iterator.value().next()
        if not value:
            self._iterator = None
        return Exit[Optional[Self.Item], Self.E].success(value^)

    def poll_close(
        mut self, mut context: RunContext
    ) -> Optional[Exit[NoneType, Self.E]]:
        self._iterator = None
        return Exit[NoneType, Self.E].success(None)


def from_iterable[
    I: Movable & Deinitable,
    Iterator: OwnedStreamIterator,
    E: Movable & Deinitable,
    R: HasMemory,
    factory: def(I, mut R) thin -> Exit[Iterator, E],
]() -> StreamPlan[
    I,
    IteratorPull[Iterator, E],
    R,
    IteratorPull[Iterator, E].make[I, R, factory],
]:
    """Own a fresh iterator per invocation without assuming a static length."""
    require_owned_capture[I]()
    require_owned_capture[Iterator]()
    require_owned_capture[Iterator.Item]()
    require_owned_capture[E]()
    return StreamPlan[
        I,
        IteratorPull[Iterator, E],
        R,
        IteratorPull[Iterator, E].make[I, R, factory],
    ]()
