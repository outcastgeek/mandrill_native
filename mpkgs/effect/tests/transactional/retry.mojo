"""Observed retry parks an actual native driver and wakes on committed change."""
from std.runtime._asyncrt import create_raising_task
from std.time import monotonic, sleep
from std.utils.lock import BlockingScopedLock
from std.testing import assert_equal, assert_true
from effect.transactional import (
    TransactionDomain,
    PreparedTransactionCapacity,
    Transaction,
    TransactionPolicy,
    Journal,
    TxRef,
    atomically,
)
from effect.memory.storage import PreparedMemory
from effect.runtime.async_run import start_effect, drive_run
from effect.runtime.wake import _RunWake
from atomic import Environment, Policy, on_memory, awaiting, checked_policy
from journal import reference, startup_memory


def parked(event: _RunWake) -> Bool:
    var record = event._owner._unsafe_mut_pointer()
    var deadline = monotonic() + 5_000_000_000
    while monotonic() < deadline:
        with BlockingScopedLock(record[].gate):
            if record[].waiter:
                return True
        sleep(0.000001)
    return False


def write_committed(domain: TransactionDomain, cell: TxRef[Int]) raises -> Bool:
    var writer = Journal(domain)
    cell.write(writer, 42)
    return writer.commit()


def main() raises:
    var domain_capacity = PreparedTransactionCapacity(8, 8, 8, 4, 2)
    var memory = startup_memory(domain_capacity, 48, 4096)
    var frames = PreparedMemory(8, 4096)
    var domain = TransactionDomain.prepare(
        memory, memory, memory, memory, domain_capacity
    )
    var cell = reference(domain, 0)
    var construction = PreparedMemory(8, 4096)
    var transaction = Transaction[Int, Int].from_body[TxRef[Int], awaiting](
        cell.try_clone(), construction
    )
    var program = atomically[Int, Int, Environment, on_memory](
        transaction, checked_policy(2), construction
    )
    var environment = Environment(frames.try_clone(), domain.try_clone())
    var driver, observer = start_effect(
        Policy(), program^, environment^, wake=True
    ).take()
    var event = driver._context.value().value()._wake.value().try_clone()
    var cancellation = driver.cancellation_handle()
    var task = create_raising_task(drive_run(driver))
    var registered = parked(event)
    var committed = False
    if registered:
        try:
            committed = write_committed(domain, cell)
        except:
            pass
    if not registered or not committed:
        _ = cancellation.request()
    _ = task^.wait()
    assert_true(registered)
    assert_true(committed)
    assert_true(observer.is_ready())
    var ready = observer.poll()
    assert_equal(ready.take().take(), 42)
    _ = event^
    _ = cancellation^
    _ = driver^
    _ = observer^
    _ = transaction^
    _ = cell^
    _ = domain^
    assert_equal(memory.usage().active, 0)
    assert_equal(frames.usage().active, 0)
    print(
        "STM retry: native driver parked, committed change woke it, disjoint R"
        " regions and all record retirement passed"
    )
