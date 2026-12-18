"""Scoped Stream constructors, combinators, and prepared consumers on Stream[A, E, R].

Preserves R-governed storage, compile-time capture auditing, move-only payloads,
and protected scope release across from_pull, from_iterable, from_async_iterable,
map_effect, map_error, provide_some, run_collect, and run_for_each.
"""
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.computation import Effect, EffectConstruction, HasMemory, Exit
from ..core.iteration import iterate_with_storage
from ..core.outcome import (
    Outcome,
    FailureReason,
    PrimaryOutcome,
    Defect,
    LibraryDefect,
    Refusal,
)
from ..memory.storage import PreparedMemory, MemoryError, SharedSlot
from ..memory.buffer import PreparedValues
from ..memory.cleanup import PreparedCleanupConfig
from ..runtime.poll import PendingOperation, RunContext
from ..scope.acquisition import _acquire_effect_in_scope_shared_with_storage
from ..scope.child import make_child, map_program
from ..scope.execution import PreparedScopedExecution
from ..scope.owner import ResourceValue
from ..scope.scoped import scoped_with_storage
from ..scope.shared import SharedScope
from .cold import Chunk, EffectStreamReader, StreamReader, Stream
from .iterable import OwnedStreamIterator
from .prepared_chunks.storage import PreparedChunkPool, PreparedChunkValues


def _unit[
    E: Movable & Deinitable, R: HasMemory
](capture: NoneType, mut env: R) -> Outcome[NoneType, E]:
    return .success(None)


# ---------------------------------------------------------------------------
# from_pull & from_pull_future_with_storage
# ---------------------------------------------------------------------------


@fieldwise_init
struct _PullSourceReader[
    T: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    P: Movable & Deinitable,
    pull_fn: def(P, ResourceValue[T], EffectConstruction[E, R]) thin -> Effect[
        Chunk[A], E, R
    ],
](EffectStreamReader, UnsafeAuditedCapture):
    comptime Item = Self.A
    comptime Error = Self.E
    comptime Environment = Self.R
    var resource: ResourceValue[Self.T]
    var pull_capture: SharedSlot[Self.P]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.P]()

    def read(
        self, construction: EffectConstruction[Self.E, Self.R]
    ) -> Effect[Chunk[Self.A], Self.E, Self.R]:
        try:
            return Self.pull_fn(
                self.pull_capture.value(),
                self.resource.try_clone(),
                construction,
            )
        except error:
            return .construction_refused(construction, error^)

    def close(
        self, construction: EffectConstruction[Self.E, Self.R]
    ) -> Effect[NoneType, Self.E, Self.R]:
        return Effect[NoneType, Self.E, Self.R]._leaf_with_storage[
            NoneType, _unit[Self.E, Self.R]
        ](construction, None)


@fieldwise_init
struct _PullFactory[
    T: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    P: Movable & Deinitable,
    D: Movable & Deinitable,
](Movable, UnsafeAuditedCapture):
    var acquire: Effect[Self.T, Self.E, Self.R]
    var pull_capture: SharedSlot[Self.P]
    var release_capture: SharedSlot[Self.D]
    var cleanup: Optional[PreparedCleanupConfig[Self.E]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.P]()
        require_owned_capture[Self.D]()


@fieldwise_init
struct _PullWrapCapture[P: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var pull_capture: Optional[SharedSlot[Self.P]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.P]()


def _wrap_pull_reader_owned[
    T: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    P: Movable & Deinitable,
    pull_fn: def(P, ResourceValue[T], EffectConstruction[E, R]) thin -> Effect[
        Chunk[A], E, R
    ],
](
    capture: SharedSlot[_PullWrapCapture[P]], var resource: ResourceValue[T]
) -> _PullSourceReader[T, A, E, R, P, pull_fn]:
    return _PullSourceReader[T, A, E, R, P, pull_fn](
        resource^, capture._unsafe_mut_pointer()[].pull_capture.take()
    )


def _open_pull[
    T: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    P: Movable & Deinitable,
    D: Movable & Deinitable,
    ReleaseOp: PendingOperation,
    pull_fn: def(P, ResourceValue[T], EffectConstruction[E, R]) thin -> Effect[
        Chunk[A], E, R
    ],
    release_fn: def(D, var T, PrimaryOutcome[E]) thin raises FailureReason[
        E
    ] -> ReleaseOp,
](
    factory: _PullFactory[T, A, E, R, P, D],
    var scope: SharedScope[E],
    construction: EffectConstruction[E, R],
) -> Effect[_PullSourceReader[T, A, E, R, P, pull_fn], E, R]:
    comptime Reader = _PullSourceReader[T, A, E, R, P, pull_fn]
    try:
        var acquire = factory.acquire.try_clone_shared()
        var selected_cleanup: Optional[PreparedCleanupConfig[E]] = None
        if factory.cleanup:
            selected_cleanup = factory.cleanup.value().try_clone()
        var held = (
            construction.memory()
            .reserve[_PullWrapCapture[P]]()
            .initialize(_PullWrapCapture[P](factory.pull_capture.try_clone()))
            .share()
        )
        var acquired = _acquire_effect_in_scope_shared_with_storage[
            D,
            T,
            E,
            R,
            ReleaseOp,
            release_fn,
        ](
            construction,
            acquire^,
            factory.release_capture,
            scope,
            selected_cleanup^,
        )
        return acquired^.map_with_storage[
            SharedSlot[_PullWrapCapture[P]],
            Reader,
            _wrap_pull_reader_owned[T, A, E, R, P, pull_fn],
        ](construction, held^)
    except error:
        return .construction_refused(construction, error^)


def _from_pull_impl[
    T: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    P: Movable & Deinitable,
    D: Movable & Deinitable,
    ReleaseOp: PendingOperation,
    pull_fn: def(P, ResourceValue[T], EffectConstruction[E, R]) thin -> Effect[
        Chunk[A], E, R
    ],
    release_fn: def(D, var T, PrimaryOutcome[E]) thin raises FailureReason[
        E
    ] -> ReleaseOp,
](
    construction: EffectConstruction[E, R],
    var acquire: Effect[T, E, R],
    var pull_capture: P,
    var release_capture: D,
    var cleanup: Optional[PreparedCleanupConfig[E]] = None,
) -> Stream[A, E, R]:
    """Build a cold scoped Stream acquiring T in scope and pulling Chunk[A]."""
    comptime assert (
        ReleaseOp.A == NoneType and ReleaseOp.E == FailureReason[E]
    ), "stream pull release operation must match error domain"
    require_owned_capture[T]()
    require_owned_capture[A]()
    require_owned_capture[E]()
    require_owned_capture[P]()
    require_owned_capture[D]()
    require_owned_capture[ReleaseOp]()
    try:
        var memory = construction.memory().try_clone()
        var shared_acquire = acquire._try_clone_preserving_refusal(memory)
        var pull_slot = memory.reserve[P]().initialize(pull_capture^).share()
        var release_slot = (
            memory.reserve[D]().initialize(release_capture^).share()
        )
        var factory = _PullFactory[T, A, E, R, P, D](
            shared_acquire^, pull_slot^, release_slot^, cleanup^
        )
        return Stream[A, E, R].from_effect_factory[
            _PullSourceReader[T, A, E, R, P, pull_fn],
            _PullFactory[T, A, E, R, P, D],
            _open_pull[T, A, E, R, P, D, ReleaseOp, pull_fn, release_fn],
        ](factory^, construction)
    except error:
        return Stream[A, E, R].refused(error^, construction._on_memory)


def from_pull[
    T: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    P: Movable & Deinitable,
    D: Movable & Deinitable,
    ReleaseOp: PendingOperation,
    pull_fn: def(P, ResourceValue[T], EffectConstruction[E, R]) thin -> Effect[
        Chunk[A], E, R
    ],
    release_fn: def(D, var T, PrimaryOutcome[E]) thin raises FailureReason[
        E
    ] -> ReleaseOp,
](
    construction: EffectConstruction[E, R],
    var acquire: Effect[T, E, R],
    var pull_capture: P,
    var release_capture: D,
    var cleanup: Optional[PreparedCleanupConfig[E]] = None,
) -> Stream[A, E, R]:
    return _from_pull_impl[T, A, E, R, P, D, ReleaseOp, pull_fn, release_fn](
        construction,
        acquire^,
        pull_capture^,
        release_capture^,
        cleanup^,
    )


def _from_pull_future_with_storage_impl[
    T: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    P: Movable & Deinitable,
    D: Movable & Deinitable,
    ReleaseOp: PendingOperation,
    pull_fn: def(P, ResourceValue[T], EffectConstruction[E, R]) thin -> Effect[
        Chunk[A], E, R
    ],
    release_fn: def(D, var T, PrimaryOutcome[E]) thin raises FailureReason[
        E
    ] -> ReleaseOp,
](
    construction: EffectConstruction[E, R],
    cleanup: PreparedCleanupConfig[E],
    var acquire: Effect[T, E, R],
    var pull_capture: P,
    var release_capture: D,
) -> Stream[A, E, R]:
    """Explicit construction and prepared cleanup authority for scoped pull streams.
    """
    try:
        return _from_pull_impl[
            T, A, E, R, P, D, ReleaseOp, pull_fn, release_fn
        ](
            construction,
            acquire^,
            pull_capture^,
            release_capture^,
            cleanup.try_clone(),
        )
    except error:
        return Stream[A, E, R].refused(error^, construction._on_memory)


def from_pull_future_with_storage[
    T: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    P: Movable & Deinitable,
    D: Movable & Deinitable,
    ReleaseOp: PendingOperation,
    pull_fn: def(P, ResourceValue[T], EffectConstruction[E, R]) thin -> Effect[
        Chunk[A], E, R
    ],
    release_fn: def(D, var T, PrimaryOutcome[E]) thin raises FailureReason[
        E
    ] -> ReleaseOp,
](
    construction: EffectConstruction[E, R],
    cleanup: PreparedCleanupConfig[E],
    var acquire: Effect[T, E, R],
    var pull_capture: P,
    var release_capture: D,
) -> Stream[A, E, R]:
    return _from_pull_future_with_storage_impl[
        T, A, E, R, P, D, ReleaseOp, pull_fn, release_fn
    ](
        construction,
        cleanup,
        acquire^,
        pull_capture^,
        release_capture^,
    )


# ---------------------------------------------------------------------------
# from_iterable (cold Stream[A, E, R] over OwnedStreamIterator)
# ---------------------------------------------------------------------------


struct _LockedIterator[It: OwnedStreamIterator](Movable, UnsafeAuditedCapture):
    var gate: BlockingSpinLock
    var iterator: Optional[Self.It]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.It]()

    def __init__(out self, var iterator: Self.It):
        self.gate = BlockingSpinLock()
        self.iterator = iterator^


