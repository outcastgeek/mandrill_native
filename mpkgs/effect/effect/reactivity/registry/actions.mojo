"""Cold selected-R actions publish only after releasing the graph gate."""
from .runtime import AtomRegistry
from .identity import AtomId
from .error import AtomRegistryError
from .snapshots import AtomChanges
from ..ordinary_invalidation import InvalidationRegistry, InvalidationError
from ..invalidation import InvalidationKeys
from ...core.computation import Effect, EffectConstruction, HasMemory, Exit
from ...core.outcome import FailureReason
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...memory.storage import PreparedMemory, MemoryError, SharedSlot
from ...memory.cleanup import PreparedCleanupConfig, PreparedExitMapper
from ...concurrent.pub_sub import PubSubShutdown, PublishReport


def memory_error(error: MemoryError) -> AtomRegistryError:
    return AtomRegistryError.from_memory(error)


def identity(var error: AtomRegistryError) -> AtomRegistryError:
    return error^


def publish(
    registry: InvalidationRegistry,
    var keys: AtomChanges,
    memory: PreparedMemory,
    removed: Bool = False,
) raises AtomRegistryError:
    var normalized: InvalidationKeys
    try:
        normalized = keys^.into_keys(memory)
    except error:
        var reason = InvalidationError.from_memory(error^)
        if removed:
            raise AtomRegistryError.removal_committed(reason^)
        raise AtomRegistryError.from_invalidation(reason^)
    try:
        _ = registry.invalidate_now(normalized)
    except error:
        if removed:
            raise AtomRegistryError.removal_committed(error^)
        raise AtomRegistryError.from_invalidation(error^)


