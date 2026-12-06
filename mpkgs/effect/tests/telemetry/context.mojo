"""Owned trace snapshots retain values or the exact refusal; never empty fallback."""
from std.collections import Dict
from std.hash import hash
from std.testing import assert_equal
from effect.runtime.trace import (
    Annotations,
    SharedAnnotations,
    SpanId,
    TraceContext,
    TraceSnapshot,
)
from effect.memory.storage import PreparedMemory, MemoryError
from effect.core.capture import require_owned_capture


def main() raises:
    require_owned_capture[TraceContext]()
    var controls = PreparedMemory(4, 512)
    var values = Dict[String, String]()
    values[String("token")] = String("retained")
    var annotations = SharedAnnotations(Annotations(values^), controls)
    var span = SpanId.from_u64(255)
    assert_equal(span.as_str(), StringSpan("00000000000000ff"))
    var same_span = SpanId.from_u64(255)
    assert_equal(span == same_span, True)
    assert_equal(hash(span), hash(same_span))
    var context = TraceContext(annotations^, span^)
    var snapshot = TraceSnapshot(context)
    var retained = snapshot.retain()
    _ = context^
    assert_equal(
        retained.annotations.get("token").value(), StringSpan("retained")
    )
    assert_equal(
        snapshot.borrow().span.value().as_str(), StringSpan("00000000000000ff")
    )
    _ = retained^
    _ = snapshot^
    assert_equal(controls.usage().active, 0)

    var limited = PreparedMemory(2, 512, owner_limit=4)
    var entries = Dict[String, String]()
    entries[String("key")] = String("original")
    var original = TraceContext(
        SharedAnnotations(Annotations(entries^), limited), None
    )
    var refused = TraceSnapshot(original)
    var code = 0
    try:
        _ = refused.borrow()
    except error:
        code = error.code
    assert_equal(code, MemoryError.OwnerLimit)
    var clone = refused.clone()
    code = 0
    try:
        _ = clone.retain()
    except error:
        code = error.code
    assert_equal(code, MemoryError.OwnerLimit)
    assert_equal(
        original.annotations.get("key").value(), StringSpan("original")
    )
    _ = clone^
    _ = refused^
    _ = original^
    assert_equal(limited.usage().active, 0)
    print(
        "trace context: owned propagation, exact snapshot refusal and"
        " retirement: PASS"
    )
