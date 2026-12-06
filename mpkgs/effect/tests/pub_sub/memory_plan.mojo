from effect.concurrent.pub_sub import PreparedPubSub
from effect.concurrent.queue import BoundedQueueCapacity
from effect.memory.storage import MemoryPlan, Partition, RegionKey
from effect.runtime.poll import RunContext
from std.testing import assert_equal, assert_true


struct Hub:
    pass


struct Payloads:
    pass


struct Subscribers:
    pass


struct Links:
    pass


struct Operations:
    pass


struct Listeners:
    pass


def main() raises:
    var plan = MemoryPlan(65536)
    var hub_region = plan.partition(Partition[Hub](1, 1024))
    var payload_region = plan.partition(Partition[Payloads](1, 512))
    var subscriber_region = plan.partition(Partition[Subscribers](3, 1024))
    var link_region = plan.partition(Partition[Links](1, 512))
    var operation_region = plan.partition(Partition[Operations](6, 1024))
    var listener_region = plan.partition(Partition[Listeners](1, 512))
    var backing = plan^.seal()
    assert_equal(backing.report().native_blocks, 1)
    var hub = PreparedPubSub[Int](
        hub_region.select(RegionKey[Hub]()),
        payload_region.select(RegionKey[Payloads]()),
        subscriber_region.select(RegionKey[Subscribers]()),
        link_region.select(RegionKey[Links]()),
        BoundedQueueCapacity(1),
    )
    var subscription = hub.subscribe()
    var context = RunContext()
    var publication = hub.publish_value(
        42, operation_region.select(RegionKey[Operations]())
    )
    var ready = publication.poll(context)
    var result = ready.take()
    assert_equal(result^.take().delivered, 1)
    var take = subscription.take(listener_region.select(RegionKey[Listeners]()))
    var received = take.poll(context)
    var received_result = received.take()
    var event = received_result^.take()
    var item = event^.take_item()
    assert_equal(item.take().value(), 42)
    assert_true(subscription.close_now())
    assert_equal(payload_region.select(RegionKey[Payloads]()).usage().active, 0)
    assert_equal(link_region.select(RegionKey[Links]()).usage().active, 0)
    assert_equal(
        operation_region.select(RegionKey[Operations]()).usage().active, 0
    )
    assert_equal(
        listener_region.select(RegionKey[Listeners]()).usage().active, 0
    )
    assert_equal(backing.report().native_blocks, 1)
    print(
        "sealed one-block application plan supplies hub, subscriber, payload,"
        " link and operation records passed"
    )
