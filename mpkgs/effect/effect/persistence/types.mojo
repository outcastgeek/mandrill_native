"""Encoded persistence records retain their actual prepared byte owners."""
from ..encoding.bytes import SharedPreparedBytes
from ..time.duration import UtcMillis
from ..memory.storage import MemoryError
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..memory.storage import PreparedMemory
from ..memory.buffer import PreparedValues
from ..core.outcome import Outcome
from std.utils import Variant
from .errors import PersistenceError, PersistenceMutation


@fieldwise_init
struct _UnboundedStore(ImplicitlyCopyable):
    pass


struct _BoundedStore(ImplicitlyCopyable):
    var limit: Int

    def __init__(out self, limit: Int) raises MemoryError:
        if limit <= 0:
            raise MemoryError(MemoryError.InvalidRange, limit, 0)
        self.limit = limit


struct StoreCapacity(ImplicitlyCopyable):
    """An explicit optional logical record bound, independent of R admission."""

    var _limit: Optional[Int]
    comptime Case = Variant[_UnboundedStore, _BoundedStore]

    def __init__(out self, *, var value: Self.Case):
        self._limit = value[_BoundedStore].limit if value.isa[
            _BoundedStore
        ]() else None

    @staticmethod
    def unbounded() -> Self:
        return Self(value=Self.Case(_UnboundedStore()))

    @staticmethod
    def bounded(limit: Int) raises MemoryError -> Self:
        return Self(value=Self.Case(_BoundedStore(limit)))

    def limit(self) -> Optional[Int]:
        return self._limit


@fieldwise_init
struct _CapacityExceeded(ImplicitlyCopyable):
    pass


@fieldwise_init
struct _RevisionOverflow(ImplicitlyCopyable):
    pass


@fieldwise_init
struct _InputConsumed(ImplicitlyCopyable):
    pass


struct MemoryStoreError(Copyable, Movable, Writable):
    comptime Case = Variant[
        _CapacityExceeded, _RevisionOverflow, _InputConsumed
    ]
    var _case: Self.Case

    def __init__(out self, *, var value: Self.Case):
        self._case = value^

    def __init__(out self, *, copy: Self):
        self._case = copy._case.copy()

    @staticmethod
    def capacity_exceeded() -> Self:
        return Self(value=Self.Case(_CapacityExceeded()))

    @staticmethod
    def revision_overflow() -> Self:
        return Self(value=Self.Case(_RevisionOverflow()))

    @staticmethod
    def input_consumed() -> Self:
        return Self(value=Self.Case(_InputConsumed()))

    def is_capacity_exceeded(self) -> Bool:
        return self._case.isa[_CapacityExceeded]()

    def is_revision_overflow(self) -> Bool:
        return self._case.isa[_RevisionOverflow]()

    def is_input_consumed(self) -> Bool:
        return self._case.isa[_InputConsumed]()


struct StoreError(ImplicitlyCopyable, Movable, Writable):
    comptime CapacityExceeded = 1
    comptime RevisionOverflow = 2
    comptime InputConsumed = 3
    comptime InvalidRequest = 4
    comptime MemoryRefused = 5
    var code: Int
    var memory_code: Int
    var requested: Int
    var available: Int

    def __init__(
        out self,
        code: Int,
        memory_code: Int = 0,
        requested: Int = 0,
        available: Int = 0,
    ):
        self.code = code
        self.memory_code = memory_code
        self.requested = requested
        self.available = available

    @staticmethod
    def memory(error: MemoryError) -> Self:
        return Self(
            Self.MemoryRefused, error.code, error.requested, error.available
        )


@fieldwise_init
struct StoreRevisionError(ImplicitlyCopyable, Writable):
    """The recorded revision is zero; absence uses Optional instead."""

    pass


struct StoreRevision(Equatable, ImplicitlyCopyable, Movable):
    """A recorded revision is positive; None represents absence."""

    var _value: UInt64

    def __init__(out self, value: UInt64) raises StoreError:
        if value == 0:
            raise StoreError(StoreError.InvalidRequest)
        self._value = value

    def value(self) -> UInt64:
        return self._value

    @staticmethod
    def from_recorded(value: UInt64) raises StoreRevisionError -> Self:
        if value == 0:
            raise StoreRevisionError()
        try:
            return Self(value)
        except:
            raise StoreRevisionError()

    def __eq__(self, other: Self) -> Bool:
        return self._value == other._value


