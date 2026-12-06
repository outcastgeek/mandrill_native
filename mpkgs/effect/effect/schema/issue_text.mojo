"""Admitted immutable UTF-8 diagnostic text and sticky formatting failures."""
from .prepared_array import PreparedJsonArrayBuilder, SharedPreparedJsonArray
from ..memory.storage import MemoryError, _checked_add
from std.collections.string import StringSpan
from std.utils import Variant


@fieldwise_init
struct _FormatFailure(ImplicitlyCopyable):
    pass


@fieldwise_init
struct _Utf8Failure(ImplicitlyCopyable):
    pass


struct PreparedDiagnosticTextError(Copyable, Movable, Writable):
    var _arm: Variant[MemoryError, _FormatFailure, _Utf8Failure]
    comptime Memory = 1
    comptime Format = 2
    comptime InvalidUtf8 = 3

    def __init__(
        out self, *, var arm: Variant[MemoryError, _FormatFailure, _Utf8Failure]
    ):
        self._arm = arm^

    def __init__(out self, *, copy: Self):
        self._arm = copy._arm.copy()

    @staticmethod
    def from_memory(error: MemoryError) -> Self:
        return Self(
            arm=Variant[MemoryError, _FormatFailure, _Utf8Failure](error.copy())
        )

    @staticmethod
    def format_failed() -> Self:
        return Self(
            arm=Variant[MemoryError, _FormatFailure, _Utf8Failure](
                _FormatFailure()
            )
        )

    @staticmethod
    def invalid_utf8() -> Self:
        return Self(
            arm=Variant[MemoryError, _FormatFailure, _Utf8Failure](
                _Utf8Failure()
            )
        )

    def kind(self) -> Int:
        if self._arm.isa[MemoryError]():
            return Self.Memory
        if self._arm.isa[_FormatFailure]():
            return Self.Format
        return Self.InvalidUtf8

    def memory_error(self) -> Optional[MemoryError]:
        if self._arm.isa[MemoryError]():
            return self._arm[MemoryError].copy()
        return None

    def write_to(self, mut writer: Some[Writer]):
        writer.write("PreparedDiagnosticTextError(", self.kind(), ")")


struct PreparedDiagnosticText(Movable):
    var _unsafe_bytes: SharedPreparedJsonArray[UInt8]

    def __init__(out self, *, var unsafe_bytes: SharedPreparedJsonArray[UInt8]):
        """Unsafe: bytes have been validated UTF-8 and have no mutable alias."""
        self._unsafe_bytes = unsafe_bytes^

    def try_clone(self) raises MemoryError -> Self:
        return Self(unsafe_bytes=self._unsafe_bytes.try_clone())

    def as_span(self) -> Span[mut=False, UInt8, origin_of(self)]:
        var bytes = self._unsafe_bytes.as_slice()
        return Span(
            unsafe_ptr=Pointer[UInt8, origin_of(self)](
                unsafe_from_address=Int(bytes.unsafe_ptr())
            ),
            length=len(bytes),
        )

    def as_str(self) -> StringSpan[origin_of(self)]:
        return StringSpan(unsafe_from_utf8=self.as_span())

    def into_bytes(deinit self) -> SharedPreparedJsonArray[UInt8]:
        return self._unsafe_bytes^


@fieldwise_init
struct PreparedDiagnosticTextBuilder(Movable, Writer):
    var _bytes: PreparedJsonArrayBuilder[UInt8]
    var _failure: Optional[PreparedDiagnosticTextError]

    def _write_bytes(
        mut self, bytes: Span[mut=False, UInt8, _]
    ) raises PreparedDiagnosticTextError:
        if self._failure:
            raise self._failure.value().copy()
        try:
            var requested = _checked_add(len(self._bytes), len(bytes))
            if requested > self._bytes.capacity():
                raise MemoryError(
                    MemoryError.ValueTooLarge, requested, self._bytes.capacity()
                )
            for byte in bytes:
                self._bytes.append(byte)
        except error:
            var failed = PreparedDiagnosticTextError.from_memory(error)
            self._failure = failed.copy()
            raise failed^

    def write_text(
        mut self, text: StringSpan
    ) raises PreparedDiagnosticTextError:
        self._write_bytes(text.as_bytes())

    def write_bytes(mut self, bytes: Span[mut=False, UInt8, _]):
        try:
            self._write_bytes(bytes)
        except error:
            if not self._failure:
                self._failure = error^

    def write_string(mut self, text: StringSpan):
        self.write_bytes(text.as_bytes())

    def write_format(
        mut self, value: Some[Writable]
    ) raises PreparedDiagnosticTextError:
        if self._failure:
            raise self._failure.value().copy()
        value.write_to(self)
        if self._failure:
            raise self._failure.value().copy()

    def write_format_checked[
        F: def(mut Self) raises -> None
    ](mut self, formatter: F) raises PreparedDiagnosticTextError:
        if self._failure:
            raise self._failure.value().copy()
        try:
            formatter(self)
        except:
            if not self._failure:
                self._failure = PreparedDiagnosticTextError.format_failed()
        if self._failure:
            raise self._failure.value().copy()

    def finish(
        deinit self,
    ) raises PreparedDiagnosticTextError -> PreparedDiagnosticText:
        if self._failure:
            raise self._failure.take()
        try:
            _ = StringSpan(from_utf8=self._bytes.as_slice())
        except:
            raise PreparedDiagnosticTextError.invalid_utf8()
        return PreparedDiagnosticText(unsafe_bytes=self._bytes^.publish())