@fieldwise_init
struct _DropIterator[It: OwnedStreamIterator, ErrorType: Movable & Deinitable](
    PendingOperation, UnsafeAuditedCapture
):
    comptime A = NoneType
    comptime E = FailureReason[Self.ErrorType]
    var held: Optional[_LockedIterator[Self.It]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.It]()
        require_owned_capture[Self.ErrorType]()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[NoneType, Self.E]]:
        self.held = None
        return Outcome[NoneType, Self.E].success(None)

    def cancelled(self) -> Self.E:
        return .interrupted()

    def driver_lost(self) -> Self.E:
        return .defected(Defect.library(LibraryDefect.RunDriverDropped))


def _release_iterator[
    It: OwnedStreamIterator, E: Movable & Deinitable
](
    unused: NoneType,
    var held: _LockedIterator[It],
    primary: PrimaryOutcome[E],
) raises FailureReason[E] -> _DropIterator[It, E]:
    return _DropIterator[It, E](held^)


def _next_locked_iter[
    It: OwnedStreamIterator, E: Movable & Deinitable
](cell: _LockedIterator[It],) -> Chunk[It.Item]:
    var pointer = Pointer[_LockedIterator[It], MutUnsafeUntrackedOrigin](
        unsafe_from_address=Int(Pointer(to=cell))
    )
    with BlockingScopedLock(pointer[].gate):
        if not pointer[].iterator:
            return Chunk[It.Item].end()
        var next = pointer[].iterator.value().next()
        if case .some(var item) = next^:
            return Chunk[It.Item].one(item^)
        pointer[].iterator = None
        return Chunk[It.Item].end()


def _pull_iterable_leaf[
    It: OwnedStreamIterator, E: Movable & Deinitable, R: HasMemory
](
    resource: ResourceValue[_LockedIterator[It]],
    mut env: R,
) -> Exit[
    Chunk[It.Item], E
]:
    var pulled = resource.with_value(_next_locked_iter[It, E])
    if case .some(var chunk) = pulled^:
        return Exit[Chunk[It.Item], E].success(chunk^)
    return Exit[Chunk[It.Item], E].failure(
        FailureReason[E].defected(
            Defect.library(LibraryDefect.ResourceScopeEnded)
        )
    )


def _pull_iterable[
    It: OwnedStreamIterator, E: Movable & Deinitable, R: HasMemory
](
    unused: NoneType,
    resource: ResourceValue[_LockedIterator[It]],
    construction: EffectConstruction[E, R],
) -> Effect[Chunk[It.Item], E, R]:
    try:
        return Effect[Chunk[It.Item], E, R].leaf_reason_with_storage[
            ResourceValue[_LockedIterator[It]],
            _pull_iterable_leaf[It, E, R],
        ](construction, resource.try_clone())
    except error:
        return .construction_refused(construction, error^)


def _make_locked_iter[
    It: OwnedStreamIterator,
    C: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    factory: def(C) thin -> It,
](capture: C, mut env: R) -> Outcome[_LockedIterator[It], E]:
    return .success(_LockedIterator[It](factory(capture)))


def _from_iterable_impl[
    It: OwnedStreamIterator,
    C: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    factory: def(C) thin -> It,
](construction: EffectConstruction[E, R], var capture: C) -> Stream[
    It.Item, E, R
]:
    """Build a cold Stream yielding fresh move-only items per scoped execution.
    """
    require_owned_capture[It]()
    require_owned_capture[C]()
    require_owned_capture[E]()
    var acquire = Effect[_LockedIterator[It], E, R]._leaf_with_storage[
        C,
        _make_locked_iter[It, C, E, R, factory],
    ](construction, capture^)
    return _from_pull_impl[
        _LockedIterator[It],
        It.Item,
        E,
        R,
        NoneType,
        NoneType,
        _DropIterator[It, E],
        _pull_iterable[It, E, R],
        _release_iterator[It, E],
    ](construction, acquire^, None, None)


def from_iterable[
    It: OwnedStreamIterator,
    C: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    factory: def(C) thin -> It,
](construction: EffectConstruction[E, R], var capture: C) -> Stream[
    It.Item, E, R
]:
    return _from_iterable_impl[It, C, E, R, factory](construction, capture^)


# ---------------------------------------------------------------------------
# from_async_iterable & from_async_iterable_effect
# ---------------------------------------------------------------------------


trait AsyncStreamSource(Deinitable, Movable):
    """Cancellation-aware asynchronous/pending stream source."""

    comptime Item: Movable & Deinitable
    comptime Error: Movable & Deinitable

    def poll_next(
        mut self,
        mut context: RunContext,
    ) -> Optional[Outcome[Optional[Self.Item], Self.Error]]:
        ...

    def request_interrupt(mut self):
        ...


struct _AsyncHolder[S: AsyncStreamSource](Movable, UnsafeAuditedCapture):
    var gate: BlockingSpinLock
    var source: Optional[Self.S]
    var busy: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.S]()

    def __init__(out self, var source: Self.S):
        self.gate = BlockingSpinLock()
        self.source = source^
        self.busy = False


