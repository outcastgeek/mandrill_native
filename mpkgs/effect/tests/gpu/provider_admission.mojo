"""Compile-only actual provider admission; no device work or discovery."""
from effect.runtime.gpu.provider import GPUProvider, GPUError, _DeviceClaim
from effect.memory.storage import PreparedMemory
from effect.core.capture import require_owned_capture
from max.gpu.host import DeviceContext
from std.testing import assert_equal, assert_false, assert_true


def refusal(provider: GPUProvider, bytes: Int) -> Int:
    try:
        var claim = provider._claim(bytes)
        _ = claim^
    except error:
        return error.code
    return 0


def concurrent_admission(context: DeviceContext[]) raises:
    require_owned_capture[_DeviceClaim]()
    var memory = PreparedMemory(1, 1024)
    var provider = GPUProvider(context, memory, 64)
    var alias = provider.try_clone()
    var first = provider._claim(24)
    var second = alias._claim(40)
    assert_equal(provider.active_count(), 2)
    assert_equal(alias.in_flight_bytes(), 64)
    assert_equal(refusal(alias, 1), GPUError.device_budget)
    assert_equal(refusal(alias, -1), GPUError.invalid_budget)
    assert_equal(provider.submissions(), 0)
    first.retire()
    first.retire()
    assert_equal(alias.active_count(), 1)
    assert_equal(alias.in_flight_bytes(), 40)
    var replacement = provider._claim(24)
    # No arbitrary one-operation limit, including zero-byte work.
    var zero = alias._claim(0)
    assert_equal(provider.active_count(), 3)
    assert_equal(provider.in_flight_bytes(), 64)
    zero.retire()
    second.retire()
    replacement.retire()
    assert_false(provider.is_busy())
    assert_equal(provider.in_flight_bytes(), 0)
    var survivor = provider._claim(64)
    alias.close()
    assert_equal(refusal(provider, 0), GPUError.closed)
    _ = alias^
    _ = provider^
    # Accepted authority outlives every provider without a state/claim cycle.
    assert_equal(memory.usage().active, 1)
    survivor.retire()
    assert_equal(memory.usage().active, 0)


def main() raises:
    var memory = PreparedMemory(1, 1024)
    var absent = GPUProvider(None, memory, 64)
    assert_equal(refusal(absent, 1), GPUError.unavailable)
    assert_false(absent.is_busy())
    assert_equal(absent.in_flight_bytes(), 0)
    # This source is only compiled. No context constructor or device work runs.
    concurrent_admission(DeviceContext())
