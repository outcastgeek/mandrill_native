"""Handle-local TTL refresh through the actual atom, R clock and FIFO gate."""
from std.utils import Variant
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from ..atom.runtime import Atom
from ..atom.errors import AtomError
from ..async_result import AsyncResult
from ...core.computation import Effect
from ...core.outcome import Outcome
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...concurrent.pub_sub import PayloadView
from ...concurrent.semaphore import (
    Semaphore,
    SemaphoreError,
    PositiveWeight,
    PreparedSemaphorePermit,
)
from ...scope.finalization import ensuring
from ...memory.storage import PreparedMemory, MemoryError, SharedSlot
from ...time.duration import HasWallClock, UtcMillis
from ...time.schedule import Duration


@fieldwise_init
struct _AtomFailure[E: Movable & Deinitable](Movable):
    var error: AtomError[Self.E]


@fieldwise_init
struct _ClockFailure[C: Movable & Deinitable](Movable):
    var error: Self.C


@fieldwise_init
struct _AdmissionFailure(Movable):
    var error: SemaphoreError


struct AtomCacheError[E: Movable & Deinitable, C: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    comptime Atom = 1
    comptime Clock = 2
    comptime Admission = 3
    var _arm: Variant[
        _AtomFailure[Self.E], _ClockFailure[Self.C], _AdmissionFailure
    ]

    def __init__(
        out self,
        var arm: Variant[
            _AtomFailure[Self.E], _ClockFailure[Self.C], _AdmissionFailure
        ],
    ):
        self._arm = arm^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[AtomError[Self.E]]()
        require_owned_capture[Self.C]()

    @staticmethod
    def atom(var error: AtomError[Self.E]) -> Self:
        return Self(_AtomFailure[Self.E](error^))

    @staticmethod
    def clock(var error: Self.C) -> Self:
        return Self(_ClockFailure[Self.C](error^))

    @staticmethod
    def admission(error: SemaphoreError) -> Self:
        return Self(_AdmissionFailure(error.copy()))

    def kind(self) -> Int:
        if self._arm.isa[_AtomFailure[Self.E]]():
            return Self.Atom
        if self._arm.isa[_ClockFailure[Self.C]]():
            return Self.Clock
        return Self.Admission

    def atom_error(ref self) -> ref[self] AtomError[Self.E]:
        ref error = self._arm[_AtomFailure[Self.E]].error
        return Pointer[AtomError[Self.E], origin_of(self)](
            unsafe_from_address=Int(Pointer(to=error))
        )[]

    def clock_error(ref self) -> ref[self] Self.C:
        ref error = self._arm[_ClockFailure[Self.C]].error
        return Pointer[Self.C, origin_of(self)](
            unsafe_from_address=Int(Pointer(to=error))
        )[]

    def admission_error(ref self) -> ref[self] SemaphoreError:
        ref error = self._arm[_AdmissionFailure].error
        return Pointer[SemaphoreError, origin_of(self)](
            unsafe_from_address=Int(Pointer(to=error))
        )[]


struct _Timestamp(Movable):
    var gate: BlockingSpinLock
    var success: Optional[Tuple[UInt64, UtcMillis]]

    def __init__(out self):
        self.gate = BlockingSpinLock()
        self.success = None


struct _Permit(Movable):
    var gate: BlockingSpinLock
    var permit: Optional[PreparedSemaphorePermit]

    def __init__(out self, var permit: PreparedSemaphorePermit):
        self.gate = BlockingSpinLock()
        self.permit = permit^


@fieldwise_init
struct AtomCache[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasWallClock
](Movable, UnsafeAuditedCapture):
    var _atom: Atom[Self.A, Self.E, Self.R]
    var _ttl: Duration
    var _successful_at: SharedSlot[_Timestamp]
    var _refresh_gate: Semaphore

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Atom[Self.A, Self.E, Self.R]]()
        require_owned_capture[Semaphore]()

    @staticmethod
    def new(
        var atom: Atom[Self.A, Self.E, Self.R],
        ttl: Duration,
        memory: PreparedMemory,
    ) raises AtomCacheError[Self.E, Self.R.WallClockType.Failure] -> Self:
        var state: SharedSlot[_Timestamp]
        try:
            state = (
                memory.reserve[_Timestamp]().initialize(_Timestamp()).share()
            )
        except error:
            raise _memory[Self.E, Self.R.WallClockType.Failure](error)
        var gate: Semaphore
        try:
            gate = Semaphore.full(memory, PositiveWeight(1))
        except error:
            raise AtomCacheError[
                Self.E, Self.R.WallClockType.Failure
            ].admission(error)
        return Self(atom^, ttl, state^, gate^)

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self._atom.try_clone(),
            self._ttl,
            self._successful_at.try_clone(),
            self._refresh_gate.try_clone(),
        )

    def atom(ref self) -> ref[self] Atom[Self.A, Self.E, Self.R]:
        return self._atom

    def refresh(
        self, force: Bool, mut construction: PreparedMemory
    ) -> Effect[
        Bool, AtomCacheError[Self.E, Self.R.WallClockType.Failure], Self.R
    ]:
        comptime Error = AtomCacheError[Self.E, Self.R.WallClockType.Failure]
        var weight: PositiveWeight
        try:
            weight = PositiveWeight(1)
        except error:
            return Effect[Bool, Error, Self.R].fail_once[
                _memory[Self.E, Self.R.WallClockType.Failure]
            ](Error.admission(error), construction)
        try:
            var capture = _Refresh[Self.A, Self.E, Self.R](
                self.try_clone(), force
            )
            var acquire = self._refresh_gate.acquire[Self.R](
                weight, construction
            )
            var mapped = acquire^.map_error[
                Error,
                _admission[Self.E, Self.R.WallClockType.Failure],
                _memory[Self.E, Self.R.WallClockType.Failure],
            ](construction)
            return mapped^.bind_with[
                type_of(capture),
                Bool,
                _acquired[Self.A, Self.E, Self.R],
                _memory[Self.E, Self.R.WallClockType.Failure],
            ](capture^, construction)
        except error:
            return Effect[Bool, Error, Self.R].refused(
                error^, _memory[Self.E, Self.R.WallClockType.Failure]
            )


