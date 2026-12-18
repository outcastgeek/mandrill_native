"""100% pure-Mojo `ReadThrough`, `DependentReadThrough`, `ScopedReadThrough`, and `ScopedDependentReadThrough`
caches backed directly by `mpkgs/effect` cache and concurrency engines (0 FFI hops, 0 raw spinlocks,
0 `MutUnsafeUntrackedOrigin` casts).

Mirrors `crates/effect_server_web/src/cache.rs`:
- `Retain` maps directly onto `effect.cache.CacheCapacity` (`disabled`, `coalescing` -> `no_retention`,
  `bounded(max_entries, ttl_ms)` -> `bounded(max_entries)` + `Duration`).
- `ScopedReadThrough[K, A, E]`: wraps `effect.cache.Cache` and `effect.cache.PreparedCacheStorage`.
- `ScopedDependentReadThrough[K, D, A, E]` & `ScopedPreparedDependentReadThrough[K, D, A, E]`:
  wrap `effect.cache.dependency.DependencyCache` and `PreparedDependencyCache` / `PreparedDependencyWriter`.
- `ReadThrough` & `DependentReadThrough`: direct regional string->bytes caches backed by
  `effect.concurrent.AtomicRef`, `effect.cache.index.CacheList` (real LRU `.touch()` / `.pop_front()`,
  infallible `.clear()`), `effect.cache.index.CacheRevision`, `effect.ProviderAdmission`
  (via `PreparedAdmissionError.visit`), and `effect.concurrent.Deferred` for genuine singleflight
  coalescing on `Retain.coalescing()` and `Retain.bounded(...)`!
"""

from std.collections.string import StringSpan
from std.memory import unsafe_memcpy
from effect import (
    AdmissionCapacity,
    AdmissionError,
    AtomicRef,
    Cache,
    CacheAdmission,
    CacheCapacity,
    CacheConfig,
    CacheLookup,
    CacheOptions,
    CachePolicy,
    CacheTtl,
    Defect,
    Deferred,
    DeferredError,
    DeferredWait,
    Duration,
    Effect,
    EffectConstruction,
    Exit,
    FailureReason,
    Finalization,
    HasClock,
    HasMAXTaskProvider,
    HasMemory,
    HasScope,
    MemoryError,
    Outcome,
    PendingOperation,
    PoolEndStatus,
    PreparedAdmissionPermit,
    PreparedCacheRefusals,
    PreparedCacheStorage,
    PreparedMemory,
    PreparedValues,
    ProviderAdmission,
    ProviderFailure,
    Refusal,
    RegionAllocation,
    RegionAllocator,
    RegionalText,
    RunContext,
    SharedExit,
    SharedValue,
)
from effect.cache.dependency import (
    DependencyCache,
    DependencyCacheCoalescingPolicy,
    DependencyCacheError,
    DependencyCachePolicy,
    DependencyValue,
    PreparedDependencyCache,
    PreparedDependencyPayloadIndex,
    PreparedDependencyPool,
    PreparedDependencyPolicy,
    PreparedDependencyWriter,
)
from effect.cache.entry import EntryKey
from effect.cache.index import CacheList, CacheRevision
from effect.cache.prepared import CacheKey
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from .errors import WebError

comptime RETENTION_DISABLED = UInt8(0)
comptime RETENTION_COALESCING = UInt8(1)
comptime RETENTION_BOUNDED = UInt8(2)


@fieldwise_init
struct Retain(Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture):
    """Explicit retention mode, entry ceiling, and optional positive TTL (0 = no TTL expiry).
    """

    var mode: UInt8
    var max_entries: Int
    var ttl_ms: Int64

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @staticmethod
    def disabled() -> Self:
        return Self(RETENTION_DISABLED, 0, Int64(0))

    @staticmethod
    def coalescing() -> Self:
        return Self(RETENTION_COALESCING, 0, Int64(0))

    @staticmethod
    def bounded(
        max_entries: Int, ttl_ms: Int64 = Int64(0)
    ) raises WebError -> Self:
        if max_entries <= 0:
            raise WebError.configuration(
                String("bounded Retain requires max_entries > 0")
            )
        if ttl_ms < Int64(0):
            raise WebError.configuration(
                String("Retain ttl_ms cannot be negative")
            )
        return Self(RETENTION_BOUNDED, max_entries, ttl_ms)

    def to_cache_capacity(self) raises WebError -> CacheCapacity:
        """Project `Retain` onto `effect.cache.CacheCapacity`."""
        if self.mode == RETENTION_BOUNDED:
            try:
                return CacheCapacity.bounded(UInt(self.max_entries))
            except mem_err:
                raise WebError.memory(mem_err)
        return CacheCapacity.no_retention()

    def to_duration(self) -> Optional[Duration]:
        """Project optional positive TTL in milliseconds onto `Optional[effect.Duration]`.
        """
        if self.ttl_ms > Int64(0):
            return Optional(Duration.from_milliseconds(UInt64(self.ttl_ms)))
        return None


# ---------------------------------------------------------------------------
# 1. Scoped Core Cache Facades Wrapping `effect.cache.Cache`,
#    `effect.cache.dependency.DependencyCache`, and `PreparedDependencyCache`
# ---------------------------------------------------------------------------


