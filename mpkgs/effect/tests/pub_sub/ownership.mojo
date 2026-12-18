from effect.core.capture import UnsafeAuditedCapture
from effect.concurrent.pub_sub import (
    PreparedPubSub,
    PreparedSubscriptionTake,
    PayloadView,
    PubSubError,
)
from effect.concurrent.queue import BoundedQueueCapacity
from effect.memory.storage import PreparedMemory, MemoryError
from effect.runtime.poll import RunContext
from std.testing import assert_equal, assert_true


@fieldwise_init
struct Token(Movable, UnsafeAuditedCapture):
    @staticmethod
    def audit_capture():
        # Unsafe test instrumentation: this fixture keeps the stack counter
        # live until every stored token and escaped view has retired.
        pass

    var drops: Pointer[Int, MutUnsafeUntrackedOrigin]
    var value: Int

    def __deinit__(deinit self):
        self.drops[] += 1


def take_value(
    mut operation: PreparedSubscriptionTake[Token], mut context: RunContext
) raises -> PayloadView[Token]:
    var ready = operation.poll(context)
    if not ready:
        raise Error("publication did not reach subscriber")
    var result = ready.take()
    var event = result^.take()
    var item = event^.take_item()
    return item.take()


def main() raises:
    var drops = 0
    var counter = Pointer[Int, MutUnsafeUntrackedOrigin](
        unsafe_from_address=Int(Pointer(to=drops))
    )
    var hub_memory = PreparedMemory(1, 1024)
    var payloads = PreparedMemory(1, 512)
    var subscribers = PreparedMemory(6, 1024)
    var links = PreparedMemory(2, 512)
    var operations = PreparedMemory(8, 1024)
    var listeners = PreparedMemory(2, 512)
    var hub = PreparedPubSub[Token](
        hub_memory, payloads, subscribers, links, BoundedQueueCapacity(1)
    )
    var alias = hub.try_clone()
    var first = hub.subscribe()
    var second = alias.subscribe()
    var context = RunContext()
    var publication = alias.publish_value(Token(counter, 42), operations)
    assert_true(Bool(publication.poll(context)))
    var first_take = first.take(listeners)
    var first_view = take_value(first_take, context)
    var second_take = second.take(listeners)
    var second_view = take_value(second_take, context)
    var retained = first_view.try_clone()
    assert_equal(first_view.value().value, 42)
    assert_equal(second_view.value().value, 42)
    _ = first_view^
    _ = second_view^
    assert_equal(drops, 0)
    assert_equal(payloads.usage().active, 1)
    var code = 0
    var reason = 0
    try:
        _ = hub.admit_publication(operations)
    except error:
        code = error.code
        if case .some(memory) = error.memory:
            reason = memory.code
    assert_equal(code, PubSubError.memory_refused)
    assert_equal(reason, MemoryError.NoSlot)
    _ = retained^
    assert_equal(drops, 1)
    assert_equal(payloads.usage().active, 0)
    var recovered = hub.publish_value(Token(counter, 84), operations)
    assert_true(Bool(recovered.poll(context)))
    assert_true(hub.shutdown_now(.discard))
    assert_equal(drops, 2)
    assert_equal(payloads.usage().active, 0)
    assert_true(first.close_now())
    assert_true(second.close_now())
    print(
        "move-only payload shared without copying; escaped view blocks physical"
        " reuse until last release passed"
    )
