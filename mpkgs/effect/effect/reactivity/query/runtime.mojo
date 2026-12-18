"""Scoped query pulls compose existing Effect nodes; no R is retained in a reader."""
from .description import ReactiveQuery
from .errors import ReactiveQueryError
from .memory import memory_error
from .state import (
    QueryState,
    QueryStep,
    EvaluationReset,
    advance,
    settle,
    observe,
)
from .evaluation import CaptureEvaluation, start_evaluation
from .evaluator import QueryEvaluator
from ..async_result import AsyncResult
from ..invalidation import (
    InvalidationError,
    InvalidationBatch,
    InvalidationKeys,
)
from ...stream.cold import Stream, Chunk, EffectStreamReader
from ...core.computation import Effect, EffectConstruction, HasMemory, Exit
from ...core.outcome import Outcome, FailureReason, PrimaryOutcome, Defect
from ...core.defect import LibraryDefect
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...memory.storage import (
    SharedSlot,
    Reservation,
    PreparedMemory,
    MemoryError,
)
from ...memory.buffer import PreparedValues
from ...cache.prepared_outcome import PreparedOutcome
from ...cache.shared import SharedValue
from ...concurrent.pub_sub import (
    PreparedSubscription,
    PreparedSubscriptionTake,
    SubscriptionEvent,
    PubSubError,
)
from ...scope.owner import ResourceValue
from ...scope.shared import SharedScope
from ...scope.acquisition import _acquire_effect_in_scope_shared_with_storage
from ...scope.scoped import scoped_with_storage
from ...runtime.poll import PendingOperation, RunContext


def _invalidation(
    unused: NoneType, var error: InvalidationError
) -> ReactiveQueryError:
    return ReactiveQueryError.invalidation(error^)


def _closed[A: Movable & Deinitable]() -> Exit[A, ReactiveQueryError]:
    return .failure(
        FailureReason[ReactiveQueryError].defected(
            Defect.library(LibraryDefect.ResourceScopeEnded)
        )
    )


@fieldwise_init
struct _Cursor[A: Movable & Deinitable](Movable):
    var subscription: PreparedSubscription[InvalidationBatch]
    var state: SharedSlot[QueryState[Self.A]]

    def close_now(self):
        # This cursor is pinned by ResourceValue or exclusively owned by release.
        # PubSub close changes its own guarded hub; subscription owner fields stay.
        var pointer = Pointer[
            PreparedSubscription[InvalidationBatch], MutUnsafeUntrackedOrigin
        ](unsafe_from_address=Int(Pointer(to=self.subscription)))
        _ = pointer[].close_now()


@fieldwise_init
struct _Release[Value: Movable & Deinitable](PendingOperation):
    comptime A = NoneType
    comptime E = FailureReason[ReactiveQueryError]
    var cursor: Optional[_Cursor[Self.Value]]

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[NoneType, Self.E]]:
        if not self.cursor:
            return None
        self.cursor.value().close_now()
        self.cursor = None
        return Outcome[NoneType, Self.E].success(None)

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))

    def settle_driver_loss(mut self) -> Self.E:
        if self.cursor:
            self.cursor.value().close_now()
            self.cursor = None
        return self.driver_lost()


def _release[
    A: Movable & Deinitable
](
    unused: NoneType,
    var cursor: _Cursor[A],
    primary: PrimaryOutcome[ReactiveQueryError],
) raises FailureReason[ReactiveQueryError] -> _Release[A]:
    return _Release[A](cursor^)


@fieldwise_init
struct _Acquire[A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory](
    Movable
):
    var query: ReactiveQuery[Self.A, Self.E, Self.R]
    var construction: EffectConstruction[ReactiveQueryError, Self.R]


@fieldwise_init
struct _AdmittedCursor[A: Movable & Deinitable, R: HasMemory](Movable):
    var state: Optional[Reservation[QueryState[Self.A]]]
    var construction: EffectConstruction[ReactiveQueryError, Self.R]


def _cursor[
    A: Movable & Deinitable, R: HasMemory
](
    admitted: SharedSlot[_AdmittedCursor[A, R]],
    var subscription: PreparedSubscription[InvalidationBatch],
    mut environment: R,
) -> Effect[_Cursor[A], ReactiveQueryError, R]:
    var pointer = admitted._unsafe_mut_pointer()
    var owner = pointer[].state.take().initialize(QueryState[A]()).share()
    # The reserved row and subscription are now transferred to one cursor owner.
    return Effect[
        _Cursor[A], ReactiveQueryError, R
    ].from_result_once_with_storage(
        admitted.value().construction,
        .success(_Cursor[A](subscription^, owner^)),
    )


