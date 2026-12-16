"""Immutable region-backed URI, ordered protocol and close-description owners."""
from std.sys import size_of
from std.collections import Array
from ..core.capture import UnsafeAuditedCapture
from ..memory.storage import (
    MemoryPlan,
    PreparedMemory,
    Partition,
    SlotPool,
    PoolLease,
    SharedSlot,
    MemoryError,
    _checked_add,
    _checked_mul,
)
from ..memory.buffer import PreparedValues
from ..cache.index import _row_bytes, _prepare_rows


@fieldwise_init
struct WebSocketMetadataCapacity(ImplicitlyCopyable):
    var uris: Int
    var uri_bytes: Int
    var protocol_sets: Int
    var protocols_per_set: Int
    var protocol_bytes: Int
    var close_descriptions: Int
    var close_description_bytes: Int

    def validate(self) raises MemoryError:
        if (
            self.uris < 0
            or self.uri_bytes < 0
            or self.protocol_sets < 0
            or self.protocols_per_set < 0
            or self.protocol_bytes < 0
            or self.close_descriptions < 0
            or self.close_description_bytes < 0
        ):
            raise MemoryError(MemoryError.InvalidRange)


@fieldwise_init
struct _ProtocolCell(Movable, UnsafeAuditedCapture):
    var entries: PreparedValues[PreparedValues[UInt8]]
    var used: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def clear(mut self):
        for index in range(len(self.entries)):
            while case .some(var byte) = self.entries._unsafe_at(index).pop():
                _ = byte
        self.used = 0


def _copy_text(
    mut cell: PreparedValues[UInt8], value: StringSpan
) raises MemoryError:
    if value.byte_length() > cell.capacity():
        raise MemoryError(
            MemoryError.ValueTooLarge, value.byte_length(), cell.capacity()
        )
    while cell.pop():
        pass
    var bytes = value.as_bytes()
    for index in range(len(bytes)):
        cell._unsafe_append_reserved(bytes[index])


def _text(cell: PreparedValues[UInt8]) -> StringSpan[origin_of(cell)]:
    var bytes = cell.as_span()
    return StringSpan(
        unsafe_from_utf8=Span(
            unsafe_ptr=Pointer[UInt8, origin_of(cell)](
                unsafe_from_address=Int(bytes.unsafe_ptr())
            ),
            length=len(bytes),
        )
    )


struct _Uri:
    pass


struct _Description:
    pass


struct _ProtocolRows:
    pass


struct _ProtocolEntries:
    pass


struct _ProtocolBytes:
    pass


