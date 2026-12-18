"""Weak identity associations over the existing scoped cache producer engine."""
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...core.computation import Effect, HasMemory, Exit
from ...core.outcome import Outcome, FailureReason, Defect, LibraryDefect
from ...memory.storage import PreparedMemory, MemoryError, SharedSlot, SlotPool
from ...memory.buffer import PreparedValues
from ...runtime.poll import PendingOperation, RunContext
from ...runtime.max_cpu import HasMAXTaskProvider
from ...time.schedule import HasClock
from ...scope.owner import HasScope
from ...pool.resource import PoolEndStatus
from ..runtime import Cache
from ..entry import EntryKey
from ..shared import SharedValue, WeakValue
from ..errors import CacheMemoryMapper, PreparedCacheRefusals
from ..lookup import (
    SelectedCacheEntry,
    GetOperation,
    select_entry,
    select_existing,
    observe_selected,
    _shared,
)
from .values import Key, WeakCacheValue, StrongEntry, WeakEntry, identity_live
from .partition import CachePartition
from .associations import Associations, AssociationSelection, AssociationClaim
from .storage import PreparedWeakCacheStorage
import effect.cache.weak.construction as _construction
import effect.cache.weak.lifecycle as _lifecycle


@fieldwise_init
struct _WeakInner[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](Movable, UnsafeAuditedCapture):
    var cache: Cache[Key[Self.K, Self.A, Self.E], Self.A, Self.E]
    var entries: Associations[Self.K, Self.A, Self.E]
    var gate: BlockingSpinLock
    var closed: Bool
    var prepared_error: Optional[CacheMemoryMapper[Self.E]]
    var retirement: Optional[
        SlotPool[PreparedValues[StrongEntry[Self.K, Self.A, Self.E]]]
    ]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()


def memory_reason[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](root: SharedSlot[_WeakInner[K, A, E]], error: MemoryError) -> FailureReason[
    SharedValue[E]
]:
    if root.value().prepared_error:
        return root.value().prepared_error.value().reason(error)
    return FailureReason[SharedValue[E]].defected(
        Defect.library(LibraryDefect.PreparedConstructionUnbound)
    )


def release_claim[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](inner: Pointer[_WeakInner[K, A, E], MutUnsafeUntrackedOrigin], generation: UInt128):
    with BlockingScopedLock(inner[].gate):
        _ = inner[].entries.release_claim(generation)


def _select_association[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](
    root: SharedSlot[_WeakInner[K, A, E]],
    identity: WeakValue[K],
    partition: CachePartition,
) raises FailureReason[SharedValue[E]] -> AssociationSelection[K, A, E]:
    var inner = root._unsafe_mut_pointer()
    var index_closed: Bool
    with BlockingScopedLock(inner[].gate):
        index_closed = inner[].closed
    if index_closed or inner[].cache.is_closed():
        raise FailureReason[SharedValue[E]].defected(
            Defect.library(LibraryDefect.CacheClosed)
        )
    if not identity_live(identity):
        raise FailureReason[SharedValue[E]].defected(
            Defect.library(LibraryDefect.WeakCacheKeyDropped)
        )
    var stale: Optional[WeakEntry[K, A, E]] = None
    while True:
        var selected: Optional[AssociationSelection[K, A, E]] = None
        var closed: Bool
        try:
            with BlockingScopedLock(inner[].gate):
                closed = inner[].closed
                if not closed:
                    selected = inner[].entries.select(
                        identity, partition, stale
                    )
        except error:
            raise memory_reason(root, error)
        if closed:
            raise FailureReason[SharedValue[E]].defected(
                Defect.library(LibraryDefect.CacheClosed)
            )
        var entry, generation = selected.take().into_parts()
        if entry and entry.value().value().is_invalidated():
            try:
                stale = entry.value().downgrade()
            except error:
                raise memory_reason(root, error)
            continue
        if entry:
            return AssociationSelection[K, A, E].existing(entry.take())
        return AssociationSelection[K, A, E].new(generation)


@fieldwise_init
struct _GetCapture[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    Load: def() -> Effect[A, E, R],
](Movable, UnsafeAuditedCapture):
    var root: SharedSlot[_WeakInner[Self.K, Self.A, Self.E]]
    var identity: WeakValue[Self.K]
    var partition: CachePartition
    var load: SharedSlot[Self.Load]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Load]()
        require_owned_capture[Self.R]()
        require_owned_capture[Self.K]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()


