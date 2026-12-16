"""R selects an owning asynchronous store operation and its exact backend error."""
from .types import StoreRequest, StoreResponse, CompareExchangeRequest
from ..core.capture import require_owned_capture, UnsafeAuditedCapture
from ..core.computation import Effect, EffectConstruction, HasMemory
from ..core.defect import LibraryDefect
from ..memory.storage import SharedSlot
from std.atomic import Atomic
from ..core.outcome import Outcome, FailureReason, Refusal, Defect
from ..memory.storage import PreparedMemory, MemoryError
from ..runtime.poll import PendingOperation, RunContext
from std.builtin.rebind import rebind_var


trait KeyValueStore(Movable):
    comptime Error: Movable & Deinitable
    comptime Operation: PendingOperation

    def start(
        self, var request: StoreRequest
    ) raises MemoryError -> Self.Operation:
        """Retain every provider/input owner; business I/O belongs to poll."""
        ...


trait ConditionalKeyValueStore(KeyValueStore):
    def start_compare_exchange(
        self, var request: CompareExchangeRequest
    ) raises MemoryError -> Self.Operation:
        ...


trait DurableKeyValueStore(KeyValueStore):
    """External provider warrants acknowledged writes/removals survive recovery.

    Volatile memory providers do not implement this capability.
    """

    pass


trait HasKeyValueStore(Movable):
    comptime Store: KeyValueStore

    def key_value_store(ref self) -> ref[self] Self.Store:
        ...


trait HasDurableKeyValueStore(Movable):
    comptime DurableStore: DurableKeyValueStore

    def durable_key_value_store(ref self) -> ref[self] Self.DurableStore:
        ...


@fieldwise_init
struct _StoreCall[S: KeyValueStore](PendingOperation, UnsafeAuditedCapture):
    comptime A = StoreResponse[Self.S.Error]
    comptime E = FailureReason[Self.S.Error]
    var operation: Optional[Self.S.Operation]
    var initial: Optional[Self.E]

    @staticmethod
    @inline(.always)
    def audit_capture():
        comptime assert (
            Self.S.Operation.A == StoreResponse[Self.S.Error]
        ), "provider response must match"
        comptime assert (
            Self.S.Operation.E == FailureReason[Self.S.Error]
        ), "provider error must match"
        require_owned_capture[Self.S.Operation]()
        require_owned_capture[Self.S.Error]()

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))

    def request_interrupt(mut self):
        if case .some(ref operation) = self.operation:
            operation.request_interrupt()

    def settle_driver_loss(mut self) -> Self.E:
        comptime assert (
            Self.S.Operation.A == StoreResponse[Self.S.Error]
        ), "provider response must match"
        comptime assert (
            Self.S.Operation.E == FailureReason[Self.S.Error]
        ), "provider error must match"
        if case .some(ref operation) = self.operation:
            return rebind_var[Self.E](operation.settle_driver_loss())
        return self.driver_lost()

    def settle_driver_loss_outcome(mut self) -> Outcome[Self.A, Self.E]:
        if self.initial:
            return .failure(self.initial.take())
        if case .some(ref operation) = self.operation:
            return rebind_var[Outcome[Self.A, Self.E]](
                operation.settle_driver_loss_outcome()
            )
        return .failure(self.driver_lost())

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        comptime assert (
            Self.S.Operation.A == StoreResponse[Self.S.Error]
        ), "provider response must match"
        comptime assert (
            Self.S.Operation.E == FailureReason[Self.S.Error]
        ), "provider error must match"
        if self.initial:
            return Outcome[Self.A, Self.E].failure(self.initial.take())
        if case .some(ref operation) = self.operation:
            return rebind_var[Optional[Outcome[Self.A, Self.E]]](
                operation.poll(context)
            )
        return None


def _start_store[
    C: Movable & Deinitable,
    R: HasMemory & HasKeyValueStore,
    request: def(C, mut R) thin -> Outcome[StoreRequest, R.Store.Error],
](capture: C, mut env: R,) -> _StoreCall[R.Store]:
    var made = request(capture, env)
    var input: StoreRequest
    try:
        input = made^.take()
    except error:
        return _StoreCall[R.Store](
            None, FailureReason[R.Store.Error].expected(error^)
        )
    try:
        return _StoreCall[R.Store](env.key_value_store().start(input^), None)
    except error:
        return _StoreCall[R.Store](
            None,
            FailureReason[R.Store.Error].refused(Refusal.from_memory(error)),
        )


