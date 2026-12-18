"""Lazy scoped cache construction over selected controls and producer services."""
from std.utils.lock import BlockingSpinLock
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.computation import Effect, EffectConstruction, HasMemory
from ..core.outcome import (
    Outcome,
    FailureReason,
    PrimaryOutcome,
    CleanupRecord,
    Refusal,
    Defect,
    LibraryDefect,
)
from ..memory.storage import PreparedMemory, MemoryError, SharedSlot
from ..memory.cleanup import PreparedCleanupReservation, PreparedCleanupConfig
from ..runtime.poll import PendingOperation, RunContext
from ..runtime.service_driver import _ServiceDriver
from ..runtime.cancellation import Cancellation, LoaderCancellation
from ..runtime.max_cpu import HasMAXTaskProvider
from ..scope.owner import HasScope, ScopeOwner
from ..time.schedule import HasClock
from .shared import SharedValue, Cell
from .entry import EntryKey
from .index import CacheList, CacheIndex, CacheRevision, PreparedCacheIndex
from .config import CacheConfig, CacheOptions
from .policy import CachePolicy, CacheCapacity, CacheAdmission, CacheTtl
from .errors import CacheMemoryMapper, PreparedCacheRefusals
from .notification import CacheNotification, CacheRegistration
from .prepared import PreparedCacheStorage, CacheKey
from .runtime import (
    Cache,
    Entry,
    Diagnostic,
    CacheState,
    CacheShutdown,
    RetirementReservation,
    _CacheInner,
)
from .loader_layout import CacheLoaderDemand
from .driver import CacheDriver
from .lifecycle import CacheShutdownFinalizer, ShutdownOperation, _abandon


@fieldwise_init
struct _CacheClaim[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](Movable, UnsafeAuditedCapture):
    var cache: Cache[Self.K, Self.A, Self.E]
    var guard_cache: Cache[Self.K, Self.A, Self.E]
    var registration: Optional[CacheRegistration]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()

    def take_parts(
        deinit self,
    ) -> Tuple[
        Cache[Self.K, Self.A, Self.E],
        Cache[Self.K, Self.A, Self.E],
        Optional[CacheRegistration],
    ]:
        return self.cache^, self.guard_cache^, self.registration^

    def __deinit__(deinit self):
        _abandon(self.cache)
        _ = self.cache


def _finalize[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](
    var claim: _CacheClaim[K, A, E], primary: PrimaryOutcome[SharedValue[E]]
) -> CacheShutdownFinalizer[K, A, E]:
    var cache, guard_cache, registration = claim^.take_parts()
    return CacheShutdownFinalizer[K, A, E](
        ShutdownOperation[K, A, E](
            Optional(cache^),
            registration=registration^,
            guard_cache=Optional(guard_cache^),
        )
    )


def _install[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & HasScope,
](
    var cache: Cache[K, A, E],
    controls: PreparedMemory,
    mut env: R,
    var loss_context: RunContext,
) raises MemoryError -> _Made[K, A, E] where (R.E == SharedValue[E]):
    comptime assert (
        R.E == SharedValue[E]
    ), "cache containing scope must own SharedValue[E] reasons"
    # The scope release and its loss guard own their aliases and notification
    # before any cache handle can be published to a caller.
    var close = cache.try_clone()
    var guard_cache = cache.try_clone()
    var registration = cache._unsafe_inner.value().framed_closed.subscribe()
    var pending = Optional(
        _CacheClaim[K, A, E](close^, guard_cache^, Optional(registration^))
    )

    def construct() raises FailureReason[
        SharedValue[E]
    ] {mut pending} -> _CacheClaim[K, A, E]:
        return pending.take()

    # The equality contract proves the selected scope's exact domain. Mojo's
    # callback-type checking does not normalize this associated type spelling.
    var selected_scope = Pointer[ScopeOwner[SharedValue[E]], origin_of(env)](
        unsafe_from_address=Int(Pointer(to=env.scope()))
    )
    var scope = Pointer[ScopeOwner[SharedValue[E]], MutUnsafeUntrackedOrigin](
        unsafe_from_address=Int(selected_scope)
    )
    var rejections = _RejectionJoin[SharedValue[E]].prepare(
        controls, scope, loss_context^
    )
    try:
        _ = selected_scope[].acquire_pending[
            _CacheClaim[K, A, E],
            type_of(construct),
            CacheShutdownFinalizer[K, A, E],
            _finalize[K, A, E],
        ](controls, construct)
    except reason:
        return _Made[K, A, E](
            Optional(
                Outcome[Cache[K, A, E], FailureReason[SharedValue[E]]].failure(
                    reason^
                )
            )
        )
    # The canonical pending node retains env and this exact scope until the
    # child cursor settles. Its transient pointer never enters the cache owner.
    return _Made[K, A, E](
        Optional(
            Outcome[Cache[K, A, E], FailureReason[SharedValue[E]]].success(
                cache^
            )
        ),
        unsafe_scope=scope,
        unsafe_rejections=rejections^,
    )


@fieldwise_init
struct _DefectOperation[
    Value: Movable & Deinitable, Domain: Movable & Deinitable
](PendingOperation, UnsafeAuditedCapture):
    comptime A = Self.Value
    comptime E = FailureReason[Self.Domain]
    var reason: Optional[Defect]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Value]()
        require_owned_capture[Self.Domain]()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        if self.reason:
            return Outcome[Self.A, Self.E].failure(
                Self.E.defected(self.reason.take())
            )
        return None

    def request_interrupt(mut self):
        pass

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))


def _defect_factory[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](
    reason: Defect, mut env: R, context: RunContext
) raises MemoryError -> _DefectOperation[A, E]:
    return _DefectOperation[A, E](Optional(reason.try_clone()))


@fieldwise_init
struct _RetainedLoad[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    Load: def(EntryKey[K]) -> Effect[A, E, R],
](Movable, UnsafeAuditedCapture, def(EntryKey[K]) -> Effect[A, E, R]):
    var owner: SharedSlot[Self.Load]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Load]()

    def __call__(self, key: EntryKey[Self.K]) -> Effect[Self.A, Self.E, Self.R]:
        return self.owner.value()(key)