def _load[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    Load: def() -> Effect[A, E, R],
](owner: SharedSlot[Load], var unit: NoneType, mut env: R) -> Effect[A, E, R]:
    return owner.value()()


struct _Get[
    K: Movable & Deinitable,
    Value: Movable & Deinitable,
    Domain: Movable & Deinitable,
    R: HasMemory & Deinitable,
    Load: def() -> Effect[Value, Domain, R],
    retain: def(R) thin raises MemoryError -> R,
](PendingOperation, UnsafeAuditedCapture):
    comptime A = WeakCacheValue[Self.K, Self.Value, Self.Domain]
    comptime E = FailureReason[SharedValue[Self.Domain]]
    comptime Root = _WeakInner[Self.K, Self.Value, Self.Domain]
    comptime Observe = GetOperation[
        Key[Self.K, Self.Value, Self.Domain],
        Self.Value,
        Self.Domain,
        SharedValue[Self.Value],
        _shared[Self.Value],
    ]
    var root: Optional[SharedSlot[Self.Root]]
    var key: Optional[EntryKey[Key[Self.K, Self.Value, Self.Domain]]]
    var claim: Optional[AssociationClaim[Self.K, Self.Value, Self.Domain]]
    var entry: Optional[StrongEntry[Self.K, Self.Value, Self.Domain]]
    var observer: Optional[Self.Observe]
    var initial: Optional[Self.E]
    var done: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()
        require_owned_capture[Self.Value]()
        require_owned_capture[Self.Domain]()
        require_owned_capture[Self.R]()
        require_owned_capture[Self.Load]()

    def __init__(
        out self,
        capture: _GetCapture[
            Self.K, Self.Value, Self.Domain, Self.R, Self.Load
        ],
        mut env: Self.R,
    ):
        self.root = None
        self.key = None
        self.claim = None
        self.entry = None
        self.observer = None
        self.initial = None
        self.done = False
        try:
            self.root = capture.root.try_clone()
            var claim_owner = capture.root.try_clone()
            var selection: AssociationSelection[Self.K, Self.Value, Self.Domain]
            try:
                selection = _select_association(
                    capture.root, capture.identity, capture.partition
                )
            except reason:
                self.initial = reason^
                return
            var existing, generation = selection^.into_parts()
            if existing:
                var selected: SelectedCacheEntry[
                    Key[Self.K, Self.Value, Self.Domain],
                    Self.Value,
                    Self.Domain,
                ]
                try:
                    selected = select_existing(
                        capture.root.value().cache, existing.take()
                    )
                except reason:
                    self.initial = reason^
                    return
                self.entry = selected.entry.try_clone()
                self.observer = observe_selected(
                    capture.root.value().cache.try_clone(), selected^
                )
                return
            self.claim = AssociationClaim[
                Self.K, Self.Value, Self.Domain
            ].from_owner[
                Self.Root, release_claim[Self.K, Self.Value, Self.Domain]
            ](
                generation, claim_owner^
            )
            var controls = (
                capture.root.value()
                .cache._unsafe_inner.value()
                .controls.try_clone()
            )
            var unit = Effect[
                NoneType, Self.Domain, Self.R
            ].from_exit_once_unclassified(
                Exit[NoneType, Self.Domain].success(None), controls
            )
            var program = unit^.flat_map_with_unclassified[
                SharedSlot[Self.Load],
                Self.Value,
                _load[Self.K, Self.Value, Self.Domain, Self.R, Self.Load],
            ](capture.load.try_clone(), controls)
            var key = Key[Self.K, Self.Value, Self.Domain].from_program[
                Self.R, Self.retain
            ](
                capture.identity.try_clone(),
                capture.partition.try_clone(),
                program^,
                Self.retain(env),
                controls,
            )
            if generation:
                try:
                    self.key = (
                        capture.root.value()
                        .cache.prepare_key(key^)
                        .into_entry_key()
                    )
                except rejected:
                    var error, original = rejected^
                    _ = original^
                    if error.code == MemoryError.Closed:
                        self.initial = Self.E.defected(
                            Defect.library(LibraryDefect.CacheClosed)
                        )
                    else:
                        self.initial = memory_reason(capture.root, error)
                    self.claim = None
            else:
                self.key = EntryKey[
                    Key[Self.K, Self.Value, Self.Domain]
                ].prepare(controls, key^)
        except error:
            self.initial = memory_reason(capture.root, error)
            self.claim = None

    @staticmethod
    def make(
        capture: _GetCapture[
            Self.K, Self.Value, Self.Domain, Self.R, Self.Load
        ],
        mut env: Self.R,
        context: RunContext,
    ) raises MemoryError -> Self:
        return Self(capture, env)

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))

    def request_interrupt(mut self):
        if self.observer:
            self.observer.value().request_interrupt()

    def settle_driver_loss(mut self) -> Self.E:
        self.done = True
        self.claim = None
        if self.observer:
            return self.observer.value().settle_driver_loss()
        return self.driver_lost()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        if self.done:
            return None
        if self.initial:
            self.done = True
            return Outcome[Self.A, Self.E].failure(self.initial.take())
        ref root = self.root.value()
        if not self.observer:
            if context.interrupted():
                self.claim = None
                self.done = True
                return Outcome[Self.A, Self.E].failure(self.cancelled())
            var selected: Optional[
                SelectedCacheEntry[
                    Key[Self.K, Self.Value, Self.Domain],
                    Self.Value,
                    Self.Domain,
                ]
            ]
            try:
                try:
                    selected = select_entry(
                        root.value().cache, self.key.value(), context
                    )
                except reason:
                    self.claim = None
                    self.done = True
                    return Outcome[Self.A, Self.E].failure(reason^)
                if not selected:
                    if context._wake:
                        context._wake.value().notify()
                        context._wake_armed = True
                    return None
                var entry = selected.value().entry.try_clone()
                var weak = entry.downgrade()
                var inner = root._unsafe_mut_pointer()
                var published = False
                var previous: Optional[
                    StrongEntry[Self.K, Self.Value, Self.Domain]
                ] = None
                var unpublished: Optional[
                    WeakEntry[Self.K, Self.Value, Self.Domain]
                ] = None
                var generation = self.claim.value().generation
                with BlockingScopedLock(inner[].gate):
                    if not inner[].closed:
                        published, previous, unpublished = (
                            inner[].entries.publish(generation, entry, weak^)
                        )
                var claim = self.claim.take()
                _ = claim^
                _ = previous^
                _ = unpublished^
                if not published:
                    entry.value().invalidate_association()
                    self.done = True
                    return Outcome[Self.A, Self.E].failure(self.cancelled())
                self.entry = entry^
                self.observer = observe_selected(
                    root.value().cache.try_clone(), selected.take()
                )
                self.key = None
            except error:
                self.claim = None
                self.done = True
                return Outcome[Self.A, Self.E].failure(
                    memory_reason(root, error)
                )
        var ready = self.observer.value().poll(context)
        if not ready:
            return None
        self.done = True
        var result = ready.take()
        try:
            return Outcome[Self.A, Self.E].success(
                Self.A(self.entry.take(), result^.take())
            )
        except reason:
            return Outcome[Self.A, Self.E].failure(reason^)


