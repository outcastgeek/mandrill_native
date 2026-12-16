"""Thread-unique owner-token spinlock wrapper over std.utils.lock.BlockingSpinLock."""

from std.utils.lock import BlockingSpinLock
from .capture import UnsafeAuditedCapture


struct OwnedSpinLock(Movable, UnsafeAuditedCapture):
    """Spinlock assigning a unique per-thread stack token on each acquisition.
    """

    var _inner: BlockingSpinLock
    var _owner: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self):
        self._inner = BlockingSpinLock()
        self._owner = 0

    def lock(mut self):
        var marker = 0
        var key = Int(Pointer(to=marker)) | 1
        self._inner.lock(key)
        self._owner = key

    def unlock(mut self):
        var key = self._owner
        self._owner = 0
        _ = self._inner.unlock(key)
