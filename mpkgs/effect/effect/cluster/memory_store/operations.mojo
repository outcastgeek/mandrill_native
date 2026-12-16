"""Cold prepared transactions retain one input, using the canonical graph leaf."""
from std.atomic import Atomic
from ...core.computation import Effect, EffectConstruction, Exit
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...core.encoded import EncodedValue
from ...memory.storage import SharedSlot, MemoryError, HasMemory
from ..types import ClaimOptions, ClusterAddress, ChunkSequence, ClusterError
from .ordinary import MemoryClusterMessageStore
from .claims import PreparedClusterClaims
from .payload import PreparedClusterObservation, PreparedClusterStoreError


struct _Call[S: Movable & Deinitable, C: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var store: Self.S
    var input: Optional[Self.C]
    var claimed: Atomic[Int]

    def __init__(out self, var store: Self.S, var input: Self.C):
        self.store = store^
        self.input = input^
        self.claimed = Atomic(0)

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.S]()
        require_owned_capture[Self.C]()


def _apply[
    S: Movable & Deinitable,
    C: Movable & Deinitable,
    A: Movable & Deinitable,
    R: HasMemory,
    apply: def(S, var C, mut R) thin -> Exit[A, PreparedClusterStoreError],
](capture: SharedSlot[_Call[S, C]], mut environment: R) -> Exit[
    A, PreparedClusterStoreError
]:
    # The successful CAS uniquely owns the input, while the leaf retains the
    # shared owner for the complete synchronous canonical store transaction.
    var cell = capture._unsafe_mut_pointer()
    var expected = 0
    if not cell[].claimed.compare_exchange(expected, 1) or not cell[].input:
        return .failure(
            .expected(
                PreparedClusterStoreError.store(
                    ClusterError(ClusterError.InputConsumed)
                )
            )
        )
    var input = cell[].input.take()
    return apply(cell[].store, input^, environment)


def _once[
    S: Movable & Deinitable,
    C: Movable & Deinitable,
    A: Movable & Deinitable,
    R: HasMemory,
    apply: def(S, var C, mut R) thin -> Exit[A, PreparedClusterStoreError],
](
    var store: S,
    var input: C,
    construction: EffectConstruction[PreparedClusterStoreError, R],
) -> Effect[A, PreparedClusterStoreError, R]:
    try:
        var capture = (
            construction.memory()
            .reserve[_Call[S, C]]()
            .initialize(_Call[S, C](store^, input^))
            .share()
        )
        return .leaf_reason_with_storage[
            SharedSlot[_Call[S, C]], _apply[S, C, A, R, apply]
        ](construction, capture^)
    except error:
        return .construction_refused(construction, error^)


@fieldwise_init
struct _Observe[K: EncodedValue](Movable):
    var address: ClusterAddress[Self.K]
    var request: Self.K
    var observer: Self.K
    var after: Optional[ChunkSequence]


def _claim[
    K: EncodedValue, n: Int, a: Int, c: Int, o: Int, R: HasMemory
](
    store: MemoryClusterMessageStore[K, n, a, c, o],
    var input: ClaimOptions[K],
    mut environment: R,
) -> Exit[PreparedClusterClaims[K], PreparedClusterStoreError]:
    try:
        return .success(store.claim_prepared_now(input))
    except error:
        return .failure(.expected(error^))


def _observe[
    K: EncodedValue, n: Int, a: Int, c: Int, o: Int, R: HasMemory
](
    store: MemoryClusterMessageStore[K, n, a, c, o],
    var input: _Observe[K],
    mut environment: R,
) -> Exit[PreparedClusterObservation[c], PreparedClusterStoreError]:
    try:
        return .success(
            store.observe_prepared_now(
                input.address, input.request, input.observer, input.after
            )
        )
    except error:
        return .failure(.expected(error^))


