from frame import make_pool
from effect.encoding.ndjson import (
    NdjsonPolicy,
    NdjsonError,
    NewlinePolicy,
    BlankLinePolicy,
    FinalLinePolicy,
    PreparedNdjsonDecoder,
    FixedNdjsonDecodeFailure as PreparedNdjsonDecodeFailure,
)
from effect.encoding.batch import PreparedBatch
from effect.encoding.ndjson_decoder import NdjsonDecoder
from effect.encoding.bytes import PreparedBytes
from effect.core.outcome import Outcome
from effect.memory.storage import PreparedMemory
from effect.memory.storage import Region, RegionKey, MemoryError
from effect.schema.prepared_array import (
    PreparedJsonArrayPool,
    PreparedJsonArrayCapacity,
)
from std.testing import assert_equal


def succeeded(
    var result: Outcome[
        PreparedBatch[PreparedBytes, 3], PreparedNdjsonDecodeFailure[3]
    ]
) raises -> PreparedBatch[PreparedBytes, 3]:
    try:
        return result^.take()
    except failure:
        raise Error("unexpected NDJSON failure")


struct Results:
    pass


def main() raises:
    var pool = make_pool()
    var records = PreparedMemory(4, 1024)
    var policy = NdjsonPolicy(
        2,
        NewlinePolicy.accept_crlf(),
        BlankLinePolicy.skip(),
        FinalLinePolicy.accept_eof(),
    )
    var decoder = PreparedNdjsonDecoder(policy, pool)
    var input: Array[UInt8, 7] = [
        UInt8(123),
        UInt8(125),
        UInt8(13),
        UInt8(10),
        UInt8(10),
        UInt8(91),
        UInt8(93),
    ]
    var early = succeeded(decoder.push[3](Span(input)[:3], records))
    assert_equal(len(early), 0)
    _ = early^
    var complete = succeeded(decoder.push[3](Span(input)[3:], records))
    assert_equal(len(complete), 1)
    var first = complete.take(0)
    assert_equal(len(first), 2)
    assert_equal(first.as_span()[0], UInt8(123))
    var last = decoder^.finish()
    assert_equal(len(last.value()), 2)
    assert_equal(last.value().as_span()[1], UInt8(93))
    _ = first^
    _ = complete^
    _ = last^
    # LF policy rejects a trailing CR; already completed lines remain owned.
    var strict = NdjsonPolicy(
        8,
        NewlinePolicy.lf(),
        BlankLinePolicy.reject(),
        FinalLinePolicy.require_newline(),
    )
    var rejected = PreparedNdjsonDecoder(strict, pool)
    var lines: Array[UInt8, 6] = [
        UInt8(49),
        UInt8(10),
        UInt8(50),
        UInt8(13),
        UInt8(10),
        UInt8(10),
    ]
    var result = rejected.push[3](Span(lines), records)
    var code = 0
    try:
        _ = result^.take()
    except failure:
        code = failure.error.code
        var accepted = failure.completed.take()
        assert_equal(len(accepted), 1)
        var line = accepted.take(0)
        assert_equal(line.as_span()[0], UInt8(49))
    assert_equal(code, NdjsonError.invalid_carriage_return)
    var again = rejected.push[3](Span(input), records)
    try:
        _ = again^.take()
    except failure:
        assert_equal(failure.error.code, NdjsonError.invalid_carriage_return)
    var bounded = PreparedNdjsonDecoder(policy, pool)
    var long: Array[UInt8, 4] = [UInt8(49), UInt8(50), UInt8(51), UInt8(52)]
    var oversized = bounded.push[3](Span(long), records)
    try:
        _ = oversized^.take()
    except failure:
        assert_equal(failure.error.code, NdjsonError.line_too_long)
    var ordinary = NdjsonDecoder.new(policy, PreparedMemory(16, 1024))
    var ordinary_first = ordinary.push(Span(input)[:3]).take()
    assert_equal(len(ordinary_first), 0)
    var ordinary_complete = ordinary.push(Span(input)[3:]).take()
    assert_equal(len(ordinary_complete), 1)
    assert_equal(ordinary_complete.get(0).as_slice()[0], UInt8(123))
    var ordinary_last = ordinary^.finish()
    assert_equal(ordinary_last.value().as_slice()[1], UInt8(93))
    var arrays = PreparedJsonArrayPool[PreparedBytes].prepare(
        Region[Results](RegionKey[Results](), 1, 256),
        PreparedMemory(1, 1024),
        PreparedJsonArrayCapacity(1, 3),
        PreparedMemory(1, 128),
    )
    var held_results = arrays.reserve()
    var runtime_decoder = PreparedNdjsonDecoder.prepare(policy, pool)
    try:
        _ = runtime_decoder.push(Span(input), arrays).take()
    except failure:
        assert_equal(failure.error.memory.value().code, MemoryError.NoSlot)
        assert_equal(Bool(failure.completed), False)
    _ = held_results^
    var runtime_results = runtime_decoder.push(Span(input), arrays).take()
    assert_equal(len(runtime_results), 1)
    assert_equal(runtime_results.as_slice()[0].as_span()[0], UInt8(123))
    var runtime_last = runtime_decoder^.finish()
    assert_equal(runtime_last.value().as_span()[1], UInt8(93))
    var segment_policy = NdjsonPolicy(
        2,
        NewlinePolicy.lf(),
        BlankLinePolicy.reject(),
        FinalLinePolicy.accept_eof(),
    )
    var segment_text = String("1234")
    var segment_decoder = PreparedNdjsonDecoder(segment_policy, pool)
    var segment_results = PreparedMemory(1, 1024)
    try:
        _ = segment_decoder.push[3](
            segment_text.as_bytes(), segment_results
        ).take()
    except failure:
        assert_equal(failure.error.code, NdjsonError.line_too_long)
        assert_equal(failure.error.observed, 4)
    var ordinary_segment = NdjsonDecoder.new(
        segment_policy, PreparedMemory(4, 256)
    )
    try:
        _ = ordinary_segment.push(segment_text.as_bytes()).take()
    except failure:
        assert_equal(failure.error.code, NdjsonError.line_too_long)
        assert_equal(failure.error.observed, 4)
    print(
        "NDJSON: fragmented CRLF, blank skip, EOF delivery, exact line bound,"
        " prefix ownership and poison PASS"
    )
