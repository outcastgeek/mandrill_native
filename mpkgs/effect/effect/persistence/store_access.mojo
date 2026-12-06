"""Static selection of the same provider in caller R; operations own suspension."""
from .store import (
    KeyValueStore,
    ConditionalKeyValueStore,
    HasKeyValueStore,
    HasDurableKeyValueStore,
    _StoreCall,
    _OwnedRequest,
    _own_store_request,
    _request_for_run,
)
from .types import StoreRequest, StoreResponse, CompareExchangeRequest
from ..core.computation import Effect, EffectConstruction, HasMemory
from ..core.capture import require_owned_capture
from ..core.outcome import FailureReason, Refusal, Defect
from ..core.defect import LibraryDefect
from ..memory.storage import MemoryError, SharedSlot
from ..runtime.poll import RunContext
from std.builtin.rebind import rebind


trait StoreAccess:
    comptime Environment: HasMemory
    comptime Store: KeyValueStore

    @staticmethod
    def start(
        environment: Self.Environment, var request: StoreRequest
    ) raises MemoryError -> Self.Store.Operation:
        ...


trait ConditionalStoreAccess(StoreAccess):
    @staticmethod
    def start_compare_exchange(
        environment: Self.Environment, var request: CompareExchangeRequest
    ) raises MemoryError -> Self.Store.Operation:
        ...


@fieldwise_init
struct OrdinaryStoreAccess[R: HasMemory & HasKeyValueStore](
    ConditionalStoreAccess where conforms_to(R.Store, ConditionalKeyValueStore),
    StoreAccess,
):
    comptime Environment = Self.R
    comptime Store = Self.R.Store

    @staticmethod
    def start(
        environment: Self.R, var request: StoreRequest
    ) raises MemoryError -> Self.Store.Operation:
        return environment.key_value_store().start(request^)

    @staticmethod
    def start_compare_exchange(
        environment: Self.R, var request: CompareExchangeRequest
    ) raises MemoryError -> Self.Store.Operation where conforms_to(
        Self.Store, ConditionalKeyValueStore
    ):
        return environment.key_value_store().start_compare_exchange(request^)


@fieldwise_init
struct DurableStoreAccess[R: HasMemory & HasDurableKeyValueStore](
    ConditionalStoreAccess where conforms_to(
        R.DurableStore, ConditionalKeyValueStore
    ),
    StoreAccess,
):
    comptime Environment = Self.R
    comptime Store = Self.R.DurableStore

    @staticmethod
    def start(
        environment: Self.R, var request: StoreRequest
    ) raises MemoryError -> Self.Store.Operation:
        return environment.durable_key_value_store().start(request^)

    @staticmethod
    def start_compare_exchange(
        environment: Self.R, var request: CompareExchangeRequest
    ) raises MemoryError -> Self.Store.Operation where conforms_to(
        Self.Store, ConditionalKeyValueStore
    ):
        return environment.durable_key_value_store().start_compare_exchange(
            request^
        )


def _start[
    Access: StoreAccess, R: HasMemory
](
    owner: SharedSlot[_OwnedRequest[StoreRequest]],
    mut environment: R,
    context: RunContext,
) raises MemoryError -> _StoreCall[Access.Store]:
    comptime assert (
        Access.Environment == R
    ), "store access must use the original caller environment"
    comptime Reason = FailureReason[Access.Store.Error]
    if context.interrupted():
        return _StoreCall[Access.Store](None, Reason.interrupted())
    var request: Optional[StoreRequest]
    try:
        request = _request_for_run(owner)
    except error:
        return _StoreCall[Access.Store](
            None, Reason.refused(Refusal.from_memory(error))
        )
    if not request:
        return _StoreCall[Access.Store](
            None,
            Reason.defected(Defect.library(LibraryDefect.SyncCallbackConsumed)),
        )
    try:
        return _StoreCall[Access.Store](
            Access.start(
                rebind[Access.Environment](environment), request.take()
            ),
            None,
        )
    except error:
        return _StoreCall[Access.Store](
            None, Reason.refused(Refusal.from_memory(error))
        )


def _start_conditional[
    Access: ConditionalStoreAccess, R: HasMemory
](
    owner: SharedSlot[_OwnedRequest[CompareExchangeRequest]],
    mut environment: R,
    context: RunContext,
) raises MemoryError -> _StoreCall[Access.Store]:
    comptime assert (
        Access.Environment == R
    ), "store access must use the original caller environment"
    comptime assert conforms_to(
        Access.Store, ConditionalKeyValueStore
    ), "conditional writes require the conditional provider capability"
    comptime Reason = FailureReason[Access.Store.Error]
    if context.interrupted():
        return _StoreCall[Access.Store](None, Reason.interrupted())
    var state = owner._unsafe_mut_pointer()
    var expected = 0
    if not state[].claimed.compare_exchange(expected, 1) or not state[].request:
        return _StoreCall[Access.Store](
            None,
            Reason.defected(Defect.library(LibraryDefect.SyncCallbackConsumed)),
        )
    var request = state[].request.take()
    try:
        return _StoreCall[Access.Store](
            Access.start_compare_exchange(
                rebind[Access.Environment](environment), request^
            ),
            None,
        )
    except error:
        return _StoreCall[Access.Store](
            None, Reason.refused(Refusal.from_memory(error))
        )


def store_request_with_capture[
    Access: StoreAccess,
    C: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    map: def(C, var Access.Store.Error) thin -> E,
](
    construction: EffectConstruction[E, R],
    var request: StoreRequest,
    var capture: C,
) -> Effect[StoreResponse[Access.Store.Error], E, R]:
    comptime assert (
        Access.Environment == R
    ), "store access must use the original caller environment"
    require_owned_capture[C]()
    try:
        var owner = (
            construction.memory()
            .reserve[_OwnedRequest[StoreRequest]]()
            .initialize(_own_store_request(request^))
            .share()
        )
        var raw = Effect[
            StoreResponse[Access.Store.Error], Access.Store.Error, R
        ].pending_reason_unclassified[
            SharedSlot[_OwnedRequest[StoreRequest]],
            _StoreCall[Access.Store],
            _start[Access, R],
        ](
            owner^, construction.memory()
        )
        return raw^.map_error_with_storage[C, E, map](construction, capture^)
    except error:
        return .construction_refused(construction, error^)


def store_compare_exchange_with_capture[
    Access: ConditionalStoreAccess,
    C: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    map: def(C, var Access.Store.Error) thin -> E,
](
    construction: EffectConstruction[E, R],
    var request: CompareExchangeRequest,
    var capture: C,
) -> Effect[StoreResponse[Access.Store.Error], E, R]:
    comptime assert (
        Access.Environment == R
    ), "store access must use the original caller environment"
    comptime assert conforms_to(
        Access.Store, ConditionalKeyValueStore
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
            StoreResponse[Access.Store.Error], Access.Store.Error, R
        ].pending_reason_unclassified[
            SharedSlot[_OwnedRequest[CompareExchangeRequest]],
            _StoreCall[Access.Store],
            _start_conditional[Access, R],
        ](
            owner^, construction.memory()
        )
        return raw^.map_error_with_storage[C, E, map](construction, capture^)
    except error:
        return .construction_refused(construction, error^)
