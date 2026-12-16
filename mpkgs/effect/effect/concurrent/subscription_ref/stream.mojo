"""Atomic current-value subscription adapted to the existing scoped Effect stream."""
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from .reference import SubscriptionRef, SubscriptionSnapshot, _memory
from ..pub_sub import PayloadView, PubSubError, PreparedSubscriptionTake
from ...core.computation import Effect, EffectConstruction, HasMemory
from ...core.outcome import Outcome, FailureReason, PrimaryOutcome, Defect
from ...core.defect import LibraryDefect
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...memory.storage import (
    PreparedMemory,
    MemoryError,
    SharedSlot,
    Reservation,
)
from ...memory.cleanup import PreparedCleanupConfig
from ...scope.owner import ResourceValue
from ...scope.shared import SharedScope
from ...scope.acquisition import _acquire_effect_in_scope_shared_with_storage
from ...runtime.poll import PendingOperation, RunContext
from ...stream.cold import Stream, Chunk, EffectStreamReader


struct _State[T: Movable & Deinitable](Movable):
    var gate: BlockingSpinLock
    var snapshot: SubscriptionSnapshot[Self.T]
    var first: Bool
    var prepared: Bool
    var initial: Optional[PayloadView[Self.T]]
    var initial_error: Optional[PubSubError]

    def __init__(
        out self, var snapshot: SubscriptionSnapshot[Self.T], prepared: Bool
    ):
        self.gate = BlockingSpinLock()
        self.snapshot = snapshot^
        self.first = True
        self.prepared = prepared
        self.initial = None
        self.initial_error = None
        if not prepared:
            try:
                self.initial = self.snapshot.value.try_clone()
            except error:
                self.initial_error = _memory(error)


@fieldwise_init
struct _Cursor[T: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var state: SharedSlot[_State[Self.T]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()

    def close_now(self):
        var state = self.state._unsafe_mut_pointer()
        _ = state[].snapshot.subscription.close_now()


@fieldwise_init
struct _Release[T: Movable & Deinitable](PendingOperation):
    comptime A = NoneType
    comptime E = FailureReason[PubSubError]
    var cursor: Optional[_Cursor[Self.T]]

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[NoneType, Self.E]]:
        if self.cursor:
            self.cursor.value().close_now()
            self.cursor = None
        return Outcome[NoneType, Self.E].success(None)

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))


def _release[
    T: Movable & Deinitable
](
    unused: NoneType,
    var cursor: _Cursor[T],
    primary: PrimaryOutcome[PubSubError],
) raises FailureReason[PubSubError] -> _Release[T]:
    return _Release[T](cursor^)


@fieldwise_init
struct _Pull[T: Movable & Deinitable](PendingOperation):
    comptime A = Chunk[PayloadView[Self.T]]
    comptime E = FailureReason[PubSubError]
    var ready: Optional[Outcome[Self.A, Self.E]]
    var take: Optional[PreparedSubscriptionTake[Self.T]]

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        if self.ready:
            var ready = self.ready.take()
            if ready.is_success():
                context._preserve_terminal_success = True
            return ready^
        if not self.take:
            return None
        var result = self.take.value().poll(context)
        if not result:
            return None
        self.take = None
        try:
            var event = result.take().take()
            if event.is_end():
                context._preserve_terminal_success = True
                return Outcome[Self.A, Self.E].success(Self.A.end())
            if event.is_lagged():
                return Outcome[Self.A, Self.E].failure(
                    Self.E.expected(PubSubError.lagged_error(event.missed()))
                )
            var item = event^.take_item()
            context._preserve_terminal_success = True
            return Outcome[Self.A, Self.E].success(Self.A.one(item.take()))
        except error:
            if error.code == PubSubError.interrupted:
                return Outcome[Self.A, Self.E].failure(self.cancelled())
            return Outcome[Self.A, Self.E].failure(Self.E.expected(error^))

    def request_interrupt(mut self):
        if self.take:
            self.take.value().request_interrupt()

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))


@fieldwise_init
struct _Reader[T: Movable & Deinitable, R: HasMemory](
    EffectStreamReader, UnsafeAuditedCapture
):
    comptime Item = PayloadView[Self.T]
    comptime Error = PubSubError
    comptime Environment = Self.R
    var cursor: ResourceValue[_Cursor[Self.T]]
    var listeners: PreparedMemory

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()
        require_owned_capture[ResourceValue[_Cursor[Self.T]]]()

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.cursor.try_clone(), self.listeners.try_clone())

    def read(
        self, construction: EffectConstruction[PubSubError, Self.R]
    ) -> Effect[Chunk[Self.Item], PubSubError, Self.R]:
        try:
            return Effect[
                Chunk[Self.Item], PubSubError, Self.R
            ].pending_reason_with_storage[
                Self, _Pull[Self.T], _pull[Self.T, Self.R]
            ](
                construction, self.try_clone()
            )
        except error:
            return .construction_refused(construction, error^)

    def close(
        self, construction: EffectConstruction[PubSubError, Self.R]
    ) -> Effect[NoneType, PubSubError, Self.R]:
        try:
            return Effect[NoneType, PubSubError, Self.R]._leaf_with_storage[
                Self, _close[Self.T, Self.R]
            ](construction, self.try_clone())
        except error:
            return .construction_refused(construction, error^)


def _close[
    T: Movable & Deinitable, R: HasMemory
](reader: _Reader[T, R], mut environment: R) -> Outcome[NoneType, PubSubError]:
    def close(cursor: _Cursor[T]) -> Bool:
        cursor.close_now()
        return True

    _ = reader.cursor.with_value(close)
    return .success(None)


