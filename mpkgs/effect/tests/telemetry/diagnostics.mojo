"""Actual R-owned diagnostic FIFO, overflow, formatting and retained drain pages."""
from effect.services.diagnostics import (
    Diagnostics,
    DiagnosticCapacity,
    DiagnosticOverflow,
)
from effect.services.prepared_diagnostics import (
    PreparedDiagnostics,
    PreparedDiagnosticCapacity,
    PreparedDiagnosticError,
    PreparedDiagnostic,
    DiagnosticFormatError,
)
from effect.services.text import PreparedText
from effect.core.defect import Defect, DefectKind
from effect.memory.storage import PreparedMemory, MemoryError, Region, RegionKey
from effect.memory.buffer import PreparedValues
from effect.encoding.bytes import ByteBuffer
from std.sys import size_of
from std.testing import assert_equal


struct Messages:
    pass


struct Pages:
    pass


def refuses(mut text: PreparedText) raises DiagnosticFormatError:
    text.write_string("partial")
    raise DiagnosticFormatError(1)


def overflow_refuses(mut text: PreparedText) raises DiagnosticFormatError:
    text.write_string(
        "this text exceeds the selected message byte capacity by a lot"
    )
    raise DiagnosticFormatError(1)


def main() raises:
    var states = PreparedMemory(2, 2048)
    var values = PreparedMemory(4, 4096)
    var ordinary = Diagnostics(
        DiagnosticCapacity.bounded(2), .discard_oldest, states, values
    )
    ordinary.record(Defect(1, "first"))
    ordinary.record(Defect(2, "second"))
    var shared = ordinary.try_clone()
    shared.record(Defect(3, "third"))
    var drained = ordinary.drain()
    assert_equal(len(drained), 2)
    assert_equal(drained.get(0).code, 2)
    assert_equal(drained.get(1).code, 3)
    assert_equal(shared.discarded(), UInt(1))
    _ = drained^
    var newest = Diagnostics(
        DiagnosticCapacity.bounded(1), .discard_newest, states, values
    )
    newest.record(Defect(4, "kept"))
    newest.record(Defect(5, "discarded"))
    var kept = newest.drain()
    assert_equal(kept.get(0).code, 4)
    assert_equal(newest.discarded(), UInt(1))
    _ = kept^
    _ = newest^
    _ = ordinary^
    _ = shared^
    assert_equal(states.usage().active, 0)
    assert_equal(values.usage().active, 0)

    var controls = PreparedMemory(4, 2048)
    var text_backing = PreparedMemory(4, 64)
    var table_backing = PreparedMemory(2, 4096)
    var prepared = PreparedDiagnostics.prepare(
        PreparedMemory(1, 2048),
        Region[Messages](RegionKey[Messages](), 4, size_of[ByteBuffer]()),
        text_backing,
        Region[Pages](
            RegionKey[Pages](), 1, size_of[PreparedValues[PreparedDiagnostic]]()
        ),
        table_backing,
        controls,
        PreparedDiagnosticCapacity(2, 4, 32, 1),
        .discard_oldest,
    )
    var alias = prepared.try_clone()
    assert_equal(prepared.try_record(DefectKind.Custom, "first"), True)
    assert_equal(
        prepared.try_record_format(DefectKind.Custom, t"value {7}"), True
    )
    var panic = Defect.from_panic_static("panic")
    assert_equal(alias.record_defect(panic), True)
    assert_equal(prepared.discarded(), UInt(1))
    var snapshot = prepared.try_drain()
    assert_equal(len(snapshot), 2)
    assert_equal(snapshot.get(0).message() == "value 7", True)
    assert_equal(snapshot.get(1).kind() == DefectKind.CallbackPanic, True)
    assert_equal(snapshot.get(1).panic_original_length().value(), UInt(5))
    assert_equal(snapshot.get(1).panic_message_truncated(), False)
    assert_equal(prepared.try_record(DefectKind.Custom, "after"), True)
    var no_page = False
    try:
        _ = alias.try_drain()
    except error:
        no_page = error.code == MemoryError.NoSlot
    assert_equal(no_page, True)
    _ = snapshot^
    var next = prepared.try_drain()
    assert_equal(len(next), 1)
    assert_equal(next.get(0).message() == "after", True)
    _ = next^
    var formatted = False
    try:
        _ = alias.try_record_format(DefectKind.Custom, refuses)
    except error:
        formatted = error.kind == PreparedDiagnosticError.Formatter
    assert_equal(formatted, True)
    var memory = False
    try:
        _ = alias.try_record_format(DefectKind.Custom, overflow_refuses)
    except error:
        memory = (
            error.kind == PreparedDiagnosticError.Memory
            and error.memory.value().code == MemoryError.ValueTooLarge
        )
    assert_equal(memory, True)
    assert_equal(prepared.discarded(), UInt(3))
    _ = prepared^
    var empty = alias.try_drain()
    assert_equal(len(empty), 0)
    _ = empty^
    _ = alias^
    assert_equal(text_backing.usage().active, 0)
    assert_equal(table_backing.usage().active, 0)
    print(
        "telemetry diagnostics: ordinary/prepared FIFO, overflow, typed"
        " formatting, panic metadata and retained drains: PASS"
    )
