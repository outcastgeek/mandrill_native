"""Weak association fencing over canonical Cache maintenance and shutdown."""
from std.utils.lock import BlockingScopedLock
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...core.computation import Effect, HasMemory
from ...core.outcome import Outcome, FailureReason, Defect, LibraryDefect
from ...memory.storage import PreparedMemory, MemoryError, SharedSlot
from ...memory.buffer import PreparedValues
from ...runtime.poll import PendingOperation, RunContext
from ...scope.shared import SharedScope
from ..capture import CacheCapture
from ..runtime import Cache
from ..entry import EntryKey
from ..index import CacheList
from ..lifecycle import (
    InvalidationCallbacks,
    InvalidationOperation,
    ShutdownOperation,
)
from ..errors import CacheMemoryMapper
from ..shared import SharedValue, WeakValue
from ...pool.resource import PoolEndStatus
from .values import Key, StrongEntry, identity_equal
from .associations import Association, Associations
from .runtime import _WeakInner


def memory_error[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](inner: SharedSlot[_WeakInner[K, A, E]], error: MemoryError) -> FailureReason[
    SharedValue[E]
]:
    if case .some(ref mapper) = inner.value().prepared_error:
        return mapper.reason(error)
    return FailureReason[SharedValue[E]].defected(
        Defect.library(LibraryDefect.PreparedConstructionUnbound)
    )


def retain_weak_scope[
    E: Movable & Deinitable
](
    scope: SharedScope[SharedValue[E]], mapper: Optional[CacheMemoryMapper[E]]
) -> Outcome[SharedScope[SharedValue[E]], FailureReason[SharedValue[E]]]:
    try:
        return Outcome[
            SharedScope[SharedValue[E]], FailureReason[SharedValue[E]]
        ].success(scope.try_clone())
    except error:
        if case .some(ref configured) = mapper:
            return Outcome[
                SharedScope[SharedValue[E]], FailureReason[SharedValue[E]]
            ].failure(configured.reason(error))
        return Outcome[
            SharedScope[SharedValue[E]], FailureReason[SharedValue[E]]
        ].failure(
            FailureReason[SharedValue[E]].defected(
                Defect.library(LibraryDefect.RuntimeStorageRefused)
            )
        )


def _invalidate_association[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](entry: StrongEntry[K, A, E]):
    var cell = entry._unsafe_mut_pointer()
    with BlockingScopedLock(cell[].gate):
        cell[].state.invalidated = True


def close_index[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](inner: SharedSlot[_WeakInner[K, A, E]]):
    var state = inner._unsafe_mut_pointer()
    var rows: Associations[K, A, E]
    with BlockingScopedLock(state[].gate):
        state[].closed = True
        var pointer = Pointer(to=state[].entries)
        rows = pointer.unsafe_take_pointee()
        pointer.unsafe_write(
            Associations[K, A, E](rows=CacheList[Association[K, A, E]]())
        )
    # Detaching the table ends weak publication authority. It does not drop
    # the core scope's accepted producers or their native cleanup custody.
    while case .some(var row) = rows.rows.pop_front():
        if row.entry:
            var weak = row.entry.take()
            if case .some(var entry) = weak^.into_entry():
                _invalidate_association(entry)
    _ = rows^
    _ = inner


@fieldwise_init
struct _LifecycleCapture[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](Movable, UnsafeAuditedCapture):
    var base: CacheCapture[Key[Self.K, Self.A, Self.E], Self.A, Self.E]
    var owner: Optional[SharedSlot[_WeakInner[Self.K, Self.A, Self.E]]]
    var identity: Optional[WeakValue[Self.K]]
    var failure: Optional[MemoryError]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()


