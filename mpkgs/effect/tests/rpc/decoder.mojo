"""Fragmented decoding retains the valid prefix and terminal protocol failure."""
from std.testing import assert_equal, assert_true
from std.utils import Variant
from effect.rpc.envelope_decoder import RpcEnvelopeDecoder
from effect.rpc.wire import RpcEnvelopePolicy
from effect.encoding.frame import FramePolicy, FrameError
from effect.encoding.frame_parts import FrameParts
from effect.encoding.owned import EncodingBytes
from effect.memory.storage import PreparedMemory, MemoryError
from effect.schema.context import ParseLimits
from effect.schema.issue import SchemaIssue


def framed(
    text: StringSpan, policy: FramePolicy, memory: PreparedMemory
) raises Variant[MemoryError, FrameError] -> EncodingBytes:
    var payload = EncodingBytes(memory)
    payload.extend(text.as_bytes())
    return FrameParts(payload^, policy).into_bytes()


def decoding() raises Variant[
    Error,
    MemoryError,
    FrameError,
    SchemaIssue,
    Variant[MemoryError, FrameError],
]:
    var memory = PreparedMemory(512, 65536)
    var policy = RpcEnvelopePolicy(
        FramePolicy(4096), ParseLimits(4096, 16, 256, 64, 16)
    )
    var bytes = framed(
        '{"operation":"load","revision":1,"call":"one","kind":"request","payload":7,"metadata":{}}',
        policy.frame,
        memory,
    )
    var decoder = RpcEnvelopeDecoder(policy, memory)
    var first = decoder.push(bytes.as_slice()[:4])
    var first_count: Int
    try:
        first_count = len(first^.take())
    except failure:
        raise Error("partial header must remain pending")
    assert_equal(first_count, 0)
    var next = decoder.push(bytes.as_slice()[4:])
    # Extract the decoder result separately from assertions' Error channel.
    var envelopes: type_of(next^.take())
    try:
        envelopes = next^.take()
    except failure:
        raise Error("fragmented complete envelope")
    assert_equal(len(envelopes), 1)
    assert_true(envelopes._unsafe_at(0).kind.is_request())
    var invalid = framed('{"unknown":true}', policy.frame, memory)
    var combined = EncodingBytes(memory)
    combined.extend(bytes.as_slice())
    combined.extend(invalid.as_slice())
    var failed = decoder.push(combined.as_slice())
    assert_true(failed.is_failure())
    try:
        _ = failed^.take()
    except failure:
        var prefix, error = failure^.into_parts()
        assert_equal(len(prefix), 1)
        assert_true(not error.is_frame())
    var poisoned = decoder.push(bytes.as_slice())
    assert_true(poisoned.is_failure())
    try:
        _ = poisoned^.take()
    except failure:
        var prefix, error = failure^.into_parts()
        assert_equal(len(prefix), 0)
        assert_true(error.is_poisoned())


def main() raises:
    try:
        decoding()
    except error:
        raise Error("RPC decoder consumer failed")
