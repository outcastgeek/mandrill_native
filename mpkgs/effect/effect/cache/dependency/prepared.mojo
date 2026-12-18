"""Prepared dependency ownership over the existing scoped Cache engine."""
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...core.computation import Effect, HasMemory, _GraphState
from ...core.outcome import Outcome, FailureReason, Defect, LibraryDefect
from ...memory.storage import PreparedMemory, MemoryError, SharedSlot
from ...runtime.poll import ComposedOperation, RunContext
from ...runtime.max_cpu import HasMAXTaskProvider
from ...scope.owner import HasScope
from ...time.schedule import HasClock
from ...pool.resource import PoolEndStatus
from ..runtime import Cache
from ..entry import EntryKey
from ..prepared import CacheKey
from ..loader_layout import CacheLoaderDemand
import effect.cache.construction as _cache_construction
from ..errors import PreparedCacheRefusals
from ..config import CacheLookup
from ..shared import (
    SharedValue,
    Cell,
    PreparedSharedValuePool,
    PreparedSharedValueReservation,
)
from .errors import DependencyCacheError
from .policy import PreparedDependencyPolicy, DependencyEqual
from .prepared_values import (
    PreparedDependencyPool,
    PreparedDependencyWriter,
    PreparedDependencies,
    PreparedDependencyValue,
    DependencyWriterId,
)


from .prepared_storage import (
    PreparedDependencyStorage,
    PreparedDependencyPayloadIndex,
)


def _memory[
    E: Movable & Deinitable
](error: MemoryError) -> DependencyCacheError[E]:
    return DependencyCacheError[E].memory(error.copy())


def _load_error[
    E: Movable & Deinitable
](var error: E) -> DependencyCacheError[E]:
    return DependencyCacheError[E].load(error^)


@fieldwise_init
struct _PreparedUser[
    K: Movable & Deinitable,
    D: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    Load: def(var CacheKey[K], var PreparedDependencyWriter[D]) -> Effect[
        Tuple[A, PreparedDependencyWriter[D]], E, R
    ],
](
    Movable,
    UnsafeAuditedCapture,
    def(
        var EntryKey[K], var PreparedDependencyWriter[D]
    ) -> Effect[Tuple[A, PreparedDependencyWriter[D]], E, R],
):
    var owner: Self.Load

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Load]()

    def __call__(
        self,
        var key: EntryKey[Self.K],
        var writer: PreparedDependencyWriter[Self.D],
    ) -> Effect[
        Tuple[Self.A, PreparedDependencyWriter[Self.D]], Self.E, Self.R
    ]:
        var owner, origin = key^.into_parts()
        var prepared = CacheKey[Self.K](Cell(owner^), origin.take())
        return self.owner(prepared^, writer^)


def _snapshot(source: RunContext) raises MemoryError -> RunContext:
    var result = RunContext()
    result.trace = source.trace.try_clone()
    if case .some(ref frames) = source._work_frames:
        result._work_frames = frames.try_clone()
    if case .some(ref frames) = source._cleanup_frames:
        result._cleanup_frames = frames.try_clone()
    if case .some(ref bank) = source._root_cancellations:
        result._root_cancellations = bank.try_clone()
    if case .some(ref bank) = source._child_cancellations:
        result._child_cancellations = bank.try_clone()
    return result^


@fieldwise_init
struct _LoadCapture[
    K: Movable & Deinitable,
    D: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    Load: def(var EntryKey[K], var PreparedDependencyWriter[D]) -> Effect[
        Tuple[A, PreparedDependencyWriter[D]], E, R
    ],
](Movable, UnsafeAuditedCapture):
    var owner: SharedSlot[Self.Load]
    var key: EntryKey[Self.K]
    var pool: PreparedDependencyPool[Self.D]
    var values: Optional[PreparedSharedValuePool[Self.A]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Load]()
        require_owned_capture[Self.K]()
        require_owned_capture[Self.D]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()