def store_call[
    C: Movable & Deinitable,
    R: HasMemory & HasKeyValueStore,
    request: def(C, mut R) thin -> Outcome[StoreRequest, R.Store.Error],
    on_memory: def(MemoryError) thin -> R.Store.Error,
](
    var capture: C,
    mut construction: PreparedMemory,
) -> Effect[
    StoreResponse[R.Store.Error], R.Store.Error, R
]:
    """A cold reusable request factory; operations own all state across suspension.
    """
    comptime assert (
        R.Store.Operation.A == StoreResponse[R.Store.Error]
    ), "store operation response must match"
    comptime assert (
        R.Store.Operation.E == FailureReason[R.Store.Error]
    ), "store operation error must match backend"
    require_owned_capture[R.Store.Operation]()
    return Effect[
        StoreResponse[R.Store.Error], R.Store.Error, R
    ].pending_reason[
        C, _StoreCall[R.Store], _start_store[C, R, request], on_memory
    ](
        capture^, construction
    )


struct _OwnedRequest[Q: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var claimed: Atomic[Int]
    var request: Optional[Self.Q]
    var repeatable: Bool

    def __init__(out self, var request: Self.Q, repeatable: Bool = False):
        self.claimed = Atomic(0)
        self.request = request^
        self.repeatable = repeatable

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Q]()


def _own_store_request(
    var request: StoreRequest,
) -> _OwnedRequest[StoreRequest]:
    var repeatable = (
        request.command == StoreRequest.Get
        or request.command == StoreRequest.Remove
        or request.command == StoreRequest.CleanupExpired
    )
    return _OwnedRequest[StoreRequest](request^, repeatable)


def _request_for_run(
    owner: SharedSlot[_OwnedRequest[StoreRequest]],
) raises MemoryError -> Optional[StoreRequest]:
    # Repeatable recipes retain immutable inputs. Concurrent evaluations clone
    # their own request owners; no reader moves or writes the shared descriptor.
    if owner.value().repeatable:
        if not owner.value().request:
            return None
        ref request = owner.value().request.value()
        if request.command == StoreRequest.Get and request.key:
            return StoreRequest.get(
                request.key.value().try_clone(), request.now
            )
        if request.command == StoreRequest.Remove and request.key:
            return StoreRequest.remove(request.key.value().try_clone())
        if request.command == StoreRequest.CleanupExpired:
            return StoreRequest.cleanup_expired(request.now)
        return None
    var state = owner._unsafe_mut_pointer()
    var expected = 0
    if not state[].claimed.compare_exchange(expected, 1) or not state[].request:
        return None
    return state[].request.take()


def _start_owned_store[
    R: HasMemory & HasKeyValueStore
](
    capture: SharedSlot[_OwnedRequest[StoreRequest]],
    mut env: R,
    context: RunContext,
) raises MemoryError -> _StoreCall[R.Store]:
    comptime Reason = FailureReason[R.Store.Error]
    if context.interrupted():
        return _StoreCall[R.Store](None, Reason.interrupted())
    try:
        var request = _request_for_run(capture)
        if not request:
            return _StoreCall[R.Store](
                None,
                Reason.defected(
                    Defect.library(LibraryDefect.SyncCallbackConsumed)
                ),
            )
        return _StoreCall[R.Store](
            env.key_value_store().start(request.take()), None
        )
    except error:
        return _StoreCall[R.Store](
            None, Reason.refused(Refusal.from_memory(error))
        )


def _start_owned_conditional[
    R: HasMemory & HasKeyValueStore
](
    capture: SharedSlot[_OwnedRequest[CompareExchangeRequest]],
    mut env: R,
    context: RunContext,
) raises MemoryError -> _StoreCall[R.Store]:
    comptime assert conforms_to(
        R.Store, ConditionalKeyValueStore
    ), "conditional writes require the conditional provider capability"
    comptime Reason = FailureReason[R.Store.Error]
    if context.interrupted():
        return _StoreCall[R.Store](None, Reason.interrupted())
    var state = capture._unsafe_mut_pointer()
    var expected = 0
    if not state[].claimed.compare_exchange(expected, 1) or not state[].request:
        return _StoreCall[R.Store](
            None,
            Reason.defected(Defect.library(LibraryDefect.SyncCallbackConsumed)),
        )
    var request = state[].request.take()
    try:
        return _StoreCall[R.Store](
            env.key_value_store().start_compare_exchange(request^), None
        )
    except error:
        return _StoreCall[R.Store](
            None, Reason.refused(Refusal.from_memory(error))
        )


