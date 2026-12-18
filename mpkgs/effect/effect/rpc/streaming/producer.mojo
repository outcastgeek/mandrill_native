"""Owned RPC chunk/terminal production through the canonical Effect graph."""
from std.utils import Variant
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from ...core.computation import Effect, EffectConstruction, HasMemory, Exit
from ...core.outcome import FailureReason, Defect
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...memory.storage import (
    PreparedMemory,
    MemoryError,
    SharedSlot,
    SharedErasedLease,
)
from ...memory.buffer import PreparedValues


@fieldwise_init
struct _Chunk[C: Movable & Deinitable](Movable):
    var value: Self.C

    def take(deinit self) -> Self.C:
        return self.value^


@fieldwise_init
struct _Terminal[T: Movable & Deinitable](Movable):
    var value: Self.T

    def take(deinit self) -> Self.T:
        return self.value^


struct RpcProduced[C: Movable & Deinitable, T: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var _arm: Variant[_Chunk[Self.C], _Terminal[Self.T]]

    def __init__(out self, var arm: Variant[_Chunk[Self.C], _Terminal[Self.T]]):
        self._arm = arm^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.C]()
        require_owned_capture[Self.T]()

    @staticmethod
    def chunk(var value: Self.C) -> Self:
        return Self(_Chunk[Self.C](value^))

    @staticmethod
    def terminal(var value: Self.T) -> Self:
        return Self(_Terminal[Self.T](value^))

    def is_chunk(self) -> Bool:
        return self._arm.isa[_Chunk[Self.C]]()

    def is_terminal(self) -> Bool:
        return self._arm.isa[_Terminal[Self.T]]()

    def take_chunk(deinit self) -> Optional[Self.C]:
        if not self.is_chunk():
            return None
        var arm = self._arm^.unwrap[_Chunk[Self.C]]()
        return arm^.take()

    def take_terminal(deinit self) -> Optional[Self.T]:
        if not self.is_terminal():
            return None
        var arm = self._arm^.unwrap[_Terminal[Self.T]]()
        return arm^.take()


@fieldwise_init
struct RpcStreamProducer[
    C: Movable & Deinitable,
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
](Movable, UnsafeAuditedCapture):
    var _owner: SharedErasedLease
    var _pull: def(Pointer[UInt8, MutUnsafeUntrackedOrigin]) thin -> Effect[
        RpcProduced[Self.C, Self.T], Self.E, Self.R
    ]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.C]()
        require_owned_capture[Self.T]()
        require_owned_capture[Self.E]()
        # _pull is paired only with the checked concrete factory owner in new.

    @staticmethod
    def new[
        F: def() -> Effect[RpcProduced[Self.C, Self.T], Self.E, Self.R]
    ](var pull: F, controls: PreparedMemory) raises MemoryError -> Self:
        require_owned_capture[F]()
        return Self(
            controls.reserve[F]().initialize(pull^).erase().share(),
            Self._invoke[F],
        )

    @staticmethod
    def _invoke[
        F: def() -> Effect[RpcProduced[Self.C, Self.T], Self.E, Self.R]
    ](owner: Pointer[UInt8, MutUnsafeUntrackedOrigin]) -> Effect[
        RpcProduced[Self.C, Self.T], Self.E, Self.R
    ]:
        return owner.unsafe_bitcast[F]()[]()

    def pull(self) -> Effect[RpcProduced[Self.C, Self.T], Self.E, Self.R]:
        return self._pull(self._owner._unsafe_data())

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._owner.try_clone(), self._pull)

    @staticmethod
    def finite(
        var chunks: PreparedValues[Self.C],
        var terminal: Self.T,
        var exhausted: Defect,
        construction: EffectConstruction[Self.E, Self.R],
    ) raises MemoryError -> Self:
        var selected = construction.try_clone()
        var state = (
            construction.memory()
            .reserve[_Finite[Self.C, Self.T]]()
            .initialize(_Finite[Self.C, Self.T](chunks^, terminal^, exhausted^))
            .share()
        )
        return Self.new(
            _FiniteFactory[Self.C, Self.T, Self.E, Self.R](state^, selected^),
            construction.memory(),
        )


struct _Finite[C: Movable & Deinitable, T: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var gate: BlockingSpinLock
    var chunks: PreparedValues[Self.C]
    var terminal: Optional[Self.T]
    var exhausted: Defect

    def __init__(
        out self,
        var chunks: PreparedValues[Self.C],
        var terminal: Self.T,
        var exhausted: Defect,
    ):
        self.gate = BlockingSpinLock()
        self.chunks = chunks^
        self.terminal = terminal^
        self.exhausted = exhausted^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.C]()
        require_owned_capture[Self.T]()


@fieldwise_init
struct _FiniteFactory[
    C: Movable & Deinitable,
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
](Movable, UnsafeAuditedCapture, def() -> Effect[RpcProduced[C, T], E, R]):
    var state: SharedSlot[_Finite[Self.C, Self.T]]
    var construction: EffectConstruction[Self.E, Self.R]

    @staticmethod
    @inline(.always)
    def audit_capture():
        _Finite[Self.C, Self.T].audit_capture()

    def __call__(self) -> Effect[RpcProduced[Self.C, Self.T], Self.E, Self.R]:
        try:
            var capture = Self(
                self.state.try_clone(), self.construction.try_clone()
            )
            return Effect[
                RpcProduced[Self.C, Self.T], Self.E, Self.R
            ].leaf_reason_with_storage[Self, Self._next](
                self.construction, capture^
            )
        except error:
            return .construction_refused(self.construction, error^)

    @staticmethod
    def _next(
        capture: Self, mut env: Self.R
    ) -> Exit[RpcProduced[Self.C, Self.T], Self.E]:
        # A pull description is reusable; each execution removes one value.
        # Only the queued payloads and terminal are affine.
        var exhausted: Defect
        try:
            exhausted = capture.state.value().exhausted.try_clone()
        except error:
            return .failure(
                FailureReason[Self.E].expected(
                    capture.construction._on_memory(error)
                )
            )
        var pointer = capture.state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=pointer[].gate)):
            if case .some(var chunk) = pointer[].chunks.pop_front():
                return .success(RpcProduced[Self.C, Self.T].chunk(chunk^))
            if pointer[].terminal:
                return .success(
                    RpcProduced[Self.C, Self.T].terminal(
                        pointer[].terminal.take()
                    )
                )
        return .failure(FailureReason[Self.E].defected(exhausted^))
