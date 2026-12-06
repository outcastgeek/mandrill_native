"""Synchronous callback admission over the canonical prepared fanout engine."""
from .pub_sub import (
    PreparedPubSub,
    PreparedPublication,
    PreparedPublish,
    PublishReport,
    PubSubError,
    PubSubOverflow,
    PubSubOptions,
    ReplayPolicy,
)
from .pub_sub_bound.publications import PubSubPublicationStorage
from .queue import BoundedQueueCapacity
from ..core.outcome import Outcome
from ..core.capture import require_owned_capture
from ..memory.storage import MemoryError, PreparedMemory


@fieldwise_init
struct CallbackOverflow(ImplicitlyCopyable):
    """Non-blocking overflow policies supported by synchronous callback publishing.
    """

    var code: Int
    comptime drop_oldest = Self(PubSubOverflow.drop_oldest.code)
    comptime drop_newest = Self(PubSubOverflow.drop_newest.code)

    def into_pubsub_overflow(self) -> PubSubOverflow:
        return PubSubOverflow(self.code)


@fieldwise_init
struct CallbackDrop(ImplicitlyCopyable):
    """Why a callback publication dropped without delivering."""

    var code: Int
    comptime contention = Self(0)
    comptime full = Self(1)


struct CallbackPubSubOptions(ImplicitlyCopyable):
    """Validated non-blocking callback hub options."""

    var capacity: BoundedQueueCapacity
    var overflow: CallbackOverflow
    var replay: ReplayPolicy
    var contention: CallbackContention

    def __init__(
        out self,
        capacity: BoundedQueueCapacity,
        overflow: CallbackOverflow = CallbackOverflow.drop_newest,
        replay: ReplayPolicy = ReplayPolicy.none(),
        contention: CallbackContention = CallbackContention.drop_newest,
    ):
        self.capacity = capacity
        self.overflow = overflow
        self.replay = replay
        self.contention = contention

    def validate(self) raises PubSubError -> Self:
        if self.contention.code < 0 or self.contention.code > 1:
            raise PubSubError(PubSubError.invalid_policy)
        if (
            self.overflow.code != CallbackOverflow.drop_oldest.code
            and self.overflow.code != CallbackOverflow.drop_newest.code
        ):
            raise PubSubError(PubSubError.invalid_policy)
        _ = PubSubOptions(
            self.capacity, self.overflow.into_pubsub_overflow(), self.replay
        ).validate()
        return self


@fieldwise_init
struct CallbackContention(ImplicitlyCopyable):
    var code: Int
    comptime drop_newest = Self(0)
    comptime reject = Self(1)


@fieldwise_init
struct CallbackPublish(ImplicitlyCopyable):
    """Accepted/full-drop/contention-drop/closed, retaining publication counts.
    """

    var kind: Int
    var report: PublishReport
    comptime Accepted = 0
    comptime Full = 1
    comptime Contended = 2
    comptime Closed = 3


def _validate[
    T: Movable & Deinitable
](hub: PreparedPubSub[T], contention: CallbackContention) raises PubSubError:
    if contention.code < 0 or contention.code > 1:
        raise PubSubError(PubSubError.invalid_policy)
    # These immutable policies are fixed by canonical hub construction.
    if (
        hub._unsafe_hub.value().overflow.code
        == PubSubOverflow.backpressure.code
    ):
        raise PubSubError(PubSubError.invalid_policy)


def _callback_failure(
    var error: PubSubError, contention: CallbackContention
) -> Outcome[CallbackPublish, PubSubError]:
    if error.code == PubSubError.shutdown:
        return .success(
            CallbackPublish(CallbackPublish.Closed, PublishReport(0, 0))
        )
    if (
        error.code == PubSubError.contended
        and contention.code == CallbackContention.drop_newest.code
    ):
        return .success(
            CallbackPublish(CallbackPublish.Contended, PublishReport(0, 0))
        )
    return .failure(error^)


