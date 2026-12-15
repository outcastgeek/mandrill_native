"""Actual runtime-sized ordered move-only writer and completion retirement."""
from std.testing import assert_equal, assert_true
from effect.data.request_batch import PreparedRequestBatch
from effect.core.computation import Exit
from effect.data.request_resolver import RequestResolverError
from effect.memory.storage import (
    PreparedMemory,
    SlotLease,
    SharedSlot,
    MemoryError,
)


def success[
    A: Movable & Deinitable, E: Movable & Deinitable
](var value: Exit[A, E]) raises -> A:
    try:
        return value^.take()
    except reason:
        raise Error("unexpected typed failure")


def failure[
    A: Movable & Deinitable
](var value: Exit[A, RequestResolverError[Int]]) raises -> RequestResolverError[
    Int
]:
    try:
        _ = value^.take()
    except reason:
        try:
            return reason^.take_expected()
        except preserved:
            raise Error("expected request resolver error")
    raise Error("expected failed batch")


def writer_boundaries() raises:
    var memory = PreparedMemory(40, 4096)
    for count, cleanup in [(-1, 0), (0, -2)]:
        var refused = False
        try:
            _ = PreparedRequestBatch[Int, Int, Int](memory, count, cleanup)
        except error:
            refused = error.code == MemoryError.InvalidRange
        assert_true(refused)
        assert_equal(memory.usage().active, 0)
    var dynamic = PreparedRequestBatch[Int, Int, Int](memory, 0, -1)
    assert_true(dynamic.is_empty())
    _ = dynamic^
    var empty = PreparedRequestBatch[Int, Int, Int](memory, 0, 0)
    assert_true(empty.is_empty())
    assert_true(not empty.next_request())
    var completed = success(empty^._finish())
    assert_true(completed.is_empty())
    assert_true(not completed.pop_front())
    _ = completed^
    var full = PreparedRequestBatch[Int, Int, Int](memory, 1, 0)
    full._install(7)
    full.push(Exit[Int, Int].success(14))
    for _ in range(2):
        var refused = False
        try:
            full.push(Exit[Int, Int].success(99))
        except error:
            refused = error.code == MemoryError.CapacityExceeded
            assert_equal(error.requested, 2)
            assert_equal(error.available, 1)
        assert_true(refused)
    var retained = failure(full^._finish())
    assert_equal(retained.kind, RequestResolverError[Int].Memory)
    assert_equal(
        retained.memory_error().value().code, MemoryError.CapacityExceeded
    )
    _ = retained^
    assert_equal(memory.usage().active, 0)


def main() raises:
    writer_boundaries()
    var memory = PreparedMemory(40, 4096)
    var payloads = PreparedMemory(2, 512)
    var batch = PreparedRequestBatch[SlotLease[Int], SlotLease[Int], Int](
        memory, 2, 0
    )
    batch._install(payloads.reserve[Int]().initialize(7))
    batch._install(payloads.reserve[Int]().initialize(9))
    assert_equal(len(batch), 2)
    var next_first = batch.next_request()
    var first = next_first.take()
    assert_equal(first.value(), 7)
    batch.push(Exit[SlotLease[Int], Int].success(first^))
    var next_second = batch.next_request()
    var second = next_second.take()
    assert_equal(second.value(), 9)
    batch.push(Exit[SlotLease[Int], Int].success(second^))
    assert_true(not batch.next_request())
    var identity = batch._identity()
    assert_true(identity.accepts(batch))
    var completed = success(identity^.finish(batch^))
    assert_equal(len(completed), 2)
    var next_one = completed.pop_front()
    var one = success(next_one.take())
    var next_two = completed.pop_front()
    var two = success(next_two.take())
    assert_equal(one.value().value(), 7)
    assert_equal(two.value().value(), 9)
    _ = completed^
    _ = one^
    _ = two^
    assert_equal(memory.usage().active, 0)
    assert_equal(payloads.usage().active, 0)
    var short = PreparedRequestBatch[Int, Int, Int](memory, 2, 0)
    short._install(1)
    short._install(2)
    short.push(Exit[Int, Int].success(3))
    var failed = failure(short^._finish())
    assert_equal(failed.kind, RequestResolverError[Int].CardinalityMismatch)
    assert_equal(failed.expected, 2)
    assert_equal(failed.actual, 1)
    _ = failed^
    assert_equal(memory.usage().active, 0)
    var original = PreparedRequestBatch[Int, Int, Int](memory, 1, 0)
    var expected = original._identity()
    var foreign = PreparedRequestBatch[Int, Int, Int](memory, 1, 0)
    foreign.push(Exit[Int, Int].success(10))
    assert_true(not expected.accepts(foreign))
    var substituted = failure(expected^.finish(foreign^))
    assert_equal(substituted.kind, RequestResolverError[Int].Memory)
    assert_equal(
        substituted.memory_error().value().code, MemoryError.InvalidRange
    )
    _ = substituted^
    _ = original^
    assert_equal(memory.usage().active, 0)
    print(
        "request batch: runtime-sized ordered move-only completion and"
        " cardinality retirement: PASS"
    )
