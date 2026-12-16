"""Caller-owned streaming execution authority and explicit protocol grouping."""
from ...core.computation import EffectConstruction, HasMemory
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...memory.storage import SharedSlot, MemoryError
from ...scope.execution import PreparedScopedExecution
from ..streaming.types import RpcStreamSession
from ..streaming.server import RpcStreamServerError
from ..wire import RpcEnvelopePolicy


@fieldwise_init
struct RpcServiceMiddlewareStreamOptions[
    L: HasMemory & Deinitable,
    H: Movable & Deinitable,
    Session: RpcStreamSession,
](Movable, UnsafeAuditedCapture):
    """Own the actual handler authority and accepted session until serving ends.
    """

    comptime Error = RpcStreamServerError[Self.H, Self.Session.Error]
    var storage: EffectConstruction[Self.Error, Self.L]
    var execution: PreparedScopedExecution[Self.Error]
    var policy: RpcEnvelopePolicy
    var accepted: SharedSlot[Self.Session]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.H]()
        require_owned_capture[Self.Session]()

    @staticmethod
    def new(
        storage: EffectConstruction[Self.Error, Self.L],
        execution: PreparedScopedExecution[Self.Error],
        policy: RpcEnvelopePolicy,
        accepted: SharedSlot[Self.Session],
    ) raises MemoryError -> Self:
        return Self(
            storage.try_clone(),
            execution.try_clone(),
            policy.copy(),
            accepted.try_clone(),
        )

    def try_clone(self) raises MemoryError -> Self:
        return Self.new(
            self.storage, self.execution, self.policy, self.accepted
        )

    def into_parts(
        deinit self,
    ) -> Tuple[
        EffectConstruction[Self.Error, Self.L],
        PreparedScopedExecution[Self.Error],
        RpcEnvelopePolicy,
        SharedSlot[Self.Session],
    ]:
        return self.storage^, self.execution^, self.policy^, self.accepted^


@fieldwise_init
struct RpcProtocolGroup[
    Unary: Movable & Deinitable, Streaming: Movable & Deinitable
](Movable, UnsafeAuditedCapture):
    """Group the existing protocols without changing their provider/type roles.
    """

    var unary: Self.Unary
    var streaming: Self.Streaming

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Unary]()
        require_owned_capture[Self.Streaming]()

    @staticmethod
    def new(var unary: Self.Unary, var streaming: Self.Streaming) -> Self:
        return Self(unary^, streaming^)

    def into_parts(deinit self) -> Tuple[Self.Unary, Self.Streaming]:
        return self.unary^, self.streaming^
