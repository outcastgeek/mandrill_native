"""Prepared operation registry with source identity/version conflict semantics."""
from std.collections import Array
from effect.memory.storage import PreparedMemory, SlotLease, MemoryError
from effect.core.outcome import Outcome
from .definition import (
    OperationId,
    RpcVersion,
    RpcOperationKind,
    RpcOperationSpec,
)


@fieldwise_init
struct RpcRegistryError(Movable):
    comptime DuplicateOperation = 1
    comptime OperationKindConflict = 2
    var kind: Int
    var id: OperationId
    var version: RpcVersion


@fieldwise_init
struct _RegistryState[capacity: Int](Movable):
    var entries: Array[Optional[RpcOperationSpec], Self.capacity]
    var count: Int


@fieldwise_init
struct RpcRegistry[capacity: Int](Movable, Sized):
    """Unique prepared authority; a clone reserves its own independent table."""

    var _state: SlotLease[_RegistryState[Self.capacity]]

    @staticmethod
    def prepare(memory: PreparedMemory) raises MemoryError -> Self:
        var slot = memory.reserve[_RegistryState[Self.capacity]]()
        var entries = Array[Optional[RpcOperationSpec], Self.capacity]()
        return Self(
            slot^.initialize(_RegistryState[Self.capacity](entries^, 0))
        )

    def __len__(self) -> Int:
        return self._state.value().count

    def kind(
        self, id: OperationId, version: RpcVersion
    ) -> Optional[RpcOperationKind]:
        for index in range(self._state.value().count):
            ref spec = self._state.value().entries[index].value()
            if spec.id == id and spec.version == version:
                return spec.kind
        return None

    def register(
        mut self, spec: RpcOperationSpec
    ) raises MemoryError -> Outcome[NoneType, RpcRegistryError]:
        ref state = self._state.value()
        var insertion = state.count
        for index in range(state.count):
            ref existing = state.entries[index].value()
            if existing.id == spec.id and existing.version == spec.version:
                return Outcome[NoneType, RpcRegistryError].failure(
                    RpcRegistryError(
                        RpcRegistryError.DuplicateOperation if existing.kind
                        == spec.kind else RpcRegistryError.OperationKindConflict,
                        spec.id.try_clone(),
                        spec.version,
                    )
                )
            if insertion == state.count and (
                spec.id < existing.id
                or (spec.id == existing.id and spec.version < existing.version)
            ):
                insertion = index
        if state.count == Self.capacity:
            raise MemoryError(MemoryError.NoSlot, 1, 0)
        # Retention can refuse. Complete it before shifting any live entry.
        var admitted = spec.try_clone()
        var destination = state.count
        while destination > insertion:
            state.entries[destination] = state.entries[destination - 1].take()
            destination -= 1
        state.entries[insertion] = admitted^
        state.count += 1
        return Outcome[NoneType, RpcRegistryError].success(None)

    def spec_at(
        self, index: Int
    ) raises MemoryError -> Optional[RpcOperationSpec]:
        """Inspect sorted identities with explicit checked owner retention."""
        if index < 0 or index >= self._state.value().count:
            return None
        return self._state.value().entries[index].value().try_clone()

    def try_clone(self, memory: PreparedMemory) raises MemoryError -> Self:
        var copied = Self.prepare(memory)
        for index in range(self._state.value().count):
            copied._state.value().entries[index] = (
                self._state.value().entries[index].value().try_clone()
            )
            copied._state.value().count += 1
        return copied^
