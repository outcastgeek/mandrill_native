"""Actual prepared object entries; names and move-only values retain their owners."""
from ..json import PreparedJsonString, _equal
from ..prepared_array import PreparedJsonArray, PreparedJsonArrayPool
from ..issue import SchemaIssue
from ...memory.storage import MemoryError
from ...memory.buffer import PreparedValues
from std.builtin.rebind import rebind_var


trait PreparedObjectEntryIterator(Deinitable, Movable):
    comptime Value: Movable & Deinitable

    def take_next(mut self) -> Optional[Tuple[PreparedJsonString, Self.Value]]:
        ...


@fieldwise_init
struct PreparedObjectEntries[A: Movable & Deinitable](
    PreparedObjectEntryIterator
):
    comptime Value = Self.A
    var rows: PreparedValues[Tuple[PreparedJsonString, Self.A]]

    def take_next(mut self) -> Optional[Tuple[PreparedJsonString, Self.A]]:
        return self.rows.pop_front()


struct PreparedObjectEntry[A: Movable & Deinitable](Movable):
    var _name: PreparedJsonString
    var _value: Self.A

    def __init__(out self, var name: PreparedJsonString, var value: Self.A):
        self._name = name^
        self._value = value^

    def name(
        self,
    ) raises SchemaIssue -> Span[mut=False, UInt8, origin_of(self)]:
        return self._name.as_span()

    def value(ref self) -> ref[self] Self.A:
        return self._value

    def into_parts(deinit self) -> Tuple[PreparedJsonString, Self.A]:
        return self._name^, self._value^


struct PreparedObjectValue[A: Movable & Deinitable](Movable, Sized):
    var _entries: PreparedJsonArray[PreparedObjectEntry[Self.A]]

    def __init__(
        out self, var entries: PreparedJsonArray[PreparedObjectEntry[Self.A]]
    ):
        self._entries = entries^

    @staticmethod
    def reserve(
        pool: PreparedJsonArrayPool[PreparedObjectEntry[Self.A]],
    ) raises MemoryError -> Self:
        return Self(pool.reserve())

    @staticmethod
    def try_from_iter[
        I: PreparedObjectEntryIterator
    ](
        pool: PreparedJsonArrayPool[PreparedObjectEntry[Self.A]], var entries: I
    ) raises MemoryError -> Self where (I.Value == Self.A):
        # Admission precedes even the first iterator callback. Failure drops
        # the untouched iterator or the exact partially initialized owner.
        var result = Self.reserve(pool)
        while True:
            var next = entries.take_next()
            if not next:
                return result^
            var pair = next.take()
            var name, value = rebind_var[Tuple[PreparedJsonString, Self.A]](
                pair^
            )
            result._insert_or_replace(name^, value^)

    @staticmethod
    def try_from_iter(
        pool: PreparedJsonArrayPool[PreparedObjectEntry[Self.A]],
        var entries: PreparedValues[Tuple[PreparedJsonString, Self.A]],
    ) raises MemoryError -> Self:
        return Self.try_from_iter(pool, PreparedObjectEntries[Self.A](entries^))

    def _insert_or_replace(
        mut self, var name: PreparedJsonString, var value: Self.A
    ) raises MemoryError:
        var position = -1
        try:
            var text = name.as_span()
            var entries = self.entries()
            for index in range(len(entries)):
                if _equal(entries[index].name(), text):
                    position = index
                    break
        except issue:
            if issue.memory:
                raise issue.memory.value().copy()
            raise MemoryError(MemoryError.InvalidLayout)
        if position >= 0:
            # The actual array is exclusive. Replace only the initialized
            # value; its original name owner and input position stay intact.
            ref entries = self._entries._unsafe_owner.value().vector.value()
            entries._unsafe_at(position)._value = value^
        else:
            self.push(name^, value^)

    def __len__(self) -> Int:
        return len(self._entries)

    def remaining(self) -> Int:
        return len(self)

    def capacity(self) -> Int:
        return self._entries.capacity()

    def entries(
        self,
    ) -> Span[mut=False, PreparedObjectEntry[Self.A], origin_of(self)]:
        return self._entries.as_slice()

    def as_slice(
        self,
    ) -> Span[mut=False, PreparedObjectEntry[Self.A], origin_of(self)]:
        return self.entries()

    def take_next(mut self) -> Optional[PreparedObjectEntry[Self.A]]:
        return self._entries.remove_first()

    def remove_first(mut self) -> Optional[PreparedObjectEntry[Self.A]]:
        return self.take_next()

    def take_named(
        mut self, name: Span[mut=False, UInt8, _]
    ) raises SchemaIssue -> Optional[Self.A]:
        var position = -1
        for index in range(len(self)):
            if _equal(self._entries.as_slice()[index].name(), name):
                position = index
                break
        if position < 0:
            return None
        # Rotate initialized owners, rather than copying or exposing a mutable
        # span. The freed slot admits each original owner without allocation.
        var result: Optional[Self.A] = None
        var count = len(self)
        for index in range(count):
            var next = self._entries.remove_first()
            var entry = next.take()
            if index == position:
                var original, value = entry^.into_parts()
                _ = original^
                result = value^
            else:
                try:
                    self._entries.append(entry^)
                except error:
                    raise SchemaIssue.backing(error)
        return result^

    def push(
        mut self, var name: PreparedJsonString, var value: Self.A
    ) raises MemoryError:
        self._entries.append(PreparedObjectEntry[Self.A](name^, value^))

    def into_entries(
        deinit self,
    ) -> PreparedJsonArray[PreparedObjectEntry[Self.A]]:
        return self._entries^