@fieldwise_init
struct _BorrowedLoad[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    Load: def(K) -> Effect[A, E, R],
](Movable, UnsafeAuditedCapture, def(EntryKey[K]) -> Effect[A, E, R]):
    var owner: SharedSlot[Self.Load]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Load]()

    def __call__(self, key: EntryKey[Self.K]) -> Effect[Self.A, Self.E, Self.R]:
        return self.owner.value()(key.value())


@fieldwise_init
struct _OwnedLoad[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    Load: def(var EntryKey[K]) -> Effect[A, E, R],
](Movable, UnsafeAuditedCapture, def(EntryKey[K]) -> Effect[A, E, R]):
    var owner: SharedSlot[Self.Load]
    var controls: PreparedMemory

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Load]()

    def __call__(self, key: EntryKey[Self.K]) -> Effect[Self.A, Self.E, Self.R]:
        if key.origin:
            return Effect[Self.A, Self.E, Self.R].pending_reason_unclassified[
                Defect,
                _DefectOperation[Self.A, Self.E],
                _defect_factory[Self.A, Self.E, Self.R],
            ](
                Defect.library(LibraryDefect.MissingInterpreterOutcome),
                self.controls,
            )
        try:
            var retained = key.try_clone()
            return self.owner.value()(retained^)
        except error:
            return Effect[Self.A, Self.E, Self.R].pending_reason_unclassified[
                Defect,
                _DefectOperation[Self.A, Self.E],
                _defect_factory[Self.A, Self.E, Self.R],
            ](Defect.from_memory(error), self.controls)


@fieldwise_init
struct _PreparedLoad[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    Load: def(var CacheKey[K]) -> Effect[A, E, R],
](Movable, UnsafeAuditedCapture, def(EntryKey[K]) -> Effect[A, E, R]):
    var owner: SharedSlot[Self.Load]
    var controls: PreparedMemory

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Load]()

    def __call__(self, key: EntryKey[Self.K]) -> Effect[Self.A, Self.E, Self.R]:
        if not key.origin:
            return Effect[Self.A, Self.E, Self.R].pending_reason_unclassified[
                Defect,
                _DefectOperation[Self.A, Self.E],
                _defect_factory[Self.A, Self.E, Self.R],
            ](
                Defect.library(LibraryDefect.MissingInterpreterOutcome),
                self.controls,
            )
        try:
            var prepared_key = CacheKey[Self.K](
                Cell[Self.K](key.owner.try_clone()),
                key.origin.value().try_clone(),
            )
            return self.owner.value()(prepared_key^)
        except error:
            return Effect[Self.A, Self.E, Self.R].pending_reason_unclassified[
                Defect,
                _DefectOperation[Self.A, Self.E],
                _defect_factory[Self.A, Self.E, Self.R],
            ](Defect.from_memory(error), self.controls)


def _driver_loader_demand_for[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    Services: HasMemory & HasClock & HasMAXTaskProvider & Deinitable,
    R: HasMemory & Deinitable,
    Load: def(EntryKey[K]) -> Effect[A, E, R],
    make_business: def(Services) thin raises MemoryError -> R,
]() -> CacheLoaderDemand:
    return CacheDriver[K, A, E].loader_demand_for[
        Services, R, _RetainedLoad[K, A, E, R, Load], make_business
    ]()


def loader_demand_for[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    Services: HasMemory & HasClock & HasMAXTaskProvider & Deinitable,
    R: HasMemory & Deinitable,
    Load: def(var EntryKey[K]) -> Effect[A, E, R],
    make_business: def(Services) thin raises MemoryError -> R,
]() -> CacheLoaderDemand:
    """Return compiler-derived loader controls for an owned EntryKey callback.

    No service, business environment or loader callback is constructed by this query.
    """
    return _driver_loader_demand_for[
        K, A, E, Services, R, _OwnedLoad[K, A, E, R, Load], make_business
    ]()


def borrowed_loader_demand_for[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    Services: HasMemory & HasClock & HasMAXTaskProvider & Deinitable,
    R: HasMemory & Deinitable,
    Load: def(K) -> Effect[A, E, R],
    make_business: def(Services) thin raises MemoryError -> R,
]() -> CacheLoaderDemand:
    """Return compiler-derived loader controls for a borrowed K callback.

    No service, business environment or loader callback is constructed by this query.
    """
    return _driver_loader_demand_for[
        K, A, E, Services, R, _BorrowedLoad[K, A, E, R, Load], make_business
    ]()


def prepared_loader_demand_for[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    Services: HasMemory & HasClock & HasMAXTaskProvider & Deinitable,
    R: HasMemory & Deinitable,
    Load: def(var CacheKey[K]) -> Effect[A, E, R],
    make_business: def(Services) thin raises MemoryError -> R,
]() -> CacheLoaderDemand:
    """Return compiler-derived loader controls for an owned CacheKey callback.

    No service, business environment or loader callback is constructed by this query.
    """
    return _driver_loader_demand_for[
        K, A, E, Services, R, _PreparedLoad[K, A, E, R, Load], make_business
    ]()


@fieldwise_init
struct _MakeCapture[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    BusinessR: HasMemory & Deinitable,
    Load: def(EntryKey[K]) -> Effect[A, E, BusinessR],
](Movable, UnsafeAuditedCapture):
    var config: CacheConfig[Self.K, Self.E]
    var options: CacheOptions[Self.A, Self.E]
    var load: SharedSlot[Self.Load]
    var selected_controls: Optional[PreparedMemory]
    var index: Optional[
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
    var mapper: CacheMemoryMapper[Self.E]
    var refusals: Optional[PreparedCacheRefusals[Self.E]]
    var independent: Bool
    var active_limit: Optional[UInt]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.Load]()


