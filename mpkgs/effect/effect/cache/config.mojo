"""Cache configuration and immutable acquisition observations."""
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..memory.storage import MemoryError
from ..time.schedule import Duration
from .shared import SharedValue
from .policy import CacheCapacity, CachePolicy, CacheTtl, CacheAdmission


@fieldwise_init
struct CacheObservation(Equatable, ImplicitlyCopyable, Movable):
    var code: Int
    comptime Retained = 0
    comptime Shared = 1
    comptime Loaded = 2

    def __eq__(self, other: Self) -> Bool:
        return self.code == other.code


@fieldwise_init
struct CacheLookup[A: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var value: SharedValue[Self.A]
    var observation: CacheObservation

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()


@fieldwise_init
struct CacheConfig[K: Movable & Deinitable, E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    """Key policy and legacy fixed TTL; explicit options override this TTL."""

    var policy: CachePolicy[Self.K, Self.E]
    var ttl: Optional[Duration]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()
        require_owned_capture[Self.E]()

    def capacity(self) -> CacheCapacity:
        return self.policy.capacity

    def equal(self, left: Self.K, right: Self.K) -> Bool:
        return self.policy.equal(left, right)

    def cache_failure(self, error: Self.E) -> Bool:
        return self.policy.cache_failure(error)

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.policy.try_clone(), self.ttl)

    def into_policy(deinit self) -> CachePolicy[Self.K, Self.E]:
        return self.policy^


@fieldwise_init
struct CacheOptions[A: Movable & Deinitable, E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    """Outcome expiry overrides configuration TTL; active bound is independent.
    """

    var ttl: CacheTtl[Self.A, Self.E]
    var admission: CacheAdmission[Self.E]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.ttl.try_clone(), self.admission.try_clone())