struct _AsyncPullOp[
    S: AsyncStreamSource,
    ErrorType: Movable & Deinitable,
    on_error: def(var S.Error) thin -> ErrorType,
](PendingOperation, UnsafeAuditedCapture):
    comptime A = Chunk[Self.S.Item]
    comptime E = FailureReason[Self.ErrorType]
    var holder: Optional[ResourceValue[SharedSlot[_AsyncHolder[Self.S]]]]
    var slot: Optional[SharedSlot[_AsyncHolder[Self.S]]]
    var claimed: Bool
    var done: Bool
    var failure: Optional[Self.E]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.S]()
        require_owned_capture[Self.ErrorType]()

    def __init__(
        out self, var holder: ResourceValue[SharedSlot[_AsyncHolder[Self.S]]]
    ):
        self.holder = holder^
        self.slot = None
        self.claimed = False
        self.done = False
        self.failure = None

    def __init__(out self, *, var failure: Self.E):
        self.holder = None
        self.slot = None
        self.claimed = False
        self.done = False
        self.failure = failure^

    def _release_claim(mut self):
        if self.claimed and self.slot:
            var ptr = self.slot.value()._unsafe_mut_pointer()
            with BlockingScopedLock(ptr[].gate):
                ptr[].busy = False
            self.claimed = False
        self.slot = None
        self.holder = None

    def __deinit__(deinit self):
        self._release_claim()

    def request_interrupt(mut self):
        if self.claimed and self.slot:
            var ptr = self.slot.value()._unsafe_mut_pointer()
            if ptr[].source:
                ptr[].source.value().request_interrupt()

    def cancelled(self) -> Self.E:
        return .interrupted()

    def driver_lost(self) -> Self.E:
        return .defected(Defect.library(LibraryDefect.RunDriverDropped))

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        if self.done:
            return None
        if self.failure:
            self.done = True
            return Outcome[Self.A, Self.E].failure(self.failure.take())
        if context.interrupted():
            self.request_interrupt()
            self._release_claim()
            self.done = True
            return Outcome[Self.A, Self.E].failure(self.cancelled())
        if not self.claimed:
            if not self.holder:
                self.done = True
                return Outcome[Self.A, Self.E].failure(
                    Self.E.defected(
                        Defect.library(LibraryDefect.ResourceScopeEnded)
                    )
                )

            def retain_slot(
                s: SharedSlot[_AsyncHolder[Self.S]],
            ) -> Outcome[SharedSlot[_AsyncHolder[Self.S]], MemoryError]:
                try:
                    return .success(s.try_clone())
                except error:
                    return .failure(error^)

            var retained = self.holder.value().with_value(retain_slot)
            if not retained:
                self._release_claim()
                self.done = True
                return Outcome[Self.A, Self.E].failure(
                    Self.E.defected(
                        Defect.library(LibraryDefect.ResourceScopeEnded)
                    )
                )
            var slot_outcome = retained.take()
            try:
                self.slot = slot_outcome^.take()
            except error:
                self._release_claim()
                self.done = True
                return Outcome[Self.A, Self.E].failure(
                    Self.E.refused(
                        Refusal(error.requested, error.available, 0, error.code)
                    )
                )
            var ptr = self.slot.value()._unsafe_mut_pointer()
            var acquired = False
            with BlockingScopedLock(ptr[].gate):
                if not ptr[].busy:
                    ptr[].busy = True
                    acquired = True
            if not acquired:
                self.slot = None
                context._wake_armed = False
                return None
            self.claimed = True
        var ptr = self.slot.value()._unsafe_mut_pointer()
        if not ptr[].source:
            self._release_claim()
            self.done = True
            return Outcome[Self.A, Self.E].success(Chunk[Self.S.Item].end())
        var polled = ptr[].source.value().poll_next(context)
        if not polled:
            return None
        var result = polled.take()
        var out: Outcome[Self.A, Self.E]
        try:
            var item = result^.take()
            if case .some(var value) = item^:
                out = Outcome[Self.A, Self.E].success(
                    Chunk[Self.S.Item].one(value^)
                )
            else:
                ptr[].source = None
                out = Outcome[Self.A, Self.E].success(Chunk[Self.S.Item].end())
        except source_err:
            ptr[].source = None
            out = Outcome[Self.A, Self.E].failure(
                Self.E.expected(Self.on_error(source_err^))
            )
        self._release_claim()
        self.done = True
        return out^


def _start_async_pull[
    S: AsyncStreamSource,
    E: Movable & Deinitable,
    R: HasMemory,
    on_error: def(var S.Error) thin -> E,
](
    resource: ResourceValue[SharedSlot[_AsyncHolder[S]]],
    mut env: R,
    context: RunContext,
) raises MemoryError -> _AsyncPullOp[S, E, on_error]:
    return _AsyncPullOp[S, E, on_error](resource.try_clone())


def _pull_async_source[
    S: AsyncStreamSource,
    E: Movable & Deinitable,
    R: HasMemory,
    on_error: def(var S.Error) thin -> E,
](
    unused: NoneType,
    resource: ResourceValue[SharedSlot[_AsyncHolder[S]]],
    construction: EffectConstruction[E, R],
) -> Effect[Chunk[S.Item], E, R]:
    try:
        return Effect[Chunk[S.Item], E, R].pending_reason_with_storage[
            ResourceValue[SharedSlot[_AsyncHolder[S]]],
            _AsyncPullOp[S, E, on_error],
            _start_async_pull[S, E, R, on_error],
        ](construction, resource.try_clone())
    except error:
        return .construction_refused(construction, error^)


def _box_async_source_with_construction[
    S: AsyncStreamSource, E: Movable & Deinitable, R: HasMemory
](
    construction: EffectConstruction[E, R],
    var source: S,
    mut env: R,
) -> Effect[
    SharedSlot[_AsyncHolder[S]], E, R
]:
    try:
        var holder = (
            env.memory()
            .reserve[_AsyncHolder[S]]()
            .initialize(_AsyncHolder[S](source^))
            .share()
        )
        return Effect[
            SharedSlot[_AsyncHolder[S]], E, R
        ].from_result_once_with_storage(
            construction,
            Outcome[SharedSlot[_AsyncHolder[S]], E].success(holder^),
        )
    except error:
        return .construction_refused(construction, error^)


def _release_async_holder[
    S: AsyncStreamSource,
    E: Movable & Deinitable,
    D: Movable & Deinitable,
    DisposeOp: PendingOperation,
    dispose: def(
        D, var Optional[S], PrimaryOutcome[E]
    ) thin raises FailureReason[E] -> DisposeOp,
](
    capture: D,
    var holder: SharedSlot[_AsyncHolder[S]],
    primary: PrimaryOutcome[E],
) raises FailureReason[E] -> DisposeOp:
    var source: Optional[S] = None
    var ptr = holder._unsafe_mut_pointer()
    with BlockingScopedLock(ptr[].gate):
        if ptr[].source:
            source = ptr[].source.take()
    return dispose(capture, source^, primary)


def _from_async_iterable_effect_impl[
    S: AsyncStreamSource,
    E: Movable & Deinitable,
    R: HasMemory,
    D: Movable & Deinitable,
    DisposeOp: PendingOperation,
    on_error: def(var S.Error) thin -> E,
    dispose: def(
        D, var Optional[S], PrimaryOutcome[E]
    ) thin raises FailureReason[E] -> DisposeOp,
](
    construction: EffectConstruction[E, R],
    var acquire: Effect[S, E, R],
    var dispose_capture: D,
    var cleanup: Optional[PreparedCleanupConfig[E]] = None,
) -> Stream[S.Item, E, R]:
    """Acquire a fresh owned AsyncStreamSource per scoped opening with single disposal.
    """
    comptime assert (
        DisposeOp.A == NoneType and DisposeOp.E == FailureReason[E]
    ), "async stream dispose must match error domain"
    require_owned_capture[S]()
    require_owned_capture[E]()
    require_owned_capture[D]()
    require_owned_capture[DisposeOp]()
    try:
        var boxed = acquire^.flat_map_with_storage[
            EffectConstruction[E, R],
            SharedSlot[_AsyncHolder[S]],
            _box_async_source_with_construction[S, E, R],
        ](construction, construction.try_clone())
        return _from_pull_impl[
            SharedSlot[_AsyncHolder[S]],
            S.Item,
            E,
            R,
            NoneType,
            D,
            DisposeOp,
            _pull_async_source[S, E, R, on_error],
            _release_async_holder[S, E, D, DisposeOp, dispose],
        ](construction, boxed^, None, dispose_capture^, cleanup^)
    except error:
        return Stream[S.Item, E, R].refused(error^, construction._on_memory)


def from_async_iterable_effect[
    S: AsyncStreamSource,
    E: Movable & Deinitable,
    R: HasMemory,
    D: Movable & Deinitable,
    DisposeOp: PendingOperation,
    on_error: def(var S.Error) thin -> E,
    dispose: def(
        D, var Optional[S], PrimaryOutcome[E]
    ) thin raises FailureReason[E] -> DisposeOp,
](
    construction: EffectConstruction[E, R],
    var acquire: Effect[S, E, R],
    var dispose_capture: D,
    var cleanup: Optional[PreparedCleanupConfig[E]] = None,
) -> Stream[S.Item, E, R]:
    return _from_async_iterable_effect_impl[
        S, E, R, D, DisposeOp, on_error, dispose
    ](
        construction,
        acquire^,
        dispose_capture^,
        cleanup^,
    )


def _make_async_source[
    S: AsyncStreamSource,
    C: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    factory: def(C) thin -> S,
](capture: C, mut env: R) -> Outcome[S, E]:
    return .success(factory(capture))


def _from_async_iterable_impl[
    S: AsyncStreamSource,
    C: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    D: Movable & Deinitable,
    DisposeOp: PendingOperation,
    factory: def(C) thin -> S,
    on_error: def(var S.Error) thin -> E,
    dispose: def(
        D, var Optional[S], PrimaryOutcome[E]
    ) thin raises FailureReason[E] -> DisposeOp,
](
    construction: EffectConstruction[E, R],
    var capture: C,
    var dispose_capture: D,
    var cleanup: Optional[PreparedCleanupConfig[E]] = None,
) -> Stream[S.Item, E, R]:
    """Build a cold Stream from a fresh owned AsyncStreamSource factory."""
    require_owned_capture[C]()
    var acquire = Effect[S, E, R]._leaf_with_storage[
        C, _make_async_source[S, C, E, R, factory]
    ](
        construction,
        capture^,
    )
    return _from_async_iterable_effect_impl[
        S, E, R, D, DisposeOp, on_error, dispose
    ](
        construction,
        acquire^,
        dispose_capture^,
        cleanup^,
    )


