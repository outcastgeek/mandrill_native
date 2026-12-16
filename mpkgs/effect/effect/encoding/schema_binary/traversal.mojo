"""Caller-admitted binary continuation storage with initialized-frame retirement."""
from .types import BinaryError
from .bank import BankBuilder
from ...schema.prepared_array import PreparedJsonArrayBuilder
from ...schema.ast import SchemaAst
from ...schema.json import JsonValue
from ...memory.storage import (
    PreparedMemory,
    Region,
    RegionKey,
    SlotPool,
    PoolLease,
    SharedSlot,
    MemoryError,
    _checked_mul,
    _checked_add,
)
from ...memory.buffer import PreparedValues
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ..owned import EncodingBytes
from ..frame_decoder import _append
from std.sys import size_of


struct _Control(Movable, UnsafeAuditedCapture):
    var schema: Optional[SchemaAst]
    var value: Optional[JsonValue]
    var literal: Optional[JsonValue]
    var key: Optional[EncodingBytes]
    var errors: Optional[PreparedValues[BinaryError]]
    var prepared_errors: Optional[PreparedJsonArrayBuilder[BinaryError]]
    var bank_errors: Optional[BankBuilder]
    var mode: Int
    var next: Int
    var count: Int
    var depth: Int
    var charge: Bool
    var start: Int
    var parent: Int
    var node: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[SchemaAst]()
        require_owned_capture[JsonValue]()
        require_owned_capture[EncodingBytes]()
        require_owned_capture[BinaryError]()

    def __init__(out self, mode: Int, depth: Int, charge: Bool = True):
        self.schema = None
        self.value = None
        self.literal = None
        self.key = None
        self.errors = None
        self.prepared_errors = None
        self.bank_errors = None
        self.mode = mode
        self.next = 0
        self.count = 0
        self.depth = depth
        self.charge = charge
        self.start = 0
        self.parent = -1
        self.node = -1


@fieldwise_init
struct PreparedBinaryTraversalCapacity(ImplicitlyCopyable):
    var traversals: Int
    var frames_per_traversal: Int

    def storage_bytes(self) raises MemoryError -> Int:
        if self.traversals < 0 or self.frames_per_traversal < 0:
            raise MemoryError(MemoryError.InvalidLayout)
        return _checked_add(
            _checked_add(
                PreparedMemory.storage_bytes(
                    self.traversals, size_of[PreparedValues[_Control]]()
                ),
                PreparedMemory.storage_bytes(
                    self.traversals,
                    _checked_mul(
                        self.frames_per_traversal, size_of[_Control]()
                    ),
                ),
            ),
            PreparedMemory.storage_bytes(1, size_of[_Inventory]()),
        )


@fieldwise_init
struct _Inventory(Movable):
    var cells: SlotPool[PreparedValues[_Control]]

    def __deinit__(deinit self):
        self.cells.close()


struct PreparedBinaryTraversalPool(Movable):
    var _inventory: SharedSlot[_Inventory]
    var _frames: Int

    def __init__[
        Tag: AnyType
    ](
        out self,
        var slots: Region[Tag],
        backing: PreparedMemory,
        controls: PreparedMemory,
        capacity: PreparedBinaryTraversalCapacity,
    ) raises MemoryError:
        _ = capacity.storage_bytes()
        var actual = slots.select(RegionKey[Tag]()).usage().capacity
        if actual != capacity.traversals:
            raise MemoryError(
                MemoryError.InvalidLayout, capacity.traversals, actual
            )

        def initialize(
            index: Int,
        ) raises MemoryError {backing, capacity} -> PreparedValues[_Control]:
            return PreparedValues[_Control](
                backing, capacity.frames_per_traversal
            )

        var cells = slots^.prepare_pool[PreparedValues[_Control]](initialize)
        self._inventory = (
            controls.reserve[_Inventory]()
            .initialize(_Inventory(cells^))
            .share()
        )
        self._frames = capacity.frames_per_traversal

    def __init__(
        out self, *, var inventory: SharedSlot[_Inventory], frames: Int
    ):
        self._inventory = inventory^
        self._frames = frames

    @staticmethod
    def prepare[
        Tag: AnyType
    ](
        var slots: Region[Tag],
        backing: PreparedMemory,
        controls: PreparedMemory,
        capacity: PreparedBinaryTraversalCapacity,
    ) raises MemoryError -> Self:
        return Self(slots^, backing, controls, capacity)

    def try_clone(self) raises MemoryError -> Self:
        return Self(inventory=self._inventory.try_clone(), frames=self._frames)

    def reserve(self) raises MemoryError -> Traversal:
        return Traversal(
            self._inventory.value().cells.try_checkout(), None, None
        )

    def close(self):
        self._inventory.value().cells.close()


@fieldwise_init
struct Traversal(Movable, Sized):
    var _prepared: Optional[PoolLease[PreparedValues[_Control]]]
    var _ordinary: Optional[PreparedValues[_Control]]
    var _memory: Optional[PreparedMemory]

    @staticmethod
    def growing(memory: PreparedMemory) raises MemoryError -> Self:
        return Self(None, PreparedValues[_Control].empty(), memory.try_clone())

    def __deinit__(deinit self):
        if case .some(ref slot) = self._prepared:
            while len(slot.value()):
                var retired = slot.value().pop()
                _ = retired^
        _ = self._prepared^
        _ = self._ordinary^
        _ = self._memory^

    def __len__(self) -> Int:
        if self._prepared:
            return len(self._prepared.value().value())
        return len(self._ordinary.value())

    def push(mut self, var frame: _Control) raises BinaryError:
        try:
            if self._prepared:
                self._prepared.value().value().append(frame^)
            else:
                _append(self._ordinary.value(), frame^, self._memory.value())
        except error:
            raise BinaryError.backing(error)

    def pop(mut self) -> Optional[_Control]:
        if self._prepared:
            return self._prepared.value().value().pop()
        return self._ordinary.value().pop()
