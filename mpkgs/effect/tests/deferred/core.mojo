from effect.concurrent.deferred import Deferred, DeferredError
from effect.memory.storage import PreparedMemory, MemoryError
from effect.core.outcome import Outcome, FailureReason
from effect.runtime.poll import RunContext
from std.testing import assert_equal


def number(value: Int) -> Int:
    return value


def unexpected(reason: FailureReason[Int]) -> Int:
    return -1


def main() raises:
    var memory = PreparedMemory(8, 512)
    var deferred = Deferred[Int, Int].prepare(memory)
    var initial = deferred.try_share()
    assert_equal(Bool(initial), False)
    var first = deferred.wait(memory)
    var dropped = deferred.wait(memory)
    var context = RunContext()
    assert_equal(Bool(first.poll(context)), False)
    _ = dropped^
    var rejected = deferred.publish_expected_outcome(
        Outcome[Int, Int].success(41)
    )
    assert_equal(Bool(rejected), False)
    assert_equal(first.poll(context).or_else(False), True)
    var duplicate = deferred.publish_expected_outcome(
        Outcome[Int, Int].failure(99)
    )
    assert_equal(Bool(duplicate), True)
    var shared = deferred.try_share()
    var observed = shared.take()
    var again = observed.try_clone()
    assert_equal(observed.visit(number, unexpected), 41)
    assert_equal(again.visit(number, unexpected), 41)

    def inspect_metadata(value: Int) {imm deferred} -> Int:
        try:
            var reentered = deferred.try_share()
            _ = reentered^
            _ = deferred.try_take_owned()
        except error:
            return value if error.code == DeferredError.Shared else -2
        return -3

    assert_equal(observed.visit(inspect_metadata, unexpected), 41)
    var blocked = False
    try:
        _ = deferred.try_take_owned()
    except error:
        blocked = error.code == DeferredError.Shared
    assert_equal(blocked, True)
    _ = observed^
    _ = again^
    var available = deferred.try_take_owned()
    var owned = available.take()
    assert_equal(owned.visit(number, unexpected), 41)
    var consumed = False
    try:
        _ = deferred.try_share()
    except error:
        consumed = error.code == DeferredError.Consumed
    assert_equal(consumed, True)
    print(
        "Deferred: first write, shared repeatable observation, owned transfer"
    )
