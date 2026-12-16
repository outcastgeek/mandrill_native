"""Typed runtime traversal sources; reservation never invokes a transform."""
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...core.computation import (
    Effect,
    EffectConstruction,
    EffectIterator,
    HasMemory,
)
from ...memory.storage import SharedSlot, MemoryError
from ...memory.buffer import PreparedValues
from ..max_cpu import HasMAXTaskProvider
from ..parallel import PositiveWidth
from .program_view import shared_program


trait TraversalSource(Deinitable, Movable):
    comptime A: Movable & Deinitable
    comptime E: Movable & Deinitable
    comptime R: HasMemory & HasMAXTaskProvider & Deinitable
    comptime Ticket: Movable & Deinitable

    def count(self) -> Int:
        ...

    def reserve(self, index: Int) raises MemoryError -> Optional[Self.Ticket]:
        ...

    def make(
        self,
        var ticket: Self.Ticket,
        construction: EffectConstruction[Self.E, Self.R],
    ) raises MemoryError -> Optional[Effect[Self.A, Self.E, Self.R]]:
        ...


struct _Programs[
    Value: Movable & Deinitable,
    Error: Movable & Deinitable,
    Environment: HasMemory & HasMAXTaskProvider & Deinitable,
](TraversalSource, UnsafeAuditedCapture):
    comptime A = Self.Value
    comptime E = Self.Error
    comptime R = Self.Environment
    comptime Ticket = Int
    var _programs: SharedSlot[PreparedValues[Effect[Self.A, Self.E, Self.R]]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.R]()
        require_owned_capture[Effect[Self.A, Self.E, Self.R]]()

    def __init__(
        out self,
        var programs: SharedSlot[
            PreparedValues[Effect[Self.A, Self.E, Self.R]]
        ],
    ):
        Self.audit_capture()
        self._programs = programs^

    def count(self) -> Int:
        return len(self._programs.value())

    def reserve(self, index: Int) raises MemoryError -> Optional[Int]:
        if index < 0 or index >= self.count():
            return None
        return index

    def make(
        self, var ticket: Int, construction: EffectConstruction[Self.E, Self.R]
    ) raises MemoryError -> Optional[Effect[Self.A, Self.E, Self.R]]:
        if ticket < 0 or ticket >= self.count():
            return None
        return shared_program(self._programs, ticket, construction)


struct _Values[
    T: Movable & Deinitable,
    Value: Movable & Deinitable,
    Error: Movable & Deinitable,
    Environment: HasMemory & HasMAXTaskProvider & Deinitable,
    C: Movable & Deinitable,
    transform: def(C, T, EffectConstruction[Error, Environment]) thin -> Effect[
        Value, Error, Environment
    ],
](TraversalSource, UnsafeAuditedCapture):
    comptime A = Self.Value
    comptime E = Self.Error
    comptime R = Self.Environment
    comptime Ticket = Int
    var _values: SharedSlot[PreparedValues[Self.T]]
    var _capture: SharedSlot[Self.C]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()
        require_owned_capture[Self.C]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.R]()

    def __init__(
        out self,
        var values: SharedSlot[PreparedValues[Self.T]],
        var capture: SharedSlot[Self.C],
    ):
        Self.audit_capture()
        self._values = values^
        self._capture = capture^

    def count(self) -> Int:
        return len(self._values.value())

    def reserve(self, index: Int) raises MemoryError -> Optional[Int]:
        if index < 0 or index >= self.count():
            return None
        return index

    def make(
        self, var ticket: Int, construction: EffectConstruction[Self.E, Self.R]
    ) raises MemoryError -> Optional[Effect[Self.A, Self.E, Self.R]]:
        if ticket < 0 or ticket >= self.count():
            return None
        return Self.transform(
            self._capture.value(),
            self._values.value().get(ticket),
            construction,
        )


@fieldwise_init
struct _QueueCursor[It: EffectIterator](Movable, UnsafeAuditedCapture):
    var gate: BlockingSpinLock
    var iterator: Optional[Self.It]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.It]()
        require_owned_capture[Self.It.Item]()


struct _Queue[
    It: EffectIterator,
    Value: Movable & Deinitable,
    Error: Movable & Deinitable,
    Environment: HasMemory & HasMAXTaskProvider & Deinitable,
    C: Movable & Deinitable,
    transform: def(
        C, var It.Item, EffectConstruction[Error, Environment]
    ) thin -> Effect[Value, Error, Environment],
](TraversalSource, UnsafeAuditedCapture):
    comptime A = Self.Value
    comptime E = Self.Error
    comptime R = Self.Environment
    comptime Ticket = Self.It.Item
    var _count: Int
    var _cursor: SharedSlot[_QueueCursor[Self.It]]
    var _capture: SharedSlot[Self.C]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.It]()
        require_owned_capture[Self.Ticket]()
        require_owned_capture[Self.C]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.R]()

    def __init__(
        out self,
        count: Int,
        var iterator: Self.It,
        var capture: SharedSlot[Self.C],
        construction: EffectConstruction[Self.E, Self.R],
    ) raises MemoryError:
        Self.audit_capture()
        if count < 0:
            raise MemoryError(MemoryError.InvalidRange)
        self._count = count
        self._cursor = (
            construction.memory()
            .reserve[_QueueCursor[Self.It]]()
            .initialize(_QueueCursor[Self.It](BlockingSpinLock(), iterator^))
            .share()
        )
        self._capture = capture^

    def count(self) -> Int:
        return self._count

    def reserve(self, index: Int) raises MemoryError -> Optional[Self.Ticket]:
        if index < 0 or index >= self._count:
            return None
        var pointer = self._cursor._unsafe_mut_pointer()
        var iterator: Self.It
        with BlockingScopedLock(pointer[].gate):
            if not pointer[].iterator:
                raise MemoryError(MemoryError.Busy)
            iterator = pointer[].iterator.take()
        # Iterator code may reenter reservation. The vacant cursor reports Busy
        # while that nonraising callback owns its state outside the gate.
        var ticket = iterator.next()
        with BlockingScopedLock(pointer[].gate):
            pointer[].iterator = iterator^
        _ = self._cursor
        return ticket^

    def make(
        self,
        var ticket: Self.Ticket,
        construction: EffectConstruction[Self.E, Self.R],
    ) raises MemoryError -> Optional[Effect[Self.A, Self.E, Self.R]]:
        # The ticket has left the iterator gate before worker-side business work.
        return Self.transform(self._capture.value(), ticket^, construction)