@fieldwise_init
struct StoredValue(Movable, UnsafeAuditedCapture):
    var bytes: SharedPreparedBytes
    var expires_at: Optional[UtcMillis]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[SharedPreparedBytes]()
        require_owned_capture[UtcMillis]()

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.bytes.try_clone(), self.expires_at.copy())

    def expired(self, now: UtcMillis) -> Bool:
        if case .some(deadline) = self.expires_at:
            return now.value() >= deadline.value()
        return False


@fieldwise_init
struct StoreEntry(Movable, UnsafeAuditedCapture):
    var value: StoredValue
    var revision: StoreRevision

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[StoredValue]()
        require_owned_capture[StoreRevision]()

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.value.try_clone(), self.revision)


@fieldwise_init
struct _MissingRead(Movable):
    pass


@fieldwise_init
struct _ExpiredRead(Movable):
    var entry: StoreEntry

    def take(deinit self) -> StoreEntry:
        return self.entry^


@fieldwise_init
struct _FoundRead(Movable):
    var entry: StoreEntry

    def take(deinit self) -> StoreEntry:
        return self.entry^


struct StoreRead(Movable, UnsafeAuditedCapture):
    comptime Missing = 0
    comptime Expired = 1
    comptime Found = 2
    var kind: Int
    var entry: Optional[StoreEntry]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[StoreEntry]()

    comptime Case = Variant[_MissingRead, _ExpiredRead, _FoundRead]

    def __init__(out self, *, var value: Self.Case):
        if value.isa[_MissingRead]():
            self.kind = Self.Missing
            self.entry = None
        elif value.isa[_ExpiredRead]():
            self.kind = Self.Expired
            self.entry = value^.unwrap[_ExpiredRead]().take()
        else:
            self.kind = Self.Found
            self.entry = value^.unwrap[_FoundRead]().take()

    @staticmethod
    def missing() -> Self:
        return Self(value=Self.Case(_MissingRead()))

    @staticmethod
    def expired(var entry: StoreEntry) -> Self:
        return Self(value=Self.Case(_ExpiredRead(entry^)))

    @staticmethod
    def found(var entry: StoreEntry) -> Self:
        return Self(value=Self.Case(_FoundRead(entry^)))

    def is_missing(self) -> Bool:
        return self.kind == Self.Missing

    def is_expired(self) -> Bool:
        return self.kind == Self.Expired

    def is_found(self) -> Bool:
        return self.kind == Self.Found


@fieldwise_init
struct _Written(ImplicitlyCopyable):
    var revision: StoreRevision


@fieldwise_init
struct _Conflict(ImplicitlyCopyable):
    var revision: Optional[StoreRevision]


struct CompareExchange(Copyable, Movable, UnsafeAuditedCapture):
    """Written has a positive revision; Conflict retains actual absence/revision.
    """

    var written: Bool
    var revision: Optional[StoreRevision]
    comptime Case = Variant[_Written, _Conflict]

    def __init__(out self, *, var value: Self.Case):
        self.written = value.isa[_Written]()
        if self.written:
            self.revision = value[_Written].revision
        else:
            self.revision = value[_Conflict].revision

    def __init__(out self, *, copy: Self):
        self.written = copy.written
        self.revision = copy.revision

    @staticmethod
    def written_at(revision: StoreRevision) -> Self:
        return Self(value=Self.Case(_Written(revision)))

    @staticmethod
    def conflict(actual: Optional[StoreRevision]) -> Self:
        return Self(value=Self.Case(_Conflict(actual)))

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[StoreRevision]()