@fieldwise_init
struct _PartitionInvalidation[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](Movable, UnsafeAuditedCapture):
    var cache: CacheCapture[Key[Self.K, Self.A, Self.E], Self.A, Self.E]
    var key: EntryKey[Key[Self.K, Self.A, Self.E]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()


struct _Invalidating[
    K: Movable & Deinitable,
    Value: Movable & Deinitable,
    Domain: Movable & Deinitable,
](PendingOperation, UnsafeAuditedCapture):
    comptime A = NoneType
    comptime E = FailureReason[SharedValue[Self.Domain]]
    comptime Core = InvalidationOperation[
        Key[Self.K, Self.Value, Self.Domain], Self.Value, Self.Domain
    ]
    var inputs: PreparedValues[
        _PartitionInvalidation[Self.K, Self.Value, Self.Domain]
    ]
    var current: Optional[Self.Core]
    var failure: Optional[Self.E]
    var position: Int
    var done: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()
        require_owned_capture[Self.Value]()
        require_owned_capture[Self.Domain]()

    def __init__(
        out self,
        var inputs: PreparedValues[
            _PartitionInvalidation[Self.K, Self.Value, Self.Domain]
        ],
        var current: Optional[Self.Core] = None,
        var failure: Optional[Self.E] = None,
    ):
        self.inputs = inputs^
        self.current = current^
        self.failure = failure^
        self.position = 0
        self.done = False

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[NoneType, Self.E]]:
        if self.done:
            return None
        if self.failure:
            self.done = True
            return Outcome[NoneType, Self.E].failure(self.failure.take())
        if not self.current:
            if self.position >= len(self.inputs):
                self.done = True
                return Outcome[NoneType, Self.E].success(None)
            ref input = self.inputs.as_span()[self.position]
            var cache = input.cache.retained_exit()
            try:
                var retained = cache^.take()
                var key: EntryKey[Key[Self.K, Self.Value, Self.Domain]]
                try:
                    key = input.key.try_clone()
                except error:
                    self.done = True
                    return Outcome[NoneType, Self.E].failure(
                        input.cache.index_error(error)
                    )
                try:
                    retained.validate_key(key)
                except reason:
                    self.done = True
                    return Outcome[NoneType, Self.E].failure(reason^)
                self.current = Self.Core(retained^, key^)
            except reason:
                self.done = True
                return Outcome[NoneType, Self.E].failure(reason^)
        guard case .some(var result) = self.current.value().poll(context) else:
            return None
        self.current = None
        try:
            _ = result^.take()
        except reason:
            self.done = True
            return Outcome[NoneType, Self.E].failure(reason^)
        self.position += 1
        return None

    def settle_driver_loss(mut self) -> Self.E:
        self.done = True
        if self.failure:
            return self.failure.take()
        if self.current:
            return self.current.value().settle_driver_loss()
        return self.driver_lost()


