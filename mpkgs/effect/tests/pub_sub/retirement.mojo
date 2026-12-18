from effect.core.capture import UnsafeAuditedCapture
from effect.concurrent.pub_sub import PreparedPubSub, PubSubError
from effect.concurrent.queue import BoundedQueueCapacity
from effect.memory.storage import PreparedMemory
from effect.runtime.poll import RunContext
from std.testing import assert_equal, assert_true


@fieldwise_init
struct Reentrant(Movable, UnsafeAuditedCapture):
    @staticmethod
    def audit_capture():
        # Unsafe test instrumentation: the actual hub and observation lease
        # remain live through all callbacks; no opaque-origin proof is claimed.
        pass

    var context: Int
    var observe: def(Int) thin -> None

    def __deinit__(deinit self):
        self.observe(self.context)


@fieldwise_init
struct Observation(Movable):
    var hub: Pointer[PreparedPubSub[Reentrant], MutUnsafeUntrackedOrigin]
    var drops: Int
    var count: Int


def observe(address: Int):
    var state = Pointer[Observation, MutUnsafeUntrackedOrigin](
        unsafe_from_address=address
    )
    state[].count = state[].hub[].subscriber_count()
    state[].drops += 1


def main() raises:
    var hub_memory = PreparedMemory(1, 1024)
    var payloads = PreparedMemory(2, 512)
    var subscribers = PreparedMemory(4, 1024)
    var links = PreparedMemory(1, 512)
    var operations = PreparedMemory(5, 1024)
    var metadata = PreparedMemory(1, 1024)
    var hub = PreparedPubSub[Reentrant](
        hub_memory, payloads, subscribers, links, BoundedQueueCapacity(1)
    )
    var observation = metadata.reserve[Observation]().initialize(
        Observation(
            Pointer[PreparedPubSub[Reentrant], MutUnsafeUntrackedOrigin](
                unsafe_from_address=Int(Pointer(to=hub))
            ),
            0,
            -1,
        )
    )
    var context = RunContext()
    var no_subscriber = hub.publish_value(
        Reentrant(observation.address(), observe), operations
    )
    assert_true(Bool(no_subscriber.poll(context)))
    assert_equal(observation.value().drops, 1)
    assert_equal(observation.value().count, 0)
    var subscription = hub.subscribe()
    var blocker = operations.reserve[Int]().initialize(0)
    var code = 0
    try:
        var refused = hub.publish_value(
            Reentrant(observation.address(), observe), operations
        )
        var refused_ready = refused.poll(context)
        var refused_outcome = refused_ready.take()
        _ = refused_outcome^.take()
        _ = refused^
    except error:
        code = error.code
    assert_equal(code, PubSubError.memory_refused)
    assert_equal(observation.value().drops, 2)
    assert_equal(observation.value().count, 1)
    _ = blocker^
    var publication = hub.publish_value(
        Reentrant(observation.address(), observe), operations
    )
    assert_true(Bool(publication.poll(context)))
    assert_equal(observation.value().drops, 2)
    var cancelled = hub.publish_value(
        Reentrant(observation.address(), observe), operations
    )
    assert_true(not cancelled.poll(context))
    var cancellation = RunContext()
    cancellation.request_cancel()
    var cancelled_ready = cancelled.poll(cancellation)
    var cancelled_outcome = cancelled_ready.take()
    code = 0
    try:
        _ = cancelled_outcome^.take()
    except error:
        code = error.code
    assert_equal(code, PubSubError.interrupted)
    assert_equal(observation.value().drops, 3)
    assert_equal(observation.value().count, 1)
    assert_true(hub.shutdown_now(.discard))
    assert_equal(observation.value().drops, 4)
    assert_equal(observation.value().count, 1)
    assert_true(subscription.close_now())
    print(
        "last payload destruction can reenter hub after publication/shutdown"
        " unlock passed"
    )