def store_request_with_capture[
    C: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & HasKeyValueStore,
    map: def(C, var R.Store.Error) thin -> E,
](
    construction: EffectConstruction[E, R],
    var request: StoreRequest,
    var capture: C,
) -> Effect[StoreResponse[R.Store.Error], E, R]:
    require_owned_capture[C]()
    try:
        var owner = (
            construction.memory()
            .reserve[_OwnedRequest[StoreRequest]]()
            .initialize(_own_store_request(request^))
            .share()
        )
        var raw = Effect[
            StoreResponse[R.Store.Error], R.Store.Error, R
        ].pending_reason_unclassified[
            SharedSlot[_OwnedRequest[StoreRequest]],
            _StoreCall[R.Store],
            _start_owned_store[R],
        ](
            owner^, construction.memory()
        )
        return raw^.map_error_with_storage[C, E, map](construction, capture^)
    except error:
        return .construction_refused(construction, error^)


def store_compare_exchange_with_capture[
    C: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & HasKeyValueStore,
    map: def(C, var R.Store.Error) thin -> E,
](
    construction: EffectConstruction[E, R],
    var request: CompareExchangeRequest,
    var capture: C,
) -> Effect[StoreResponse[R.Store.Error], E, R]:
    comptime assert conforms_to(
        R.Store, ConditionalKeyValueStore
    ), "conditional writes require the conditional provider capability"
    require_owned_capture[C]()
    try:
        var owner = (
            construction.memory()
            .reserve[_OwnedRequest[CompareExchangeRequest]]()
            .initialize(_OwnedRequest[CompareExchangeRequest](request^))
            .share()
        )
        var raw = Effect[
            StoreResponse[R.Store.Error], R.Store.Error, R
        ].pending_reason_unclassified[
            SharedSlot[_OwnedRequest[CompareExchangeRequest]],
            _StoreCall[R.Store],
            _start_owned_conditional[R],
        ](
            owner^, construction.memory()
        )
        return raw^.map_error_with_storage[C, E, map](construction, capture^)
    except error:
        return .construction_refused(construction, error^)


def _map_store_error[
    B: Movable & Deinitable, E: Movable & Deinitable, map: def(var B) thin -> E
](unit: NoneType, var error: B) -> E:
    return map(error^)


def store_request_with_storage[
    E: Movable & Deinitable,
    R: HasMemory & HasKeyValueStore,
    map: def(var R.Store.Error) thin -> E,
](construction: EffectConstruction[E, R], var request: StoreRequest) -> Effect[
    StoreResponse[R.Store.Error], E, R
]:
    return store_request_with_capture[
        NoneType, E, R, _map_store_error[R.Store.Error, E, map]
    ](construction, request^, None)


def store_compare_exchange_with_storage[
    E: Movable & Deinitable,
    R: HasMemory & HasKeyValueStore,
    map: def(var R.Store.Error) thin -> E,
](
    construction: EffectConstruction[E, R], var request: CompareExchangeRequest
) -> Effect[StoreResponse[R.Store.Error], E, R]:
    return store_compare_exchange_with_capture[
        NoneType, E, R, _map_store_error[R.Store.Error, E, map]
    ](construction, request^, None)


def store_request_unclassified[
    C: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & HasKeyValueStore,
    map: def(C, var R.Store.Error) thin -> E,
](
    storage: PreparedMemory,
    var request: StoreRequest,
    var capture: C,
) -> Effect[StoreResponse[R.Store.Error], E, R]:
    """Internal composition keeps physical admission outside backend errors."""
    require_owned_capture[C]()
    try:
        var owner = (
            storage.reserve[_OwnedRequest[StoreRequest]]()
            .initialize(_own_store_request(request^))
            .share()
        )
        var raw = Effect[
            StoreResponse[R.Store.Error], R.Store.Error, R
        ].pending_reason_unclassified[
            SharedSlot[_OwnedRequest[StoreRequest]],
            _StoreCall[R.Store],
            _start_owned_store[R],
        ](
            owner^, storage
        )
        var selected = storage.try_clone()
        return raw^.map_error_with_unclassified[C, E, map](capture^, selected)
    except error:
        return .refused(error^, None)
