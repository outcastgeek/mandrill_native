"""Checked close and quiescent rearm use real root and cleanup custody."""
from std.testing import assert_equal, assert_true
from effect.concurrent.queue import PreparedQueue, BoundedQueueCapacity
from effect.core.capture import UnsafeAuditedCapture
from effect.memory.storage import PreparedMemory, MemoryError
from effect.runtime.poll import RunContext


def rearm_ownership() raises:
    var states = PreparedMemory(1, 4096)
    var payloads = PreparedMemory(2, 4096)
    var operations = PreparedMemory(16, 4096)
    var queue = PreparedQueue[Int](states, payloads, BoundedQueueCapacity(1))
    var code = 0
    try:
        queue.rearm_quiescent()
    except error:
        code = error.code
    assert_equal(code, MemoryError.Busy)
    var context = RunContext()
    var offer = queue.offer_value(7, operations)
    assert_true(Bool(offer.poll(context)))
    _ = offer^
    var drained = queue.shutdown_checked(.drain)
    assert_true(drained.is_success())
    code = 0
    try:
        queue.rearm_quiescent()
    except error:
        code = error.code
    assert_equal(code, MemoryError.Busy)
    var taking = queue.take(operations)
    var taken = taking.poll(context)
    var item = taken.take().take()
    _ = taking^
    assert_equal(item.value(), 7)
    assert_equal(payloads.usage().active, 1)
    var alias = queue.try_clone()
    code = 0
    try:
        queue.rearm_quiescent()
    except error:
        code = error.code
    assert_equal(code, MemoryError.Busy)
    _ = alias^
    queue.rearm_quiescent()
    assert_equal(item.value(), 7)
    assert_equal(payloads.usage().active, 1)
    var fresh = queue.offer_value(9, operations)
    assert_true(Bool(fresh.poll(context)))
    _ = fresh^
    var discarded = queue.shutdown_checked(.discard)
    assert_true(discarded.is_success())
    assert_equal(payloads.usage().active, 1)
    _ = item^
    assert_equal(payloads.usage().active, 0)
    queue.rearm_quiescent()


@fieldwise_init
struct CloseProbe(Movable, UnsafeAuditedCapture):
    var queue: Pointer[PreparedQueue[Self], MutUnsafeUntrackedOrigin]
    var busy: Pointer[Int, MutUnsafeUntrackedOrigin]
    var no_work: Pointer[Int, MutUnsafeUntrackedOrigin]
    var check: Bool

    @staticmethod
    def audit_capture():
        # This serial fixture keeps the stable queue and counters alive until
        # both probe payloads have retired; no application pointer escapes.
        pass

    def __deinit__(deinit self):
        if not self.check:
            return
        try:
            var result = self.queue[].shutdown_checked(.drain)
            if result.is_success():
                self.no_work[] += 1
        except error:
            self.no_work[] = -error.code
        try:
            _ = self.queue[].shutdown_checked(.discard)
        except error:
            self.busy[] = error.code


def active_cleanup() raises:
    var states = PreparedMemory(1, 4096)
    var payloads = PreparedMemory(2, 4096)
    var operations = PreparedMemory(16, 4096)
    var queue = PreparedQueue[CloseProbe](
        states, payloads, BoundedQueueCapacity(1)
    )
    var busy = 0
    var no_work = 0
    var queue_pointer = Pointer[PreparedQueue[CloseProbe], MutUnsafeUntrackedOrigin](
        unsafe_from_address=Int(Pointer(to=queue))
    )
    var busy_pointer = Pointer[Int, MutUnsafeUntrackedOrigin](
        unsafe_from_address=Int(Pointer(to=busy))
    )
    var no_work_pointer = Pointer[Int, MutUnsafeUntrackedOrigin](
        unsafe_from_address=Int(Pointer(to=no_work))
    )
    var context = RunContext()
    var first = queue.offer_value(
        CloseProbe(queue_pointer, busy_pointer, no_work_pointer, False),
        operations,
    )
    assert_true(Bool(first.poll(context)))
    _ = first^
    var pending = queue.offer_value(
        CloseProbe(queue_pointer, busy_pointer, no_work_pointer, True),
        operations,
    )
    assert_true(not pending.poll(context))
    var drained = queue.shutdown_checked(.drain)
    assert_true(drained.is_success())
    assert_equal(no_work, 1)
    assert_equal(busy, MemoryError.Busy)
    assert_equal(queue.size_now(), 1)
    var discarded = queue.shutdown_checked(.discard)
    assert_true(discarded.is_success())
    assert_equal(payloads.usage().active, 0)
    _ = pending^


def main() raises:
    rearm_ownership()
    active_cleanup()
