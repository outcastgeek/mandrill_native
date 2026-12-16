"""Callback completion using Mojo's existing native AsyncRT chain.

This joins Effect's accepted callback bodies. MAX owns subsequent destruction
of its native closure/frame; transferred allocator leases retain that backing
independently. No executor, worker thread, timer or foreign binding is added.
"""
from std.atomic import Atomic
from std.runtime._asyncrt import (
    _Chain,
    _init_asyncrt_chain,
    _del_asyncrt_chain,
    _async_complete,
    _async_wait,
)
from ..core.capture import UnsafeAuditedCapture


struct CPUCallbackCompletion(Movable, UnsafeAuditedCapture):
    """An affine native completion owner with one submission sentinel.

    Admission constructs this owner before business callbacks. The submitter
    adds a count before each enqueue and refunds a definitively rejected
    enqueue. Each accepted callback completes exactly once as its final access
    to Effect-owned state. Finishing submission releases the sentinel, so a
    fast callback cannot publish completion before submission itself finishes.

    The pinned stdlib manages the native chain allocation and worker donation.
    Effect's counter/control lives in admitted R storage. Upstream runtime
    allocation internals retain the plan's existing dependency boundary.
    """

    var _chain: _Chain
    var _remaining: Atomic[Int64]
    var _sealed: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        # Owns exactly one initialized native chain; moves transfer its sole
        # destruction obligation. No borrowed application pointer is stored.
        pass

    def __init__(out self):
        self._chain = _Chain()
        self._remaining = Atomic(Int64(1))
        self._sealed = False
        _init_asyncrt_chain(Pointer(to=self._chain))

    def add_callback(mut self):
        """Submitter calls before enqueue; total count is bounded by its width.
        """
        _ = self._remaining.fetch_add(1)

    def complete_callback(mut self):
        """Release one count, without touching self after terminal publication.
        """
        # The native notification borrows this local chain value, never a field
        # in the batch which a waiting consumer can retire on publication.
        var chain = self._chain
        var previous = self._remaining.fetch_sub(1)
        if previous == 1:
            _async_complete(Pointer(to=chain))

    def finish_submissions(mut self):
        """Release the single submitter count after all admission decisions."""
        if self._sealed:
            return
        self._sealed = True
        self.complete_callback()

    def wait(self):
        """Join callback completion with the standard runtime's worker donation.
        """
        var chain = self._chain
        _async_wait(Pointer(to=chain))

    def __deinit__(deinit self):
        # A cold prepared owner can be abandoned before any enqueue. Resolve
        # its sentinel before releasing the native handle. Accepted batches
        # have already joined here; the standard wait is immediately ready.
        self.finish_submissions()
        self.wait()
        _del_asyncrt_chain(Pointer(to=self._chain))