def from_async_iterable[
    S: AsyncStreamSource,
    C: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    D: Movable & Deinitable,
    DisposeOp: PendingOperation,
    factory: def(C) thin -> S,
    on_error: def(var S.Error) thin -> E,
    dispose: def(
        D, var Optional[S], PrimaryOutcome[E]
    ) thin raises FailureReason[E] -> DisposeOp,
](
    construction: EffectConstruction[E, R],
    var capture: C,
    var dispose_capture: D,
    var cleanup: Optional[PreparedCleanupConfig[E]] = None,
) -> Stream[S.Item, E, R]:
    return _from_async_iterable_impl[
        S, C, E, R, D, DisposeOp, factory, on_error, dispose
    ](
        construction,
        capture^,
        dispose_capture^,
        cleanup^,
    )


# ---------------------------------------------------------------------------
# map_effect
# ---------------------------------------------------------------------------


@fieldwise_init
struct _MapBatchState[
    A: Movable & Deinitable,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    C: Movable & Deinitable,
](Movable, UnsafeAuditedCapture):
    var capture: SharedSlot[Self.C]
    var construction: EffectConstruction[Self.E, Self.R]
    var pending: Chunk[Self.A]
    var out: Optional[PreparedValues[Self.B]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.B]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.C]()


def _map_batch_continue[
    A: Movable & Deinitable,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    C: Movable & Deinitable,
](state: SharedSlot[_MapBatchState[A, B, E, R, C]], env: R) -> Bool:
    return len(state.value().pending) > 0


def _map_batch_push[
    A: Movable & Deinitable,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    C: Movable & Deinitable,
](
    state: SharedSlot[_MapBatchState[A, B, E, R, C]], var mapped: B, mut env: R
) -> Effect[SharedSlot[_MapBatchState[A, B, E, R, C]], E, R]:
    comptime Owner = SharedSlot[_MapBatchState[A, B, E, R, C]]
    var ptr = state._unsafe_mut_pointer()
    ref construction = ptr[].construction
    try:
        ptr[].out.value().append(mapped^)
        return Effect[Owner, E, R].from_result_once_with_storage(
            construction, .success(state.try_clone())
        )
    except error:
        return .construction_refused(construction, error^)


def _map_batch_step[
    A: Movable & Deinitable,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    C: Movable & Deinitable,
    transform: def(C, var A, EffectConstruction[E, R]) thin -> Effect[B, E, R],
](var state: SharedSlot[_MapBatchState[A, B, E, R, C]], mut env: R) -> Effect[
    SharedSlot[_MapBatchState[A, B, E, R, C]], E, R
]:
    comptime Owner = SharedSlot[_MapBatchState[A, B, E, R, C]]
    var ptr = state._unsafe_mut_pointer()
    ref construction = ptr[].construction
    var item = ptr[].pending.take_next()
    if not item:
        return Effect[Owner, E, R].from_result_once_with_storage(
            construction, .success(state^)
        )
    var child = transform(ptr[].capture.value(), item.take(), construction)
    return child^.flat_map_with_storage[
        Owner, Owner, _map_batch_push[A, B, E, R, C]
    ](construction, state^)


def _map_batch_finish[
    A: Movable & Deinitable,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    C: Movable & Deinitable,
](
    unused: NoneType, var state: SharedSlot[_MapBatchState[A, B, E, R, C]]
) -> Chunk[B]:
    var ptr = state._unsafe_mut_pointer()
    var result = Chunk[B].values(ptr[].out.take())
    _ = state^
    return result^


def _wrap_chunk_one[
    B: Movable & Deinitable
](unused: NoneType, var value: B) -> Chunk[B]:
    return Chunk[B].one(value^)


@fieldwise_init
struct _MapChunkCtx[
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    C: Movable & Deinitable,
](Movable, UnsafeAuditedCapture):
    var capture: SharedSlot[Self.C]
    var construction: EffectConstruction[Self.E, Self.R]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.B]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.C]()


def _transform_chunk[
    A: Movable & Deinitable,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    C: Movable & Deinitable,
    transform: def(C, var A, EffectConstruction[E, R]) thin -> Effect[B, E, R],
](ctx: _MapChunkCtx[B, E, R, C], var chunk: Chunk[A], mut env: R) -> Effect[
    Chunk[B], E, R
]:
    if chunk.is_end():
        return Effect[Chunk[B], E, R].from_result_once_with_storage(
            ctx.construction,
            .success(Chunk[B].end()),
        )
    var count = len(chunk)
    if count == 0:
        return Effect[Chunk[B], E, R].from_result_once_with_storage(
            ctx.construction,
            .success(Chunk[B].values(PreparedValues[B]())),
        )
    if count == 1:
        var one = chunk.take_next()
        var mapped = transform(
            ctx.capture.value(), one.take(), ctx.construction
        )
        return mapped^.map_with_storage[NoneType, Chunk[B], _wrap_chunk_one[B]](
            ctx.construction, None
        )
    try:
        var out = PreparedValues[B](env.memory(), count)
        var state = (
            env.memory()
            .reserve[_MapBatchState[A, B, E, R, C]]()
            .initialize(
                _MapBatchState[A, B, E, R, C](
                    ctx.capture.try_clone(),
                    ctx.construction.try_clone(),
                    chunk^,
                    out^,
                )
            )
            .share()
        )
        var seed = Effect[
            SharedSlot[_MapBatchState[A, B, E, R, C]], E, R
        ].from_result_once_with_storage(
            ctx.construction,
            .success(state^),
        )
        var looped = iterate_with_storage[
            SharedSlot[_MapBatchState[A, B, E, R, C]],
            E,
            R,
            _map_batch_continue[A, B, E, R, C],
            _map_batch_step[A, B, E, R, C, transform],
        ](ctx.construction, seed^)
        return looped^.map_with_storage[
            NoneType, Chunk[B], _map_batch_finish[A, B, E, R, C]
        ](ctx.construction, None)
    except error:
        return .construction_refused(ctx.construction, error^)


@fieldwise_init
struct _MappedReader[
    A: Movable & Deinitable,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    C: Movable & Deinitable,
    transform: def(C, var A, EffectConstruction[E, R]) thin -> Effect[B, E, R],
](EffectStreamReader, UnsafeAuditedCapture):
    comptime Item = Self.B
    comptime Error = Self.E
    comptime Environment = Self.R
    var inner: StreamReader[Self.A, Self.E, Self.R]
    var capture: SharedSlot[Self.C]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.B]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.C]()

    def read(
        self, construction: EffectConstruction[Self.E, Self.R]
    ) -> Effect[Chunk[Self.B], Self.E, Self.R]:
        try:
            var ctx = _MapChunkCtx[Self.B, Self.E, Self.R, Self.C](
                self.capture.try_clone(), construction.try_clone()
            )
            return self.inner.pull().flat_map_with_storage[
                _MapChunkCtx[Self.B, Self.E, Self.R, Self.C],
                Chunk[Self.B],
                _transform_chunk[
                    Self.A, Self.B, Self.E, Self.R, Self.C, Self.transform
                ],
            ](construction, ctx^)
        except error:
            return .construction_refused(construction, error^)

    def close(
        self, construction: EffectConstruction[Self.E, Self.R]
    ) -> Effect[NoneType, Self.E, Self.R]:
        return self.inner.close()


@fieldwise_init
struct _MapEffectFactory[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    C: Movable & Deinitable,
](Movable, UnsafeAuditedCapture):
    var upstream: Stream[Self.A, Self.E, Self.R]
    var capture: SharedSlot[Self.C]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.C]()


def _wrap_mapped_reader[
    A: Movable & Deinitable,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    C: Movable & Deinitable,
    transform: def(C, var A, EffectConstruction[E, R]) thin -> Effect[B, E, R],
](
    capture: SharedSlot[_PullWrapCapture[C]], var inner: StreamReader[A, E, R]
) -> _MappedReader[A, B, E, R, C, transform]:
    return _MappedReader[A, B, E, R, C, transform](
        inner^, capture._unsafe_mut_pointer()[].pull_capture.take()
    )


