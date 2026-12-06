"""Concrete completion receipt ownership; source consumer with deferred execution."""
from max.gpu.host import DeviceContext
from effect.core.capture import require_owned_capture
from effect.memory.storage import PreparedMemory, MemoryError
from effect.runtime.gpu.completion import _GPUCompletion
from std.testing import assert_equal, assert_false, assert_true


def cold_receipt(context: DeviceContext[], memory: PreparedMemory) raises:
    var baseline = memory.usage().active
    var prepared = _GPUCompletion.prepare(memory, context)
    var receipt: Optional[_GPUCompletion] = None
    try:
        receipt = prepared^.take()
    except error:
        _ = error^
        return
    assert_false(receipt.value().ready())
    assert_true(memory.usage().active > baseline)
    # No after_submit: retiring admitted control state must not launch work.
    _ = receipt^
    assert_equal(memory.usage().active, baseline)


def selected_context_consumer(
    context: DeviceContext[], memory: PreparedMemory
) raises:
    require_owned_capture[_GPUCompletion]()
    var baseline = memory.usage().active
    var prepared = _GPUCompletion.prepare(memory, context)
    var receipt: Optional[_GPUCompletion] = None
    try:
        receipt = prepared^.take()
    except error:
        _ = error^
        return
    assert_false(receipt.value().ready())
    receipt.value().after_submit()
    # No timing assumption: ready observes worker and callback-owner retirement.
    _ = receipt.value().ready()
    _ = receipt.value().failed()
    receipt.value().join()
    assert_true(receipt.value().ready())
    _ = receipt.value().failed()
    assert_true(memory.usage().active > baseline)
    _ = receipt^
    assert_equal(memory.usage().active, baseline)


def main() raises:
    var memory = PreparedMemory(32, 8192)
    var context = DeviceContext()
    cold_receipt(context, memory)
    selected_context_consumer(context, memory)
    assert_equal(memory.usage().active, 0)
