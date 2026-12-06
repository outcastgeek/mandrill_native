"""Fixed regional stream inventories and the prepared journal's single gate."""
from std.utils.lock import BlockingSpinLock
from ...memory.storage import PoolLease
from ...memory.buffer import PreparedValues
from ..types import JournalStream, EventId
from .prepared_types import PreparedJournalEntry


@fieldwise_init
struct IdentityRecord(Movable):
    var id: EventId
    var sequence: UInt64
    var compacted: Bool


@fieldwise_init
struct PreparedStream(Movable):
    var entries: PreparedValues[PreparedJournalEntry]
    var identities: PreparedValues[IdentityRecord]
    var tombstones: Int
    var cursor: UInt64
    var first_available: UInt64

    def id_position(self, id: EventId) -> Int:
        for index in range(len(self.identities)):
            if self.identities.as_span()[index].id == id:
                return index
        return -1

    def entry_position(self, sequence: UInt64) -> Int:
        for index in range(len(self.entries)):
            if self.entries.as_span()[index].sequence == sequence:
                return index
        return -1


@fieldwise_init
struct StreamRecord(Movable):
    var key: JournalStream
    var stream: PoolLease[PreparedStream]


struct PreparedState(Movable):
    var gate: BlockingSpinLock
    var streams: PreparedValues[StreamRecord]

    def __init__(out self, var streams: PreparedValues[StreamRecord]):
        self.gate = BlockingSpinLock()
        self.streams = streams^

    def stream_position(self, key: JournalStream) -> Int:
        for index in range(len(self.streams)):
            if self.streams.as_span()[index].key.equals(key):
                return index
        return -1
