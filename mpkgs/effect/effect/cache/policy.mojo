"""Cache retention, expiry and independent producer admission policies."""
from std.utils import Variant
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.outcome import Outcome, FailureReason, Defect, LibraryDefect
from ..memory.storage import PreparedMemory, MemoryError, SharedErasedLease
from ..time.schedule import Duration


@fieldwise_init
struct _NoRetention(ImplicitlyCopyable, Movable):
    pass


struct CacheCapacity(Equatable, ImplicitlyCopyable, Movable):
    """Settled retention capacity, independent of active producer admission."""

    var _arm: Variant[NoneType, UInt, _NoRetention]

    def __init__(out self):
        self._arm = Variant[NoneType, UInt, _NoRetention](NoneType())

    @staticmethod
    def unbounded() -> Self:
        return Self()

    @staticmethod
    def bounded(maximum: UInt) raises MemoryError -> Self:
        if maximum == 0:
            raise MemoryError(MemoryError.InvalidRange)
        var result = Self()
        result._arm = Variant[NoneType, UInt, _NoRetention](maximum)
        return result

    @staticmethod
    def no_retention() -> Self:
        var result = Self()
        result._arm = Variant[NoneType, UInt, _NoRetention](_NoRetention())
        return result

    def maximum(self) -> Optional[UInt]:
        if self._arm.isa[NoneType]():
            return None
        if self._arm.isa[UInt]():
            return self._arm[UInt]
        return UInt(0)

    def __eq__(self, other: Self) -> Bool:
        if self._arm.isa[NoneType]():
            return other._arm.isa[NoneType]()
        if self._arm.isa[_NoRetention]():
            return other._arm.isa[_NoRetention]()
        return other._arm.isa[UInt]() and self._arm[UInt] == other._arm[UInt]


@fieldwise_init
struct _PolicyFunctions[K: Movable & Deinitable, E: Movable & Deinitable](
    Movable
):
    var equal: def(Self.K, Self.K) thin -> Bool
    var cache_failure: def(Self.E) thin -> Bool


@fieldwise_init
struct _PolicyCapture[K: Movable & Deinitable, E: Movable & Deinitable](
    Movable
):
    var owner: SharedErasedLease
    var equal: def(
        Pointer[UInt8, MutUnsafeUntrackedOrigin], Self.K, Self.K
    ) thin -> Bool
    var cache_failure: def(
        Pointer[UInt8, MutUnsafeUntrackedOrigin], Self.E
    ) thin -> Bool