struct WeakCache[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](Movable, UnsafeAuditedCapture):
    var _inner: SharedSlot[_WeakInner[Self.K, Self.A, Self.E]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()

    def __init__(
        out self, *, var inner: SharedSlot[_WeakInner[Self.K, Self.A, Self.E]]
    ):
        self._inner = inner^

    @staticmethod
    def make_inner(
        var cache: Cache[Key[Self.K, Self.A, Self.E], Self.A, Self.E],
        var entries: Associations[Self.K, Self.A, Self.E],
        var mapper: CacheMemoryMapper[Self.E],
        var retirement: Optional[
            SlotPool[PreparedValues[StrongEntry[Self.K, Self.A, Self.E]]]
        ],
        controls: PreparedMemory,
    ) raises MemoryError -> Self:
        var prepared_error: Optional[CacheMemoryMapper[Self.E]] = None
        if mapper.is_mapped():
            prepared_error = mapper^
        var inner = (
            controls.reserve[_WeakInner[Self.K, Self.A, Self.E]]()
            .initialize(
                _WeakInner(
                    cache^,
                    entries^,
                    BlockingSpinLock(),
                    False,
                    prepared_error^,
                    retirement^,
                )
            )
            .share()
        )
        return Self(inner=inner^)

    @staticmethod
    def make[
        Services: HasMemory & HasClock & HasMAXTaskProvider & Deinitable,
        R: HasMemory & HasScope,
        make_services: def(R) thin raises MemoryError -> Services,
    ](mut construction: PreparedMemory) -> Effect[
        Self, SharedValue[Self.E], R
    ] where (R.E == SharedValue[Self.E]):
        return _construction.make[
            Self.K, Self.A, Self.E, Services, R, make_services
        ](construction)

    @staticmethod
    def make_with_prepared_storage[
        Services: HasMemory & HasClock & HasMAXTaskProvider & Deinitable,
        R: HasMemory & HasScope,
        make_services: def(R) thin raises MemoryError -> Services,
        Mapper: def(MemoryError) -> Self.E,
    ](
        var storage: PreparedWeakCacheStorage[Self.K, Self.A, Self.E],
        var on_error: Mapper,
        mut construction: PreparedMemory,
    ) -> Effect[Self, SharedValue[Self.E], R] where (
        R.E == SharedValue[Self.E]
    ):
        return _construction.make_with_prepared_storage[
            Self.K, Self.A, Self.E, Services, R, make_services, Mapper
        ](storage^, on_error^, construction)

    @staticmethod
    def make_with_prepared_refusals[
        Services: HasMemory & HasClock & HasMAXTaskProvider & Deinitable,
        R: HasMemory & HasScope,
        make_services: def(R) thin raises MemoryError -> Services,
    ](
        var storage: PreparedWeakCacheStorage[Self.K, Self.A, Self.E],
        var refusals: PreparedCacheRefusals[Self.E],
        mut construction: PreparedMemory,
    ) -> Effect[Self, SharedValue[Self.E], R] where (
        R.E == SharedValue[Self.E]
    ):
        return _construction.make_with_prepared_refusals[
            Self.K, Self.A, Self.E, Services, R, make_services
        ](storage^, refusals^, construction)

    def try_clone(self) raises MemoryError -> Self:
        return Self(inner=self._inner.try_clone())

    def close_index(self):
        _lifecycle.close_index(self._inner)

    def get[
        R: HasMemory & Deinitable,
        Load: def() -> Effect[Self.A, Self.E, R],
        retain: def(R) thin raises MemoryError -> R,
    ](
        self,
        key: SharedValue[Self.K],
        var load: Load,
        mut construction: PreparedMemory,
    ) -> Effect[WeakCacheValue[Self.K, Self.A, Self.E], SharedValue[Self.E], R]:
        return self.get_partition[R, Load, retain](
            CachePartition.default(), key, load^, construction
        )

    def get_partition[
        R: HasMemory & Deinitable,
        Load: def() -> Effect[Self.A, Self.E, R],
        retain: def(R) thin raises MemoryError -> R,
    ](
        self,
        var partition: CachePartition,
        key: SharedValue[Self.K],
        var load: Load,
        mut construction: PreparedMemory,
    ) -> Effect[WeakCacheValue[Self.K, Self.A, Self.E], SharedValue[Self.E], R]:
        comptime Capture = _GetCapture[Self.K, Self.A, Self.E, R, Load]
        comptime Op = _Get[Self.K, Self.A, Self.E, R, Load, retain]
        comptime Result = Effect[
            WeakCacheValue[Self.K, Self.A, Self.E], SharedValue[Self.E], R
        ]
        try:
            var owner = construction.reserve[Load]().initialize(load^).share()
            return Result.pending_reason_unclassified[Capture, Op, Op.make](
                Capture(
                    self._inner.try_clone(), key.downgrade(), partition^, owner^
                ),
                construction,
            )
        except error:
            return Result.from_exit_once_unclassified(
                Exit[
                    WeakCacheValue[Self.K, Self.A, Self.E], SharedValue[Self.E]
                ].failure(memory_reason(self._inner, error)),
                construction,
            )

    def invalidate[
        R: HasMemory
    ](
        self, key: SharedValue[Self.K], mut construction: PreparedMemory
    ) -> Effect[NoneType, SharedValue[Self.E], R]:
        return _lifecycle.invalidate[Self.K, Self.A, Self.E, R](
            self._inner, key, construction
        )

    def shutdown[
        R: HasMemory
    ](self, mut construction: PreparedMemory) -> Effect[
        PoolEndStatus, SharedValue[Self.E], R
    ]:
        return _lifecycle.shutdown[Self.K, Self.A, Self.E, R](
            self._inner, construction
        )
