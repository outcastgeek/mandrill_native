"""Physically prepared diagnostic messages and independently retained FIFO drains."""
from std.sys import size_of
from std.utils.lock import BlockingSpinLock
from ._telemetry_sync import OwnerLock
from .diagnostics import DiagnosticOverflow
from .text import PreparedText
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.defect import Defect, DefectKind
from ..encoding.bytes import PreparedBytePool, PreparedBytes
from ..memory.buffer import PreparedValues
from ..memory.storage import (
    CACHE_LINE_ALIGNMENT,
    PreparedMemory,
    MemoryError,
    SharedSlot,
    SlotPool,
    PoolLease,
    Region,
    RegionKey,
    _checked_add,
    _checked_mul,
)


@fieldwise_init
struct DiagnosticFormatError(ImplicitlyCopyable):
    var code: Int


struct PreparedDiagnosticError(Movable, Writable):
    var kind: Int
    var memory: Optional[MemoryError]
    comptime Memory = 1
    comptime Formatter = 2

    def __init__(out self, error: MemoryError):
        self.kind = Self.Memory
        self.memory = error.copy()

    def __init__(out self):
        self.kind = Self.Formatter
        self.memory = None

    def write_to(self, mut writer: Some[Writer]):
        if self.memory:
            writer.write("Memory(", self.memory.value(), ")")
        else:
            writer.write("Formatter")


@fieldwise_init
struct PreparedDiagnostic(Movable):
    var _kind: DefectKind
    var _message: PreparedBytes
    var _truncated: Bool
    var _original_length: Optional[UInt]

    def kind(self) -> DefectKind:
        return self._kind

    def message(self) -> StringSpan[origin_of(self)]:
        # Only checked UTF-8 text reaches publication.
        return StringSpan(unsafe_from_utf8=self._message.as_span())

    def panic_message_truncated(self) -> Bool:
        return self._truncated

    def panic_original_length(self) -> Optional[UInt]:
        return self._original_length


struct PreparedDiagnosticSnapshot(Movable, Sized):
    var _page: PoolLease[PreparedValues[PreparedDiagnostic]]
    var _discarded: UInt

    def __init__(
        out self,
        var page: PoolLease[PreparedValues[PreparedDiagnostic]],
        discarded: UInt,
    ):
        self._page = page^
        self._discarded = discarded

    def __deinit__(deinit self):
        ref page = self._page.value()
        try:
            page.truncate(0)
        except:
            pass
        _ = self._page^

    def __len__(self) -> Int:
        return len(self._page.value())

    def entries(ref self) -> ref[self] Self:
        return self

    def discarded(self) -> UInt:
        return self._discarded

    def get(
        self, index: Int
    ) raises MemoryError -> ref[self] PreparedDiagnostic:
        ref value = self._page.value().get(index)
        return Pointer[PreparedDiagnostic, origin_of(self)](
            unsafe_from_address=Int(Pointer(to=value))
        )[]


struct _Core(Movable, UnsafeAuditedCapture):
    var gate: BlockingSpinLock
    var entries: PreparedValues[PreparedDiagnostic]
    var messages: PreparedBytePool
    var snapshots: SlotPool[PreparedValues[PreparedDiagnostic]]
    var discarded: UInt
    var limit: Int
    var overflow: DiagnosticOverflow

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[PreparedDiagnostic]()
        require_owned_capture[PreparedBytePool]()
        require_owned_capture[SlotPool[PreparedValues[PreparedDiagnostic]]]()

    def __init__(
        out self,
        var entries: PreparedValues[PreparedDiagnostic],
        var messages: PreparedBytePool,
        var snapshots: SlotPool[PreparedValues[PreparedDiagnostic]],
        limit: Int,
        overflow: DiagnosticOverflow,
    ):
        self.gate = BlockingSpinLock()
        self.entries = entries^
        self.messages = messages^
        self.snapshots = snapshots^
        self.discarded = 0
        self.limit = limit
        self.overflow = overflow

    def discard(mut self):
        if self.discarded < UInt.max:
            self.discarded += 1


@fieldwise_init
struct PreparedDiagnosticCapacity(Equatable, ImplicitlyCopyable, Writable):
    var entries: Int
    var messages: Int
    var bytes_per_message: Int
    var snapshots: Int

    def __eq__(self, other: Self) -> Bool:
        return (
            self.entries == other.entries
            and self.messages == other.messages
            and self.bytes_per_message == other.bytes_per_message
            and self.snapshots == other.snapshots
        )

    def storage_bytes(
        self, alignment: Int = CACHE_LINE_ALIGNMENT
    ) raises MemoryError -> Int:
        if (
            self.entries <= 0
            or self.messages <= 0
            or self.bytes_per_message < 0
            or self.snapshots <= 0
        ):
            raise MemoryError(MemoryError.InvalidLayout)
        var total = PreparedBytePool.storage_bytes(
            self.messages, self.bytes_per_message, alignment
        )
        total = _checked_add(
            total, PreparedMemory.storage_bytes(1, size_of[_Core](), alignment)
        )
        total = _checked_add(
            total,
            PreparedMemory.storage_bytes(
                self.snapshots,
                size_of[PreparedValues[PreparedDiagnostic]](),
                alignment,
            ),
        )
        return _checked_add(
            total,
            PreparedMemory.storage_bytes(
                _checked_add(self.snapshots, 1),
                _checked_mul(self.entries, size_of[PreparedDiagnostic]()),
                alignment,
            ),
        )