struct ScopedReadThrough[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
](Movable, UnsafeAuditedCapture):
    """Scoped read-through facade delegating directly to `effect.cache.Cache` & `PreparedCacheStorage`.
    """

    var _cache: Cache[Self.K, Self.A, Self.E]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()

    def __init__(out self, var cache: Cache[Self.K, Self.A, Self.E]):
        self._cache = cache^

    @staticmethod
    def _wrap_exit(
        cap: Int,
        var source: Exit[Cache[Self.K, Self.A, Self.E], SharedValue[Self.E]],
    ) -> Exit[Self, SharedValue[Self.E]]:
        _ = cap
        try:
            return Exit[Self, SharedValue[Self.E]].success(Self(source^.take()))
        except reason:
            return Exit[Self, SharedValue[Self.E]].failure(reason^)

    @staticmethod
    def scoped[
        Services: HasMemory & HasClock & HasMAXTaskProvider & Deinitable,
        BusinessR: HasMemory & Deinitable,
        R: HasMemory & HasScope,
        Load: def(var EntryKey[Self.K]) -> Effect[Self.A, Self.E, BusinessR],
        make_services: def(R) thin raises MemoryError -> Services,
        make_business: def(Services) thin raises MemoryError -> BusinessR,
    ](
        retain: Retain,
        max_active_loads: Int,
        key_equal: def(Self.K, Self.K) thin -> Bool,
        cache_failure: def(Self.E) thin -> Bool,
        on_full: def() thin -> Self.E,
        var load: Load,
        mut construction: PreparedMemory,
    ) raises WebError -> Effect[Self, SharedValue[Self.E], R] where (
        R.E == SharedValue[Self.E]
    ):
        """Construct a scoped `effect.cache.Cache` honoring `Retain` (`coalescing` or `bounded`).
        """
        if max_active_loads <= 0:
            raise WebError.configuration(
                String("ScopedReadThrough max_active_loads must be > 0")
            )
        var cap = retain.to_cache_capacity()
        var policy = CachePolicy[Self.K, Self.E].functions(
            cap, key_equal, cache_failure
        )
        var config = CacheConfig[Self.K, Self.E](policy^, retain.to_duration())
        var admission: CacheAdmission[Self.E]
        try:
            admission = CacheAdmission[Self.E].bounded(
                UInt(max_active_loads), on_full
            )
        except mem_err:
            raise WebError.memory(mem_err)
        var options = CacheOptions[Self.A, Self.E](
            CacheTtl[Self.A, Self.E].fixed(retain.to_duration()), admission^
        )
        var built = Cache[Self.K, Self.A, Self.E].make_with_shared_key[
            Services, BusinessR, R, Load, make_services, make_business
        ](config^, options^, load^, construction)
        return built^.fold_exit_with_unclassified[Int, Self, Self._wrap_exit](
            0, construction
        )

    @staticmethod
    def scoped_prepared[
        Services: HasMemory & HasClock & HasMAXTaskProvider & Deinitable,
        BusinessR: HasMemory & Deinitable,
        R: HasMemory & HasScope,
        Load: def(var CacheKey[Self.K]) -> Effect[Self.A, Self.E, BusinessR],
        make_services: def(R) thin raises MemoryError -> Services,
        make_business: def(Services) thin raises MemoryError -> BusinessR,
    ](
        retain: Retain,
        max_active_loads: Int,
        key_equal: def(Self.K, Self.K) thin -> Bool,
        cache_failure: def(Self.E) thin -> Bool,
        on_full: def() thin -> Self.E,
        var storage: PreparedCacheStorage[Self.K, Self.A, Self.E],
        var refusals: PreparedCacheRefusals[Self.E],
        var load: Load,
        mut construction: PreparedMemory,
    ) raises WebError -> Effect[Self, SharedValue[Self.E], R] where (
        R.E == SharedValue[Self.E]
    ):
        """Construct a pre-provisioned `effect.cache.Cache` over startup `PreparedCacheStorage`.
        """
        if max_active_loads <= 0:
            raise WebError.configuration(
                String("ScopedReadThrough max_active_loads must be > 0")
            )
        var admission: CacheAdmission[Self.E]
        try:
            admission = CacheAdmission[Self.E].bounded(
                UInt(max_active_loads), on_full
            )
        except mem_err:
            raise WebError.memory(mem_err)
        var built: Effect[Cache[Self.K, Self.A, Self.E], SharedValue[Self.E], R]
        if retain.mode == RETENTION_DISABLED:
            built = Cache[Self.K, Self.A, Self.E].make_prepared_independent[
                Services, BusinessR, R, Load, make_services, make_business
            ](admission^, storage^, refusals^, load^, construction)
        else:
            var cap = retain.to_cache_capacity()
            var policy = CachePolicy[Self.K, Self.E].functions(
                cap, key_equal, cache_failure
            )
            var config = CacheConfig[Self.K, Self.E](
                policy^, retain.to_duration()
            )
            var options = CacheOptions[Self.A, Self.E](
                CacheTtl[Self.A, Self.E].fixed(retain.to_duration()),
                admission^,
            )
            built = Cache[Self.K, Self.A, Self.E].make_prepared_with_refusals[
                Services, BusinessR, R, Load, make_services, make_business
            ](config^, options^, storage^, refusals^, load^, construction)
        return built^.fold_exit_with_unclassified[Int, Self, Self._wrap_exit](
            0, construction
        )

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._cache.try_clone())

    def get[
        R: HasMemory
    ](self, var key: Self.K, mut construction: PreparedMemory) -> Effect[
        SharedValue[Self.A], SharedValue[Self.E], R
    ]:
        return self._cache.get[R](key^, construction)

    def get_observed[
        R: HasMemory
    ](self, var key: Self.K, mut construction: PreparedMemory) -> Effect[
        CacheLookup[Self.A], SharedValue[Self.E], R
    ]:
        return self._cache.get_observed[R](key^, construction)

    def try_get[
        R: HasMemory
    ](self, var key: Self.K, mut construction: PreparedMemory) -> Effect[
        Optional[SharedValue[Self.A]], SharedValue[Self.E], R
    ]:
        return self._cache.try_get[R](key^, construction)

    def invalidate[
        R: HasMemory
    ](self, var key: Self.K, mut construction: PreparedMemory) -> Effect[
        NoneType, SharedValue[Self.E], R
    ]:
        return self._cache.invalidate[R](key^, construction)

    def clear[
        R: HasMemory
    ](self, mut construction: PreparedMemory) -> Effect[
        NoneType, SharedValue[Self.E], R
    ]:
        return self._cache.clear[R](construction)

    def shutdown[
        R: HasMemory
    ](self, mut construction: PreparedMemory) -> Effect[
        PoolEndStatus, SharedValue[Self.E], R
    ]:
        return self._cache.shutdown[R](construction)


