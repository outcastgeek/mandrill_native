"""Logical singleton ownership with protected passivation or abandonment."""
from std.utils import Variant
from std.builtin.rebind import rebind_var, rebind
from .typed import ClusterAddress, ClusterOwner, ActivationLease
from .identity import ActivationId
from .types import ClusterOwner as RawOwner, ClusterAddress as RawAddress
from .activation_table import (
    HasClusterActivationStore,
    PassivationOutcome,
    ActivationOutcome as RawActivationOutcome,
)
from ..core.identity import _ErasedIdentity
from ..core.computation import Effect, EffectConstruction, HasMemory, Exit
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.outcome import Outcome, FailureReason, PrimaryOutcome, Defect
from ..core.defect import LibraryDefect
from ..memory.storage import PreparedMemory, MemoryError, SharedSlot
from ..runtime.poll import PendingOperation, RunContext
from ..scope.finalization import ensuring_with_storage
from ..time.duration import HasWallClock, UtcMillis


@fieldwise_init
struct _Failure[T: Movable & Deinitable, role: Int](Movable):
    var source: Self.T


@fieldwise_init
struct _Outstanding(ImplicitlyCopyable):
    var count: UInt


@fieldwise_init
struct SingletonError[
    B: Movable & Deinitable, S: Movable & Deinitable, C: Movable & Deinitable
](Movable, UnsafeAuditedCapture):
    comptime Arms = Variant[
        _Failure[Self.B, 0],
        _Failure[Self.S, 1],
        _Failure[Self.C, 2],
        _Failure[Self.S, 3],
        _Failure[Self.S, 4],
        _Outstanding,
    ]
    var _arm: Self.Arms

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.B]()
        require_owned_capture[Self.S]()
        require_owned_capture[Self.C]()

    @staticmethod
    def body(var source: Self.B) -> Self:
        return Self(_Failure[Self.B, 0](source^))

    @staticmethod
    def activation(var source: Self.S) -> Self:
        return Self(_Failure[Self.S, 1](source^))

    @staticmethod
    def clock(var source: Self.C) -> Self:
        return Self(_Failure[Self.C, 2](source^))

    @staticmethod
    def uncertain_passivation(var source: Self.S) -> Self:
        return Self(_Failure[Self.S, 3](source^))

    @staticmethod
    def uncertain_abandonment(var source: Self.S) -> Self:
        return Self(_Failure[Self.S, 4](source^))

    @staticmethod
    def outstanding_claims(count: UInt) -> Self:
        return Self(_Outstanding(count))

    def kind(self) -> Int:
        if self._arm.isa[_Failure[Self.B, 0]]():
            return 0
        if self._arm.isa[_Failure[Self.S, 1]]():
            return 1
        if self._arm.isa[_Failure[Self.C, 2]]():
            return 2
        if self._arm.isa[_Failure[Self.S, 3]]():
            return 3
        if self._arm.isa[_Failure[Self.S, 4]]():
            return 4
        return 5

    def into_parts(deinit self) -> Self.Arms:
        return self._arm^


@fieldwise_init
struct _Ran[A: Movable & Deinitable](Movable):
    var value: Self.A

    def take(deinit self) -> Self.A:
        return self.value^


@fieldwise_init
struct _Busy(Movable):
    var lease: ActivationLease

    def take(deinit self) -> ActivationLease:
        return self.lease^


