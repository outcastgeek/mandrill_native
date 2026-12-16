"""A physically admitted ordered snapshot retaining its requested keys."""
from .types import StoreRead, StoreError
from ..encoding.bytes import SharedPreparedBytes
from ..memory.storage import SlotLease
from ..core.capture import require_owned_capture, UnsafeAuditedCapture


@fieldwise_init
struct LegacyBatchReadItem(Movable, UnsafeAuditedCapture):
    """Fixed-store snapshot row; a successful read without a per-key error arm.
    """

    var key: SharedPreparedBytes
    var result: StoreRead

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[SharedPreparedBytes]()
        require_owned_capture[StoreRead]()


struct _Batch[capacity: Int](Movable, UnsafeAuditedCapture):
    var items: Array[Optional[LegacyBatchReadItem], Self.capacity]
    var count: Int

    def __init__(out self):
        self.items = Array[Optional[LegacyBatchReadItem], Self.capacity]()
        self.count = 0

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[LegacyBatchReadItem]()


@fieldwise_init
struct StoreBatch[capacity: Int](Movable, Sized, UnsafeAuditedCapture):
    var _slot: SlotLease[_Batch[Self.capacity]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[LegacyBatchReadItem]()

    def __len__(self) -> Int:
        return self._slot.value().count

    def item(
        self, index: Int
    ) raises StoreError -> ref[self] LegacyBatchReadItem:
        if index < 0 or index >= len(self):
            raise StoreError(StoreError.InvalidRequest)
        # The unique slot owns every initialized item. Optional projection
        # origins are narrower syntactically; tie this checked view to its
        # actual retaining StoreBatch owner, as for prepared byte spans.
        return Pointer[LegacyBatchReadItem, origin_of(self)](
            unsafe_from_address=Int(
                Pointer(to=self._slot.value().items[index].value())
            )
        )[]


# Compatibility name for the fixed-capacity batch row.
comptime BatchReadItem = LegacyBatchReadItem
