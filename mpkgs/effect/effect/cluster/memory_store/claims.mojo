"""Affine claim pages retain request bytes and prior prepared reply history."""
from ...core.encoded import EncodedValue, EncodedBytes
from ...memory.storage import PoolLease
from ...memory.buffer import PreparedValues
from ..types import ClaimToken, SavedChunk


@fieldwise_init
struct PooledClusterClaim[K: EncodedValue](Movable):
    """Owns a funded history page, unlike the fixed-batch provider record."""

    var token: ClaimToken[Self.K]
    var payload: EncodedBytes
    var accepted_at: Int
    var history: PoolLease[PreparedValues[SavedChunk[EncodedBytes]]]

    def __deinit__(deinit self):
        while len(self.history.value()):
            _ = self.history.value().pop()
        _ = self.history^
        _ = self.token^
        _ = self.payload^

    def chunks(
        ref self,
    ) -> Span[
        mut=False,
        SavedChunk[EncodedBytes],
        PreparedValues[SavedChunk[EncodedBytes]]._InteriorOrigin[
            origin_of(self.history)
        ],
    ]:
        return self.history.value().as_span()

    def into_parts(
        deinit self,
    ) -> Tuple[
        ClaimToken[Self.K],
        EncodedBytes,
        Int,
        PoolLease[PreparedValues[SavedChunk[EncodedBytes]]],
    ]:
        return self.token^, self.payload^, self.accepted_at, self.history^


@fieldwise_init
struct PooledClusterClaims[K: EncodedValue](Movable, Sized):
    """Affine pool page; its lease is returned when the page is destroyed."""

    var row: PoolLease[PreparedValues[PooledClusterClaim[Self.K]]]

    def __deinit__(deinit self):
        while len(self.row.value()):
            _ = self.row.value().pop()
        _ = self.row^

    def __len__(self) -> Int:
        return len(self.row.value())

    def as_slice(
        ref self,
    ) -> Span[
        mut=False,
        PooledClusterClaim[Self.K],
        PreparedValues[PooledClusterClaim[Self.K]]._InteriorOrigin[
            origin_of(self.row)
        ],
    ]:
        return self.row.value().as_span()

    def pop_front(mut self) -> Optional[PooledClusterClaim[Self.K]]:
        if not len(self.row.value()):
            return None
        var values = self.row.value()._unsafe_ptr()
        var first = values.unsafe_take_pointee()
        for index in range(1, len(self.row.value())):
            values.unsafe_offset(index - 1).unsafe_write(
                values.unsafe_offset(index).unsafe_take_pointee()
            )
        self.row.value()._unsafe_length -= 1
        return first^


# Compatibility imports retain the existing prepared-store API.
comptime PreparedClusterClaim[K: EncodedValue] = PooledClusterClaim[K]
comptime PreparedClusterClaims[K: EncodedValue] = PooledClusterClaims[K]
