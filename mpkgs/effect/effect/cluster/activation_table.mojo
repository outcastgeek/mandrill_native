"""Activation fences retained in the message store's canonical gated index."""
from std.utils import Variant
from std.sys import size_of
from ..core.encoded import EncodedValue
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..memory.storage import PreparedMemory, MemoryError, _checked_mul
from ..memory.buffer import PreparedValues
from .types import ClusterAddress, ClusterOwner, ActivationLease, ClusterError


@fieldwise_init
struct _Phase[tag: Int](ImplicitlyCopyable):
    pass


@fieldwise_init
struct ActivationPhase(Movable):
    var _arm: Variant[_Phase[0], _Phase[1], _Phase[2]]

    @staticmethod
    def active() -> Self:
        return Self(_Phase[0]())

    @staticmethod
    def passivated() -> Self:
        return Self(_Phase[1]())

    @staticmethod
    def abandoned() -> Self:
        return Self(_Phase[2]())

    def is_active(self) -> Bool:
        return self._arm.isa[_Phase[0]]()

    def is_passivated(self) -> Bool:
        return self._arm.isa[_Phase[1]]()

    def is_abandoned(self) -> Bool:
        return self._arm.isa[_Phase[2]]()

    def clone(self) -> Self:
        if self.is_active():
            return Self.active()
        if self.is_passivated():
            return Self.passivated()
        return Self.abandoned()


@fieldwise_init
struct ProviderActivationStatus[K: EncodedValue](Movable, UnsafeAuditedCapture):
    var lease: ActivationLease[Self.K]
    var phase: ActivationPhase

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.lease.try_clone(), self.phase.clone())

    def into_parts(
        deinit self,
    ) -> Tuple[ActivationLease[Self.K], ActivationPhase]:
        return self.lease^, self.phase^


comptime ActivationStatus = ProviderActivationStatus


@fieldwise_init
struct _Activated[K: EncodedValue](Movable):
    var lease: ActivationLease[Self.K]
    var recoverable: UInt

    def take(deinit self) -> ActivationLease[Self.K]:
        return self.lease^


@fieldwise_init
struct _Leased[K: EncodedValue, tag: Int](Movable):
    var lease: ActivationLease[Self.K]

    def take(deinit self) -> ActivationLease[Self.K]:
        return self.lease^


@fieldwise_init
struct ProviderActivationDecision[K: EncodedValue](
    Movable, UnsafeAuditedCapture
):
    """Provider acquisition decision; preserves mutually exclusive result arms.
    """

    var _arm: Variant[
        _Activated[Self.K], _Leased[Self.K, 1], _Leased[Self.K, 2]
    ]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()

    @staticmethod
    def activated(
        var lease: ActivationLease[Self.K], recoverable: UInt
    ) -> Self:
        return Self(_Activated[Self.K](lease^, recoverable))

    @staticmethod
    def already_active(var lease: ActivationLease[Self.K]) -> Self:
        return Self(_Leased[Self.K, 1](lease^))

    @staticmethod
    def busy(var lease: ActivationLease[Self.K]) -> Self:
        return Self(_Leased[Self.K, 2](lease^))

    def is_activated(self) -> Bool:
        return self._arm.isa[_Activated[Self.K]]()

    def is_already_active(self) -> Bool:
        return self._arm.isa[_Leased[Self.K, 1]]()

    def is_busy(self) -> Bool:
        return self._arm.isa[_Leased[Self.K, 2]]()

    def recoverable_claims(self) -> Optional[UInt]:
        if self.is_activated():
            return self._arm[_Activated[Self.K]].recoverable
        return None

    def take_lease(deinit self) -> ActivationLease[Self.K]:
        if self.is_activated():
            return self._arm^.unwrap[_Activated[Self.K]]().take()
        if self.is_already_active():
            return self._arm^.unwrap[_Leased[Self.K, 1]]().take()
        return self._arm^.unwrap[_Leased[Self.K, 2]]().take()


@fieldwise_init
struct _Outstanding(ImplicitlyCopyable):
    var count: UInt


