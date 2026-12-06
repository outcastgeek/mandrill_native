"""Stable-key invalidation public facade and Effect construction helpers."""
from .prepared_invalidation import (
    InvalidationKey,
    InvalidationKeys,
    PreparedInvalidationBatch,
    PreparedInvalidationCapacity,
    PreparedInvalidationError,
    PreparedInvalidationRegistry,
)
from ..concurrent.pub_sub import PreparedSubscription, PublishReport
from ..memory.storage import MemoryError, PreparedMemory
from .ordinary_invalidation import (
    InvalidationRegistry,
    InvalidationBatch,
    InvalidationError,
    InvalidationMemory,
    InvalidationMemoryCapacity,
)


from ..core.computation import Effect, HasMemory, Exit
from ..core.outcome import Outcome, FailureReason


trait HasInvalidationRegistry(HasMemory):
    def invalidation_registry(
        ref self,
    ) -> ref[self] PreparedInvalidationRegistry:
        ...


def _invalidate[
    R: HasInvalidationRegistry
](
    keys: InvalidationKeys,
    mut env: R,
) -> Exit[
    Optional[PublishReport], PreparedInvalidationError
]:
    try:
        return Exit[Optional[PublishReport], PreparedInvalidationError].success(
            env.invalidation_registry().invalidate(keys.as_span())
        )
    except error:
        return Exit[Optional[PublishReport], PreparedInvalidationError].failure(
            FailureReason[PreparedInvalidationError].expected(error^)
        )


def invalidate_effect[
    R: HasInvalidationRegistry,
    on_memory: def(MemoryError) thin -> PreparedInvalidationError,
](
    keys: InvalidationKeys,
    mut construction: PreparedMemory,
) raises MemoryError -> Effect[
    Optional[PublishReport], PreparedInvalidationError, R
]:
    return Effect[
        Optional[PublishReport], PreparedInvalidationError, R
    ].leaf_reason[InvalidationKeys, _invalidate[R], on_memory](
        keys.try_clone(), construction
    )


def _revision[
    R: HasInvalidationRegistry
](keys: InvalidationKeys, mut env: R) -> Outcome[
    Optional[UInt64], PreparedInvalidationError
]:
    return Outcome[Optional[UInt64], PreparedInvalidationError].success(
        env.invalidation_registry().revision_of(keys)
    )


def revision_effect[
    R: HasInvalidationRegistry,
    on_memory: def(MemoryError) thin -> PreparedInvalidationError,
](
    keys: InvalidationKeys,
    mut construction: PreparedMemory,
) raises MemoryError -> Effect[Optional[UInt64], PreparedInvalidationError, R]:
    return Effect[Optional[UInt64], PreparedInvalidationError, R].leaf[
        InvalidationKeys, _revision[R], on_memory
    ](keys.try_clone(), construction)


def _subscribe[
    R: HasInvalidationRegistry
](unused: NoneType, mut env: R) -> Exit[
    PreparedSubscription[PreparedInvalidationBatch], PreparedInvalidationError
]:
    try:
        return Exit[
            PreparedSubscription[PreparedInvalidationBatch],
            PreparedInvalidationError,
        ].success(env.invalidation_registry().subscribe())
    except error:
        return Exit[
            PreparedSubscription[PreparedInvalidationBatch],
            PreparedInvalidationError,
        ].failure(FailureReason[PreparedInvalidationError].expected(error^))


def subscribe_effect[
    R: HasInvalidationRegistry,
    on_memory: def(MemoryError) thin -> PreparedInvalidationError,
](
    mut construction: PreparedMemory,
) -> Effect[
    PreparedSubscription[PreparedInvalidationBatch],
    PreparedInvalidationError,
    R,
]:
    return Effect[
        PreparedSubscription[PreparedInvalidationBatch],
        PreparedInvalidationError,
        R,
    ].leaf_reason[NoneType, _subscribe[R], on_memory](None, construction)
