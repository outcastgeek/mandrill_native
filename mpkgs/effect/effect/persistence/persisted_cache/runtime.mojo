"""Persisted results composed with the canonical scoped memory cache."""
from ...cache.runtime import Cache
from ...cache.shared import SharedValue
from ...cache.config import CacheConfig
from ...cache.policy import CachePolicy
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...core.computation import Effect, Exit, HasMemory
from ...core.outcome import FailureReason, Refusal
from ...data.primary_key import KeyDomain
from ...memory.storage import PreparedMemory, SharedSlot, MemoryError
from ...runtime.max_cpu import HasMAXTaskProvider
from ...scope.owner import HasScope
from ...time.schedule import HasClock
from ...time.duration import HasWallClock
from ...pool.resource import PoolEndStatus
from ..persistable import Persistable
from ..store import HasKeyValueStore
from ..keys import copy_store_bytes
from .identity import PersistedIdentity
from .errors import PersistedCacheError
from .policy import PersistedCachePolicy, PersistedCacheMemory
from .gate import CacheGate
from std.builtin.rebind import rebind_var


@fieldwise_init
struct CacheKey[K: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var request: SharedSlot[Self.K]
    var identity: PersistedIdentity

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.request.try_clone(), self.identity.try_clone())


def _equal[
    K: Movable & Deinitable, E: Movable & Deinitable
](
    policy: PersistedCacheMemory[E],
    left: CacheKey[K],
    right: CacheKey[K],
) -> Bool:
    return left.identity.equals(right.identity)


def _failure[
    K: Movable & Deinitable, E: Movable & Deinitable
](policy: PersistedCacheMemory[E], error: E,) -> Bool:
    return policy.cache_failure(error)


@fieldwise_init
struct _Loader[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    W: Movable & Deinitable,
    D: KeyDomain,
    R: HasMemory & HasKeyValueStore & HasWallClock,
    Load: def(K) -> Effect[A, E, R],
](
    Movable,
    UnsafeAuditedCapture,
    def(CacheKey[K]) -> Effect[A, PersistedCacheError[E, B, W], R],
):
    var load: Self.Load
    var definition: Persistable[Self.K, Self.A, Self.E, Self.D]
    var policy: PersistedCachePolicy
    var controls: PreparedMemory

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Load]()
        require_owned_capture[Self.K]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.B]()
        require_owned_capture[Self.W]()

    def __call__(
        self, request: CacheKey[Self.K]
    ) -> Effect[Self.A, PersistedCacheError[Self.E, Self.B, Self.W], Self.R]:
        from .producer import load_persisted

        comptime assert (
            Self.R.Store.Error == Self.B
        ), "backing provider error must match the cache"
        comptime assert (
            Self.R.WallClockType.Failure == Self.W
        ), "wall clock error must match the cache"
        try:
            var controls = self.controls.try_clone()
            var identity = request.identity.try_clone()
            var key = copy_store_bytes(identity.as_span(), controls)
            var application = self.load(request.request.value())
            var program = load_persisted[
                Self.K, Self.A, Self.E, Self.D, Self.R
            ](
                application^,
                identity^,
                key^,
                self.definition,
                self.policy,
                controls,
            )
            return rebind_var[
                Effect[
                    Self.A, PersistedCacheError[Self.E, Self.B, Self.W], Self.R
                ]
            ](program^)
        except error:
            return .refused(error^, None)


@fieldwise_init
struct _Build[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    D: KeyDomain,
](Movable, UnsafeAuditedCapture):
    var definition: Persistable[Self.K, Self.A, Self.E, Self.D]
    var controls: PreparedMemory

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()