def _acquire[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](
    capture: _Acquire[A, E, R], var ready: NoneType, mut environment: R
) -> Effect[_Cursor[A], ReactiveQueryError, R]:
    try:
        var row = capture.query.operations.value().states.reserve[
            QueryState[A]
        ]()
        var control = (
            capture.construction.memory()
            .reserve[_AdmittedCursor[A, R]]()
            .initialize(
                _AdmittedCursor[A, R](row^, capture.construction.try_clone())
            )
            .share()
        )
        var subscribe = capture.query.registry.subscribe[R]()
        var mapped = subscribe^.map_error_with_storage[
            NoneType, ReactiveQueryError, _invalidation
        ](capture.construction, None)
        return mapped^.flat_map_with_storage[
            SharedSlot[_AdmittedCursor[A, R]], _Cursor[A], _cursor[A, R]
        ](capture.construction, control^)
    except error:
        return .refused(error^, capture.construction._on_memory)


@fieldwise_init
struct QueryReader[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](EffectStreamReader, UnsafeAuditedCapture):
    comptime Item = AsyncResult[Self.A, Self.E]
    comptime Error = ReactiveQueryError
    comptime Environment = Self.R
    var query: ReactiveQuery[Self.A, Self.E, Self.R]
    var cursor: ResourceValue[_Cursor[Self.A]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[ReactiveQuery[Self.A, Self.E, Self.R]]()
        require_owned_capture[_Cursor[Self.A]]()

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.query.try_clone(), self.cursor.try_clone())

    def read(
        self, construction: EffectConstruction[ReactiveQueryError, Self.R]
    ) -> Effect[Chunk[Self.Item], ReactiveQueryError, Self.R]:
        try:
            var selected = self.query.operations.value().construction[Self.R]()
            var retained = self.try_clone()
            var execution = self.query.operations.value().execution.try_clone()
            return scoped_with_storage[
                Self,
                Chunk[Self.Item],
                ReactiveQueryError,
                Self.R,
                _scoped_read[Self.A, Self.E, Self.R],
            ](selected, retained^, 0, execution^)
        except error:
            return .refused(error^, construction._on_memory)

    def close(
        self, construction: EffectConstruction[ReactiveQueryError, Self.R]
    ) -> Effect[NoneType, ReactiveQueryError, Self.R]:
        try:
            return Effect[
                NoneType, ReactiveQueryError, Self.R
            ]._leaf_with_storage[Self, _close[Self.A, Self.E, Self.R]](
                construction, self.try_clone()
            )
        except error:
            return .refused(error^, construction._on_memory)


def _close[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](reader: QueryReader[A, E, R], mut environment: R) -> Outcome[
    NoneType, ReactiveQueryError
]:
    def close(cursor: _Cursor[A]) -> Bool:
        cursor.close_now()
        return True

    _ = reader.cursor.with_value(close)
    return .success(None)


@fieldwise_init
struct _ReaderQuery[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](Movable):
    var query: Optional[ReactiveQuery[Self.A, Self.E, Self.R]]


def _reader[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](
    capture: SharedSlot[_ReaderQuery[A, E, R]],
    var cursor: ResourceValue[_Cursor[A]],
) -> QueryReader[A, E, R]:
    return QueryReader[A, E, R](
        capture._unsafe_mut_pointer()[].query.take(), cursor^
    )


def _make[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](
    query: ReactiveQuery[A, E, R],
    var scope: SharedScope[ReactiveQueryError],
    construction: EffectConstruction[ReactiveQueryError, R],
) -> Effect[QueryReader[A, E, R], ReactiveQueryError, R]:
    try:
        var acquired_capture = _Acquire[A, E, R](
            query.try_clone(), construction.try_clone()
        )
        var reader_query = (
            construction.memory()
            .reserve[_ReaderQuery[A, E, R]]()
            .initialize(_ReaderQuery[A, E, R](query.try_clone()))
            .share()
        )
        var seed = Effect[
            NoneType, ReactiveQueryError, R
        ].from_result_once_with_storage(construction, .success(None))
        var acquire = seed^.flat_map_with_storage[
            _Acquire[A, E, R], _Cursor[A], _acquire[A, E, R]
        ](construction, acquired_capture^)
        var release = (
            construction.memory().reserve[NoneType]().initialize(None).share()
        )
        var resource = _acquire_effect_in_scope_shared_with_storage[
            NoneType,
            _Cursor[A],
            ReactiveQueryError,
            R,
            _Release[A],
            _release[A],
        ](
            construction,
            acquire^,
            release,
            scope,
            query.operations.value().cleanup.try_clone(),
        )
        return resource^.map_with_storage[
            SharedSlot[_ReaderQuery[A, E, R]],
            QueryReader[A, E, R],
            _reader[A, E, R],
        ](construction, reader_query^)
    except error:
        return .refused(error^, construction._on_memory)