struct _LoadOperation[
    K: Movable & Deinitable,
    D: Movable & Deinitable,
    Value: Movable & Deinitable,
    Domain: Movable & Deinitable,
    R: HasMemory & Deinitable,
    Load: def(var EntryKey[K], var PreparedDependencyWriter[D]) -> Effect[
        Tuple[Value, PreparedDependencyWriter[D]], Domain, R
    ],
](ComposedOperation, UnsafeAuditedCapture):
    comptime A = PreparedDependencyValue[Self.Value, Self.D]
    comptime Error = DependencyCacheError[Self.Domain]
    comptime E = FailureReason[Self.Error]
    comptime Writer = PreparedDependencyWriter[Self.D]
    comptime Result = Tuple[Self.Value, Self.Writer]
    comptime Capture = _LoadCapture[
        Self.K, Self.D, Self.Value, Self.Domain, Self.R, Self.Load
    ]
    var recipe: Effect[Self.Result, Self.Error, Self.R]
    var cursor: _GraphState[Self.Result, Self.Error, Self.R]
    var environment: Pointer[Self.R, MutUnsafeUntrackedOrigin]
    var context: RunContext
    var pool: PreparedDependencyPool[Self.D]
    var expected: Optional[DependencyWriterId]
    var reservation: Optional[PreparedSharedValueReservation[Self.Value]]
    var done: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        Self.Capture.audit_capture()
        require_owned_capture[Self.R]()
        # The enclosing graph pins R through pending settlement and retirement.

    def __init__(
        out self,
        var recipe: Effect[Self.Result, Self.Error, Self.R],
        mut env: Self.R,
        var context: RunContext,
        var pool: PreparedDependencyPool[Self.D],
        expected: Optional[DependencyWriterId],
        var reservation: PreparedSharedValueReservation[Self.Value],
    ):
        self.recipe = recipe^
        self.cursor = _GraphState[Self.Result, Self.Error, Self.R]()
        self.environment = Pointer[Self.R, MutUnsafeUntrackedOrigin](
            unsafe_from_address=Int(Pointer(to=env))
        )
        self.context = context^
        self.pool = pool^
        self.expected = expected
        self.reservation = reservation^
        self.done = False

    def __deinit__(deinit self):
        _ = self.cursor^
        _ = self.recipe^
        _ = self.reservation^
        _ = self.pool^
        _ = self.context^

    @staticmethod
    def start(
        capture: Self.Capture, mut env: Self.R, context: RunContext
    ) raises MemoryError -> Self:
        var pool = capture.pool.try_clone()
        var snapshot = _snapshot(context)
        var memory = context.work_memory(env.memory())
        var retained_key = capture.key.try_clone()
        var writer = pool.try_writer()
        var expected = writer.id()
        var reservation: PreparedSharedValueReservation[Self.Value]
        if capture.values:
            reservation = capture.values.value().reserve()
        else:
            reservation = PreparedSharedValueReservation[Self.Value](memory)
        var source = capture.owner.value()(retained_key^, writer^)
        var mapped = source^.map_error[
            Self.Error, _load_error[Self.Domain], _memory[Self.Domain]
        ](memory)
        return Self(mapped^, env, snapshot^, pool^, expected, reservation^)

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))

    def request_interrupt(mut self):
        self.cursor._request_interrupt()

    def settle_driver_loss(mut self) -> Self.E:
        var reason = self.cursor._unsafe_settle_driver_loss(
            self.recipe, self.environment[], self.context
        )
        self.done = True
        self.reservation = None
        if reason:
            return reason.take()
        return self.driver_lost()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        if self.done:
            return None
        var ready = self.cursor._unsafe_poll(
            self.recipe, self.environment[], context
        )
        if not ready:
            return None
        self.done = True
        var result: Self.Result
        try:
            result = ready.take().take()
        except reason:
            self.reservation = None
            return Outcome[Self.A, Self.E].failure(reason^)
        var value, writer = result^
        if writer.id() != self.expected or not self.pool.accepts(writer):
            self.reservation = None
            return Outcome[Self.A, Self.E].failure(
                Self.E.expected(
                    Self.Error.memory(
                        MemoryError(MemoryError.UnsupportedRunContract)
                    )
                )
            )
        if self.pool.logical_width and writer.observed > writer.maximum:
            self.reservation = None
            return Outcome[Self.A, Self.E].failure(
                Self.E.expected(
                    Self.Error.dependency_capacity(
                        writer.maximum, writer.observed
                    )
                )
            )
        try:
            var dependencies = writer^.finish()
            return Outcome[Self.A, Self.E].success(
                Self.A(self.reservation.take().publish(value^), dependencies^)
            )
        except error:
            self.reservation = None
            return Outcome[Self.A, Self.E].failure(
                Self.E.expected(Self.Error.memory(error^))
            )


