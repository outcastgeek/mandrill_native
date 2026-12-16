"""Cold typed activation operations over the provider's shared fenced index."""
from std.utils import Variant
from std.builtin.rebind import rebind, rebind_var
from .activation_table import (
    ClusterActivationStore,
    HasClusterActivationStore,
    ActivationPhase,
    PassivationOutcome,
    PreparedClusterActivationCapacity,
)
from .activation_table import (
    ProviderActivationDecision as RawOutcome,
    ProviderActivationStatus as RawStatus,
)
from .typed import ClusterAddress, ClusterOwner, ActivationLease
from .identity import ActivationId
from .types import (
    ClusterAddress as RawAddress,
    ClusterOwner as RawOwner,
    ActivationLease as RawLease,
    ClusterError,
)
from ..core.identity import _ErasedIdentity
from ..core.computation import Effect, EffectConstruction, HasMemory, Exit
from ..core.outcome import FailureReason, Defect
from ..core.defect import LibraryDefect
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..memory.storage import MemoryError
from ..time.duration import UtcMillis


@fieldwise_init
struct _Activated(Movable):
    var lease: ActivationLease
    var recoverable: UInt

    def take(deinit self) -> ActivationLease:
        return self.lease^


@fieldwise_init
struct _Leased[tag: Int](Movable):
    var lease: ActivationLease

    def take(deinit self) -> ActivationLease:
        return self.lease^


@fieldwise_init
struct ActivationOutcome(Movable, UnsafeAuditedCapture):
    var _arm: Variant[_Activated, _Leased[1], _Leased[2]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[ActivationLease]()

    @staticmethod
    def activated(var lease: ActivationLease, recoverable: UInt) -> Self:
        return Self(_Activated(lease^, recoverable))

    @staticmethod
    def already_active(var lease: ActivationLease) -> Self:
        return Self(_Leased[1](lease^))

    @staticmethod
    def busy(var lease: ActivationLease) -> Self:
        return Self(_Leased[2](lease^))

    def is_activated(self) -> Bool:
        return self._arm.isa[_Activated]()

    def is_already_active(self) -> Bool:
        return self._arm.isa[_Leased[1]]()

    def is_busy(self) -> Bool:
        return self._arm.isa[_Leased[2]]()

    def recoverable_claims(self) -> Optional[UInt]:
        if self.is_activated():
            return self._arm[_Activated].recoverable
        return None

    def take_lease(deinit self) -> ActivationLease:
        if self.is_activated():
            return self._arm^.unwrap[_Activated]().take()
        if self.is_already_active():
            return self._arm^.unwrap[_Leased[1]]().take()
        return self._arm^.unwrap[_Leased[2]]().take()

    @staticmethod
    def _from_raw(
        var result: RawOutcome[_ErasedIdentity],
    ) raises ClusterError -> Self:
        var activated = result.is_activated()
        var already = result.is_already_active()
        var count = result.recoverable_claims().or_else(UInt(0))
        var lease = ActivationLease._from_raw(result^.take_lease())
        if activated:
            return Self.activated(lease^, count)
        if already:
            return Self.already_active(lease^)
        return Self.busy(lease^)


@fieldwise_init
struct ActivationStatus(Movable, UnsafeAuditedCapture):
    var lease: ActivationLease
    var phase: ActivationPhase

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[ActivationLease]()

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            ActivationLease(
                self.lease.owner.try_clone(), self.lease.lease_until
            ),
            self.phase.clone(),
        )

    @staticmethod
    def _from_raw(
        var status: RawStatus[_ErasedIdentity],
    ) raises ClusterError -> Self:
        var lease, phase = status^.into_parts()
        return Self(ActivationLease._from_raw(lease^), phase^)


@fieldwise_init
struct _Acquire(Movable):
    var address: ClusterAddress
    var activation: ActivationId
    var now: UtcMillis
    var until: UtcMillis

    def into_parts(
        deinit self,
    ) -> Tuple[ClusterAddress, ActivationId, UtcMillis, UtcMillis]:
        return self.address^, self.activation^, self.now, self.until


@fieldwise_init
struct _Owner(Movable):
    var owner: ClusterOwner
    var now: UtcMillis
    var until: UtcMillis

    def into_parts(deinit self) -> Tuple[ClusterOwner, UtcMillis, UtcMillis]:
        return self.owner^, self.now, self.until


def _acquire[
    R: HasMemory & HasClusterActivationStore
](var args: _Acquire, mut env: R) -> Exit[
    ActivationOutcome, R.ActivationStore.Error
]:
    comptime assert (
        R.ActivationStore.Key == _ErasedIdentity
    ), "activation provider must retain canonical typed identities"
    var typed_address, typed_activation, now, until = args^.into_parts()
    var address = typed_address^._erase()
    var activation = _ErasedIdentity.from_stable[
        ActivationId.RoleType, ActivationId.RoleType.ROLE_TAG
    ](typed_activation^)
    var result: RawOutcome[R.ActivationStore.Key]
    try:
        result = env.cluster_activation_store().activation_acquire_now(
            rebind[RawAddress[R.ActivationStore.Key]](address),
            rebind[R.ActivationStore.Key](activation),
            Int(now.value()),
            Int(until.value()),
        )
    except error:
        return .failure(.expected(error^))
    try:
        return .success(
            ActivationOutcome._from_raw(
                rebind_var[RawOutcome[_ErasedIdentity]](result^)
            )
        )
    except:
        return .failure(
            .defected(
                Defect.library(LibraryDefect.PreparedEnvironmentAliasMismatch)
            )
        )


