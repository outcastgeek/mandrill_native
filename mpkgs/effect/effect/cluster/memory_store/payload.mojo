"""Exclusive prepared payloads retain their originating store through publication."""
from std.utils import Variant
from ...memory.storage import (
    MemoryError,
    PreparedMemory,
    Reservation,
    SharedErasedLease,
)
from ...encoding.bytes import PreparedBytes, ByteBuffer, SharedPreparedBytes
from ...core.encoded import EncodedBytes, EncodedValue
from ..types import ClusterError, ClusterAddress, AcceptancePolicy


struct PreparedClusterStoreError(Movable):
    var _arm: Variant[ClusterError, MemoryError]

    def __init__(out self, var arm: Variant[ClusterError, MemoryError]):
        self._arm = arm^

    @staticmethod
    def store(error: ClusterError) -> Self:
        var physical = error.memory_failure()
        if physical:
            return Self(physical.take())
        return Self(error)

    @staticmethod
    def memory(error: MemoryError) -> Self:
        return Self(error.copy())

    def is_memory(self) -> Bool:
        return self._arm.isa[MemoryError]()

    def is_store(self) -> Bool:
        return self._arm.isa[ClusterError]()

    def take_memory(deinit self) raises Self -> MemoryError:
        if not self.is_memory():
            raise self^
        return self._arm^.unwrap[MemoryError]()

    def take_store(deinit self) raises Self -> ClusterError:
        if not self.is_store():
            raise self^
        return self._arm^.unwrap[ClusterError]()

    def into_parts(deinit self) -> Variant[ClusterError, MemoryError]:
        return self._arm^


@fieldwise_init
struct PreparedAcceptedRequest[K: EncodedValue](Movable):
    var address: ClusterAddress[Self.K]
    var identity: Self.K
    var idempotency_key: Optional[EncodedBytes]
    var accepted_at: Int
    var policy: AcceptancePolicy

    def into_parts(
        deinit self,
    ) -> Tuple[
        ClusterAddress[Self.K],
        Self.K,
        Optional[EncodedBytes],
        Int,
        AcceptancePolicy,
    ]:
        return (
            self.address^,
            self.identity^,
            self.idempotency_key^,
            self.accepted_at,
            self.policy,
        )


@fieldwise_init
struct PreparedClusterPayloadReservation(Movable):
    var bytes: PreparedBytes
    var owner: SharedErasedLease
    var _store_identity: Int
    var publication: Reservation[PreparedBytes]

    @staticmethod
    def new(
        var bytes: PreparedBytes,
        var owner: SharedErasedLease,
        store_identity: Int,
        controls: PreparedMemory,
    ) raises MemoryError -> Self:
        # Admission precedes the user's encoder, including the immutable header.
        var publication = controls.reserve[PreparedBytes]()
        return Self(bytes^, owner^, store_identity, publication^)

    def store_identity(self) -> Int:
        return self._store_identity

    def capacity(self) -> Int:
        return self.bytes.capacity()

    def extend(mut self, input: Span[mut=False, UInt8, _]) raises MemoryError:
        self.bytes.extend(input)

    def extend_from_slice(
        mut self, input: Span[mut=False, UInt8, _]
    ) raises MemoryError:
        self.extend(input)

    def buffer_mut(ref self) -> ref[self] ByteBuffer:
        # Construction only accepts a real pool checkout, never an empty cell.
        return Pointer[ByteBuffer, origin_of(self)](
            unsafe_from_address=self.bytes._slot.value().address()
        )[]

    def into_encoded(deinit self) -> EncodedBytes:
        var value = self.publication^.initialize(self.bytes^).share()
        return EncodedBytes(SharedPreparedBytes(unsafe_bytes=value^))


from ...memory.storage import PoolLease
from ..types import StoreObservation, SavedReply, SavedChunk


struct PreparedClusterObservationRow[chunks: Int](Movable):
    var value: Optional[StoreObservation[EncodedBytes, Self.chunks]]

    def __init__(out self):
        self.value = None


@fieldwise_init
struct PreparedClusterObservation[chunks: Int](Movable):
    var row: PoolLease[PreparedClusterObservationRow[Self.chunks]]

    def __deinit__(deinit self):
        # Drop retained snapshot bytes before making this row available again.
        self.row.value().value = None
        _ = self.row^

    def count(self) -> Int:
        return self.row.value().value.value().count

    def disposition(self) -> Int:
        return self.row.value().value.value().disposition

    def reply(ref self) -> ref[self] Optional[SavedReply[EncodedBytes]]:
        return Pointer[Optional[SavedReply[EncodedBytes]], origin_of(self)](
            unsafe_from_address=Int(
                Pointer(to=self.row.value().value.value().reply)
            )
        )[]

    def into_reply(deinit self) -> Optional[SavedReply[EncodedBytes]]:
        var observation = self.row.value().value.take()
        return observation^.into_reply()
