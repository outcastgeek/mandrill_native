from effect.concurrent.queue import offer_captured_effect, take_effect
from effect.memory.storage import PreparedMemory, MemoryError
from captured_refusal import Factory
from effect_consumer import Environment, Errors, on_memory
from std.testing import assert_equal, assert_true


def last_use(var factory: Factory, mut recipes: PreparedMemory) raises:
    var program = offer_captured_effect[Environment, on_memory](
        factory^, recipes
    )
    var environment = Environment()
    var policy = Errors()
    assert_true(program.run(environment, policy).is_success())
    var item = environment.queue().try_take_now()
    assert_equal(item.take().into_inner(), 42)


def main() raises:
    var counters = PreparedMemory(1, 512)
    var calls = counters.reserve[Int]().initialize(0).share()
    var inputs = PreparedMemory(1, 512)
    var recipes = PreparedMemory(12, 2048)
    var factory = Factory(
        inputs.reserve[Int]().initialize(42), calls.try_clone()
    )
    var offer = offer_captured_effect[Environment, on_memory](factory^, recipes)
    var take = take_effect[Environment, on_memory](recipes)
    assert_equal(calls.value(), 0)
    var policy = Errors()
    var unfunded = Environment(payload_capacity=0)
    var refused = offer.run(unfunded, policy)
    var code = 0
    try:
        _ = refused^.take()
    except error:
        code = error.code
    assert_equal(code, 104)
    assert_equal(calls.value(), 0)
    assert_equal(inputs.usage().active, 1)
    var funded = Environment()
    var blocker = funded.payloads.reserve[Int]().initialize(7)
    var occupied = offer.run(funded, policy)
    code = 0
    try:
        _ = occupied^.take()
    except error:
        code = error.code
    assert_equal(code, 104)
    assert_equal(calls.value(), 0)
    assert_equal(inputs.usage().active, 1)
    _ = blocker^
    assert_true(offer.run(funded, policy).is_success())
    assert_equal(calls.value(), 1)
    assert_equal(inputs.usage().active, 0)
    var taken = take.run(funded, policy)
    var item = taken^.take()
    assert_equal(item^.into_inner(), 42)
    var reused = offer.run(funded, policy)
    code = 0
    var reason_code = 0
    try:
        _ = reused^.take()
    except error:
        code = error.code
        if case .some(reason) = error.memory:
            reason_code = reason.code
    assert_equal(code, 105)
    assert_equal(reason_code, 0)
    assert_equal(calls.value(), 1)
    assert_equal(funded.queue().size_now(), 0)
    assert_equal(funded.queue_operations().usage().active, 0)
    var final_factory = Factory(
        inputs.reserve[Int]().initialize(42), calls.try_clone()
    )
    last_use(final_factory^, recipes)
    assert_equal(calls.value(), 2)
    assert_equal(inputs.usage().active, 0)
    print(
        "Effect owns move-only factory, retains it across R refusal, and claims"
        " exactly once passed"
    )