struct ScopedDependentReadThrough[
    K: Movable & Deinitable,
    D: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
](Movable, UnsafeAuditedCapture):
    """Scoped dependency-tracked read-through facade backed directly by `effect.cache.dependency.DependencyCache`.
    """

    comptime Error = DependencyCacheError[Self.E]
    var _cache: DependencyCache[Self.K, Self.D, Self.A, Self.E]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()
        require_owned_capture[Self.D]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()

    def __init__(
        out self, var cache: DependencyCache[Self.K, Self.D, Self.A, Self.E]
    ):
        self._cache = cache^

    @staticmethod
    def _wrap_exit(
        cap: Int,
        var source: Exit[
            DependencyCache[Self.K, Self.D, Self.A, Self.E],
            SharedValue[Self.Error],
        ],
    ) -> Exit[Self, SharedValue[Self.Error]]:
        _ = cap
        try:
            return Exit[Self, SharedValue[Self.Error]].success(
                Self(source^.take())
            )
        except reason:
            return Exit[Self, SharedValue[Self.Error]].failure(reason^)

    @staticmethod
    def scoped[
        Services: HasMemory & HasClock & HasMAXTaskProvider & Deinitable,
        BusinessR: HasMemory & Deinitable,
        R: HasMemory & HasScope,
        Load: def(var EntryKey[Self.K]) -> Effect[
            Tuple[Self.A, PreparedValues[Self.D]], Self.E, BusinessR
        ],
        make_services: def(R) thin raises MemoryError -> Services,
        make_business: def(Services) thin raises MemoryError -> BusinessR,
    ](
        retain: Retain,
        max_active_loads: Int,
        max_deps_per_entry: Int,
        key_equal: def(Self.K, Self.K) thin -> Bool,
        dep_equal: def(Self.D, Self.D) thin -> Bool,
        cache_failure: def(Self.E) thin -> Bool,
        var load: Load,
        mut construction: PreparedMemory,
    ) raises WebError -> Effect[Self, SharedValue[Self.Error], R] where (
        R.E == SharedValue[Self.Error]
    ):
        if max_active_loads <= 0 or max_deps_per_entry <= 0:
            raise WebError.configuration(
                String(
                    "ScopedDependentReadThrough requires positive"
                    " max_active_loads and max_deps_per_entry"
                )
            )
        if retain.mode == RETENTION_DISABLED:
            raise WebError.configuration(
                String(
                    "ScopedDependentReadThrough requires Retain.coalescing() or"
                    " Retain.bounded(...)"
                )
            )
        var built: Effect[
            DependencyCache[Self.K, Self.D, Self.A, Self.E],
            SharedValue[Self.Error],
            R,
        ]
        if retain.mode == RETENTION_COALESCING:
            var coal_pol: DependencyCacheCoalescingPolicy[Self.K, Self.D]
            try:
                coal_pol = DependencyCacheCoalescingPolicy[
                    Self.K, Self.D
                ].functions(
                    UInt(max_active_loads),
                    UInt(max_deps_per_entry),
                    key_equal,
                    dep_equal,
                )
            except mem_err:
                raise WebError.memory(mem_err)
            built = DependencyCache[
                Self.K, Self.D, Self.A, Self.E
            ].make_coalescing_with_shared_key[
                Services, BusinessR, R, Load, make_services, make_business
            ](
                coal_pol^, load^, construction
            )
        else:
            var dep_pol: DependencyCachePolicy[Self.K, Self.D, Self.A, Self.E]
            try:
                dep_pol = DependencyCachePolicy[
                    Self.K, Self.D, Self.A, Self.E
                ].functions(
                    UInt(retain.max_entries),
                    UInt(max_active_loads),
                    UInt(max_deps_per_entry),
                    key_equal,
                    dep_equal,
                    cache_failure,
                    CacheTtl[DependencyValue[Self.A, Self.D], Self.Error].fixed(
                        retain.to_duration()
                    ),
                )
            except mem_err:
                raise WebError.memory(mem_err)
            built = DependencyCache[
                Self.K, Self.D, Self.A, Self.E
            ].make_with_shared_key[
                Services, BusinessR, R, Load, make_services, make_business
            ](
                dep_pol^, load^, construction
            )
        return built^.fold_exit_with_unclassified[Int, Self, Self._wrap_exit](
            0, construction
        )

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._cache.try_clone())

    def get[
        R: HasMemory
    ](self, var key: Self.K, mut construction: PreparedMemory) -> Effect[
        SharedValue[Self.A], SharedValue[Self.Error], R
    ]:
        return self._cache.get[R](key^, construction)

    def get_observed[
        R: HasMemory
    ](self, var key: Self.K, mut construction: PreparedMemory) -> Effect[
        CacheLookup[Self.A], SharedValue[Self.Error], R
    ]:
        return self._cache.get_observed[R](key^, construction)

    def try_get[
        R: HasMemory
    ](self, var key: Self.K, mut construction: PreparedMemory) -> Effect[
        Optional[SharedValue[Self.A]], SharedValue[Self.Error], R
    ]:
        return self._cache.try_get[R](key^, construction)

    def invalidate_dependency[
        R: HasMemory
    ](self, var dependency: Self.D, mut construction: PreparedMemory) -> Effect[
        NoneType, SharedValue[Self.Error], R
    ]:
        return self._cache.invalidate_dependency[R](dependency^, construction)

    def clear[
        R: HasMemory
    ](self, mut construction: PreparedMemory) -> Effect[
        NoneType, SharedValue[Self.Error], R
    ]:
        return self._cache.clear[R](construction)


struct ScopedPreparedDependentReadThrough[
    K: Movable & Deinitable,
    D: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
](Movable, UnsafeAuditedCapture):
    """Prepared-storage dependency cache facade over `PreparedDependencyCache` & `PreparedDependencyWriter`.
    """

    comptime Error = DependencyCacheError[Self.E]
    var _cache: PreparedDependencyCache[Self.K, Self.D, Self.A, Self.E]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()
        require_owned_capture[Self.D]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()

    def __init__(
        out self,
        var cache: PreparedDependencyCache[Self.K, Self.D, Self.A, Self.E],
    ):
        self._cache = cache^

    @staticmethod
    def _wrap_exit(
        cap: Int,
        var source: Exit[
            PreparedDependencyCache[Self.K, Self.D, Self.A, Self.E],
            SharedValue[Self.Error],
        ],
    ) -> Exit[Self, SharedValue[Self.Error]]:
        _ = cap
        try:
            return Exit[Self, SharedValue[Self.Error]].success(
                Self(source^.take())
            )
        except reason:
            return Exit[Self, SharedValue[Self.Error]].failure(reason^)

    @staticmethod
    def scoped[
        Services: HasMemory & HasClock & HasMAXTaskProvider & Deinitable,
        BusinessR: HasMemory & Deinitable,
        R: HasMemory & HasScope,
        Load: def(
            var EntryKey[Self.K], var PreparedDependencyWriter[Self.D]
        ) -> Effect[
            Tuple[Self.A, PreparedDependencyWriter[Self.D]], Self.E, BusinessR
        ],
        make_services: def(R) thin raises MemoryError -> Services,
        make_business: def(Services) thin raises MemoryError -> BusinessR,
    ](
        var policy: PreparedDependencyPolicy[Self.K, Self.D, Self.A, Self.E],
        var index: PreparedDependencyPayloadIndex[
            Self.K, Self.D, Self.A, Self.E
        ],
        var pool: PreparedDependencyPool[Self.D],
        var load: Load,
        mut construction: PreparedMemory,
    ) -> Effect[Self, SharedValue[Self.Error], R] where (
        R.E == SharedValue[Self.Error]
    ):
        var built = PreparedDependencyCache[
            Self.K, Self.D, Self.A, Self.E
        ].make[Services, BusinessR, R, Load, make_services, make_business](
            policy^, index^, pool^, load^, construction
        )
        return built^.fold_exit_with_unclassified[Int, Self, Self._wrap_exit](
            0, construction
        )

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._cache.try_clone())


# ---------------------------------------------------------------------------
# 2. Direct Regional `ReadThrough` & `DependentReadThrough`
#    Backed by `AtomicRef` + `CacheList` (LRU) + `CacheRevision` +
#    `ProviderAdmission` + `Deferred` (genuine singleflight coalescing!)
# ---------------------------------------------------------------------------


def _cache_adm_on_memory(err: MemoryError) -> WebError:
    return WebError.memory(err)


def _cache_adm_on_admission(err: AdmissionError) -> WebError:
    if err.code == AdmissionError.Closed.code:
        return WebError.rejected(String("read-through loader admission closed"))
    if err.code == AdmissionError.Full.code:
        return WebError.rejected(String("read-through loader admission full"))
    return WebError.rejected(String("read-through loader admission refused"))


struct _RegionBytesEntry(Movable, UnsafeAuditedCapture):
    """100% regional cache entry: key, payload, and dependency tags all live in `R` memory.
    """

    var key: RegionalText
    var payload: Optional[RegionAllocation]
    var payload_len: Int
    var expires_at_ms: Int64
    var has_expiry: Bool
    var dependencies: PreparedValues[RegionalText]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[RegionalText]()
        require_owned_capture[Optional[RegionAllocation]]()
        require_owned_capture[PreparedValues[RegionalText]]()

    def __init__(
        out self,
        var key: RegionalText,
        var payload: Optional[RegionAllocation],
        payload_len: Int,
        expires_at_ms: Int64,
        has_expiry: Bool,
        var dependencies: PreparedValues[RegionalText],
    ):
        self.key = key^
        self.payload = payload^
        self.payload_len = payload_len
        self.expires_at_ms = expires_at_ms
        self.has_expiry = has_expiry
        self.dependencies = dependencies^


struct _InflightLoad(Movable, UnsafeAuditedCapture):
    """Active singleflight entry coalescing concurrent lookups onto one `effect.concurrent.Deferred`.
    """

    var id: UInt64
    var key: RegionalText
    var deferred: Deferred[String, WebError]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[RegionalText]()
        require_owned_capture[Deferred[String, WebError]]()

    def __init__(
        out self,
        id: UInt64,
        var key: RegionalText,
        var deferred: Deferred[String, WebError],
    ):
        self.id = id
        self.key = key^
        self.deferred = deferred^