struct CachePolicy[K: Movable & Deinitable, E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    """Borrowing policy callbacks with stateless or counted captured ownership.
    """

    var capacity: CacheCapacity
    var _callbacks: Variant[
        _PolicyFunctions[Self.K, Self.E], _PolicyCapture[Self.K, Self.E]
    ]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()
        require_owned_capture[Self.E]()

    def __init__(
        out self,
        capacity: CacheCapacity,
        var callbacks: Variant[
            _PolicyFunctions[Self.K, Self.E], _PolicyCapture[Self.K, Self.E]
        ],
    ):
        self.capacity = capacity
        self._callbacks = callbacks^

    @staticmethod
    def functions(
        capacity: CacheCapacity,
        equal: def(Self.K, Self.K) thin -> Bool,
        cache_failure: def(Self.E) thin -> Bool,
    ) -> Self:
        return Self(
            capacity,
            Variant[
                _PolicyFunctions[Self.K, Self.E], _PolicyCapture[Self.K, Self.E]
            ](_PolicyFunctions[Self.K, Self.E](equal, cache_failure)),
        )

    @staticmethod
    def captured[
        C: Movable & Deinitable,
        equal: def(C, Self.K, Self.K) thin -> Bool,
        cache_failure: def(C, Self.E) thin -> Bool,
    ](
        capacity: CacheCapacity, var capture: C, controls: PreparedMemory
    ) raises MemoryError -> Self:
        require_owned_capture[C]()
        var owner = controls.reserve[C]().initialize(capture^).erase().share()
        var callbacks = _PolicyCapture[Self.K, Self.E](
            owner^, Self._equal[C, equal], Self._cache_failure[C, cache_failure]
        )
        return Self(
            capacity,
            Variant[
                _PolicyFunctions[Self.K, Self.E], _PolicyCapture[Self.K, Self.E]
            ](callbacks^),
        )

    @staticmethod
    def _equal[
        C: Movable & Deinitable, callback: def(C, Self.K, Self.K) thin -> Bool
    ](
        capture: Pointer[UInt8, MutUnsafeUntrackedOrigin], left: Self.K, right: Self.K
    ) -> Bool:
        return callback(capture.unsafe_bitcast[C]()[], left, right)

    @staticmethod
    def _cache_failure[
        C: Movable & Deinitable, callback: def(C, Self.E) thin -> Bool
    ](capture: Pointer[UInt8, MutUnsafeUntrackedOrigin], error: Self.E) -> Bool:
        return callback(capture.unsafe_bitcast[C]()[], error)

    def equal(self, left: Self.K, right: Self.K) -> Bool:
        if self._callbacks.isa[_PolicyFunctions[Self.K, Self.E]]():
            return self._callbacks[_PolicyFunctions[Self.K, Self.E]].equal(
                left, right
            )
        ref callbacks = self._callbacks[_PolicyCapture[Self.K, Self.E]]
        return callbacks.equal(callbacks.owner._unsafe_data(), left, right)

    def cache_failure(self, error: Self.E) -> Bool:
        if self._callbacks.isa[_PolicyFunctions[Self.K, Self.E]]():
            return self._callbacks[
                _PolicyFunctions[Self.K, Self.E]
            ].cache_failure(error)
        ref callbacks = self._callbacks[_PolicyCapture[Self.K, Self.E]]
        return callbacks.cache_failure(callbacks.owner._unsafe_data(), error)

    def try_clone(self) raises MemoryError -> Self:
        if self._callbacks.isa[_PolicyFunctions[Self.K, Self.E]]():
            ref callbacks = self._callbacks[_PolicyFunctions[Self.K, Self.E]]
            return Self.functions(
                self.capacity, callbacks.equal, callbacks.cache_failure
            )
        ref callbacks = self._callbacks[_PolicyCapture[Self.K, Self.E]]
        var retained = _PolicyCapture[Self.K, Self.E](
            callbacks.owner.try_clone(),
            callbacks.equal,
            callbacks.cache_failure,
        )
        return Self(
            self.capacity,
            Variant[
                _PolicyFunctions[Self.K, Self.E], _PolicyCapture[Self.K, Self.E]
            ](retained^),
        )


@fieldwise_init
struct _OutcomeTtl[A: Movable & Deinitable, E: Movable & Deinitable](Movable):
    var owner: SharedErasedLease
    var invoke: def(
        Pointer[UInt8, MutUnsafeUntrackedOrigin],
        Outcome[Self.A, FailureReason[Self.E]],
    ) thin -> Outcome[Optional[Duration], Defect]


struct CacheTtl[A: Movable & Deinitable, E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    """Fixed lifetime or outcome-aware callback evaluated after settlement."""

    var _arm: Variant[
        Optional[Duration],
        def(
            Outcome[Self.A, FailureReason[Self.E]]
        ) thin -> Outcome[Optional[Duration], Defect],
        _OutcomeTtl[Self.A, Self.E],
    ]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()

    def __init__(
        out self,
        var arm: Variant[
            Optional[Duration],
            def(
                Outcome[Self.A, FailureReason[Self.E]]
            ) thin -> Outcome[Optional[Duration], Defect],
            _OutcomeTtl[Self.A, Self.E],
        ],
    ):
        self._arm = arm^

    @staticmethod
    def fixed(ttl: Optional[Duration] = None) -> Self:
        return Self(
            Variant[
                Optional[Duration],
                def(
                    Outcome[Self.A, FailureReason[Self.E]]
                ) thin -> Outcome[Optional[Duration], Defect],
                _OutcomeTtl[Self.A, Self.E],
            ](ttl)
        )

    @staticmethod
    def outcome(
        callback: def(Outcome[Self.A, FailureReason[Self.E]]) thin -> Outcome[
            Optional[Duration], Defect
        ]
    ) -> Self:
        return Self(
            Variant[
                Optional[Duration],
                def(
                    Outcome[Self.A, FailureReason[Self.E]]
                ) thin -> Outcome[Optional[Duration], Defect],
                _OutcomeTtl[Self.A, Self.E],
            ](callback)
        )

    @staticmethod
    def captured[
        C: Movable & Deinitable,
        callback: def(
            C, Outcome[Self.A, FailureReason[Self.E]]
        ) thin -> Outcome[Optional[Duration], Defect],
    ](var capture: C, controls: PreparedMemory) raises MemoryError -> Self:
        require_owned_capture[C]()
        var owner = controls.reserve[C]().initialize(capture^).erase().share()
        var payload = _OutcomeTtl[Self.A, Self.E](
            owner^, Self._invoke[C, callback]
        )
        return Self(
            Variant[
                Optional[Duration],
                def(
                    Outcome[Self.A, FailureReason[Self.E]]
                ) thin -> Outcome[Optional[Duration], Defect],
                _OutcomeTtl[Self.A, Self.E],
            ](payload^)
        )

    @staticmethod
    def _invoke[
        C: Movable & Deinitable,
        callback: def(
            C, Outcome[Self.A, FailureReason[Self.E]]
        ) thin -> Outcome[Optional[Duration], Defect],
    ](
        capture: Pointer[UInt8, MutUnsafeUntrackedOrigin],
        result: Outcome[Self.A, FailureReason[Self.E]],
    ) -> Outcome[Optional[Duration], Defect]:
        return callback(capture.unsafe_bitcast[C]()[], result)

    def select(
        self, result: Outcome[Self.A, FailureReason[Self.E]]
    ) -> Outcome[Optional[Duration], Defect]:
        if self._arm.isa[Optional[Duration]]():
            return Outcome[Optional[Duration], Defect].success(
                self._arm[Optional[Duration]]
            )
        if self._arm.isa[
            def(
                Outcome[Self.A, FailureReason[Self.E]]
            ) thin -> Outcome[Optional[Duration], Defect]
        ]():
            return self._arm[
                def(
                    Outcome[Self.A, FailureReason[Self.E]]
                ) thin -> Outcome[Optional[Duration], Defect]
            ](result)
        ref callback = self._arm[_OutcomeTtl[Self.A, Self.E]]
        return callback.invoke(callback.owner._unsafe_data(), result)

    def try_clone(self) raises MemoryError -> Self:
        if self._arm.isa[Optional[Duration]]():
            return Self.fixed(self._arm[Optional[Duration]])
        if self._arm.isa[
            def(
                Outcome[Self.A, FailureReason[Self.E]]
            ) thin -> Outcome[Optional[Duration], Defect]
        ]():
            return Self.outcome(
                self._arm[
                    def(
                        Outcome[Self.A, FailureReason[Self.E]]
                    ) thin -> Outcome[Optional[Duration], Defect]
                ]
            )
        ref callback = self._arm[_OutcomeTtl[Self.A, Self.E]]
        var retained = _OutcomeTtl[Self.A, Self.E](
            callback.owner.try_clone(), callback.invoke
        )
        return Self(
            Variant[
                Optional[Duration],
                def(
                    Outcome[Self.A, FailureReason[Self.E]]
                ) thin -> Outcome[Optional[Duration], Defect],
                _OutcomeTtl[Self.A, Self.E],
            ](retained^)
        )


@fieldwise_init
struct _AdmissionFactory[E: Movable & Deinitable](Movable):
    var owner: SharedErasedLease
    var invoke: def(Pointer[UInt8, MutUnsafeUntrackedOrigin]) thin -> Self.E


@fieldwise_init
struct _BoundedAdmission[E: Movable & Deinitable](Movable):
    var maximum: UInt
    var factory: Variant[def() thin -> Self.E, _AdmissionFactory[Self.E]]


struct CacheAdmission[E: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    """Independent active producer bound; joining producers consumes no slot."""

    var _arm: Variant[NoneType, _BoundedAdmission[Self.E]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()

    def __init__(
        out self,
        var arm: Variant[NoneType, _BoundedAdmission[Self.E]],
    ):
        self._arm = arm^

    @staticmethod
    def unbounded() -> Self:
        return Self(
            Variant[NoneType, _BoundedAdmission[Self.E]](NoneType()),
        )

    @staticmethod
    def bounded(
        maximum: UInt, capacity_error: def() thin -> Self.E
    ) raises MemoryError -> Self:
        if maximum == 0:
            raise MemoryError(MemoryError.InvalidRange)
        return Self(
            Variant[NoneType, _BoundedAdmission[Self.E]](
                _BoundedAdmission[Self.E](
                    maximum,
                    Variant[def() thin -> Self.E, _AdmissionFactory[Self.E]](
                        capacity_error
                    ),
                )
            ),
        )

    @staticmethod
    def captured[
        C: Movable & Deinitable, capacity_error: def(C) thin -> Self.E
    ](
        maximum: UInt, var capture: C, controls: PreparedMemory
    ) raises MemoryError -> Self:
        if maximum == 0:
            raise MemoryError(MemoryError.InvalidRange)
        require_owned_capture[C]()
        var owner = controls.reserve[C]().initialize(capture^).erase().share()
        var factory = _AdmissionFactory[Self.E](
            owner^, Self._invoke[C, capacity_error]
        )
        return Self(
            Variant[NoneType, _BoundedAdmission[Self.E]](
                _BoundedAdmission[Self.E](
                    maximum,
                    Variant[def() thin -> Self.E, _AdmissionFactory[Self.E]](
                        factory^
                    ),
                )
            ),
        )

    @staticmethod
    def _invoke[
        C: Movable & Deinitable, callback: def(C) thin -> Self.E
    ](capture: Pointer[UInt8, MutUnsafeUntrackedOrigin]) -> Self.E:
        return callback(capture.unsafe_bitcast[C]()[])

    def maximum(self) -> Optional[UInt]:
        if self._arm.isa[NoneType]():
            return None
        return self._arm[_BoundedAdmission[Self.E]].maximum

    def capacity_error(self) raises Defect -> Self.E:
        if self._arm.isa[NoneType]():
            raise Defect.library(LibraryDefect.MissingInterpreterOutcome)
        ref bounded = self._arm[_BoundedAdmission[Self.E]]
        if bounded.factory.isa[def() thin -> Self.E]():
            return bounded.factory[def() thin -> Self.E]()
        ref factory = bounded.factory[_AdmissionFactory[Self.E]]
        return factory.invoke(factory.owner._unsafe_data())

    def try_clone(self) raises MemoryError -> Self:
        if self._arm.isa[NoneType]():
            return Self.unbounded()
        ref bounded = self._arm[_BoundedAdmission[Self.E]]
        if bounded.factory.isa[def() thin -> Self.E]():
            return Self(
                Variant[NoneType, _BoundedAdmission[Self.E]](
                    _BoundedAdmission[Self.E](
                        bounded.maximum,
                        Variant[
                            def() thin -> Self.E, _AdmissionFactory[Self.E]
                        ](bounded.factory[def() thin -> Self.E]),
                    )
                )
            )
        ref factory = bounded.factory[_AdmissionFactory[Self.E]]
        var retained = _AdmissionFactory[Self.E](
            factory.owner.try_clone(), factory.invoke
        )
        return Self(
            Variant[NoneType, _BoundedAdmission[Self.E]](
                _BoundedAdmission[Self.E](
                    bounded.maximum,
                    Variant[def() thin -> Self.E, _AdmissionFactory[Self.E]](
                        retained^
                    ),
                )
            ),
        )
