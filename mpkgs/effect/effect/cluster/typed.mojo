"""Role-checked Cluster facade; generic fixed storage stays behind erasure."""
from std.builtin.rebind import rebind_var
from ..core.identity import _ErasedIdentity
from ..core.encoded import EncodedValue
from ..core.computation import Effect, Exit, EffectConstruction
from ..core.outcome import Outcome, FailureReason, Defect, LibraryDefect
from ..memory.storage import (
    PreparedMemory,
    MemoryError,
    HasMemory,
    SharedErasedLease,
)
from ..time.duration import UtcMillis
from .identity import (
    ClusterEntityType,
    ClusterEntityId,
    ClusterShardId,
    ClusterRequestId,
    ActivationId,
)
from .types import (
    ClusterError,
    ClusterMessageStore,
    SavedReply,
    HasClusterMessageStore,
    AcceptancePolicy,
    MessageAcceptance,
    MessageDisposition,
    ClusterHistory,
)
from .types import (
    ClusterAddress as _Address,
    ClusterOwner as _Owner,
    ActivationLease as _Lease,
    ProviderMessageActivationResult as _ActivationOutcome,
    AcceptedRequest as _Request,
    ClaimToken as _Token,
    PreparedClusterClaim as _Claim,
    PreparedClusterClaims as _Claims,
    ClaimOptions as _Options,
    CompletedReply as _Completion,
)
from .store import PreparedClusterStore as _Store
from .memory_store.operations import MemoryClusterMessageStore as _MemoryStore
from . import operations as _operations


comptime PreparedClusterStore[
    B: EncodedValue,
    records: Int,
    addresses: Int,
    chunks: Int = records,
    observers: Int = records,
] = _Store[_ErasedIdentity, B, records, addresses, chunks, observers]


comptime MemoryClusterMessageStore[
    records: Int,
    addresses: Int,
    chunks: Int = records,
    observers: Int = records,
]: ClusterMessageStore = _MemoryStore[
    _ErasedIdentity, records, addresses, chunks, observers
]


struct OwnershipGeneration(ImplicitlyCopyable, Movable):
    var _value: UInt64

    def __init__(out self, value: UInt64) raises ClusterError:
        if value == 0:
            raise ClusterError(ClusterError.WrongOwner)
        self._value = value

    def value(self) -> UInt64:
        return self._value


@fieldwise_init
struct ClusterAddress(Movable):
    var entity_type: ClusterEntityType
    var entity: ClusterEntityId
    var shard: ClusterShardId

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.entity_type.try_clone(),
            self.entity.try_clone(),
            self.shard.try_clone(),
        )

    def equals(self, other: Self) -> Bool:
        return (
            self.entity_type == other.entity_type
            and self.entity == other.entity
            and self.shard == other.shard
        )

    def _erase(deinit self) -> _Address[_ErasedIdentity]:
        return _Address(
            _ErasedIdentity.from_text[
                ClusterEntityType.RoleType, ClusterEntityType.RoleType.ROLE_TAG
            ](self.entity_type^),
            _ErasedIdentity.from_stable[
                ClusterEntityId.RoleType, ClusterEntityId.RoleType.ROLE_TAG
            ](self.entity^),
            _ErasedIdentity.from_stable[
                ClusterShardId.RoleType, ClusterShardId.RoleType.ROLE_TAG
            ](self.shard^),
        )

    @staticmethod
    def _from_raw(
        var value: _Address[_ErasedIdentity],
    ) raises ClusterError -> Self:
        var kind, entity, shard = value^.into_parts()
        try:
            var typed_kind = (
                kind
                ^.into_text[
                    ClusterEntityType.RoleType,
                    ClusterEntityType.RoleType.ROLE_TAG,
                ]()
            )
            var typed_entity = (
                entity
                ^.into_stable[
                    ClusterEntityId.RoleType, ClusterEntityId.RoleType.ROLE_TAG
                ]()
            )
            var typed_shard = (
                shard
                ^.into_stable[
                    ClusterShardId.RoleType, ClusterShardId.RoleType.ROLE_TAG
                ]()
            )
            return Self(typed_kind^, typed_entity^, typed_shard^)
        except error:
            raise ClusterError(ClusterError.WrongOwner)