def _open_map_effect[
    A: Movable & Deinitable,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    C: Movable & Deinitable,
    transform: def(C, var A, EffectConstruction[E, R]) thin -> Effect[B, E, R],
](
    factory: _MapEffectFactory[A, E, R, C],
    var scope: SharedScope[E],
    construction: EffectConstruction[E, R],
) -> Effect[_MappedReader[A, B, E, R, C, transform], E, R]:
    try:
        var held = (
            construction.memory()
            .reserve[_PullWrapCapture[C]]()
            .initialize(_PullWrapCapture[C](factory.capture.try_clone()))
            .share()
        )
        var opened = factory.upstream.open(scope)
        return opened^.map_with_storage[
            SharedSlot[_PullWrapCapture[C]],
            _MappedReader[A, B, E, R, C, transform],
            _wrap_mapped_reader[A, B, E, R, C, transform],
        ](construction, held^)
    except error:
        return .construction_refused(construction, error^)


def map_effect_stream[
    A: Movable & Deinitable,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    C: Movable & Deinitable,
    transform: def(C, var A, EffectConstruction[E, R]) thin -> Effect[B, E, R],
](
    var upstream: Stream[A, E, R],
    var capture: C,
    construction: EffectConstruction[E, R],
) -> Stream[B, E, R]:
    """Run an Effect for each stream item while preserving stream scope and errors.
    """
    require_owned_capture[A]()
    require_owned_capture[B]()
    require_owned_capture[E]()
    require_owned_capture[C]()
    try:
        var owner = (
            construction.memory().reserve[C]().initialize(capture^).share()
        )
        return Stream[B, E, R].from_effect_factory[
            _MappedReader[A, B, E, R, C, transform],
            _MapEffectFactory[A, E, R, C],
            _open_map_effect[A, B, E, R, C, transform],
        ](_MapEffectFactory[A, E, R, C](upstream^, owner^), construction)
    except error:
        return Stream[B, E, R].refused(error^, construction._on_memory)


# ---------------------------------------------------------------------------
# provide_some
# ---------------------------------------------------------------------------


@fieldwise_init
struct _ProvidedReader[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    Inner: HasMemory & Deinitable,
    Outer: HasMemory & Deinitable,
    C: Movable & Deinitable,
    project: def(C, Outer) thin raises MemoryError -> Inner,
](EffectStreamReader, UnsafeAuditedCapture):
    comptime Item = Self.A
    comptime Error = Self.E
    comptime Environment = Self.Outer
    var inner: StreamReader[Self.A, Self.E, Self.Inner]
    var capture: SharedSlot[Self.C]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.C]()

    @staticmethod
    def _project_slot(
        slot: SharedSlot[Self.C], outer: Self.Outer
    ) raises MemoryError -> Self.Inner:
        return Self.project(slot.value(), outer)

    def read(
        self, construction: EffectConstruction[Self.E, Self.Outer]
    ) -> Effect[Chunk[Self.A], Self.E, Self.Outer]:
        try:
            return self.inner.pull().provide_some_with_storage[
                SharedSlot[Self.C],
                Self.Outer,
                Self._project_slot,
            ](construction, self.capture.try_clone())
        except error:
            return .construction_refused(construction, error^)

    def close(
        self, construction: EffectConstruction[Self.E, Self.Outer]
    ) -> Effect[NoneType, Self.E, Self.Outer]:
        try:
            return self.inner.close().provide_some_with_storage[
                SharedSlot[Self.C],
                Self.Outer,
                Self._project_slot,
            ](construction, self.capture.try_clone())
        except error:
            return .construction_refused(construction, error^)


@fieldwise_init
struct _ProvideFactory[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    Inner: HasMemory & Deinitable,
    C: Movable & Deinitable,
](Movable, UnsafeAuditedCapture):
    var upstream: Stream[Self.A, Self.E, Self.Inner]
    var capture: SharedSlot[Self.C]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.C]()


def _wrap_provided_reader[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    Inner: HasMemory & Deinitable,
    Outer: HasMemory & Deinitable,
    C: Movable & Deinitable,
    project: def(C, Outer) thin raises MemoryError -> Inner,
](
    capture: SharedSlot[_PullWrapCapture[C]],
    var inner: StreamReader[A, E, Inner],
) -> _ProvidedReader[A, E, Inner, Outer, C, project]:
    return _ProvidedReader[A, E, Inner, Outer, C, project](
        inner^, capture._unsafe_mut_pointer()[].pull_capture.take()
    )


def _project_shared[
    Inner: HasMemory & Deinitable,
    Outer: HasMemory & Deinitable,
    C: Movable & Deinitable,
    project: def(C, Outer) thin raises MemoryError -> Inner,
](slot: SharedSlot[C], outer: Outer) raises MemoryError -> Inner:
    return project(slot.value(), outer)


def _open_provide_some[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    Inner: HasMemory & Deinitable,
    Outer: HasMemory & Deinitable,
    C: Movable & Deinitable,
    project: def(C, Outer) thin raises MemoryError -> Inner,
](
    factory: _ProvideFactory[A, E, Inner, C],
    var scope: SharedScope[E],
    construction: EffectConstruction[E, Outer],
) -> Effect[_ProvidedReader[A, E, Inner, Outer, C, project], E, Outer]:
    try:
        var held = (
            construction.memory()
            .reserve[_PullWrapCapture[C]]()
            .initialize(_PullWrapCapture[C](factory.capture.try_clone()))
            .share()
        )
        var opened_inner = factory.upstream.open(scope)
        var opened_outer = opened_inner^.provide_some_with_storage[
            SharedSlot[C],
            Outer,
            _project_shared[Inner, Outer, C, project],
        ](construction, factory.capture.try_clone())
        return opened_outer^.map_with_storage[
            SharedSlot[_PullWrapCapture[C]],
            _ProvidedReader[A, E, Inner, Outer, C, project],
            _wrap_provided_reader[A, E, Inner, Outer, C, project],
        ](construction, held^)
    except error:
        return .construction_refused(construction, error^)


def provide_some_stream[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    Inner: HasMemory & Deinitable,
    Outer: HasMemory & Deinitable,
    C: Movable & Deinitable,
    project: def(C, Outer) thin raises MemoryError -> Inner,
](
    var upstream: Stream[A, E, Inner],
    var capture: C,
    construction: EffectConstruction[E, Outer],
) -> Stream[A, E, Outer]:
    """Project Outer environment to Inner at opening and each pull."""
    require_owned_capture[A]()
    require_owned_capture[E]()
    require_owned_capture[C]()
    try:
        var owner = (
            construction.memory().reserve[C]().initialize(capture^).share()
        )
        return Stream[A, E, Outer].from_effect_factory[
            _ProvidedReader[A, E, Inner, Outer, C, project],
            _ProvideFactory[A, E, Inner, C],
            _open_provide_some[A, E, Inner, Outer, C, project],
        ](_ProvideFactory[A, E, Inner, C](upstream^, owner^), construction)
    except error:
        return Stream[A, E, Outer].refused(error^, construction._on_memory)


# ---------------------------------------------------------------------------
# map_error (maps opening, pull, and owned child-scope cleanup errors E -> F)
# ---------------------------------------------------------------------------


@fieldwise_init
struct _SharedMapper[
    E: Movable & Deinitable, F: Movable & Deinitable, M: def(var E) -> F
](Movable, UnsafeAuditedCapture, def(var E) -> F):
    var mapper: SharedSlot[Self.M]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()
        require_owned_capture[Self.F]()
        require_owned_capture[Self.M]()

    def __call__(self, var error: Self.E) -> Self.F:
        return self.mapper.value()(error^)


@fieldwise_init
struct _MappedErrorReader[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    F: Movable & Deinitable,
    R: HasMemory & Deinitable,
    M: def(var E) -> F,
](EffectStreamReader, UnsafeAuditedCapture):
    comptime Item = Self.A
    comptime Error = Self.F
    comptime Environment = Self.R
    var inner: StreamReader[Self.A, Self.E, Self.R]
    var mapper: SharedSlot[Self.M]
    var cleanup: PreparedCleanupConfig[Self.F]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.F]()
        require_owned_capture[Self.M]()

    def read(
        self, construction: EffectConstruction[Self.F, Self.R]
    ) -> Effect[Chunk[Self.A], Self.F, Self.R]:
        try:
            var m = _SharedMapper[Self.E, Self.F, Self.M](
                self.mapper.try_clone()
            )
            return map_program[
                Chunk[Self.A],
                Self.E,
                Self.F,
                Self.R,
                _SharedMapper[Self.E, Self.F, Self.M],
            ](
                self.inner.pull(),
                construction,
                self.cleanup,
                m^,
            )
        except error:
            return .construction_refused(construction, error^)

    def close(
        self, construction: EffectConstruction[Self.F, Self.R]
    ) -> Effect[NoneType, Self.F, Self.R]:
        try:
            var m = _SharedMapper[Self.E, Self.F, Self.M](
                self.mapper.try_clone()
            )
            return map_program[
                NoneType,
                Self.E,
                Self.F,
                Self.R,
                _SharedMapper[Self.E, Self.F, Self.M],
            ](
                self.inner.close(),
                construction,
                self.cleanup,
                m^,
            )
        except error:
            return .construction_refused(construction, error^)