@fieldwise_init
struct WebSocketMetadataMemory(Movable, UnsafeAuditedCapture):
    var uris: SlotPool[PreparedValues[UInt8]]
    var protocol_sets: SlotPool[_ProtocolCell]
    var descriptions: SlotPool[PreparedValues[UInt8]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @staticmethod
    def storage_bytes(
        capacity: WebSocketMetadataCapacity,
    ) raises MemoryError -> Int:
        capacity.validate()
        var total = _row_bytes[UInt8](capacity.uris, capacity.uri_bytes)
        total = _checked_add(
            total,
            _row_bytes[UInt8](
                capacity.close_descriptions, capacity.close_description_bytes
            ),
        )
        total = _checked_add(
            total,
            PreparedMemory.storage_bytes(
                capacity.protocol_sets, size_of[_ProtocolCell]()
            ),
        )
        total = _checked_add(
            total,
            PreparedMemory.storage_bytes(
                capacity.protocol_sets,
                max(
                    1,
                    _checked_mul(
                        capacity.protocols_per_set,
                        size_of[PreparedValues[UInt8]](),
                    ),
                ),
            ),
        )
        return _checked_add(
            total,
            PreparedMemory.storage_bytes(
                _checked_mul(
                    capacity.protocol_sets, capacity.protocols_per_set
                ),
                max(1, capacity.protocol_bytes),
            ),
        )

    @staticmethod
    def prepare(
        plan: MemoryPlan, capacity: WebSocketMetadataCapacity
    ) raises MemoryError -> Self:
        _ = Self.storage_bytes(capacity)
        var uris = _prepare_rows[UInt8, _Uri](
            plan, capacity.uris, capacity.uri_bytes
        )
        var descriptions = _prepare_rows[UInt8, _Description](
            plan, capacity.close_descriptions, capacity.close_description_bytes
        )
        var bytes = plan.partition(
            Partition[_ProtocolBytes](
                _checked_mul(
                    capacity.protocol_sets, capacity.protocols_per_set
                ),
                max(1, capacity.protocol_bytes),
            )
        )
        var entries = plan.partition(
            Partition[_ProtocolEntries](
                capacity.protocol_sets,
                max(
                    1,
                    _checked_mul(
                        capacity.protocols_per_set,
                        size_of[PreparedValues[UInt8]](),
                    ),
                ),
            )
        )
        var cells = plan.partition(
            Partition[_ProtocolRows](
                capacity.protocol_sets, size_of[_ProtocolCell]()
            )
        )

        def initialize(
            index: Int,
        ) raises MemoryError {bytes, entries, capacity} -> _ProtocolCell:
            var values = PreparedValues[PreparedValues[UInt8]](
                entries._memory, capacity.protocols_per_set
            )
            for _ in range(capacity.protocols_per_set):
                values._unsafe_append_reserved(
                    PreparedValues[UInt8](
                        bytes._memory, capacity.protocol_bytes
                    )
                )
            return _ProtocolCell(values^, 0)

        return Self(
            uris^, cells^.prepare_pool[_ProtocolCell](initialize), descriptions^
        )

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.uris.try_clone(),
            self.protocol_sets.try_clone(),
            self.descriptions.try_clone(),
        )

    def uri(
        self, value: StringSpan
    ) raises MemoryError -> WebSocketMetadataText:
        var storage = WebSocketTextStorage(Optional(self.uris.try_checkout()))
        return storage^.finish(value)

    def reserve_close_description(
        self,
    ) raises MemoryError -> WebSocketTextStorage:
        return WebSocketTextStorage(Optional(self.descriptions.try_checkout()))

    def protocols[
        text_origin: ImmOrigin, values_origin: ImmOrigin
    ](
        self, values: Span[mut=False, StringSpan[text_origin], values_origin]
    ) raises MemoryError -> WebSocketProtocols:
        var storage = _ProtocolStorage(
            Optional(self.protocol_sets.try_checkout())
        )
        storage.slot.value().value().clear()
        for index in range(len(values)):
            ref cell = storage.slot.value().value()
            if cell.used == len(cell.entries):
                raise MemoryError(MemoryError.NoSlot)
            _copy_text(cell.entries._unsafe_at(cell.used), values[index])
            cell.used += 1
        return WebSocketProtocols(Optional(storage.slot.take().share()))

    def protocols[
        text_origin: ImmOrigin, count: Int
    ](
        self, values: Array[StringSpan[text_origin], count]
    ) raises MemoryError -> WebSocketProtocols:
        return self.protocols(Span(values))

    def protocols[
        text_origin: ImmOrigin
    ](
        self, values: List[StringSpan[text_origin]]
    ) raises MemoryError -> WebSocketProtocols:
        return self.protocols(Span(values))


@fieldwise_init
struct WebSocketTextStorage(Movable, UnsafeAuditedCapture):
    var slot: Optional[PoolLease[PreparedValues[UInt8]]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def finish(
        deinit self, value: StringSpan
    ) raises MemoryError -> WebSocketMetadataText:
        if not self.slot:
            raise MemoryError(MemoryError.UnsupportedRunContract)
        _copy_text(self.slot.value().value(), value)
        return WebSocketMetadataText(Optional(self.slot.take().share()))

    def __deinit__(deinit self):
        if self.slot:
            while self.slot.value().value().pop():
                pass
        _ = self.slot^


struct WebSocketMetadataText(Movable, Sized, UnsafeAuditedCapture, Writable):
    var slot: Optional[SharedSlot[PreparedValues[UInt8]]]

    def __init__(out self):
        self.slot = None

    def __init__(
        out self, var slot: Optional[SharedSlot[PreparedValues[UInt8]]]
    ):
        self.slot = slot^

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __len__(self) -> Int:
        if self.slot:
            return len(self.slot.value().value())
        return 0

    def is_empty(self) -> Bool:
        return len(self) == 0

    def as_str(self) -> StringSpan[origin_of(self)]:
        if self.slot:
            var bytes = self.slot.value().value().as_span()
            return StringSpan(
                unsafe_from_utf8=Span(
                    unsafe_ptr=Pointer[UInt8, origin_of(self)](
                        unsafe_from_address=Int(bytes.unsafe_ptr())
                    ),
                    length=len(bytes),
                )
            )
        return StringSpan(
            unsafe_from_utf8=Span[mut=False, UInt8, origin_of(self)]()
        )

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.as_str())

    def write_repr_to(self, mut writer: Some[Writer]):
        self.as_str().write_repr_to(writer)

    def try_clone(self) raises MemoryError -> Self:
        if self.slot:
            return Self(Optional(self.slot.value().try_clone()))
        return Self()

    def __deinit__(deinit self):
        if self.slot:
            var last = self.slot.take().into_last()
            if last:
                while last.value().value().pop():
                    pass
            _ = last^