@fieldwise_init
struct PersistedCache[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    W: Movable & Deinitable,
    D: KeyDomain,
](Movable, UnsafeAuditedCapture):
    comptime Error = PersistedCacheError[Self.E, Self.B, Self.W]
    comptime MemoryCache = Cache[CacheKey[Self.K], Self.A, Self.Error]
    var memory: Self.MemoryCache
    var definition: Persistable[Self.K, Self.A, Self.E, Self.D]
    var gate: CacheGate

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.B]()
        require_owned_capture[Self.W]()

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.memory.try_clone(),
            self.definition.try_clone(),
            self.gate.try_clone(),
        )

    @staticmethod
    def _built(
        capture: SharedSlot[_Build[Self.K, Self.A, Self.E, Self.D]],
        var result: Exit[Self.MemoryCache, SharedValue[Self.Error]],
    ) -> Exit[Self, SharedValue[Self.Error]]:
        var memory: Self.MemoryCache
        try:
            memory = result^.take()
        except reason:
            return .failure(reason^)
        try:
            var definition = capture.value().definition.try_clone()
            var gate = CacheGate.new(capture.value().controls)
            return .success(Self(memory^, definition^, gate^))
        except error:
            return .failure(.refused(Refusal.from_memory(error)))

    @staticmethod
    def make[
        Services: HasMemory & HasClock & HasMAXTaskProvider & Deinitable,
        BusinessR: HasMemory & HasKeyValueStore & HasWallClock & Deinitable,
        R: HasMemory & HasScope,
        Load: def(Self.K) -> Effect[Self.A, Self.E, BusinessR],
        make_services: def(R) thin raises MemoryError -> Services,
        make_business: def(Services) thin raises MemoryError -> BusinessR,
    ](
        var memory: PersistedCacheMemory[Self.Error],
        definition: Persistable[Self.K, Self.A, Self.E, Self.D],
        policy: PersistedCachePolicy,
        var load: Load,
        mut construction: PreparedMemory,
    ) -> Effect[Self, SharedValue[Self.Error], R] where (
        R.E == SharedValue[Self.Error]
    ):
        comptime Loader = _Loader[
            Self.K, Self.A, Self.E, Self.B, Self.W, Self.D, BusinessR, Load
        ]
        comptime Build = _Build[Self.K, Self.A, Self.E, Self.D]
        require_owned_capture[Load]()
        try:
            var ttl = memory.ttl
            var capacity = memory.capacity()
            var selected = CachePolicy[CacheKey[Self.K], Self.Error].captured[
                PersistedCacheMemory[Self.Error],
                _equal[Self.K, Self.Error],
                _failure[Self.K, Self.Error],
            ](capacity, memory^, construction)
            var config = CacheConfig[CacheKey[Self.K], Self.Error](
                selected^, ttl
            )
            var loader = Loader(
                load^, definition.try_clone(), policy, construction.try_clone()
            )
            var capture = (
                construction.reserve[Build]()
                .initialize(
                    Build(definition.try_clone(), construction.try_clone())
                )
                .share()
            )
            var made = Self.MemoryCache.make[
                Services, BusinessR, R, Loader, make_services, make_business
            ](config^, loader^, construction)
            return made^.fold_exit_with_unclassified[
                SharedSlot[Build], Self, Self._built
            ](capture^, construction)
        except error:
            return .refused(error^, None)

    def get[
        R: HasMemory
    ](self, var key: Self.K, mut construction: PreparedMemory) -> Effect[
        SharedValue[Self.A], SharedValue[Self.Error], R
    ]:
        from .get import get

        return get[Self.K, Self.A, Self.E, Self.B, Self.W, Self.D, R](
            self.memory, self.definition, self.gate, key^, construction
        )

    def invalidate[
        R: HasMemory & HasKeyValueStore
    ](self, var key: Self.K, mut construction: PreparedMemory) -> Effect[
        NoneType, SharedValue[Self.Error], R
    ]:
        from .lifecycle import invalidate

        comptime assert (
            R.Store.Error == Self.B
        ), "invalidation must use the declared backing provider"
        return invalidate[Self.K, Self.A, Self.E, Self.B, Self.W, Self.D, R](
            self, key^, construction
        )

    def shutdown[
        R: HasMemory
    ](self, mut construction: PreparedMemory) -> Effect[
        PoolEndStatus, SharedValue[Self.Error], R
    ]:
        return self.memory.shutdown[R](construction)
