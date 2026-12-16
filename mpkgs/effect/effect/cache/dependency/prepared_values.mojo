"""Reusable dependency writers and immutable identities with last-owner reuse."""
from std.sys import size_of, align_of
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...memory.buffer import PreparedValues
from ...memory.storage import (
    CACHE_LINE_ALIGNMENT,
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
from ..shared import SharedValue


struct _DependencyRows:
    pass


struct _DependencyBytes:
    pass


@fieldwise_init
struct DependencyWriterId(Equatable, ImplicitlyCopyable):
    var allocation: Int
    var index: Int
    var generation: Int

    def __eq__(self, other: Self) -> Bool:
        return (
            self.allocation == other.allocation
            and self.index == other.index
            and self.generation == other.generation
        )


@fieldwise_init
struct PreparedDependencyPool[D: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var slots: SlotPool[PreparedValues[Self.D]]
    var logical_width: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.D]()

    @staticmethod
    def storage_bytes(slots: Int, identities: Int) raises MemoryError -> Int:
        if slots < 0 or identities < 0:
            raise MemoryError(MemoryError.InvalidRange)
        var width = max(1, _checked_mul(identities, size_of[Self.D]()))
        var items = PreparedMemory.storage_bytes(
            slots, width, max(CACHE_LINE_ALIGNMENT, align_of[Self.D]())
        )
        return _checked_add(
            items,
            PreparedMemory.storage_bytes(
                slots, size_of[PreparedValues[Self.D]]()
            ),
        )

    @staticmethod
    def prepare(
        plan: MemoryPlan, slots: Int, identities: Int
    ) raises MemoryError -> Self:
        Self.audit_capture()
        _ = Self.storage_bytes(slots, identities)
        var bytes = plan.partition(
            Partition[_DependencyBytes](
                slots,
                max(1, _checked_mul(identities, size_of[Self.D]())),
                max(CACHE_LINE_ALIGNMENT, align_of[Self.D]()),
            )
        )
        var rows = plan.partition(
            Partition[_DependencyRows](slots, size_of[PreparedValues[Self.D]]())
        )

        def initialize(
            index: Int,
        ) raises MemoryError {bytes, identities} -> PreparedValues[Self.D]:
            return PreparedValues[Self.D](bytes._memory, identities)

        return Self(
            rows^.prepare_pool[PreparedValues[Self.D]](initialize), False
        )

    def with_logical_width_errors(deinit self) -> Self:
        self.logical_width = True
        return self^

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.slots.try_clone(), self.logical_width)

    def try_writer(self) raises MemoryError -> PreparedDependencyWriter[Self.D]:
        var slot = self.slots.try_checkout()
        var maximum = slot.value().capacity()
        return PreparedDependencyWriter[Self.D](
            Optional(slot^), None, maximum, 0
        )

    def close(self):
        self.slots.close()

    def accepts(self, writer: PreparedDependencyWriter[Self.D]) -> Bool:
        if writer.slot:
            return (
                writer.slot.value()._lease._unsafe_header
                == self.slots._unsafe_memory._unsafe_header
            )
        return False


@fieldwise_init
struct PreparedDependencyWriter[D: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var slot: Optional[PoolLease[PreparedValues[Self.D]]]
    var failure: Optional[MemoryError]
    var maximum: Int
    var observed: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.D]()

    def push(mut self, var identity: Self.D) raises MemoryError:
        if self.observed != Int.max:
            self.observed += 1
        if self.failure:
            raise self.failure.value().copy()
        if not self.slot:
            raise MemoryError(MemoryError.ConstructionUnbound)
        if len(self.slot.value().value()) == self.maximum:
            self.failure = MemoryError(MemoryError.NoSlot)
            raise self.failure.value().copy()
        self.slot.value().value()._unsafe_append_reserved(identity^)

    def id(self) -> Optional[DependencyWriterId]:
        if self.slot:
            ref lease = self.slot.value()
            return DependencyWriterId(
                Int(lease._lease._unsafe_header),
                lease._lease._unsafe_index,
                lease.generation(),
            )
        return None

    def finish(deinit self) raises MemoryError -> PreparedDependencies[Self.D]:
        if self.failure:
            if self.slot:
                ref values = self.slot.value().value()
                while case .some(var identity) = values.pop():
                    _ = identity^
            raise self.failure.value().copy()
        if not self.slot:
            raise MemoryError(MemoryError.ConstructionUnbound)
        return PreparedDependencies[Self.D](self.slot.take().share())

    def __deinit__(deinit self):
        if self.slot:
            while case .some(var identity) = self.slot.value().value().pop():
                _ = identity^
        _ = self.slot^
        _ = self.failure^


@fieldwise_init
struct PreparedDependencies[D: Movable & Deinitable](
    Movable, Sized, UnsafeAuditedCapture
):
    var slot: SharedSlot[PreparedValues[Self.D]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.D]()

    def __len__(self) -> Int:
        return len(self.slot.value())

    def as_span(self) -> Span[Self.D, origin_of(self)]:
        ref values = self.slot.value()
        var pointer = Pointer[Self.D, origin_of(self)](
            unsafe_from_address=Int(values._unsafe_ptr())
        )
        return Span(unsafe_ptr=pointer, length=len(values))

    def as_slice(self) -> Span[Self.D, origin_of(self)]:
        return self.as_span()

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.slot.try_clone())

    def __deinit__(deinit self):
        var last = self.slot^.into_last()
        if last:
            while case .some(var identity) = last.value().value().pop():
                _ = identity^
        _ = last^


@fieldwise_init
struct PreparedDependencyValue[
    A: Movable & Deinitable, D: Movable & Deinitable
](Movable, UnsafeAuditedCapture):
    var value: SharedValue[Self.A]
    var dependencies: PreparedDependencies[Self.D]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.D]()

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.value.try_clone(), self.dependencies.try_clone())