@fieldwise_init
struct _MapErrorFactory[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    F: Movable & Deinitable,
    R: HasMemory & Deinitable,
    M: def(var E) -> F,
](Movable, UnsafeAuditedCapture):
    var upstream: Stream[Self.A, Self.E, Self.R]
    var source: EffectConstruction[Self.E, Self.R]
    var execution: PreparedScopedExecution[Self.E]
    var cleanup: PreparedCleanupConfig[Self.F]
    var mapper: SharedSlot[Self.M]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.F]()
        require_owned_capture[Self.M]()


@fieldwise_init
struct _MapErrorBind[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    F: Movable & Deinitable,
    R: HasMemory & Deinitable,
    M: def(var E) -> F,
](Movable, UnsafeAuditedCapture):
    var upstream: Stream[Self.A, Self.E, Self.R]
    var target: EffectConstruction[Self.F, Self.R]
    var cleanup: PreparedCleanupConfig[Self.F]
    var mapper: SharedSlot[Self.M]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.F]()
        require_owned_capture[Self.M]()


@fieldwise_init
struct _MapErrorWrap[F: Movable & Deinitable, M: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var mapper: Optional[SharedSlot[Self.M]]
    var cleanup: Optional[PreparedCleanupConfig[Self.F]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.F]()
        require_owned_capture[Self.M]()


def _wrap_mapped_error_reader[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    F: Movable & Deinitable,
    R: HasMemory & Deinitable,
    M: def(var E) -> F,
](
    wrap: SharedSlot[_MapErrorWrap[F, M]], var inner: StreamReader[A, E, R]
) -> _MappedErrorReader[A, E, F, R, M]:
    var ptr = wrap._unsafe_mut_pointer()
    return _MappedErrorReader[A, E, F, R, M](
        inner^, ptr[].mapper.take(), ptr[].cleanup.take()
    )


def _open_in_child[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    F: Movable & Deinitable,
    R: HasMemory & Deinitable,
    M: def(var E) -> F,
](
    bind: _MapErrorBind[A, E, F, R, M],
    var inner_scope: SharedScope[E],
    mut env: R,
) -> Effect[_MappedErrorReader[A, E, F, R, M], F, R]:
    try:
        var m = _SharedMapper[E, F, M](bind.mapper.try_clone())
        var opened = map_program[
            StreamReader[A, E, R], E, F, R, _SharedMapper[E, F, M]
        ](
            bind.upstream.open(inner_scope),
            bind.target,
            bind.cleanup,
            m^,
        )
        var wrap = (
            bind.target.memory()
            .reserve[_MapErrorWrap[F, M]]()
            .initialize(
                _MapErrorWrap[F, M](
                    bind.mapper.try_clone(), bind.cleanup.try_clone()
                )
            )
            .share()
        )
        return opened^.map_with_storage[
            SharedSlot[_MapErrorWrap[F, M]],
            _MappedErrorReader[A, E, F, R, M],
            _wrap_mapped_error_reader[A, E, F, R, M],
        ](bind.target, wrap^)
    except error:
        return .construction_refused(bind.target, error^)


def _open_map_error[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    F: Movable & Deinitable,
    R: HasMemory & Deinitable,
    M: def(var E) -> F,
](
    factory: _MapErrorFactory[A, E, F, R, M],
    var outer_scope: SharedScope[F],
    target: EffectConstruction[F, R],
) -> Effect[_MappedErrorReader[A, E, F, R, M], F, R]:
    try:
        var child_map = _SharedMapper[E, F, M](factory.mapper.try_clone())
        var child = make_child[E, F, R, _SharedMapper[E, F, M]](
            factory.source,
            target,
            factory.execution,
            outer_scope,
            factory.cleanup,
            child_map^,
        )
        var bind = _MapErrorBind[A, E, F, R, M](
            factory.upstream.try_clone(),
            target.try_clone(),
            factory.cleanup.try_clone(),
            factory.mapper.try_clone(),
        )
        return child^.flat_map_with_storage[
            _MapErrorBind[A, E, F, R, M],
            _MappedErrorReader[A, E, F, R, M],
            _open_in_child[A, E, F, R, M],
        ](target, bind^)
    except error:
        return .construction_refused(target, error^)


def map_error_stream[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    F: Movable & Deinitable,
    R: HasMemory & Deinitable,
    M: def(var E) -> F,
](
    var upstream: Stream[A, E, R],
    source: EffectConstruction[E, R],
    target: EffectConstruction[F, R],
    execution: PreparedScopedExecution[E],
    cleanup: PreparedCleanupConfig[F],
    var mapper: M,
) -> Stream[A, F, R]:
    """Map opening, pull, and owned child-scope cleanup errors E -> F."""
    require_owned_capture[A]()
    require_owned_capture[E]()
    require_owned_capture[F]()
    require_owned_capture[M]()
    try:
        var map_slot = target.memory().reserve[M]().initialize(mapper^).share()
        var factory = _MapErrorFactory[A, E, F, R, M](
            upstream^,
            source.try_clone(),
            execution.try_clone(),
            cleanup.try_clone(),
            map_slot^,
        )
        return Stream[A, F, R].from_effect_factory[
            _MappedErrorReader[A, E, F, R, M],
            _MapErrorFactory[A, E, F, R, M],
            _open_map_error[A, E, F, R, M],
        ](factory^, target)
    except error:
        return Stream[A, F, R].refused(error^, target._on_memory)


# ---------------------------------------------------------------------------
# run_collect (reserves output slot BEFORE opening scope, enforces limit & capacity)
# ---------------------------------------------------------------------------


@fieldwise_init
struct _CollectState[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](Movable, UnsafeAuditedCapture):
    var reader: StreamReader[Self.A, Self.E, Self.R]
    var construction: EffectConstruction[Self.E, Self.R]
    var values: Optional[PreparedChunkValues[Self.A]]
    var limit: Optional[Int]
    var ended: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()


def _collect_continue[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](state: SharedSlot[_CollectState[A, E, R]], env: R,) -> Bool:
    return not state.value().ended


def _collect_accept[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](
    state: SharedSlot[_CollectState[A, E, R]],
    var chunk: Chunk[A],
    mut env: R,
) -> Effect[SharedSlot[_CollectState[A, E, R]], E, R]:
    comptime Owner = SharedSlot[_CollectState[A, E, R]]
    var ptr = state._unsafe_mut_pointer()
    ref construction = ptr[].construction
    if chunk.is_end():
        ptr[].ended = True
        try:
            return Effect[Owner, E, R].from_result_once_with_storage(
                construction, .success(state.try_clone())
            )
        except error:
            return .construction_refused(construction, error^)
    var count = len(chunk)
    ref values = ptr[].values.value()
    if case .some(limit) = ptr[].limit:
        var remaining = limit - len(values) if limit >= len(values) else 0
        if count > remaining:
            return Effect[Owner, E, R].from_exit_once_with_storage(
                construction,
                Exit[Owner, E].failure(
                    FailureReason[E].defected(
                        Defect.library(
                            LibraryDefect.StreamCollectionLimitExceeded
                        )
                    )
                ),
            )
    if count > values.capacity() - len(values):
        return .construction_refused(
            construction,
            MemoryError(
                MemoryError.NoSlot, count, values.capacity() - len(values)
            ),
        )
    while case .some(var item) = chunk.take_next():
        var rejected = values.try_push(item^)
        _ = rejected^
    try:
        return Effect[Owner, E, R].from_result_once_with_storage(
            construction, .success(state.try_clone())
        )
    except error:
        return .construction_refused(construction, error^)


def _collect_body[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](
    var state: SharedSlot[_CollectState[A, E, R]],
    mut env: R,
) -> Effect[
    SharedSlot[_CollectState[A, E, R]], E, R
]:
    comptime Owner = SharedSlot[_CollectState[A, E, R]]
    var ptr = state._unsafe_mut_pointer()
    ref construction = ptr[].construction
    var pull = ptr[].reader.pull()
    return pull^.flat_map_with_storage[Owner, Owner, _collect_accept[A, E, R]](
        construction, state^
    )


def _collect_finish[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](
    unused: NoneType,
    var state: SharedSlot[_CollectState[A, E, R]],
) -> PreparedChunkValues[A]:
    var result = state._unsafe_mut_pointer()[].values.take()
    _ = state^
    return result^


@fieldwise_init
struct _CollectLaunch[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](Movable, UnsafeAuditedCapture):
    var construction: EffectConstruction[Self.E, Self.R]
    var values: Optional[PreparedChunkValues[Self.A]]
    var limit: Optional[Int]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()


def _collect_after_open[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](
    launch: SharedSlot[_CollectLaunch[A, E, R]],
    var reader: StreamReader[A, E, R],
    mut env: R,
) -> Effect[PreparedChunkValues[A], E, R]:
    var ptr = launch._unsafe_mut_pointer()
    ref construction = ptr[].construction
    try:
        var state = (
            env.memory()
            .reserve[_CollectState[A, E, R]]()
            .initialize(
                _CollectState[A, E, R](
                    reader^,
                    construction.try_clone(),
                    ptr[].values.take(),
                    ptr[].limit,
                    False,
                )
            )
            .share()
        )
        var seed = Effect[
            SharedSlot[_CollectState[A, E, R]], E, R
        ].from_result_once_with_storage(
            construction,
            .success(state^),
        )
        var looped = iterate_with_storage[
            SharedSlot[_CollectState[A, E, R]],
            E,
            R,
            _collect_continue[A, E, R],
            _collect_body[A, E, R],
        ](construction, seed^)
        return looped^.map_with_storage[
            NoneType, PreparedChunkValues[A], _collect_finish[A, E, R]
        ](construction, None)
    except error:
        return .construction_refused(construction, error^)


@fieldwise_init
struct _CollectScopeInput[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](Movable, UnsafeAuditedCapture):
    var source: Stream[Self.A, Self.E, Self.R]
    var construction: EffectConstruction[Self.E, Self.R]
    var output: PreparedChunkPool[Self.A]
    var limit: Optional[Int]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()


def _collect_in_scope[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](
    input: _CollectScopeInput[A, E, R],
    scope: SharedScope[E],
    mut env: R,
) raises FailureReason[E] -> Effect[PreparedChunkValues[A], E, R]:
    try:
        # Reserve the physical destination BEFORE opening the source stream.
        var values = input.output.try_checkout()
        var launch = (
            env.memory()
            .reserve[_CollectLaunch[A, E, R]]()
            .initialize(
                _CollectLaunch[A, E, R](
                    input.construction.try_clone(), values^, input.limit
                )
            )
            .share()
        )
        var opened = input.source.open(scope)
        return opened^.flat_map_with_storage[
            SharedSlot[_CollectLaunch[A, E, R]],
            PreparedChunkValues[A],
            _collect_after_open[A, E, R],
        ](input.construction, launch^)
    except error:
        return .construction_refused(input.construction, error^)


def run_collect_stream[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](
    source: Stream[A, E, R],
    storage: EffectConstruction[E, R],
    execution: PreparedScopedExecution[E],
    output: PreparedChunkPool[A],
    limit: Optional[Int] = None,
) -> Effect[PreparedChunkValues[A], E, R]:
    """Reserve a physical output slot before opening, collect within limits, and close scope.
    """
    try:
        var input = _CollectScopeInput[A, E, R](
            source.try_clone(),
            storage.try_clone(),
            output.try_clone(),
            limit,
        )
        return scoped_with_storage[
            _CollectScopeInput[A, E, R],
            PreparedChunkValues[A],
            E,
            R,
            _collect_in_scope[A, E, R],
        ](storage, input^, 0, execution.try_clone())
    except error:
        return .construction_refused(storage, error^)


# ---------------------------------------------------------------------------
# run_for_each (opens in prepared scope, runs consume(item) in order, awaits close)
# ---------------------------------------------------------------------------


@fieldwise_init
struct _ForEachState[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    C: Movable & Deinitable,
](Movable, UnsafeAuditedCapture):
    var reader: StreamReader[Self.A, Self.E, Self.R]
    var construction: EffectConstruction[Self.E, Self.R]
    var capture: SharedSlot[Self.C]
    var chunk: Optional[Chunk[Self.A]]
    var ended: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.C]()