@fieldwise_init
struct _Load[
    K: Movable & Deinitable,
    D: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    Load: def(var EntryKey[K], var PreparedDependencyWriter[D]) -> Effect[
        Tuple[A, PreparedDependencyWriter[D]], E, R
    ],
](
    Movable,
    UnsafeAuditedCapture,
    def(
        var EntryKey[K],
    ) -> Effect[PreparedDependencyValue[A, D], DependencyCacheError[E], R],
):
    var owner: SharedSlot[Self.Load]
    var pool: PreparedDependencyPool[Self.D]
    var values: Optional[PreparedSharedValuePool[Self.A]]
    var controls: PreparedMemory

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Load]()
        require_owned_capture[Self.K]()
        require_owned_capture[Self.D]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()

    def __call__(
        self, var key: EntryKey[Self.K]
    ) -> Effect[
        PreparedDependencyValue[Self.A, Self.D],
        DependencyCacheError[Self.E],
        Self.R,
    ]:
        comptime Capture = _LoadCapture[
            Self.K, Self.D, Self.A, Self.E, Self.R, Self.Load
        ]
        comptime Op = _LoadOperation[
            Self.K, Self.D, Self.A, Self.E, Self.R, Self.Load
        ]
        comptime Recipe = Effect[
            PreparedDependencyValue[Self.A, Self.D],
            DependencyCacheError[Self.E],
            Self.R,
        ]
        try:
            var values: Optional[PreparedSharedValuePool[Self.A]] = None
            if self.values:
                values = self.values.value().try_clone()
            var capture = Capture(
                self.owner.try_clone(),
                key.try_clone(),
                self.pool.try_clone(),
                values^,
            )
            var controls = self.controls.try_clone()
            return Recipe.pending_reason_fallible[
                Capture, Op, Op.start, _memory[Self.E]
            ](capture^, controls)
        except error:
            return Recipe.refused(error^, _memory[Self.E])


@fieldwise_init
struct _PreparedAdapter[
    K: Movable & Deinitable,
    D: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    Load: def(var EntryKey[K], var PreparedDependencyWriter[D]) -> Effect[
        Tuple[A, PreparedDependencyWriter[D]], E, R
    ],
](
    Movable,
    UnsafeAuditedCapture,
    def(
        var CacheKey[K],
    ) -> Effect[PreparedDependencyValue[A, D], DependencyCacheError[E], R],
):
    var load: _Load[Self.K, Self.D, Self.A, Self.E, Self.R, Self.Load]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Load]()

    def __call__(
        self, var key: CacheKey[Self.K]
    ) -> Effect[
        PreparedDependencyValue[Self.A, Self.D],
        DependencyCacheError[Self.E],
        Self.R,
    ]:
        return self.load(key^.into_entry_key())


@fieldwise_init
struct _FacadeCapture[
    D: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](Movable, UnsafeAuditedCapture):
    var pool: PreparedDependencyPool[Self.D]
    var values: Optional[PreparedSharedValuePool[Self.A]]
    var refusals: Optional[PreparedCacheRefusals[DependencyCacheError[Self.E]]]
    var equal: DependencyEqual[Self.D]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.D]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()


