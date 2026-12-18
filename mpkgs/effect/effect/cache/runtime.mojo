"""Canonical cache identities, entry settlement, and scoped runtime state."""
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from std.runtime._asyncrt import create_task
from std.builtin._coroutine import _suspend_async
from ..runtime.wake import _schedule_resume
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.computation import Effect, EffectConstruction, HasMemory
from ..core.outcome import (
    Outcome,
    FailureReason,
    Defect,
    LibraryDefect,
    Finalization,
    Refusal,
    ProviderFailure,
    Interrupted,
    CleanupRecord,
)
from ..memory.storage import (
    PreparedMemory,
    SharedSlot,
    WeakSlot,
    PoolLease,
    Reservation,
    MemoryError,
    _checked_add,
)
from ..memory.cleanup import PreparedCleanupReservation, PreparedCleanupConfig
from ..runtime.cancellation import Cancellation, LoaderCancellation
from ..runtime.poll import RunContext
from ..time.schedule import Duration, HasClock
from ..runtime.max_cpu import HasMAXTaskProvider
from ..scope.owner import HasScope
from ..pool.resource import PoolEndStatus
import effect.cache.construction as _construction
import effect.cache.lifecycle as _lifecycle
from .shared import SharedValue, Cell, CellLease, PreparedSharedValueReservation
from .prepared import PreparedCacheStorage, CacheKey
from .entry import EntryKey, IndexEntry
from .index import CacheRevision, CacheList, CacheIndex, PreparedCacheIndex
from .config import CacheConfig, CacheOptions, CacheLookup
from .lookup import (
    get as _get,
    get_observed as _get_observed,
    get_prepared as _get_prepared,
    try_get as _try_get,
    try_get_prepared as _try_get_prepared,
)
from .policy import CachePolicy, CacheAdmission, CacheTtl
from .prepared_outcome import OutcomeStorage
from .errors import CacheMemoryMapper, PreparedCacheRefusals
from .notification import CacheNotification, CacheRegistration
from .driver import CacheDriver, CacheLoadReservation


comptime SharedOutcome[
    A: Movable & Deinitable, E: Movable & Deinitable
] = Outcome[SharedValue[A], FailureReason[SharedValue[E]]]


@fieldwise_init
struct EntryState[A: Movable & Deinitable, E: Movable & Deinitable](Movable):
    var outcome: Optional[SharedOutcome[Self.A, Self.E]]
    var expires: Optional[Duration]
    var invalidated: Bool
    var retiring: Bool
    var observed: Bool
    var diagnostic: Optional[PoolLease[NoneType]]


struct Entry[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](Movable, UnsafeAuditedCapture):
    var key: EntryKey[Self.K]
    var gate: BlockingSpinLock
    var state: EntryState[Self.A, Self.E]
    var outcome_storage: Optional[OutcomeStorage[Self.A, Self.E]]
    var produced: Optional[Outcome[Self.A, FailureReason[Self.E]]]
    var produced_ready: Bool
    var provisional_loss: Optional[Defect]
    var shared_failure: Optional[FailureReason[SharedValue[Self.E]]]
    var submission: Int
    var changed: CacheNotification
    var cancellation: Cancellation
    var load: Optional[CacheLoadReservation[Self.K, Self.A, Self.E]]
    var load_checked_out: Bool
    var load_terminal: Bool
    var retirement_fallback: Optional[
        Reservation[CleanupRecord[SharedValue[Self.E]]]
    ]
    var diagnostic_backup: Optional[IndexEntry[Self]]

    comptime Pending = 0
    comptime Accepted = 1
    comptime Finished = 2

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()

    def __init__(
        out self,
        var key: EntryKey[Self.K],
        var outcome_storage: OutcomeStorage[Self.A, Self.E],
        var changed: CacheNotification,
        var cancellation: Cancellation,
        var diagnostic: Optional[PoolLease[NoneType]] = None,
        var retirement_fallback: Optional[
            Reservation[CleanupRecord[SharedValue[Self.E]]]
        ] = None,
    ):
        self.key = key^
        self.gate = BlockingSpinLock()
        self.state = EntryState[Self.A, Self.E](
            None, None, False, False, False, diagnostic^
        )
        self.outcome_storage = outcome_storage^
        self.produced = None
        self.produced_ready = False
        self.provisional_loss = None
        self.shared_failure = None
        self.submission = Self.Pending
        self.changed = changed^
        self.cancellation = cancellation^
        self.load = None
        self.load_checked_out = False
        self.load_terminal = False
        self.retirement_fallback = retirement_fallback^
        self.diagnostic_backup = None

    def invalidate_association(self):
        # SAFETY: self retains this stable entry throughout the gated mutation.
        var cell = Pointer[Self, MutUnsafeUntrackedOrigin](
            unsafe_from_address=Int(Pointer(to=self))
        )
        with BlockingScopedLock(cell[].gate):
            cell[].state.invalidated = True
        _ = self

    def is_invalidated(self) -> Bool:
        # SAFETY: self retains the entry; its gate serializes metadata access.
        var cell = Pointer[Self, MutUnsafeUntrackedOrigin](
            unsafe_from_address=Int(Pointer(to=self))
        )
        var invalidated: Bool
        with BlockingScopedLock(cell[].gate):
            invalidated = cell[].state.invalidated
        _ = self
        return invalidated


