"""Binary work owns every transfer endpoint through accepted job retirement."""
from gpu_vector_add import (
    N,
    vector_add,
    Environment,
    Errors,
    memory_error,
    selected_context,
)
from effect.core.computation import Effect
from effect.runtime.gpu.binary import BinaryInputs, submit_binary
from effect.runtime.gpu.provider import GPUProvider, GPUError
from effect.runtime.async_run import start_effect, drive_run
from effect.memory.storage import PreparedMemory, SlotLease, MemoryError
from max.gpu.host import DeviceContext
from std.runtime._asyncrt import create_raising_task
from std.testing import assert_equal, assert_false, assert_true


def recipe(
    inputs: PreparedMemory, mut construction: PreparedMemory
) raises -> Effect[SlotLease[Array[Float32, N]], GPUError, Environment]:
    var left = (
        inputs.reserve[Array[Float32, N]]()
        .initialize(Array[Float32, N](fill=1))
        .share()
    )
    var right = (
        inputs.reserve[Array[Float32, N]]()
        .initialize(Array[Float32, N](fill=2))
        .share()
    )
    # BinaryInputs is movable without copy conformance.
    return submit_binary[.float32, N, Environment, vector_add, memory_error](
        BinaryInputs(left^, right^), construction
    )


def retained_result(
    context: DeviceContext[],
    inputs: PreparedMemory,
    results: PreparedMemory,
    state: PreparedMemory,
) raises -> SlotLease[Array[Float32, N]]:
    var construction = PreparedMemory(24, 4096)
    var program = recipe(inputs, construction)
    var env = Environment(
        PreparedMemory(16, 4096),
        results.try_clone(),
        GPUProvider(context, state, 3 * N * 4),
    )
    assert_equal(env.device.submissions(), 0)
    var result = program.run(env, Errors()).take()
    assert_equal(env.device.submissions(), 1)
    assert_false(env.device.is_busy())
    _ = program^
    _ = env^
    assert_equal(inputs.usage().active, 0)
    assert_equal(results.usage().active, 1)
    return result^


def abandoned(
    context: DeviceContext[],
    inputs: PreparedMemory,
    results: PreparedMemory,
    state: PreparedMemory,
    cancel: Bool,
) raises:
    var construction = PreparedMemory(24, 4096)
    var program = recipe(inputs, construction)
    var env = Environment(
        PreparedMemory(16, 4096),
        results.try_clone(),
        GPUProvider(context, state, 3 * N * 4),
    )
    var driver, observer = start_effect(Errors(), program^, env^).take()
    assert_false(driver.poll())
    assert_equal(inputs.usage().active, 2)
    assert_equal(results.usage().active, 1)
    if cancel:
        driver.request_cancel()
        var task = create_raising_task(drive_run(driver))
        task^.wait()
    # Raw driver loss also joins the accepted job before dropping transfer owners.
    _ = driver^
    var terminal = observer.poll()
    assert_true(Bool(terminal))
    var outcome = terminal.take()
    assert_true(outcome.is_failure())
    var code = 0
    try:
        _ = outcome^.take()
    except error:
        code = error.code
    assert_equal(code, 201 if cancel else 401)
    _ = observer^
    assert_equal(inputs.usage().active, 0)
    assert_equal(results.usage().active, 0)


def main() raises:
    var inputs = PreparedMemory(2, 4096)
    var results = PreparedMemory(1, 4096)
    var state = PreparedMemory(8, 256)
    var selected = selected_context()
    if not selected:
        # Ordinary unavailable admission never reserves a host result.
        var construction = PreparedMemory(24, 4096)
        var program = recipe(inputs, construction)
        var env = Environment(
            PreparedMemory(16, 4096),
            results.try_clone(),
            GPUProvider(None, state, 3 * N * 4),
        )
        var code = 0
        try:
            _ = program.run(env, Errors()).take()
        except error:
            code = error.code
        assert_equal(code, GPUError.unavailable)
        assert_equal(results.usage().active, 0)
        _ = program^
        assert_equal(inputs.usage().active, 0)
        return
    var result = retained_result(selected.value(), inputs, results, state)
    for value in result.value():
        assert_equal(value, Float32(3))
    var refused = False
    try:
        _ = results.reserve[Array[Float32, N]]()
    except error:
        refused = error.code == MemoryError.NoSlot
    assert_true(refused)
    _ = result^
    assert_equal(results.usage().active, 0)
    abandoned(selected.value(), inputs, results, state, False)
    abandoned(selected.value(), inputs, results, state, True)
    var retry = retained_result(selected.value(), inputs, results, state)
    assert_equal(retry.value()[N - 1], Float32(3))
    _ = retry^
    assert_equal(results.usage().active, 0)