@fieldwise_init
struct _ProtocolStorage(Movable):
    var slot: Optional[PoolLease[_ProtocolCell]]

    def __deinit__(deinit self):
        if self.slot:
            self.slot.value().value().clear()
        _ = self.slot^


@fieldwise_init
struct WebSocketProtocolError(Equatable, ImplicitlyCopyable):
    comptime Unoffered = 1

    @staticmethod
    def unoffered() -> Self:
        return Self()

    def kind(self) -> Int:
        return Self.Unoffered

    def __eq__(self, other: Self) -> Bool:
        return True


struct WebSocketProtocols(Iterable, Movable, Sized, UnsafeAuditedCapture):
    comptime IteratorType[
        iterable_mut: Bool, //, iterable_origin: Origin[mut=iterable_mut]
    ]: Iterator = _ProtocolIterator[iterable_origin]
    var slot: Optional[SharedSlot[_ProtocolCell]]

    def __init__(out self):
        self.slot = None

    def __init__(out self, var slot: Optional[SharedSlot[_ProtocolCell]]):
        self.slot = slot^

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __len__(self) -> Int:
        if self.slot:
            return self.slot.value().value().used
        return 0

    def is_empty(self) -> Bool:
        return len(self) == 0

    def get(self, index: Int) raises MemoryError -> StringSpan[origin_of(self)]:
        if index < 0 or index >= len(self):
            raise MemoryError(MemoryError.InvalidRange)
        var bytes = (
            self.slot.value().value().entries._unsafe_at(index).as_span()
        )
        return StringSpan(
            unsafe_from_utf8=Span(
                unsafe_ptr=Pointer[UInt8, origin_of(self)](
                    unsafe_from_address=Int(bytes.unsafe_ptr())
                ),
                length=len(bytes),
            )
        )

    def try_clone(self) raises MemoryError -> Self:
        if self.slot:
            return Self(Optional(self.slot.value().try_clone()))
        return Self()

    def __iter__(ref self) -> Self.IteratorType[origin_of(self)]:
        return self.iter()

    def iter(ref self) -> Self.IteratorType[origin_of(self)]:
        var cell: Optional[Pointer[_ProtocolCell, origin_of(self)]] = None
        if self.slot:
            cell = Pointer[_ProtocolCell, origin_of(self)](
                unsafe_from_address=Int(Pointer(to=self.slot.value().value()))
            )
        return _ProtocolIterator[origin_of(self)](cell, 0, len(self))

    def select(
        deinit self, value: StringSpan
    ) raises WebSocketProtocolError -> WebSocketProtocol:
        for index in range(len(self)):
            if (
                _text(self.slot.value().value().entries._unsafe_at(index))
                == value
            ):
                return self^.select_index(index)
        raise WebSocketProtocolError.unoffered()

    def select_index(
        deinit self, index: Int
    ) raises WebSocketProtocolError -> WebSocketProtocol:
        if index < 0 or index >= len(self):
            raise WebSocketProtocolError.unoffered()
        return WebSocketProtocol(self.slot.take(), index)

    def __deinit__(deinit self):
        if self.slot:
            var last = self.slot.take().into_last()
            if last:
                last.value().value().clear()
            _ = last^


@fieldwise_init
struct WebSocketProtocol(Movable, UnsafeAuditedCapture):
    var protocols: SharedSlot[_ProtocolCell]
    var index: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def as_str(self) -> StringSpan[origin_of(self)]:
        var bytes = (
            self.protocols.value().entries._unsafe_at(self.index).as_span()
        )
        return StringSpan(
            unsafe_from_utf8=Span(
                unsafe_ptr=Pointer[UInt8, origin_of(self)](
                    unsafe_from_address=Int(bytes.unsafe_ptr())
                ),
                length=len(bytes),
            )
        )

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.protocols.try_clone(), self.index)

    def __deinit__(deinit self):
        var last = self.protocols^.into_last()
        if last:
            last.value().value().clear()
        _ = last^


@fieldwise_init
struct _ProtocolIterator[origin: Origin](Iterator, Movable, Sized):
    comptime Element = StringSpan[Self.origin]
    var cell: Optional[Pointer[_ProtocolCell, Self.origin]]
    var position: Int
    var total: Int

    def __len__(self) -> Int:
        return self.total - self.position

    def __next__(mut self) raises StopIteration -> Self.Element:
        if self.position == self.total:
            raise StopIteration()
        var bytes = (
            self.cell.value()[].entries._unsafe_at(self.position).as_span()
        )
        self.position += 1
        return StringSpan(
            unsafe_from_utf8=Span(
                unsafe_ptr=Pointer[UInt8, Self.origin](
                    unsafe_from_address=Int(bytes.unsafe_ptr())
                ),
                length=len(bytes),
            )
        )