def _renew[
    R: HasMemory & HasClusterActivationStore
](var args: _Owner, mut env: R) -> Exit[
    ActivationLease, R.ActivationStore.Error
]:
    comptime assert (
        R.ActivationStore.Key == _ErasedIdentity
    ), "activation provider must retain canonical typed identities"
    var typed_owner, now, until = args^.into_parts()
    var owner = typed_owner^._erase()
    var result: RawLease[R.ActivationStore.Key]
    try:
        result = env.cluster_activation_store().activation_renew_now(
            rebind[RawOwner[R.ActivationStore.Key]](owner),
            Int(now.value()),
            Int(until.value()),
        )
    except error:
        return .failure(.expected(error^))
    try:
        return .success(
            ActivationLease._from_raw(
                rebind_var[RawLease[_ErasedIdentity]](result^)
            )
        )
    except:
        return .failure(
            .defected(
                Defect.library(LibraryDefect.PreparedEnvironmentAliasMismatch)
            )
        )


def _passivate[
    R: HasMemory & HasClusterActivationStore
](var args: _Owner, mut env: R) -> Exit[
    PassivationOutcome, R.ActivationStore.Error
]:
    comptime assert (
        R.ActivationStore.Key == _ErasedIdentity
    ), "activation provider must retain canonical typed identities"
    var typed_owner, now, _ = args^.into_parts()
    var owner = typed_owner^._erase()
    try:
        return .success(
            env.cluster_activation_store().activation_passivate_now(
                rebind[RawOwner[R.ActivationStore.Key]](owner), Int(now.value())
            )
        )
    except error:
        return .failure(.expected(error^))


def _abandon[
    R: HasMemory & HasClusterActivationStore
](var args: _Owner, mut env: R) -> Exit[Bool, R.ActivationStore.Error]:
    comptime assert (
        R.ActivationStore.Key == _ErasedIdentity
    ), "activation provider must retain canonical typed identities"
    var typed_owner, now, _ = args^.into_parts()
    var owner = typed_owner^._erase()
    try:
        return .success(
            env.cluster_activation_store().activation_abandon_now(
                rebind[RawOwner[R.ActivationStore.Key]](owner), Int(now.value())
            )
        )
    except error:
        return .failure(.expected(error^))


def _inspect[
    R: HasMemory & HasClusterActivationStore
](var address: ClusterAddress, mut env: R) -> Exit[
    Optional[ActivationStatus], R.ActivationStore.Error
]:
    comptime assert (
        R.ActivationStore.Key == _ErasedIdentity
    ), "activation provider must retain canonical typed identities"
    var erased = address^._erase()
    var status: Optional[RawStatus[R.ActivationStore.Key]]
    try:
        status = env.cluster_activation_store().activation_inspect_now(
            rebind[RawAddress[R.ActivationStore.Key]](erased)
        )
    except error:
        return .failure(.expected(error^))
    if not status:
        return .success(None)
    try:
        return .success(
            ActivationStatus._from_raw(
                rebind_var[RawStatus[_ErasedIdentity]](status.take())
            )
        )
    except:
        return .failure(
            .defected(
                Defect.library(LibraryDefect.PreparedEnvironmentAliasMismatch)
            )
        )


def activate[
    R: HasMemory & HasClusterActivationStore
](
    construction: EffectConstruction[R.ActivationStore.Error, R],
    var address: ClusterAddress,
    var activation: ActivationId,
    now: UtcMillis,
    lease_until: UtcMillis,
) -> Effect[ActivationOutcome, R.ActivationStore.Error, R]:
    return .leaf_once_reason_with_storage[_Acquire, _acquire[R]](
        construction, _Acquire(address^, activation^, now, lease_until)
    )


def renew[
    R: HasMemory & HasClusterActivationStore
](
    construction: EffectConstruction[R.ActivationStore.Error, R],
    var owner: ClusterOwner,
    now: UtcMillis,
    lease_until: UtcMillis,
) -> Effect[ActivationLease, R.ActivationStore.Error, R]:
    return .leaf_once_reason_with_storage[_Owner, _renew[R]](
        construction, _Owner(owner^, now, lease_until)
    )


def passivate[
    R: HasMemory & HasClusterActivationStore
](
    construction: EffectConstruction[R.ActivationStore.Error, R],
    var owner: ClusterOwner,
    now: UtcMillis,
) -> Effect[PassivationOutcome, R.ActivationStore.Error, R]:
    return .leaf_once_reason_with_storage[_Owner, _passivate[R]](
        construction, _Owner(owner^, now, now)
    )


def abandon[
    R: HasMemory & HasClusterActivationStore
](
    construction: EffectConstruction[R.ActivationStore.Error, R],
    var owner: ClusterOwner,
    now: UtcMillis,
) -> Effect[Bool, R.ActivationStore.Error, R]:
    return .leaf_once_reason_with_storage[_Owner, _abandon[R]](
        construction, _Owner(owner^, now, now)
    )


def inspect_activation[
    R: HasMemory & HasClusterActivationStore
](
    construction: EffectConstruction[R.ActivationStore.Error, R],
    var address: ClusterAddress,
) -> Effect[Optional[ActivationStatus], R.ActivationStore.Error, R]:
    return .leaf_once_reason_with_storage[ClusterAddress, _inspect[R]](
        construction, address^
    )
