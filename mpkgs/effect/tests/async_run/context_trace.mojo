"""Per-run trace ownership survives both protected and ordinary child forks."""
from std.collections import Dict
from std.testing import assert_equal, assert_true, assert_false
from effect.runtime.poll import RunContext
from effect.runtime.trace import (
    TraceContext,
    SharedAnnotations,
    Annotations,
    SpanId,
)
from effect.memory.storage import PreparedMemory


def main() raises:
    var memory = PreparedMemory(16, 1024)
    var values = Dict[String, String]()
    values["request"] = "retained"
    var context = RunContext()
    context.trace = TraceContext(
        SharedAnnotations(Annotations(values^), memory),
        SpanId("parent-span", memory),
    )
    var trace_active = memory.usage().active
    context.mask_depth = 1
    var protected = context._fork(memory)
    assert_false(context._published)
    assert_false(protected.interrupted())
    context.mask_depth = 0
    var child = context._fork(memory)
    assert_true(Bool(context._published))
    assert_equal(memory.usage().active, trace_active + 1)
    context.trace = TraceContext()
    assert_equal(protected.trace.annotations.get("request").value(), "retained")
    assert_equal(child.trace.annotations.get("request").value(), "retained")
    assert_equal(protected.trace.span.value().as_str(), "parent-span")
    assert_equal(child.trace.span.value().as_str(), "parent-span")
    context.request_cancel()
    assert_true(child.interrupted())
    assert_false(protected.interrupted())
    _ = context^
    _ = child^
    assert_equal(memory.usage().active, trace_active)
    assert_equal(protected.trace.span.value().as_str(), "parent-span")
    _ = protected^
    assert_equal(memory.usage().active, 0)
    print(
        "run context trace: owned inheritance before linked/masked forks;"
        " independent retirement: PASS"
    )
