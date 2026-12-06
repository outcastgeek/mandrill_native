"""Packaged GPU lifecycle checks; example supplies the portable kernel."""
from gpu_vector_add import (
    N,
    vector_add,
    Environment,
    Errors,
    memory_error,
    selected_context,
)
from effect.runtime.gpu import (
    BinaryInputs,
    GPUProvider,
    GPUError,
    submit_binary,
)
from effect.runtime.async_run import start_effect
from effect.memory.storage import PreparedMemory, MemoryError
from effect.core.outcome import Outcome
from effect.memory.storage import SlotLease
from std.testing import assert_equal, assert_false, assert_true
from generic import main as test_generic
from concurrent_submissions import exercise as test_concurrent


def failure_code(
    var result: Outcome[SlotLease[Array[Float32, N]], GPUError]
) -> Int:
    try:
        _ = result^.take()
    except error:
        return error.code
    return 0


def main() raises:
    var construction = PreparedMemory(24, 4096)
    var inputs = PreparedMemory(2, 4096)
    var state = PreparedMemory(8, 256)
    var output = PreparedMemory(1, 4096)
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
    var recipe = submit_binary[
        .float32, N, Environment, vector_add, memory_error
    ](BinaryInputs(left^, right^), construction)

    # Always verify a caller-selected unavailable device without a launch.
    var absent = Environment(
        PreparedMemory(16, 4096),
        output.try_clone(),
        GPUProvider(None, state, 3 * N * 4),
    )
    assert_equal(
        failure_code(recipe.run(absent, Errors())), GPUError.unavailable
    )
    assert_equal(absent.device.submissions(), 0)
    assert_equal(output.usage().active, 0)

    var selected = selected_context()
    if not selected:
        test_generic()
        print(
            "GPU unavailable path PASS; hardware lifecycle checks not executed"
        )
        return

    # Construction stays cold. Device-byte refusal happens before allocation.
    var tiny = Environment(
        PreparedMemory(16, 4096),
        output.try_clone(),
        GPUProvider(selected.value(), state, 3 * N * 4 - 1),
    )
    assert_equal(
        failure_code(recipe.run(tiny, Errors())), GPUError.device_budget
    )
    assert_equal(tiny.device.submissions(), 0)

    var env = Environment(
        PreparedMemory(16, 4096),
        output.try_clone(),
        GPUProvider(selected.value(), state, 3 * N * 4),
    )
    assert_equal(env.device.submissions(), 0)
    var receipt = recipe.run(env, Errors()).take()
    for value in receipt.value():
        assert_equal(value, Float32(3))
    assert_equal(env.device.submissions(), 1)
    assert_false(env.device.is_busy())
    # Holding an owned result exhausts real R result storage on the next run.
    assert_equal(
        failure_code(recipe.run(env, Errors())), 100 + MemoryError.NoSlot
    )
    assert_equal(env.device.submissions(), 1)
    _ = receipt^
    _ = recipe.run(env, Errors()).take()
    assert_equal(env.device.submissions(), 2)
    assert_equal(output.usage().active, 0)

    # Driver cancellation after acceptance waits before releasing output storage.
    var pending = recipe.try_clone_recipe(construction)
    var cancelled = Environment(
        PreparedMemory(16, 4096),
        output.try_clone(),
        GPUProvider(selected.value(), state, 3 * N * 4),
    )
    var driver, observer = start_effect(Errors(), pending^, cancelled^).take()
    assert_false(driver.poll())
    assert_equal(output.usage().active, 1)
    driver.request_cancel()
    while not driver.poll():
        pass
    var ready = observer.poll()
    assert_equal(failure_code(ready.take()), 201)
    assert_equal(output.usage().active, 0)
    _ = driver^
    _ = observer^

    # Accepted-work owner loss joins the stream before the lease can be reused.
    var lost = Environment(
        PreparedMemory(16, 4096),
        output.try_clone(),
        GPUProvider(selected.value(), state, 3 * N * 4),
    )
    var abandoned = recipe.try_clone_recipe(construction)
    var owner, observed = start_effect(Errors(), abandoned^, lost^).take()
    assert_false(owner.poll())
    _ = owner^
    assert_equal(output.usage().active, 0)
    var received = observed.poll()
    var loss = received.take()
    assert_true(loss.is_failure())
    _ = loss^
    _ = observed^
    # Before first poll cancellation skips the operation and its kernel entirely.
    var before_launch = Environment(
        PreparedMemory(16, 4096),
        output.try_clone(),
        GPUProvider(selected.value(), state, 3 * N * 4),
    )
    var cancelled_recipe = recipe.try_clone_recipe(construction)
    var stopped, stopped_result = start_effect(
        Errors(), cancelled_recipe^, before_launch^
    ).take()
    stopped.request_cancel()
    assert_true(stopped.poll())
    var stopped_ready = stopped_result.poll()
    assert_equal(failure_code(stopped_ready.take()), 201)
    assert_equal(output.usage().active, 0)
    _ = stopped^
    _ = stopped_result^
    test_generic()
    test_concurrent(selected.value())
    print("GPU backend:", selected.value().api())
    print(
        "GPU: cold, typed unavailable/budget, real host exhaustion/retry,"
        " readback, pre/post-launch cancellation and owner-loss settlement PASS"
    )
