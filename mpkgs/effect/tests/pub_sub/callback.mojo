from std.testing import assert_equal, assert_true
from effect.concurrent.pub_sub import (
    PreparedPubSub,
    PubSubOverflow,
    PubSubError,
    _HubGuard,
)
from effect.concurrent.pub_sub_callback import (
    CallbackPubSub,
    CallbackContention,
    CallbackPublish,
    PreparedCallbackPubSub,
)
from effect.concurrent.pub_sub_bound.publications import PubSubPublicationMemory
from effect.concurrent.pub_sub_capacity import PubSubPublicationCapacity
from effect.concurrent.queue import BoundedQueueCapacity
from effect.memory.storage import (
    PreparedMemory,
    MemoryPlan,
    SharedSlot,
    MemoryError,
)
from effect.core.outcome import Outcome


@fieldwise_init
struct Factory(def() -> Int):
    var calls: SharedSlot[Int]

    def __call__(self) -> Int:
        # SAFETY: this fixture invokes the owned callback counter serially.
        self.calls._unsafe_mut_pointer()[] += 1
        return 7


def publish_recovered(
    callback: PreparedCallbackPubSub[Int], var factory: Factory
) raises -> Outcome[CallbackPublish, PubSubError]:
    try:
        return callback.try_publish_with(factory^)
    except rejection:
        var error, _ = rejection^.into_parts()
        raise Error("unexpected callback admission refusal", error.code)


def main() raises:
    var states = PreparedMemory(1, 2048)
    var values = PreparedMemory(4, 1024)
    var subscribers = PreparedMemory(8, 2048)
    var links = PreparedMemory(4, 1024)
    var operations = PreparedMemory(16, 2048)
    var hub = PreparedPubSub[Int](
        states,
        values,
        subscribers,
        links,
        BoundedQueueCapacity(1),
        PubSubOverflow.drop_newest,
    )
    var subscription = hub.subscribe()
    var callback = CallbackPubSub[Int].from_hub(
        hub.try_clone(), CallbackContention.drop_newest
    )
    var rejecting = CallbackPubSub[Int].from_hub(
        hub.try_clone(), CallbackContention.reject
    )
    var accepted = callback.try_publish(1, operations).take()
    assert_equal(accepted.kind, CallbackPublish.Accepted)
    assert_equal(accepted.report.delivered, 1)
    var dropped = callback.try_publish(2, operations).take()
    assert_equal(dropped.kind, CallbackPublish.Full)
    assert_equal(dropped.report.dropped, 1)

    # Own the real hub gate; synchronous callback publication must not wait.
    var pointer = hub._unsafe_hub._unsafe_mut_pointer()
    var held = _HubGuard(pointer, Pointer(to=hub._unsafe_hub).as_imm())
    var contended = callback.try_publish(3, operations).take()
    assert_equal(contended.kind, CallbackPublish.Contended)
    var rejected = rejecting.try_publish(4, operations)
    var code = 0
    try:
        _ = rejected^.take()
    except error:
        code = error.code
    assert_equal(code, PubSubError.contended)
    held^.release()

    var counters = PreparedMemory(1, 1024)
    var calls = counters.reserve[Int]().initialize(0).share()
    var plan = MemoryPlan(131072)
    var unavailable = PubSubPublicationMemory[Int].prepare(
        plan, PubSubPublicationCapacity(0, 1, 1)
    )
    var denied = PreparedCallbackPubSub[Int].from_storage(
        unavailable.bind(hub), CallbackContention.reject
    )
    var original = Factory(calls.try_clone())
    var recovered: Optional[Factory] = None
    var memory_code = 0
    try:
        _ = denied.try_publish_with(original^)
    except rejection:
        var error, factory = rejection^.into_parts()
        if case .some(memory) = error.memory:
            memory_code = memory.code
        recovered = factory^
    assert_equal(memory_code, MemoryError.NoSlot)
    assert_equal(calls.value(), 0)
    assert_true(Bool(recovered))

    assert_true(hub.shutdown_now(.discard))
    var funded = PubSubPublicationMemory[Int].prepare(
        plan, PubSubPublicationCapacity(1, 1, 1)
    )
    var prepared = PreparedCallbackPubSub[Int].from_storage(
        funded.bind(hub), CallbackContention.reject
    )
    var factory = recovered.take()
    var result = publish_recovered(prepared, factory^)
    assert_equal(result^.take().kind, CallbackPublish.Closed)
    assert_equal(calls.value(), 1)
    assert_true(subscription.close_now())