def _refused[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](var error: MemoryError) -> Effect[A, E, R]:
    var result = Effect[A, E, R]()
    result._set_refusal(error^)
    return result^


@fieldwise_init
struct PreparedDependencyCache[
    K: Movable & Deinitable,
    D: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
](Movable, UnsafeAuditedCapture):
    comptime Value = PreparedDependencyValue[Self.A, Self.D]
    comptime Error = DependencyCacheError[Self.E]
    comptime Base = Cache[Self.K, Self.Value, Self.Error]
    var cache: Self.Base
    var pool: PreparedDependencyPool[Self.D]
    var values: Optional[PreparedSharedValuePool[Self.A]]
    var refusals: Optional[PreparedCacheRefusals[Self.Error]]
    var equal: DependencyEqual[Self.D]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()
        require_owned_capture[Self.D]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()

    def try_clone(self) raises MemoryError -> Self:
        var values: Optional[PreparedSharedValuePool[Self.A]] = None
        var refusals: Optional[PreparedCacheRefusals[Self.Error]] = None
        if self.values:
            values = self.values.value().try_clone()
        if self.refusals:
            refusals = self.refusals.value().try_clone()
        return Self(
            self.cache.try_clone(),
            self.pool.try_clone(),
            values^,
            refusals^,
            self.equal.try_clone(),
        )

    @staticmethod
    def loader_demand_for[
        Services: HasMemory & HasClock & HasMAXTaskProvider & Deinitable,
        BusinessR: HasMemory & Deinitable,
        Load: def(
            var CacheKey[Self.K], var PreparedDependencyWriter[Self.D]
        ) -> Effect[
            Tuple[Self.A, PreparedDependencyWriter[Self.D]], Self.E, BusinessR
        ],
        make_business: def(Services) thin raises MemoryError -> BusinessR,
    ]() -> CacheLoaderDemand:
        comptime User = _PreparedUser[
            Self.K, Self.D, Self.A, Self.E, BusinessR, Load
        ]
        comptime Wrapped = _PreparedAdapter[
            Self.K, Self.D, Self.A, Self.E, BusinessR, User
        ]
        return _cache_construction.prepared_loader_demand_for[
            Self.K,
            Self.Value,
            Self.Error,
            Services,
            BusinessR,
            Wrapped,
            make_business,
        ]()

    @staticmethod
    def make[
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
        comptime User = Load
        comptime Wrapped = _Load[
            Self.K, Self.D, Self.A, Self.E, BusinessR, User
        ]
        try:
            var config, options, equal = policy^.into_cache_parts()
            var owner = construction.reserve[User]().initialize(load^).share()
            var wrapped = Wrapped(
                owner^, pool.try_clone(), None, construction.try_clone()
            )
            var capture = _FacadeCapture[Self.D, Self.A, Self.E](
                pool^, None, None, equal^
            )
            var program = Self.Base.make_with_prepared_index[
                Services,
                BusinessR,
                R,
                Wrapped,
                make_services,
                make_business,
                type_of(_memory[Self.E]),
            ](
                config^,
                options^,
                index^,
                _memory[Self.E],
                wrapped^,
                construction,
            )
            return program^.fold_exit_with_unclassified[
                _FacadeCapture[Self.D, Self.A, Self.E], Self, Self._finish
            ](capture^, construction)
        except error:
            return _refused[Self, SharedValue[Self.Error], R](error^)

    @staticmethod
    def _configured[
        mode: Int,
        Services: HasMemory & HasClock & HasMAXTaskProvider & Deinitable,
        BusinessR: HasMemory & Deinitable,
        R: HasMemory & HasScope,
        Load: def(
            var CacheKey[Self.K], var PreparedDependencyWriter[Self.D]
        ) -> Effect[
            Tuple[Self.A, PreparedDependencyWriter[Self.D]], Self.E, BusinessR
        ],
        make_services: def(R) thin raises MemoryError -> Services,
        make_business: def(Services) thin raises MemoryError -> BusinessR,
    ](
        var policy: PreparedDependencyPolicy[Self.K, Self.D, Self.A, Self.E],
        var storage: PreparedDependencyStorage[Self.K, Self.D, Self.A, Self.E],
        var pool: PreparedDependencyPool[Self.D],
        var refusals: Optional[PreparedCacheRefusals[Self.Error]],
        var load: Load,
        mut construction: PreparedMemory,
    ) -> Effect[Self, SharedValue[Self.Error], R] where (
        R.E == SharedValue[Self.Error]
    ):
        comptime User = _PreparedUser[
            Self.K, Self.D, Self.A, Self.E, BusinessR, Load
        ]
        comptime Wrapped = _PreparedAdapter[
            Self.K, Self.D, Self.A, Self.E, BusinessR, User
        ]
        try:
            var config, options, equal = policy^.into_cache_parts()
            var cache_storage, values = storage^.take_parts()
            var owner = (
                construction.reserve[User]().initialize(User(load^)).share()
            )
            var wrapped = Wrapped(
                _Load[Self.K, Self.D, Self.A, Self.E, BusinessR, User](
                    owner^,
                    pool.try_clone(),
                    values.try_clone(),
                    construction.try_clone(),
                )
            )
            var retained_refusals: Optional[
                PreparedCacheRefusals[Self.Error]
            ] = None
            if refusals:
                retained_refusals = refusals.value().try_clone()
            var capture = _FacadeCapture[Self.D, Self.A, Self.E](
                pool^, values^, retained_refusals^, equal^
            )
            var program: Effect[Self.Base, SharedValue[Self.Error], R]
            comptime if mode == 0:
                program = Self.Base.make_prepared[
                    Services,
                    BusinessR,
                    R,
                    Wrapped,
                    make_services,
                    make_business,
                    type_of(_memory[Self.E]),
                ](
                    config^,
                    options^,
                    cache_storage^,
                    _memory[Self.E],
                    wrapped^,
                    construction,
                )
            elif mode == 1:
                program = Self.Base.make_prepared_with_refusals[
                    Services,
                    BusinessR,
                    R,
                    Wrapped,
                    make_services,
                    make_business,
                ](
                    config^,
                    options^,
                    cache_storage^,
                    refusals.take(),
                    wrapped^,
                    construction,
                )
            else:
                var admission = options.admission.try_clone()
                program = Self.Base.make_prepared_independent[
                    Services,
                    BusinessR,
                    R,
                    Wrapped,
                    make_services,
                    make_business,
                ](
                    admission^,
                    cache_storage^,
                    refusals.take(),
                    wrapped^,
                    construction,
                )
            return program^.fold_exit_with_unclassified[
                _FacadeCapture[Self.D, Self.A, Self.E], Self, Self._finish
            ](capture^, construction)
        except error:
            return _refused[Self, SharedValue[Self.Error], R](error^)

    @staticmethod
    def make_prepared[
        Services: HasMemory & HasClock & HasMAXTaskProvider & Deinitable,
        BusinessR: HasMemory & Deinitable,
        R: HasMemory & HasScope,
        Load: def(
            var CacheKey[Self.K], var PreparedDependencyWriter[Self.D]
        ) -> Effect[
            Tuple[Self.A, PreparedDependencyWriter[Self.D]], Self.E, BusinessR
        ],
        make_services: def(R) thin raises MemoryError -> Services,
        make_business: def(Services) thin raises MemoryError -> BusinessR,
    ](
        var policy: PreparedDependencyPolicy[Self.K, Self.D, Self.A, Self.E],
        var storage: PreparedDependencyStorage[Self.K, Self.D, Self.A, Self.E],
        var pool: PreparedDependencyPool[Self.D],
        var load: Load,
        mut construction: PreparedMemory,
    ) -> Effect[Self, SharedValue[Self.Error], R] where (
        R.E == SharedValue[Self.Error]
    ):
        return Self._configured[
            0, Services, BusinessR, R, Load, make_services, make_business
        ](policy^, storage^, pool^, None, load^, construction)

    @staticmethod
    def make_prepared_with_refusals[
        Services: HasMemory & HasClock & HasMAXTaskProvider & Deinitable,
        BusinessR: HasMemory & Deinitable,
        R: HasMemory & HasScope,
        Load: def(
            var CacheKey[Self.K], var PreparedDependencyWriter[Self.D]
        ) -> Effect[
            Tuple[Self.A, PreparedDependencyWriter[Self.D]], Self.E, BusinessR
        ],
        make_services: def(R) thin raises MemoryError -> Services,
        make_business: def(Services) thin raises MemoryError -> BusinessR,
    ](
        var policy: PreparedDependencyPolicy[Self.K, Self.D, Self.A, Self.E],
        var storage: PreparedDependencyStorage[Self.K, Self.D, Self.A, Self.E],
        var pool: PreparedDependencyPool[Self.D],
        var refusals: PreparedCacheRefusals[Self.Error],
        var load: Load,
        mut construction: PreparedMemory,
    ) -> Effect[Self, SharedValue[Self.Error], R] where (
        R.E == SharedValue[Self.Error]
    ):
        return Self._configured[
            1, Services, BusinessR, R, Load, make_services, make_business
        ](policy^, storage^, pool^, Optional(refusals^), load^, construction)

    @staticmethod
    def make_prepared_independent[
        Services: HasMemory & HasClock & HasMAXTaskProvider & Deinitable,
        BusinessR: HasMemory & Deinitable,
        R: HasMemory & HasScope,
        Load: def(
            var CacheKey[Self.K], var PreparedDependencyWriter[Self.D]
        ) -> Effect[
            Tuple[Self.A, PreparedDependencyWriter[Self.D]], Self.E, BusinessR
        ],
        make_services: def(R) thin raises MemoryError -> Services,
        make_business: def(Services) thin raises MemoryError -> BusinessR,
    ](
        var policy: PreparedDependencyPolicy[Self.K, Self.D, Self.A, Self.E],
        var storage: PreparedDependencyStorage[Self.K, Self.D, Self.A, Self.E],
        var pool: PreparedDependencyPool[Self.D],
        var refusals: PreparedCacheRefusals[Self.Error],
        var load: Load,
        mut construction: PreparedMemory,
    ) -> Effect[Self, SharedValue[Self.Error], R] where (
        R.E == SharedValue[Self.Error]
    ):
        return Self._configured[
            2, Services, BusinessR, R, Load, make_services, make_business
        ](policy^, storage^, pool^, Optional(refusals^), load^, construction)

    @staticmethod
    def _finish(
        capture: _FacadeCapture[Self.D, Self.A, Self.E],
        var source: Outcome[Self.Base, FailureReason[SharedValue[Self.Error]]],
    ) -> Outcome[Self, FailureReason[SharedValue[Self.Error]]]:
        var cache: Self.Base
        try:
            cache = source^.take()
        except reason:
            return Outcome[
                Self, FailureReason[SharedValue[Self.Error]]
            ].failure(reason^)
        try:
            var values: Optional[PreparedSharedValuePool[Self.A]] = None
            var refusals: Optional[PreparedCacheRefusals[Self.Error]] = None
            if capture.values:
                values = capture.values.value().try_clone()
            if capture.refusals:
                refusals = capture.refusals.value().try_clone()
            var pool = capture.pool.try_clone()
            var equal = capture.equal.try_clone()
            return Outcome[
                Self, FailureReason[SharedValue[Self.Error]]
            ].success(Self(cache^, pool^, values^, refusals^, equal^))
        except error:
            return Outcome[
                Self, FailureReason[SharedValue[Self.Error]]
            ].failure(cache.index_error(error))

    def get[
        R: HasMemory
    ](self, var key: Self.K, mut construction: PreparedMemory) -> Effect[
        SharedValue[Self.Value], SharedValue[Self.Error], R
    ]:
        return self.cache.get[R](key^, construction)

    def get_observed[
        R: HasMemory
    ](self, var key: Self.K, mut construction: PreparedMemory) -> Effect[
        CacheLookup[Self.Value], SharedValue[Self.Error], R
    ]:
        return self.cache.get_observed[R](key^, construction)

    def get_prepared[
        R: HasMemory
    ](
        self, var key: CacheKey[Self.K], mut construction: PreparedMemory
    ) -> Effect[SharedValue[Self.Value], SharedValue[Self.Error], R]:
        return self.cache.get_prepared[R](key^, construction)

    def try_get[
        R: HasMemory
    ](self, var key: Self.K, mut construction: PreparedMemory) -> Effect[
        Optional[SharedValue[Self.Value]], SharedValue[Self.Error], R
    ]:
        return self.cache.try_get[R](key^, construction)

    def try_writer(self) raises MemoryError -> PreparedDependencyWriter[Self.D]:
        return self.pool.try_writer()

    def dependency_capacity_error(
        self, maximum: Int, observed: Int
    ) raises MemoryError -> SharedValue[Self.Error]:
        try:
            return self.cache.share_expected_error(
                Self.Error.dependency_capacity(maximum, observed)
            )
        except error:
            if self.refusals:
                return self.refusals.value().memory(error)
            return SharedValue[Self.Error].prepare(
                self.cache._unsafe_inner.value().controls,
                Self.Error.memory(error^),
            )

    def set[
        R: HasMemory
    ](
        self,
        var key: Self.K,
        var value: Self.A,
        var writer: PreparedDependencyWriter[Self.D],
        mut construction: PreparedMemory,
    ) -> Effect[NoneType, SharedValue[Self.Error], R]:
        try:
            if not self.pool.accepts(writer):
                raise MemoryError(MemoryError.UnsupportedRunContract)
            var reservation: PreparedSharedValueReservation[Self.A]
            if self.values:
                reservation = self.values.value().reserve()
            else:
                reservation = PreparedSharedValueReservation[Self.A](
                    self.cache._unsafe_inner.value().controls
                )
            var dependencies = writer^.finish()
            return self.cache.set[R](
                key^,
                Self.Value(reservation^.publish(value^), dependencies^),
                construction,
            )
        except error:
            try:
                var shared: SharedValue[Self.Error]
                if self.refusals:
                    shared = self.refusals.value().memory(error)
                else:
                    shared = SharedValue[Self.Error].prepare(
                        self.cache._unsafe_inner.value().controls,
                        Self.Error.memory(error.copy()),
                    )
                var outcome = Outcome[
                    NoneType, FailureReason[SharedValue[Self.Error]]
                ].failure(
                    FailureReason[SharedValue[Self.Error]].expected(shared^)
                )
                return Effect[
                    NoneType, SharedValue[Self.Error], R
                ].from_exit_once_unclassified(outcome^, construction)
            except refusal:
                return _refused[NoneType, SharedValue[Self.Error], R](refusal^)

    def invalidate_dependency[
        R: HasMemory
    ](self, var dependency: Self.D, mut construction: PreparedMemory) -> Effect[
        NoneType, SharedValue[Self.Error], R
    ]:
        return invalidate_prepared_dependency[
            Self.K, Self.D, Self.A, Self.E, R
        ](self.cache, self.equal, dependency^, construction)

    def invalidate[
        R: HasMemory
    ](self, var key: Self.K, mut construction: PreparedMemory) -> Effect[
        NoneType, SharedValue[Self.Error], R
    ]:
        return self.cache.invalidate[R](key^, construction)

    def clear[
        R: HasMemory
    ](self, mut construction: PreparedMemory) -> Effect[
        NoneType, SharedValue[Self.Error], R
    ]:
        return self.cache.clear[R](construction)

    def shutdown[
        R: HasMemory
    ](self, mut construction: PreparedMemory) -> Effect[
        PoolEndStatus, SharedValue[Self.Error], R
    ]:
        return self.cache.shutdown[R](construction)


from .invalidation import invalidate_prepared_dependency