struct _ReadThroughStore(Movable, UnsafeAuditedCapture):
    var control_memory: PreparedMemory
    var allocator: RegionAllocator
    var admission: ProviderAdmission
    var retain: Retain
    var max_value_bytes: Int
    var entries: CacheList[_RegionBytesEntry]
    var inflight: CacheList[_InflightLoad]
    var next_load_id: UInt64
    var hits: UInt64
    var misses: UInt64
    var coalesced: UInt64
    var invalidations: UInt64
    var dep_epoch: UInt64
    var revision: CacheRevision

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[PreparedMemory]()
        require_owned_capture[RegionAllocator]()
        require_owned_capture[ProviderAdmission]()
        require_owned_capture[CacheList[_RegionBytesEntry]]()
        require_owned_capture[CacheList[_InflightLoad]]()

    def __init__(
        out self,
        var control_memory: PreparedMemory,
        var allocator: RegionAllocator,
        var admission: ProviderAdmission,
        retain: Retain,
        max_value_bytes: Int,
    ) raises MemoryError:
        var entries = CacheList[_RegionBytesEntry](control_memory)
        var inflight = CacheList[_InflightLoad](control_memory)
        self.control_memory = control_memory^
        self.allocator = allocator^
        self.admission = admission^
        self.retain = retain
        self.max_value_bytes = max_value_bytes
        self.entries = entries^
        self.inflight = inflight^
        self.next_load_id = UInt64(0)
        self.hits = UInt64(0)
        self.misses = UInt64(0)
        self.coalesced = UInt64(0)
        self.invalidations = UInt64(0)
        self.dep_epoch = UInt64(0)
        self.revision = CacheRevision()

    def lookup_copy(
        mut self, key: StringSpan, now_ms: Int64
    ) -> Optional[String]:
        if self.retain.mode != RETENTION_BOUNDED:
            self.misses += UInt64(1)
            return None
        for i in range(len(self.entries)):
            if self.entries.get(i).key.as_str() == key:
                if (
                    self.entries.get(i).has_expiry
                    and now_ms >= self.entries.get(i).expires_at_ms
                ):
                    _ = self.entries.remove(i)
                    self.misses += UInt64(1)
                    return None
                var n = self.entries.get(i).payload_len
                var copied: String
                if n == 0:
                    copied = String("")
                else:
                    guard case .some(ref alloc) = (
                        self.entries.get(i).payload
                    ) else:
                        return None
                    var sp = alloc.as_span()[0:n]
                    copied = String(StringSpan(unsafe_from_utf8=sp))
                self.entries.touch(i)
                self.hits += UInt64(1)
                return copied^
        self.misses += UInt64(1)
        return None

    def put_bytes(
        mut self,
        key: StringSpan,
        value: Span[UInt8, _],
        now_ms: Int64,
        dependencies: List[String],
    ) raises WebError:
        if self.retain.mode != RETENTION_BOUNDED:
            return
        var n = len(value)
        if n > self.max_value_bytes:
            raise WebError.response_limit(self.max_value_bytes, n)
        var payload_opt: Optional[RegionAllocation] = None
        var reg_key: RegionalText
        var reg_deps: PreparedValues[RegionalText]
        try:
            if n > 0:
                var alloc = self.allocator.allocate_bytes(n, 1)
                var dst = alloc.mutable_span()
                unsafe_memcpy(
                    dest=dst.unsafe_ptr(), src=value.unsafe_ptr(), count=n
                )
                payload_opt = Optional(alloc^)
            reg_key = RegionalText.from_text(key, self.control_memory)
            reg_deps = PreparedValues[RegionalText](
                self.control_memory, len(dependencies)
            )
            for d_idx in range(len(dependencies)):
                reg_deps.append(
                    RegionalText.from_text(
                        StringSpan(dependencies[d_idx]), self.control_memory
                    )
                )
        except mem_err:
            raise WebError.memory(mem_err)
        for i in range(len(self.entries)):
            if self.entries.get(i).key.as_str() == key:
                _ = self.entries.remove(i)
                break
        while len(self.entries) >= self.retain.max_entries:
            var evicted = self.entries.pop_front()
            if not evicted:
                break
            _ = evicted^
        var has_exp = self.retain.ttl_ms > Int64(0)
        var exp = now_ms + self.retain.ttl_ms if has_exp else Int64(0)
        try:
            self.entries.append(
                _RegionBytesEntry(
                    reg_key^,
                    payload_opt^,
                    n,
                    exp,
                    has_exp,
                    reg_deps^,
                )
            )
        except mem_err:
            raise WebError.memory(mem_err)

    def remove_inflight(mut self, load_id: UInt64):
        for i in range(len(self.inflight)):
            if self.inflight.get(i).id == load_id:
                _ = self.inflight.remove(i)
                return


comptime _PLAN_HIT = UInt8(0)
comptime _PLAN_COALESCED = UInt8(1)
comptime _PLAN_LEADER = UInt8(2)
comptime _PLAN_DISABLED = UInt8(3)


struct _LoadPlan(Movable, UnsafeAuditedCapture):
    var kind: UInt8
    var hit_value: Optional[String]
    var deferred: Optional[Deferred[String, WebError]]
    var permit: Optional[PreparedAdmissionPermit]
    var load_id: UInt64

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Optional[Deferred[String, WebError]]]()
        require_owned_capture[Optional[PreparedAdmissionPermit]]()

    def __init__(
        out self,
        kind: UInt8,
        var hit_value: Optional[String] = None,
        var deferred: Optional[Deferred[String, WebError]] = None,
        var permit: Optional[PreparedAdmissionPermit] = None,
        load_id: UInt64 = UInt64(0),
    ):
        self.kind = kind
        self.hit_value = hit_value^
        self.deferred = deferred^
        self.permit = permit^
        self.load_id = load_id

    def into_leader_parts(
        deinit self,
    ) -> Tuple[
        UInt64,
        Optional[Deferred[String, WebError]],
        Optional[PreparedAdmissionPermit],
    ]:
        _ = self.hit_value^
        return self.load_id, self.deferred^, self.permit^


def _on_cache_mem(err: MemoryError) -> WebError:
    return WebError.memory(err)


def _clone_web_failure_reason(
    reason: FailureReason[WebError],
) -> FailureReason[WebError]:
    def on_exp(err: WebError) -> FailureReason[WebError]:
        return FailureReason[WebError].expected(err.copy())

    def on_ref(r: Refusal) -> FailureReason[WebError]:
        return FailureReason[WebError].expected(
            WebError.memory_code_error(
                r.code, String("coalesced cache load memory refused")
            )
        )

    def on_int() -> FailureReason[WebError]:
        return FailureReason[WebError].interrupted()

    def on_prov(p: ProviderFailure) -> FailureReason[WebError]:
        _ = p
        return FailureReason[WebError].expected(
            WebError.rejected(String("coalesced cache provider failure"))
        )

    def on_def(d: Defect) -> FailureReason[WebError]:
        _ = d
        return FailureReason[WebError].expected(
            WebError.defect(String("coalesced cache loader defect"))
        )

    def on_fin(f: Finalization[WebError]) -> FailureReason[WebError]:
        _ = f
        return FailureReason[WebError].expected(
            WebError.defect(String("coalesced cache loader finalization error"))
        )

    return reason.visit[FailureReason[WebError]](
        on_exp, on_ref, on_int, on_prov, on_def, on_fin
    )