def query_stream[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](query: ReactiveQuery[A, E, R]) -> Stream[
    AsyncResult[A, E], ReactiveQueryError, R
]:
    try:
        var construction = query.operations.value().construction[R]()
        return Stream[
            AsyncResult[A, E], ReactiveQueryError, R
        ].from_effect_factory[
            QueryReader[A, E, R], ReactiveQuery[A, E, R], _make[A, E, R]
        ](
            query.try_clone(), construction
        )
    except error:
        return Stream[AsyncResult[A, E], ReactiveQueryError, R].refused(
            error^, memory_error
        )


@fieldwise_init
struct _Read[A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory](
    Movable
):
    var reader: QueryReader[Self.A, Self.E, Self.R]
    var construction: EffectConstruction[ReactiveQueryError, Self.R]


def _scoped_read[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](
    reader: QueryReader[A, E, R],
    scope: SharedScope[ReactiveQueryError],
    mut environment: R,
) raises FailureReason[ReactiveQueryError] -> Effect[
    Chunk[AsyncResult[A, E]], ReactiveQueryError, R
]:
    try:
        return _loop[A, E, R](
            reader, reader.query.operations.value().construction[R]()
        )
    except error:
        return .refused(error^, memory_error)


def _advance[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](capture: _Read[A, E, R], mut environment: R) -> Exit[
    QueryStep[A, E], ReactiveQueryError
]:
    def step(cursor: _Cursor[A]) -> Exit[QueryStep[A, E], ReactiveQueryError]:
        try:
            return .success(advance[A, E](cursor.state))
        except error:
            return .failure(FailureReason[ReactiveQueryError].expected(error^))

    var result = capture.reader.cursor.with_value(step)
    if result:
        return result.take()
    return _closed[QueryStep[A, E]]()


def _loop[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](
    reader: QueryReader[A, E, R],
    construction: EffectConstruction[ReactiveQueryError, R],
) -> Effect[Chunk[AsyncResult[A, E]], ReactiveQueryError, R]:
    try:
        var held = _Read[A, E, R](reader.try_clone(), construction.try_clone())
        var selected = construction.memory().try_clone()
        var pulse = Effect[QueryStep[A, E], ReactiveQueryError, R].leaf_reason[
            _Read[A, E, R], _advance[A, E, R], memory_error
        ](held^, selected)
        return pulse^.flat_map_with_storage[
            _Read[A, E, R], Chunk[AsyncResult[A, E]], _next[A, E, R]
        ](
            construction,
            _Read[A, E, R](reader.try_clone(), construction.try_clone()),
        )
    except error:
        return .refused(error^, construction._on_memory)


@fieldwise_init
struct _Evaluation[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](Movable):
    var read: _Read[Self.A, Self.E, Self.R]
    var reset: EvaluationReset[Self.A]
    var publication: Optional[PreparedOutcome[Self.A, Self.E]]
    var before: Optional[UInt64]
    var outcome: Optional[Exit[Self.A, Self.E]]
    var after_keys: Optional[InvalidationKeys]


def _next[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](
    capture: _Read[A, E, R], var step: QueryStep[A, E], mut environment: R
) -> Effect[Chunk[AsyncResult[A, E]], ReactiveQueryError, R]:
    var arm = step^.take_arm()
    if arm.isa[AsyncResult[A, E]]():
        return Effect[
            Chunk[AsyncResult[A, E]], ReactiveQueryError, R
        ].from_result_once_with_storage(
            capture.construction,
            .success(
                Chunk[AsyncResult[A, E]].one(arm^.unwrap[AsyncResult[A, E]]())
            ),
        )
    if arm.isa[EvaluationReset[A]]():
        var reset = arm^.unwrap[EvaluationReset[A]]()
        try:
            var publication = (
                capture.reader.query.operations.value().outcomes.reserve()
            )
            var before = capture.reader.query.dependencies.try_clone()
            var after = capture.reader.query.dependencies.try_clone()
            var control = (
                capture.construction.memory()
                .reserve[_Evaluation[A, E, R]]()
                .initialize(
                    _Evaluation[A, E, R](
                        _Read[A, E, R](
                            capture.reader.try_clone(),
                            capture.construction.try_clone(),
                        ),
                        reset^,
                        publication^,
                        None,
                        None,
                        after^,
                    )
                )
                .share()
            )
            var snapshot = capture.reader.query.registry.revision_of[R](before^)
            var mapped = snapshot^.map_error_with_storage[
                NoneType, ReactiveQueryError, _invalidation
            ](capture.construction, None)
            var finish = control.try_clone()
            var body = mapped^.flat_map_with_storage[
                SharedSlot[_Evaluation[A, E, R]],
                Chunk[AsyncResult[A, E]],
                _before[A, E, R],
            ](capture.construction, control^)
            return body^.fold_exit_with_storage[
                SharedSlot[_Evaluation[A, E, R]],
                Chunk[AsyncResult[A, E]],
                ReactiveQueryError,
                _finish_evaluation[A, E, R],
            ](capture.construction, finish^)
        except error:
            return .refused(error^, capture.construction._on_memory)
    return _wait[A, E, R](capture)


