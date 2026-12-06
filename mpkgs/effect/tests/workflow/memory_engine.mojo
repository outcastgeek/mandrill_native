"""Ordinary provider tables grow through physical R storage without logical quotas."""
from std.testing import assert_equal, assert_true
from std.sys import size_of, align_of
from effect.workflow.memory_engine import MemoryWorkflowEngine
from effect.workflow.memory_engine.state import _State, _Run
from effect.workflow.types import (
    WorkflowRegistration,
    WorkflowHandle,
    WorkflowHead,
    WorkflowError,
    WorkflowStatus,
)
from effect.workflow.codec import immutable_bytes
from effect.core.encoded import EncodedBytes
from effect.memory.storage import PreparedMemory, MemoryError

comptime Engine = MemoryWorkflowEngine[EncodedBytes, EncodedBytes]
comptime State = _State[EncodedBytes, EncodedBytes]
comptime Registration = WorkflowRegistration[EncodedBytes, EncodedBytes]
comptime Run = _Run[EncodedBytes, EncodedBytes]


def registration(
    payloads: PreparedMemory, name: StringSpan
) raises -> Registration:
    return Registration(
        immutable_bytes(name.as_bytes(), payloads),
        1,
        immutable_bytes("v1".as_bytes(), payloads),
    )


def main() raises:
    var payloads = PreparedMemory(256, 2048)
    # These are this caller's physical cells, sized from actual record layouts.
    var width = max(
        size_of[State](), max(32 * size_of[Registration](), 32 * size_of[Run]())
    )
    var alignment = max(
        64,
        max(align_of[State](), max(align_of[Registration](), align_of[Run]())),
    )
    var metadata = PreparedMemory(8, width, alignment)
    var engine = Engine.new(metadata)
    var alias = engine.try_clone()
    for index in range(12):
        var name = String(index)
        var definition = registration(payloads, StringSpan(name))
        try:
            engine.register_now(definition)
        except error:
            raise Error("expected ordinary definition growth")
        var run = immutable_bytes(StringSpan(name).as_bytes(), payloads)
        var input = immutable_bytes("input".as_bytes(), payloads)
        var handle = WorkflowHandle(
            run.try_clone(), definition.identity.try_clone(), 1
        )
        var head: WorkflowHead[EncodedBytes, EncodedBytes]
        try:
            head = engine.start_now(handle, input)
        except error:
            raise Error("expected ordinary run growth")
        assert_equal(head.status, WorkflowStatus.Ready)
        assert_equal(head.execution, UInt64(0))
        assert_equal(head.history_revision, UInt64(0))
        var observed: Optional[WorkflowHead[EncodedBytes, EncodedBytes]]
        try:
            observed = alias.inspect_now(run)
        except error:
            raise Error("expected retained ordinary lookup")
        assert_true(Bool(observed))
        assert_true(observed.value().encoded_input.equals(input))
        # An identical start reuses the same run rather than growing inventory.
        try:
            head = alias.start_now(handle, input)
        except error:
            raise Error("expected idempotent start")
    var limited = Engine.default(PreparedMemory(2, width, alignment))
    var first = registration(payloads, "first")
    var second = registration(payloads, "second")
    try:
        limited.register_now(first)
    except error:
        raise Error("expected first physical registration")
    var refused = False
    try:
        limited.register_now(second)
    except error:
        refused = (
            error.code == WorkflowError.Storage
            and error.memory_code == MemoryError.NoSlot
        )
    assert_true(refused)
    try:
        limited.register_now(first)
    except error:
        raise Error("refusal changed existing definition")