def _shared_exit_to_owned(
    shared: SharedExit[String, WebError],
) -> Exit[String, WebError]:
    def on_ok(val: String) -> Exit[String, WebError]:
        return Exit[String, WebError].success(val.copy())

    def on_fail(reason: FailureReason[WebError]) -> Exit[String, WebError]:
        return Exit[String, WebError].failure(_clone_web_failure_reason(reason))

    return shared.visit[Exit[String, WebError]](on_ok, on_fail)


struct _CoalescedWaitOp(PendingOperation, UnsafeAuditedCapture):
    """Non-blocking `PendingOperation` awaiting a coalesced singleflight `effect.concurrent.Deferred`.
    """

    comptime A = String
    comptime E = FailureReason[WebError]

    var waiter: Optional[DeferredWait[String, WebError]]
    var init_err: Optional[FailureReason[WebError]]
    var settled: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Optional[DeferredWait[String, WebError]]]()

    def __init__(out self, var waiter: DeferredWait[String, WebError]):
        self.waiter = Optional(waiter^)
        self.init_err = None
        self.settled = False

    def __init__(out self, var init_err: FailureReason[WebError]):
        self.waiter = None
        self.init_err = Optional(init_err^)
        self.settled = False

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[String, FailureReason[WebError]]]:
        if self.settled:
            return None
        if self.init_err:
            self.settled = True
            return Exit[String, WebError].failure(self.init_err.take())
        guard case .some(ref w) = self.waiter else:
            self.settled = True
            return Exit[String, WebError].failure(
                FailureReason[WebError].expected(
                    WebError.defect(String("coalesced waiter uninitialized"))
                )
            )
        var ready: Optional[Bool]
        try:
            ready = w._poll_effect(context)
        except mem_err:
            self.settled = True
            w.cancel()
            return Exit[String, WebError].failure(
                FailureReason[WebError].expected(WebError.memory(mem_err))
            )
        if not ready:
            return None
        self.settled = True
        if not ready.or_else(False):
            return Exit[String, WebError].failure(
                FailureReason[WebError].interrupted()
            )
        try:
            var observed = w.try_share()
            if case .some(var shared) = observed^:
                var res = _shared_exit_to_owned(shared)
                _ = shared^
                return res^
            return Exit[String, WebError].failure(
                FailureReason[WebError].expected(
                    WebError.defect(String("coalesced Deferred consumed"))
                )
            )
        except derr:
            if derr.code == DeferredError.Memory:
                return Exit[String, WebError].failure(
                    FailureReason[WebError].expected(
                        WebError.memory_code_error(
                            derr.memory_code,
                            String("coalesced Deferred share memory refused"),
                        )
                    )
                )
            return Exit[String, WebError].failure(
                FailureReason[WebError].expected(
                    WebError.defect(String("coalesced Deferred share failed"))
                )
            )

    def request_interrupt(mut self):
        if case .some(ref w) = self.waiter:
            w.cancel()

    def cancelled(self) -> FailureReason[WebError]:
        return FailureReason[WebError].interrupted()

    def driver_lost(self) -> FailureReason[WebError]:
        return FailureReason[WebError].expected(
            WebError.defect(String("coalesced cache wait driver lost"))
        )


def _start_coalesced_wait[
    R: HasMemory & Deinitable
](
    var deferred: Deferred[String, WebError], mut env: R, ctx: RunContext
) raises MemoryError -> _CoalescedWaitOp:
    _ = ctx
    var waiter = deferred.wait(env.memory())
    return _CoalescedWaitOp(waiter^)


struct _LeaderSettlement(Movable, UnsafeAuditedCapture):
    """Owns the leader's admission permit and `Deferred` publication slot; guarantees cleanup on drop.
    """

    var store: AtomicRef[_ReadThroughStore]
    var key: String
    var now_ms: Int64
    var load_id: UInt64
    var deferred: Optional[Deferred[String, WebError]]
    var permit: Optional[PreparedAdmissionPermit]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Optional[Deferred[String, WebError]]]()
        require_owned_capture[Optional[PreparedAdmissionPermit]]()

    def __init__(
        out self,
        var store: AtomicRef[_ReadThroughStore],
        var key: String,
        now_ms: Int64,
        load_id: UInt64,
        var deferred: Optional[Deferred[String, WebError]],
        var permit: Optional[PreparedAdmissionPermit],
    ):
        self.store = store^
        self.key = key^
        self.now_ms = now_ms
        self.load_id = load_id
        self.deferred = deferred^
        self.permit = permit^

    def __deinit__(deinit self):
        var load_id = self.load_id
        if load_id != UInt64(0):

            def detach(mut st: _ReadThroughStore) {load_id} -> NoneType:
                st.remove_inflight(load_id)
                return None

            _ = self.store.modify_in_place_now(detach)
        if case .some(var d) = self.deferred^:
            # First-write-wins: no-op if already published; unblocks waiters if leader was cancelled.
            _ = d.publish_now(
                Exit[String, WebError].failure(
                    FailureReason[WebError].interrupted()
                )
            )
            _ = d^
        if case .some(var p) = self.permit^:
            _ = p^


def _settle_leader_exit(
    cap: _LeaderSettlement, var exit: Exit[String, WebError]
) -> Exit[String, WebError]:
    var load_id = cap.load_id
    var key = cap.key.copy()
    var now_ms = cap.now_ms
    try:
        var value = exit^.take()
        # Retain ONLY when `RETENTION_BOUNDED`; `RETENTION_COALESCING` & `DISABLED` keep 0 retained entries!
        var empty_deps = List[String]()

        def finish_ok(
            mut st: _ReadThroughStore,
        ) {key, value, now_ms, load_id, empty_deps} -> Optional[WebError]:
            if load_id != UInt64(0):
                st.remove_inflight(load_id)
            if st.retain.mode == RETENTION_BOUNDED:
                try:
                    st.put_bytes(
                        StringSpan(key),
                        StringSpan(value).as_bytes(),
                        now_ms,
                        empty_deps,
                    )
                except werr:
                    return Optional(werr^)
            return None

        var retain_err = cap.store.modify_in_place_now(finish_ok)
        if case .some(var werr) = retain_err^:
            if case .some(ref d) = cap.deferred:
                _ = d.publish_now(
                    Exit[String, WebError].failure(
                        FailureReason[WebError].expected(werr.copy())
                    )
                )
            return Exit[String, WebError].failure(
                FailureReason[WebError].expected(werr^)
            )
        if case .some(ref d) = cap.deferred:
            _ = d.publish_now(Exit[String, WebError].success(value.copy()))
        return Exit[String, WebError].success(value^)
    except reason:
        if load_id != UInt64(0):

            def finish_err(mut st: _ReadThroughStore) {load_id} -> NoneType:
                st.remove_inflight(load_id)
                return None

            _ = cap.store.modify_in_place_now(finish_err)
        if case .some(ref d) = cap.deferred:
            _ = d.publish_now(
                Exit[String, WebError].failure(
                    _clone_web_failure_reason(reason)
                )
            )
        return Exit[String, WebError].failure(reason^)


def _store_clear(mut st: _ReadThroughStore) -> NoneType:
    st.entries.clear()
    return None