struct PreparedDiagnostics(Movable):
    var _core: SharedSlot[_Core]

    def __init__(out self, *, var unsafe_core: SharedSlot[_Core]):
        self._core = unsafe_core^

    @staticmethod
    def prepare[
        MessageTag: AnyType, SnapshotTag: AnyType
    ](
        states: PreparedMemory,
        var messages: Region[MessageTag],
        text_backing: PreparedMemory,
        var snapshots: Region[SnapshotTag],
        table_backing: PreparedMemory,
        controls: PreparedMemory,
        capacity: PreparedDiagnosticCapacity,
        overflow: DiagnosticOverflow,
    ) raises MemoryError -> Self:
        _ = capacity.storage_bytes()
        if (
            messages.select(RegionKey[MessageTag]()).usage().capacity
            != capacity.messages
            or snapshots.select(RegionKey[SnapshotTag]()).usage().capacity
            != capacity.snapshots
        ):
            raise MemoryError(MemoryError.InvalidLayout)
        var pool = PreparedBytePool(
            messages^, text_backing, controls, capacity.bytes_per_message
        )

        def page(
            index: Int,
        ) raises MemoryError {table_backing, capacity} -> PreparedValues[
            PreparedDiagnostic
        ]:
            return PreparedValues[PreparedDiagnostic](
                table_backing, capacity.entries
            )

        var pages = snapshots^.prepare_pool[PreparedValues[PreparedDiagnostic]](
            page
        )
        var entries = PreparedValues[PreparedDiagnostic](
            table_backing, capacity.entries
        )
        return Self(
            unsafe_core=states.reserve[_Core]()
            .initialize(
                _Core(entries^, pool^, pages^, capacity.entries, overflow)
            )
            .share()
        )

    def try_clone(self) raises MemoryError -> Self:
        return Self(unsafe_core=self._core.try_clone())

    def _discard(self):
        var pointer = self._core._unsafe_mut_pointer()
        var lock = OwnerLock(Pointer(to=self._core), Pointer(to=pointer[].gate))
        with lock:
            pointer[].discard()

    def _skip_newest(self) -> Bool:
        var pointer = self._core._unsafe_mut_pointer()
        ref core = pointer[]
        var lock = OwnerLock(Pointer(to=self._core), Pointer(to=core.gate))
        with lock:
            if (
                core.overflow == .discard_newest
                and len(core.entries) == core.limit
            ):
                core.discard()
                return True
        return False

    def _publish(self, var event: PreparedDiagnostic) -> Bool:
        var incoming: Optional[PreparedDiagnostic] = event^
        var retired: Optional[PreparedDiagnostic] = None
        var accepted = True
        var pointer = self._core._unsafe_mut_pointer()
        ref core = pointer[]
        var lock = OwnerLock(Pointer(to=self._core), Pointer(to=core.gate))
        with lock:
            if len(core.entries) == core.limit:
                core.discard()
                if core.overflow == .discard_newest:
                    accepted = False
                else:
                    retired = core.entries.pop_front()
            if accepted:
                core.entries._unsafe_append_reserved(incoming.take())
        _ = retired^
        _ = incoming^
        return accepted

    def _record[
        F: def(mut PreparedText) raises DiagnosticFormatError -> None
    ](
        self,
        kind: DefectKind,
        truncated: Bool,
        original_length: Optional[UInt],
        formatter: F,
    ) raises PreparedDiagnosticError -> Bool:
        if self._skip_newest():
            return False
        var text: PreparedText
        try:
            text = PreparedText(self._core.value().messages.checkout())
        except error:
            self._discard()
            raise PreparedDiagnosticError(error)
        var format_failed = False
        try:
            formatter(text)
        except:
            format_failed = True
        try:
            text.check()
        except error:
            self._discard()
            raise PreparedDiagnosticError(error)
        if format_failed:
            self._discard()
            raise PreparedDiagnosticError()
        try:
            _ = text.as_str()
        except:
            self._discard()
            raise PreparedDiagnosticError()
        return self._publish(
            PreparedDiagnostic(
                kind, text^.into_bytes(), truncated, original_length
            )
        )

    def try_record(
        self, kind: DefectKind, message: StringSpan
    ) raises PreparedDiagnosticError -> Bool:
        def format(
            mut text: PreparedText,
        ) raises DiagnosticFormatError {message}:
            text.write_string(message)

        return self._record(kind, False, None, format)

    def try_record_format[
        T: Writable
    ](self, kind: DefectKind, value: T) raises PreparedDiagnosticError -> Bool:
        def format(mut text: PreparedText) raises DiagnosticFormatError {value}:
            value.write_to(text)

        return self._record(kind, False, None, format)

    def try_record_format[
        F: def(mut PreparedText) raises DiagnosticFormatError -> None
    ](
        self, kind: DefectKind, formatter: F
    ) raises PreparedDiagnosticError -> Bool:
        return self._record(kind, False, None, formatter)

    def record_defect(
        self, defect: Defect
    ) raises PreparedDiagnosticError -> Bool:
        def format(
            mut text: PreparedText,
        ) raises DiagnosticFormatError {defect}:
            text.write_string(defect.message())

        return self._record(
            defect.kind(),
            defect.panic_message_truncated(),
            defect.panic_original_length(),
            format,
        )

    def try_drain(self) raises MemoryError -> PreparedDiagnosticSnapshot:
        var page = self._core.value().snapshots.try_checkout()
        var pointer = self._core._unsafe_mut_pointer()
        ref core = pointer[]
        var discarded: UInt
        var lock = OwnerLock(Pointer(to=self._core), Pointer(to=core.gate))
        with lock:
            while len(core.entries):
                var event = core.entries.pop_front()
                page.value()._unsafe_append_reserved(event.take())
            discarded = core.discarded
        return PreparedDiagnosticSnapshot(page^, discarded)

    def discarded(self) -> UInt:
        var pointer = self._core._unsafe_mut_pointer()
        var lock = OwnerLock(Pointer(to=self._core), Pointer(to=pointer[].gate))
        with lock:
            return pointer[].discarded
