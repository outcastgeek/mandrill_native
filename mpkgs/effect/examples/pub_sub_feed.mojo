"""Publish two feed updates, drain them through a scoped stream, then release."""
from effect.concurrent.pub_sub import (
    PubSubError,
    PubSubOptions,
    PubSubOverflow,
    PubSubShutdown,
    ReplayPolicy,
)
from effect.concurrent.pub_sub_ordinary import PubSub
from effect.concurrent.pub_sub_effect import (
    HasPubSub,
    stream,
    publish_effect,
    shutdown_effect,
)
from effect.concurrent.queue import BoundedQueueCapacity
from effect.core.computation import EffectConstruction
from effect.core.outcome import (
    FailurePolicy,
    Refusal,
    ProviderFailure,
    Defect,
    Finalization,
)
from effect.memory.storage import PreparedMemory, MemoryError
from effect.scope.shared import SharedScope


@fieldwise_init
struct Update(Movable):
    var revision: Int


@fieldwise_init
struct Application(HasPubSub):
    comptime Item = Update
    var work: PreparedMemory
    var feed: PubSub[Update]

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.work

    def pub_sub(ref self) -> ref[self] PubSub[Update]:
        return self.feed


def capacity(error: MemoryError) -> PubSubError:
    return PubSubError(PubSubError.memory_refused, error.copy())


@fieldwise_init
struct Errors(FailurePolicy):
    comptime E = PubSubError

    def refusal(self, var reason: Refusal) -> PubSubError:
        return capacity(reason.memory_error())

    def interruption(self) -> PubSubError:
        return PubSubError(PubSubError.interrupted)

    def provider_failure(self, reason: ProviderFailure) -> PubSubError:
        return PubSubError(PubSubError.driver_lost)

    def defect(self, var reason: Defect) -> PubSubError:
        return PubSubError(PubSubError.driver_lost)

    def finalization(
        self, var reason: Finalization[PubSubError]
    ) -> PubSubError:
        return PubSubError(PubSubError.driver_lost)


def first_update() -> Update:
    return Update(1)


def second_update() -> Update:
    return Update(2)


def main() raises:
    var recipes = PreparedMemory(96, 8192)
    var work = PreparedMemory(192, 8192)
    var options = PubSubOptions(
        BoundedQueueCapacity(2),
        PubSubOverflow.backpressure,
        ReplayPolicy.none(),
    )
    var hub = PubSub[Update].new(options, work)
    var application = Application(work.try_clone(), hub^)
    var construction = EffectConstruction[PubSubError, Application](
        recipes.try_clone(), capacity
    )
    var scope = SharedScope[PubSubError].prepare(work, 1)
    var feed = stream[Update, Application](application.pub_sub(), construction)
    var opened = feed.open(scope)
    try:
        var reader = opened.run(application, Errors()).take()
        var first = publish_effect[Application](first_update, construction)
        var second = publish_effect[Application](second_update, construction)
        _ = first.run(application, Errors()).take()
        _ = second.run(application, Errors()).take()
        var draining = shutdown_effect[Application](
            PubSubShutdown.drain, construction
        )
        _ = draining.run(application, Errors()).take()
        while True:
            var pull = reader.pull()
            var chunk = pull.run(application, Errors()).take()
            if chunk.is_end():
                break
            while True:
                var next = chunk.take_next()
                if not next:
                    break
                var update = next.take()
                print("feed revision:", update.value().revision)
    except error:
        print("feed stopped:", error)
    var closing = scope.close[Application, capacity](recipes)
    try:
        _ = closing.run(application, Errors()).take()
    except error:
        print("feed release failed:", error)
