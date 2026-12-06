"""Dynamic defect payloads consume selected regional bytes, not String headers."""
from effect.core.defect import Defect, DefectKind, LibraryDefect, Utf8Diagnostic
from effect.core.computation import HasMemory
from effect.memory.storage import PreparedMemory, MemoryError, SlotLease
from effect.encoding.text import RegionalText
from std.testing import assert_equal, assert_true, assert_false


@fieldwise_init
struct Environment(HasMemory):
    var storage: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.storage


@fieldwise_init
struct OwnedPanic(Movable):
    var owner: SlotLease[Int]


def retained() raises -> Defect:
    var env = Environment(PreparedMemory(4, 256))
    return Defect.from_text("regional diagnostic λ", env.memory())


def identity_and_retention() raises:
    var memory = PreparedMemory(16, 256)
    var custom = Defect.from_string(String("same message λ"), memory)
    var active = memory.usage().active
    assert_true(active > 0)
    var copy = custom.try_clone()
    assert_equal(memory.usage().active, active)
    assert_equal(custom, copy)
    _ = custom^
    assert_equal(copy.message(), "same message λ")
    var panic = Defect.from_panic_string(String("same message λ"), memory)
    assert_equal(panic.kind(), DefectKind.CallbackPanic)
    assert_equal(panic.panic_original_length().value(), UInt(15))
    assert_false(copy == panic)
    var io = Defect.from_io_text(
        RegionalText.from_text("same message λ", memory)
    )
    assert_equal(io.kind(), DefectKind.Library(LibraryDefect.ExternalIoFailure))
    assert_false(io == copy)
    var details = Utf8Diagnostic(3, UInt(2))
    var utf8 = Defect.from_utf8_text(
        RegionalText.from_text("same message λ", memory), details
    )
    assert_equal(utf8.kind(), DefectKind.Library(LibraryDefect.InvalidUtf8))
    assert_equal(utf8.utf8_error().value(), details)
    var cloned_utf8 = utf8.try_clone()
    assert_equal(utf8, cloned_utf8)
    _ = utf8^
    assert_equal(cloned_utf8.message(), "same message λ")
    var imported_io = Defect.from_io_string(
        String("native I/O diagnostic"), memory
    )
    assert_equal(imported_io.message(), "native I/O diagnostic")
    var imported_utf8 = Defect.from_utf8_string(
        String("native UTF-8 diagnostic"), memory, details
    )
    assert_equal(imported_utf8.utf8_error().value(), details)
    assert_equal(imported_utf8.message(), "native UTF-8 diagnostic")
    var escaped = retained()
    assert_equal(escaped.message(), "regional diagnostic λ")


def full_payload_refusal() raises:
    # The native String header fits one 256-byte cell; its 512-byte payload
    # cannot fit. A header-only route would incorrectly succeed here.
    var memory = PreparedMemory(1, 256)
    var refused = False
    try:
        _ = Defect.from_string(
            String(
                "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx"
            ),
            memory,
        )
    except error:
        refused = (
            error.code == MemoryError.NoSlot
            or error.code == MemoryError.ValueTooLarge
        )
    assert_true(refused)
    assert_equal(memory.usage().active, 0)
    var empty = Defect.from_string(String(""), memory)
    assert_equal(empty.message(), "")
    _ = empty^
    assert_equal(memory.usage().active, 0)


def memory_facts() raises:
    var error = MemoryError(
        MemoryError.NoSlot, 9, 2, resource=7, control=True, key=11, region=13
    )
    var original = Defect.from_memory(error)
    var clone = original.try_clone()
    assert_equal(original, clone)
    var facts = clone.memory_error()
    var retained = facts.take()
    assert_equal(retained.requested, 9)
    assert_equal(retained.available, 2)
    assert_equal(retained.resource, 7)
    assert_true(retained.control)
    assert_equal(retained.key, UInt64(11))
    assert_equal(retained.region, UInt64(13))
    var panic_memory = PreparedMemory(1, 256)
    var payload = OwnedPanic(panic_memory.reserve[Int]().initialize(41))
    var ordinary = Defect.from_panic_non_string(payload^)
    assert_equal(panic_memory.usage().active, 0)
    assert_equal(ordinary.kind(), DefectKind.CallbackPanic)
    assert_false(Bool(ordinary.panic_original_length()))


def main() raises:
    identity_and_retention()
    full_payload_refusal()
    memory_facts()