def _store_entry_count(st: _ReadThroughStore) -> Int:
    return len(st.entries)


def _store_hits(st: _ReadThroughStore) -> UInt64:
    return st.hits


def _store_misses(st: _ReadThroughStore) -> UInt64:
    return st.misses


def _store_coalesced(st: _ReadThroughStore) -> UInt64:
    return st.coalesced


struct ReadThrough(Movable, UnsafeAuditedCapture):
    """Pure-Mojo regional read-through cache backed by `AtomicRef`, `CacheList` (LRU),
    `ProviderAdmission`, and `Deferred` singleflight coalescing (`Retain.coalescing()` & `Retain.bounded(...)`).
    """

    var _store: AtomicRef[_ReadThroughStore]

    @staticmethod
    @inline(.always)
    def audit_capture():
        # Owns only an admitted `AtomicRef[_ReadThroughStore]` backed by `SharedSlot`.
        pass

    def __init__(out self, var store: AtomicRef[_ReadThroughStore]):
        self._store = store^

    @staticmethod
    def create(
        control_memory: PreparedMemory,
        payload_allocator: RegionAllocator,
        retain: Retain,
        max_value_bytes: Int,
        max_active_loads: Int,
        drain_listeners: Int,
    ) raises WebError -> Self:
        if max_value_bytes <= 0:
            raise WebError.configuration(
                String("ReadThrough max_value_bytes must be > 0")
            )
        if max_active_loads <= 0:
            raise WebError.configuration(
                String("ReadThrough max_active_loads must be > 0")
            )
        if drain_listeners < 0:
            raise WebError.configuration(
                String("ReadThrough drain_listeners cannot be negative")
            )
        var inner: _ReadThroughStore
        try:
            var cloned_ctrl = control_memory.try_clone()
            var cloned_alloc = payload_allocator.try_clone()
            var adm = ProviderAdmission.prepare(
                control_memory,
                AdmissionCapacity.bounded(max_active_loads),
                drain_listeners,
            )
            inner = _ReadThroughStore(
                cloned_ctrl^,
                cloned_alloc^,
                adm^,
                retain,
                max_value_bytes,
            )
        except mem_err:
            raise WebError.memory(mem_err)
        var prepared = AtomicRef[_ReadThroughStore].prepare(
            control_memory, inner^
        )
        try:
            return Self(prepared^.take())
        except refusal:
            raise WebError.memory(refusal.reason)

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._store.try_clone())

    def get(self, key: StringSpan, now_ms: Int64) -> Optional[String]:
        def do_get(mut st: _ReadThroughStore) {key, now_ms} -> Optional[String]:
            return st.lookup_copy(key, now_ms)

        return self._store.modify_in_place_now(do_get)

    def put(
        self, key: StringSpan, value: StringSpan, now_ms: Int64
    ) raises WebError:
        var empty_deps = List[String]()

        def do_put(
            mut st: _ReadThroughStore,
        ) {key, value, now_ms, empty_deps} -> Optional[WebError]:
            try:
                st.put_bytes(key, value.as_bytes(), now_ms, empty_deps)
                return None
            except werr:
                return Optional(werr^)

        var err_opt = self._store.modify_in_place_now(do_put)
        if case .some(var err) = err_opt^:
            raise err^

    def _acquire_load_plan(
        self, key: StringSpan, now_ms: Int64
    ) raises WebError -> _LoadPlan:
        def plan(
            mut st: _ReadThroughStore,
        ) {key, now_ms} -> Outcome[_LoadPlan, WebError]:
            if st.retain.mode == RETENTION_DISABLED:
                st.misses += UInt64(1)
                try:
                    var permit = st.admission.admit()
                    return Outcome[_LoadPlan, WebError].success(
                        _LoadPlan(
                            _PLAN_DISABLED,
                            None,
                            None,
                            Optional(permit^),
                            UInt64(0),
                        )
                    )
                except adm_err:
                    return Outcome[_LoadPlan, WebError].failure(
                        adm_err.visit[WebError](
                            _cache_adm_on_memory, _cache_adm_on_admission
                        )
                    )

            if st.retain.mode == RETENTION_BOUNDED:
                for i in range(len(st.entries)):
                    if st.entries.get(i).key.as_str() == key:
                        if (
                            st.entries.get(i).has_expiry
                            and now_ms >= st.entries.get(i).expires_at_ms
                        ):
                            _ = st.entries.remove(i)
                            break
                        var n = st.entries.get(i).payload_len
                        var copied: String
                        if n == 0:
                            copied = String("")
                        else:
                            guard case .some(ref alloc) = (
                                st.entries.get(i).payload
                            ) else:
                                return Outcome[_LoadPlan, WebError].failure(
                                    WebError.defect(
                                        String(
                                            "cached entry missing payload"
                                            " allocation"
                                        )
                                    )
                                )
                            var sp = alloc.as_span()[0:n]
                            copied = String(StringSpan(unsafe_from_utf8=sp))
                        st.entries.touch(i)
                        st.hits += UInt64(1)
                        return Outcome[_LoadPlan, WebError].success(
                            _LoadPlan(_PLAN_HIT, Optional(copied^))
                        )

            # Both `RETENTION_COALESCING` and `RETENTION_BOUNDED` coalesce concurrent
            # active loads onto one shared `effect.concurrent.Deferred` (0 extra permits!).
            for i in range(len(st.inflight)):
                if st.inflight.get(i).key.as_str() == key:
                    try:
                        var shared_def = st.inflight.get(i).deferred.try_clone()
                        st.coalesced += UInt64(1)
                        return Outcome[_LoadPlan, WebError].success(
                            _LoadPlan(
                                _PLAN_COALESCED,
                                None,
                                Optional(shared_def^),
                            )
                        )
                    except mem_err:
                        return Outcome[_LoadPlan, WebError].failure(
                            WebError.memory(mem_err)
                        )

            var permit: PreparedAdmissionPermit
            try:
                permit = st.admission.admit()
            except adm_err:
                return Outcome[_LoadPlan, WebError].failure(
                    adm_err.visit[WebError](
                        _cache_adm_on_memory, _cache_adm_on_admission
                    )
                )
            try:
                var reg_key = RegionalText.from_text(key, st.control_memory)
                var deferred = Deferred[String, WebError].prepare(
                    st.control_memory
                )
                var leader_def = deferred.try_clone()
                st.next_load_id += UInt64(1)
                var load_id = st.next_load_id
                st.inflight.append(_InflightLoad(load_id, reg_key^, deferred^))
                st.misses += UInt64(1)
                return Outcome[_LoadPlan, WebError].success(
                    _LoadPlan(
                        _PLAN_LEADER,
                        None,
                        Optional(leader_def^),
                        Optional(permit^),
                        load_id,
                    )
                )
            except mem_err:
                _ = permit^
                return Outcome[_LoadPlan, WebError].failure(
                    WebError.memory(mem_err)
                )

        var outcome = self._store.modify_in_place_now(plan)
        return outcome^.take()

    def get_or_load[
        loader: def(StringSpan) thin raises WebError -> String
    ](self, key: StringSpan, now_ms: Int64) raises WebError -> String:
        """Synchronous read-through lookup/load with `ProviderAdmission` & singleflight registration.
        """
        var plan = self._acquire_load_plan(key, now_ms)
        if plan.kind == _PLAN_HIT:
            return plan.hit_value.take()
        if plan.kind == _PLAN_COALESCED:
            # Another fiber/thread owns the active loader; spin-poll only if published synchronously,
            # otherwise fall back to `Deferred` observation via `try_share` in sync context.
            var d = plan.deferred.take()
            var ctx = RunContext()
            var waiter: DeferredWait[String, WebError]
            try:

                def make_wait(
                    st: _ReadThroughStore,
                ) {d} -> Outcome[DeferredWait[String, WebError], MemoryError]:
                    try:
                        return Outcome[
                            DeferredWait[String, WebError], MemoryError
                        ].success(d.wait(st.control_memory))
                    except mem_err:
                        return Outcome[
                            DeferredWait[String, WebError], MemoryError
                        ].failure(mem_err^)

                var wait_res = self._store.with_now(make_wait)
                waiter = wait_res^.take()
            except mem_err:
                raise WebError.memory(mem_err)
            while True:
                var ready = waiter.poll(ctx)
                if ready:
                    if not ready.or_else(False):
                        raise WebError.rejected(
                            String("coalesced cache wait cancelled")
                        )
                    var obs: Optional[SharedExit[String, WebError]]
                    try:
                        obs = waiter.try_share()
                    except derr:
                        raise WebError.defect(
                            String("coalesced Deferred share failed: ")
                            + String(derr.code)
                        )
                    if case .some(var shared) = obs^:
                        var owned_exit = _shared_exit_to_owned(shared)
                        _ = shared^
                        try:
                            return owned_exit^.take()
                        except reason:
                            raise _reason_to_web_error(reason)
                    raise WebError.defect(String("coalesced Deferred empty"))

        var load_id, leader_def, leader_permit = plan^.into_leader_parts()
        var settlement = _LeaderSettlement(
            self._store_clone_web(),
            String(key),
            now_ms,
            load_id,
            leader_def^,
            leader_permit^,
        )
        var exit: Exit[String, WebError]
        try:
            var loaded = loader(key)
            exit = Exit[String, WebError].success(loaded^)
        except werr:
            exit = Exit[String, WebError].failure(
                FailureReason[WebError].expected(werr^)
            )
        var settled = _settle_leader_exit(settlement, exit^)
        _ = settlement^
        try:
            return settled^.take()
        except reason:
            raise _reason_to_web_error(reason)

    def _store_clone_web(self) raises WebError -> AtomicRef[_ReadThroughStore]:
        try:
            return self._store.try_clone()
        except mem_err:
            raise WebError.memory(mem_err)

    def invalidate(self, key: StringSpan) -> Bool:
        def do_inv(mut st: _ReadThroughStore) {key} -> Bool:
            for i in range(len(st.entries)):
                if st.entries.get(i).key.as_str() == key:
                    _ = st.entries.remove(i)
                    st.invalidations += UInt64(1)
                    return True
            return False

        return self._store.modify_in_place_now(do_inv)

    def clear(self):
        """Clear all retained entries via `effect.cache.index.CacheList.clear` (infallible, no error swallowing).
        """
        _ = self._store.modify_in_place_now(_store_clear)

    def entry_count(self) -> Int:
        return self._store.with_now(_store_entry_count)

    def hits(self) -> UInt64:
        return self._store.with_now(_store_hits)

    def misses(self) -> UInt64:
        return self._store.with_now(_store_misses)

    def coalesced_hits(self) -> UInt64:
        """Number of concurrent lookups coalesced onto an already-active singleflight loader.
        """
        return self._store.with_now(_store_coalesced)


