"""Explicit dependency equality, retention, admission and expiry policies."""
from std.utils import Variant
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...memory.storage import PreparedMemory, SharedErasedLease, MemoryError
from ..config import CacheConfig, CacheOptions
from ..policy import CacheCapacity, CachePolicy, CacheAdmission, CacheTtl
from .errors import DependencyCacheError
from .values import DependencyValue
from .prepared_values import PreparedDependencyValue


@fieldwise_init
struct _Equality[T: Movable & Deinitable](Movable):
    var owner: SharedErasedLease
    var invoke: def(
        Pointer[UInt8, MutUnsafeUntrackedOrigin], Self.T, Self.T
    ) thin -> Bool


struct DependencyEqual[T: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var _arm: Variant[def(Self.T, Self.T) thin -> Bool, _Equality[Self.T]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()

    def __init__(
        out self,
        var arm: Variant[def(Self.T, Self.T) thin -> Bool, _Equality[Self.T]],
    ):
        self._arm = arm^

    @staticmethod
    def functions(equal: def(Self.T, Self.T) thin -> Bool) -> Self:
        return Self(
            Variant[def(Self.T, Self.T) thin -> Bool, _Equality[Self.T]](equal)
        )

    @staticmethod
    def captured[
        C: Movable & Deinitable, equal: def(C, Self.T, Self.T) thin -> Bool
    ](var capture: C, controls: PreparedMemory) raises MemoryError -> Self:
        require_owned_capture[C]()
        var owner = controls.reserve[C]().initialize(capture^).erase().share()
        return Self(
            Variant[def(Self.T, Self.T) thin -> Bool, _Equality[Self.T]](
                _Equality[Self.T](owner^, Self._invoke[C, equal])
            )
        )

    @staticmethod
    def _invoke[
        C: Movable & Deinitable, equal: def(C, Self.T, Self.T) thin -> Bool
    ](
        capture: Pointer[UInt8, MutUnsafeUntrackedOrigin], left: Self.T, right: Self.T
    ) -> Bool:
        return equal(capture.unsafe_bitcast[C]()[], left, right)

    def equal(self, left: Self.T, right: Self.T) -> Bool:
        if self._arm.isa[def(Self.T, Self.T) thin -> Bool]():
            return self._arm[def(Self.T, Self.T) thin -> Bool](left, right)
        ref callback = self._arm[_Equality[Self.T]]
        var result = callback.invoke(callback.owner._unsafe_data(), left, right)
        _ = callback.owner
        return result

    def try_clone(self) raises MemoryError -> Self:
        if self._arm.isa[def(Self.T, Self.T) thin -> Bool]():
            return Self.functions(self._arm[def(Self.T, Self.T) thin -> Bool])
        ref callback = self._arm[_Equality[Self.T]]
        return Self(
            Variant[def(Self.T, Self.T) thin -> Bool, _Equality[Self.T]](
                _Equality[Self.T](callback.owner.try_clone(), callback.invoke)
            )
        )


@fieldwise_init
struct _FailurePolicy[E: Movable & Deinitable](Movable):
    var owner: SharedErasedLease
    var invoke: def(Pointer[UInt8, MutUnsafeUntrackedOrigin], Self.E) thin -> Bool


struct DependencyFailurePolicy[E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var _arm: Variant[def(Self.E) thin -> Bool, _FailurePolicy[Self.E]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()

    def __init__(
        out self,
        var arm: Variant[def(Self.E) thin -> Bool, _FailurePolicy[Self.E]],
    ):
        self._arm = arm^

    @staticmethod
    def functions(cache_failure: def(Self.E) thin -> Bool) -> Self:
        return Self(
            Variant[def(Self.E) thin -> Bool, _FailurePolicy[Self.E]](
                cache_failure
            )
        )

    @staticmethod
    def captured[
        C: Movable & Deinitable, cache_failure: def(C, Self.E) thin -> Bool
    ](var capture: C, controls: PreparedMemory) raises MemoryError -> Self:
        require_owned_capture[C]()
        var owner = controls.reserve[C]().initialize(capture^).erase().share()
        return Self(
            Variant[def(Self.E) thin -> Bool, _FailurePolicy[Self.E]](
                _FailurePolicy[Self.E](owner^, Self._invoke[C, cache_failure])
            )
        )

    @staticmethod
    def _invoke[
        C: Movable & Deinitable, callback: def(C, Self.E) thin -> Bool
    ](capture: Pointer[UInt8, MutUnsafeUntrackedOrigin], error: Self.E) -> Bool:
        return callback(capture.unsafe_bitcast[C]()[], error)

    def cache_failure(self, error: Self.E) -> Bool:
        if self._arm.isa[def(Self.E) thin -> Bool]():
            return self._arm[def(Self.E) thin -> Bool](error)
        ref callback = self._arm[_FailurePolicy[Self.E]]
        var result = callback.invoke(callback.owner._unsafe_data(), error)
        _ = callback.owner
        return result

    def try_clone(self) raises MemoryError -> Self:
        if self._arm.isa[def(Self.E) thin -> Bool]():
            return Self.functions(self._arm[def(Self.E) thin -> Bool])
        ref callback = self._arm[_FailurePolicy[Self.E]]
        return Self(
            Variant[def(Self.E) thin -> Bool, _FailurePolicy[Self.E]](
                _FailurePolicy[Self.E](
                    callback.owner.try_clone(), callback.invoke
                )
            )
        )


@fieldwise_init
struct _Callbacks[K: Movable & Deinitable, E: Movable & Deinitable](Movable):
    var key_equal: DependencyEqual[Self.K]
    var failure: DependencyFailurePolicy[Self.E]

    @staticmethod
    def equal(capture: Self, left: Self.K, right: Self.K) -> Bool:
        return capture.key_equal.equal(left, right)

    @staticmethod
    def cache_failure(
        capture: Self, error: DependencyCacheError[Self.E]
    ) -> Bool:
        return error.with_load(
            lambda (value: Self.E) {
                capture
            } -> Bool: capture.failure.cache_failure(value)
        ).or_else(False)


def _active[E: Movable & Deinitable](maximum: Int) -> DependencyCacheError[E]:
    return DependencyCacheError[E].active_capacity(maximum)


def _maximum(value: UInt) raises MemoryError -> Int:
    if value == 0:
        raise MemoryError(MemoryError.InvalidRange)
    if value > UInt(Int.max):
        raise MemoryError(MemoryError.ValueTooLarge, Int.max, Int.max)
    return Int(value)


@fieldwise_init
struct DependencyCachePolicy[
    K: Movable & Deinitable,
    D: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
](Movable, UnsafeAuditedCapture):
    var retention: UInt
    var maximum_active: UInt
    var maximum_dependencies: UInt
    var key_equal: DependencyEqual[Self.K]
    var dependency_equal: DependencyEqual[Self.D]
    var cache_failure: DependencyFailurePolicy[Self.E]
    var ttl: CacheTtl[
        DependencyValue[Self.A, Self.D], DependencyCacheError[Self.E]
    ]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()
        require_owned_capture[Self.D]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()

    @staticmethod
    def functions(
        retention: UInt,
        maximum_active: UInt,
        maximum_dependencies: UInt,
        key_equal: def(Self.K, Self.K) thin -> Bool,
        dependency_equal: def(Self.D, Self.D) thin -> Bool,
        cache_failure: def(Self.E) thin -> Bool,
        var ttl: CacheTtl[
            DependencyValue[Self.A, Self.D], DependencyCacheError[Self.E]
        ],
    ) raises MemoryError -> Self:
        _ = _maximum(retention)
        _ = _maximum(maximum_active)
        _ = _maximum(maximum_dependencies)
        return Self(
            retention,
            maximum_active,
            maximum_dependencies,
            DependencyEqual[Self.K].functions(key_equal),
            DependencyEqual[Self.D].functions(dependency_equal),
            DependencyFailurePolicy[Self.E].functions(cache_failure),
            ttl^,
        )

    def into_cache_parts(
        deinit self, controls: PreparedMemory
    ) raises MemoryError -> Tuple[
        CacheConfig[Self.K, DependencyCacheError[Self.E]],
        CacheOptions[
            DependencyValue[Self.A, Self.D], DependencyCacheError[Self.E]
        ],
        DependencyEqual[Self.D],
        Int,
    ]:
        _ = _maximum(self.retention)
        var active = _maximum(self.maximum_active)
        var dependencies = _maximum(self.maximum_dependencies)
        comptime Callbacks = _Callbacks[Self.K, Self.E]
        var callbacks = Callbacks(self.key_equal^, self.cache_failure^)
        var policy = CachePolicy[Self.K, DependencyCacheError[Self.E]].captured[
            Callbacks, Callbacks.equal, Callbacks.cache_failure
        ](CacheCapacity.bounded(self.retention), callbacks^, controls)
        var admission = CacheAdmission[DependencyCacheError[Self.E]].captured[
            Int, _active[Self.E]
        ](self.maximum_active, active, controls)
        return (
            CacheConfig(policy^, None),
            CacheOptions(self.ttl^, admission^),
            self.dependency_equal^,
            dependencies,
        )


@fieldwise_init
struct DependencyCacheCoalescingPolicy[
    K: Movable & Deinitable, D: Movable & Deinitable
](Movable, UnsafeAuditedCapture):
    var maximum_active: UInt
    var maximum_dependencies: UInt
    var key_equal: DependencyEqual[Self.K]
    var dependency_equal: DependencyEqual[Self.D]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()
        require_owned_capture[Self.D]()

    @staticmethod
    def functions(
        maximum_active: UInt,
        maximum_dependencies: UInt,
        key_equal: def(Self.K, Self.K) thin -> Bool,
        dependency_equal: def(Self.D, Self.D) thin -> Bool,
    ) raises MemoryError -> Self:
        _ = _maximum(maximum_active)
        _ = _maximum(maximum_dependencies)
        return Self(
            maximum_active,
            maximum_dependencies,
            DependencyEqual[Self.K].functions(key_equal),
            DependencyEqual[Self.D].functions(dependency_equal),
        )

    @staticmethod
    def _never[E: Movable & Deinitable](error: E) -> Bool:
        return False

    def into_cache_parts[
        A: Movable & Deinitable, E: Movable & Deinitable
    ](deinit self, controls: PreparedMemory) raises MemoryError -> Tuple[
        CacheConfig[Self.K, DependencyCacheError[E]],
        CacheOptions[DependencyValue[A, Self.D], DependencyCacheError[E]],
        DependencyEqual[Self.D],
        Int,
    ]:
        var active = _maximum(self.maximum_active)
        var dependencies = _maximum(self.maximum_dependencies)
        comptime Callbacks = _Callbacks[Self.K, E]
        var callbacks = Callbacks(
            self.key_equal^,
            DependencyFailurePolicy[E].functions(Self._never[E]),
        )
        var policy = CachePolicy[Self.K, DependencyCacheError[E]].captured[
            Callbacks, Callbacks.equal, Callbacks.cache_failure
        ](CacheCapacity.no_retention(), callbacks^, controls)
        var admission = CacheAdmission[DependencyCacheError[E]].captured[
            Int, _active[E]
        ](self.maximum_active, active, controls)
        return (
            CacheConfig(policy^, None),
            CacheOptions(
                CacheTtl[
                    DependencyValue[A, Self.D], DependencyCacheError[E]
                ].fixed(),
                admission^,
            ),
            self.dependency_equal^,
            dependencies,
        )


@fieldwise_init
struct PreparedDependencyPolicy[
    K: Movable & Deinitable,
    D: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
](Movable, UnsafeAuditedCapture):
    var config: CacheConfig[Self.K, DependencyCacheError[Self.E]]
    var options: CacheOptions[
        PreparedDependencyValue[Self.A, Self.D], DependencyCacheError[Self.E]
    ]
    var dependency_equal: DependencyEqual[Self.D]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()
        require_owned_capture[Self.D]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()

    def into_cache_parts(
        deinit self,
    ) -> Tuple[
        CacheConfig[Self.K, DependencyCacheError[Self.E]],
        CacheOptions[
            PreparedDependencyValue[Self.A, Self.D],
            DependencyCacheError[Self.E],
        ],
        DependencyEqual[Self.D],
    ]:
        return self.config^, self.options^, self.dependency_equal^