@fieldwise_init
struct ClusterOwner(Movable):
    var address: ClusterAddress
    var activation: ActivationId
    var generation: OwnershipGeneration

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.address.try_clone(),
            self.activation.try_clone(),
            self.generation,
        )

    def _erase(deinit self) -> _Owner[_ErasedIdentity]:
        var generation = self.generation.value()
        return _Owner(
            self.address^._erase(),
            _ErasedIdentity.from_stable[
                ActivationId.RoleType, ActivationId.RoleType.ROLE_TAG
            ](self.activation^),
            generation,
        )

    @staticmethod
    def _from_raw(
        var value: _Owner[_ErasedIdentity],
    ) raises ClusterError -> Self:
        var address, activation, generation = value^.into_parts()
        var typed_address = ClusterAddress._from_raw(address^)
        var typed_generation = OwnershipGeneration(generation)
        try:
            var typed_activation = (
                activation
                ^.into_stable[
                    ActivationId.RoleType, ActivationId.RoleType.ROLE_TAG
                ]()
            )
            return Self(typed_address^, typed_activation^, typed_generation)
        except error:
            raise ClusterError(ClusterError.WrongOwner)


@fieldwise_init
struct ActivationLease(Movable):
    var owner: ClusterOwner
    var lease_until: UtcMillis

    def take_owner(deinit self) -> ClusterOwner:
        return self.owner^

    @staticmethod
    def _from_raw(
        var value: _Lease[_ErasedIdentity],
    ) raises ClusterError -> Self:
        var owner, until = value^.into_parts()
        return Self(ClusterOwner._from_raw(owner^), UtcMillis(Int64(until)))


@fieldwise_init
struct MessageActivationResult(Movable):
    """Message-store result adapted to checked identities and UTC instants."""

    comptime Activated = 0
    comptime AlreadyActive = 1
    comptime Busy = 2
    var kind: Int
    var lease: ActivationLease
    var recoverable_claims: Int

    def take_lease(deinit self) -> ActivationLease:
        return self.lease^

    @staticmethod
    def _from_raw(
        var value: _ActivationOutcome[_ErasedIdentity],
    ) raises ClusterError -> Self:
        var kind, lease, recoverable = value^.into_parts()
        return Self(kind, ActivationLease._from_raw(lease^), recoverable)


@fieldwise_init
struct AcceptedRequest[B: EncodedValue](Movable):
    var address: ClusterAddress
    var id: ClusterRequestId
    var payload: Self.B
    var idempotency_key: Optional[Self.B]
    var accepted_at: UtcMillis
    var policy: AcceptancePolicy

    def _erase(deinit self) -> _Request[_ErasedIdentity, Self.B]:
        var instant = Int(self.accepted_at.value())
        var policy = self.policy
        return _Request(
            self.address^._erase(),
            _ErasedIdentity.from_stable[
                ClusterRequestId.RoleType, ClusterRequestId.RoleType.ROLE_TAG
            ](self.id^),
            self.payload^,
            self.idempotency_key^,
            instant,
            policy,
        )


@fieldwise_init
struct ClaimToken(Movable):
    var address: ClusterAddress
    var request: ClusterRequestId
    var owner: ClusterOwner
    var claim_generation: UInt64
    var attempt: UInt32
    var lease_until: UtcMillis

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.address.try_clone(),
            self.request.try_clone(),
            self.owner.try_clone(),
            self.claim_generation,
            self.attempt,
            self.lease_until,
        )

    def _erase(deinit self) raises ClusterError -> _Token[_ErasedIdentity]:
        if self.claim_generation == 0 or self.attempt == 0:
            raise ClusterError(ClusterError.StaleClaim)
        var generation = self.claim_generation
        var attempt = self.attempt
        var until = Int(self.lease_until.value())
        return _Token(
            self.address^._erase(),
            _ErasedIdentity.from_stable[
                ClusterRequestId.RoleType, ClusterRequestId.RoleType.ROLE_TAG
            ](self.request^),
            self.owner^._erase(),
            generation,
            attempt,
            until,
        )

    @staticmethod
    def _from_raw(
        var value: _Token[_ErasedIdentity],
    ) raises ClusterError -> Self:
        var address, request, owner, generation, attempt, until = (
            value^.into_parts()
        )
        if generation == 0 or attempt == 0:
            raise ClusterError(ClusterError.StaleClaim)
        var typed_address = ClusterAddress._from_raw(address^)
        var typed_owner = ClusterOwner._from_raw(owner^)
        try:
            var typed_request = (
                request
                ^.into_stable[
                    ClusterRequestId.RoleType,
                    ClusterRequestId.RoleType.ROLE_TAG,
                ]()
            )
            return Self(
                typed_address^,
                typed_request^,
                typed_owner^,
                generation,
                attempt,
                UtcMillis(Int64(until)),
            )
        except error:
            raise ClusterError(ClusterError.StaleClaim)


