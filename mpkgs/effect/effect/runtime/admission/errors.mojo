"""Typed logical admission rejection and original physical memory failure."""
from std.utils import Variant
from ...memory.storage import MemoryError


@fieldwise_init
struct AdmissionError(ImplicitlyCopyable, Movable, Writable):
    var code: Int
    comptime Closed = Self(1)
    comptime Full = Self(2)
    comptime Overflow = Self(3)

    def write_to(self, mut writer: Some[Writer]):
        match self.code:
            case 1:
                writer.write("Closed")
            case 2:
                writer.write("Full")
            case 3:
                writer.write("Overflow")
            case _:
                writer.write("AdmissionError(", self.code, ")")


struct PreparedAdmissionError(Copyable, Movable, Writable):
    """Exactly one initialized memory or logical-admission arm."""

    var _arm: Variant[MemoryError, AdmissionError]

    def __init__(out self, *, var arm: Variant[MemoryError, AdmissionError]):
        self._arm = arm^

    @staticmethod
    def memory(var error: MemoryError) -> Self:
        return Self(arm=Variant[MemoryError, AdmissionError](error^))

    @staticmethod
    def admission(error: AdmissionError) -> Self:
        return Self(arm=Variant[MemoryError, AdmissionError](error.copy()))

    def visit[
        B: Movable,
        OnMemory: def(MemoryError) -> B,
        OnAdmission: def(AdmissionError) -> B,
    ](self, on_memory: OnMemory, on_admission: OnAdmission) -> B:
        if self._arm.isa[MemoryError]():
            return on_memory(self._arm[MemoryError])
        return on_admission(self._arm[AdmissionError])

    def to_memory_error(self) -> MemoryError:
        """Legacy mapping preserves physical facts and maps logical capacity."""
        if self._arm.isa[MemoryError]():
            return self._arm[MemoryError].copy()
        match self._arm[AdmissionError].code:
            case 1:
                return MemoryError(MemoryError.Closed)
            case 2:
                return MemoryError(MemoryError.NoSlot)
            case 3:
                return MemoryError(MemoryError.ArithmeticOverflow)
            case _:
                return MemoryError(MemoryError.InvalidLayout)

    def write_to(self, mut writer: Some[Writer]):
        if self._arm.isa[MemoryError]():
            writer.write(
                "PreparedAdmissionError(memory=", self._arm[MemoryError], ")"
            )
        else:
            writer.write(
                "PreparedAdmissionError(admission=",
                self._arm[AdmissionError],
                ")",
            )
