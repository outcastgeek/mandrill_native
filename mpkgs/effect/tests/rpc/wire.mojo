"""A valid unary request and success reply retain actual framed Schema payloads."""
from std.testing import assert_true, assert_equal
from effect.rpc.definition import (
    OperationId,
    RpcCallId,
    RpcVersion,
    RpcOperationSpec,
    RpcOperationKind,
)
from effect.rpc.wire import (
    RpcEnvelope,
    RpcEnvelopePolicy,
    RpcEnvelopeKind,
    RpcMetadata,
    encode_request,
    decode_envelope,
    _freeze,
)
from effect.encoding.frame import FramePolicy, complete_frames
from effect.schema.json import JsonParser
from effect.schema.context import (
    ParseLimits,
    ParsePolicy,
    SchemaErrorMode,
    UnknownFields,
    DuplicateFields,
)
from effect.memory.storage import PreparedMemory


def main() raises:
    var memory = PreparedMemory(1024, 65536)
    var operation: OperationId
    var call: RpcCallId
    var operation_bytes = _freeze("entity.load".as_bytes(), memory)
    try:
        operation = OperationId.from_bytes(operation_bytes^)
    except error:
        raise Error("operation")
    var call_bytes = _freeze("call-1".as_bytes(), memory)
    try:
        call = RpcCallId.from_bytes(call_bytes^)
    except error:
        raise Error("call")
    var version: RpcVersion
    try:
        version = RpcVersion(UInt32(1))
    except error:
        raise Error("revision")
    var frame_policy: FramePolicy
    try:
        frame_policy = FramePolicy(4096)
    except error:
        raise Error("frame policy")
    var limits = ParseLimits(4096, 16, 256, 64, 16)
    var policy = RpcEnvelopePolicy(frame_policy^, limits)
    var parser = JsonParser(memory)
    var payload: type_of(
        parser.parse(
            "7".as_bytes(),
            ParsePolicy(
                limits,
                SchemaErrorMode.first(),
                UnknownFields.reject(),
                DuplicateFields.reject(),
            ),
        )
    )
    try:
        payload = parser.parse(
            "7".as_bytes(),
            ParsePolicy(
                limits,
                SchemaErrorMode.first(),
                UnknownFields.reject(),
                DuplicateFields.reject(),
            ),
        )
    except error:
        raise Error("payload")
    var spec = RpcOperationSpec(
        operation.try_clone(), version, RpcOperationKind.Unary
    )
    var request: type_of(encode_request(spec, call, payload, policy, memory))
    try:
        request = encode_request(spec, call, payload, policy, memory)
    except error:
        raise Error("request encode")
    var framed: type_of(complete_frames(request.as_span(), policy.frame))
    try:
        framed = complete_frames(request.as_span(), policy.frame)
    except error:
        raise Error("request frame")
    assert_equal(framed.count, 1)
    var decoded: type_of(decode_envelope(framed.payload, policy, memory))
    try:
        decoded = decode_envelope(framed.payload, policy, memory)
    except error:
        raise Error("request decode")
    assert_true(decoded.operation.equals(operation))
    assert_true(decoded.call.equals(call))
    assert_true(decoded.kind.is_request())
    var metadata = RpcMetadata.empty(memory)
    metadata.insert("server", "native")
    var response = RpcEnvelope(
        operation.try_clone(),
        version,
        call.try_clone(),
        RpcEnvelopeKind.success(),
        None,
        payload.try_clone(),
        metadata^,
    )
    var parts: type_of(response.encode(policy, memory))
    try:
        parts = response.encode(policy, memory)
    except error:
        raise Error("reply encode")
    var bytes: type_of(parts^.into_bytes())
    try:
        bytes = parts^.into_bytes()
    except error:
        raise Error("reply frame encode")
    var reply_frames: type_of(complete_frames(bytes.as_slice(), policy.frame))
    try:
        reply_frames = complete_frames(bytes.as_slice(), policy.frame)
    except error:
        raise Error("reply frame decode")
    var reply: type_of(decode_envelope(reply_frames.payload, policy, memory))
    try:
        reply = decode_envelope(reply_frames.payload, policy, memory)
    except error:
        raise Error("reply decode")
    assert_true(reply.kind.is_success())
    assert_true(reply.call.equals(call))
    assert_equal(len(reply.metadata), 1)
    var retained = reply.try_clone()
    var entries = retained.metadata.entries()
    assert_equal(len(entries), 1)
    assert_true(
        StringSpan(unsafe_from_utf8=entries[0].value.as_span()) == "native"
    )
