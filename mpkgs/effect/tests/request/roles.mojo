"""Stable grouping, typed move-only requests, scope identity and shared errors."""
from std.collections import Array
from std.testing import assert_equal, assert_true, assert_false
from effect.data.primary_key import (
    KeyDomain,
    KeyNamespace,
    KeySegment,
    StableKey,
    PreparedKeyError,
)
from effect.data.request import (
    Request,
    RequestKey,
    RequestGroup,
    RequestBatchInput,
)
from effect.data.request_resolver import RequestScope, RequestResolverError
from effect.memory.storage import PreparedMemory, SlotLease, MemoryError
from effect.memory.buffer import PreparedValues


struct Domain(KeyDomain):
    comptime TAG = "request"


@fieldwise_init
struct ErrorValue(Movable):
    var value: SlotLease[Int]


def identity(
    memory: PreparedMemory, value: UInt64
) raises PreparedKeyError -> StableKey[Domain]:
    var name: Array[UInt8, 1] = [110]
    var namespace = KeyNamespace[Domain](Span(name).as_imm(), memory)
    var parts = KeySegment.unsigned(value)
    return StableKey[Domain].new(namespace, parts, memory)


def check_input(
    var input: RequestBatchInput[SlotLease[Int], Int, ErrorValue], start: Int
) raises:
    assert_equal(len(input), 2)
    assert_false(input.is_empty())
    assert_equal(input.as_span()[0].payload().value(), start)
    assert_equal(input.as_span()[1].payload().value(), start + 1)
    var values = input^.into_values()
    for expected in range(start, start + 2):
        var next_request = values.pop_front()
        var request = next_request.take()
        var key, group, payload = request^.into_parts()
        assert_equal(payload.value(), expected)
    assert_equal(len(values), 0)


def batch_input() raises:
    var memory = PreparedMemory(64, 2048)
    var payloads = PreparedMemory(2, 512)

    def request(
        value: Int,
    ) raises {memory, payloads} -> Request[SlotLease[Int], Int, ErrorValue]:
        return Request[SlotLease[Int], Int, ErrorValue](
            RequestKey.from_stable(identity(memory, UInt64(value))),
            RequestGroup.from_stable(identity(memory, 10)),
            payloads.reserve[Int]().initialize(value),
        )

    var array: Array[Request[SlotLease[Int], Int, ErrorValue], 2] = [
        request(1),
        request(2),
    ]
    check_input(
        RequestBatchInput[SlotLease[Int], Int, ErrorValue].from_array(
            array^, memory
        ),
        1,
    )
    assert_equal(payloads.usage().active, 0)
    var list: List[Request[SlotLease[Int], Int, ErrorValue]] = [
        request(3),
        request(4),
    ]
    check_input(
        RequestBatchInput[SlotLease[Int], Int, ErrorValue].from_list(
            list^, memory
        ),
        3,
    )
    assert_equal(payloads.usage().active, 0)
    var prepared = PreparedValues[Request[SlotLease[Int], Int, ErrorValue]](
        memory, 2
    )
    prepared.append(request(5))
    prepared.append(request(6))
    var attempts = memory.usage().attempts
    var admitted = RequestBatchInput[
        SlotLease[Int], Int, ErrorValue
    ].from_prepared(prepared^)
    assert_equal(memory.usage().attempts, attempts)
    check_input(admitted^, 5)
    assert_equal(payloads.usage().active, 0)
    var empty = RequestBatchInput[SlotLease[Int], Int, ErrorValue].from_list(
        List[Request[SlotLease[Int], Int, ErrorValue]](), memory
    )
    assert_true(empty.is_empty())
    assert_equal(len(empty.as_span()), 0)
    _ = empty^
    assert_equal(memory.usage().active, 0)


def main() raises:
    batch_input()
    var memory = PreparedMemory(16, 512)
    var key = RequestKey.from_stable(identity(memory, 1))
    var key_alias = key.try_clone()
    var group = RequestGroup.from_stable(identity(memory, 2))
    var group_alias = group.try_clone()
    assert_true(group == group_alias)
    var item = memory.reserve[Int]().initialize(42)
    var request = Request[SlotLease[Int], Int, ErrorValue](key^, group^, item^)
    assert_true(request.key().equals(key_alias))
    assert_equal(request.payload().value(), 42)
    assert_true(request.group().equals(group_alias))
    var key_part, group_part, payload = request^.into_parts()
    assert_equal(payload.value(), 42)
    _ = payload^
    assert_true(key_part.equals(key_alias))
    _ = key_alias^
    _ = key_part^
    _ = group_part^
    _ = group_alias^
    var scope = RequestScope(memory)
    var same = scope.try_clone()
    var different = RequestScope(memory)
    assert_true(scope.same(same))
    assert_false(scope.same(different))
    _ = scope^
    _ = same^
    _ = different^
    var value = memory.reserve[Int]().initialize(77)
    var shared = (
        memory.reserve[ErrorValue]().initialize(ErrorValue(value^)).share()
    )
    var failure = RequestResolverError[ErrorValue].request_failed(shared^)
    var alias = failure.try_clone()
    _ = failure^
    assert_equal(alias.kind, RequestResolverError[ErrorValue].RequestFailed)
    assert_equal(
        alias.with_error(
            lambda (error: ErrorValue) -> Int: error.value.value()
        ).or_else(-1),
        77,
    )
    _ = alias^
    var refusal = RequestResolverError[ErrorValue].memory(
        MemoryError(MemoryError.NoSlot, 3, 1)
    )
    var original = refusal.memory_error()
    assert_equal(original.value().code, MemoryError.NoSlot)
    assert_equal(original.value().requested, 3)
    assert_equal(original.value().available, 1)
    _ = original^
    _ = refusal^
    assert_equal(memory.usage().active, 0)
    print(
        "request roles: owned stable identity/group, move-only Q/E, checked"
        " scope and error aliases: PASS"
    )