def _publish[
    T: Movable & Deinitable
](var operation: PreparedPublish[T], contention: CallbackContention) -> Outcome[
    CallbackPublish, PubSubError
]:
    var outcome = operation._unsafe_try_callback()
    try:
        var report = outcome^.take()
        var kind = (
            CallbackPublish.Full if report.delivered == 0
            and report.dropped > 0 else CallbackPublish.Accepted
        )
        return .success(CallbackPublish(kind, report))
    except error:
        return _callback_failure(error^, contention)


@fieldwise_init
struct CallbackPublishRejection[C: Movable & Deinitable](Movable):
    """Actual admission error and original uninvoked factory or owned value."""

    var error: PubSubError
    var input: Self.C

    def into_parts(deinit self) -> Tuple[PubSubError, Self.C]:
        return self.error^, self.input^


@fieldwise_init
struct CallbackPubSub[T: Movable & Deinitable](Movable):
    var _hub: PreparedPubSub[Self.T]
    var _contention: CallbackContention

    @staticmethod
    def new(
        options: CallbackPubSubOptions, memory: PreparedMemory
    ) raises PubSubError -> Self:
        require_owned_capture[Self.T]()
        var checked = options.validate()
        var hub = PreparedPubSub[Self.T](
            memory,
            memory,
            memory,
            memory,
            checked.capacity,
            checked.overflow.into_pubsub_overflow(),
            checked.replay,
        )
        return Self(hub^, checked.contention)

    @staticmethod
    def from_hub(
        var hub: PreparedPubSub[Self.T], contention: CallbackContention
    ) raises PubSubError -> Self:
        _validate(hub, contention)
        return Self(hub^, contention)

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._hub.try_clone(), self._contention)

    def hub(ref self) -> ref[self] PreparedPubSub[Self.T]:
        return self._hub

    def try_publish(
        self, var value: Self.T, operations: PreparedMemory
    ) -> Outcome[CallbackPublish, PubSubError]:
        var admission: PreparedPublish[Self.T]
        try:
            var admitted = self._hub.admit_callback_publication(operations)
            admission = admitted^.start(value^)
        except error:
            return _callback_failure(error^, self._contention)
        return _publish(admission^, self._contention)

    def try_publish_with_storage(
        self, storage: PubSubPublicationStorage[Self.T], var value: Self.T
    ) -> Outcome[CallbackPublish, PubSubError]:
        if (
            self._hub._unsafe_hub._unsafe_mut_pointer()
            != storage.hub._unsafe_hub._unsafe_mut_pointer()
        ):
            return .failure(
                PubSubError(
                    PubSubError.memory_refused,
                    MemoryError(MemoryError.InvalidLayout),
                )
            )
        try:
            var admitted = storage.admit_callback_publication()
            return _publish(admitted^.start(value^), self._contention)
        except error:
            return _callback_failure(error^, self._contention)


@fieldwise_init
struct PreparedCallbackPubSub[T: Movable & Deinitable](Movable):
    var _storage: PubSubPublicationStorage[Self.T]
    var _contention: CallbackContention

    @staticmethod
    def from_storage(
        var storage: PubSubPublicationStorage[Self.T],
        contention: CallbackContention,
    ) raises PubSubError -> Self:
        _validate(storage.hub, contention)
        return Self(storage^, contention)

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._storage.try_clone(), self._contention)

    def hub(ref self) -> ref[self] PreparedPubSub[Self.T]:
        return self._storage.hub

    def try_publish(
        self, var value: Self.T
    ) raises CallbackPublishRejection[Self.T] -> Outcome[
        CallbackPublish, PubSubError
    ]:
        var admitted: PreparedPublication[Self.T]
        try:
            admitted = self._storage.admit_callback_publication()
        except error:
            raise CallbackPublishRejection[Self.T](error^, value^)
        return _publish(admitted^.start(value^), self._contention)

    def try_publish_with[
        F: def() -> Self.T
    ](self, var factory: F) raises CallbackPublishRejection[F] -> Outcome[
        CallbackPublish, PubSubError
    ]:
        var admitted: PreparedPublication[Self.T]
        try:
            admitted = self._storage.admit_callback_publication()
        except error:
            raise CallbackPublishRejection[F](error^, factory^)
        var candidate = factory()
        return _publish(admitted^.start(candidate^), self._contention)