__extension MemoryClusterMessageStore:
    def claim_prepared[
        R: HasMemory
    ](
        self,
        construction: EffectConstruction[PreparedClusterStoreError, R],
        var options: ClaimOptions[Self.K],
    ) -> Effect[PreparedClusterClaims[Self.K], PreparedClusterStoreError, R]:
        var retained: Self
        try:
            retained = self.try_clone()
        except error:
            return .construction_refused(construction, error^)
        return _once[
            Self,
            ClaimOptions[Self.K],
            PreparedClusterClaims[Self.K],
            R,
            _claim[
                Self.K,
                Self.records,
                Self.addresses,
                Self.chunks,
                Self.observers,
                R,
            ],
        ](retained^, options^, construction)

    def observe_prepared[
        R: HasMemory
    ](
        self,
        construction: EffectConstruction[PreparedClusterStoreError, R],
        var address: ClusterAddress[Self.K],
        var request: Self.K,
        var observer: Self.K,
        after: Optional[ChunkSequence],
    ) -> Effect[
        PreparedClusterObservation[Self.chunks], PreparedClusterStoreError, R
    ]:
        var retained: Self
        try:
            retained = self.try_clone()
        except error:
            return .construction_refused(construction, error^)
        return _once[
            Self,
            _Observe[Self.K],
            PreparedClusterObservation[Self.chunks],
            R,
            _observe[
                Self.K,
                Self.records,
                Self.addresses,
                Self.chunks,
                Self.observers,
                R,
            ],
        ](
            retained^,
            _Observe(address^, request^, observer^, after),
            construction,
        )


from ..types import (
    AcceptedRequest,
    CompletedReply,
    SavedChunk,
    ClaimToken,
    MessageAcceptance,
    StoreCompletion,
    StoreMutation,
    StoreObservation,
    PreparedClusterClaims as OrdinaryClaims,
)
from ...core.encoded import EncodedBytes


@fieldwise_init
struct _Chunk[K: EncodedValue](Movable):
    var token: ClaimToken[Self.K]
    var chunk: SavedChunk[EncodedBytes]
    var now: Int


@fieldwise_init
struct _Cursor[K: EncodedValue](Movable):
    var address: ClusterAddress[Self.K]
    var request: Self.K
    var observer: Self.K


@fieldwise_init
struct _ChunkAck[K: EncodedValue](Movable):
    var cursor: _Cursor[Self.K]
    var sequence: ChunkSequence


def _accept_ordinary[
    K: EncodedValue, n: Int, a: Int, c: Int, o: Int, R: HasMemory
](
    store: MemoryClusterMessageStore[K, n, a, c, o],
    var input: AcceptedRequest[K, EncodedBytes],
    mut environment: R,
) -> Exit[MessageAcceptance, PreparedClusterStoreError]:
    try:
        return .success(store.accept_now(input))
    except error:
        return .failure(.expected(error^))


def _complete_ordinary[
    K: EncodedValue, n: Int, a: Int, c: Int, o: Int, R: HasMemory
](
    store: MemoryClusterMessageStore[K, n, a, c, o],
    var input: CompletedReply[K, EncodedBytes],
    mut environment: R,
) -> Exit[StoreCompletion, PreparedClusterStoreError]:
    try:
        return .success(
            store.complete_decision_now(
                input.token, input.kind, input.payload, input.completed_at
            )
        )
    except error:
        return .failure(.expected(error^))


def _save_ordinary[
    K: EncodedValue, n: Int, a: Int, c: Int, o: Int, R: HasMemory
](
    store: MemoryClusterMessageStore[K, n, a, c, o],
    var input: _Chunk[K],
    mut environment: R,
) -> Exit[StoreMutation, PreparedClusterStoreError]:
    try:
        return .success(
            store.save_chunk_now(input.token, input.chunk, input.now)
        )
    except error:
        return .failure(.expected(error^))


def _ack_chunk[
    K: EncodedValue, n: Int, a: Int, c: Int, o: Int, R: HasMemory
](
    store: MemoryClusterMessageStore[K, n, a, c, o],
    var input: _ChunkAck[K],
    mut environment: R,
) -> Exit[StoreMutation, PreparedClusterStoreError]:
    try:
        return .success(
            store.acknowledge_chunk_now(
                input.cursor.address,
                input.cursor.request,
                input.cursor.observer,
                input.sequence,
            )
        )
    except error:
        return .failure(.expected(error^))


