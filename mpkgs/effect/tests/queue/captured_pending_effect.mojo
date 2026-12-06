from effect.concurrent.queue import offer_captured_effect
from effect.runtime.async_run import EffectOperation
from effect.memory.storage import PreparedMemory
from effect.runtime.poll import RunContext
from captured_refusal import Factory
from effect_consumer import Environment, Errors, on_memory
from std.testing import assert_equal, assert_true


def main() raises:
    var counters = PreparedMemory(1, 512)
    var calls = counters.reserve[Int]().initialize(0).share()
    var inputs = PreparedMemory(1, 512)
    var recipes = PreparedMemory(12, 2048)
    var env = Environment(payload_capacity=2)
    var context = RunContext()
    var occupied = env.queue().offer_value(7, env.queue_operations())
    assert_true(Bool(occupied.poll(context)))
    var factory = Factory(
        inputs.reserve[Int]().initialize(42), calls.try_clone()
    )
    var program = offer_captured_effect[Environment, on_memory](
        factory^, recipes
    )
    var owned = EffectOperation[NoneType, Environment, Errors](
        program^, env^, Errors()
    )
    assert_true(not owned.poll(context))
    assert_true(not owned.poll(context))
    assert_equal(calls.value(), 1)
    assert_equal(inputs.usage().active, 0)
    var unblocked = owned.environment.queue().try_take_now()
    assert_equal(unblocked.take().into_inner(), 7)
    var ready = owned.poll(context)
    var result = ready.take()
    assert_true(result.is_success())
    var item = owned.environment.queue().try_take_now()
    assert_equal(item.take().into_inner(), 42)
    # This same context continues with second_env and owns the first root.
    assert_equal(owned.environment.queue_operations().usage().active, 1)

    var second_env = Environment(payload_capacity=2)
    var second_occupied = second_env.queue().offer_value(
        9, second_env.queue_operations()
    )
    assert_true(Bool(second_occupied.poll(context)))
    var second_factory = Factory(
        inputs.reserve[Int]().initialize(43), calls.try_clone()
    )
    var second_program = offer_captured_effect[Environment, on_memory](
        second_factory^, recipes
    )
    var cancelled = EffectOperation[NoneType, Environment, Errors](
        second_program^, second_env^, Errors()
    )
    assert_true(not cancelled.poll(context))
    assert_equal(calls.value(), 2)
    context.request_cancel()
    var cancelled_ready = cancelled.poll(context)
    var cancelled_result = cancelled_ready.take()
    var code = 0
    try:
        _ = cancelled_result^.take()
    except error:
        code = error.code
    assert_equal(code, 102)
    _ = context^
    assert_equal(cancelled.environment.queue_operations().usage().active, 0)
    assert_equal(cancelled.environment.queue().size_now(), 1)
    var retained = cancelled.environment.queue().try_take_now()
    assert_equal(retained.take().into_inner(), 9)
    assert_equal(cancelled.environment.payloads.usage().active, 0)
    print(
        "captured factory runs once across pending polls, commits after space,"
        " and settles cancellation"
    )
