"""Reusable typed consumers over a cold stream's scoped reader."""
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...core.computation import Effect, EffectConstruction, HasMemory
from ...core.outcome import FailureReason
from ...memory.storage import MemoryError, SharedErasedLease, SharedSlot
from ...scope.execution import PreparedScopedExecution
from ...scope.scoped import scoped_with_storage
from ...scope.shared import SharedScope
from ..cold import Stream, StreamReader


@fieldwise_init
struct _SinkRun[
    A: Movable & Deinitable,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
](Movable):
    var sink: Sink[Self.A, Self.B, Self.E, Self.R]
    var stream: Stream[Self.A, Self.E, Self.R]
    var storage: EffectConstruction[Self.E, Self.R]


def _consume_reader[
    A: Movable & Deinitable,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
](
    sink: Sink[A, B, E, R],
    var reader: StreamReader[A, E, R],
    mut env: R,
) -> Effect[B, E, R]:
    return sink._consume.value()(sink._owner.value(), reader^)


def _open_sink[
    A: Movable & Deinitable,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
](
    request: _SinkRun[A, B, E, R],
    scope: SharedScope[E],
    mut env: R,
) raises FailureReason[E] -> Effect[B, E, R]:
    try:
        var retained = request.sink.try_clone()
        var opened = request.stream.open(scope)
        return opened^.flat_map_with_storage[
            Sink[A, B, E, R], B, _consume_reader[A, B, E, R]
        ](request.storage, retained^)
    except error:
        return Effect[B, E, R].construction_refused(request.storage, error^)


struct Sink[
    A: Movable & Deinitable,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
](Movable, UnsafeAuditedCapture):
    """Own a reusable consumer capture; each run opens a fresh scoped stream.

    Construction admits the capture in the selected R storage. It invokes no
    consumer or stream factory. Refusal is retained until run returns its Effect.
    """

    var _owner: Optional[SharedErasedLease]
    var _consume: Optional[
        def(
            SharedErasedLease, var StreamReader[Self.A, Self.E, Self.R]
        ) thin -> Effect[Self.B, Self.E, Self.R]
    ]
    var _refusal: Optional[MemoryError]
    var _mapper: def(MemoryError) thin -> Self.E

    @staticmethod
    @inline(.always)
    def audit_capture():
        # new checks the exact C before pairing its owner with the typed shim.
        require_owned_capture[Self.A]()
        require_owned_capture[Self.B]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.R]()

    def __init__[
        C: Movable & Deinitable,
        consume: def(
            C, var StreamReader[Self.A, Self.E, Self.R]
        ) thin -> Effect[Self.B, Self.E, Self.R],
    ](
        out self,
        var owner: SharedSlot[C],
        mapper: def(MemoryError) thin -> Self.E,
    ):
        """Pair a checked typed capture with its exact consumer before erasure.
        """
        require_owned_capture[C]()
        Self.audit_capture()
        self._owner = owner^.erase()
        self._consume = Self._invoke[C, consume]
        self._refusal = None
        self._mapper = mapper

    def __init__(
        out self,
        var error: MemoryError,
        mapper: def(MemoryError) thin -> Self.E,
    ):
        self._owner = None
        self._consume = None
        self._refusal = error^
        self._mapper = mapper

    def __init__(out self, *, clone: Self) raises MemoryError:
        self._mapper = clone._mapper
        if case .some(ref error) = clone._refusal:
            self._owner = None
            self._consume = None
            self._refusal = error.copy()
        else:
            self._owner = clone._owner.value().try_clone()
            self._consume = clone._consume
            self._refusal = None

    @staticmethod
    def refused(
        var error: MemoryError, mapper: def(MemoryError) thin -> Self.E
    ) -> Self:
        return Self(error^, mapper)

    @staticmethod
    def _invoke[
        C: Movable & Deinitable,
        consume: def(
            C, var StreamReader[Self.A, Self.E, Self.R]
        ) thin -> Effect[Self.B, Self.E, Self.R],
    ](
        owner: SharedErasedLease,
        var reader: StreamReader[Self.A, Self.E, Self.R],
    ) -> Effect[Self.B, Self.E, Self.R]:
        return consume(owner._unsafe_data().unsafe_bitcast[C]()[], reader^)

    @staticmethod
    def new[
        C: Movable & Deinitable,
        consume: def(
            C, var StreamReader[Self.A, Self.E, Self.R]
        ) thin -> Effect[Self.B, Self.E, Self.R],
    ](var capture: C, construction: EffectConstruction[Self.E, Self.R]) -> Self:
        """Check and retain C before erasure; consume borrows C for each reader.
        """
        require_owned_capture[C]()
        Self.audit_capture()
        try:
            var owner = (
                construction.memory().reserve[C]().initialize(capture^).share()
            )
            return Self.__init__[C, consume](owner^, construction._on_memory)
        except error:
            return Self.refused(error^, construction._on_memory)

    @staticmethod
    def from_factory[
        C: Movable & Deinitable,
        consume: def(
            C, var StreamReader[Self.A, Self.E, Self.R]
        ) thin -> Effect[Self.B, Self.E, Self.R],
    ](var capture: C, construction: EffectConstruction[Self.E, Self.R]) -> Self:
        return Self.new[C, consume](capture^, construction)

    def try_clone(self) raises MemoryError -> Self:
        return Self(clone=self)

    def clone(self) -> Self:
        """Retain the same checked capture, or retain the exact clone refusal.
        """
        try:
            return self.try_clone()
        except error:
            return Self.refused(error^, self._mapper)

    def run(
        self,
        storage: EffectConstruction[Self.E, Self.R],
        execution: PreparedScopedExecution[Self.E],
        var stream: Stream[Self.A, Self.E, Self.R],
    ) -> Effect[Self.B, Self.E, Self.R]:
        """Return a cold scoped run, preserving the selected execution frames.

        Scope cleanup settles before publishing B or E. Each run borrows this
        reusable capture and consumes only its own stream reader.
        """
        comptime Result = Effect[Self.B, Self.E, Self.R]
        if case .some(ref error) = self._refusal:
            return Result.refused(error.copy(), self._mapper)
        try:
            var request = _SinkRun[Self.A, Self.B, Self.E, Self.R](
                self.try_clone(), stream^, storage.try_clone()
            )
            return scoped_with_storage[
                _SinkRun[Self.A, Self.B, Self.E, Self.R],
                Self.B,
                Self.E,
                Self.R,
                _open_sink[Self.A, Self.B, Self.E, Self.R],
            ](storage, request^, 0, execution.try_clone())
        except error:
            return Result.construction_refused(storage, error^)
