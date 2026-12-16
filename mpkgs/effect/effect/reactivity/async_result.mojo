"""Observable refresh state retaining complete typed terminal exits."""
from std.utils import Variant
from ..core.computation import Exit
from ..core.outcome import _Success
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..cache.shared import SharedValue
from ..cache.prepared_outcome import OutcomeStorage
from ..cache.observation import clone_observed
from ..memory.cleanup import PreparedCleanupReservation
from ..memory.storage import PreparedMemory, MemoryError


@fieldwise_init
struct _Initial(ImplicitlyCopyable):
    pass


@fieldwise_init
struct _RunningPhase(ImplicitlyCopyable):
    pass


@fieldwise_init
struct _SettledPhase(ImplicitlyCopyable):
    pass


@fieldwise_init
struct AsyncResultPhase(Equatable, ImplicitlyCopyable):
    var _arm: Variant[_Initial, _RunningPhase, _SettledPhase]
    comptime Initial = Self(
        Variant[_Initial, _RunningPhase, _SettledPhase](_Initial())
    )
    comptime Running = Self(
        Variant[_Initial, _RunningPhase, _SettledPhase](_RunningPhase())
    )
    comptime Settled = Self(
        Variant[_Initial, _RunningPhase, _SettledPhase](_SettledPhase())
    )

    def __eq__(self, other: Self) -> Bool:
        return (
            (self._arm.isa[_Initial]() and other._arm.isa[_Initial]())
            or (
                self._arm.isa[_RunningPhase]()
                and other._arm.isa[_RunningPhase]()
            )
            or (
                self._arm.isa[_SettledPhase]()
                and other._arm.isa[_SettledPhase]()
            )
        )


@fieldwise_init
struct _Running(Movable):
    var generation: UInt64
    var refreshing: Bool


@fieldwise_init
struct _Settled[A: Movable & Deinitable, E: Movable & Deinitable](Movable):
    var generation: UInt64
    var outcome: Exit[SharedValue[Self.A], SharedValue[Self.E]]
    var controls: PreparedMemory

    def take_outcome(
        deinit self,
    ) -> Exit[SharedValue[Self.A], SharedValue[Self.E]]:
        var result = self.outcome^
        _ = self.controls^
        return result^