struct PreparedClusterClaim[B: EncodedValue](Movable):
    var token: ClaimToken
    var payload: Self.B
    var accepted_at: UtcMillis
    var history: Optional[ClusterHistory[Self.B]]

    def __init__(
        out self,
        var token: ClaimToken,
        var payload: Self.B,
        accepted_at: UtcMillis,
        var history: Optional[ClusterHistory[Self.B]] = None,
    ):
        self.token = token^
        self.payload = payload^
        self.accepted_at = accepted_at
        self.history = history^

    def into_parts(deinit self) -> Tuple[ClaimToken, Self.B, UtcMillis]:
        var accepted_at = self.accepted_at
        return (self.token^, self.payload^, accepted_at)

    def into_parts_with_history(
        deinit self,
    ) -> Tuple[ClaimToken, Self.B, UtcMillis, Optional[ClusterHistory[Self.B]]]:
        var accepted_at = self.accepted_at
        return self.token^, self.payload^, accepted_at, self.history^

    @staticmethod
    def _from_raw(
        var value: _Claim[_ErasedIdentity, Self.B]
    ) raises ClusterError -> Self:
        var token, payload, accepted, history = value^.into_parts_with_history()
        return Self(
            ClaimToken._from_raw(token^),
            payload^,
            UtcMillis(Int64(accepted)),
            history^,
        )

    def take_token(deinit self) -> ClaimToken:
        return self.token^


struct PreparedClusterClaims[B: EncodedValue, capacity: Int](Movable):
    var entries: Array[Optional[PreparedClusterClaim[Self.B]], Self.capacity]
    var length: Int
    var receipt: Optional[SharedErasedLease]

    def __init__(out self):
        self.entries = Array[
            Optional[PreparedClusterClaim[Self.B]], Self.capacity
        ]()
        self.length = 0
        self.receipt = None

    def take(
        mut self, index: Int
    ) raises ClusterError -> PreparedClusterClaim[Self.B]:
        if index < 0 or index >= self.length or not self.entries[index]:
            raise ClusterError(ClusterError.MissingRequest)
        return self.entries[index].take()


@fieldwise_init
struct ClaimOptions(Movable):
    var owner: ClusterOwner
    var now: UtcMillis
    var lease_until: UtcMillis
    var limit: Int

    def _erase(deinit self) -> _Options[_ErasedIdentity]:
        var now = Int(self.now.value())
        var until = Int(self.lease_until.value())
        var limit = self.limit
        return _Options(self.owner^._erase(), now, until, limit)


@fieldwise_init
struct CompletedReply[B: EncodedValue](Movable):
    var token: ClaimToken
    var reply: SavedReply[Self.B]
    var completed_at: UtcMillis

    def _erase(
        deinit self,
    ) raises ClusterError -> _Completion[_ErasedIdentity, Self.B]:
        var instant = Int(self.completed_at.value())
        var kind, payload = self.reply^.into_parts()
        return _Completion(self.token^._erase(), kind, payload^, instant)


def _check[R: HasMemory & HasClusterMessageStore]():
    comptime assert (
        R.Store.Key == _ErasedIdentity
    ), "typed Cluster operations require the checked typed store adapter"


def accept[
    R: HasMemory & HasClusterMessageStore,
    on_memory: def(MemoryError) thin -> R.Store.Error,
](
    var value: AcceptedRequest[R.Store.Bytes], mut construction: PreparedMemory
) -> Effect[MessageAcceptance, R.Store.Error, R]:
    _check[R]()
    # SAFETY: the checked typed provider has exactly this internal key layout.
    var raw = rebind_var[_Request[R.Store.Key, R.Store.Bytes]](value^._erase())
    return _operations.accept[R, on_memory](raw^, construction)


def _activation[
    R: HasMemory & HasClusterMessageStore
](
    construction: EffectConstruction[R.Store.Error, R],
    var value: _ActivationOutcome[R.Store.Key],
    mut env: R,
) -> Effect[MessageActivationResult, R.Store.Error, R]:
    _check[R]()
    try:
        var converted = MessageActivationResult._from_raw(
            rebind_var[_ActivationOutcome[_ErasedIdentity]](value^)
        )
        return Effect[
            MessageActivationResult, R.Store.Error, R
        ].from_exit_once_with_storage(
            construction,
            Exit[MessageActivationResult, R.Store.Error].success(converted^),
        )
    except error:
        return Effect[
            MessageActivationResult, R.Store.Error, R
        ].from_exit_once_with_storage(
            construction,
            Exit[MessageActivationResult, R.Store.Error].failure(
                FailureReason[R.Store.Error].defected(
                    Defect.library(
                        LibraryDefect.MissingInterpreterOutcome, code=error.code
                    )
                )
            ),
        )