@fieldwise_init
struct PassivationOutcome(Movable):
    var _arm: Variant[_Phase[0], _Phase[1], _Outstanding]

    @staticmethod
    def passivated() -> Self:
        return Self(_Phase[0]())

    @staticmethod
    def already_passivated() -> Self:
        return Self(_Phase[1]())

    @staticmethod
    def outstanding(count: UInt) -> Self:
        return Self(_Outstanding(count))

    def is_passivated(self) -> Bool:
        return self._arm.isa[_Phase[0]]()

    def is_already_passivated(self) -> Bool:
        return self._arm.isa[_Phase[1]]()

    def outstanding_claims(self) -> Optional[UInt]:
        if self._arm.isa[_Outstanding]():
            return self._arm[_Outstanding].count
        return None


struct PreparedClusterActivationCapacity(Movable):
    var _addresses: UInt
    var identity_bytes_per_address: UInt

    def __init__(
        out self, addresses: UInt, identity_bytes_per_address: UInt
    ) raises MemoryError:
        if addresses == 0:
            raise MemoryError(MemoryError.InvalidRange)
        self._addresses = addresses
        self.identity_bytes_per_address = identity_bytes_per_address

    def addresses(self) -> UInt:
        return self._addresses

    def storage_bytes[K: EncodedValue](self) raises MemoryError -> Int:
        if self._addresses > UInt(Int.max):
            raise MemoryError(MemoryError.ArithmeticOverflow)
        return _checked_mul(
            Int(self._addresses), size_of[ActivationStatus[K]]()
        )


@fieldwise_init
struct ActivationTable[K: EncodedValue](Movable, UnsafeAuditedCapture):
    """No gate: every transition is called under the message index's gate."""

    var statuses: PreparedValues[ActivationStatus[Self.K]]
    var identity_limit: UInt

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()

    @staticmethod
    def prepare(
        controls: PreparedMemory, capacity: PreparedClusterActivationCapacity
    ) raises MemoryError -> Self:
        _ = capacity.storage_bytes[Self.K]()
        return Self(
            PreparedValues[ActivationStatus[Self.K]](
                controls, Int(capacity.addresses())
            ),
            capacity.identity_bytes_per_address,
        )

    def position(self, address: ClusterAddress[Self.K]) -> Optional[Int]:
        for index in range(len(self.statuses)):
            if self.statuses._unsafe_at(index).lease.owner.address.equals(
                address
            ):
                return index
        return None

    def get(
        ref self, address: ClusterAddress[Self.K]
    ) -> Optional[Pointer[ActivationStatus[Self.K], origin_of(self)]]:
        if case .some(index) = self.position(address):
            return Pointer[ActivationStatus[Self.K], origin_of(self)](
                unsafe_from_address=Int(
                    Pointer(to=self.statuses._unsafe_at(index))
                )
            )
        return None

    def try_insert(
        mut self, var status: ActivationStatus[Self.K]
    ) raises ClusterError:
        var remaining = self.identity_limit
        ref owner = status.lease.owner
        for count in [
            owner.address.entity_type.byte_length(),
            owner.address.entity.byte_length(),
            owner.address.shard.byte_length(),
            owner.activation.byte_length(),
        ]:
            if count < 0 or UInt(count) > remaining:
                raise ClusterError(ClusterError.CapacityExceeded)
            remaining -= UInt(count)
        if case .some(index) = self.position(owner.address):
            self.statuses._unsafe_at(index) = status^
            return
        if len(self.statuses) == self.statuses.capacity():
            raise ClusterError(ClusterError.CapacityExceeded)
        self.statuses._unsafe_append_reserved(status^)

    def activate(
        mut self,
        address: ClusterAddress[Self.K],
        activation: Self.K,
        now: Int,
        lease_until: Int,
        recoverable: UInt,
    ) raises ClusterError -> ProviderActivationDecision[Self.K]:
        if lease_until <= now:
            raise ClusterError(ClusterError.LeaseNotAfterClaim)
        var generation = UInt64(1)
        if case .some(current) = self.get(address):
            if (
                current[].phase.is_active()
                and now < current[].lease.lease_until
            ):
                try:
                    if current[].lease.owner.activation.equals(activation):
                        return ProviderActivationDecision[
                            Self.K
                        ].already_active(current[].lease.try_clone())
                    return ProviderActivationDecision[Self.K].busy(
                        current[].lease.try_clone()
                    )
                except error:
                    raise ClusterError.from_memory(error)
            if current[].lease.owner.generation == UInt64.max:
                raise ClusterError(ClusterError.ActivationGenerationExhausted)
            generation = current[].lease.owner.generation + 1
        var lease: ActivationLease[Self.K]
        var installed: ActivationLease[Self.K]
        try:
            lease = ActivationLease[Self.K](
                ClusterOwner[Self.K](
                    address.try_clone(), activation.try_clone(), generation
                ),
                lease_until,
            )
            installed = lease.try_clone()
        except error:
            raise ClusterError.from_memory(error)
        self.try_insert(
            ActivationStatus[Self.K](installed^, ActivationPhase.active())
        )
        return ProviderActivationDecision[Self.K].activated(lease^, recoverable)

    def renew(
        mut self, owner: ClusterOwner[Self.K], now: Int, lease_until: Int
    ) raises ClusterError -> ActivationLease[Self.K]:
        guard case .some(current) = self.get(owner.address) else:
            raise ClusterError(ClusterError.WrongOwner)
        if not current[].phase.is_active() or not current[].lease.owner.equals(
            owner
        ):
            raise ClusterError(ClusterError.WrongOwner)
        if now >= current[].lease.lease_until:
            raise ClusterError(ClusterError.ActivationLeaseExpired)
        if lease_until <= current[].lease.lease_until:
            raise ClusterError(ClusterError.LeaseRegression)
        var result: ActivationLease[Self.K]
        try:
            result = ActivationLease[Self.K](owner.try_clone(), lease_until)
        except error:
            raise ClusterError.from_memory(error)
        current[].lease.lease_until = lease_until
        return result^

    def passivate(
        mut self, owner: ClusterOwner[Self.K], now: Int, outstanding: UInt
    ) raises ClusterError -> PassivationOutcome:
        guard case .some(current) = self.get(owner.address) else:
            raise ClusterError(ClusterError.WrongOwner)
        if not current[].lease.owner.equals(owner):
            raise ClusterError(ClusterError.WrongOwner)
        if current[].phase.is_passivated():
            return PassivationOutcome.already_passivated()
        if not current[].phase.is_active():
            raise ClusterError(ClusterError.WrongOwner)
        if now >= current[].lease.lease_until:
            raise ClusterError(ClusterError.ActivationLeaseExpired)
        if outstanding:
            return PassivationOutcome.outstanding(outstanding)
        current[].phase = ActivationPhase.passivated()
        return PassivationOutcome.passivated()

    def abandon(
        mut self, owner: ClusterOwner[Self.K], now: Int
    ) raises ClusterError -> Bool:
        guard case .some(current) = self.get(owner.address) else:
            raise ClusterError(ClusterError.WrongOwner)
        if not current[].lease.owner.equals(owner):
            raise ClusterError(ClusterError.WrongOwner)
        if current[].phase.is_abandoned() or now >= current[].lease.lease_until:
            return False
        current[].phase = ActivationPhase.abandoned()
        return True

    def inspect(
        self, address: ClusterAddress[Self.K]
    ) raises ClusterError -> Optional[ActivationStatus[Self.K]]:
        if case .some(current) = self.get(address):
            try:
                return current[].try_clone()
            except error:
                raise ClusterError.from_memory(error)
        return None