struct AsyncResult[A: Movable & Deinitable, E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    comptime Settled = _Settled[Self.A, Self.E]
    var _arm: Variant[_Initial, _Running, Self.Settled]
    var _previous: Optional[SharedValue[Self.A]]

    def __init__(
        out self,
        *,
        var unsafe_arm: Variant[_Initial, _Running, Self.Settled],
        var unsafe_previous: Optional[SharedValue[Self.A]],
    ):
        """Unsafe: generations are nonzero; Initial has no previous value."""
        self._arm = unsafe_arm^
        self._previous = unsafe_previous^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()
        require_owned_capture[PreparedMemory]()

    @staticmethod
    def initial() -> Self:
        return Self(
            unsafe_arm=Variant[_Initial, _Running, Self.Settled](_Initial()),
            unsafe_previous=None,
        )

    @staticmethod
    def running(
        generation: UInt64,
        var previous_success: Optional[SharedValue[Self.A]],
        refreshing: Bool,
    ) raises MemoryError -> Self:
        if generation == 0:
            raise MemoryError(MemoryError.InvalidLayout)
        return Self(
            unsafe_arm=Variant[_Initial, _Running, Self.Settled](
                _Running(generation, refreshing)
            ),
            unsafe_previous=previous_success^,
        )

    @staticmethod
    def settled(
        generation: UInt64,
        var outcome: Exit[SharedValue[Self.A], SharedValue[Self.E]],
        var previous_success: Optional[SharedValue[Self.A]],
        controls: PreparedMemory,
    ) raises MemoryError -> Self:
        if generation == 0:
            raise MemoryError(MemoryError.InvalidLayout)
        var retained = controls.try_clone()
        return Self(
            unsafe_arm=Variant[_Initial, _Running, Self.Settled](
                Self.Settled(generation, outcome^, retained^)
            ),
            unsafe_previous=previous_success^,
        )

    @staticmethod
    def settle(
        generation: UInt64,
        var outcome: Exit[Self.A, Self.E],
        var previous_success: Optional[SharedValue[Self.A]],
        memory: PreparedMemory,
    ) raises MemoryError -> Self:
        if generation == 0:
            raise MemoryError(MemoryError.InvalidLayout)
        var retained = memory.try_clone()
        var publication = OutcomeStorage[Self.A, Self.E].reserve_ordinary(
            memory
        )
        var shared = publication^.publish(outcome^)
        return Self(
            unsafe_arm=Variant[_Initial, _Running, Self.Settled](
                Self.Settled(generation, shared^, retained^)
            ),
            unsafe_previous=previous_success^,
        )

    def try_clone(self) raises MemoryError -> Self:
        if self._arm.isa[_Initial]():
            return Self.initial()
        var previous: Optional[SharedValue[Self.A]] = None
        if self._arm.isa[_Running]():
            if self._previous:
                previous = self._previous.value().try_clone()
            return Self.running(
                self._arm[_Running].generation,
                previous^,
                self._arm[_Running].refreshing,
            )
        var cleanup: Optional[
            PreparedCleanupReservation[SharedValue[Self.E]]
        ] = None
        var shared = clone_observed(
            self._arm[Self.Settled].outcome,
            False,
            cleanup,
            self._arm[Self.Settled].controls,
        )
        if self._previous:
            previous = self._previous.value().try_clone()
        return Self.settled(
            self._arm[Self.Settled].generation,
            shared^,
            previous^,
            self._arm[Self.Settled].controls,
        )

    def _take_parts(
        deinit self,
    ) -> Tuple[
        Variant[_Initial, _Running, Self.Settled], Optional[SharedValue[Self.A]]
    ]:
        return self._arm^, self._previous^

    def into_outcome(
        deinit self,
    ) -> Optional[Exit[SharedValue[Self.A], SharedValue[Self.E]]]:
        var arm, previous = self^._take_parts()
        _ = previous^
        if arm.isa[Self.Settled]():
            var settled = arm^.unwrap[Self.Settled]()
            return settled^.take_outcome()
        return None

    def phase(self) -> AsyncResultPhase:
        if self._arm.isa[_Initial]():
            return AsyncResultPhase.Initial
        if self._arm.isa[_Running]():
            return AsyncResultPhase.Running
        return AsyncResultPhase.Settled

    def generation(self) -> Optional[UInt64]:
        if self._arm.isa[_Initial]():
            return None
        if self._arm.isa[_Running]():
            return self._arm[_Running].generation
        return self._arm[Self.Settled].generation

    def previous_success(ref self) -> ref[self] Optional[SharedValue[Self.A]]:
        return self._previous

    # Each pointer addresses an actual live immutable field of this owner.
    # Re-anchor compiler-named nested Variant origins to that same parent;
    # no application value or storage lifetime is manufactured or extended.
    def current_success(
        ref self,
    ) -> Optional[Pointer[SharedValue[Self.A], origin_of(self)]]:
        if self._arm.isa[Self.Settled]():
            if self._arm[Self.Settled].outcome.is_success():
                var field = Pointer(
                    to=self._arm[Self.Settled]
                    .outcome._arm[_Success[SharedValue[Self.A]]]
                    .value
                )
                return Pointer[SharedValue[Self.A], origin_of(self)](
                    unsafe_from_address=Int(field)
                )
        if self._previous:
            var field = Pointer(to=self._previous.value())
            return Pointer[SharedValue[Self.A], origin_of(self)](
                unsafe_from_address=Int(field)
            )
        return None

    def refreshing(self) -> Bool:
        return self._arm.isa[_Running]() and self._arm[_Running].refreshing

    def outcome(
        ref self,
    ) -> Optional[
        Pointer[Exit[SharedValue[Self.A], SharedValue[Self.E]], origin_of(self)]
    ]:
        if self._arm.isa[Self.Settled]():
            var field = Pointer(to=self._arm[Self.Settled].outcome)
            return Pointer[
                Exit[SharedValue[Self.A], SharedValue[Self.E]], origin_of(self)
            ](unsafe_from_address=Int(field))
        return None