def _for_each_continue[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    C: Movable & Deinitable,
](state: SharedSlot[_ForEachState[A, E, R, C]], env: R,) -> Bool:
    return not state.value().ended


def _for_each_receive[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    C: Movable & Deinitable,
](
    state: SharedSlot[_ForEachState[A, E, R, C]],
    var chunk: Chunk[A],
    mut env: R,
) -> Effect[SharedSlot[_ForEachState[A, E, R, C]], E, R]:
    var ptr = state._unsafe_mut_pointer()
    ptr[].ended = chunk.is_end()
    ptr[].chunk = chunk^
    try:
        return Effect[
            SharedSlot[_ForEachState[A, E, R, C]], E, R
        ].from_result_once_with_storage(
            ptr[].construction,
            .success(state.try_clone()),
        )
    except error:
        return .construction_refused(ptr[].construction, error^)


def _for_each_stepped[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    C: Movable & Deinitable,
](
    state: SharedSlot[_ForEachState[A, E, R, C]],
    var done: NoneType,
    mut env: R,
) -> Effect[SharedSlot[_ForEachState[A, E, R, C]], E, R]:
    var ptr = state._unsafe_mut_pointer()
    try:
        return Effect[
            SharedSlot[_ForEachState[A, E, R, C]], E, R
        ].from_result_once_with_storage(
            ptr[].construction,
            .success(state.try_clone()),
        )
    except error:
        return .construction_refused(ptr[].construction, error^)


def _for_each_body[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    C: Movable & Deinitable,
    consume: def(C, var A, EffectConstruction[E, R]) thin -> Effect[
        NoneType, E, R
    ],
](var state: SharedSlot[_ForEachState[A, E, R, C]], mut env: R) -> Effect[
    SharedSlot[_ForEachState[A, E, R, C]], E, R
]:
    comptime Owner = SharedSlot[_ForEachState[A, E, R, C]]
    var ptr = state._unsafe_mut_pointer()
    ref construction = ptr[].construction
    if ptr[].chunk:
        var next = ptr[].chunk.value().take_next()
        if next:
            var child = consume(
                ptr[].capture.value(), next.take(), construction
            )
            return child^.flat_map_with_storage[
                Owner, Owner, _for_each_stepped[A, E, R, C]
            ](construction, state^)
        ptr[].chunk = None
    var pull = ptr[].reader.pull()
    return pull^.flat_map_with_storage[
        Owner, Owner, _for_each_receive[A, E, R, C]
    ](construction, state^)


def _for_each_done[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    C: Movable & Deinitable,
](
    unused: NoneType,
    var state: SharedSlot[_ForEachState[A, E, R, C]],
) -> NoneType:
    return None


@fieldwise_init
struct _ForEachLaunch[
    E: Movable & Deinitable, R: HasMemory, C: Movable & Deinitable
](Movable, UnsafeAuditedCapture):
    var construction: EffectConstruction[Self.E, Self.R]
    var capture: SharedSlot[Self.C]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()
        require_owned_capture[Self.C]()


def _for_each_after_open[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    C: Movable & Deinitable,
    consume: def(C, var A, EffectConstruction[E, R]) thin -> Effect[
        NoneType, E, R
    ],
](
    launch: _ForEachLaunch[E, R, C],
    var reader: StreamReader[A, E, R],
    mut env: R,
) -> Effect[NoneType, E, R]:
    ref construction = launch.construction
    try:
        var state = (
            env.memory()
            .reserve[_ForEachState[A, E, R, C]]()
            .initialize(
                _ForEachState[A, E, R, C](
                    reader^,
                    construction.try_clone(),
                    launch.capture.try_clone(),
                    None,
                    False,
                )
            )
            .share()
        )
        var seed = Effect[
            SharedSlot[_ForEachState[A, E, R, C]], E, R
        ].from_result_once_with_storage(
            construction,
            .success(state^),
        )
        var looped = iterate_with_storage[
            SharedSlot[_ForEachState[A, E, R, C]],
            E,
            R,
            _for_each_continue[A, E, R, C],
            _for_each_body[A, E, R, C, consume],
        ](construction, seed^)
        return looped^.map_with_storage[
            NoneType, NoneType, _for_each_done[A, E, R, C]
        ](construction, None)
    except error:
        return .construction_refused(construction, error^)


@fieldwise_init
struct _ForEachScopeInput[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    C: Movable & Deinitable,
](Movable, UnsafeAuditedCapture):
    var source: Stream[Self.A, Self.E, Self.R]
    var construction: EffectConstruction[Self.E, Self.R]
    var capture: SharedSlot[Self.C]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.C]()


def _for_each_in_scope[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    C: Movable & Deinitable,
    consume: def(C, var A, EffectConstruction[E, R]) thin -> Effect[
        NoneType, E, R
    ],
](
    input: _ForEachScopeInput[A, E, R, C], scope: SharedScope[E], mut env: R
) raises FailureReason[E] -> Effect[NoneType, E, R]:
    try:
        var launch = _ForEachLaunch[E, R, C](
            input.construction.try_clone(), input.capture.try_clone()
        )
        var opened = input.source.open(scope)
        return opened^.flat_map_with_storage[
            _ForEachLaunch[E, R, C],
            NoneType,
            _for_each_after_open[A, E, R, C, consume],
        ](input.construction, launch^)
    except error:
        return .construction_refused(input.construction, error^)


