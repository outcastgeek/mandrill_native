from std.testing import assert_equal, assert_true, assert_false
from effect.transactional import (
    TransactionDomain,
    TxRef,
    Journal,
    JournalError,
    PreparedTransactionCapacity,
)
from effect.memory.storage import PreparedMemory, MemoryError
from std.math import ceildiv


def reference[
    T: Movable & Deinitable
](domain: TransactionDomain, var initial: T) raises -> TxRef[T]:
    var result = TxRef[T].prepare(domain, initial^)
    try:
        return result^.take()
    except refused:
        _ = refused^
        raise Error("transaction reference preparation refused")


def startup_memory(
    capacity: PreparedTransactionCapacity, runtime_cells: Int, slot_bytes: Int
) raises MemoryError -> PreparedMemory:
    """Fund domain startup separately from this fixture's original run budget.
    """
    if runtime_cells < 0 or slot_bytes <= 0:
        raise MemoryError(MemoryError.InvalidRange)
    # prepare allocates the cell plan, two row directories, cleanup and retry
    # plans, the domain cell, and one backing per journal/observed-read loan.
    var allocations = capacity.journals + capacity.retry_waiters + 6
    # storage_bytes is the real aggregate geometry. Each parent allocation can
    # round up by at most slot_bytes-1; keep those cells out of the run budget.
    var startup_cells = (
        ceildiv(TransactionDomain.storage_bytes(capacity), slot_bytes)
        + allocations
        - 1
    )
    return PreparedMemory(runtime_cells + startup_cells, slot_bytes)


def main() raises:
    var domain_capacity = PreparedTransactionCapacity(8, 8, 8, 8, 4)
    var memory = startup_memory(domain_capacity, 48, 2048)
    var domain = TransactionDomain.prepare(
        memory, memory, memory, memory, domain_capacity
    )
    var first = reference(domain, 10)
    var second = reference(domain, False)
    var journal = Journal(domain)
    var original = first.read(journal)
    assert_equal(original.value(), 10)
    first.write(journal, 20)
    second.write(journal, True)
    var staged = first.read(journal)
    assert_equal(staged.value(), 20)
    assert_equal(domain.epoch(), 0)
    assert_true(journal.commit())
    assert_equal(domain.epoch(), 1)
    _ = journal^
    var current = Journal(domain)
    var committed = first.read(current)
    var flag = second.read(current)
    assert_equal(committed.value(), 20)
    assert_true(flag.value())
    first.write(current, 99)
    _ = current^
    var rolled_back = Journal(domain)
    var unchanged = first.read(rolled_back)
    assert_equal(unchanged.value(), 20)
    var competing = Journal(domain)
    first.write(competing, 30)
    assert_true(competing.commit())
    var conflict = False
    try:
        _ = rolled_back.commit()
    except error:
        conflict = error.code == JournalError.Conflict
    assert_true(conflict)
    _ = rolled_back^
    _ = competing^
    assert_equal(original.value(), 10)
    _ = original^
    _ = staged^
    _ = committed^
    _ = flag^
    _ = unchanged^
    _ = first^
    _ = second^
    _ = domain^
    assert_equal(memory.usage().active, 0)
    print(
        "journal: heterogeneous read/write, atomic commit, rollback, stale"
        " conflict, retained snapshots and exact retirement passed"
    )
