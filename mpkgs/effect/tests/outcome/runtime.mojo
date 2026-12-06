from std.testing import assert_equal, assert_false, assert_true
from effect.core.outcome import Outcome


@fieldwise_init
struct Token[origin: MutOrigin](Movable):
    var payload: Int
    var drops: Pointer[Int, origin=Self.origin]

    def __deinit__(deinit self):
        self.drops[] += 1


def increment(var value: Int) -> Int:
    return value + 1


def main() raises:
    comptime assert not conforms_to(Outcome[Int, Int], Copyable)
    var good = Outcome[Int, Int].success(13)
    assert_true(good.is_success())
    assert_false(good.is_failure())
    assert_equal(good^.take(), 13)

    var bad = Outcome[Int, Int].failure(17)
    assert_false(bad.is_success())
    assert_true(bad.is_failure())
    var observed_error = 0
    try:
        _ = bad^.take()
    except error:
        observed_error = error
    assert_equal(observed_error, 17)

    var mapped = Outcome[Int, Int].success(19).map[Int](increment)
    assert_equal(mapped^.take(), 20)
    var mapped_error = Outcome[Int, Int].failure(23).map_error[Int](increment)
    observed_error = 0
    try:
        _ = mapped_error^.take()
    except error:
        observed_error = error
    assert_equal(observed_error, 24)

    var untouched_success = (
        Outcome[Int, Int].success(29).map_error[Int](increment)
    )
    assert_equal(untouched_success^.take(), 29)
    var untouched_failure = Outcome[Int, Int].failure(31).map[Int](increment)
    observed_error = 0
    try:
        _ = untouched_failure^.take()
    except error:
        observed_error = error
    assert_equal(observed_error, 31)

    var success_drops = 0
    var failure_drops = 0
    with_success(Pointer(to=success_drops), Pointer(to=failure_drops))
    assert_equal(success_drops, 1)
    assert_equal(failure_drops, 0)
    with_failure(Pointer(to=success_drops), Pointer(to=failure_drops))
    assert_equal(success_drops, 1)
    assert_equal(failure_drops, 1)
    transfer_success(Pointer(to=success_drops), Pointer(to=failure_drops))
    assert_equal(success_drops, 2)
    assert_equal(failure_drops, 1)
    transfer_failure(Pointer(to=success_drops), Pointer(to=failure_drops))
    assert_equal(success_drops, 2)
    assert_equal(failure_drops, 2)
    var borrowed = Outcome[Owned, Owned].success(Owned(43))
    assert_equal(borrowed.visit[Int](owned_payload, owned_payload), 43)
    assert_equal(borrowed.visit[Int](owned_payload, owned_payload), 43)
    var extracted: Int
    try:
        var owned = borrowed^.take()
        extracted = owned.payload
    except error:
        extracted = error.payload
    assert_equal(extracted, 43)
    print("outcome runtime passed")


def with_success[
    s: MutOrigin, e: MutOrigin
](successes: Pointer[Int, origin=s], failures: Pointer[Int, origin=e]):
    var value = Outcome[Token[s], Token[e]].success(Token[s](29, successes))
    _ = failures
    _ = value


def with_failure[
    s: MutOrigin, e: MutOrigin
](successes: Pointer[Int, origin=s], failures: Pointer[Int, origin=e]):
    var value = Outcome[Token[s], Token[e]].failure(Token[e](31, failures))
    _ = successes
    _ = value


def transfer_success[
    s: MutOrigin, e: MutOrigin
](successes: Pointer[Int, origin=s], failures: Pointer[Int, origin=e]) raises:
    var value = Outcome[Token[s], Token[e]].success(Token[s](37, successes))
    var payload = 0
    try:
        var token = value^.take()
        payload = token.payload
    except error:
        _ = error
    assert_equal(payload, 37)
    _ = failures


def transfer_failure[
    s: MutOrigin, e: MutOrigin
](successes: Pointer[Int, origin=s], failures: Pointer[Int, origin=e]) raises:
    var value = Outcome[Token[s], Token[e]].failure(Token[e](41, failures))
    var payload = 0
    try:
        _ = value^.take()
    except token:
        payload = token.payload
    assert_equal(payload, 41)
    _ = successes


@fieldwise_init
struct Owned(Movable):
    var payload: Int


def owned_payload(value: Owned) -> Int:
    return value.payload
