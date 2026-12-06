"""Native and preclaimed payload views retain their actual selected storage."""
from std.testing import assert_equal
from effect.concurrent.pub_sub_value import PubSubValue
from effect.core.outcome import Outcome
from effect.memory.payload import PreparedPayloadReservation
from effect.memory.storage import PreparedMemory


def success[
    A: Movable & Deinitable, E: Movable & Deinitable
](var result: Outcome[A, E],) raises -> A:
    try:
        return result^.take()
    except error:
        raise Error("unexpected payload-owner refusal")


def main() raises:
    var selected = PreparedMemory(1, 1024)
    var writer = PreparedPayloadReservation[Int].from_memory(selected)
    var link = writer.try_link()
    var owner = PubSubValue(success(writer^.publish(42)))
    var linked = PubSubValue(success(link^.into_view()))
    var retained = owner.try_clone()
    assert_equal(owner.value(), 42)
    assert_equal(linked.value(), 42)
    _ = owner^
    _ = linked^
    assert_equal(selected.usage().active, 1)
    assert_equal(retained.value(), 42)
    _ = retained^
    assert_equal(selected.usage().active, 0)

    var native = selected.reserve[Int]().initialize(7).share()
    var adopted = PubSubValue(native^)
    var alias = adopted.try_clone()
    _ = adopted^
    assert_equal(alias.value(), 7)
    _ = alias^
    assert_equal(selected.usage().active, 0)
