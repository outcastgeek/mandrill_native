from journal import startup_memory
from std.runtime._asyncrt import create_raising_task
from std.testing import assert_equal, assert_true
from effect.transactional import (
    TransactionDomain,
    PreparedTransactionCapacity,
    TxSubscriptionRef,
    TxSubscriptionError,
    Journal,
)
from effect.memory.storage import PreparedMemory, MemoryError
from effect.core.computation import HasMemory
from effect.core.outcome import (
    FailurePolicy,
    Refusal,
    Defect,
    ProviderFailure,
    Finalization,
)
from effect.runtime.async_run import start_effect, drive_run
from retry import parked


@fieldwise_init
struct Environment(HasMemory):
    var frames: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames


struct Policy(FailurePolicy):
    comptime E = TxSubscriptionError

    def __init__(out self):
        pass

    def refusal(self, var reason: Refusal) -> Self.E:
        return Self.E(Self.E.MissingCell)

    def interruption(self) -> Self.E:
        return Self.E(Self.E.Cancelled)

    def provider_failure(self, reason: ProviderFailure) -> Self.E:
        return Self.E(Self.E.MissingCell)

    def defect(self, var reason: Defect) -> Self.E:
        return Self.E(Self.E.MissingCell)

    def finalization(self, var reason: Finalization[Self.E]) -> Self.E:
        _ = reason^
        return Self.E(Self.E.MissingCell)


def on_memory(error: MemoryError) -> TxSubscriptionError:
    return TxSubscriptionError(TxSubscriptionError.MissingCell)


def check(dispose: Bool) raises:
    var domain_capacity = PreparedTransactionCapacity(4, 4, 4, 4, 4)
    var memory = startup_memory(domain_capacity, 24, 4096)
    var frames = PreparedMemory(12, 4096)
    var construction = PreparedMemory(4, 4096)
    var listeners = PreparedMemory(1, 1024)
    var domain = TransactionDomain.prepare(
        memory, memory, memory, memory, domain_capacity
    )
    var reference = TxSubscriptionRef[Int].prepare(domain, 0)
    var initial, subscription = reference.subscribe_now(listeners)
    _ = initial^
    var program = subscription.next[Environment, on_memory](construction)
    var driver, observer = start_effect(
        Policy(), program^, Environment(frames.try_clone()), wake=True
    ).take()
    var event = driver._context.value().value()._wake.value().try_clone()
    var cancellation = driver.cancellation_handle()
    var task = create_raising_task(drive_run(driver))
    var registered = parked(event)
    var signaled = False
    if registered:
        if dispose:
            signaled = subscription.dispose()
        else:
            try:
                var writer = Journal(domain)
                reference._unsafe_cell.write(writer, 42)
                signaled = writer.commit()
            except:
                pass
    if not registered or not signaled:
        _ = cancellation.request()
    _ = task^.wait()
    assert_true(registered)
    assert_true(signaled)
    assert_true(observer.is_ready())
    var ready = observer.poll()
    var code = 0
    var observed = 0
    try:
        var value = ready.take().take()
        observed = value.value()
    except error:
        code = error.code()
    assert_equal(code, TxSubscriptionError.Disposed.code() if dispose else 0)
    assert_equal(observed, 0 if dispose else 42)
    _ = event^
    _ = cancellation^
    _ = driver^
    _ = observer^
    _ = subscription^
    _ = reference^
    _ = domain^
    assert_equal(memory.usage().active, 0)
    assert_equal(frames.usage().active, 0)
    assert_equal(listeners.usage().active, 0)
    assert_equal(construction.usage().active, 0)


def main() raises:
    check(False)
    check(True)
    print(
        "transactional subscription: actual native driver parked, commit and"
        " disposal each woke it, all counted records retired"
    )
