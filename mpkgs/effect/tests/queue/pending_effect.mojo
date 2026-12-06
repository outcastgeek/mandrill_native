from effect.concurrent.queue import PreparedQueueItem, take_effect
from effect.runtime.async_run import EffectOperation
from effect.memory.storage import PreparedMemory
from effect.runtime.poll import RunContext
from effect_consumer import Environment, Errors, on_memory, make
from std.testing import assert_equal, assert_true


def main() raises:
    var recipes = PreparedMemory(8, 2048)
    var program = take_effect[Environment, on_memory](recipes)
    var owned = EffectOperation[PreparedQueueItem[Int], Environment, Errors](
        program^, Environment(), Errors()
    )
    var context = RunContext()
    assert_true(not owned.poll(context))
    assert_equal(owned.environment.queue_operations().usage().active, 3)
    var offer = owned.environment.queue().offer_factory(
        make, owned.environment.queue_operations()
    )
    assert_true(Bool(offer.poll(context)))
    var ready = owned.poll(context)
    var result = ready.take()
    var item = result^.take()
    assert_equal(item^.into_inner(), 42)
    _ = context^
    assert_equal(owned.environment.queue_operations().usage().active, 0)

    var cancelled_program = take_effect[Environment, on_memory](recipes)
    var cancelled = EffectOperation[
        PreparedQueueItem[Int], Environment, Errors
    ](cancelled_program^, Environment(), Errors())
    var cancelled_context = RunContext()
    assert_true(not cancelled.poll(cancelled_context))
    cancelled_context.request_cancel()
    var failed_ready = cancelled.poll(cancelled_context)
    var failed = failed_ready.take()
    var code = 0
    try:
        _ = failed^.take()
    except error:
        code = error.code
    assert_equal(code, 102)
    _ = cancelled_context^
    assert_equal(cancelled.environment.queue_operations().usage().active, 0)
    print(
        "Effect pending take resumes after queue commit; cancellation settles"
        " before policy passed"
    )
