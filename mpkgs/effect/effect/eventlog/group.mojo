"""Checked event-tag registration with ordinary R-grown and fixed storage."""
from .types import EventGroupId, EventTag, EventVersion
from ..memory.storage import PreparedMemory, MemoryError
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..cache.index import CacheList
from .definition_view import EventDefinitionView as TypedDefinitionView


trait EventMetadataView(Movable):
    def group(ref self) -> ref[self] EventGroupId:
        ...

    def tag(ref self) -> ref[self] EventTag:
        ...

    def version(self) -> EventVersion:
        ...


struct EventGroupError(Movable, UnsafeAuditedCapture):
    comptime GroupMismatch = 1
    comptime DuplicateTag = 2
    comptime StorageRefused = 3
    var code: Int
    var tag: Optional[EventTag]
    var version: Optional[EventVersion]
    var memory: Optional[MemoryError]

    def __init__(
        out self,
        code: Int,
        var tag: Optional[EventTag] = None,
        version: Optional[EventVersion] = None,
        var memory: Optional[MemoryError] = None,
    ):
        self.code = code
        self.tag = tag^
        self.version = version.copy()
        self.memory = memory^

    @staticmethod
    def refused(var error: MemoryError) -> Self:
        return Self(Self.StorageRefused, memory=error^)

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[EventTag]()
        require_owned_capture[MemoryError]()


@fieldwise_init
struct _RegisteredEvent(Movable):
    var tag: EventTag
    var version: EventVersion


struct EventGroup[capacity: Int = -1](Movable, UnsafeAuditedCapture):
    comptime fixed_capacity = Self.capacity if Self.capacity >= 0 else 0
    var _id: EventGroupId
    var _events: Array[Optional[_RegisteredEvent], Self.fixed_capacity]
    var _ordinary: Optional[CacheList[_RegisteredEvent]]
    var _count: Int

    def __init__(out self, var id: EventGroupId):
        comptime assert (
            Self.capacity >= 0
        ), "ordinary EventGroup requires selected memory"
        self._id = id^
        self._events = Array[Optional[_RegisteredEvent], Self.fixed_capacity]()
        self._ordinary = None
        self._count = 0

    def __init__(
        out self, var id: EventGroupId, memory: PreparedMemory
    ) raises MemoryError:
        self._id = id^
        self._events = Array[Optional[_RegisteredEvent], Self.fixed_capacity]()
        self._ordinary = None
        self._count = 0
        comptime if Self.capacity < 0:
            self._ordinary = CacheList[_RegisteredEvent](memory)

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[EventGroupId]()
        require_owned_capture[EventTag]()

    @staticmethod
    def new(
        var id: EventGroupId, memory: PreparedMemory
    ) raises MemoryError -> Self:
        return Self(id^, memory)

    @staticmethod
    def from_event[
        D: EventMetadataView
    ](var id: EventGroupId, first: D) raises EventGroupError -> Self:
        var result = Self(id^)
        result.register(first)
        return result^

    @staticmethod
    def from_event[
        D: EventMetadataView
    ](
        var id: EventGroupId, first: D, memory: PreparedMemory
    ) raises EventGroupError -> Self:
        var result: Self
        try:
            result = Self.new(id^, memory)
        except error:
            raise EventGroupError.refused(error^)
        result.register(first)
        return result^

    @staticmethod
    def from_definition[
        D: TypedDefinitionView
    ](var id: EventGroupId, first: D) raises EventGroupError -> Self:
        return Self.from_event(id^, first.definition())

    @staticmethod
    def from_definition[
        D: TypedDefinitionView
    ](
        var id: EventGroupId, first: D, memory: PreparedMemory
    ) raises EventGroupError -> Self:
        return Self.from_event(id^, first.definition(), memory)

    def _matches(
        self, index: Int, tag: EventTag, version: EventVersion
    ) -> Bool:
        comptime if Self.capacity < 0:
            ref entry = self._ordinary.value().get(index)
            return entry.tag == tag and entry.version == version
        else:
            ref entry = self._events[index].value()
            return entry.tag == tag and entry.version == version

    def register[
        D: EventMetadataView
    ](mut self, definition: D) raises EventGroupError:
        if self._id != definition.group():
            raise EventGroupError(EventGroupError.GroupMismatch)
        var version = definition.version()
        for index in range(self._count):
            if self._matches(index, definition.tag(), version):
                var duplicate: EventTag
                try:
                    duplicate = definition.tag().try_clone()
                except error:
                    raise EventGroupError.refused(error^)
                raise EventGroupError(
                    EventGroupError.DuplicateTag, duplicate^, version
                )
        comptime if Self.capacity >= 0:
            if self._count == Self.capacity:
                raise EventGroupError.refused(
                    MemoryError(MemoryError.NoSlot, 1, 0)
                )
        var tag: EventTag
        try:
            tag = definition.tag().try_clone()
        except error:
            raise EventGroupError.refused(error^)
        comptime if Self.capacity < 0:
            try:
                self._ordinary.value().append(_RegisteredEvent(tag^, version))
            except error:
                raise EventGroupError.refused(error^)
        else:
            self._events[self._count] = _RegisteredEvent(tag^, version)
        self._count += 1

    def register_definition[
        D: TypedDefinitionView
    ](mut self, definition: D) raises EventGroupError:
        self.register(definition.definition())

    def id(ref self) -> ref[self] EventGroupId:
        return self._id

    def contains(self, tag: EventTag, version: EventVersion) -> Bool:
        for index in range(self._count):
            if self._matches(index, tag, version):
                return True
        return False

    def contains(
        self, group: EventGroupId, tag: EventTag, version: EventVersion
    ) -> Bool:
        return self._id == group and self.contains(tag, version)


# Metadata registration and typed definition access are distinct contracts.
comptime EventDefinitionView = EventMetadataView