@fieldwise_init
struct SingletonOutcome[A: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var _arm: Variant[_Ran[Self.A], _Busy]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()

    @staticmethod
    def ran(var value: Self.A) -> Self:
        return Self(_Ran[Self.A](value^))

    @staticmethod
    def busy(var lease: ActivationLease) -> Self:
        return Self(_Busy(lease^))

    def is_ran(self) -> Bool:
        return self._arm.isa[_Ran[Self.A]]()

    def take_ran(deinit self) raises Self -> Self.A:
        if not self.is_ran():
            raise self^
        return self._arm^.unwrap[_Ran[Self.A]]().take()

    def take_busy(deinit self) raises Self -> ActivationLease:
        if self.is_ran():
            raise self^
        return self._arm^.unwrap[_Busy]().take()

    def into_parts(deinit self) -> Variant[_Ran[Self.A], _Busy]:
        return self._arm^


comptime _Error[
    B: Movable & Deinitable,
    R: HasMemory & HasClusterActivationStore & HasWallClock,
] = SingletonError[B, R.ActivationStore.Error, R.WallClockType.Failure]


@fieldwise_init
struct _Config[
    A: Movable & Deinitable,
    B: Movable & Deinitable,
    R: HasMemory & HasClusterActivationStore & HasWallClock,
    F: def(ClusterOwner) -> Effect[A, B, R],
](Movable):
    var address: ClusterAddress
    var activation: ActivationId
    var lease_until: UtcMillis
    var body: Self.F
    var construction: EffectConstruction[_Error[Self.B, Self.R], Self.R]


@fieldwise_init
struct _OwnerState(Movable):
    var owner: Optional[RawOwner[_ErasedIdentity]]


@fieldwise_init
struct _Run[
    A: Movable & Deinitable,
    B: Movable & Deinitable,
    R: HasMemory & HasClusterActivationStore & HasWallClock,
    F: def(ClusterOwner) -> Effect[A, B, R],
](Movable):
    var config: SharedSlot[_Config[Self.A, Self.B, Self.R, Self.F]]
    var state: SharedSlot[_OwnerState]


def _acquire[
    A: Movable & Deinitable,
    B: Movable & Deinitable,
    R: HasMemory & HasClusterActivationStore & HasWallClock,
    F: def(ClusterOwner) -> Effect[A, B, R],
](
    capture: _Run[A, B, R, F],
    mut env: R,
) -> Exit[
    Optional[ActivationLease], _Error[B, R]
]:
    comptime Error = _Error[B, R]
    comptime assert (
        R.ActivationStore.Key == _ErasedIdentity
    ), "singleton requires role-checked Cluster identities"
    var now: UtcMillis
    try:
        now = env.wall_clock().now().take()
    except error:
        return .failure(.expected(Error.clock(error^)))
    var address: ClusterAddress
    var activation: ActivationId
    try:
        address = capture.config.value().address.try_clone()
        activation = capture.config.value().activation.try_clone()
    except error:
        return .failure(
            .expected(capture.config.value().construction._on_memory(error))
        )
    var result: RawActivationOutcome[_ErasedIdentity]
    try:
        var native = env.cluster_activation_store().activation_acquire_now(
            rebind_var[RawAddress[R.ActivationStore.Key]](address^._erase()),
            rebind_var[R.ActivationStore.Key](
                _ErasedIdentity.from_stable[
                    ActivationId.RoleType, ActivationId.RoleType.ROLE_TAG
                ](activation^)
            ),
            Int(now.value()),
            Int(capture.config.value().lease_until.value()),
        )
        result = rebind_var[RawActivationOutcome[_ErasedIdentity]](native^)
    except error:
        return .failure(.expected(Error.activation(error^)))
    if result.is_activated():
        var lease = result^.take_lease()
        var owner, _ = lease^.into_parts()
        # This state is private to one invocation. The ensuring cursor
        # settles the body before cleanup accesses its retained owner.
        capture.state._unsafe_mut_pointer()[].owner = owner^
        return .success(None)
    var lease = result^.take_lease()
    try:
        return .success(ActivationLease._from_raw(lease^))
    except error:
        return .failure(
            .defected(
                Defect.library(LibraryDefect.PreparedEnvironmentAliasMismatch)
            )
        )


def _body_error[
    B: Movable & Deinitable,
    R: HasMemory & HasClusterActivationStore & HasWallClock,
](unused: NoneType, var error: B) -> _Error[B, R]:
    return .body(error^)


def _ran[
    A: Movable & Deinitable
](unused: NoneType, var value: A) -> SingletonOutcome[A]:
    return .ran(value^)


def _invoke[
    A: Movable & Deinitable,
    B: Movable & Deinitable,
    R: HasMemory & HasClusterActivationStore & HasWallClock,
    F: def(ClusterOwner) -> Effect[A, B, R],
](
    capture: _Run[A, B, R, F],
    var busy: Optional[ActivationLease],
    mut env: R,
) -> Effect[SingletonOutcome[A], _Error[B, R], R]:
    comptime Error = _Error[B, R]
    ref construction = capture.config.value().construction
    if case .some(var lease) = busy^:
        return .from_result_once_with_storage(
            construction, .success(.busy(lease^))
        )
    try:
        var raw = capture.state.value().owner.value().try_clone()
        var owner: ClusterOwner
        try:
            owner = ClusterOwner._from_raw(raw^)
        except error:
            return .from_exit_once_with_storage(
                construction,
                .failure(
                    .defected(
                        Defect.library(
                            LibraryDefect.PreparedEnvironmentAliasMismatch
                        )
                    )
                ),
            )
        var body = capture.config.value().body(owner)
        var mapped = body^.map_error_with_storage[
            NoneType, Error, _body_error[B, R]
        ](construction, None)
        return mapped^.map_with_storage[NoneType, SingletonOutcome[A], _ran[A]](
            construction, None
        )
    except error:
        return .construction_refused(construction, error^)


@fieldwise_init
struct _Cleanup[EType: Movable & Deinitable](PendingOperation):
    comptime A = NoneType
    comptime E = FailureReason[Self.EType]
    var result: Optional[Outcome[NoneType, Self.E]]

    def cancelled(self) -> Self.E:
        return .interrupted()

    def driver_lost(self) -> Self.E:
        return .defected(Defect.library(LibraryDefect.RunDriverDropped))

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[NoneType, Self.E]]:
        if not self.result:
            return None
        return self.result.take()

    def settle_driver_loss_outcome(mut self) -> Outcome[NoneType, Self.E]:
        if self.result:
            return self.result.take()
        return .success(None)