def _reason_to_web_error(reason: FailureReason[WebError]) -> WebError:
    def on_exp(err: WebError) -> WebError:
        return err.copy()

    def on_ref(r: Refusal) -> WebError:
        return WebError.memory_code_error(
            r.code, String("read-through cache memory refused")
        )

    def on_int() -> WebError:
        return WebError.rejected(String("read-through cache load interrupted"))

    def on_prov(p: ProviderFailure) -> WebError:
        _ = p
        return WebError.rejected(String("read-through cache provider failed"))

    def on_def(d: Defect) -> WebError:
        _ = d
        return WebError.defect(String("read-through cache defect"))

    def on_fin(f: Finalization[WebError]) -> WebError:
        _ = f
        return WebError.defect(String("read-through cache finalization failed"))

    return reason.visit[WebError](
        on_exp, on_ref, on_int, on_prov, on_def, on_fin
    )


struct _ReadThroughLoadCap(Movable, UnsafeAuditedCapture):
    var cache: ReadThrough
    var key: String

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, var cache: ReadThrough, var key: String):
        self.cache = cache^
        self.key = key^


def _exec_read_through[
    R: HasClock & HasMemory & Deinitable,
    loader: def(StringSpan) thin raises WebError -> String,
](cap: _ReadThroughLoadCap, mut env: R) -> Exit[String, WebError]:
    var now_ms = Int64(env.clock().now().as_milliseconds())
    try:
        var val = cap.cache.get_or_load[loader](StringSpan(cap.key), now_ms)
        return Exit[String, WebError].success(val^)
    except err:
        return Exit[String, WebError].failure(
            FailureReason[WebError].expected(err^)
        )


def read_through_effect[
    R: HasClock & HasMemory & Deinitable,
    loader: def(StringSpan) thin raises WebError -> String,
](
    construction: EffectConstruction[WebError, R],
    cache: ReadThrough,
    var key: String,
) raises WebError -> Effect[String, WebError, R]:
    """Lazy `Effect[String, WebError, R]` executing read-through lookup/load using `env.clock()`.
    """
    try:
        var cloned = cache.try_clone()
        return Effect[String, WebError, R].leaf_reason_with_storage[
            _ReadThroughLoadCap, _exec_read_through[R, loader]
        ](construction, _ReadThroughLoadCap(cloned^, key^))
    except mem_err:
        raise WebError.memory(mem_err)


def _dispatch_async_read_through[
    R: HasClock & HasMemory & Deinitable,
    loader_eff: def(
        StringSpan, EffectConstruction[WebError, R], mut R
    ) thin -> Effect[String, WebError, R],
](var cap: _ReadThroughLoadCap, var unused: NoneType, mut env: R) -> Effect[
    String, WebError, R
]:
    _ = unused
    var c: EffectConstruction[WebError, R]
    try:
        c = EffectConstruction[WebError, R](
            env.memory().try_clone(), _on_cache_mem
        )
    except mem_err:
        return Effect[String, WebError, R].refused(mem_err^, _on_cache_mem)
    var now_ms = Int64(env.clock().now().as_milliseconds())
    var plan: _LoadPlan
    try:
        plan = cap.cache._acquire_load_plan(StringSpan(cap.key), now_ms)
    except werr:
        var mem: PreparedMemory
        try:
            mem = env.memory().try_clone()
        except mem_err:
            return Effect[String, WebError, R].refused(mem_err^, _on_cache_mem)
        return Effect[String, WebError, R].fail_once[_on_cache_mem](werr^, mem)

    if plan.kind == _PLAN_HIT:
        var mem: PreparedMemory
        try:
            mem = env.memory().try_clone()
        except mem_err:
            return Effect[String, WebError, R].refused(mem_err^, _on_cache_mem)
        return Effect[String, WebError, R].succeed_once[_on_cache_mem](
            plan.hit_value.take(), mem
        )

    if plan.kind == _PLAN_COALESCED:
        return Effect[String, WebError, R].pending_once_reason_with_storage[
            Deferred[String, WebError],
            _CoalescedWaitOp,
            _start_coalesced_wait[R],
        ](c, plan.deferred.take())

    var store_clone: AtomicRef[_ReadThroughStore]
    try:
        store_clone = cap.cache._store.try_clone()
    except mem_err:
        return Effect[String, WebError, R].refused(mem_err^, _on_cache_mem)
    var load_id, leader_def, leader_permit = plan^.into_leader_parts()
    var settlement = _LeaderSettlement(
        store_clone^,
        cap.key.copy(),
        now_ms,
        load_id,
        leader_def^,
        leader_permit^,
    )
    var load_prog = loader_eff(StringSpan(cap.key), c, env)
    return load_prog^.fold_exit_with_storage[
        _LeaderSettlement, String, WebError, _settle_leader_exit
    ](c, settlement^)