trait ClusterActivationStore(Movable):
    comptime Error: Movable & Deinitable
    comptime Key: EncodedValue

    def activation_acquire_now(
        self,
        address: ClusterAddress[Self.Key],
        activation: Self.Key,
        now: Int,
        lease_until: Int,
    ) raises Self.Error -> ProviderActivationDecision[Self.Key]:
        ...

    def activation_renew_now(
        self, owner: ClusterOwner[Self.Key], now: Int, lease_until: Int
    ) raises Self.Error -> ActivationLease[Self.Key]:
        ...

    def activation_passivate_now(
        self, owner: ClusterOwner[Self.Key], now: Int
    ) raises Self.Error -> PassivationOutcome:
        ...

    def activation_abandon_now(
        self, owner: ClusterOwner[Self.Key], now: Int
    ) raises Self.Error -> Bool:
        ...

    def activation_inspect_now(
        self, address: ClusterAddress[Self.Key]
    ) raises Self.Error -> Optional[ActivationStatus[Self.Key]]:
        ...


trait HasClusterActivationStore:
    comptime ActivationStore: ClusterActivationStore

    def cluster_activation_store(ref self) -> ref[self] Self.ActivationStore:
        ...


# Compatibility import for activation-store providers.
comptime ActivationOutcome[K: EncodedValue] = ProviderActivationDecision[K]
