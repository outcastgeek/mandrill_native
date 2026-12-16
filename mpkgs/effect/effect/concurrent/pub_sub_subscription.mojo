"""Cold subscription Effects over the existing prepared broadcast owner."""
from .pub_sub import (
    PreparedSubscription,
    PreparedSubscriptionTake,
    SubscriptionEvent,
    PayloadView,
    PubSubError,
)
from .pub_sub_reason import _PubSubReasonOperation
from ..core.computation import Effect, EffectConstruction, Exit, HasMemory
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.outcome import FailureReason
from ..memory.storage import PreparedMemory, MemoryError, SharedSlot
from ..runtime.poll import RunContext
from ..stream.cold import Chunk


def _take_factory[
    T: Movable & Deinitable, R: HasMemory
](
    owner: SharedSlot[PreparedSubscription[T]],
    mut environment: R,
    context: RunContext,
) raises MemoryError -> _PubSubReasonOperation[PreparedSubscriptionTake[T]]:
    var memory = context.work_memory(environment.memory())
    return _PubSubReasonOperation[PreparedSubscriptionTake[T]](
        owner.value().take_ordinary_with_context(memory, context)
    )


def _close[
    T: Movable & Deinitable, R: HasMemory
](
    owner: SharedSlot[PreparedSubscription[T]],
    mut environment: R,
) -> Exit[
    Bool, PubSubError
]:
    return .success(owner._unsafe_mut_pointer()[].close_now())


def _chunk[
    T: Movable & Deinitable
](
    capture: NoneType,
    var source: Exit[SubscriptionEvent[T], PubSubError],
) -> Exit[Chunk[PayloadView[T]], PubSubError]:
    var event: SubscriptionEvent[T]
    try:
        event = source^.take()
    except reason:
        return .failure(reason^)
    if event.is_lagged():
        return .failure(
            FailureReason[PubSubError].expected(
                PubSubError.lagged_error(event.missed())
            )
        )
    var item = event^.take_item()
    if item:
        return .success(Chunk[PayloadView[T]].one(item.take()))
    return .success(Chunk[PayloadView[T]].end())


struct Subscription[T: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    """Owned registration; dropping this handle closes it immediately.

    Effect recipes retain metadata without duplicating this closing handle.
    Already escaped PayloadView values retain their actual physical backing.
    """

    var _owner: SharedSlot[PreparedSubscription[Self.T]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()
        require_owned_capture[SharedSlot[PreparedSubscription[Self.T]]]()

    def __init__(
        out self, *, var unsafe_owner: SharedSlot[PreparedSubscription[Self.T]]
    ):
        self._owner = unsafe_owner^

    @staticmethod
    def _from_prepared(
        var subscription: PreparedSubscription[Self.T],
        memory: PreparedMemory,
    ) raises MemoryError -> Self:
        """Admit metadata; refusal closes this unpublished registration."""
        require_owned_capture[Self.T]()
        var slot = memory.reserve[PreparedSubscription[Self.T]]()
        return Self(unsafe_owner=slot^.initialize(subscription^).share())

    def close_now(self) -> Bool:
        """Close once through the canonical registration and cleanup path."""
        return self._owner._unsafe_mut_pointer()[].close_now()

    def take[
        R: HasMemory
    ](
        self,
        construction: EffectConstruction[PubSubError, R],
    ) -> Effect[
        SubscriptionEvent[Self.T], PubSubError, R
    ]:
        """Describe one event, admitting invocation state through actual R."""
        try:
            var owner = self._owner.try_clone()
            return Effect[
                SubscriptionEvent[Self.T], PubSubError, R
            ].pending_reason_with_storage[
                SharedSlot[PreparedSubscription[Self.T]],
                _PubSubReasonOperation[PreparedSubscriptionTake[Self.T]],
                _take_factory[Self.T, R],
            ](
                construction, owner^
            )
        except error:
            return Effect[
                SubscriptionEvent[Self.T], PubSubError, R
            ].construction_refused(construction, error^)

    def take_with_storage[
        R: HasMemory
    ](
        self,
        construction: EffectConstruction[PubSubError, R],
    ) -> Effect[
        SubscriptionEvent[Self.T], PubSubError, R
    ]:
        return self.take(construction)

    def pull_chunk[
        R: HasMemory
    ](
        self,
        construction: EffectConstruction[PubSubError, R],
    ) -> Effect[
        Chunk[PayloadView[Self.T]], PubSubError, R
    ]:
        """Return one inline view or End; a lag event becomes expected Lagged.
        """
        var receiving = self.take(construction)
        return receiving^.fold_exit_with_storage[
            NoneType,
            Chunk[PayloadView[Self.T]],
            PubSubError,
            _chunk[Self.T],
        ](construction, None)

    def pull_chunk_with_storage[
        R: HasMemory
    ](
        self,
        construction: EffectConstruction[PubSubError, R],
    ) -> Effect[
        Chunk[PayloadView[Self.T]], PubSubError, R
    ]:
        return self.pull_chunk(construction)

    def unsubscribe[
        R: HasMemory
    ](
        self,
        construction: EffectConstruction[PubSubError, R],
    ) -> Effect[
        Bool, PubSubError, R
    ]:
        """Describe a close; repeated runs report false after the first close.
        """
        try:
            var owner = self._owner.try_clone()
            return Effect[Bool, PubSubError, R].leaf_reason_with_storage[
                SharedSlot[PreparedSubscription[Self.T]],
                _close[Self.T, R],
            ](construction, owner^)
        except error:
            return Effect[Bool, PubSubError, R].construction_refused(
                construction, error^
            )

    def unsubscribe_with_storage[
        R: HasMemory
    ](
        self,
        construction: EffectConstruction[PubSubError, R],
    ) -> Effect[
        Bool, PubSubError, R
    ]:
        return self.unsubscribe(construction)

    def __deinit__(deinit self):
        _ = self._owner._unsafe_mut_pointer()[].close_now()
        _ = self._owner^