@fieldwise_init
struct Diagnostic[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](Movable, UnsafeAuditedCapture):
    var entry: IndexEntry[Entry[Self.K, Self.A, Self.E]]
    var permit: Optional[PoolLease[NoneType]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()

    def take_parts(
        deinit self,
    ) -> Tuple[
        IndexEntry[Entry[Self.K, Self.A, Self.E]], Optional[PoolLease[NoneType]]
    ]:
        return self.entry^, self.permit^


@fieldwise_init
struct RetirementReservation[E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var cleanup: PreparedCleanupReservation[SharedValue[Self.E]]
    var notification: CacheRegistration

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()

    def take_parts(
        deinit self,
    ) -> Tuple[
        PreparedCleanupReservation[SharedValue[Self.E]], CacheRegistration
    ]:
        return self.cleanup^, self.notification^


struct CacheShutdown[E: Movable & Deinitable](Movable):
    var code: Int
    var outcome: Optional[Outcome[NoneType, FailureReason[SharedValue[Self.E]]]]
    comptime Open = 0
    comptime Closing = 1
    comptime Closed = 2

    def __init__(out self):
        self.code = Self.Open
        self.outcome = None


@fieldwise_init
struct CacheState[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](Movable):
    var closed: Bool
    var revision: CacheRevision
    var retained: CacheIndex[Entry[Self.K, Self.A, Self.E]]
    var active: CacheIndex[Entry[Self.K, Self.A, Self.E]]
    var diagnostics: CacheList[Diagnostic[Self.K, Self.A, Self.E]]
    var shutdown: CacheShutdown[Self.E]
    var shutdown_index: CacheIndex[Entry[Self.K, Self.A, Self.E]]
    var shutdown_retirement: Optional[RetirementReservation[Self.E]]
    var owner_loss: Optional[Defect]

    def advance_revision(mut self):
        self.revision = self.revision.next()
        if self.revision.exhausted:
            self.closed = True

    def reserve_ordinary_producer(mut self) raises MemoryError:
        var outstanding = _checked_add(len(self.active), 1)
        self.active.try_reserve_additional(1)
        self.diagnostics.try_reserve_additional(outstanding)
        self.shutdown_index.try_reserve_additional(outstanding)


@fieldwise_init
struct _CacheInner[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](Movable, UnsafeAuditedCapture):
    var gate: BlockingSpinLock
    var state: CacheState[Self.K, Self.A, Self.E]
    var changed: CacheNotification
    var framed_closed: CacheNotification
    var parent: LoaderCancellation
    var config: CachePolicy[Self.K, Self.E]
    var options: CacheOptions[Self.A, Self.E]
    var driver: CacheDriver[Self.K, Self.A, Self.E]
    var controls: PreparedMemory
    var prepared_index: Optional[
        PreparedCacheIndex[
            Entry[Self.K, Self.A, Self.E], Diagnostic[Self.K, Self.A, Self.E]
        ]
    ]
    var storage: Optional[
        PreparedCacheStorage[
            Self.K,
            Self.A,
            Self.E,
            Entry[Self.K, Self.A, Self.E],
            Diagnostic[Self.K, Self.A, Self.E],
        ]
    ]
    var independent: Bool
    var outcome_cleanup: Optional[PreparedCleanupConfig[SharedValue[Self.E]]]
    var memory_mapper: CacheMemoryMapper[Self.E]
    var refusals: Optional[PreparedCacheRefusals[Self.E]]
    var active_limit: Optional[UInt]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()


@fieldwise_init
struct Cache[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](Movable, UnsafeAuditedCapture):
    var _unsafe_inner: SharedSlot[_CacheInner[Self.K, Self.A, Self.E]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()

    @staticmethod
    def make[
        Services: HasMemory & HasClock & HasMAXTaskProvider & Deinitable,
        BusinessR: HasMemory & Deinitable,
        R: HasMemory & HasScope,
        Load: def(Self.K) -> Effect[Self.A, Self.E, BusinessR],
        make_services: def(R) thin raises MemoryError -> Services,
        make_business: def(Services) thin raises MemoryError -> BusinessR,
    ](
        var config: CacheConfig[Self.K, Self.E],
        var load: Load,
        mut construction: PreparedMemory,
    ) -> Effect[Self, SharedValue[Self.E], R] where (
        R.E == SharedValue[Self.E]
    ):
        return _construction.make[
            Self.K,
            Self.A,
            Self.E,
            Services,
            BusinessR,
            R,
            Load,
            make_services,
            make_business,
        ](config^, load^, construction)

    @staticmethod
    def make_with_options[
        Services: HasMemory & HasClock & HasMAXTaskProvider & Deinitable,
        BusinessR: HasMemory & Deinitable,
        R: HasMemory & HasScope,
        Load: def(Self.K) -> Effect[Self.A, Self.E, BusinessR],
        make_services: def(R) thin raises MemoryError -> Services,
        make_business: def(Services) thin raises MemoryError -> BusinessR,
    ](
        var config: CacheConfig[Self.K, Self.E],
        var options: CacheOptions[Self.A, Self.E],
        var load: Load,
        mut construction: PreparedMemory,
    ) -> Effect[Self, SharedValue[Self.E], R] where (
        R.E == SharedValue[Self.E]
    ):
        return _construction.make_with_options[
            Self.K,
            Self.A,
            Self.E,
            Services,
            BusinessR,
            R,
            Load,
            make_services,
            make_business,
        ](config^, options^, load^, construction)

    @staticmethod
    def make_with_shared_key[
        Services: HasMemory & HasClock & HasMAXTaskProvider & Deinitable,
        BusinessR: HasMemory & Deinitable,
        R: HasMemory & HasScope,
        Load: def(var EntryKey[Self.K]) -> Effect[Self.A, Self.E, BusinessR],
        make_services: def(R) thin raises MemoryError -> Services,
        make_business: def(Services) thin raises MemoryError -> BusinessR,
    ](
        var config: CacheConfig[Self.K, Self.E],
        var options: CacheOptions[Self.A, Self.E],
        var load: Load,
        mut construction: PreparedMemory,
    ) -> Effect[Self, SharedValue[Self.E], R] where (
        R.E == SharedValue[Self.E]
    ):
        return _construction.make_with_shared_key[
            Self.K,
            Self.A,
            Self.E,
            Services,
            BusinessR,
            R,
            Load,
            make_services,
            make_business,
        ](config^, options^, load^, construction)

    @staticmethod
    def make_with_storage[
        Services: HasMemory & HasClock & HasMAXTaskProvider & Deinitable,
        BusinessR: HasMemory & Deinitable,
        R: HasMemory & HasScope,
        Load: def(var EntryKey[Self.K]) -> Effect[Self.A, Self.E, BusinessR],
        make_services: def(R) thin raises MemoryError -> Services,
        make_business: def(Services) thin raises MemoryError -> BusinessR,
    ](
        var config: CacheConfig[Self.K, Self.E],
        var options: CacheOptions[Self.A, Self.E],
        var load: Load,
        mut construction: PreparedMemory,
    ) -> Effect[Self, SharedValue[Self.E], R] where (
        R.E == SharedValue[Self.E]
    ):
        return _construction.make_with_storage[
            Self.K,
            Self.A,
            Self.E,
            Services,
            BusinessR,
            R,
            Load,
            make_services,
            make_business,
        ](config^, options^, load^, construction)

    @staticmethod
    def make_borrowed_with_storage[
        Services: HasMemory & HasClock & HasMAXTaskProvider & Deinitable,
        BusinessR: HasMemory & Deinitable,
        R: HasMemory & HasScope,
        Load: def(Self.K) -> Effect[Self.A, Self.E, BusinessR],
        make_services: def(R) thin raises MemoryError -> Services,
        make_business: def(Services) thin raises MemoryError -> BusinessR,
    ](
        var config: CacheConfig[Self.K, Self.E],
        var options: CacheOptions[Self.A, Self.E],
        var load: Load,
        mut construction: PreparedMemory,
    ) -> Effect[Self, SharedValue[Self.E], R] where (
        R.E == SharedValue[Self.E]
    ):
        return _construction.make_borrowed_with_storage[
            Self.K,
            Self.A,
            Self.E,
            Services,
            BusinessR,
            R,
            Load,
            make_services,
            make_business,
        ](config^, options^, load^, construction)

    @staticmethod
    def make_borrowed_with_storage[
        Services: HasMemory & HasClock & HasMAXTaskProvider & Deinitable,
        BusinessR: HasMemory & Deinitable,
        R: HasMemory & HasScope,
        Load: def(Self.K) -> Effect[Self.A, Self.E, BusinessR],
        make_services: def(R) thin raises MemoryError -> Services,
        make_business: def(Services) thin raises MemoryError -> BusinessR,
    ](
        var config: CachePolicy[Self.K, Self.E],
        var options: CacheOptions[Self.A, Self.E],
        var load: Load,
        mut construction: PreparedMemory,
    ) -> Effect[Self, SharedValue[Self.E], R] where (
        R.E == SharedValue[Self.E]
    ):
        return _construction.make_borrowed_with_storage[
            Self.K,
            Self.A,
            Self.E,
            Services,
            BusinessR,
            R,
            Load,
            make_services,
            make_business,
        ](config^, options^, load^, construction)

    @staticmethod
    def make_with_storage[
        Services: HasMemory & HasClock & HasMAXTaskProvider & Deinitable,
        BusinessR: HasMemory & Deinitable,
        R: HasMemory & HasScope,
        Load: def(var EntryKey[Self.K]) -> Effect[Self.A, Self.E, BusinessR],
        make_services: def(R) thin raises MemoryError -> Services,
        make_business: def(Services) thin raises MemoryError -> BusinessR,
    ](
        var config: CacheConfig[Self.K, Self.E],
        var options: CacheOptions[Self.A, Self.E],
        var load: Load,
        construction: EffectConstruction[SharedValue[Self.E], R],
    ) -> Effect[Self, SharedValue[Self.E], R] where (
        R.E == SharedValue[Self.E]
    ):
        return _construction.make_with_storage[
            Self.K,
            Self.A,
            Self.E,
            Services,
            BusinessR,
            R,
            Load,
            make_services,
            make_business,
        ](config^, options^, load^, construction)

    @staticmethod
    def make_borrowed_with_storage[
        Services: HasMemory & HasClock & HasMAXTaskProvider & Deinitable,
        BusinessR: HasMemory & Deinitable,
        R: HasMemory & HasScope,
        Load: def(Self.K) -> Effect[Self.A, Self.E, BusinessR],
        make_services: def(R) thin raises MemoryError -> Services,
        make_business: def(Services) thin raises MemoryError -> BusinessR,
    ](
        var config: CacheConfig[Self.K, Self.E],
        var options: CacheOptions[Self.A, Self.E],
        var load: Load,
        construction: EffectConstruction[SharedValue[Self.E], R],
    ) -> Effect[Self, SharedValue[Self.E], R] where (
        R.E == SharedValue[Self.E]
    ):
        return _construction.make_borrowed_with_storage[
            Self.K,
            Self.A,
            Self.E,
            Services,
            BusinessR,
            R,
            Load,
            make_services,
            make_business,
        ](config^, options^, load^, construction)

    @staticmethod
    def make_borrowed_with_storage[
        Services: HasMemory & HasClock & HasMAXTaskProvider & Deinitable,
        BusinessR: HasMemory & Deinitable,
        R: HasMemory & HasScope,
        Load: def(Self.K) -> Effect[Self.A, Self.E, BusinessR],
        make_services: def(R) thin raises MemoryError -> Services,
        make_business: def(Services) thin raises MemoryError -> BusinessR,
    ](
        var config: CachePolicy[Self.K, Self.E],
        var options: CacheOptions[Self.A, Self.E],
        var load: Load,
        construction: EffectConstruction[SharedValue[Self.E], R],
    ) -> Effect[Self, SharedValue[Self.E], R] where (
        R.E == SharedValue[Self.E]
    ):
        return _construction.make_borrowed_with_storage[
            Self.K,
            Self.A,
            Self.E,
            Services,
            BusinessR,
            R,
            Load,
            make_services,
            make_business,
        ](config^, options^, load^, construction)

    @staticmethod
    def make_with_prepared_index[
        Services: HasMemory & HasClock & HasMAXTaskProvider & Deinitable,
        BusinessR: HasMemory & Deinitable,
        R: HasMemory & HasScope,
        Load: def(var EntryKey[Self.K]) -> Effect[Self.A, Self.E, BusinessR],
        make_services: def(R) thin raises MemoryError -> Services,
        make_business: def(Services) thin raises MemoryError -> BusinessR,
    ](
        var config: CacheConfig[Self.K, Self.E],
        var options: CacheOptions[Self.A, Self.E],
        var index: PreparedCacheIndex[
            Entry[Self.K, Self.A, Self.E], Diagnostic[Self.K, Self.A, Self.E]
        ],
        var mapper: CacheMemoryMapper[Self.E],
        var load: Load,
        mut construction: PreparedMemory,
    ) -> Effect[Self, SharedValue[Self.E], R] where (
        R.E == SharedValue[Self.E]
    ):
        return _construction.make_with_prepared_index[
            Self.K,
            Self.A,
            Self.E,
            Services,
            BusinessR,
            R,
            Load,
            make_services,
            make_business,
        ](config^, options^, index^, mapper^, load^, construction)

    @staticmethod
    def make_prepared[
        Services: HasMemory & HasClock & HasMAXTaskProvider & Deinitable,
        BusinessR: HasMemory & Deinitable,
        R: HasMemory & HasScope,
        Load: def(var CacheKey[Self.K]) -> Effect[Self.A, Self.E, BusinessR],
        make_services: def(R) thin raises MemoryError -> Services,
        make_business: def(Services) thin raises MemoryError -> BusinessR,
    ](
        var config: CacheConfig[Self.K, Self.E],
        var options: CacheOptions[Self.A, Self.E],
        var storage: PreparedCacheStorage[
            Self.K,
            Self.A,
            Self.E,
            Entry[Self.K, Self.A, Self.E],
            Diagnostic[Self.K, Self.A, Self.E],
        ],
        var mapper: CacheMemoryMapper[Self.E],
        var load: Load,
        mut construction: PreparedMemory,
    ) -> Effect[Self, SharedValue[Self.E], R] where (
        R.E == SharedValue[Self.E]
    ):
        return _construction.make_prepared[
            Self.K,
            Self.A,
            Self.E,
            Services,
            BusinessR,
            R,
            Load,
            make_services,
            make_business,
        ](config^, options^, storage^, mapper^, load^, construction)

    @staticmethod
    def make_with_prepared_index[
        Services: HasMemory & HasClock & HasMAXTaskProvider & Deinitable,
        BusinessR: HasMemory & Deinitable,
        R: HasMemory & HasScope,
        Load: def(var EntryKey[Self.K]) -> Effect[Self.A, Self.E, BusinessR],
        make_services: def(R) thin raises MemoryError -> Services,
        make_business: def(Services) thin raises MemoryError -> BusinessR,
        Mapper: def(MemoryError) -> Self.E,
    ](
        var config: CacheConfig[Self.K, Self.E],
        var options: CacheOptions[Self.A, Self.E],
        var index: PreparedCacheIndex[
            Entry[Self.K, Self.A, Self.E], Diagnostic[Self.K, Self.A, Self.E]
        ],
        var on_error: Mapper,
        var load: Load,
        mut construction: PreparedMemory,
    ) -> Effect[Self, SharedValue[Self.E], R] where (
        R.E == SharedValue[Self.E]
    ):
        return _construction.make_with_prepared_index[
            Self.K,
            Self.A,
            Self.E,
            Services,
            BusinessR,
            R,
            Load,
            make_services,
            make_business,
            Mapper,
        ](config^, options^, index^, on_error^, load^, construction)

    @staticmethod
    def make_prepared[
        Services: HasMemory & HasClock & HasMAXTaskProvider & Deinitable,
        BusinessR: HasMemory & Deinitable,
        R: HasMemory & HasScope,
        Load: def(var CacheKey[Self.K]) -> Effect[Self.A, Self.E, BusinessR],
        make_services: def(R) thin raises MemoryError -> Services,
        make_business: def(Services) thin raises MemoryError -> BusinessR,
        Mapper: def(MemoryError) -> Self.E,
    ](
        var config: CacheConfig[Self.K, Self.E],
        var options: CacheOptions[Self.A, Self.E],
        var storage: PreparedCacheStorage[
            Self.K,
            Self.A,
            Self.E,
            Entry[Self.K, Self.A, Self.E],
            Diagnostic[Self.K, Self.A, Self.E],
        ],
        var on_capacity: Mapper,
        var load: Load,
        mut construction: PreparedMemory,
    ) -> Effect[Self, SharedValue[Self.E], R] where (
        R.E == SharedValue[Self.E]
    ):
        return _construction.make_prepared[
            Self.K,
            Self.A,
            Self.E,
            Services,
            BusinessR,
            R,
            Load,
            make_services,
            make_business,
            Mapper,
        ](config^, options^, storage^, on_capacity^, load^, construction)

    @staticmethod
    def make_prepared_with_refusals[
        Services: HasMemory & HasClock & HasMAXTaskProvider & Deinitable,
        BusinessR: HasMemory & Deinitable,
        R: HasMemory & HasScope,
        Load: def(var CacheKey[Self.K]) -> Effect[Self.A, Self.E, BusinessR],
        make_services: def(R) thin raises MemoryError -> Services,
        make_business: def(Services) thin raises MemoryError -> BusinessR,
    ](
        var config: CacheConfig[Self.K, Self.E],
        var options: CacheOptions[Self.A, Self.E],
        var storage: PreparedCacheStorage[
            Self.K,
            Self.A,
            Self.E,
            Entry[Self.K, Self.A, Self.E],
            Diagnostic[Self.K, Self.A, Self.E],
        ],
        var refusals: PreparedCacheRefusals[Self.E],
        var load: Load,
        mut construction: PreparedMemory,
    ) -> Effect[Self, SharedValue[Self.E], R] where (
        R.E == SharedValue[Self.E]
    ):
        return _construction.make_prepared_with_refusals[
            Self.K,
            Self.A,
            Self.E,
            Services,
            BusinessR,
            R,
            Load,
            make_services,
            make_business,
        ](config^, options^, storage^, refusals^, load^, construction)

    @staticmethod
    def make_prepared_independent[
        Services: HasMemory & HasClock & HasMAXTaskProvider & Deinitable,
        BusinessR: HasMemory & Deinitable,
        R: HasMemory & HasScope,
        Load: def(var CacheKey[Self.K]) -> Effect[Self.A, Self.E, BusinessR],
        make_services: def(R) thin raises MemoryError -> Services,
        make_business: def(Services) thin raises MemoryError -> BusinessR,
    ](
        var admission: CacheAdmission[Self.E],
        var storage: PreparedCacheStorage[
            Self.K,
            Self.A,
            Self.E,
            Entry[Self.K, Self.A, Self.E],
            Diagnostic[Self.K, Self.A, Self.E],
        ],
        var refusals: PreparedCacheRefusals[Self.E],
        var load: Load,
        mut construction: PreparedMemory,
    ) -> Effect[Self, SharedValue[Self.E], R] where (
        R.E == SharedValue[Self.E]
    ):
        return _construction.make_prepared_independent[
            Self.K,
            Self.A,
            Self.E,
            Services,
            BusinessR,
            R,
            Load,
            make_services,
            make_business,
        ](admission^, storage^, refusals^, load^, construction)

    @staticmethod
    def make_prepared_with_active_refusals[
        Services: HasMemory & HasClock & HasMAXTaskProvider & Deinitable,
        BusinessR: HasMemory & Deinitable,
        R: HasMemory & HasScope,
        Load: def(var CacheKey[Self.K]) -> Effect[Self.A, Self.E, BusinessR],
        make_services: def(R) thin raises MemoryError -> Services,
        make_business: def(Services) thin raises MemoryError -> BusinessR,
    ](
        var config: CacheConfig[Self.K, Self.E],
        var ttl: CacheTtl[Self.A, Self.E],
        active: UInt,
        var storage: PreparedCacheStorage[
            Self.K,
            Self.A,
            Self.E,
            Entry[Self.K, Self.A, Self.E],
            Diagnostic[Self.K, Self.A, Self.E],
        ],
        var refusals: PreparedCacheRefusals[Self.E],
        var load: Load,
        mut construction: PreparedMemory,
    ) -> Effect[Self, SharedValue[Self.E], R] where (
        R.E == SharedValue[Self.E]
    ):
        return _construction.make_prepared_with_active_refusals[
            Self.K,
            Self.A,
            Self.E,
            Services,
            BusinessR,
            R,
            Load,
            make_services,
            make_business,
        ](config^, ttl^, active, storage^, refusals^, load^, construction)

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._unsafe_inner.try_clone())

    def memory_mapper(self) raises MemoryError -> CacheMemoryMapper[Self.E]:
        return self._unsafe_inner.value().memory_mapper.try_clone()

    def is_closed(self) -> Bool:
        var inner = self._unsafe_inner._unsafe_mut_pointer()
        var closed: Bool
        with BlockingScopedLock(inner[].gate):
            closed = inner[].state.closed
        _ = self._unsafe_inner
        return closed

    def share_expected_error(
        self, var error: Self.E
    ) raises MemoryError -> SharedValue[Self.E]:
        var inner = self._unsafe_inner._unsafe_mut_pointer()
        if inner[].storage:
            return (
                inner[].storage.value().payloads.reserve_error().publish(error^)
            )
        return PreparedSharedValueReservation[Self.E](inner[].controls).publish(
            error^
        )

    def downgrade(
        self,
    ) raises MemoryError -> CacheWeakOwner[Self.K, Self.A, Self.E]:
        return CacheWeakOwner[Self.K, Self.A, Self.E](
            self._unsafe_inner.downgrade()
        )

    def get[
        R: HasMemory
    ](self, var key: Self.K, mut construction: PreparedMemory) -> Effect[
        SharedValue[Self.A], SharedValue[Self.E], R
    ]:
        return _get[Self.K, Self.A, Self.E, R](self, key^, construction)

    def get_observed[
        R: HasMemory
    ](self, var key: Self.K, mut construction: PreparedMemory) -> Effect[
        CacheLookup[Self.A], SharedValue[Self.E], R
    ]:
        return _get_observed[Self.K, Self.A, Self.E, R](
            self, key^, construction
        )

    def get_prepared[
        R: HasMemory
    ](
        self, var key: CacheKey[Self.K], mut construction: PreparedMemory
    ) -> Effect[SharedValue[Self.A], SharedValue[Self.E], R]:
        return _get_prepared[Self.K, Self.A, Self.E, R](
            self, key^, construction
        )

    def try_get[
        R: HasMemory
    ](self, var key: Self.K, mut construction: PreparedMemory) -> Effect[
        Optional[SharedValue[Self.A]], SharedValue[Self.E], R
    ]:
        return _try_get[Self.K, Self.A, Self.E, R](self, key^, construction)

    def try_get_prepared[
        R: HasMemory
    ](
        self, var key: CacheKey[Self.K], mut construction: PreparedMemory
    ) -> Effect[Optional[SharedValue[Self.A]], SharedValue[Self.E], R]:
        return _try_get_prepared[Self.K, Self.A, Self.E, R](
            self, key^, construction
        )

    def invalidate[
        R: HasMemory
    ](self, var key: Self.K, mut construction: PreparedMemory) -> Effect[
        NoneType, SharedValue[Self.E], R
    ]:
        return _lifecycle.invalidate[Self.K, Self.A, Self.E, R](
            self, key^, construction
        )

    def invalidate_prepared[
        R: HasMemory
    ](
        self, var key: CacheKey[Self.K], mut construction: PreparedMemory
    ) -> Effect[NoneType, SharedValue[Self.E], R]:
        return _lifecycle.invalidate_prepared[Self.K, Self.A, Self.E, R](
            self, key^, construction
        )

    def clear[
        R: HasMemory
    ](self, mut construction: PreparedMemory) -> Effect[
        NoneType, SharedValue[Self.E], R
    ]:
        return _lifecycle.clear[Self.K, Self.A, Self.E, R](self, construction)

    def set[
        R: HasMemory
    ](
        self,
        var key: Self.K,
        var value: Self.A,
        mut construction: PreparedMemory,
    ) -> Effect[NoneType, SharedValue[Self.E], R]:
        return _lifecycle.set[Self.K, Self.A, Self.E, R](
            self, key^, value^, construction
        )

    def shutdown[
        R: HasMemory
    ](self, mut construction: PreparedMemory) -> Effect[
        PoolEndStatus, SharedValue[Self.E], R
    ]:
        return _lifecycle.shutdown[Self.K, Self.A, Self.E, R](
            self, construction
        )

    def invalidate_matching[
        R: HasMemory
    ](
        self,
        var callbacks: _lifecycle.InvalidationCallbacks[Self.K, Self.A, Self.E],
        mut construction: PreparedMemory,
    ) -> Effect[NoneType, SharedValue[Self.E], R]:
        return _lifecycle.invalidate_matching[Self.K, Self.A, Self.E, R](
            self, callbacks^, construction
        )

    def invalidate_matching_committed[
        R: HasMemory
    ](
        self,
        var callbacks: _lifecycle.InvalidationCallbacks[Self.K, Self.A, Self.E],
        mut construction: PreparedMemory,
    ) -> Effect[NoneType, SharedValue[Self.E], R]:
        return _lifecycle.invalidate_matching_committed[
            Self.K, Self.A, Self.E, R
        ](self, callbacks^, construction)

    def index_error(
        self, error: MemoryError
    ) -> FailureReason[SharedValue[Self.E]]:
        if not self._unsafe_inner.value().memory_mapper.is_mapped():
            return FailureReason[SharedValue[Self.E]].defected(
                Defect.library(LibraryDefect.PreparedConstructionUnbound)
            )
        return self._unsafe_inner.value().memory_mapper.reason(error)

    def closed_error(self) -> FailureReason[SharedValue[Self.E]]:
        if self._unsafe_inner.value().independent:
            return self.index_error(MemoryError(MemoryError.Closed))
        return FailureReason[SharedValue[Self.E]].defected(
            Defect.library(LibraryDefect.CacheClosed)
        )

    def validate_key(
        self, key: EntryKey[Self.K]
    ) raises FailureReason[SharedValue[Self.E]]:
        var inner = self._unsafe_inner._unsafe_mut_pointer()
        if inner[].storage:
            if key.origin and inner[].storage.value().payloads.origin.same_cell(
                key.origin.value()
            ):
                return
        elif not key.origin:
            return
        raise self.index_error(MemoryError(MemoryError.UnsupportedRunContract))

    def snapshot_index(
        self, *, maintenance: Bool = False, allow_closed: Bool = False
    ) raises FailureReason[SharedValue[Self.E]] -> Tuple[
        CacheRevision, CacheIndex[Entry[Self.K, Self.A, Self.E]]
    ]:
        var inner = self._unsafe_inner._unsafe_mut_pointer()
        var snapshot: CacheIndex[Entry[Self.K, Self.A, Self.E]]
        var revision: CacheRevision
        var closed: Bool
        try:
            if inner[].prepared_index:
                if maintenance:
                    snapshot = (
                        inner[].prepared_index.value().reserve_maintenance()
                    )
                else:
                    snapshot = inner[].prepared_index.value().reserve()
            else:
                snapshot = CacheIndex[Entry[Self.K, Self.A, Self.E]](
                    inner[].controls
                )
            with BlockingScopedLock(inner[].gate):
                closed = (
                    inner[].state.closed and not allow_closed
                ) or inner[].state.revision.exhausted
                revision = inner[].state.revision
                if not closed:
                    var count = len(inner[].state.retained)
                    if maintenance:
                        count = _checked_add(count, len(inner[].state.active))
                        count = _checked_add(
                            count, len(inner[].state.diagnostics)
                        )
                    snapshot.try_reserve_additional(count)
                    for index in range(len(inner[].state.retained)):
                        snapshot.push_reserved(
                            inner[].state.retained.get(index).try_clone()
                        )
                    if maintenance:
                        for index in range(len(inner[].state.active)):
                            snapshot.push_reserved(
                                inner[].state.active.get(index).try_clone()
                            )
                        for index in range(len(inner[].state.diagnostics)):
                            snapshot.push_reserved(
                                inner[]
                                .state.diagnostics.get(index)
                                .entry.try_clone()
                            )
        except error:
            var now_closed: Bool
            with BlockingScopedLock(inner[].gate):
                now_closed = not allow_closed and inner[].state.closed
            if now_closed:
                raise self.closed_error()
            raise self.index_error(error)
        if closed:
            raise self.closed_error()
        return revision, snapshot^

    def reserve_retired_diagnostics(
        self,
    ) raises MemoryError -> CacheList[Diagnostic[Self.K, Self.A, Self.E]]:
        var inner = self._unsafe_inner._unsafe_mut_pointer()
        if inner[].prepared_index:
            return inner[].prepared_index.value().reserve_diagnostics()
        return CacheList[Diagnostic[Self.K, Self.A, Self.E]](inner[].controls)

    def _reserve_entry(
        self,
    ) raises MemoryError -> CellLease[Entry[Self.K, Self.A, Self.E]]:
        var context = RunContext()
        return self._reserve_entry(context)

    def _reserve_entry(
        self, context: RunContext
    ) raises MemoryError -> CellLease[Entry[Self.K, Self.A, Self.E]]:
        var inner = self._unsafe_inner._unsafe_mut_pointer()
        if inner[].storage:
            return inner[].storage.value().payloads.reserve_entry()
        if case .some(ref frames) = context._work_frames:
            return CellLease[Entry[Self.K, Self.A, Self.E]](
                frames.reserve[Entry[Self.K, Self.A, Self.E]]()
            )
        return CellLease[Entry[Self.K, Self.A, Self.E]](
            inner[].controls.reserve[Entry[Self.K, Self.A, Self.E]]()
        )

    def _reserve_outcome(
        self, *, success_only: Bool = False
    ) raises MemoryError -> OutcomeStorage[Self.A, Self.E]:
        var context = RunContext()
        return self._reserve_outcome(context, success_only=success_only)

    def _reserve_outcome(
        self, context: RunContext, *, success_only: Bool = False
    ) raises MemoryError -> OutcomeStorage[Self.A, Self.E]:
        var inner = self._unsafe_inner._unsafe_mut_pointer()
        if inner[].storage:
            if success_only:
                return inner[].storage.value().payloads.reserve_success()
            return inner[].storage.value().payloads.reserve_outcome()
        if not success_only:
            if case .some(ref frames) = context._work_frames:
                var controls = context.cleanup_memory(inner[].controls)
                return OutcomeStorage[Self.A, Self.E].reserve_regional(
                    frames, inner[].outcome_cleanup, controls
                )
        return OutcomeStorage[Self.A, Self.E].reserve_ordinary(inner[].controls)

    def _entry_notification(self) raises MemoryError -> CacheNotification:
        var inner = self._unsafe_inner._unsafe_mut_pointer()
        if inner[].storage:
            return inner[].storage.value().payloads.changed.try_clone()
        return CacheNotification.ordinary(inner[].controls)

    def _entry_cancellation(self) raises MemoryError -> Cancellation:
        return self._unsafe_inner.value().parent.child()

    def _own_replacement_key(
        self, var key: Self.K
    ) raises MemoryError -> EntryKey[Self.K]:
        var inner = self._unsafe_inner._unsafe_mut_pointer()
        if inner[].storage:
            var lease = inner[].storage.value().payloads.reserve_key()
            return (
                inner[]
                .storage.value()
                .payloads.publish_key(lease^, key^)
                .into_entry_key()
            )
        return EntryKey[Self.K].prepare(inner[].controls, key^)

    def _own_maintenance_key(
        self, var key: Self.K
    ) raises MemoryError -> EntryKey[Self.K]:
        var inner = self._unsafe_inner._unsafe_mut_pointer()
        if inner[].storage:
            var lease = (
                inner[].storage.value().payloads.reserve_maintenance_key()
            )
            return (
                inner[]
                .storage.value()
                .payloads.publish_key(lease^, key^)
                .into_entry_key()
            )
        return EntryKey[Self.K].prepare(inner[].controls, key^)

    def _reserve_retirement(
        self,
    ) raises MemoryError -> RetirementReservation[Self.E]:
        var inner = self._unsafe_inner._unsafe_mut_pointer()
        var notification = inner[].changed.subscribe()
        var cleanup: PreparedCleanupReservation[SharedValue[Self.E]]
        if inner[].storage:
            cleanup = inner[].storage.value().payloads.reserve_retirement()
        else:
            cleanup = PreparedCleanupReservation[SharedValue[Self.E]](
                inner[].controls.reserve[CleanupRecord[SharedValue[Self.E]]]()
            )
        return RetirementReservation[Self.E](cleanup^, notification^)

    def prepare_key(
        self, var key: Self.K
    ) raises Tuple[MemoryError, Self.K] -> CacheKey[Self.K]:
        var inner = self._unsafe_inner._unsafe_mut_pointer()
        if not inner[].storage:
            raise (MemoryError(MemoryError.UnsupportedRunContract), key^)
        var lease: CellLease[Self.K]
        var origin: Cell[UInt8]
        try:
            lease = inner[].storage.value().payloads.reserve_key()
            origin = inner[].storage.value().payloads.origin.try_clone()
        except error:
            raise (error^, key^)
        return CacheKey[Self.K](lease^.publish(key^), origin^)

    def _retire_completed(self, mut context: RunContext) raises MemoryError:
        """Retire terminal native receipts from a nonworker observation path."""
        var inner = self._unsafe_inner._unsafe_mut_pointer()
        var index = 0
        while True:
            var candidate: Optional[
                IndexEntry[Entry[Self.K, Self.A, Self.E]]
            ] = None
            with BlockingScopedLock(inner[].gate):
                if index < len(inner[].state.active):
                    candidate = inner[].state.active.get(index).try_clone()
            if not candidate:
                break
            var cell = candidate.value()._unsafe_mut_pointer()
            var task: Optional[
                CacheLoadReservation[Self.K, Self.A, Self.E]
            ] = None
            var terminal = False
            with BlockingScopedLock(cell[].gate):
                if cell[].load and not cell[].load_checked_out:
                    task = cell[].load.take()
                    cell[].load_checked_out = True
                elif not cell[].load_checked_out:
                    terminal = Bool(cell[].state.outcome)
            if task:
                terminal = task.value().poll(context)
                with BlockingScopedLock(cell[].gate):
                    if not terminal and not cell[].load_terminal:
                        cell[].load = task.take()
                _ = task^
                with BlockingScopedLock(cell[].gate):
                    cell[].load_checked_out = False
            var removed: Optional[
                IndexEntry[Entry[Self.K, Self.A, Self.E]]
            ] = None
            if terminal:
                with BlockingScopedLock(inner[].gate):
                    for position in range(len(inner[].state.active)):
                        if (
                            inner[]
                            .state.active.get(position)
                            .same_entry(candidate.value())
                        ):
                            removed = inner[].state.active.remove(position)
                            inner[].state.advance_revision()
                            break
                inner[].changed.notify_all()
            if not removed:
                index += 1
        _ = self._unsafe_inner


@fieldwise_init
struct CacheWeakOwner[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](Movable, UnsafeAuditedCapture):
    """Non-owning Cache identity; distinct from the identity-keyed WeakCache."""

    var _unsafe_inner: WeakSlot[_CacheInner[Self.K, Self.A, Self.E]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._unsafe_inner.try_clone())

    def upgrade(
        self,
    ) raises MemoryError -> Optional[Cache[Self.K, Self.A, Self.E]]:
        if case .some(var owner) = self._unsafe_inner.upgrade():
            return Cache[Self.K, Self.A, Self.E](owner^)
        return None

    def into_cache(deinit self) -> Optional[Cache[Self.K, Self.A, Self.E]]:
        if case .some(var owner) = self._unsafe_inner^.into_shared():
            return Cache[Self.K, Self.A, Self.E](owner^)
        return None


comptime WeakCache[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
] = CacheWeakOwner[K, A, E]


def _publish_settlement[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](
    entry: IndexEntry[Entry[K, A, E]],
    owner: Optional[Cache[K, A, E]],
    var outcome: SharedOutcome[A, E],
    keep: Bool,
    expires: Optional[Duration],
):
    var cell = entry._unsafe_mut_pointer()
    var pending: Optional[SharedOutcome[A, E]] = outcome^
    var permit: Optional[PoolLease[NoneType]] = None
    var released: Optional[IndexEntry[Entry[K, A, E]]] = None
    var discarded: Optional[IndexEntry[Entry[K, A, E]]] = None
    var published = False
    var backup: Optional[IndexEntry[Entry[K, A, E]]] = None
    if owner:
        var inner = owner.value()._unsafe_inner._unsafe_mut_pointer()
        with BlockingScopedLock(inner[].gate):
            var invalidated = False
            var diagnostic = False
            with BlockingScopedLock(cell[].gate):
                if not cell[].state.outcome:
                    diagnostic = (
                        not inner[].independent
                        and not cell[].state.retiring
                        and not cell[].state.observed
                        and pending.value().visit(
                            lambda (value: SharedValue[A]) -> Bool: False,
                            lambda (
                                reason: FailureReason[SharedValue[E]]
                            ) -> Bool: reason._arm.isa[
                                Finalization[SharedValue[E]]
                            ](),
                        )
                    )
                    cell[].state.outcome = pending.take()
                    cell[].state.expires = expires
                    invalidated = cell[].state.invalidated
                    if cell[].state.diagnostic:
                        permit = cell[].state.diagnostic.take()
                    if cell[].diagnostic_backup:
                        backup = cell[].diagnostic_backup.take()
                    published = True
            if published:
                for index in range(len(inner[].state.active)):
                    if inner[].state.active.get(index).same_entry(entry):
                        released = inner[].state.active.remove(index)
                        break
                if diagnostic:
                    if released:
                        inner[].state.diagnostics.push_reserved(
                            Diagnostic[K, A, E](released.take(), permit^)
                        )
                        permit = None
                    elif backup:
                        inner[].state.diagnostics.push_reserved(
                            Diagnostic[K, A, E](backup.take(), permit^)
                        )
                        permit = None
                var maximum = inner[].config.capacity.maximum()
                var remove_current = (
                    not keep
                    or invalidated
                    or inner[].state.closed
                    or (maximum and maximum.value() == 0)
                )
                var position: Optional[Int] = None
                if remove_current:
                    for index in range(len(inner[].state.retained)):
                        if inner[].state.retained.get(index).same_entry(entry):
                            position = index
                            break
                elif maximum:
                    var completed = UInt(0)
                    var oldest: Optional[Int] = None
                    for index in range(len(inner[].state.retained)):
                        var candidate = (
                            inner[]
                            .state.retained.get(index)
                            ._unsafe_mut_pointer()
                        )
                        with BlockingScopedLock(candidate[].gate):
                            if candidate[].state.outcome:
                                completed += 1
                                if not oldest:
                                    oldest = index
                    if completed > maximum.value():
                        position = oldest
                if position:
                    discarded = inner[].state.retained.remove(position.value())
                inner[].state.advance_revision()
        if published:
            _ = discarded^
            _ = released^
            _ = permit^
            cell[].cancellation.unlink()
            cell[].changed.notify_all()
            inner[].changed.notify_all()
    else:
        with BlockingScopedLock(cell[].gate):
            if not cell[].state.outcome:
                cell[].state.outcome = pending.take()
                cell[].state.expires = expires
                if cell[].state.diagnostic:
                    permit = cell[].state.diagnostic.take()
                if cell[].diagnostic_backup:
                    backup = cell[].diagnostic_backup.take()
                published = True
        if published:
            _ = permit^
            cell[].cancellation.unlink()
            cell[].changed.notify_all()
    _ = entry
    _ = backup^


def _produce_entry[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](entry: IndexEntry[Entry[K, A, E]], var outcome: Outcome[A, FailureReason[E]]):
    var cell = entry._unsafe_mut_pointer()
    var previous: Optional[Outcome[A, FailureReason[E]]] = None
    with BlockingScopedLock(cell[].gate):
        if cell[].submission != Entry[K, A, E].Finished:
            if cell[].produced:
                previous = cell[].produced.take()
            cell[].produced = outcome^
            cell[].produced_ready = False
    _ = previous^
    _ = entry


def _complete_produced_entry[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](entry: IndexEntry[Entry[K, A, E]], owner: CacheWeakOwner[K, A, E]):
    var cell = entry._unsafe_mut_pointer()
    var produced: Optional[Outcome[A, FailureReason[E]]] = None
    with BlockingScopedLock(cell[].gate):
        if cell[].produced:
            produced = cell[].produced.take()
    if produced:
        _complete_entry(entry, owner, produced.take())
    else:
        _complete_shared_failure(
            entry,
            owner,
            FailureReason[SharedValue[E]].defected(
                Defect.library(LibraryDefect.MissingInterpreterOutcome)
            ),
        )
    _ = entry


def _settle_entry[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](
    entry: IndexEntry[Entry[K, A, E]],
    owner: CacheWeakOwner[K, A, E],
    var original: Outcome[A, FailureReason[E]],
):
    var retained: Optional[Cache[K, A, E]] = None
    var ttl_failure: Optional[Defect] = None
    try:
        retained = owner.upgrade()
    except error:
        ttl_failure = Defect.from_memory(error)
    var keep = False
    var expires: Optional[Duration] = None
    if retained and not ttl_failure:
        var inner = retained.value()._unsafe_inner._unsafe_mut_pointer()
        keep = original.visit(
            lambda (value: A) -> Bool: True,
            lambda (reason: FailureReason[E]) {inner} -> Bool: reason.visit(
                lambda (error: E) {inner} -> Bool: inner[].config.cache_failure(
                    error
                ),
                lambda (refusal: Refusal) -> Bool: False,
                lambda () -> Bool: False,
                lambda (provider: ProviderFailure) -> Bool: False,
                lambda (defect: Defect) -> Bool: False,
                lambda (details: Finalization[E]) -> Bool: False,
            ),
        )
        if keep:
            var ttl: Optional[Duration] = None
            try:
                ttl = inner[].options.ttl.select(original).take()
            except defect:
                ttl_failure = defect^
                keep = False
            if ttl:
                try:
                    expires = inner[].driver.now().checked_add(ttl.value())
                except error:
                    ttl_failure = Defect.library(
                        LibraryDefect.ClockDeadlineOverflow
                    )
                    keep = False
    var storage: Optional[OutcomeStorage[A, E]] = None
    var cell = entry._unsafe_mut_pointer()
    with BlockingScopedLock(cell[].gate):
        if cell[].outcome_storage:
            storage = cell[].outcome_storage.take()
    if storage:
        var outcome = storage.take().publish(original^, ttl_failure^)
        _publish_settlement(entry, retained, outcome^, keep, expires)
    _ = entry


def _complete_entry[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](
    entry: IndexEntry[Entry[K, A, E]],
    owner: CacheWeakOwner[K, A, E],
    var outcome: Outcome[A, FailureReason[E]],
):
    var cell = entry._unsafe_mut_pointer()
    var accepted = False
    var discarded: Optional[Outcome[A, FailureReason[E]]] = None
    var pending: Optional[Outcome[A, FailureReason[E]]] = outcome^
    with BlockingScopedLock(cell[].gate):
        if cell[].submission == Entry[K, A, E].Pending:
            cell[].produced = pending.take()
            cell[].produced_ready = True
        elif cell[].submission == Entry[K, A, E].Accepted:
            cell[].submission = Entry[K, A, E].Finished
            accepted = True
            if cell[].produced:
                discarded = cell[].produced.take()
    _ = discarded^
    if accepted:
        _settle_entry(entry, owner, pending.take())
    _ = entry


def _complete_shared_failure[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](
    entry: IndexEntry[Entry[K, A, E]],
    owner: CacheWeakOwner[K, A, E],
    var reason: FailureReason[SharedValue[E]],
):
    var cell = entry._unsafe_mut_pointer()
    # The unit wrapper can be cancelled after the business graph completed.
    # A stored result is Ready; only actual provider/driver loss replaces it.
    if reason._arm.isa[Interrupted]():
        var produced: Optional[Outcome[A, FailureReason[E]]] = None
        with BlockingScopedLock(cell[].gate):
            if cell[].produced:
                produced = cell[].produced.take()
                cell[].produced_ready = False
        if produced:
            _complete_entry(entry, owner, produced.take())
            return
    var accepted = False
    var discarded: Optional[Outcome[A, FailureReason[E]]] = None
    var pending: Optional[FailureReason[SharedValue[E]]] = reason^
    with BlockingScopedLock(cell[].gate):
        if cell[].submission == Entry[K, A, E].Pending:
            cell[].shared_failure = pending.take()
        elif cell[].submission == Entry[K, A, E].Accepted:
            cell[].submission = Entry[K, A, E].Finished
            accepted = True
            if cell[].produced:
                discarded = cell[].produced.take()
            cell[].produced_ready = False
    _ = discarded^
    if accepted:
        var retained: Optional[Cache[K, A, E]] = None
        try:
            retained = owner.upgrade()
        except error:
            _ = error^
        _publish_settlement(
            entry,
            retained,
            SharedOutcome[A, E].failure(pending.take()),
            False,
            None,
        )
    _ = entry


def _accept_entry[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](entry: IndexEntry[Entry[K, A, E]], owner: CacheWeakOwner[K, A, E]):
    var produced: Optional[Outcome[A, FailureReason[E]]] = None
    var failure: Optional[FailureReason[SharedValue[E]]] = None
    var cell = entry._unsafe_mut_pointer()
    with BlockingScopedLock(cell[].gate):
        if cell[].submission == Entry[K, A, E].Pending:
            cell[].submission = Entry[K, A, E].Accepted
            if cell[].shared_failure:
                failure = cell[].shared_failure.take()
            # A terminal failure resolves the stored raw result itself:
            # interruption preserves it, while provider loss discards it.
            if cell[].produced and cell[].produced_ready and not failure:
                produced = cell[].produced.take()
    if failure:
        _complete_shared_failure(entry, owner, failure.take())
    elif produced:
        _complete_entry(entry, owner, produced.take())
    _ = entry


def _refuse_entry[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](
    entry: IndexEntry[Entry[K, A, E]],
    owner: CacheWeakOwner[K, A, E],
    var reason: FailureReason[SharedValue[E]],
):
    var cell = entry._unsafe_mut_pointer()
    var refused = False
    var produced: Optional[Outcome[A, FailureReason[E]]] = None
    var pending_failure: Optional[FailureReason[SharedValue[E]]] = None
    with BlockingScopedLock(cell[].gate):
        if cell[].submission != Entry[K, A, E].Finished:
            cell[].submission = Entry[K, A, E].Finished
            if cell[].produced:
                produced = cell[].produced.take()
            if cell[].shared_failure:
                pending_failure = cell[].shared_failure.take()
            refused = True
    if refused:
        var retained: Optional[Cache[K, A, E]] = None
        try:
            retained = owner.upgrade()
        except error:
            _ = error^
        _publish_settlement(
            entry, retained, SharedOutcome[A, E].failure(reason^), False, None
        )
    _ = produced^
    _ = pending_failure^
    _ = entry


def _lose_entry[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](
    entry: IndexEntry[Entry[K, A, E]],
    owner: CacheWeakOwner[K, A, E],
    var defect: Defect,
):
    _complete_shared_failure(
        entry, owner, FailureReason[SharedValue[E]].defected(defect^)
    )


__async def _cooperative_join_entry[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](
    entry: IndexEntry[Entry[K, A, E]],
    mut receipt: Optional[CacheLoadReservation[K, A, E]],
) -> NoneType:
    var cell = entry._unsafe_mut_pointer()
    while True:
        var loaned: Bool
        with BlockingScopedLock(cell[].gate):
            loaned = cell[].load_checked_out
            if not loaned and cell[].load:
                receipt = cell[].load.take()
                cell[].load_checked_out = True
        if not loaned:
            break
        _suspend_async(_schedule_resume)
    _ = entry
    return None


def _join_entry[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](entry: IndexEntry[Entry[K, A, E]], *, cancel: Bool = True):
    """Join the original accepted receipt through a local native task.

    The entry stays lexically borrowed until Task.wait returns. A concurrent
    checkout must return before this task can transfer that receipt to its caller.
    This explicit Task.wait boundary may block the calling thread.
    """
    if cancel:
        _ = entry._unsafe_mut_pointer()[].cancellation.request()
    var receipt: Optional[CacheLoadReservation[K, A, E]] = None
    var cell = entry._unsafe_mut_pointer()
    var loaned: Bool
    with BlockingScopedLock(cell[].gate):
        loaned = cell[].load_checked_out
        if not loaned and cell[].load:
            receipt = cell[].load.take()
            cell[].load_checked_out = True
    if loaned:
        var task = create_task(_cooperative_join_entry(entry, receipt))
        _ = task.wait()
    if receipt:
        if cancel:
            receipt.value().cancel()
        # The checkout helper has returned: native join runs on this explicit
        # synchronous caller, never inside that helper's async poll loop.
        receipt.value().join()
        with BlockingScopedLock(cell[].gate):
            cell[].load_checked_out = False
        _ = receipt.take()
    _ = entry


def _retire_entry_terminal[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](entry: IndexEntry[Entry[K, A, E]], owner: Optional[Cache[K, A, E]]):
    """Release only the receipt proven terminal by its offworker notice."""
    var cell = entry._unsafe_mut_pointer()
    var removed: Optional[IndexEntry[Entry[K, A, E]]] = None
    if owner:
        var inner = owner.value()._unsafe_inner._unsafe_mut_pointer()
        with BlockingScopedLock(inner[].gate):
            for index in range(len(inner[].state.active)):
                if inner[].state.active.get(index).same_entry(entry):
                    removed = inner[].state.active.remove(index)
                    inner[].state.advance_revision()
                    break
    var task: Optional[CacheLoadReservation[K, A, E]] = None
    with BlockingScopedLock(cell[].gate):
        cell[].load_terminal = True
        if cell[].load and not cell[].load_checked_out:
            task = cell[].load.take()
    _ = task^
    _ = removed^
    if owner:
        owner.value()._unsafe_inner._unsafe_mut_pointer()[].changed.notify_all()
    cell[].changed.notify_all()
    _ = entry