@fieldwise_init
struct _PreparedInvalidation[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](Movable, UnsafeAuditedCapture):
    var owner: SharedSlot[_WeakInner[Self.K, Self.A, Self.E]]
    var identity: WeakValue[Self.K]
    var selected: CacheList[StrongEntry[Self.K, Self.A, Self.E]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()


def _choose[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](
    capture: _PreparedInvalidation[K, A, E],
    candidate: Key[K, A, E],
    var value: Optional[SharedValue[A]],
    pending: Bool,
) -> Bool:
    return identity_equal(capture.identity, candidate.identity)


def _commit[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](capture: _PreparedInvalidation[K, A, E]):
    for index in range(len(capture.selected)):
        _invalidate_association(capture.selected.get(index))
    var state = capture.owner._unsafe_mut_pointer()
    with BlockingScopedLock(state[].gate):
        if state[].entries.is_prepared():
            for index in range(len(state[].entries.rows)):
                ref row = state[].entries._row(index)
                if (
                    not identity_equal(row.identity, capture.identity)
                    or not row.entry
                ):
                    continue
                for selected in range(len(capture.selected)):
                    if row.entry.value().matches_entry(
                        capture.selected.get(selected)
                    ):
                        row.entry = None
                        break
            state[].entries.prune()
    _ = capture.owner


def _select[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](
    inner: SharedSlot[_WeakInner[K, A, E]],
    identity: WeakValue[K],
    prepared: Bool,
) raises MemoryError -> CacheList[StrongEntry[K, A, E]]:
    var state = inner._unsafe_mut_pointer()
    var selected: CacheList[StrongEntry[K, A, E]]
    if prepared:
        selected = CacheList[StrongEntry[K, A, E]](
            loan=state[].retirement.value().try_checkout()
        )
    else:
        selected = CacheList[StrongEntry[K, A, E]](
            state[].cache._unsafe_inner.value().controls
        )
    var discarded = CacheList[Association[K, A, E]]()
    if not prepared:
        discarded = CacheList[Association[K, A, E]](
            state[].cache._unsafe_inner.value().controls
        )
    var gate = BlockingScopedLock(state[].gate)
    selected.try_reserve_additional(len(state[].entries.rows))
    if not prepared:
        discarded.try_reserve_additional(len(state[].entries.rows))
    for index in range(len(state[].entries.rows)):
        ref row = state[].entries.rows.get(index)
        if identity_equal(row.identity, identity):
            if case .some(var entry) = row.upgrade(None):
                selected.push_reserved(entry^)
    if not prepared:
        var index = 0
        while index < len(state[].entries.rows):
            ref row = state[].entries.rows.get(index)
            if identity_equal(row.identity, identity) or not row.is_live():
                if case .some(var removed) = state[].entries.rows.remove(index):
                    discarded.push_reserved(removed^)
            else:
                index += 1
    _ = gate^
    _ = discarded^
    _ = inner
    return selected^


def _invalidate_factory[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
](
    capture: _LifecycleCapture[K, A, E], mut env: R, context: RunContext
) raises MemoryError -> _Invalidating[K, A, E]:
    comptime Op = _Invalidating[K, A, E]
    comptime Input = _PartitionInvalidation[K, A, E]
    if case .some(ref failure) = capture.failure:
        return Op(
            PreparedValues[Input](),
            failure=capture.base.index_error(failure.copy()),
        )
    ref owner = capture.owner.value()
    var state = owner._unsafe_mut_pointer()
    var prepared = Bool(state[].retirement and state[].prepared_error)
    var selected: CacheList[StrongEntry[K, A, E]]
    try:
        selected = _select(owner, capture.identity.value(), prepared)
    except error:
        return Op(PreparedValues[Input](), failure=memory_error(owner, error))
    if prepared:
        var retained: Cache[Key[K, A, E], A, E]
        try:
            retained = capture.base.retain()
        except reason:
            return Op(PreparedValues[Input](), failure=reason^)
        try:
            var callback = (
                state[]
                .cache._unsafe_inner.value()
                .controls.reserve[_PreparedInvalidation[K, A, E]]()
                .initialize(
                    _PreparedInvalidation(
                        owner.try_clone(),
                        capture.identity.value().try_clone(),
                        selected^,
                    )
                )
                .share()
            )
            var callbacks = InvalidationCallbacks[
                Key[K, A, E], A, E
            ].from_shared[
                _PreparedInvalidation[K, A, E],
                _choose[K, A, E],
                _commit[K, A, E],
            ](
                callback^
            )
            return Op(
                PreparedValues[Input](),
                InvalidationOperation[Key[K, A, E], A, E](
                    retained^, callbacks=callbacks^
                ),
            )
        except error:
            return Op(
                PreparedValues[Input](), failure=memory_error(owner, error)
            )
    try:
        var inputs = PreparedValues[Input](
            state[].cache._unsafe_inner.value().controls, len(selected)
        )
        for index in range(len(selected)):
            ref entry = selected.get(index)
            _invalidate_association(entry)
            var key = Key[K, A, E].without_load(
                capture.identity.value().try_clone(),
                entry.value().key.value().partition.try_clone(),
            )
            inputs._unsafe_append_reserved(
                Input(
                    CacheCapture[Key[K, A, E], A, E].new(state[].cache),
                    EntryKey[Key[K, A, E]].prepare(
                        state[].cache._unsafe_inner.value().controls, key^
                    ),
                )
            )
        return Op(inputs^)
    except error:
        return Op(PreparedValues[Input](), failure=memory_error(owner, error))


def _capture[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](
    inner: SharedSlot[_WeakInner[K, A, E]]
) raises MemoryError -> _LifecycleCapture[K, A, E]:
    var base = CacheCapture[Key[K, A, E], A, E].new(inner.value().cache)
    var owner: Optional[SharedSlot[_WeakInner[K, A, E]]] = None
    var identity: Optional[WeakValue[K]] = None
    var failure: Optional[MemoryError] = None
    try:
        owner = inner.try_clone()
    except error:
        failure = error^
    return _LifecycleCapture(base^, owner^, identity^, failure^)


def invalidate[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
](
    inner: SharedSlot[_WeakInner[K, A, E]],
    key: SharedValue[K],
    mut construction: PreparedMemory,
) -> Effect[NoneType, SharedValue[E], R]:
    try:
        var capture = _capture(inner)
        try:
            capture.identity = key.downgrade()
        except error:
            if not capture.failure:
                capture.failure = error^
        var recipe = Effect[
            NoneType, SharedValue[E], R
        ].pending_reason_unclassified[
            _LifecycleCapture[K, A, E],
            _Invalidating[K, A, E],
            _invalidate_factory[K, A, E, R],
        ](
            capture^, construction
        )
        return recipe^.uninterruptible(construction)
    except error:
        return Effect[NoneType, SharedValue[E], R].refused(error^)


def _shutdown_factory[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
](
    capture: _LifecycleCapture[K, A, E], mut env: R, context: RunContext
) raises MemoryError -> ShutdownOperation[Key[K, A, E], A, E]:
    if case .some(ref failure) = capture.failure:
        return ShutdownOperation[Key[K, A, E], A, E](
            None, capture.base.index_error(failure.copy())
        )
    close_index(capture.owner.value())
    try:
        return ShutdownOperation[Key[K, A, E], A, E](capture.base.retain())
    except reason:
        return ShutdownOperation[Key[K, A, E], A, E](None, reason^)


def shutdown[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
](
    inner: SharedSlot[_WeakInner[K, A, E]], mut construction: PreparedMemory
) -> Effect[PoolEndStatus, SharedValue[E], R]:
    try:
        var capture = _capture(inner)
        var recipe = Effect[
            PoolEndStatus, SharedValue[E], R
        ].pending_reason_unclassified[
            _LifecycleCapture[K, A, E],
            ShutdownOperation[Key[K, A, E], A, E],
            _shutdown_factory[K, A, E, R],
        ](
            capture^, construction
        )
        return recipe^.uninterruptible(construction)
    except error:
        return Effect[PoolEndStatus, SharedValue[E], R].refused(error^)