@fieldwise_init
struct _RejectionState[E: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var scope: Optional[Pointer[ScopeOwner[Self.E], MutUnsafeUntrackedOrigin]]
    var armed: Bool
    var reason: Optional[FailureReason[Self.E]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()
        # The canonical invocation retains the paired scope/R through join.
        # Preparation rollback never dereferences the inactive target.


def _poll_rejections[
    E: Movable & Deinitable
](state: SharedSlot[_RejectionState[E]], mut context: RunContext) -> Bool:
    var pointer = state._unsafe_mut_pointer()
    if not pointer[].armed:
        return True
    var settled, reason = (
        pointer[].scope.value()[]._poll_registration_rejections(context)
    )
    if not settled:
        return False
    pointer[].reason = reason^
    pointer[].armed = False
    pointer[].scope = None
    return True


struct _RejectionJoin[E: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    comptime Driver = _ServiceDriver[
        _RejectionState[Self.E], _poll_rejections[Self.E]
    ]
    var _state: SharedSlot[_RejectionState[Self.E]]
    var _driver: Optional[Self.Driver]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()
        require_owned_capture[Self.Driver]()

    def __init__(
        out self,
        var state: SharedSlot[_RejectionState[Self.E]],
        var driver: Self.Driver,
    ):
        self._state = state^
        self._driver = driver^

    @staticmethod
    def prepare(
        memory: PreparedMemory,
        scope: Pointer[ScopeOwner[Self.E], MutUnsafeUntrackedOrigin],
        var context: RunContext,
    ) raises MemoryError -> Self:
        var state = (
            memory.reserve[_RejectionState[Self.E]]()
            .initialize(_RejectionState[Self.E](scope, False, None))
            .share()
        )
        var driver = Self.Driver.prepare(memory, state.try_clone())
        var wake = (
            driver.payload.value()._unsafe_mut_pointer()[].context._wake.take()
        )
        context._wake = wake^
        context._wake_armed = False
        context.mask_depth = max(1, context.mask_depth)
        context._owns_wake_cancellation = False
        context._observes_wake_cancellation = False
        driver.payload.value()._unsafe_mut_pointer()[].context = context^
        return Self(state^, driver^)

    def arm(mut self):
        self._state._unsafe_mut_pointer()[].armed = True

    def disarm(mut self):
        self._state._unsafe_mut_pointer()[].armed = False
        self._state._unsafe_mut_pointer()[].scope = None

    def join(mut self) -> Optional[FailureReason[Self.E]]:
        if self._driver:
            self._driver.take().finish()
        if self._state.value().reason:
            return self._state._unsafe_mut_pointer()[].reason.take()
        return None

    def __deinit__(deinit self):
        _ = self.join()


struct _Made[
    K: Movable & Deinitable,
    Value: Movable & Deinitable,
    Domain: Movable & Deinitable,
](PendingOperation, UnsafeAuditedCapture):
    comptime A = Cache[Self.K, Self.Value, Self.Domain]
    comptime E = FailureReason[SharedValue[Self.Domain]]
    var result: Optional[Outcome[Self.A, Self.E]]
    var _unsafe_scope: Optional[
        Pointer[ScopeOwner[SharedValue[Self.Domain]], MutUnsafeUntrackedOrigin]
    ]
    var _rejections: Optional[_RejectionJoin[SharedValue[Self.Domain]]]

    def __init__(out self, var result: Optional[Outcome[Self.A, Self.E]]):
        self.result = result^
        self._unsafe_scope = None
        self._rejections = None

    def __init__(
        out self,
        var result: Optional[Outcome[Self.A, Self.E]],
        *,
        unsafe_scope: Pointer[
            ScopeOwner[SharedValue[Self.Domain]], MutUnsafeUntrackedOrigin
        ],
        var unsafe_rejections: _RejectionJoin[SharedValue[Self.Domain]],
    ):
        self.result = result^
        self._unsafe_scope = unsafe_scope
        unsafe_rejections.arm()
        self._rejections = unsafe_rejections^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()
        require_owned_capture[Self.Value]()
        require_owned_capture[Self.Domain]()
        # SAFETY: only _install supplies the exact containing scope pointer.
        # The canonical pending node retains the original mutable R until this
        # cursor and its loss settlement retire; no pointer escapes this cursor.

    def _drain_rejections(mut self, mut context: RunContext) -> Bool:
        if self._unsafe_scope:
            var settled, reason = (
                self._unsafe_scope.value()[]._poll_registration_rejections(
                    context
                )
            )
            if not settled:
                return False
            self._unsafe_scope = None
            self._rejections.value().disarm()
            if reason:
                self.result = Outcome[Self.A, Self.E].failure(reason.take())
        return True

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        if not self._drain_rejections(context):
            return None
        if self.result:
            return self.result.take()
        return None

    def request_interrupt(mut self):
        pass

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))

    def settle_driver_loss_outcome(mut self) -> Outcome[Self.A, Self.E]:
        if self._unsafe_scope:
            # Activation uses the worker admitted before scope registration.
            var rejections = self._rejections.take()
            var reason = rejections.join()
            self._unsafe_scope = None
            if reason:
                self.result = Outcome[Self.A, Self.E].failure(reason.take())
        if self.result:
            var result = self.result.take()
            if result.is_failure():
                return result^
            _ = result^
        return Outcome[Self.A, Self.E].failure(self.driver_lost())

    def settle_driver_loss(mut self) -> Self.E:
        var settled = self.settle_driver_loss_outcome()
        try:
            _ = settled^.take()
        except reason:
            return reason^
        return self.driver_lost()

    def __deinit__(deinit self):
        if self._unsafe_scope:
            _ = self.settle_driver_loss()


def _construct[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    Services: HasMemory & HasClock & HasMAXTaskProvider & Deinitable,
    BusinessR: HasMemory & Deinitable,
    R: HasMemory & HasScope,
    Load: def(EntryKey[K]) -> Effect[A, E, BusinessR],
    make_services: def(R) thin raises MemoryError -> Services,
    make_business: def(Services) thin raises MemoryError -> BusinessR,
](
    capture: _MakeCapture[K, A, E, BusinessR, Load],
    mut env: R,
    context: RunContext,
) raises MemoryError -> _Made[K, A, E] where (R.E == SharedValue[E]):
    comptime Result = Outcome[Cache[K, A, E], FailureReason[SharedValue[E]]]
    if context.interrupted():
        return _Made[K, A, E](
            Optional(
                Result.failure(FailureReason[SharedValue[E]].interrupted())
            )
        )
    var loss_context = context._cleanup_context()
    var controls: PreparedMemory
    if capture.selected_controls:
        controls = capture.selected_controls.value().try_clone()
    else:
        controls = env.memory().try_clone()
    var owner = controls.reserve[_CacheInner[K, A, E]]()
    var storage: Optional[
        PreparedCacheStorage[K, A, E, Entry[K, A, E], Diagnostic[K, A, E]]
    ] = None
    var index: Optional[
        PreparedCacheIndex[Entry[K, A, E], Diagnostic[K, A, E]]
    ] = None
    if capture.storage:
        storage = capture.storage.value().try_clone()
        index = storage.value().index.try_clone()
    elif capture.index:
        index = capture.index.value().try_clone()
    var retained: CacheIndex[Entry[K, A, E]]
    var active: CacheIndex[Entry[K, A, E]]
    var diagnostics: CacheList[Diagnostic[K, A, E]]
    var shutdown: CacheIndex[Entry[K, A, E]]
    if index:
        var maximum = capture.options.admission.maximum()
        if capture.active_limit and capture.active_limit.value() == 0:
            raise MemoryError(MemoryError.InvalidRange)
        if capture.active_limit:
            maximum = capture.active_limit
        if not maximum:
            raise MemoryError(MemoryError.UnsupportedRunContract)
        var active_bound = maximum.value()
        if active_bound > UInt(index.value().maximum_active):
            raise MemoryError(MemoryError.NoSlot)
        var retention = capture.config.capacity().maximum()
        if (
            not retention
            or retention.value() > UInt(Int.max)
            or active_bound > UInt(Int.max)
        ):
            raise MemoryError(MemoryError.UnsupportedRunContract)
        var required = PreparedCacheIndex[
            Entry[K, A, E], Diagnostic[K, A, E]
        ].index_width(Int(retention.value()), Int(active_bound))
        if required > index.value().width:
            raise MemoryError(MemoryError.NoSlot)
        retained = index.value().reserve()
        active = index.value().reserve_active()
        diagnostics = index.value().reserve_diagnostics()
        shutdown = index.value().reserve_shutdown()
    else:
        retained = CacheIndex[Entry[K, A, E]](controls)
        active = CacheIndex[Entry[K, A, E]](controls)
        diagnostics = CacheList[Diagnostic[K, A, E]](controls)
        shutdown = CacheIndex[Entry[K, A, E]](controls)
    var changed: CacheNotification
    var closed: CacheNotification
    var retirement: PreparedCleanupReservation[SharedValue[E]]
    var outcome_cleanup: Optional[PreparedCleanupConfig[SharedValue[E]]] = None
    if storage:
        changed = storage.value().payloads.changed.try_clone()
        closed = storage.value().payloads.closed.try_clone()
        retirement = storage.value().payloads.reserve_retirement()
        outcome_cleanup = storage.value().payloads.outcomes.cleanup.try_clone()
    else:
        changed = CacheNotification.ordinary(controls)
        closed = CacheNotification.ordinary(controls)
        retirement = PreparedCleanupReservation[SharedValue[E]](
            controls.reserve[CleanupRecord[SharedValue[E]]]()
        )
    var shutdown_retirement = RetirementReservation[E](
        retirement^, changed.subscribe()
    )
    var token: Cancellation
    if context._cancellation:
        token = context._cancellation.value().try_clone()
    elif context._external_cancellation:
        token = context._external_cancellation.value().try_clone()
    else:
        token = Cancellation.prepare(controls)
    var parent: LoaderCancellation
    if storage:
        parent = LoaderCancellation.bind(
            token, storage.value().payloads.cancellation, controls
        )
    else:
        parent = LoaderCancellation.ordinary(token, controls)
    var load = _RetainedLoad[K, A, E, BusinessR, Load](capture.load.try_clone())
    var services = make_services(env)
    var driver = CacheDriver[K, A, E].make[
        Services, BusinessR, type_of(load), make_business
    ](controls, services^, load^)
    var state = CacheState[K, A, E](
        False,
        CacheRevision(),
        retained^,
        active^,
        diagnostics^,
        CacheShutdown[E](),
        shutdown^,
        Optional(shutdown_retirement^),
        None,
    )
    var config = capture.config.try_clone()
    var options = capture.options.try_clone()
    var refusals: Optional[PreparedCacheRefusals[E]] = None
    if capture.refusals:
        refusals = capture.refusals.value().try_clone()
    var inner = _CacheInner[K, A, E](
        BlockingSpinLock(),
        state^,
        changed^,
        closed^,
        parent^,
        config^.into_policy(),
        options^,
        driver^,
        controls.try_clone(),
        index^,
        storage^,
        capture.independent,
        outcome_cleanup^,
        capture.mapper.try_clone(),
        refusals^,
        capture.active_limit,
    )
    var cache = Cache[K, A, E](owner^.initialize(inner^).share())
    return _install[K, A, E, R](cache^, controls, env, loss_context^)


def _factory[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    Services: HasMemory & HasClock & HasMAXTaskProvider & Deinitable,
    BusinessR: HasMemory & Deinitable,
    R: HasMemory & HasScope,
    Load: def(EntryKey[K]) -> Effect[A, E, BusinessR],
    make_services: def(R) thin raises MemoryError -> Services,
    make_business: def(Services) thin raises MemoryError -> BusinessR,
](
    capture: _MakeCapture[K, A, E, BusinessR, Load],
    mut env: R,
    context: RunContext,
) raises MemoryError -> _Made[K, A, E] where (R.E == SharedValue[E]):
    try:
        return _construct[
            K, A, E, Services, BusinessR, R, Load, make_services, make_business
        ](capture, env, context)
    except error:
        if capture.mapper.is_mapped():
            return _Made[K, A, E](
                Optional(
                    Outcome[
                        Cache[K, A, E], FailureReason[SharedValue[E]]
                    ].failure(capture.mapper.reason(error))
                )
            )
        raise error^


def _recipe[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    Services: HasMemory & HasClock & HasMAXTaskProvider & Deinitable,
    BusinessR: HasMemory & Deinitable,
    R: HasMemory & HasScope,
    Load: def(EntryKey[K]) -> Effect[A, E, BusinessR],
    make_services: def(R) thin raises MemoryError -> Services,
    make_business: def(Services) thin raises MemoryError -> BusinessR,
](
    var config: CacheConfig[K, E],
    var options: CacheOptions[A, E],
    var load: Load,
    mut construction: PreparedMemory,
    *,
    var index: Optional[
        PreparedCacheIndex[Entry[K, A, E], Diagnostic[K, A, E]]
    ] = None,
    var storage: Optional[
        PreparedCacheStorage[K, A, E, Entry[K, A, E], Diagnostic[K, A, E]]
    ] = None,
    var mapper: CacheMemoryMapper[E],
    var refusals: Optional[PreparedCacheRefusals[E]] = None,
    independent: Bool = False,
    selected_controls: Bool = False,
    active_limit: Optional[UInt] = None,
    on_capacity: Optional[def(MemoryError) thin -> SharedValue[E]] = None,
) -> Effect[Cache[K, A, E], SharedValue[E], R] where (R.E == SharedValue[E]):
    comptime Capture = _MakeCapture[K, A, E, BusinessR, Load]
    try:
        var retained = construction.reserve[Load]().initialize(load^).share()
        var controls: Optional[PreparedMemory] = None
        if selected_controls:
            controls = construction.try_clone()
        var capture = Capture(
            config^,
            options^,
            retained^,
            controls^,
            index^,
            storage^,
            mapper^,
            refusals^,
            independent,
            active_limit,
        )
        if on_capacity:
            var selected = EffectConstruction[SharedValue[E], R](
                construction.try_clone(), on_capacity.value()
            )
            return Effect[
                Cache[K, A, E], SharedValue[E], R
            ].pending_reason_with_storage[
                Capture,
                _Made[K, A, E],
                _factory[
                    K,
                    A,
                    E,
                    Services,
                    BusinessR,
                    R,
                    Load,
                    make_services,
                    make_business,
                ],
            ](
                selected, capture^
            )
        return Effect[
            Cache[K, A, E], SharedValue[E], R
        ].pending_reason_unclassified[
            Capture,
            _Made[K, A, E],
            _factory[
                K,
                A,
                E,
                Services,
                BusinessR,
                R,
                Load,
                make_services,
                make_business,
            ],
        ](
            capture^, construction
        )
    except error:
        if on_capacity:
            return Effect[Cache[K, A, E], SharedValue[E], R].refused(
                error^, on_capacity.value()
            )
        return Effect[Cache[K, A, E], SharedValue[E], R].refused(error^)


def make_with_options[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    Services: HasMemory & HasClock & HasMAXTaskProvider & Deinitable,
    BusinessR: HasMemory & Deinitable,
    R: HasMemory & HasScope,
    Load: def(K) -> Effect[A, E, BusinessR],
    make_services: def(R) thin raises MemoryError -> Services,
    make_business: def(Services) thin raises MemoryError -> BusinessR,
](
    var config: CacheConfig[K, E],
    var options: CacheOptions[A, E],
    var load: Load,
    mut construction: PreparedMemory,
) -> Effect[Cache[K, A, E], SharedValue[E], R] where (R.E == SharedValue[E]):
    """Retain a borrowed-key recipe with explicit TTL and active admission.

    Construction is lazy: a run selects Services and registers shutdown in R.scope().
    """
    try:
        var retained = construction.reserve[Load]().initialize(load^).share()
        var adapted = _BorrowedLoad[K, A, E, BusinessR, Load](retained^)
        return _recipe[
            K,
            A,
            E,
            Services,
            BusinessR,
            R,
            type_of(adapted),
            make_services,
            make_business,
        ](
            config^,
            options^,
            adapted^,
            construction,
            mapper=CacheMemoryMapper[E].unmapped(),
        )
    except error:
        return Effect[Cache[K, A, E], SharedValue[E], R].refused(error^)


def make[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    Services: HasMemory & HasClock & HasMAXTaskProvider & Deinitable,
    BusinessR: HasMemory & Deinitable,
    R: HasMemory & HasScope,
    Load: def(K) -> Effect[A, E, BusinessR],
    make_services: def(R) thin raises MemoryError -> Services,
    make_business: def(Services) thin raises MemoryError -> BusinessR,
](
    var config: CacheConfig[K, E],
    var load: Load,
    mut construction: PreparedMemory,
) -> Effect[Cache[K, A, E], SharedValue[E], R] where (R.E == SharedValue[E]):
    """Retain a borrowed-key recipe with fixed configuration TTL and unbounded active admission.

    Construction is lazy: a run selects Services and registers shutdown in R.scope().
    """
    var options = CacheOptions[A, E](
        CacheTtl[A, E].fixed(config.ttl), CacheAdmission[E].unbounded()
    )
    return make_with_options[
        K, A, E, Services, BusinessR, R, Load, make_services, make_business
    ](config^, options^, load^, construction)


def make_with_shared_key[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    Services: HasMemory & HasClock & HasMAXTaskProvider & Deinitable,
    BusinessR: HasMemory & Deinitable,
    R: HasMemory & HasScope,
    Load: def(var EntryKey[K]) -> Effect[A, E, BusinessR],
    make_services: def(R) thin raises MemoryError -> Services,
    make_business: def(Services) thin raises MemoryError -> BusinessR,
](
    var config: CacheConfig[K, E],
    var options: CacheOptions[A, E],
    var load: Load,
    mut construction: PreparedMemory,
) -> Effect[Cache[K, A, E], SharedValue[E], R] where (R.E == SharedValue[E]):
    """Retain a recipe whose loader receives an owned shared EntryKey handle.

    Construction is lazy: a run selects Services and registers shutdown in R.scope().
    """
    try:
        var retained = construction.reserve[Load]().initialize(load^).share()
        var adapted = _OwnedLoad[K, A, E, BusinessR, Load](
            retained^, construction.try_clone()
        )
        return _recipe[
            K,
            A,
            E,
            Services,
            BusinessR,
            R,
            type_of(adapted),
            make_services,
            make_business,
        ](
            config^,
            options^,
            adapted^,
            construction,
            mapper=CacheMemoryMapper[E].unmapped(),
        )
    except error:
        return Effect[Cache[K, A, E], SharedValue[E], R].refused(error^)


def make_with_storage[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    Services: HasMemory & HasClock & HasMAXTaskProvider & Deinitable,
    BusinessR: HasMemory & Deinitable,
    R: HasMemory & HasScope,
    Load: def(var EntryKey[K]) -> Effect[A, E, BusinessR],
    make_services: def(R) thin raises MemoryError -> Services,
    make_business: def(Services) thin raises MemoryError -> BusinessR,
](
    var config: CacheConfig[K, E],
    var options: CacheOptions[A, E],
    var load: Load,
    mut construction: PreparedMemory,
) -> Effect[Cache[K, A, E], SharedValue[E], R] where (R.E == SharedValue[E]):
    """Retain an owned-key recipe and select construction memory for its runtime controls.

    Construction is lazy: a run selects Services and registers shutdown in R.scope().
    """
    try:
        var retained = construction.reserve[Load]().initialize(load^).share()
        var adapted = _OwnedLoad[K, A, E, BusinessR, Load](
            retained^, construction.try_clone()
        )
        return _recipe[
            K,
            A,
            E,
            Services,
            BusinessR,
            R,
            type_of(adapted),
            make_services,
            make_business,
        ](
            config^,
            options^,
            adapted^,
            construction,
            mapper=CacheMemoryMapper[E].unmapped(),
            selected_controls=True,
        )
    except error:
        return Effect[Cache[K, A, E], SharedValue[E], R].refused(error^)


def make_borrowed_with_storage[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    Services: HasMemory & HasClock & HasMAXTaskProvider & Deinitable,
    BusinessR: HasMemory & Deinitable,
    R: HasMemory & HasScope,
    Load: def(K) -> Effect[A, E, BusinessR],
    make_services: def(R) thin raises MemoryError -> Services,
    make_business: def(Services) thin raises MemoryError -> BusinessR,
](
    var config: CacheConfig[K, E],
    var options: CacheOptions[A, E],
    var load: Load,
    mut construction: PreparedMemory,
) -> Effect[Cache[K, A, E], SharedValue[E], R] where (R.E == SharedValue[E]):
    """Retain a borrowed-key recipe and select construction memory for its runtime controls.

    Construction is lazy: a run selects Services and registers shutdown in R.scope().
    """
    try:
        var retained = construction.reserve[Load]().initialize(load^).share()
        var adapted = _BorrowedLoad[K, A, E, BusinessR, Load](retained^)
        return _recipe[
            K,
            A,
            E,
            Services,
            BusinessR,
            R,
            type_of(adapted),
            make_services,
            make_business,
        ](
            config^,
            options^,
            adapted^,
            construction,
            mapper=CacheMemoryMapper[E].unmapped(),
            selected_controls=True,
        )
    except error:
        return Effect[Cache[K, A, E], SharedValue[E], R].refused(error^)


def make_with_prepared_index[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    Services: HasMemory & HasClock & HasMAXTaskProvider & Deinitable,
    BusinessR: HasMemory & Deinitable,
    R: HasMemory & HasScope,
    Load: def(var EntryKey[K]) -> Effect[A, E, BusinessR],
    make_services: def(R) thin raises MemoryError -> Services,
    make_business: def(Services) thin raises MemoryError -> BusinessR,
](
    var config: CacheConfig[K, E],
    var options: CacheOptions[A, E],
    var index: PreparedCacheIndex[Entry[K, A, E], Diagnostic[K, A, E]],
    var mapper: CacheMemoryMapper[E],
    var load: Load,
    mut construction: PreparedMemory,
) -> Effect[Cache[K, A, E], SharedValue[E], R] where (R.E == SharedValue[E]):
    """Select prepared membership rows and transfer an owned EntryKey to each loader.

    Construction is lazy: a run selects Services and registers shutdown in R.scope().
    """
    try:
        var retained = construction.reserve[Load]().initialize(load^).share()
        var adapted = _OwnedLoad[K, A, E, BusinessR, Load](
            retained^, construction.try_clone()
        )
        return _recipe[
            K,
            A,
            E,
            Services,
            BusinessR,
            R,
            type_of(adapted),
            make_services,
            make_business,
        ](
            config^,
            options^,
            adapted^,
            construction,
            mapper=mapper^,
            index=Optional(index^),
        )
    except error:
        return Effect[Cache[K, A, E], SharedValue[E], R].refused(error^)


def make_prepared[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    Services: HasMemory & HasClock & HasMAXTaskProvider & Deinitable,
    BusinessR: HasMemory & Deinitable,
    R: HasMemory & HasScope,
    Load: def(var CacheKey[K]) -> Effect[A, E, BusinessR],
    make_services: def(R) thin raises MemoryError -> Services,
    make_business: def(Services) thin raises MemoryError -> BusinessR,
](
    var config: CacheConfig[K, E],
    var options: CacheOptions[A, E],
    var storage: PreparedCacheStorage[
        K, A, E, Entry[K, A, E], Diagnostic[K, A, E]
    ],
    var mapper: CacheMemoryMapper[E],
    var load: Load,
    mut construction: PreparedMemory,
) -> Effect[Cache[K, A, E], SharedValue[E], R] where (R.E == SharedValue[E]):
    """Select prepared index, key and outcome storage with an owned CacheKey loader.

    Construction is lazy: a run selects Services and registers shutdown in R.scope().
    """
    try:
        var retained = construction.reserve[Load]().initialize(load^).share()
        var adapted = _PreparedLoad[K, A, E, BusinessR, Load](
            retained^, construction.try_clone()
        )
        return _recipe[
            K,
            A,
            E,
            Services,
            BusinessR,
            R,
            type_of(adapted),
            make_services,
            make_business,
        ](
            config^,
            options^,
            adapted^,
            construction,
            storage=Optional(storage^),
            mapper=mapper^,
        )
    except error:
        return Effect[Cache[K, A, E], SharedValue[E], R].refused(error^)


def make_prepared_with_refusals[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    Services: HasMemory & HasClock & HasMAXTaskProvider & Deinitable,
    BusinessR: HasMemory & Deinitable,
    R: HasMemory & HasScope,
    Load: def(var CacheKey[K]) -> Effect[A, E, BusinessR],
    make_services: def(R) thin raises MemoryError -> Services,
    make_business: def(Services) thin raises MemoryError -> BusinessR,
](
    var config: CacheConfig[K, E],
    var options: CacheOptions[A, E],
    var storage: PreparedCacheStorage[
        K, A, E, Entry[K, A, E], Diagnostic[K, A, E]
    ],
    var refusals: PreparedCacheRefusals[E],
    var load: Load,
    mut construction: PreparedMemory,
) -> Effect[Cache[K, A, E], SharedValue[E], R] where (R.E == SharedValue[E]):
    """Select prepared storage and separate memory and active refusal authorities.

    Construction is lazy: a run selects Services and registers shutdown in R.scope().
    """
    try:
        var retained = construction.reserve[Load]().initialize(load^).share()
        var adapted = _PreparedLoad[K, A, E, BusinessR, Load](
            retained^, construction.try_clone()
        )
        var mapper = refusals.memory_mapper()
        return _recipe[
            K,
            A,
            E,
            Services,
            BusinessR,
            R,
            type_of(adapted),
            make_services,
            make_business,
        ](
            config^,
            options^,
            adapted^,
            construction,
            storage=Optional(storage^),
            mapper=mapper^,
            refusals=Optional(refusals^),
        )
    except error:
        return Effect[Cache[K, A, E], SharedValue[E], R].refused(error^)


def make_prepared_independent[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    Services: HasMemory & HasClock & HasMAXTaskProvider & Deinitable,
    BusinessR: HasMemory & Deinitable,
    R: HasMemory & HasScope,
    Load: def(var CacheKey[K]) -> Effect[A, E, BusinessR],
    make_services: def(R) thin raises MemoryError -> Services,
    make_business: def(Services) thin raises MemoryError -> BusinessR,
](
    var admission: CacheAdmission[E],
    var storage: PreparedCacheStorage[
        K, A, E, Entry[K, A, E], Diagnostic[K, A, E]
    ],
    var refusals: PreparedCacheRefusals[E],
    var load: Load,
    mut construction: PreparedMemory,
) -> Effect[Cache[K, A, E], SharedValue[E], R] where (R.E == SharedValue[E]):
    """Create independent prepared work with no retained membership; its scope drains accepted loaders.

    Construction is lazy: a run selects Services and registers shutdown in R.scope().
    """
    var policy = CachePolicy[K, E].functions(
        CacheCapacity.no_retention(),
        lambda (left: K, right: K) -> Bool: False,
        lambda (error: E) -> Bool: False,
    )
    var config = CacheConfig[K, E](policy^, None)
    var options = CacheOptions[A, E](CacheTtl[A, E].fixed(), admission^)
    try:
        var retained = construction.reserve[Load]().initialize(load^).share()
        var adapted = _PreparedLoad[K, A, E, BusinessR, Load](
            retained^, construction.try_clone()
        )
        var mapper = refusals.memory_mapper()
        return _recipe[
            K,
            A,
            E,
            Services,
            BusinessR,
            R,
            type_of(adapted),
            make_services,
            make_business,
        ](
            config^,
            options^,
            adapted^,
            construction,
            storage=Optional(storage^),
            mapper=mapper^,
            refusals=Optional(refusals^),
            independent=True,
        )
    except error:
        return Effect[Cache[K, A, E], SharedValue[E], R].refused(error^)


def make_prepared_with_active_refusals[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    Services: HasMemory & HasClock & HasMAXTaskProvider & Deinitable,
    BusinessR: HasMemory & Deinitable,
    R: HasMemory & HasScope,
    Load: def(var CacheKey[K]) -> Effect[A, E, BusinessR],
    make_services: def(R) thin raises MemoryError -> Services,
    make_business: def(Services) thin raises MemoryError -> BusinessR,
](
    var config: CacheConfig[K, E],
    var ttl: CacheTtl[A, E],
    active: UInt,
    var storage: PreparedCacheStorage[
        K, A, E, Entry[K, A, E], Diagnostic[K, A, E]
    ],
    var refusals: PreparedCacheRefusals[E],
    var load: Load,
    mut construction: PreparedMemory,
) -> Effect[Cache[K, A, E], SharedValue[E], R] where (R.E == SharedValue[E]):
    """Select the physical prepared storage and a separate positive active-producer bound.

    Construction is lazy: a run selects Services and registers shutdown in R.scope().
    """
    var options = CacheOptions[A, E](ttl^, CacheAdmission[E].unbounded())
    try:
        var retained = construction.reserve[Load]().initialize(load^).share()
        var adapted = _PreparedLoad[K, A, E, BusinessR, Load](
            retained^, construction.try_clone()
        )
        var mapper = refusals.memory_mapper()
        return _recipe[
            K,
            A,
            E,
            Services,
            BusinessR,
            R,
            type_of(adapted),
            make_services,
            make_business,
        ](
            config^,
            options^,
            adapted^,
            construction,
            storage=Optional(storage^),
            mapper=mapper^,
            refusals=Optional(refusals^),
            active_limit=active,
        )
    except error:
        return Effect[Cache[K, A, E], SharedValue[E], R].refused(error^)


def make_borrowed_with_storage[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    Services: HasMemory & HasClock & HasMAXTaskProvider & Deinitable,
    BusinessR: HasMemory & Deinitable,
    R: HasMemory & HasScope,
    Load: def(K) -> Effect[A, E, BusinessR],
    make_services: def(R) thin raises MemoryError -> Services,
    make_business: def(Services) thin raises MemoryError -> BusinessR,
](
    var policy: CachePolicy[K, E],
    var options: CacheOptions[A, E],
    var load: Load,
    mut construction: PreparedMemory,
) -> Effect[Cache[K, A, E], SharedValue[E], R] where (R.E == SharedValue[E]):
    """Retain a borrowed-key recipe and select construction memory for its runtime controls.

    Construction is lazy: a run selects Services and registers shutdown in R.scope().
    """
    var config = CacheConfig[K, E](policy^, None)
    return make_borrowed_with_storage[
        K, A, E, Services, BusinessR, R, Load, make_services, make_business
    ](config^, options^, load^, construction)


def make_with_prepared_index[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    Services: HasMemory & HasClock & HasMAXTaskProvider & Deinitable,
    BusinessR: HasMemory & Deinitable,
    R: HasMemory & HasScope,
    Load: def(var EntryKey[K]) -> Effect[A, E, BusinessR],
    make_services: def(R) thin raises MemoryError -> Services,
    make_business: def(Services) thin raises MemoryError -> BusinessR,
    Mapper: def(MemoryError) -> E,
](
    var config: CacheConfig[K, E],
    var options: CacheOptions[A, E],
    var index: PreparedCacheIndex[Entry[K, A, E], Diagnostic[K, A, E]],
    var on_error: Mapper,
    var load: Load,
    mut construction: PreparedMemory,
) -> Effect[Cache[K, A, E], SharedValue[E], R] where (R.E == SharedValue[E]):
    """Select prepared membership rows and transfer an owned EntryKey to each loader.

    Construction is lazy: a run selects Services and registers shutdown in R.scope().
    """
    try:
        var mapper = CacheMemoryMapper[E].from_error[Mapper](
            on_error^, construction
        )
        return make_with_prepared_index[
            K, A, E, Services, BusinessR, R, Load, make_services, make_business
        ](config^, options^, index^, mapper^, load^, construction)
    except error:
        return Effect[Cache[K, A, E], SharedValue[E], R].refused(error^)


def make_prepared[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    Services: HasMemory & HasClock & HasMAXTaskProvider & Deinitable,
    BusinessR: HasMemory & Deinitable,
    R: HasMemory & HasScope,
    Load: def(var CacheKey[K]) -> Effect[A, E, BusinessR],
    make_services: def(R) thin raises MemoryError -> Services,
    make_business: def(Services) thin raises MemoryError -> BusinessR,
    Mapper: def(MemoryError) -> E,
](
    var config: CacheConfig[K, E],
    var options: CacheOptions[A, E],
    var storage: PreparedCacheStorage[
        K, A, E, Entry[K, A, E], Diagnostic[K, A, E]
    ],
    var on_capacity: Mapper,
    var load: Load,
    mut construction: PreparedMemory,
) -> Effect[Cache[K, A, E], SharedValue[E], R] where (R.E == SharedValue[E]):
    """Select prepared index, key and outcome storage with an owned CacheKey loader.

    Construction is lazy: a run selects Services and registers shutdown in R.scope().
    """
    try:
        var mapper = CacheMemoryMapper[E].from_error[Mapper](
            on_capacity^, construction
        )
        return make_prepared[
            K, A, E, Services, BusinessR, R, Load, make_services, make_business
        ](config^, options^, storage^, mapper^, load^, construction)
    except error:
        return Effect[Cache[K, A, E], SharedValue[E], R].refused(error^)


def make_with_storage[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    Services: HasMemory & HasClock & HasMAXTaskProvider & Deinitable,
    BusinessR: HasMemory & Deinitable,
    R: HasMemory & HasScope,
    Load: def(var EntryKey[K]) -> Effect[A, E, BusinessR],
    make_services: def(R) thin raises MemoryError -> Services,
    make_business: def(Services) thin raises MemoryError -> BusinessR,
](
    var config: CacheConfig[K, E],
    var options: CacheOptions[A, E],
    var load: Load,
    construction: EffectConstruction[SharedValue[E], R],
) -> Effect[Cache[K, A, E], SharedValue[E], R] where (R.E == SharedValue[E]):
    """Retain selected construction storage and its typed capacity policy."""
    try:
        var controls = construction.memory().try_clone()
        var retained = controls.reserve[Load]().initialize(load^).share()
        var adapted = _OwnedLoad[K, A, E, BusinessR, Load](
            retained^, controls.try_clone()
        )
        return _recipe[
            K,
            A,
            E,
            Services,
            BusinessR,
            R,
            type_of(adapted),
            make_services,
            make_business,
        ](
            config^,
            options^,
            adapted^,
            controls,
            mapper=CacheMemoryMapper[E].functions(construction._on_memory),
            selected_controls=True,
            on_capacity=Optional(construction._on_memory),
        )
    except error:
        return Effect[Cache[K, A, E], SharedValue[E], R].construction_refused(
            construction, error^
        )


def make_borrowed_with_storage[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    Services: HasMemory & HasClock & HasMAXTaskProvider & Deinitable,
    BusinessR: HasMemory & Deinitable,
    R: HasMemory & HasScope,
    Load: def(K) -> Effect[A, E, BusinessR],
    make_services: def(R) thin raises MemoryError -> Services,
    make_business: def(Services) thin raises MemoryError -> BusinessR,
](
    var config: CacheConfig[K, E],
    var options: CacheOptions[A, E],
    var load: Load,
    construction: EffectConstruction[SharedValue[E], R],
) -> Effect[Cache[K, A, E], SharedValue[E], R] where (R.E == SharedValue[E]):
    """Retain selected construction storage and its typed capacity policy."""
    try:
        var controls = construction.memory().try_clone()
        var retained = controls.reserve[Load]().initialize(load^).share()
        var adapted = _BorrowedLoad[K, A, E, BusinessR, Load](retained^)
        return _recipe[
            K,
            A,
            E,
            Services,
            BusinessR,
            R,
            type_of(adapted),
            make_services,
            make_business,
        ](
            config^,
            options^,
            adapted^,
            controls,
            mapper=CacheMemoryMapper[E].functions(construction._on_memory),
            selected_controls=True,
            on_capacity=Optional(construction._on_memory),
        )
    except error:
        return Effect[Cache[K, A, E], SharedValue[E], R].construction_refused(
            construction, error^
        )


def make_borrowed_with_storage[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    Services: HasMemory & HasClock & HasMAXTaskProvider & Deinitable,
    BusinessR: HasMemory & Deinitable,
    R: HasMemory & HasScope,
    Load: def(K) -> Effect[A, E, BusinessR],
    make_services: def(R) thin raises MemoryError -> Services,
    make_business: def(Services) thin raises MemoryError -> BusinessR,
](
    var policy: CachePolicy[K, E],
    var options: CacheOptions[A, E],
    var load: Load,
    construction: EffectConstruction[SharedValue[E], R],
) -> Effect[Cache[K, A, E], SharedValue[E], R] where (R.E == SharedValue[E]):
    var config = CacheConfig[K, E](policy^, None)
    return make_borrowed_with_storage[
        K, A, E, Services, BusinessR, R, Load, make_services, make_business
    ](config^, options^, load^, construction)