def _ack_reply[
    K: EncodedValue, n: Int, a: Int, c: Int, o: Int, R: HasMemory
](
    store: MemoryClusterMessageStore[K, n, a, c, o],
    var input: _Cursor[K],
    mut environment: R,
) -> Exit[StoreMutation, PreparedClusterStoreError]:
    try:
        return .success(
            store.acknowledge_reply_now(
                input.address, input.request, input.observer
            )
        )
    except error:
        return .failure(.expected(error^))


def _detach[
    K: EncodedValue, n: Int, a: Int, c: Int, o: Int, R: HasMemory
](
    store: MemoryClusterMessageStore[K, n, a, c, o],
    var input: _Cursor[K],
    mut environment: R,
) -> Exit[Bool, PreparedClusterStoreError]:
    try:
        return .success(
            store.detach_observer_now(
                input.address, input.request, input.observer
            )
        )
    except error:
        return .failure(.expected(error^))


def _cleanup[
    K: EncodedValue, n: Int, a: Int, c: Int, o: Int, R: HasMemory
](
    store: MemoryClusterMessageStore[K, n, a, c, o],
    var input: Int,
    mut environment: R,
) -> Exit[Int, PreparedClusterStoreError]:
    try:
        return .success(store.cleanup_now(input))
    except error:
        return .failure(.expected(error^))


def _claim_ordinary[
    K: EncodedValue, n: Int, a: Int, c: Int, o: Int, R: HasMemory
](
    store: MemoryClusterMessageStore[K, n, a, c, o],
    var input: ClaimOptions[K],
    mut environment: R,
) -> Exit[OrdinaryClaims[K, EncodedBytes, n], PreparedClusterStoreError]:
    try:
        return .success(
            store.claim_now(
                input.owner, input.now, input.lease_until, input.limit
            )
        )
    except error:
        return .failure(.expected(error^))


def _observe_ordinary[
    K: EncodedValue, n: Int, a: Int, c: Int, o: Int, R: HasMemory
](
    store: MemoryClusterMessageStore[K, n, a, c, o],
    var input: _Observe[K],
    mut environment: R,
) -> Exit[StoreObservation[EncodedBytes, c], PreparedClusterStoreError]:
    try:
        return .success(
            store.observe_now(
                input.address, input.request, input.observer, input.after
            )
        )
    except error:
        return .failure(.expected(error^))


