from effect.concurrent.queue import offer_effect, take_effect
from effect.memory.storage import PreparedMemory, MemoryError
from effect.runtime.poll import RunContext
from effect_consumer import Environment, Errors, on_memory, make
from std.testing import assert_equal, assert_true


def main() raises:
    var recipes = PreparedMemory(8, 2048)
    var offer = offer_effect[Environment, on_memory](make, recipes)
    var take = take_effect[Environment, on_memory](recipes)
    var policy = Errors()
    var context = RunContext()
    var rendezvous = Environment(limit=0, payload_capacity=2)
    var consumer = rendezvous.queue().take(rendezvous.queue_operations())
    assert_true(not consumer.poll(context))
    assert_true(offer.run(rendezvous, policy).is_success())
    assert_equal(rendezvous.queue().size_now(), 0)
    var received = consumer.poll(context)
    var received_outcome = received.take()
    var received_item = received_outcome^.take()
    assert_equal(received_item^.into_inner(), 42)
    var producer = rendezvous.queue().offer_factory(
        make, rendezvous.queue_operations()
    )
    assert_true(not producer.poll(context))
    var produced = take.run(rendezvous, policy)
    var produced_item = produced^.take()
    assert_equal(produced_item^.into_inner(), 42)
    assert_true(Bool(producer.poll(context)))

    var unbounded = Environment(limit=None, payload_capacity=2)
    assert_true(offer.run(unbounded, policy).is_success())
    assert_true(offer.run(unbounded, policy).is_success())
    assert_equal(unbounded.queue().size_now(), 2)
    var failure = offer.run(unbounded, policy)
    var code = 0
    try:
        _ = failure^.take()
    except error:
        code = error.code
        if case .some(reason) = error.memory:
            assert_equal(reason.code, MemoryError.NoSlot)
    assert_equal(code, 104)
    var ready = take.run(unbounded, policy)
    var item = ready^.take()
    assert_equal(item^.into_inner(), 42)
    assert_true(offer.run(unbounded, policy).is_success())
    unbounded.queue().shutdown_now(.discard)
    print(
        "R-selected rendezvous/unbounded Effects preserve physical refusal,"
        " transfer and recovery passed"
    )