def read_through_load_effect[
    R: HasClock & HasMemory & Deinitable,
    loader_eff: def(
        StringSpan, EffectConstruction[WebError, R], mut R
    ) thin -> Effect[String, WebError, R],
](
    construction: EffectConstruction[WebError, R],
    cache: ReadThrough,
    var key: String,
) raises WebError -> Effect[String, WebError, R]:
    """Non-blocking `Effect[String, WebError, R]` with genuine singleflight coalescing via `effect.concurrent.Deferred`.

    Under `Retain.coalescing()`, concurrent callers for the same `key` share ONE active `loader_eff`
    without retaining settled values (`entry_count() == 0`). Under `Retain.bounded(...)`, concurrent
    callers both coalesce in-flight AND retain bounded LRU+TTL settled entries.
    """
    try:
        var cloned = cache.try_clone()
        var mem = construction.memory().try_clone()
        var unit = Effect[NoneType, WebError, R].succeed[_on_cache_mem](
            NoneType(), mem
        )
        return unit^.flat_map_once_with_storage[
            _ReadThroughLoadCap,
            String,
            _dispatch_async_read_through[R, loader_eff],
        ](construction, _ReadThroughLoadCap(cloned^, key^))
    except mem_err:
        raise WebError.memory(mem_err)


def _store_dep_epoch(st: _ReadThroughStore) -> UInt64:
    return st.dep_epoch


def _store_dep_revision(st: _ReadThroughStore) -> CacheRevision:
    return st.revision


def _store_dep_clear(mut st: _ReadThroughStore) -> NoneType:
    st.dep_epoch += UInt64(1)
    st.revision = st.revision.next()
    st.entries.clear()
    return None


struct DependentReadThrough(Movable, UnsafeAuditedCapture):
    """Pure-Mojo dependency-tracked read-through cache with fenced active invalidation.

    Backed by `effect.concurrent.AtomicRef`, `effect.cache.index.CacheList`,
    `effect.cache.index.CacheRevision`, and `effect.ProviderAdmission` (0 raw spinlocks,
    0 `MutUnsafeUntrackedOrigin` casts, 0 global heap backing).
    """

    var _store: AtomicRef[_ReadThroughStore]
    var _max_deps_per_entry: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        var store: AtomicRef[_ReadThroughStore],
        max_deps_per_entry: Int,
    ):
        self._store = store^
        self._max_deps_per_entry = max_deps_per_entry

    @staticmethod
    def create(
        control_memory: PreparedMemory,
        payload_allocator: RegionAllocator,
        retain: Retain,
        max_value_bytes: Int,
        max_deps_per_entry: Int,
        max_active_loads: Int,
        drain_listeners: Int,
    ) raises WebError -> Self:
        if (
            max_value_bytes <= 0
            or max_deps_per_entry <= 0
            or max_active_loads <= 0
            or drain_listeners < 0
        ):
            raise WebError.configuration(
                String(
                    "DependentReadThrough requires positive max_value_bytes,"
                    " max_deps_per_entry, max_active_loads, and non-negative"
                    " drain_listeners"
                )
            )
        var inner: _ReadThroughStore
        try:
            var cloned_ctrl = control_memory.try_clone()
            var cloned_alloc = payload_allocator.try_clone()
            var adm = ProviderAdmission.prepare(
                control_memory,
                AdmissionCapacity.bounded(max_active_loads),
                drain_listeners,
            )
            inner = _ReadThroughStore(
                cloned_ctrl^,
                cloned_alloc^,
                adm^,
                retain,
                max_value_bytes,
            )
        except mem_err:
            raise WebError.memory(mem_err)
        var prepared = AtomicRef[_ReadThroughStore].prepare(
            control_memory, inner^
        )
        try:
            return Self(prepared^.take(), max_deps_per_entry)
        except refusal:
            raise WebError.memory(refusal.reason)

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._store.try_clone(), self._max_deps_per_entry)

    def current_epoch(self) -> UInt64:
        return self._store.with_now(_store_dep_epoch)

    def current_revision(self) -> CacheRevision:
        """128-bit monotonic `effect.cache.index.CacheRevision` dependency fence.
        """
        return self._store.with_now(_store_dep_revision)

    def get(self, key: StringSpan, now_ms: Int64) -> Optional[String]:
        def do_get(mut st: _ReadThroughStore) {key, now_ms} -> Optional[String]:
            return st.lookup_copy(key, now_ms)

        return self._store.modify_in_place_now(do_get)

    def put_with_dependencies(
        self,
        key: StringSpan,
        value: StringSpan,
        var dependencies: List[String],
        now_ms: Int64,
        observed_epoch: UInt64,
    ) raises WebError -> Bool:
        """Retain entry ONLY if `observed_epoch` still matches the active dependency fence.
        """
        if len(dependencies) > self._max_deps_per_entry:
            raise WebError.configuration(
                String("dependency count exceeds max_deps_per_entry")
            )

        def do_put(
            mut st: _ReadThroughStore,
        ) {key, value, dependencies, now_ms, observed_epoch} -> Outcome[
            Bool, WebError
        ]:
            if st.dep_epoch != observed_epoch:
                return Outcome[Bool, WebError].success(False)
            try:
                st.put_bytes(key, value.as_bytes(), now_ms, dependencies)
                return Outcome[Bool, WebError].success(True)
            except werr:
                return Outcome[Bool, WebError].failure(werr^)

        var put_res = self._store.modify_in_place_now(do_put)
        return put_res^.take()

    def invalidate_dependency(self, dependency: StringSpan) -> Int:
        """Evict all entries depending on `dependency` via `CacheList.retain` and advance the fence.
        """

        def do_inv(mut st: _ReadThroughStore) {dependency} -> Int:
            st.dep_epoch += UInt64(1)
            st.revision = st.revision.next()
            var before = len(st.entries)

            def keep(entry: _RegionBytesEntry) {dependency} -> Bool:
                for d_idx in range(len(entry.dependencies)):
                    if (
                        entry.dependencies._unsafe_at(d_idx).as_str()
                        == dependency
                    ):
                        return False
                return True

            st.entries.retain(keep)
            var removed = before - len(st.entries)
            st.invalidations += UInt64(removed)
            return removed

        return self._store.modify_in_place_now(do_inv)

    def clear(self):
        """Advance the dependency fence and clear all retained entries via infallible `CacheList.clear`.
        """
        _ = self._store.modify_in_place_now(_store_dep_clear)

    def entry_count(self) -> Int:
        return self._store.with_now(_store_entry_count)
