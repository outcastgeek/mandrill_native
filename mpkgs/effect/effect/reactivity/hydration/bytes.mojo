"""Scoped typed byte borrows and affine transfer of actual prepared backing."""
from std.utils import Variant
from ...encoding.bytes import SharedPreparedBytes
from ...schema.owned_writer import PreparedJsonOutput


trait HydrationBytesInspector(Deinitable, Movable):
    comptime Result: Movable & Deinitable
    comptime Error: Movable & Deinitable

    def inspect[
        origin: ImmOrigin
    ](
        self, bytes: Span[mut=False, UInt8, origin]
    ) raises Self.Error -> Self.Result:
        ...


trait HydrationByteInput(Deinitable, Movable):
    def with_bytes[
        I: HydrationBytesInspector
    ](self, inspect: I) raises I.Error -> I.Result:
        ...


struct PreparedHydrationBytes(HydrationByteInput):
    var _arm: Variant[SharedPreparedBytes, PreparedJsonOutput]

    def __init__(
        out self, var arm: Variant[SharedPreparedBytes, PreparedJsonOutput]
    ):
        self._arm = arm^

    @staticmethod
    def buffer(var bytes: SharedPreparedBytes) -> Self:
        return Self(bytes^)

    @staticmethod
    def json(var bytes: PreparedJsonOutput) -> Self:
        return Self(bytes^)

    def with_bytes[
        I: HydrationBytesInspector
    ](self, inspect: I) raises I.Error -> I.Result:
        if self._arm.isa[SharedPreparedBytes]():
            return inspect.inspect(self._arm[SharedPreparedBytes].as_span())
        return inspect.inspect(self._arm[PreparedJsonOutput].as_bytes())

    def into_parts(
        deinit self,
    ) -> Variant[SharedPreparedBytes, PreparedJsonOutput]:
        return self._arm^
