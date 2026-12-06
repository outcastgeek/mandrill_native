"""Shared-context GPU submissions retain independent outputs and byte claims."""
from gpu_vector_add import (
    N,
    vector_add,
    Environment,
    Errors,
    memory_error,
    selected_context,
)
from effect.core.computation import Effect
from effect.core.outcome import Outcome
from effect.memory.storage import PreparedMemory, SharedSlot, SlotLease
from effect.runtime.async_run import start_effect
from effect.runtime.gpu import (
    BinaryInputs,
    GPUProvider,
    GPUError,
    submit_binary,
)
from max.gpu.host import DeviceContext
from std.atomic import Atomic
from std.testing import assert_equal, assert_false, assert_true


comptime Receipt = SlotLease[Array[Float32, N]]
comptime Recipe = Effect[Receipt, GPUError, Environment]
comptime BYTES = 3 * N * 4


def recipe(
    inputs: PreparedMemory,
    mut construction: PreparedMemory,
    left_value: Float32,
    right_value: Float32,
) raises -> Recipe:
    var left = (
        inputs.reserve[Array[Float32, N]]()
        .initialize(Array[Float32, N](fill=left_value))
        .share()
    )
    var right = (
        inputs.reserve[Array[Float32, N]]()
        .initialize(Array[Float32, N](fill=right_value))
        .share()
    )
    return submit_binary[.float32, N, Environment, vector_add, memory_error](
        BinaryInputs(left^, right^), construction
    )


def environment(
    provider: GPUProvider, output: PreparedMemory
) raises -> Environment:
    return Environment(
        PreparedMemory(32, 4096), output.try_clone(), provider.try_clone()
    )


def failure_code(var result: Outcome[Receipt, GPUError]) -> Int:
    try:
        _ = result^.take()
    except error:
        return error.code
    return 0


def progress(
    seen: SharedSlot[Atomic[Int64]], mut env: Environment
) -> Outcome[Int, GPUError]:
    return Outcome[Int, GPUError].success(
        Int(seen._unsafe_mut_pointer()[].fetch_add(1)) + 1
    )


def values(receipt: Receipt, expected: Float32) raises:
    for value in receipt.value():
        assert_equal(value, expected)


def exercise(context: DeviceContext[]) raises:
    var construction = PreparedMemory(32, 4096)
    var inputs = PreparedMemory(4, 4096)
    var control = PreparedMemory(2, 1024)
    var output = PreparedMemory(3, 4096)
    var provider = GPUProvider(context, control, 2 * BYTES)
    var left = recipe(inputs, construction, 1, 2)
    var right = recipe(inputs, construction, 4, 5)
    var seen = (
        control.reserve[Atomic[Int64]]().initialize(Atomic[Int64](0)).share()
    )
    var parent = Effect[Int, GPUError, Environment].leaf[
        SharedSlot[Atomic[Int64]], progress, memory_error
    ](seen.try_clone(), construction)
    var parent_env = environment(provider, output)
    assert_equal(provider.submissions(), 0)
    var first_recipe = left.try_clone_recipe(construction)
    var second_recipe = right.try_clone_recipe(construction)
    var first, first_result = start_effect(
        Errors(), first_recipe^, environment(provider, output)
    ).take()
    var second, second_result = start_effect(
        Errors(), second_recipe^, environment(provider, output)
    ).take()
    assert_false(first.poll())
    assert_false(second.poll())
    assert_equal(provider.submissions(), 2)
    assert_equal(provider.active_count(), 2)
    assert_equal(provider.in_flight_bytes(), 2 * BYTES)
    assert_equal(output.usage().active, 2)

    # A third physical claim is refused before its output factory runs.
    var pressure = environment(provider, output)
    var output_attempts = output.usage().attempts
    assert_equal(
        failure_code(left.run(pressure, Errors())), GPUError.device_budget
    )
    assert_equal(output.usage().attempts, output_attempts)
    assert_equal(provider.submissions(), 2)
    assert_equal(output.usage().active, 2)
    assert_equal(parent.run(parent_env, Errors()).take(), 1)
    assert_equal(provider.active_count(), 2)

    var first_done = False
    var second_done = False
    while not first_done or not second_done:
        _ = parent.run(parent_env, Errors()).take()
        if not first_done:
            first_done = first.poll()
        if not second_done:
            second_done = second.poll()
    assert_true(seen.value().load() >= 2)
    var first_ready = first_result.poll()
    var first_receipt = first_ready.take().take()
    var second_ready = second_result.poll()
    var second_receipt = second_ready.take().take()
    values(first_receipt, 3)
    values(second_receipt, 9)
    assert_equal(provider.active_count(), 0)
    assert_equal(provider.in_flight_bytes(), 0)
    assert_equal(output.usage().active, 2)
    _ = first^
    _ = second^
    _ = first_result^
    _ = second_result^

    # Cancellation of accepted work retains its host output until settlement.
    var cancel_recipe = left.try_clone_recipe(construction)
    var cancelled, cancellation_result = start_effect(
        Errors(), cancel_recipe^, environment(provider, output)
    ).take()
    assert_false(cancelled.poll())
    assert_equal(output.usage().active, 3)
    assert_equal(provider.in_flight_bytes(), BYTES)
    cancelled.request_cancel()
    while not cancelled.poll():
        _ = parent.run(parent_env, Errors()).take()
    var cancelled_ready = cancellation_result.poll()
    assert_equal(failure_code(cancelled_ready.take()), 201)
    assert_equal(provider.active_count(), 0)
    assert_equal(provider.in_flight_bytes(), 0)
    assert_equal(output.usage().active, 2)
    _ = cancelled^
    _ = cancellation_result^
    var reused = environment(provider, output)
    var retry = left.run(reused, Errors()).take()
    values(retry, 3)
    values(first_receipt, 3)
    values(second_receipt, 9)
    assert_equal(provider.submissions(), 4)
    assert_equal(provider.active_count(), 0)
    assert_equal(output.usage().active, 3)
    _ = retry^
    _ = first_receipt^
    _ = second_receipt^
    assert_equal(output.usage().active, 0)


def main() raises:
    var selected = selected_context()
    if case .some(context) = selected:
        exercise(context)
