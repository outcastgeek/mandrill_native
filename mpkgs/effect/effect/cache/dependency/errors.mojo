"""Four exclusive dependency-cache failure arms with their original payloads."""
from std.utils import Variant
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...memory.storage import MemoryError


@fieldwise_init
struct _Load[E: Movable & Deinitable](Movable):
    var error: Self.E

    def take(deinit self) -> Self.E:
        return self.error^


@fieldwise_init
struct _DependencyCapacity(ImplicitlyCopyable, Movable):
    var maximum: Int
    var observed: Int


@fieldwise_init
struct _ActiveCapacity(ImplicitlyCopyable, Movable):
    var maximum: Int


struct DependencyCacheError[E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture, Writable
):
    comptime Load = 0
    comptime DependencyCapacity = 1
    comptime ActiveCapacity = 2
    comptime Memory = 3
    var _arm: Variant[
        _Load[Self.E], _DependencyCapacity, _ActiveCapacity, MemoryError
    ]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()

    def __init__(
        out self,
        var arm: Variant[
            _Load[Self.E], _DependencyCapacity, _ActiveCapacity, MemoryError
        ],
    ):
        self._arm = arm^

    @staticmethod
    def load(var error: Self.E) -> Self:
        return Self(
            Variant[
                _Load[Self.E], _DependencyCapacity, _ActiveCapacity, MemoryError
            ](_Load[Self.E](error^))
        )

    @staticmethod
    def dependency_capacity(maximum: Int, observed: Int) -> Self:
        return Self(
            Variant[
                _Load[Self.E], _DependencyCapacity, _ActiveCapacity, MemoryError
            ](_DependencyCapacity(maximum, observed))
        )

    @staticmethod
    def active_capacity(maximum: Int) -> Self:
        return Self(
            Variant[
                _Load[Self.E], _DependencyCapacity, _ActiveCapacity, MemoryError
            ](_ActiveCapacity(maximum))
        )

    @staticmethod
    def memory(var error: MemoryError) -> Self:
        return Self(
            Variant[
                _Load[Self.E], _DependencyCapacity, _ActiveCapacity, MemoryError
            ](error^)
        )

    def kind(self) -> Int:
        if self._arm.isa[_Load[Self.E]]():
            return Self.Load
        if self._arm.isa[_DependencyCapacity]():
            return Self.DependencyCapacity
        if self._arm.isa[_ActiveCapacity]():
            return Self.ActiveCapacity
        return Self.Memory

    def maximum(self) -> Int:
        if self._arm.isa[_DependencyCapacity]():
            return self._arm[_DependencyCapacity].maximum
        if self._arm.isa[_ActiveCapacity]():
            return self._arm[_ActiveCapacity].maximum
        return 0

    def observed(self) -> Int:
        if self._arm.isa[_DependencyCapacity]():
            return self._arm[_DependencyCapacity].observed
        return 0

    def with_load[
        B: Movable, F: def(Self.E) -> B
    ](self, inspect: F) -> Optional[B]:
        if self._arm.isa[_Load[Self.E]]():
            return inspect(self._arm[_Load[Self.E]].error)
        return None

    def memory_error(self) -> Optional[MemoryError]:
        if self._arm.isa[MemoryError]():
            return self._arm[MemoryError].copy()
        return None

    def into_load(deinit self) raises Self -> Self.E:
        if self._arm.isa[_Load[Self.E]]():
            var loaded = self._arm^.unwrap[_Load[Self.E]]()
            return loaded^.take()
        raise self^

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "DependencyCacheError(",
            self.kind(),
            ", maximum=",
            self.maximum(),
            ", observed=",
            self.observed(),
            ")",
        )
