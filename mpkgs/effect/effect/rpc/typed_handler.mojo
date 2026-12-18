"""Typed local handlers invoke the real Effect without an encoded round trip."""
from .typed_operation import RpcOperation
from .definition import OperationId, RpcVersion
from .registry import RpcRegistry, RpcRegistryError
from ..core.computation import Effect
from ..core.outcome import Outcome
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..memory.storage import (
    PreparedMemory,
    MemoryError,
    SharedErasedLease,
    SlotLease,
)
from ..memory.buffer import PreparedValues
from ..core.computation import HasMemory


@fieldwise_init
struct RpcHandler[
    Q: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
](Movable, UnsafeAuditedCapture):
    var _operation: RpcOperation[Self.Q, Self.A, Self.E]
    var _owner: SharedErasedLease
    var _invoke: def(
        Pointer[UInt8, MutUnsafeUntrackedOrigin], var Self.Q
    ) thin -> Effect[Self.A, Self.E, Self.R]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[RpcOperation[Self.Q, Self.A, Self.E]]()
        # The thunk is paired only with its checked concrete F owner below.

    @staticmethod
    def new[
        F: def(var Self.Q) -> Effect[Self.A, Self.E, Self.R]
    ](
        var operation: RpcOperation[Self.Q, Self.A, Self.E],
        var invoke: F,
        controls: PreparedMemory,
    ) raises MemoryError -> Self:
        require_owned_capture[F]()
        return Self(
            operation^,
            controls.reserve[F]().initialize(invoke^).erase().share(),
            Self._call[F],
        )

    @staticmethod
    def _call[
        F: def(var Self.Q) -> Effect[Self.A, Self.E, Self.R]
    ](owner: Pointer[UInt8, MutUnsafeUntrackedOrigin], var request: Self.Q) -> Effect[
        Self.A, Self.E, Self.R
    ]:
        return owner.unsafe_bitcast[F]()[](request^)

    def operation(ref self) -> ref[self] RpcOperation[Self.Q, Self.A, Self.E]:
        return self._operation

    def call(self, var request: Self.Q) -> Effect[Self.A, Self.E, Self.R]:
        return self._invoke(self._owner._unsafe_data(), request^)

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self._operation.try_clone(), self._owner.try_clone(), self._invoke
        )


@fieldwise_init
struct RpcTypedRegistry[
    Q: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    capacity: Int,
](Movable):
    var _metadata: RpcRegistry[Self.capacity]
    var _handlers: PreparedValues[RpcHandler[Self.Q, Self.A, Self.E, Self.R]]

    @staticmethod
    def prepare(memory: PreparedMemory) raises MemoryError -> Self:
        return Self(
            RpcRegistry[Self.capacity].prepare(memory),
            PreparedValues[RpcHandler[Self.Q, Self.A, Self.E, Self.R]](
                memory, Self.capacity
            ),
        )

    def register(
        mut self, handler: RpcHandler[Self.Q, Self.A, Self.E, Self.R]
    ) raises MemoryError -> Outcome[NoneType, RpcRegistryError]:
        var admitted = handler.try_clone()
        var result = self._metadata.register(handler.operation().spec())
        if result.is_success():
            self._handlers.append(admitted^)
        return result^

    def handler(
        self, id: OperationId, version: RpcVersion
    ) raises MemoryError -> Optional[
        RpcHandler[Self.Q, Self.A, Self.E, Self.R]
    ]:
        for index in range(len(self._handlers)):
            ref handler = self._handlers._unsafe_at(index)
            if (
                handler.operation().spec().id == id
                and handler.operation().spec().version == version
            ):
                return handler.try_clone()
        return None
