"""Cold ordinary subscription recipes and prepared take admission custody."""
from std.testing import assert_equal, assert_true
from effect.concurrent.pub_sub import (
    PreparedPubSub,
    PreparedPubSubCapacity,
    PubSubOptions,
    PubSubOverflow,
    ReplayPolicy,
    PubSubError,
)
from effect.concurrent.pub_sub_ordinary import PubSub
from effect.concurrent.queue import BoundedQueueCapacity
from effect.core.computation import EffectConstruction
from effect.memory.storage import PreparedMemory, MemoryPlan, MemoryError
from effect.runtime.poll import RunContext
from ordinary import Environment, Errors, capacity


def test_prepared_listener_admission() raises:
    var plan = MemoryPlan(1024 * 1024)
    var options = PubSubOptions(
        BoundedQueueCapacity(1), .backpressure, ReplayPolicy.none()
    )
    var hub: PreparedPubSub[Int]
    try:
        hub = PreparedPubSub[Int].prepare(
            plan, options, PreparedPubSubCapacity(2, 1, 1, 1)
        )
    except error:
        raise Error("prepared subscription fixture admission", error.kind())
    var subscription = hub.subscribe()
    var operations = PreparedMemory(32, 8192)
    var listeners = PreparedMemory(4, 8192)
    var context = RunContext()
    var publication = hub.publish_value(42, operations)
    var pub_ready = publication.poll(context)
    var pub_outcome = pub_ready.take()
    assert_equal(pub_outcome^.take().delivered, 1)
    var first = subscription.take(listeners)
    var rejected = 0
    try:
        var unused = subscription.take(listeners)
    except error:
        if error.memory:
            rejected = error.memory.value().code
    assert_equal(rejected, MemoryError.NoSlot)
    assert_equal(subscription._unsafe_state.value().queue.size_now(), 1)
    var first_ready = first.poll(context)
    var first_outcome = first_ready.take()
    var event = first_outcome^.take()
    var item_opt = event^.take_item()
    var item = item_opt.take()
    assert_equal(item.value(), 42)
    _ = item^
    _ = first^
    _ = publication^

    var second = hub.publish_value(43, operations)
    var second_ready = second.poll(context)
    var second_outcome = second_ready.take()
    assert_equal(second_outcome^.take().delivered, 1)
    var cancelled = RunContext()
    cancelled.request_cancel()
    var denied = subscription.take_with_context(listeners, cancelled)
    var interrupted = 0
    var denied_ready = denied.poll(cancelled)
    var denied_outcome = denied_ready.take()
    try:
        _ = denied_outcome^.take()
    except error:
        interrupted = error.code
    assert_equal(interrupted, PubSubError.interrupted)
    assert_equal(subscription._unsafe_state.value().queue.size_now(), 1)
    var remaining = subscription.take(listeners)
    var rem_ready = remaining.poll(context)
    var rem_outcome = rem_ready.take()
    var next = rem_outcome^.take()
    var value_opt = next^.take_item()
    var value = value_opt.take()
    assert_equal(value.value(), 43)
    _ = subscription^


def main() raises:
    var recipes = PreparedMemory(128, 8192)
    var env = Environment(PreparedMemory(256, 8192))
    var construction = EffectConstruction[PubSubError, Environment].from_pool(
        recipes, capacity
    )
    var hub = PubSub[Int].new(
        PubSubOptions(
            BoundedQueueCapacity(1), .drop_oldest, ReplayPolicy.none()
        ),
        env.memory(),
    )
    var subscribing = hub.subscribe[Environment](construction)
    assert_equal(hub._hub.subscriber_count(), 0)
    var subscription = subscribing.run(env, Errors()).take()
    var receiving = subscription.take[Environment](construction)
    var chunks = subscription.pull_chunk_with_storage[Environment](construction)
    var closing = subscription.unsubscribe_with_storage[Environment](
        construction
    )
    assert_equal(hub._hub.subscriber_count(), 1)

    var first_publication = hub.publish[Environment](construction, 11)
    assert_equal(first_publication.run(env, Errors()).take().delivered, 1)
    var first_event = receiving.run(env, Errors()).take()
    var first_opt = first_event^.take_item()
    var first = first_opt.take()
    assert_equal(first.value(), 11)
    var second_publication = hub.publish[Environment](construction, 22)
    assert_equal(second_publication.run(env, Errors()).take().delivered, 1)
    var third_publication = hub.publish[Environment](construction, 33)
    assert_equal(third_publication.run(env, Errors()).take().delivered, 1)
    var missed = 0
    try:
        _ = chunks.run(env, Errors()).take()
    except error:
        assert_equal(error.code, PubSubError.lagged)
        missed = error.missed
    assert_equal(missed, 1)
    var chunk = chunks.run(env, Errors()).take()
    assert_equal(len(chunk), 1)
    var current_opt = chunk.take_next()
    var current = current_opt.take()
    assert_equal(current.value(), 33)
    _ = current^
    _ = chunk^

    assert_true(closing.run(env, Errors()).take())
    assert_true(not closing.run(env, Errors()).take())
    assert_equal(hub._hub.subscriber_count(), 0)
    assert_true(receiving.run(env, Errors()).take().is_end())
    assert_true(chunks.run(env, Errors()).take().is_end())
    _ = subscription^
    _ = receiving^
    _ = chunks^
    _ = closing^
    _ = subscribing^
    _ = first_publication^
    _ = second_publication^
    _ = third_publication^
    _ = hub^
    assert_equal(first.value(), 11)
    _ = first^
    test_prepared_listener_admission()
