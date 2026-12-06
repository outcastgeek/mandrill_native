from std.testing import assert_equal, assert_true
from effect.concurrent.pub_sub import (
    PreparedPubSub,
    PubSubOverflow,
    PreparedSubscription,
    SubscriptionEvent,
    PubSubError,
)
from effect.concurrent.queue import BoundedQueueCapacity
from effect.memory.storage import PreparedMemory, SharedSlot
from effect.runtime.poll import RunContext


def commit(count: SharedSlot[Int]):
    count._unsafe_mut_pointer()[] += 1


def event(
    subscription: PreparedSubscription[Int], operations: PreparedMemory
) raises -> SubscriptionEvent[Int]:
    var pending = subscription.take(operations)
    var context = RunContext()
    var ready = pending.poll(context)
    if not ready:
        raise Error("expected subscription event")
    return ready.take().take()


def main() raises:
    for oldest in range(2):
        var hubs = PreparedMemory(1, 2048)
        var values = PreparedMemory(3, 512)
        var subscribers = PreparedMemory(4, 2048)
        var links = PreparedMemory(4, 512)
        var operations = PreparedMemory(8, 2048)
        var listeners = PreparedMemory(1, 512)
        var controls = PreparedMemory(1, 512)
        var commits = controls.reserve[Int]().initialize(0).share()
        var overflow = (
            PubSubOverflow.drop_oldest if oldest else PubSubOverflow.drop_newest
        )
        var hub = PreparedPubSub[Int](
            hubs, values, subscribers, links, BoundedQueueCapacity(1), overflow
        )
        var subscription = hub.subscribe()
        var context = RunContext()
        var first = hub.publish_value(1, operations)
        var initial = first._unsafe_poll_with_commit[SharedSlot[Int], commit](
            commits, context
        )
        assert_equal(initial.take().take().delivered, 1)
        assert_equal(commits.value(), 1)
        var second = hub.publish_value(2, operations)
        var next = second._unsafe_poll_with_commit[SharedSlot[Int], commit](
            commits, context
        )
        var report = next.take().take()
        assert_equal(report.delivered, oldest)
        assert_equal(report.dropped, 1)
        assert_equal(commits.value(), 2)
        var missed = event(subscription, listeners)
        assert_true(missed.is_lagged())
        assert_equal(missed.missed(), 1)
        assert_true(not missed.is_end())
        var retained = event(subscription, listeners)
        var item = retained^.take_item()
        var value = item.take()
        assert_equal(value.value(), 2 if oldest else 1)
        _ = value^
        assert_equal(values.usage().active, 0)
        assert_equal(operations.usage().active, 0)
        var exhausted = PreparedMemory(1, 2048)
        var refused_admission = False
        try:
            var no_links = hub.publish_value(3, exhausted)
            var refused = no_links._unsafe_poll_with_commit[
                SharedSlot[Int], commit
            ](commits, context)
            refused_admission = refused.take().is_failure()
        except error:
            refused_admission = error.code == PubSubError.memory_refused
        assert_true(refused_admission)
        assert_equal(commits.value(), 2)
        assert_equal(exhausted.usage().active, 0)
        assert_equal(values.usage().active, 0)
        assert_true(subscription.close_now())
    print(
        "PubSub overflow: nonblocking drop policies, lag-before-value, trusted"
        " commit ordering and refusal-before-commit passed"
    )