__extension MemoryClusterMessageStore:
    def _transact[
        C: Movable & Deinitable,
        A: Movable & Deinitable,
        R: HasMemory,
        apply: def(Self, var C, mut R) thin -> Exit[
            A, PreparedClusterStoreError
        ],
    ](
        self,
        construction: EffectConstruction[PreparedClusterStoreError, R],
        var input: C,
    ) -> Effect[A, PreparedClusterStoreError, R]:
        var retained: Self
        try:
            retained = self.try_clone()
        except error:
            return .construction_refused(construction, error^)
        return _once[Self, C, A, R, apply](retained^, input^, construction)

    def accept[
        R: HasMemory
    ](
        self,
        construction: EffectConstruction[PreparedClusterStoreError, R],
        var request: AcceptedRequest[Self.K, EncodedBytes],
    ) -> Effect[MessageAcceptance, PreparedClusterStoreError, R]:
        return self._transact[
            AcceptedRequest[Self.K, EncodedBytes],
            MessageAcceptance,
            R,
            _accept_ordinary[
                Self.K,
                Self.records,
                Self.addresses,
                Self.chunks,
                Self.observers,
                R,
            ],
        ](construction, request^)

    def complete[
        R: HasMemory
    ](
        self,
        construction: EffectConstruction[PreparedClusterStoreError, R],
        var completion: CompletedReply[Self.K, EncodedBytes],
    ) -> Effect[StoreCompletion, PreparedClusterStoreError, R]:
        return self._transact[
            CompletedReply[Self.K, EncodedBytes],
            StoreCompletion,
            R,
            _complete_ordinary[
                Self.K,
                Self.records,
                Self.addresses,
                Self.chunks,
                Self.observers,
                R,
            ],
        ](construction, completion^)

    def save_chunk[
        R: HasMemory
    ](
        self,
        construction: EffectConstruction[PreparedClusterStoreError, R],
        var token: ClaimToken[Self.K],
        var chunk: SavedChunk[EncodedBytes],
        now: Int,
    ) -> Effect[StoreMutation, PreparedClusterStoreError, R]:
        return self._transact[
            _Chunk[Self.K],
            StoreMutation,
            R,
            _save_ordinary[
                Self.K,
                Self.records,
                Self.addresses,
                Self.chunks,
                Self.observers,
                R,
            ],
        ](construction, _Chunk(token^, chunk^, now))

    def acknowledge_chunk[
        R: HasMemory
    ](
        self,
        construction: EffectConstruction[PreparedClusterStoreError, R],
        var address: ClusterAddress[Self.K],
        var request: Self.K,
        var observer: Self.K,
        sequence: ChunkSequence,
    ) -> Effect[StoreMutation, PreparedClusterStoreError, R]:
        return self._transact[
            _ChunkAck[Self.K],
            StoreMutation,
            R,
            _ack_chunk[
                Self.K,
                Self.records,
                Self.addresses,
                Self.chunks,
                Self.observers,
                R,
            ],
        ](
            construction,
            _ChunkAck(_Cursor(address^, request^, observer^), sequence),
        )

    def acknowledge_reply[
        R: HasMemory
    ](
        self,
        construction: EffectConstruction[PreparedClusterStoreError, R],
        var address: ClusterAddress[Self.K],
        var request: Self.K,
        var observer: Self.K,
    ) -> Effect[StoreMutation, PreparedClusterStoreError, R]:
        return self._transact[
            _Cursor[Self.K],
            StoreMutation,
            R,
            _ack_reply[
                Self.K,
                Self.records,
                Self.addresses,
                Self.chunks,
                Self.observers,
                R,
            ],
        ](construction, _Cursor(address^, request^, observer^))

    def detach_observer[
        R: HasMemory
    ](
        self,
        construction: EffectConstruction[PreparedClusterStoreError, R],
        var address: ClusterAddress[Self.K],
        var request: Self.K,
        var observer: Self.K,
    ) -> Effect[Bool, PreparedClusterStoreError, R]:
        return self._transact[
            _Cursor[Self.K],
            Bool,
            R,
            _detach[
                Self.K,
                Self.records,
                Self.addresses,
                Self.chunks,
                Self.observers,
                R,
            ],
        ](construction, _Cursor(address^, request^, observer^))

    def cleanup[
        R: HasMemory
    ](
        self,
        construction: EffectConstruction[PreparedClusterStoreError, R],
        now: Int,
    ) -> Effect[Int, PreparedClusterStoreError, R]:
        return self._transact[
            Int,
            Int,
            R,
            _cleanup[
                Self.K,
                Self.records,
                Self.addresses,
                Self.chunks,
                Self.observers,
                R,
            ],
        ](construction, now)

    def claim[
        R: HasMemory
    ](
        self,
        construction: EffectConstruction[PreparedClusterStoreError, R],
        var options: ClaimOptions[Self.K],
    ) -> Effect[
        OrdinaryClaims[Self.K, EncodedBytes, Self.records],
        PreparedClusterStoreError,
        R,
    ]:
        return self._transact[
            ClaimOptions[Self.K],
            OrdinaryClaims[Self.K, EncodedBytes, Self.records],
            R,
            _claim_ordinary[
                Self.K,
                Self.records,
                Self.addresses,
                Self.chunks,
                Self.observers,
                R,
            ],
        ](construction, options^)

    def observe[
        R: HasMemory
    ](
        self,
        construction: EffectConstruction[PreparedClusterStoreError, R],
        var address: ClusterAddress[Self.K],
        var request: Self.K,
        var observer: Self.K,
        after: Optional[ChunkSequence],
    ) -> Effect[
        StoreObservation[EncodedBytes, Self.chunks],
        PreparedClusterStoreError,
        R,
    ]:
        return self._transact[
            _Observe[Self.K],
            StoreObservation[EncodedBytes, Self.chunks],
            R,
            _observe_ordinary[
                Self.K,
                Self.records,
                Self.addresses,
                Self.chunks,
                Self.observers,
                R,
            ],
        ](construction, _Observe(address^, request^, observer^, after))