def run_for_each_stream[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    C: Movable & Deinitable,
    consume: def(C, var A, EffectConstruction[E, R]) thin -> Effect[
        NoneType, E, R
    ],
](
    source: Stream[A, E, R],
    storage: EffectConstruction[E, R],
    execution: PreparedScopedExecution[E],
    var capture: C,
) -> Effect[NoneType, E, R]:
    """Consume items in order inside a prepared scope, awaiting cleanup before publishing.
    """
    require_owned_capture[C]()
    try:
        var owner = storage.memory().reserve[C]().initialize(capture^).share()
        var input = _ForEachScopeInput[A, E, R, C](
            source.try_clone(), storage.try_clone(), owner^
        )
        return scoped_with_storage[
            _ForEachScopeInput[A, E, R, C],
            NoneType,
            E,
            R,
            _for_each_in_scope[A, E, R, C, consume],
        ](storage, input^, 0, execution.try_clone())
    except error:
        return .construction_refused(storage, error^)


# ---------------------------------------------------------------------------
# Methods directly on Stream[A, E, R]
# ---------------------------------------------------------------------------


__extension Stream:
    @staticmethod
    def from_pull[
        T: Movable & Deinitable,
        P: Movable & Deinitable,
        D: Movable & Deinitable,
        ReleaseOp: PendingOperation,
        pull_fn: def(
            P, ResourceValue[T], EffectConstruction[Self.E, Self.R]
        ) thin -> Effect[Chunk[Self.A], Self.E, Self.R],
        release_fn: def(
            D, var T, PrimaryOutcome[Self.E]
        ) thin raises FailureReason[Self.E] -> ReleaseOp,
    ](
        construction: EffectConstruction[Self.E, Self.R],
        var acquire: Effect[T, Self.E, Self.R],
        var pull_capture: P,
        var release_capture: D,
        var cleanup: Optional[PreparedCleanupConfig[Self.E]] = None,
    ) -> Self:
        return _from_pull_impl[
            T, Self.A, Self.E, Self.R, P, D, ReleaseOp, pull_fn, release_fn
        ](
            construction,
            acquire^,
            pull_capture^,
            release_capture^,
            cleanup^,
        )

    @staticmethod
    def from_pull_future_with_storage[
        T: Movable & Deinitable,
        P: Movable & Deinitable,
        D: Movable & Deinitable,
        ReleaseOp: PendingOperation,
        pull_fn: def(
            P, ResourceValue[T], EffectConstruction[Self.E, Self.R]
        ) thin -> Effect[Chunk[Self.A], Self.E, Self.R],
        release_fn: def(
            D, var T, PrimaryOutcome[Self.E]
        ) thin raises FailureReason[Self.E] -> ReleaseOp,
    ](
        construction: EffectConstruction[Self.E, Self.R],
        cleanup: PreparedCleanupConfig[Self.E],
        var acquire: Effect[T, Self.E, Self.R],
        var pull_capture: P,
        var release_capture: D,
    ) -> Self:
        return _from_pull_future_with_storage_impl[
            T, Self.A, Self.E, Self.R, P, D, ReleaseOp, pull_fn, release_fn
        ](
            construction,
            cleanup,
            acquire^,
            pull_capture^,
            release_capture^,
        )

    @staticmethod
    def from_iterable[
        It: OwnedStreamIterator,
        C: Movable & Deinitable,
        factory: def(C) thin -> It,
    ](
        construction: EffectConstruction[Self.E, Self.R], var capture: C
    ) -> Self where (It.Item == Self.A):
        from std.builtin.rebind import rebind_var

        return rebind_var[Self](
            _from_iterable_impl[It, C, Self.E, Self.R, factory](
                construction, capture^
            )
        )

    @staticmethod
    def from_async_iterable[
        S: AsyncStreamSource,
        C: Movable & Deinitable,
        D: Movable & Deinitable,
        DisposeOp: PendingOperation,
        factory: def(C) thin -> S,
        on_error: def(var S.Error) thin -> Self.E,
        dispose: def(
            D, var Optional[S], PrimaryOutcome[Self.E]
        ) thin raises FailureReason[Self.E] -> DisposeOp,
    ](
        construction: EffectConstruction[Self.E, Self.R],
        var capture: C,
        var dispose_capture: D,
        var cleanup: Optional[PreparedCleanupConfig[Self.E]] = None,
    ) -> Self where (S.Item == Self.A):
        from std.builtin.rebind import rebind_var

        return rebind_var[Self](
            _from_async_iterable_impl[
                S, C, Self.E, Self.R, D, DisposeOp, factory, on_error, dispose
            ](
                construction,
                capture^,
                dispose_capture^,
                cleanup^,
            )
        )

    @staticmethod
    def from_async_iterable_effect[
        S: AsyncStreamSource,
        D: Movable & Deinitable,
        DisposeOp: PendingOperation,
        on_error: def(var S.Error) thin -> Self.E,
        dispose: def(
            D, var Optional[S], PrimaryOutcome[Self.E]
        ) thin raises FailureReason[Self.E] -> DisposeOp,
    ](
        construction: EffectConstruction[Self.E, Self.R],
        var acquire: Effect[S, Self.E, Self.R],
        var dispose_capture: D,
        var cleanup: Optional[PreparedCleanupConfig[Self.E]] = None,
    ) -> Self where (S.Item == Self.A):
        from std.builtin.rebind import rebind_var

        return rebind_var[Self](
            _from_async_iterable_effect_impl[
                S, Self.E, Self.R, D, DisposeOp, on_error, dispose
            ](
                construction,
                acquire^,
                dispose_capture^,
                cleanup^,
            )
        )

    def map_effect[
        B: Movable & Deinitable,
        C: Movable & Deinitable,
        transform: def(
            C, var Self.A, EffectConstruction[Self.E, Self.R]
        ) thin -> Effect[B, Self.E, Self.R],
    ](
        deinit self,
        var capture: C,
        construction: EffectConstruction[Self.E, Self.R],
    ) -> Stream[B, Self.E, Self.R]:
        return map_effect_stream[Self.A, B, Self.E, Self.R, C, transform](
            self^, capture^, construction
        )

    def provide_some[
        Outer: HasMemory & Deinitable,
        C: Movable & Deinitable,
        project: def(C, Outer) thin raises MemoryError -> Self.R,
        Inner: HasMemory & Deinitable = Self.R,
    ](
        deinit self,
        var capture: C,
        construction: EffectConstruction[Self.E, Outer],
    ) -> Stream[Self.A, Self.E, Outer]:
        from std.builtin.rebind import rebind, rebind_var

        return provide_some_stream[
            Self.A,
            Self.E,
            Inner,
            Outer,
            C,
            rebind[def(C, Outer) thin raises MemoryError -> Inner](project),
        ](
            rebind_var[Stream[Self.A, Self.E, Inner]](self^),
            capture^,
            construction,
        )

    def map_error[
        F: Movable & Deinitable,
        M: def(var Self.E) -> F,
        Env: HasMemory & Deinitable = Self.R,
    ](
        deinit self,
        source: EffectConstruction[Self.E, Self.R],
        target: EffectConstruction[F, Self.R],
        execution: PreparedScopedExecution[Self.E],
        cleanup: PreparedCleanupConfig[F],
        var mapper: M,
    ) -> Stream[Self.A, F, Self.R]:
        from std.builtin.rebind import rebind, rebind_var

        return rebind_var[Stream[Self.A, F, Self.R]](
            map_error_stream[Self.A, Self.E, F, Env, M](
                rebind_var[Stream[Self.A, Self.E, Env]](self^),
                rebind[EffectConstruction[Self.E, Env]](source),
                rebind[EffectConstruction[F, Env]](target),
                execution,
                cleanup,
                mapper^,
            )
        )

    def run_collect(
        self,
        storage: EffectConstruction[Self.E, Self.R],
        execution: PreparedScopedExecution[Self.E],
        output: PreparedChunkPool[Self.A],
        limit: Optional[Int] = None,
    ) -> Effect[PreparedChunkValues[Self.A], Self.E, Self.R]:
        return run_collect_stream[Self.A, Self.E, Self.R](
            self, storage, execution, output, limit
        )

    def run_for_each[
        C: Movable & Deinitable,
        consume: def(
            C, var Self.A, EffectConstruction[Self.E, Self.R]
        ) thin -> Effect[NoneType, Self.E, Self.R],
    ](
        self,
        storage: EffectConstruction[Self.E, Self.R],
        execution: PreparedScopedExecution[Self.E],
        var capture: C,
    ) -> Effect[NoneType, Self.E, Self.R]:
        return run_for_each_stream[Self.A, Self.E, Self.R, C, consume](
            self, storage, execution, capture^
        )