struct StoreRequest(Movable, UnsafeAuditedCapture):
    """Ordinary operations do not contain conditional-write authority."""

    comptime Get = 1
    comptime Put = 2
    comptime Remove = 3
    comptime CleanupExpired = 4
    comptime GetMany = 5
    var command: Int
    var key: Optional[SharedPreparedBytes]
    var value: Optional[StoredValue]
    var now: UtcMillis
    var keys: Optional[PreparedValues[SharedPreparedBytes]]
    var output: Optional[PreparedMemory]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[SharedPreparedBytes]()
        require_owned_capture[StoredValue]()
        require_owned_capture[UtcMillis]()
        require_owned_capture[PreparedValues[SharedPreparedBytes]]()
        require_owned_capture[PreparedMemory]()

    def __init__(
        out self,
        command: Int,
        var key: Optional[SharedPreparedBytes] = None,
        var value: Optional[StoredValue] = None,
        now: UtcMillis = UtcMillis(0),
    ):
        self.command = command
        self.key = key^
        self.value = value^
        self.now = now
        self.keys = None
        self.output = None

    @staticmethod
    def get(var key: SharedPreparedBytes, now: UtcMillis) -> Self:
        return Self(Self.Get, key^, None, now)

    @staticmethod
    def put(var key: SharedPreparedBytes, var value: StoredValue) -> Self:
        return Self(Self.Put, key^, value^)

    @staticmethod
    def remove(var key: SharedPreparedBytes) -> Self:
        return Self(Self.Remove, key^)

    @staticmethod
    def cleanup_expired(now: UtcMillis) -> Self:
        return Self(Self.CleanupExpired, now=now)

    @staticmethod
    def get_many(
        var keys: PreparedValues[SharedPreparedBytes],
        now: UtcMillis,
        var output: PreparedMemory,
    ) -> Self:
        var result = Self(Self.GetMany, now=now)
        result.keys = keys^
        result.output = output^
        return result^


@fieldwise_init
struct CompareExchangeRequest(Movable, UnsafeAuditedCapture):
    var key: SharedPreparedBytes
    var expected: Optional[StoreRevision]
    var replacement: Optional[StoredValue]

    def _take_parts(
        deinit self,
    ) -> Tuple[
        SharedPreparedBytes, Optional[StoreRevision], Optional[StoredValue]
    ]:
        return self.key^, self.expected.copy(), self.replacement^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[SharedPreparedBytes]()
        require_owned_capture[StoreRevision]()
        require_owned_capture[StoredValue]()


@fieldwise_init
struct BatchReadItem[B: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var key: SharedPreparedBytes
    var result: Outcome[StoreRead, Self.B]

    def into_parts(
        deinit self,
    ) -> Tuple[SharedPreparedBytes, Outcome[StoreRead, Self.B]]:
        return self.key^, self.result^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[SharedPreparedBytes]()
        require_owned_capture[Outcome[StoreRead, Self.B]]()


struct StoreResponse[B: Movable & Deinitable = StoreError](
    Movable, UnsafeAuditedCapture
):
    """One operation response, retaining encoded reads and current revisions."""

    comptime Read = 1
    comptime Written = 2
    comptime Removed = 3
    comptime Cleaned = 4
    comptime Conditional = 5
    comptime Batch = 6
    var kind: Int
    var read: Optional[StoreRead]
    var revision: Optional[StoreRevision]
    var removed: Optional[StoreEntry]
    var count: Int
    var conditional: Optional[CompareExchange]
    var batch: Optional[PreparedValues[BatchReadItem[Self.B]]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[StoreRead]()
        require_owned_capture[StoreEntry]()
        require_owned_capture[StoreRevision]()
        require_owned_capture[CompareExchange]()
        require_owned_capture[BatchReadItem[Self.B]]()

    def __init__(
        out self,
        kind: Int,
        var read: Optional[StoreRead] = None,
        revision: Optional[StoreRevision] = None,
        var removed: Optional[StoreEntry] = None,
        count: Int = 0,
        var conditional: Optional[CompareExchange] = None,
        var batch: Optional[PreparedValues[BatchReadItem[Self.B]]] = None,
    ):
        self.kind = kind
        self.read = read^
        self.revision = revision.copy()
        self.removed = removed^
        self.count = count
        self.conditional = conditional^
        self.batch = batch^
