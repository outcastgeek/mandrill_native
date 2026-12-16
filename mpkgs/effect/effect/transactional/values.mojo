"""Immutable transaction evidence over the shared owning typed buffer."""
from ..memory.buffer import PreparedValues
from ..memory.storage import PreparedMemory, MemoryError
from ..core.capture import UnsafeAuditedCapture
from .core import TxValue, require_tx_value


struct _Values[T: Movable & Deinitable](
    Movable, Sized, TxValue, UnsafeAuditedCapture
):
    comptime _InteriorOrigin[origin: Origin] = origin._get_owned_interior[
        "element"
    ]
    var _storage: PreparedValues[Self.T]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_tx_value[Self.T]()

    @staticmethod
    def audit_tx_value():
        require_tx_value[Self.T]()

    def __init__(
        out self, memory: PreparedMemory, capacity: Int
    ) raises MemoryError:
        require_tx_value[Self.T]()
        self._storage = PreparedValues[Self.T](memory, capacity)

    def __len__(self) -> Int:
        return len(self._storage)

    def _unsafe_at(
        ref self, index: Int
    ) -> ref[Self._InteriorOrigin[origin_of(self._storage)]] Self.T:
        return self._storage._unsafe_at(index)

    def get(
        ref self, index: Int
    ) raises MemoryError -> ref[
        Self._InteriorOrigin[origin_of(self._storage)]
    ] Self.T:
        return self._storage.get(index)

    def append(mut self, var value: Self.T) raises MemoryError:
        self._storage.append(value^)