def _release[
    A: Movable & Deinitable,
    B: Movable & Deinitable,
    R: HasMemory & HasClusterActivationStore & HasWallClock,
    F: def(ClusterOwner) -> Effect[A, B, R],
](
    capture: _Run[A, B, R, F],
    primary: PrimaryOutcome[_Error[B, R]],
    mut env: R,
) raises FailureReason[_Error[B, R]] -> _Cleanup[_Error[B, R]]:
    comptime Error = _Error[B, R]
    if not capture.state.value().owner:
        return _Cleanup[Error](
            Outcome[NoneType, FailureReason[Error]].success(None)
        )
    var now: UtcMillis
    try:
        now = env.wall_clock().now().take()
    except error:
        raise FailureReason[Error].expected(Error.clock(error^))
    ref owner = capture.state.value().owner.value()
    if primary.is_success():
        var result: PassivationOutcome
        try:
            result = env.cluster_activation_store().activation_passivate_now(
                rebind[RawOwner[R.ActivationStore.Key]](owner), Int(now.value())
            )
        except error:
            raise FailureReason[Error].expected(
                Error.uncertain_passivation(error^)
            )
        if case .some(count) = result.outstanding_claims():
            raise FailureReason[Error].expected(Error.outstanding_claims(count))
    else:
        try:
            _ = env.cluster_activation_store().activation_abandon_now(
                rebind[RawOwner[R.ActivationStore.Key]](owner), Int(now.value())
            )
        except error:
            raise FailureReason[Error].expected(
                Error.uncertain_abandonment(error^)
            )
    return _Cleanup[Error](
        Outcome[NoneType, FailureReason[Error]].success(None)
    )


def _build[
    A: Movable & Deinitable,
    B: Movable & Deinitable,
    R: HasMemory & HasClusterActivationStore & HasWallClock,
    F: def(ClusterOwner) -> Effect[A, B, R],
](
    config: SharedSlot[_Config[A, B, R, F]],
    var unit: NoneType,
    mut env: R,
) -> Effect[SingletonOutcome[A], _Error[B, R], R]:
    comptime Error = _Error[B, R]
    comptime Capture = _Run[A, B, R, F]
    ref construction = config.value().construction
    try:
        var state = (
            construction.memory()
            .reserve[_OwnerState]()
            .initialize(_OwnerState(None))
            .share()
        )
        var acquire = Effect[
            Optional[ActivationLease], Error, R
        ].leaf_reason_with_storage[Capture, _acquire[A, B, R, F]](
            construction, Capture(config.try_clone(), state.try_clone())
        )
        var body = acquire^.flat_map_with_storage[
            Capture, SingletonOutcome[A], _invoke[A, B, R, F]
        ](construction, Capture(config.try_clone(), state.try_clone()))
        # Protected cleanup is admitted before acquisition can reach the store.
        return ensuring_with_storage[
            Capture,
            SingletonOutcome[A],
            Error,
            R,
            _Cleanup[Error],
            _release[A, B, R, F],
        ](construction, body^, Capture(config.try_clone(), state^))
    except error:
        return .construction_refused(construction, error^)


def _unit(unused: NoneType) -> NoneType:
    return None


@fieldwise_init
struct ClusterSingleton(Movable):
    var address: ClusterAddress

    @staticmethod
    def new(var address: ClusterAddress) -> Self:
        return Self(address^)

    def run[
        A: Movable & Deinitable,
        B: Movable & Deinitable,
        R: HasMemory & HasClusterActivationStore & HasWallClock,
        F: def(ClusterOwner) -> Effect[A, B, R],
    ](
        self,
        var activation: ActivationId,
        lease_until: UtcMillis,
        var body: F,
        construction: EffectConstruction[_Error[B, R], R],
    ) -> Effect[SingletonOutcome[A], _Error[B, R], R]:
        """Run under a new lease; already-active owners return Busy.

        R supplies activation storage and wall time. The body stays cold until
        ownership and protected cleanup are installed. Every failure retains
        its original role; release failures join the primary outcome.
        """
        require_owned_capture[F]()
        comptime Config = _Config[A, B, R, F]
        try:
            var config = (
                construction.memory()
                .reserve[Config]()
                .initialize(
                    Config(
                        self.address.try_clone(),
                        activation^,
                        lease_until,
                        body^,
                        construction.try_clone(),
                    )
                )
                .share()
            )
            var start = Effect[NoneType, _Error[B, R], R].sync_with_storage[
                NoneType, _unit
            ](construction, None)
            return start^.flat_map_with_storage[
                SharedSlot[Config], SingletonOutcome[A], _build[A, B, R, F]
            ](construction, config^)
        except error:
            return .construction_refused(construction, error^)
