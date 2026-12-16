"""Closed registry failures preserve identity, cycle and publication custody."""
from std.utils import Variant
from .identity import AtomId
from ..ordinary_invalidation import InvalidationError
from ...memory.storage import MemoryError
from ...core.capture import UnsafeAuditedCapture


@fieldwise_init
struct _Duplicate(Movable):
    var id: AtomId


@fieldwise_init
struct _Missing(Movable):
    var id: AtomId


@fieldwise_init
struct _NotDerived(Movable):
    var id: AtomId


@fieldwise_init
struct _StaleOwner(Movable):
    var id: AtomId


@fieldwise_init
struct _GenerationExhausted(Movable):
    var id: AtomId


@fieldwise_init
struct _Cycle(Movable):
    var atom: AtomId
    var through: AtomId


@fieldwise_init
struct _Invalidation(Movable):
    var reason: InvalidationError


@fieldwise_init
struct _Removal(Movable):
    var reason: InvalidationError


@fieldwise_init
struct _Disposed(ImplicitlyCopyable):
    pass


comptime _Arm = Variant[
    MemoryError,
    _Invalidation,
    _Removal,
    _Duplicate,
    _Missing,
    _NotDerived,
    _StaleOwner,
    _GenerationExhausted,
    _Cycle,
    _Disposed,
]


struct AtomRegistryError(Movable, UnsafeAuditedCapture, Writable):
    comptime Memory = 1
    comptime Invalidation = 2
    comptime RemovalCommittedWithoutInvalidation = 3
    comptime Duplicate = 4
    comptime Missing = 5
    comptime NotDerived = 6
    comptime StaleOwner = 7
    comptime GenerationExhausted = 8
    comptime DependencyCycle = 9
    comptime Disposed = 10

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass  # Closed owned identity and publication metadata.

    var _arm: _Arm

    def __init__(out self, *, var arm: _Arm):
        self._arm = arm^

    @staticmethod
    def from_memory(error: MemoryError) -> Self:
        return Self(arm=_Arm(error.copy()))

    @staticmethod
    def from_invalidation(var error: InvalidationError) -> Self:
        return Self(arm=_Arm(_Invalidation(error^)))

    @staticmethod
    def removal_committed(var error: InvalidationError) -> Self:
        return Self(arm=_Arm(_Removal(error^)))

    @staticmethod
    def disposed() -> Self:
        return Self(arm=_Arm(_Disposed()))

    @staticmethod
    def duplicate(id: AtomId) -> Self:
        try:
            return Self(arm=_Arm(_Duplicate(id.try_clone())))
        except error:
            return Self.from_memory(error)

    @staticmethod
    def missing(id: AtomId) -> Self:
        try:
            return Self(arm=_Arm(_Missing(id.try_clone())))
        except error:
            return Self.from_memory(error)

    @staticmethod
    def not_derived(id: AtomId) -> Self:
        try:
            return Self(arm=_Arm(_NotDerived(id.try_clone())))
        except error:
            return Self.from_memory(error)

    @staticmethod
    def stale_owner(id: AtomId) -> Self:
        try:
            return Self(arm=_Arm(_StaleOwner(id.try_clone())))
        except error:
            return Self.from_memory(error)

    @staticmethod
    def generation_exhausted(id: AtomId) -> Self:
        try:
            return Self(arm=_Arm(_GenerationExhausted(id.try_clone())))
        except error:
            return Self.from_memory(error)

    @staticmethod
    def dependency_cycle(atom: AtomId, through: AtomId) -> Self:
        try:
            return Self(arm=_Arm(_Cycle(atom.try_clone(), through.try_clone())))
        except error:
            return Self.from_memory(error)

    def kind(self) -> Int:
        if self._arm.isa[MemoryError]():
            return Self.Memory
        if self._arm.isa[_Invalidation]():
            return Self.Invalidation
        if self._arm.isa[_Removal]():
            return Self.RemovalCommittedWithoutInvalidation
        if self._arm.isa[_Duplicate]():
            return Self.Duplicate
        if self._arm.isa[_Missing]():
            return Self.Missing
        if self._arm.isa[_NotDerived]():
            return Self.NotDerived
        if self._arm.isa[_StaleOwner]():
            return Self.StaleOwner
        if self._arm.isa[_GenerationExhausted]():
            return Self.GenerationExhausted
        if self._arm.isa[_Cycle]():
            return Self.DependencyCycle
        return Self.Disposed

    def memory_error(self) -> Optional[MemoryError]:
        if self._arm.isa[MemoryError]():
            return self._arm[MemoryError].copy()
        return None

    def atom_id(self) -> Optional[Pointer[AtomId, origin_of(self)]]:
        if self._arm.isa[_Duplicate]():
            return Pointer[AtomId, origin_of(self)](
                unsafe_from_address=Int(Pointer(to=self._arm[_Duplicate].id))
            )
        if self._arm.isa[_Missing]():
            return Pointer[AtomId, origin_of(self)](
                unsafe_from_address=Int(Pointer(to=self._arm[_Missing].id))
            )
        if self._arm.isa[_NotDerived]():
            return Pointer[AtomId, origin_of(self)](
                unsafe_from_address=Int(Pointer(to=self._arm[_NotDerived].id))
            )
        if self._arm.isa[_StaleOwner]():
            return Pointer[AtomId, origin_of(self)](
                unsafe_from_address=Int(Pointer(to=self._arm[_StaleOwner].id))
            )
        if self._arm.isa[_GenerationExhausted]():
            return Pointer[AtomId, origin_of(self)](
                unsafe_from_address=Int(
                    Pointer(to=self._arm[_GenerationExhausted].id)
                )
            )
        return None

    def cycle_ids(
        self,
    ) -> Optional[
        Tuple[
            Pointer[AtomId, origin_of(self)], Pointer[AtomId, origin_of(self)]
        ]
    ]:
        if not self._arm.isa[_Cycle]():
            return None
        return (
            Pointer[AtomId, origin_of(self)](
                unsafe_from_address=Int(Pointer(to=self._arm[_Cycle].atom))
            ),
            Pointer[AtomId, origin_of(self)](
                unsafe_from_address=Int(Pointer(to=self._arm[_Cycle].through))
            ),
        )

    def write_to(self, mut writer: Some[Writer]):
        writer.write("AtomRegistryError(", self.kind(), ")")