def _finish_evaluation[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](
    owner: SharedSlot[_Evaluation[A, E, R]],
    var exit: Exit[Chunk[AsyncResult[A, E]], ReactiveQueryError],
) -> Exit[Chunk[AsyncResult[A, E]], ReactiveQueryError]:
    owner.value().reset.reset_now()
    return exit^


def _published[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](owner: SharedSlot[_Evaluation[A, E, R]], var outcome: Exit[A, E]) -> NoneType:
    var pointer = owner._unsafe_mut_pointer()
    pointer[].outcome = outcome^
    return None


def _before[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](
    owner: SharedSlot[_Evaluation[A, E, R]],
    var before: Optional[UInt64],
    mut environment: R,
) -> Effect[Chunk[AsyncResult[A, E]], ReactiveQueryError, R]:
    var pointer = owner._unsafe_mut_pointer()
    pointer[].before = before
    ref construction = owner.value().read.construction
    try:
        # Retain both continuation captures before invoking the evaluator.
        var next = owner.try_clone()
        var publication = owner.try_clone()
        var evaluator = owner.value().read.reader.query.evaluate.try_clone()
        var evaluation = Effect[
            Exit[A, E], ReactiveQueryError, R
        ].unsafe_pending_reason_with_storage[
            QueryEvaluator[A, E, R],
            CaptureEvaluation[A, E, R],
            start_evaluation[A, E, R],
        ](
            construction, evaluator^
        )
        var mapped = evaluation^.map_with_storage[
            SharedSlot[_Evaluation[A, E, R]], NoneType, _published[A, E, R]
        ](construction, publication^)
        return mapped^.flat_map_with_storage[
            SharedSlot[_Evaluation[A, E, R]],
            Chunk[AsyncResult[A, E]],
            _after_evaluation[A, E, R],
        ](construction, next^)
    except error:
        return .refused(error^, construction._on_memory)


def _after_evaluation[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](
    owner: SharedSlot[_Evaluation[A, E, R]],
    var ready: NoneType,
    mut environment: R,
) -> Effect[Chunk[AsyncResult[A, E]], ReactiveQueryError, R]:
    ref construction = owner.value().read.construction
    try:
        var keys = owner._unsafe_mut_pointer()[].after_keys.take()
        var snapshot = owner.value().read.reader.query.registry.revision_of[R](
            keys^
        )
        var mapped = snapshot^.map_error_with_storage[
            NoneType, ReactiveQueryError, _invalidation
        ](construction, None)
        return mapped^.flat_map_with_storage[
            SharedSlot[_Evaluation[A, E, R]],
            Chunk[AsyncResult[A, E]],
            _settled[A, E, R],
        ](construction, owner.try_clone())
    except error:
        return .refused(error^, construction._on_memory)


def _settled[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](
    owner: SharedSlot[_Evaluation[A, E, R]],
    var after: Optional[UInt64],
    mut environment: R,
) -> Effect[Chunk[AsyncResult[A, E]], ReactiveQueryError, R]:
    ref construction = owner.value().read.construction
    var pointer = owner._unsafe_mut_pointer()
    var outcome: Optional[Exit[SharedValue[A], SharedValue[E]]] = (
        pointer[].publication.take().publish(pointer[].outcome.take())
    )

    def publish(
        cursor: _Cursor[A],
    ) {mut outcome, owner, after} -> Exit[
        Chunk[AsyncResult[A, E]], ReactiveQueryError
    ]:
        try:
            var item = settle[A, E](
                cursor.state,
                owner.value().reset.generation,
                owner.value().before,
                after,
                outcome.take(),
                owner.value().read.construction.memory(),
            )
            if item:
                return .success(Chunk[AsyncResult[A, E]].one(item.take()))
            return .success(
                Chunk[AsyncResult[A, E]].values(
                    PreparedValues[AsyncResult[A, E]].empty()
                )
            )
        except error:
            return .failure(FailureReason[ReactiveQueryError].expected(error^))

    var result = owner.value().read.reader.cursor.with_value(publish)
    if result:
        return Effect[
            Chunk[AsyncResult[A, E]], ReactiveQueryError, R
        ].from_exit_once_with_storage(construction, result.take())
    return Effect[
        Chunk[AsyncResult[A, E]], ReactiveQueryError, R
    ].from_exit_once_with_storage(
        construction, _closed[Chunk[AsyncResult[A, E]]]()
    )


