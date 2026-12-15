"""Prepared pending-key coalescing and exact group/environment rejection."""
from std.testing import assert_equal, assert_true, assert_false
from effect.data._request_index import _PendingIndex, _RequestAdmission
from effect.data.request import Request, RequestKey, RequestGroup
from effect.data.request_resolver import RequestScope, RequestResolverError
from effect.memory.storage import PreparedMemory, SlotLease
from roles import identity


def request(
    memory: PreparedMemory,
    key: UInt64,
    group: UInt64,
    var value: SlotLease[Int],
) raises -> Request[SlotLease[Int], Int, Int]:
    return Request[SlotLease[Int], Int, Int](
        RequestKey.from_stable(identity(memory, key)),
        RequestGroup.from_stable(identity(memory, group)),
        value^,
    )


def admit(
    index: _PendingIndex[Int, Int],
    var input: Request[SlotLease[Int], Int, Int],
    scope: RequestScope,
) raises -> _RequestAdmission[SlotLease[Int], Int, Int]:
    try:
        return index.admit(input^, scope)
    except error:
        raise Error("unexpected request admission failure")


def rejected(
    index: _PendingIndex[Int, Int],
    var input: Request[SlotLease[Int], Int, Int],
    scope: RequestScope,
) -> Int:
    try:
        _ = index.admit(input^, scope)
        return -1
    except error:
        return error.kind


def main() raises:
    var memory = PreparedMemory(32, 4096)
    var bytes = PreparedMemory(20, 512)
    var payloads = PreparedMemory(2, 512)
    var scope = RequestScope(memory)
    var index = _PendingIndex[Int, Int](memory, scope, 1)
    var original = request(bytes, 1, 2, payloads.reserve[Int]().initialize(7))
    var admitted = admit(index, original^, scope)
    assert_true(admitted.fresh)
    var first = admitted.take_request()
    var duplicate = request(bytes, 1, 2, payloads.reserve[Int]().initialize(9))
    var second = admit(index, duplicate^, scope)
    assert_false(second.fresh)
    assert_false(second.take_request())
    assert_equal(payloads.usage().active, 1)
    assert_equal(index.pending(), 1)
    var conflicting = request(
        bytes, 1, 3, payloads.reserve[Int]().initialize(11)
    )
    assert_equal(
        rejected(index, conflicting^, scope),
        RequestResolverError[Int].ConflictingGroup,
    )
    var overflow = request(bytes, 3, 2, payloads.reserve[Int]().initialize(13))
    assert_equal(
        rejected(index, overflow^, scope), RequestResolverError[Int].Memory
    )
    var other_scope = RequestScope(memory)
    var wrong = request(bytes, 1, 2, payloads.reserve[Int]().initialize(15))
    assert_equal(
        rejected(index, wrong^, other_scope),
        RequestResolverError[Int].WrongEnvironment,
    )
    _ = other_scope^
    assert_equal(payloads.usage().active, 1)
    assert_true(index.forget(admitted.entry))
    assert_false(index.forget(admitted.entry))
    assert_equal(index.pending(), 0)
    _ = second^
    _ = admitted^
    _ = first^
    index.close()
    var closed = request(bytes, 1, 2, payloads.reserve[Int]().initialize(1))
    assert_equal(
        rejected(index, closed^, scope), RequestResolverError[Int].Closed
    )
    _ = index^
    _ = scope^
    assert_equal(payloads.usage().active, 0)
    assert_equal(bytes.usage().active, 0)
    assert_equal(memory.usage().active, 0)
    print(
        "request index: one pending key, duplicate Q retired, conflicting"
        " group, bounded slots and close: PASS"
    )
