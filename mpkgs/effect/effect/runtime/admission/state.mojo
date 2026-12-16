"""Private prepared admission metadata, separate from accepted permit owners."""
from std.utils.lock import BlockingSpinLock
from ...concurrent.latch import PreparedLatch
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from .capacity import AdmissionCapacity


struct _AdmissionState(Movable, UnsafeAuditedCapture):
    """One counted admission generation; its owner serializes metadata access.
    """

    var gate: BlockingSpinLock
    var closed: Bool
    var active: Int
    var drivers: Int
    var capacity: AdmissionCapacity
    var drained: PreparedLatch

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[BlockingSpinLock]()
        require_owned_capture[Bool]()
        require_owned_capture[Int]()
        require_owned_capture[AdmissionCapacity]()
        require_owned_capture[PreparedLatch]()

    def __init__(
        out self, capacity: AdmissionCapacity, var drained: PreparedLatch
    ):
        """Initialize metadata with an explicitly selected checked capacity."""
        self.gate = BlockingSpinLock()
        self.closed = False
        self.active = 0
        self.drivers = 0
        self.capacity = capacity
        self.drained = drained^