def _pull[
    T: Movable & Deinitable, R: HasMemory
](
    reader: _Reader[T, R], mut environment: R, context: RunContext
) raises MemoryError -> _Pull[T]:
    def next(cursor: _Cursor[T]) {reader} -> _Pull[T]:
        var state = cursor.state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            if state[].first:
                if not state[].prepared:
                    state[].first = False
                    if state[].initial_error:
                        return _Pull[T](
                            Outcome[
                                Chunk[PayloadView[T]],
                                FailureReason[PubSubError],
                            ].failure(
                                FailureReason[PubSubError].expected(
                                    state[].initial_error.take()
                                )
                            ),
                            None,
                        )
                    return _Pull[T](
                        Outcome[
                            Chunk[PayloadView[T]], FailureReason[PubSubError]
                        ].success(
                            Chunk[PayloadView[T]].one(state[].initial.take())
                        ),
                        None,
                    )
                try:
                    var initial = state[].snapshot.value.try_clone()
                    state[].first = False
                    return _Pull[T](
                        Outcome[
                            Chunk[PayloadView[T]], FailureReason[PubSubError]
                        ].success(Chunk[PayloadView[T]].one(initial^)),
                        None,
                    )
                except error:
                    return _Pull[T](
                        Outcome[
                            Chunk[PayloadView[T]], FailureReason[PubSubError]
                        ].failure(
                            FailureReason[PubSubError].expected(_memory(error))
                        ),
                        None,
                    )
        try:
            return _Pull[T](
                None, state[].snapshot.subscription.take(reader.listeners)
            )
        except error:
            return _Pull[T](
                Outcome[
                    Chunk[PayloadView[T]], FailureReason[PubSubError]
                ].failure(FailureReason[PubSubError].expected(error^)),
                None,
            )

    var result = reader.cursor.with_value(next)
    if result:
        return result.take()
    return _Pull[T](
        Outcome[Chunk[PayloadView[T]], FailureReason[PubSubError]].failure(
            FailureReason[PubSubError].defected(
                Defect.library(LibraryDefect.ResourceScopeEnded)
            )
        ),
        None,
    )


@fieldwise_init
struct _Admission[T: Movable & Deinitable, R: HasMemory](
    Movable, UnsafeAuditedCapture
):
    var state: Optional[Reservation[_State[Self.T]]]
    var listeners: Optional[PreparedMemory]
    var prepared: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()


def _cursor[
    T: Movable & Deinitable, R: HasMemory
](
    admitted: SharedSlot[_Admission[T, R]],
    var snapshot: SubscriptionSnapshot[T],
) -> _Cursor[T]:
    return _Cursor[T](
        admitted._unsafe_mut_pointer()[]
        .state.take()
        .initialize(_State[T](snapshot^, admitted.value().prepared))
        .share()
    )


def _reader[
    T: Movable & Deinitable, R: HasMemory
](
    admitted: SharedSlot[_Admission[T, R]],
    var cursor: ResourceValue[_Cursor[T]],
) -> _Reader[T, R]:
    return _Reader[T, R](
        cursor^, admitted._unsafe_mut_pointer()[].listeners.take()
    )


@fieldwise_init
struct _Factory[T: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var reference: SubscriptionRef[Self.T]
    var cleanup: PreparedCleanupConfig[PubSubError]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()


def _make[
    T: Movable & Deinitable, R: HasMemory
](
    factory: _Factory[T],
    var scope: SharedScope[PubSubError],
    construction: EffectConstruction[PubSubError, R],
) -> Effect[_Reader[T, R], PubSubError, R]:
    ref reference = factory.reference
    try:
        var admission = (
            construction.memory()
            .reserve[_Admission[T, R]]()
            .initialize(
                _Admission[T, R](
                    construction.memory().reserve[_State[T]](),
                    reference._listeners.try_clone(),
                    reference._stored,
                )
            )
            .share()
        )
        var registered = admission.try_clone()
        var release_capture = (
            construction.memory().reserve[NoneType]().initialize(None).share()
        )
        var subscription = reference.subscribe[R](construction)
        var acquire = subscription^.map_with_storage[
            SharedSlot[_Admission[T, R]], _Cursor[T], _cursor[T, R]
        ](construction, admission^)
        var resource = _acquire_effect_in_scope_shared_with_storage[
            NoneType, _Cursor[T], PubSubError, R, _Release[T], _release[T]
        ](
            construction,
            acquire^,
            release_capture,
            scope,
            factory.cleanup.try_clone(),
        )
        return resource^.map_with_storage[
            SharedSlot[_Admission[T, R]], _Reader[T, R], _reader[T, R]
        ](construction, registered^)
    except error:
        return .construction_refused(construction, error^)


def stream[
    T: Movable & Deinitable, R: HasMemory
](
    reference: SubscriptionRef[T],
    construction: EffectConstruction[PubSubError, R],
    cleanup: PreparedCleanupConfig[PubSubError],
) -> Stream[PayloadView[T], PubSubError, R]:
    try:
        var selected = reference._selected_construction[R](construction)
        var retained = _Factory[T](
            reference.try_clone(), reference._selected_cleanup(cleanup)
        )
        return Stream[PayloadView[T], PubSubError, R].from_effect_factory[
            _Reader[T, R], _Factory[T], _make[T, R]
        ](retained^, selected)
    except error:
        return .refused(error^, construction._on_memory)