def _memory[
    E: Movable & Deinitable, C: Movable & Deinitable
](error: MemoryError) -> AtomCacheError[E, C]:
    return AtomCacheError[E, C].atom(AtomError[E].memory(error))


def _admission[
    E: Movable & Deinitable, C: Movable & Deinitable
](var error: SemaphoreError) -> AtomCacheError[E, C]:
    return AtomCacheError[E, C].admission(error)


def _atom_error[
    E: Movable & Deinitable, C: Movable & Deinitable
](var error: AtomError[E]) -> AtomCacheError[E, C]:
    return AtomCacheError[E, C].atom(error^)


@fieldwise_init
struct _Refresh[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasWallClock
](Movable, UnsafeAuditedCapture):
    var cache: AtomCache[Self.A, Self.E, Self.R]
    var force: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[AtomCache[Self.A, Self.E, Self.R]]()


@fieldwise_init
struct _Timed[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasWallClock
](Movable, UnsafeAuditedCapture):
    var request: _Refresh[Self.A, Self.E, Self.R]
    var now: UtcMillis

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[_Refresh[Self.A, Self.E, Self.R]]()


@fieldwise_init
struct _Finished[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasWallClock
](Movable, UnsafeAuditedCapture):
    var cache: AtomCache[Self.A, Self.E, Self.R]
    var status: PayloadView[AsyncResult[Self.A, AtomError[Self.E]]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[AtomCache[Self.A, Self.E, Self.R]]()
        require_owned_capture[
            PayloadView[AsyncResult[Self.A, AtomError[Self.E]]]
        ]()


def _now[
    E: Movable & Deinitable, R: HasWallClock
](unused: NoneType, mut env: R) -> Outcome[
    UtcMillis, AtomCacheError[E, R.WallClockType.Failure]
]:
    var reading = env.wall_clock().now()
    try:
        return Outcome[
            UtcMillis, AtomCacheError[E, R.WallClockType.Failure]
        ].success(reading^.take())
    except error:
        return Outcome[
            UtcMillis, AtomCacheError[E, R.WallClockType.Failure]
        ].failure(AtomCacheError[E, R.WallClockType.Failure].clock(error^))


def _release[
    E: Movable & Deinitable, R: HasWallClock
](cell: SharedSlot[_Permit], mut env: R) -> Outcome[
    NoneType, AtomCacheError[E, R.WallClockType.Failure]
]:
    var state = cell._unsafe_mut_pointer()
    var permit: Optional[PreparedSemaphorePermit] = None
    with BlockingScopedLock(Pointer(to=state[].gate)):
        if state[].permit:
            permit = state[].permit.take()
    _ = permit^
    return Outcome[
        NoneType, AtomCacheError[E, R.WallClockType.Failure]
    ].success(None)


def _acquired[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasWallClock
](
    request: _Refresh[A, E, R], var permit: PreparedSemaphorePermit, mut env: R
) -> Effect[Bool, AtomCacheError[E, R.WallClockType.Failure], R]:
    comptime Error = AtomCacheError[E, R.WallClockType.Failure]
    try:
        var memory = env.memory().try_clone()
        var held = (
            memory.reserve[_Permit]().initialize(_Permit(permit^)).share()
        )
        var captured = _Refresh[A, E, R](
            request.cache.try_clone(), request.force
        )
        var clock = Effect[UtcMillis, Error, R].leaf[
            NoneType, _now[E, R], _memory[E, R.WallClockType.Failure]
        ](None, memory)
        var body = clock^.bind_with[
            type_of(captured),
            Bool,
            _read[A, E, R],
            _memory[E, R.WallClockType.Failure],
        ](captured^, memory)
        var cleanup = Effect[NoneType, Error, R].leaf[
            SharedSlot[_Permit],
            _release[E, R],
            _memory[E, R.WallClockType.Failure],
        ](held^, memory)
        return ensuring[Bool, Error, R, _memory[E, R.WallClockType.Failure]](
            body^, cleanup^, memory
        )
    except error:
        return Effect[Bool, Error, R].refused(
            error^, _memory[E, R.WallClockType.Failure]
        )


def _read[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasWallClock
](request: _Refresh[A, E, R], var now: UtcMillis, mut env: R) -> Effect[
    Bool, AtomCacheError[E, R.WallClockType.Failure], R
]:
    comptime Error = AtomCacheError[E, R.WallClockType.Failure]
    try:
        var memory = env.memory().try_clone()
        var capture = _Timed[A, E, R](
            _Refresh[A, E, R](request.cache.try_clone(), request.force), now
        )
        var status = request.cache._atom.read(memory)
        var mapped = status^.map_error[
            Error,
            _atom_error[E, R.WallClockType.Failure],
            _memory[E, R.WallClockType.Failure],
        ](memory)
        return mapped^.bind_with[
            type_of(capture),
            Bool,
            _checked[A, E, R],
            _memory[E, R.WallClockType.Failure],
        ](capture^, memory)
    except error:
        return Effect[Bool, Error, R].refused(
            error^, _memory[E, R.WallClockType.Failure]
        )


def _checked[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasWallClock
](
    timed: _Timed[A, E, R],
    var status: PayloadView[AsyncResult[A, AtomError[E]]],
    mut env: R,
) -> Effect[Bool, AtomCacheError[E, R.WallClockType.Failure], R]:
    comptime Error = AtomCacheError[E, R.WallClockType.Failure]
    try:
        var memory = env.memory().try_clone()
        var state = timed.request.cache._successful_at._unsafe_mut_pointer()
        var cached: Optional[Tuple[UInt64, UtcMillis]]
        with BlockingScopedLock(Pointer(to=state[].gate)):
            cached = state[].success.copy()
        var fresh = False
        if cached:
            var generation, at = cached.value()
            var current = status.value().generation()
            var outcome = status.value().outcome()
            if (
                current
                and current.value() == generation
                and outcome
                and outcome.value()[].is_success()
            ):
                try:
                    fresh = timed.now < at.checked_add(
                        timed.request.cache._ttl
                    ) and timed.request.cache._atom.registry().is_current(
                        timed.request.cache._atom.id(), generation
                    )
                except:
                    fresh = False
        if fresh and not timed.request.force:
            return Effect[Bool, Error, R].succeed_once[
                _memory[E, R.WallClockType.Failure]
            ](False, memory)
        var cache = timed.request.cache.try_clone()
        var refresh = cache._atom.refresh(memory)
        var mapped = refresh^.map_error[
            Error,
            _atom_error[E, R.WallClockType.Failure],
            _memory[E, R.WallClockType.Failure],
        ](memory)
        return mapped^.bind_with[
            type_of(cache),
            Bool,
            _refreshed[A, E, R],
            _memory[E, R.WallClockType.Failure],
        ](cache^, memory)
    except error:
        return Effect[Bool, Error, R].refused(
            error^, _memory[E, R.WallClockType.Failure]
        )


def _refreshed[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasWallClock
](cache: AtomCache[A, E, R], var ignored: NoneType, mut env: R) -> Effect[
    Bool, AtomCacheError[E, R.WallClockType.Failure], R
]:
    comptime Error = AtomCacheError[E, R.WallClockType.Failure]
    try:
        var memory = env.memory().try_clone()
        var retained = cache.try_clone()
        var status = cache._atom.read(memory)
        var mapped = status^.map_error[
            Error,
            _atom_error[E, R.WallClockType.Failure],
            _memory[E, R.WallClockType.Failure],
        ](memory)
        return mapped^.bind_with[
            type_of(retained),
            Bool,
            _settled[A, E, R],
            _memory[E, R.WallClockType.Failure],
        ](retained^, memory)
    except error:
        return Effect[Bool, Error, R].refused(
            error^, _memory[E, R.WallClockType.Failure]
        )


def _settled[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasWallClock
](
    cache: AtomCache[A, E, R],
    var status: PayloadView[AsyncResult[A, AtomError[E]]],
    mut env: R,
) -> Effect[Bool, AtomCacheError[E, R.WallClockType.Failure], R]:
    comptime Error = AtomCacheError[E, R.WallClockType.Failure]
    try:
        var memory = env.memory().try_clone()
        return Effect[Bool, Error, R].leaf[
            _Finished[A, E, R],
            _finish[A, E, R],
            _memory[E, R.WallClockType.Failure],
        ](_Finished[A, E, R](cache.try_clone(), status^), memory)
    except error:
        return Effect[Bool, Error, R].refused(
            error^, _memory[E, R.WallClockType.Failure]
        )


def _finish[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasWallClock
](finished: _Finished[A, E, R], mut env: R) -> Outcome[
    Bool, AtomCacheError[E, R.WallClockType.Failure]
]:
    comptime Result = Outcome[Bool, AtomCacheError[E, R.WallClockType.Failure]]
    var now = env.wall_clock().now()
    var at: UtcMillis
    try:
        at = now^.take()
    except error:
        return Result.failure(
            AtomCacheError[E, R.WallClockType.Failure].clock(error^)
        )
    var generation = finished.status.value().generation()
    var outcome = finished.status.value().outcome()
    if (
        generation
        and outcome
        and outcome.value()[].is_success()
        and finished.cache._atom.registry().is_current(
            finished.cache._atom.id(), generation.value()
        )
    ):
        var state = finished.cache._successful_at._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            state[].success = Tuple(generation.value(), at)
    return Result.success(True)