def activate[
    R: HasMemory & HasClusterMessageStore,
    on_memory: def(MemoryError) thin -> R.Store.Error,
](
    var address: ClusterAddress,
    var activation: ActivationId,
    now: UtcMillis,
    lease_until: UtcMillis,
    mut construction: PreparedMemory,
) -> Effect[MessageActivationResult, R.Store.Error, R]:
    _check[R]()
    # SAFETY: the constructor proves every erased address/activation role.
    var raw_address = rebind_var[_Address[R.Store.Key]](address^._erase())
    var raw_activation = rebind_var[R.Store.Key](
        _ErasedIdentity.from_stable[
            ActivationId.RoleType, ActivationId.RoleType.ROLE_TAG
        ](activation^)
    )
    var raw = _operations.activate[R, on_memory](
        raw_address^,
        raw_activation^,
        Int(now.value()),
        Int(lease_until.value()),
        construction,
    )
    try:
        var selected = EffectConstruction[R.Store.Error, R](
            construction.try_clone(), on_memory
        )
        var held = selected.try_clone()
        return raw^.flat_map_with_storage[
            EffectConstruction[R.Store.Error, R],
            MessageActivationResult,
            _activation[R],
        ](selected, held^)
    except error:
        return Effect[MessageActivationResult, R.Store.Error, R].refused(
            error^, on_memory
        )


def _claims[
    R: HasMemory & HasClusterMessageStore
](
    construction: EffectConstruction[R.Store.Error, R],
    var value: _Claims[R.Store.Key, R.Store.Bytes, R.Store.ClaimCapacity],
    mut env: R,
) -> Effect[
    PreparedClusterClaims[R.Store.Bytes, R.Store.ClaimCapacity],
    R.Store.Error,
    R,
]:
    _check[R]()
    comptime Result = PreparedClusterClaims[
        R.Store.Bytes, R.Store.ClaimCapacity
    ]
    comptime Program = Effect[Result, R.Store.Error, R]
    if value.length < 0 or value.length > R.Store.ClaimCapacity:
        return Program.from_exit_once_with_storage(
            construction,
            Exit[Result, R.Store.Error].failure(
                FailureReason[R.Store.Error].defected(
                    Defect.library(LibraryDefect.MissingInterpreterOutcome)
                )
            ),
        )
    var output = Result()
    try:
        for index in range(value.length):
            var raw = rebind_var[_Claim[_ErasedIdentity, R.Store.Bytes]](
                value.take(index)
            )
            output.entries[index] = PreparedClusterClaim[
                R.Store.Bytes
            ]._from_raw(raw^)
            output.length += 1
        if value.receipt:
            output.receipt = value.receipt.take()
        return Program.from_exit_once_with_storage(
            construction, Exit[Result, R.Store.Error].success(output^)
        )
    except error:
        return Program.from_exit_once_with_storage(
            construction,
            Exit[Result, R.Store.Error].failure(
                FailureReason[R.Store.Error].defected(
                    Defect.library(
                        LibraryDefect.MissingInterpreterOutcome, code=error.code
                    )
                )
            ),
        )


def claim[
    R: HasMemory & HasClusterMessageStore,
    on_memory: def(MemoryError) thin -> R.Store.Error,
](var options: ClaimOptions, mut construction: PreparedMemory) -> Effect[
    PreparedClusterClaims[R.Store.Bytes, R.Store.ClaimCapacity],
    R.Store.Error,
    R,
]:
    _check[R]()
    # SAFETY: typed inputs choose all internal key tags before invocation.
    var raw_options = rebind_var[_Options[R.Store.Key]](options^._erase())
    var raw = _operations.claim[R, on_memory](raw_options^, construction)
    try:
        var selected = EffectConstruction[R.Store.Error, R](
            construction.try_clone(), on_memory
        )
        var held = selected.try_clone()
        return raw^.flat_map_with_storage[
            EffectConstruction[R.Store.Error, R],
            PreparedClusterClaims[R.Store.Bytes, R.Store.ClaimCapacity],
            _claims[R],
        ](selected, held^)
    except error:
        return Effect[
            PreparedClusterClaims[R.Store.Bytes, R.Store.ClaimCapacity],
            R.Store.Error,
            R,
        ].refused(error^, on_memory)


def complete[
    R: HasMemory & HasClusterMessageStore,
    on_memory: def(MemoryError) thin -> R.Store.Error,
](
    var completion: CompletedReply[R.Store.Bytes],
    mut construction: PreparedMemory,
) -> Effect[Bool, R.Store.Error, R]:
    _check[R]()
    var owned: _Completion[_ErasedIdentity, R.Store.Bytes]
    try:
        owned = completion^._erase()
    except error:
        return Effect[Bool, R.Store.Error, R].from_exit_once[on_memory](
            Exit[Bool, R.Store.Error].failure(
                FailureReason[R.Store.Error].defected(
                    Defect.library(
                        LibraryDefect.MissingInterpreterOutcome, code=error.code
                    )
                )
            ),
            construction,
        )
    # SAFETY: the checked provider fixes the exact complete request key layout.
    var raw = rebind_var[_Completion[R.Store.Key, R.Store.Bytes]](owned^)
    return _operations.complete[R, on_memory](raw^, construction)


# Compatibility import for the message-store facade result.
comptime ActivationOutcome = MessageActivationResult
