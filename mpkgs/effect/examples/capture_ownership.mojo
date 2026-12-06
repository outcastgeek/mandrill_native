"""Typed cache callbacks retain their application-owned selection context.

The safe factory checks stored ownership and pairs the context with the typed
selection and commit functions. Clones retain that same context independently.
"""
from effect.memory import MemoryPlan, Partition, RegionKey, PreparedMemory
from effect.core.computation import HasMemory
from effect.core.capture import require_owned_capture
from effect.cache import SharedValue
from effect.cache.lifecycle import InvalidationCallbacks


struct ApplicationStorage:
    pass


@fieldwise_init
struct Application(HasMemory):
    var storage: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.storage


@fieldwise_init
struct DocumentKey(Movable):
    var tenant: Int


@fieldwise_init
struct Document(Movable):
    var revision: Int


@fieldwise_init
struct DomainError(Movable):
    var code: Int


@fieldwise_init
struct SelectionPolicy(Movable):
    var tenant: Int
    var minimum_revision: Int


@fieldwise_init
struct CommitNotice(Movable):
    var request: Int


@fieldwise_init
struct SelectionContext(Movable):
    var policy: SharedValue[SelectionPolicy]
    var notice: SharedValue[CommitNotice]

    def __deinit__(deinit self):
        print("selection and commit context retired")


def choose(
    context: SelectionContext,
    key: DocumentKey,
    var value: Optional[SharedValue[Document]],
    pending: Bool,
) -> Bool:
    var tenant, minimum = context.policy.with_value(
        lambda (policy: SelectionPolicy) -> Tuple[Int, Int]: (
            policy.tenant,
            policy.minimum_revision,
        )
    )
    if key.tenant != tenant:
        return False
    if pending:
        return True
    guard case .some(var document) = value^ else:
        return False
    return document.with_value(
        lambda (item: Document) {minimum} -> Bool: item.revision < minimum
    )


def committed(context: SelectionContext):
    context.notice.with_value(
        lambda (notice: CommitNotice): print(
            "invalidation committed for request:", notice.request
        )
    )


def main() raises:
    var plan = MemoryPlan(256 * 1024)
    var region = plan.partition(Partition[ApplicationStorage](8, 8192))
    var application = Application(
        region.select(RegionKey[ApplicationStorage]()).try_clone()
    )
    var backing = plan^.seal()
    # Ordinary fields recursively retain owned SharedValue handles. No R borrow
    # escapes into the context; both callbacks share this admitted owner.
    require_owned_capture[SelectionContext]()
    var policy = SharedValue[SelectionPolicy].prepare(
        application.memory(), SelectionPolicy(7, 4)
    )
    var notice = SharedValue[CommitNotice].prepare(
        application.memory(), CommitNotice(42)
    )
    var context = (
        application.memory()
        .reserve[SelectionContext]()
        .initialize(SelectionContext(policy^, notice^))
        .share()
    )
    var callbacks = InvalidationCallbacks[
        DocumentKey, Document, DomainError
    ].from_shared[SelectionContext, choose, committed](context.try_clone())
    var document = SharedValue[Document].prepare(
        application.memory(), Document(3)
    )
    # Preview the same typed selection rule without installing a whole cache.
    print(
        "selected older document:",
        choose(context.value(), DocumentKey(7), Optional(document^), False),
    )
    var retained = callbacks.try_clone()
    _ = callbacks^
    _ = context^
    retained.on_commit()
    _ = retained^
    print(
        "application records after callback release:",
        application.storage.usage().active,
    )
    _ = application^
    _ = region^
    _ = backing^
