"""Reserve inventory across pending approval while retaining an old snapshot."""
from effect.concurrent.synchronized_ref import (
    Snapshot,
    SynchronizedRef,
    SynchronizedRefMemory,
    SynchronizedRefError,
)
from effect.concurrent.synchronized_effect import (
    HasSynchronizedRef,
    modify_synchronized_ref,
    read_synchronized_ref,
)
from effect.core.computation import Effect
from effect.core.outcome import (
    Outcome,
    FailurePolicy,
    Refusal,
    ProviderFailure,
    Defect,
    Finalization,
)
from effect.memory.storage import PreparedMemory, MemoryError
from effect.runtime.poll import PendingOperation, RunContext


@fieldwise_init
struct Inventory(Movable):
    var available: Int


@fieldwise_init
struct Receipt(Movable):
    var reserved: Int
    var remaining: Int


@fieldwise_init
struct InventoryError(ImplicitlyCopyable):
    comptime OutOfStock = 1
    comptime Capacity = 2
    comptime Admission = 3
    comptime Interrupted = 4
    comptime Runtime = 5
    var code: Int
    var detail: Int


def capacity(error: MemoryError) -> InventoryError:
    return InventoryError(InventoryError.Capacity, error.code)


def reference_error(error: SynchronizedRefError) -> InventoryError:
    return InventoryError(InventoryError.Admission, error.code)


struct Errors(FailurePolicy):
    comptime E = InventoryError

    def __init__(out self):
        pass

    def interruption(self) -> InventoryError:
        return InventoryError(InventoryError.Interrupted, 0)

    def refusal(self, var reason: Refusal) -> InventoryError:
        return InventoryError(InventoryError.Capacity, reason.code)

    def provider_failure(self, reason: ProviderFailure) -> InventoryError:
        return InventoryError(InventoryError.Runtime, reason.code)

    def defect(self, var reason: Defect) -> InventoryError:
        return InventoryError(InventoryError.Runtime, 0)

    def finalization(
        self, var reason: Finalization[InventoryError]
    ) -> InventoryError:
        return InventoryError(InventoryError.Runtime, 0)


@fieldwise_init
struct Application(HasSynchronizedRef):
    comptime Value = Inventory
    var frames: PreparedMemory
    var inventory: SynchronizedRef[Inventory]
    var requested: Int

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames

    def synchronized_ref(ref self) -> ref[self] SynchronizedRef[Inventory]:
        return self.inventory


def available(value: Inventory) -> Int:
    return value.available


@fieldwise_init
struct Approval(ImplicitlyCopyable, PendingOperation):
    """One cooperative approval turn; the library retains the writer permit."""

    comptime A = Tuple[Receipt, Inventory]
    comptime E = InventoryError
    var stock: Int
    var requested: Int
    var yielded: Bool

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        if not self.yielded:
            self.yielded = True
            return None
        if self.requested > self.stock:
            return Outcome[Self.A, Self.E].failure(
                InventoryError(InventoryError.OutOfStock, self.requested)
            )
        var remaining = self.stock - self.requested
        return Outcome[Self.A, Self.E].success(
            (Receipt(self.requested, remaining), Inventory(remaining))
        )

    def cancelled(self) -> Self.E:
        return InventoryError(InventoryError.Interrupted, 0)

    def driver_lost(self) -> Self.E:
        return InventoryError(InventoryError.Runtime, 0)


def start_approval(approval: Approval, mut app: Application) -> Approval:
    return approval


def approve(
    var snapshot: Snapshot[Inventory],
    mut app: Application,
) -> Effect[Tuple[Receipt, Inventory], InventoryError, Application]:
    return Effect[
        Tuple[Receipt, Inventory], InventoryError, Application
    ].pending[Approval, Approval, start_approval, capacity](
        Approval(snapshot.with_now(available), app.requested, False),
        app.memory(),
    )


def require_success[
    A: Movable & Deinitable
](var result: Outcome[A, InventoryError]) raises -> A:
    try:
        return result^.take()
    except error:
        raise Error("inventory operation failed")


def main() raises:
    # R owns one allocation authority for controls, versions, queue records,
    # recipes and invocation frames. Capacity choices belong to this example.
    var reference_bytes = SynchronizedRefMemory[Inventory].storage_bytes(
        1, 3, 2
    )
    var backing = PreparedMemory(64, max(reference_bytes, 65536))
    var storage: SynchronizedRefMemory[Inventory]
    try:
        storage = SynchronizedRefMemory[Inventory].prepare(backing, 1, 3, 2)
    except error:
        raise Error("inventory storage admission failed")
    var initial: SynchronizedRef[Inventory]
    try:
        initial = storage.reserve().initialize(Inventory(10))
    except error:
        raise Error("initial inventory admission failed")
    var app = Application(backing.try_clone(), initial^, 3)
    var reading = read_synchronized_ref[Application, InventoryError, capacity](
        app.memory()
    )
    var old = require_success(reading.run(app, Errors()))
    var reserving = modify_synchronized_ref[
        Application, Receipt, InventoryError, approve, reference_error, capacity
    ](app.memory())
    # The normal Effect driver polls the pending child. No manual poll loop or
    # extra scheduler is needed for this cooperative operation. External I/O
    # would return its provider-backed pending Effect from approve instead.
    var receipt = require_success(reserving.run(app, Errors()))
    print("Reserved:", receipt.reserved, "remaining:", receipt.remaining)
    print("Old immutable snapshot:", old.with_now(available))  # Still 10.

    # Three version cells cover old, current and a staged replacement. Two
    # waiter records bound queued writers independently of the one instance.
    app.requested = 20
    var refused = reserving.run(app, Errors())
    var rejected = False
    try:
        _ = refused^.take()
    except error:
        if error.code != InventoryError.OutOfStock:
            raise Error("reservation ended with another failure")
        print("Out of stock, requested:", error.detail)
        rejected = True
    if not rejected:
        raise Error("expected an out-of-stock rejection")
    var after = require_success(reading.run(app, Errors()))
    print("After rejected update:", after.with_now(available))  # Still 7.
    print("Retained old snapshot:", old.with_now(available))  # Still 10.
