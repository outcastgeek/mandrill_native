"""Ordinary sorted object owners funded by selected R memory."""
from ..strings import SchemaString
from ..issue import SchemaIssue, SchemaIssueKind
from ..json import _equal
from ...memory.storage import PreparedMemory, MemoryError, _checked_add
from ...memory.buffer import PreparedValues


@fieldwise_init
struct OwnedObjectEntry[A: Movable & Deinitable](Movable):
    var name: SchemaString
    var value: Self.A

    def into_parts(deinit self) -> Tuple[SchemaString, Self.A]:
        return self.name^, self.value^


def _before(
    left: Span[mut=False, UInt8, _], right: Span[mut=False, UInt8, _]
) -> Bool:
    for index in range(min(len(left), len(right))):
        if left[index] != right[index]:
            return left[index] < right[index]
    return len(left) < len(right)


struct OwnedObjectValue[A: Movable & Deinitable](Movable, Sized):
    var _entries: PreparedValues[OwnedObjectEntry[Self.A]]
    var _memory: PreparedMemory

    def __init__(
        out self, memory: PreparedMemory, capacity: Int = 0
    ) raises MemoryError:
        self._memory = memory.try_clone()
        self._entries = PreparedValues[OwnedObjectEntry[Self.A]](
            memory, capacity
        )

    def __deinit__(deinit self):
        _ = self._entries^
        _ = self._memory^

    @staticmethod
    def reserve(memory: PreparedMemory, count: Int) raises MemoryError -> Self:
        return Self(memory, count)

    def __len__(self) -> Int:
        return len(self._entries)

    def remaining(self) -> Int:
        return len(self)

    def capacity(self) -> Int:
        return self._entries.capacity()

    def entries(
        self,
    ) -> Span[mut=False, OwnedObjectEntry[Self.A], origin_of(self)]:
        var entries = self._entries.as_span()
        return Span(
            unsafe_ptr=Pointer[OwnedObjectEntry[Self.A], origin_of(self)](
                unsafe_from_address=Int(entries.unsafe_ptr())
            ),
            length=len(entries),
        )

    def as_slice(
        self,
    ) -> Span[mut=False, OwnedObjectEntry[Self.A], origin_of(self)]:
        return self.entries()

    def name(ref self, index: Int) raises SchemaIssue -> ref[self] SchemaString:
        if index < 0 or index >= len(self):
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        ref entry = self._entries._unsafe_at(index)
        return Pointer[SchemaString, origin_of(self)](
            unsafe_from_address=Int(Pointer(to=entry.name))
        )[]

    def value(ref self, index: Int) raises SchemaIssue -> ref[self] Self.A:
        if index < 0 or index >= len(self):
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        ref entry = self._entries._unsafe_at(index)
        return Pointer[Self.A, origin_of(self)](
            unsafe_from_address=Int(Pointer(to=entry.value))
        )[]

    def push(
        mut self, var name: SchemaString, var value: Self.A
    ) raises SchemaIssue:
        var text = name.as_span()
        var entries = self.entries()
        for index in range(len(entries)):
            if _equal(entries[index].name.as_span(), text):
                var issue = SchemaIssue(SchemaIssueKind.duplicate_field)
                try:
                    issue.detail = name.segment()
                except error:
                    raise SchemaIssue.backing(error)
                raise issue^
        try:
            var needed = _checked_add(len(self), 1)
            var cap = self.capacity()
            if needed > cap:
                var grown = needed
                if cap <= Int.max // 2:
                    grown = max(needed, cap * 2)
                try:
                    self._entries.reserve_capacity(self._memory, grown)
                except error:
                    if grown > needed:
                        self._entries.reserve_capacity(self._memory, needed)
                    else:
                        raise error^
        except error:
            raise SchemaIssue.backing(error)
        var incoming: Optional[OwnedObjectEntry[Self.A]] = OwnedObjectEntry[
            Self.A
        ](name^, value^)
        var count = len(self)
        for _ in range(count):
            var next = self._entries.pop_front()
            var current = next.take()
            if incoming and _before(
                incoming.value().name.as_span(), current.name.as_span()
            ):
                self._entries._unsafe_append_reserved(incoming.take())
            self._entries._unsafe_append_reserved(current^)
        if incoming:
            self._entries._unsafe_append_reserved(incoming.take())

    def take_next(mut self) -> Optional[OwnedObjectEntry[Self.A]]:
        return self._entries.pop_front()

    def remove_first(mut self) -> Optional[OwnedObjectEntry[Self.A]]:
        return self.take_next()

    def take_named(
        mut self, name: Span[mut=False, UInt8, _]
    ) -> Optional[Self.A]:
        var selected = -1
        var entries = self.entries()
        for index in range(len(entries)):
            if _equal(entries[index].name.as_span(), name):
                selected = index
                break
        if selected < 0:
            return None
        var result: Optional[Self.A] = None
        var count = len(self)
        for index in range(count):
            var next = self._entries.pop_front()
            var current = next.take()
            if index == selected:
                var key, value = current^.into_parts()
                _ = key^
                result = value^
            else:
                self._entries._unsafe_append_reserved(current^)
        return result^
