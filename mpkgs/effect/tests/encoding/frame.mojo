from effect.encoding.bytes import ByteBuffer, PreparedBytePool, PreparedBytes
from effect.encoding.frame import (
    FRAME_HEADER_LENGTH,
    FramePolicy,
    FrameError,
    PreparedFrameDecoder,
    complete_frames,
    encode_frame_into,
)
from effect.encoding.batch import PreparedBatch
from effect.encoding.frame_parts import FrameParts
from effect.encoding.frame_decoder import FrameDecoder
from effect.encoding.owned import EncodingBytes
from effect.schema.prepared_array import (
    PreparedJsonArrayPool,
    PreparedJsonArrayCapacity,
)
from effect.memory.storage import PreparedMemory, Region, RegionKey, MemoryError
from effect.encoding.frame import (
    FixedFrameDecodeFailure as PreparedFrameDecodeFailure,
)
from effect.core.outcome import Outcome
from std.sys import size_of
from std.testing import assert_equal, assert_true


def succeeded(
    var result: Outcome[
        PreparedBatch[PreparedBytes, 3], PreparedFrameDecodeFailure[3]
    ]
) raises -> PreparedBatch[PreparedBytes, 3]:
    try:
        return result^.take()
    except failure:
        raise Error("unexpected frame failure")


struct Cells:
    pass


struct Results:
    pass


def make_pool() raises MemoryError -> PreparedBytePool:
    return PreparedBytePool(
        Region[Cells](RegionKey[Cells](), 4, size_of[ByteBuffer]()),
        PreparedMemory(4, 64),
        PreparedMemory(2, 256),
        64,
    )


def main() raises:
    var pool = make_pool()
    var policy: FramePolicy
    try:
        policy = FramePolicy(64)
    except:
        raise Error("policy failed")
    var encoded = pool.checkout()
    var text: Array[UInt8, 3] = [UInt8(97), UInt8(98), UInt8(99)]
    try:
        encode_frame_into(Span(text), encoded, policy)
    except:
        raise Error("encode failed")
    assert_equal(len(encoded), 12)
    assert_equal(encoded.as_span()[0], UInt8(1))
    assert_equal(encoded.as_span()[8], UInt8(3))
    var checked = complete_frames(encoded.as_span(), policy)
    assert_equal(checked.count, 1)
    assert_equal(checked.payload[1], UInt8(98))
    var decoder = PreparedFrameDecoder(policy, pool)
    var results = PreparedMemory(3, 1024)
    # Exhausted result admission must consume no input and must not poison.
    var no_results = decoder.push[3](encoded.as_span(), PreparedMemory(0, 512))
    var refusal = 0
    try:
        _ = no_results^.take()
    except failure:
        refusal = failure.error.code
        assert_true(not Bool(failure.completed))
    assert_equal(refusal, FrameError.backing_refused)
    var before = decoder.push[3](encoded.as_span()[:5], results)
    var first = succeeded(before^)
    assert_equal(len(first), 0)
    _ = first^
    var after = decoder.push[3](encoded.as_span()[5:], results)
    var batch = succeeded(after^)
    assert_equal(len(batch), 1)
    var payload = batch.take(0)
    assert_equal(payload.as_span()[2], UInt8(99))
    decoder.finish()
    _ = payload^
    _ = batch^
    # Later malformed input preserves the completed owning prefix and poisons.
    var bad = Array[UInt8, 9](fill=0)
    bad[0] = 2
    encoded.extend(Span(bad))
    var partial = decoder.push[3](encoded.as_span(), results)
    var code = 0
    try:
        _ = partial^.take()
    except failure:
        code = failure.error.code
        var completed = failure.completed.take()
        assert_equal(len(completed), 1)
        var accepted = completed.take(0)
        assert_equal(accepted.as_span()[0], UInt8(97))
    assert_equal(code, FrameError.unsupported_version)
    var again = decoder.push[3](Span(text), results)
    try:
        _ = again^.take()
    except failure:
        assert_equal(failure.error.code, FrameError.unsupported_version)
        assert_true(not Bool(failure.completed))
    var growing_memory = PreparedMemory(8, 512)
    var growing = EncodingBytes(growing_memory)
    growing.extend(Span(text))
    var parts = FrameParts.new(growing^, policy)
    var header, separate = parts.segments()
    assert_equal(len(header), FRAME_HEADER_LENGTH)
    assert_equal(len(separate), len(text))
    assert_equal(separate[0], text[0])
    var contiguous = parts^.into_bytes()
    assert_equal(len(contiguous), FRAME_HEADER_LENGTH + len(text))
    assert_equal(contiguous.as_slice()[FRAME_HEADER_LENGTH], text[0])
    var ordinary = FrameDecoder.new(policy, growing_memory)
    var ordinary_result = ordinary.push(contiguous.as_slice()).take()
    assert_equal(len(ordinary_result), 1)
    assert_equal(ordinary_result.get(0).as_slice()[0], text[0])
    ordinary.finish()
    var arrays = PreparedJsonArrayPool[PreparedBytes].prepare(
        Region[Results](RegionKey[Results](), 1, 256),
        PreparedMemory(1, 1024),
        PreparedJsonArrayCapacity(1, 3),
        PreparedMemory(1, 128),
    )
    var held_results = arrays.reserve()
    var runtime_decoder = PreparedFrameDecoder.prepare(policy, pool)
    try:
        _ = runtime_decoder.push(encoded.as_span(), arrays).take()
    except failure:
        assert_true(not Bool(failure.completed))
        assert_equal(failure.error.memory.value().code, MemoryError.NoSlot)
    _ = held_results^
    try:
        _ = runtime_decoder.push(encoded.as_span(), arrays).take()
    except failure:
        assert_equal(failure.error.code, FrameError.unsupported_version)
        var prefix = failure.completed.take()
        assert_equal(len(prefix), 1)
        assert_equal(prefix.as_slice()[0].as_span()[0], text[0])
        _ = prefix^
    var small_pool = make_pool()
    var oversize = PreparedFrameDecoder(FramePolicy(128), small_pool)
    var large_header = Array[UInt8, 9](fill=0)
    large_header[0] = 1
    large_header[8] = 65
    var oversize_results = PreparedMemory(1, 1024)
    try:
        _ = oversize.push[3](Span(large_header), oversize_results).take()
    except failure:
        assert_equal(
            failure.error.memory.value().code, MemoryError.ValueTooLarge
        )
        assert_equal(failure.error.memory.value().requested, 65)
        assert_equal(failure.error.memory.value().available, 64)
        assert_equal(len(failure.completed.value()), 0)
    print(
        "frames: Rust wire bytes, fragmented headers, pre-input admission"
        " retry, completed-prefix ownership and poison PASS"
    )