@fieldwise_init
struct _Notification[E: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var registry: InvalidationRegistry
    var keys: AtomChanges
    var memory: PreparedMemory
    var cleanup: Optional[PreparedCleanupConfig[Self.E]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()

    def into_parts(
        deinit self,
    ) -> Tuple[
        InvalidationRegistry,
        AtomChanges,
        PreparedMemory,
        Optional[PreparedCleanupConfig[Self.E]],
    ]:
        return self.registry^, self.keys^, self.memory^, self.cleanup^


def _take_notification[
    E: Movable & Deinitable, R: HasMemory
](var capture: _Notification[E], mut environment: R) -> Exit[
    _Notification[E], E
]:
    return .success(capture^)


def _consumed[
    E: Movable & Deinitable,
    map_error: def(var AtomRegistryError) thin -> E,
    removed: Bool = False,
]() -> E:
    comptime if removed:
        return map_error(
            AtomRegistryError.removal_committed(
                InvalidationError.input_consumed()
            )
        )
    return map_error(
        AtomRegistryError.from_invalidation(InvalidationError.input_consumed())
    )


def _invalidation_error[
    E: Movable & Deinitable,
    map_error: def(var AtomRegistryError) thin -> E,
    removed: Bool = False,
](unused: NoneType, var error: InvalidationError) -> E:
    comptime if removed:
        return map_error(AtomRegistryError.removal_committed(error^))
    return map_error(AtomRegistryError.from_invalidation(error^))


def _prepared_invalidation_error[
    E: Movable & Deinitable,
    map_error: def(var AtomRegistryError) thin -> E,
    removed: Bool = False,
](var error: InvalidationError) -> E:
    comptime if removed:
        return map_error(AtomRegistryError.removal_committed(error^))
    return map_error(AtomRegistryError.from_invalidation(error^))


@fieldwise_init
struct _PreparedNotification[E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var mapper: Optional[PreparedExitMapper[Self.E]]
    var fence: Optional[AtomChanges]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()
        require_owned_capture[AtomChanges]()


def _discard_report[
    E: Movable & Deinitable
](var outcome: Exit[Optional[PublishReport], E]) -> Exit[NoneType, E]:
    try:
        _ = outcome^.take()
        return .success(None)
    except reason:
        return .failure(reason^)


def _finish_notification[
    E: Movable & Deinitable
](
    fence: SharedSlot[Optional[AtomChanges]],
    var outcome: Exit[Optional[PublishReport], E],
) -> Exit[NoneType, E]:
    # One claimed input owns this private terminal cell; concurrent replay loses
    # the once-input claim before reaching publication or this callback.
    var pointer = fence._unsafe_mut_pointer()
    var retired = pointer.unsafe_take_pointee()
    pointer.unsafe_write(Optional[AtomChanges]())
    _ = retired^
    return _discard_report(outcome^)


def _finish_prepared_notification[
    E: Movable & Deinitable,
    map_error: def(var AtomRegistryError) thin -> E,
    removed: Bool = False,
](
    capture: SharedSlot[_PreparedNotification[E]],
    var outcome: Exit[Optional[PublishReport], InvalidationError],
) -> Exit[NoneType, E]:
    var cell = capture._unsafe_mut_pointer()
    var mapper = cell[].mapper.take()
    var mapped = mapper^.map(
        outcome^, _prepared_invalidation_error[E, map_error, removed]
    )
    var retired = cell[].fence.take()
    _ = retired^
    return _discard_report(mapped^)


def _notification_failure[
    E: Movable & Deinitable, R: HasMemory
](var error: E, mut environment: R) -> Exit[NoneType, E]:
    return .failure(FailureReason[E].expected(error^))


def _begin_notification[
    E: Movable & Deinitable,
    R: HasMemory,
    map_error: def(var AtomRegistryError) thin -> E,
    removed: Bool = False,
](
    construction: EffectConstruction[E, R],
    var capture: _Notification[E],
    mut environment: R,
) -> Effect[NoneType, E, R]:
    var registry, keys, memory, cleanup = capture^.into_parts()
    try:
        # Retain the real graph epoch through asynchronous publication. All
        # normalization remains cold, and input ownership is consumed once.
        var fence = keys.try_clone()
        var normalized: InvalidationKeys
        try:
            normalized = keys^.into_keys(memory)
        except error:
            var reason = InvalidationError.from_memory(error^)
            var classified: AtomRegistryError
            comptime if removed:
                classified = AtomRegistryError.removal_committed(reason^)
            else:
                classified = AtomRegistryError.from_invalidation(reason^)
            var mapped = map_error(classified^)
            return Effect[NoneType, E, R].once_reason_with_storage[
                E, _notification_failure[E, R], _consumed[E, map_error, removed]
            ](construction, mapped^)
        var publication = registry.invalidate_keys[R](normalized^)
        if cleanup:
            var mapper = PreparedExitMapper[E].admit_bounded(
                cleanup.value(),
                publication._unsafe_cleanup_bound,
                construction.memory(),
            )
            var holder = (
                construction.memory()
                .reserve[_PreparedNotification[E]]()
                .initialize(_PreparedNotification[E](mapper^, fence^))
                .share()
            )
            return publication^.fold_exit_with_storage[
                SharedSlot[_PreparedNotification[E]],
                NoneType,
                E,
                _finish_prepared_notification[E, map_error, removed],
            ](construction, holder^)
        var mapped = publication^.map_error_with_storage[
            NoneType, E, _invalidation_error[E, map_error, removed]
        ](construction, None)
        var held = (
            construction.memory()
            .reserve[Optional[AtomChanges]]()
            .initialize(Optional(fence^))
            .share()
        )
        return mapped^.fold_exit_with_storage[
            SharedSlot[Optional[AtomChanges]],
            NoneType,
            E,
            _finish_notification[E],
        ](construction, held^)
    except error:
        return .construction_refused(construction, error^)


def removal_memory_error(error: MemoryError) -> AtomRegistryError:
    return AtomRegistryError.removal_committed(
        InvalidationError.from_memory(error.copy())
    )


def _notify_changes[
    R: HasMemory, removed: Bool
](registry: AtomRegistry, var keys: AtomChanges) -> Effect[
    NoneType, AtomRegistryError, R
]:
    comptime on_memory = removal_memory_error if removed else memory_error
    try:
        var construction = EffectConstruction[AtomRegistryError, R].from_pool(
            registry._controls, on_memory
        )
        var capture = _Notification[AtomRegistryError](
            registry._invalidations.try_clone(),
            keys^,
            registry._controls.try_clone(),
            None,
        )
        var input = Effect[
            _Notification[AtomRegistryError], AtomRegistryError, R
        ].once_reason_with_storage[
            _Notification[AtomRegistryError],
            _take_notification[AtomRegistryError, R],
            _consumed[AtomRegistryError, identity, removed],
        ](
            construction, capture^
        )
        return input^.flat_map_with_storage[
            EffectConstruction[AtomRegistryError, R],
            NoneType,
            _begin_notification[AtomRegistryError, R, identity, removed],
        ](construction, construction.try_clone())
    except error:
        return .refused(error^, on_memory)


def notify[
    R: HasMemory
](registry: AtomRegistry, var keys: AtomChanges) -> Effect[
    NoneType, AtomRegistryError, R
]:
    return _notify_changes[R, False](registry, keys^)


def notify_with_storage[
    E: Movable & Deinitable,
    R: HasMemory,
    map_error: def(var AtomRegistryError) thin -> E,
](
    registry: AtomRegistry,
    var keys: AtomChanges,
    construction: EffectConstruction[E, R],
    cleanup: PreparedCleanupConfig[E],
) -> Effect[NoneType, E, R]:
    try:
        var capture = _Notification[E](
            registry._invalidations.try_clone(),
            keys^,
            construction.memory().try_clone(),
            cleanup.try_clone(),
        )
        var input = Effect[_Notification[E], E, R].once_reason_with_storage[
            _Notification[E], _take_notification[E, R], _consumed[E, map_error]
        ](construction, capture^)
        return input^.flat_map_with_storage[
            EffectConstruction[E, R],
            NoneType,
            _begin_notification[E, R, map_error],
        ](construction, construction.try_clone())
    except error:
        return .construction_refused(construction, error^)


@fieldwise_init
struct _Action(Movable, UnsafeAuditedCapture):
    var registry: AtomRegistry
    var id: AtomId
    var owner: Optional[UInt64]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass


def _changed(capture: _Action) raises AtomRegistryError -> AtomChanges:
    return capture.registry.changed_now(capture.id)


def _removed(
    capture: _Action,
) raises AtomRegistryError -> Optional[AtomChanges]:
    return capture.registry.remove_now(capture.id, capture.owner)


def _publish_changed[
    R: HasMemory
](registry: AtomRegistry, var keys: AtomChanges, mut environment: R) -> Effect[
    NoneType, AtomRegistryError, R
]:
    return notify[R](registry, keys^)


def _true(unused: NoneType, var result: NoneType) -> Bool:
    return True


def _false(unused: NoneType) -> Bool:
    return False


def _publish_removed[
    R: HasMemory
](
    registry: AtomRegistry, var keys: Optional[AtomChanges], mut environment: R
) -> Effect[Bool, AtomRegistryError, R]:
    if not keys:
        try:
            var empty_construction = EffectConstruction[
                AtomRegistryError, R
            ].from_pool(registry._controls, memory_error)
            return Effect[Bool, AtomRegistryError, R].sync_with_storage[
                NoneType, _false
            ](empty_construction, None)
        except error:
            return .refused(error^, memory_error)
    try:
        var construction = EffectConstruction[AtomRegistryError, R].from_pool(
            registry._controls, removal_memory_error
        )
        var notification = _notify_changes[R, True](registry, keys.take())
        return notification^.map_with_storage[NoneType, Bool, _true](
            construction, None
        )
    except error:
        return .refused(error^, removal_memory_error)


def changed[
    R: HasMemory
](registry: AtomRegistry, var id: AtomId) -> Effect[
    NoneType, AtomRegistryError, R
]:
    try:
        var construction = EffectConstruction[AtomRegistryError, R].from_pool(
            registry._controls, memory_error
        )
        var invalidations = registry.try_clone()
        var metadata = Effect[
            AtomChanges, AtomRegistryError, R
        ].try_sync_with_storage[_Action, AtomRegistryError, _changed, identity](
            construction, _Action(registry.try_clone(), id^, None)
        )
        var result = metadata^.flat_map_with_storage[
            AtomRegistry, NoneType, _publish_changed[R]
        ](construction, invalidations^)
        return result^.uninterruptible_with_storage(construction)
    except error:
        return .refused(error^, memory_error)


def remove[
    R: HasMemory
](registry: AtomRegistry, var id: AtomId, owner: Optional[UInt64]) -> Effect[
    Bool, AtomRegistryError, R
]:
    try:
        var construction = EffectConstruction[AtomRegistryError, R].from_pool(
            registry._controls, memory_error
        )
        var invalidations = registry.try_clone()
        var metadata = Effect[
            Optional[AtomChanges], AtomRegistryError, R
        ].try_sync_with_storage[_Action, AtomRegistryError, _removed, identity](
            construction, _Action(registry.try_clone(), id^, owner)
        )
        var result = metadata^.flat_map_with_storage[
            AtomRegistry, Bool, _publish_removed[R]
        ](construction, invalidations^)
        return result^.uninterruptible_with_storage(construction)
    except error:
        return .refused(error^, memory_error)


@fieldwise_init
struct _Dispose(Movable, UnsafeAuditedCapture):
    var registry: AtomRegistry
    var mode: PubSubShutdown

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass


def _disposed(capture: _Dispose) raises AtomRegistryError -> Bool:
    if not capture.registry.dispose_now():
        return False
    try:
        _ = capture.registry._invalidations.shutdown_now(capture.mode)
    except error:
        raise AtomRegistryError.from_invalidation(error^)
    return True


def dispose[
    R: HasMemory
](registry: AtomRegistry, mode: PubSubShutdown) -> Effect[
    Bool, AtomRegistryError, R
]:
    comptime Result = Effect[Bool, AtomRegistryError, R]
    try:
        var construction = EffectConstruction[AtomRegistryError, R].from_pool(
            registry._controls, memory_error
        )
        return Result.try_sync_with_storage[
            _Dispose, AtomRegistryError, _disposed, identity
        ](construction, _Dispose(registry.try_clone(), mode))
    except error:
        return Result.refused(error^, memory_error)
