from effect.http.construction import (
    PreparedHttpResponse,
    HttpResponseRejectionCause,
    HttpResponseRejection,
    HttpTransportError,
)
from effect.http.headers import (
    HttpHeadersMemory,
    HttpHeadersCapacity,
    HttpHeadersBuilder,
    _HeaderCell,
)
from effect.http.response import OwnedHttpBody, HttpResponse
from effect.http.body import HttpBodyMemory, HttpBodyMemoryCapacity
from effect.http.request import HttpStatus
from effect.core.outcome import Outcome, Defect, LibraryDefect
from effect.encoding.bytes import ByteBuffer
from effect.memory.storage import PreparedMemory, Region, RegionKey, MemoryError
from effect.runtime.poll import RunContext
from std.atomic import Atomic
from std.sys import size_of
from std.testing import assert_equal, assert_true
from response import Body, Close, Counters


struct Bodies:
    pass


struct Headers:
    pass


def refuse(
    var value: Int, mut headers: HttpHeadersBuilder
) -> Outcome[NoneType, HttpResponseRejectionCause]:
    try:
        headers.insert("x", "too-long-value")
    except error:
        return Outcome[NoneType, HttpResponseRejectionCause].failure(
            HttpResponseRejectionCause.from_memory(error^)
        )
    return Outcome[NoneType, HttpResponseRejectionCause].success(None)


def fill_small(
    var value: Int, mut headers: HttpHeadersBuilder
) -> Outcome[NoneType, HttpResponseRejectionCause]:
    try:
        headers.insert("x", "ok")
    except error:
        return Outcome[NoneType, HttpResponseRejectionCause].failure(
            HttpResponseRejectionCause.from_memory(error^)
        )
    return Outcome[NoneType, HttpResponseRejectionCause].success(None)


def rejection(
    var error: HttpTransportError[Int],
) raises -> HttpResponseRejection[Int]:
    try:
        return error^.into_rejection()
    except unexpected:
        raise Error("expected a completed rejected response")


def main() raises:
    var memory = PreparedMemory(24, 4096)
    var slot = memory.reserve[Counters]()
    var counters = (
        slot
        ^.initialize(
            Counters(
                Atomic(Int64(0)),
                Atomic(Int64(0)),
                Atomic(Int64(0)),
                Atomic(Int64(0)),
                Atomic(Int64(0)),
            )
        ).share()
    )
    var payloads = PreparedMemory(2, 256)
    var bodycells = Region[Bodies](
        RegionKey[Bodies](), 1, size_of[ByteBuffer]()
    )
    var bodies = HttpBodyMemory.prepare(
        bodycells^, payloads, memory, HttpBodyMemoryCapacity(1, 16)
    )
    var headercells = Region[Headers](
        RegionKey[Headers](), 1, size_of[_HeaderCell]()
    )
    var headers = HttpHeadersMemory.prepare(
        headercells^, payloads, memory, HttpHeadersCapacity(1, 1, 4, 4)
    )
    var prepared = PreparedHttpResponse[Body, Int].reserve(
        memory, bodies, headers, 1
    )
    var result = prepared^.bind[Int, refuse](
        HttpStatus(200),
        0,
        OwnedHttpBody(Body(counters.try_clone()), Close(counters.try_clone())),
    )
    assert_equal(counters._unsafe_mut_pointer()[].closes.load(), 0)
    var context = RunContext()
    var ready = result.poll(context)
    assert_true(Bool(ready))
    var rejected = False
    try:
        _ = ready.take().take()
    except error:
        rejected = error.kind() == HttpTransportError[Int].Rejected
        var record = rejection(error^)
        var cause, retirement = record^.unpack()
        var memory_error = cause.memory_error()
        assert_equal(memory_error.value().code, MemoryError.ValueTooLarge)
        assert_true(retirement.is_failure())
        var cleanup_count = 0
        try:
            _ = retirement^.take()
        except reason:
            try:
                _ = reason^.into_primary()
            except compound:
                cleanup_count = compound.cleanups.count()
        assert_equal(cleanup_count, 2)
    assert_true(rejected)
    assert_equal(counters._unsafe_mut_pointer()[].aborts.load(), 1)
    assert_equal(counters._unsafe_mut_pointer()[].closes.load(), 1)
    assert_equal(counters._unsafe_mut_pointer()[].masks.load(), 1)
    _ = result^
    var successful = PreparedHttpResponse[Body, Int].reserve(
        memory, bodies, headers, 1
    )
    var accepted = successful^.bind[Int, fill_small](
        HttpStatus(201),
        0,
        OwnedHttpBody(Body(counters.try_clone()), Close(counters.try_clone())),
    )
    var accepted_result = accepted.poll(context)
    var response: HttpResponse[Body, Int]
    try:
        response = accepted_result.take().take()
    except:
        raise Error("prepared successful metadata rejected")
    assert_equal(response.status.code, 201)
    assert_equal(response.headers.key_at(0), "x")
    assert_equal(response.headers.value_at(0), "ok")
    var closing = response^.close()
    var retired = closing.poll(context)
    assert_true(Bool(retired))
    _ = retired^
    _ = closing^
    _ = accepted^
    # Driver loss after native acquisition preserves completed retirement;
    # successful metadata cannot silently discard its native body cleanup.
    var abandoned = PreparedHttpResponse[Body, Int].reserve(
        memory, bodies, headers, 1
    )
    var unobserved = abandoned^.bind[Int, fill_small](
        HttpStatus(200),
        0,
        OwnedHttpBody(Body(counters.try_clone()), Close(counters.try_clone())),
    )
    var loss = unobserved.settle_driver_loss()
    assert_equal(loss.kind(), HttpTransportError[Int].Rejected)
    var rejected_loss = rejection(loss^)
    var loss_cause, loss_retirement = rejected_loss^.unpack()
    assert_equal(
        loss_cause.with_defect(
            lambda (value: Defect) -> Int: value.code
        ).or_else(-1),
        LibraryDefect.RunDriverDropped.code(),
    )
    assert_true(loss_retirement.is_failure())
    _ = loss_retirement^
    _ = unobserved^
    assert_equal(counters._unsafe_mut_pointer()[].aborts.load(), 3)
    assert_equal(counters._unsafe_mut_pointer()[].closes.load(), 3)
    _ = bodies^
    _ = headers^
    _ = counters^
    assert_equal(memory.usage().active, 0)
    assert_equal(payloads.usage().active, 0)
    print(
        "Rejected HTTP metadata keeps exact refusal after masked native"
        " retirement: PASS"
    )
