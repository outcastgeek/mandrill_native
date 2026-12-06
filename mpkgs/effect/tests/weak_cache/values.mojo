"""Owned requester environments and generation-checked cold weak keys."""
from std.testing import assert_true, assert_false
from effect.core.computation import Effect, HasMemory
from effect.core.outcome import Outcome, FailureReason
from effect.memory.storage import PreparedMemory, MemoryError
from effect.cache.shared import SharedValue
from effect.cache.weak.partition import CachePartition
from effect.cache.weak.values import (
    Key,
    WeakEnvironment,
    identity_equal,
    identity_live,
)


@fieldwise_init
struct RequestEnvironment(HasMemory):
    var frames: PreparedMemory
    var state: Int

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames


def retain(
    environment: RequestEnvironment,
) raises MemoryError -> RequestEnvironment:
    return RequestEnvironment(environment.frames.try_clone(), environment.state)


def main() raises:
    var memory = PreparedMemory(32, 8192)
    var first = Optional(SharedValue[Int].prepare(memory, 5))
    var second = SharedValue[Int].prepare(memory, 5)
    var identity = first.value().downgrade()
    var same = first.value().downgrade()
    var different = second.downgrade()
    assert_true(identity_equal(identity, same))
    assert_false(identity_equal(identity, different))
    assert_true(identity_live(identity))
    var program = Effect[
        Int, Int, RequestEnvironment
    ].from_exit_once_unclassified(
        Outcome[Int, FailureReason[Int]].success(17), memory
    )
    var key = Key[Int, Int, Int].from_program[RequestEnvironment, retain](
        identity.try_clone(),
        CachePartition.default(),
        program^,
        RequestEnvironment(memory.try_clone(), 23),
        memory,
    )
    var load: Optional[Effect[Int, Int, WeakEnvironment]] = key.take_load()
    assert_true(Bool(load))
    assert_false(Bool(key.take_load()))
    _ = load^
    _ = first.take()
    assert_false(identity_live(identity))
    var replacement = SharedValue[Int].prepare(memory, 5)
    var reused = replacement.downgrade()
    assert_false(identity_equal(identity, reused))
    assert_false(identity_live(identity))
    assert_true(identity_live(reused))
    _ = replacement^
    _ = second^