@fieldwise_init
struct _Take(PendingOperation):
    comptime A = SubscriptionEvent[InvalidationBatch]
    comptime E = FailureReason[ReactiveQueryError]
    var operation: Optional[PreparedSubscriptionTake[InvalidationBatch]]
    var failure: Optional[Self.E]

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        if self.failure:
            return Outcome[Self.A, Self.E].failure(self.failure.take())
        if not self.operation:
            return None
        var outcome = self.operation.value().poll(context)
        if not outcome:
            return None
        try:
            return Outcome[Self.A, Self.E].success(outcome.take().take())
        except error:
            if error.code == PubSubError.interrupted:
                return Outcome[Self.A, Self.E].failure(self.cancelled())
            return Outcome[Self.A, Self.E].failure(
                Self.E.expected(
                    ReactiveQueryError.invalidation(
                        InvalidationError.from_delivery(error^)
                    )
                )
            )

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))

    def request_interrupt(mut self):
        if self.operation:
            self.operation.value().request_interrupt()


def _take[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](
    capture: _Read[A, E, R], mut environment: R, context: RunContext
) raises MemoryError -> _Take:
    def admitted(
        cursor: _Cursor[A],
    ) {capture} -> Outcome[
        PreparedSubscriptionTake[InvalidationBatch], PubSubError
    ]:
        try:
            return .success(
                cursor.subscription.take(capture.construction.memory())
            )
        except error:
            return .failure(error^)

    var observed = capture.reader.cursor.with_value(admitted)
    if not observed:
        return _Take(
            None,
            FailureReason[ReactiveQueryError].defected(
                Defect.library(LibraryDefect.ResourceScopeEnded)
            ),
        )
    try:
        return _Take(observed.take().take(), None)
    except error:
        return _Take(
            None,
            FailureReason[ReactiveQueryError].expected(
                ReactiveQueryError.invalidation(
                    InvalidationError.from_delivery(error^)
                )
            ),
        )


def _observed[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](
    capture: _Read[A, E, R],
    var event: SubscriptionEvent[InvalidationBatch],
    mut environment: R,
) -> Effect[Chunk[AsyncResult[A, E]], ReactiveQueryError, R]:
    var held: Optional[SubscriptionEvent[InvalidationBatch]] = event^

    def accept(
        cursor: _Cursor[A],
    ) {capture, mut held} -> Exit[NoneType, ReactiveQueryError]:
        try:
            observe(
                capture.reader.query.dependencies, cursor.state, held.take()
            )
            return .success(None)
        except error:
            return .failure(FailureReason[ReactiveQueryError].expected(error^))

    var accepted = capture.reader.cursor.with_value(accept)
    if not accepted:
        return Effect[
            Chunk[AsyncResult[A, E]], ReactiveQueryError, R
        ].from_exit_once_with_storage(
            capture.construction, _closed[Chunk[AsyncResult[A, E]]]()
        )
    try:
        _ = accepted.take().take()
    except reason:
        return Effect[
            Chunk[AsyncResult[A, E]], ReactiveQueryError, R
        ].from_exit_once_with_storage(capture.construction, .failure(reason^))
    return _loop[A, E, R](capture.reader, capture.construction)


def _wait[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](capture: _Read[A, E, R]) -> Effect[
    Chunk[AsyncResult[A, E]], ReactiveQueryError, R
]:
    try:
        var next = _Read[A, E, R](
            capture.reader.try_clone(), capture.construction.try_clone()
        )
        var take = Effect[
            SubscriptionEvent[InvalidationBatch], ReactiveQueryError, R
        ].pending_reason_with_storage[_Read[A, E, R], _Take, _take[A, E, R]](
            capture.construction,
            _Read[A, E, R](
                capture.reader.try_clone(), capture.construction.try_clone()
            ),
        )
        return take^.flat_map_with_storage[
            _Read[A, E, R], Chunk[AsyncResult[A, E]], _observed[A, E, R]
        ](capture.construction, next^)
    except error:
        return .refused(error^, capture.construction._on_memory)
