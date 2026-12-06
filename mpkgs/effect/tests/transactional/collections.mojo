from journal import startup_memory
from std.testing import assert_equal, assert_true
from effect.transactional import (
    TransactionDomain,
    PreparedTransactionCapacity,
    TxQueue,
    TxChunk,
    Journal,
    JournalError,
    PreparedTxValue,
)
from effect.memory.storage import PreparedMemory


def item(queue: TxQueue[Int], value: Int) raises -> PreparedTxValue[Int]:
    var prepared = queue.prepare_item(value)
    try:
        return prepared^.take()
    except refused:
        _ = refused^
        raise Error("transaction item refused")


def main() raises:
    var domain_capacity = PreparedTransactionCapacity(8, 8, 8, 8, 4)
    var memory = startup_memory(domain_capacity, 64, 4096)
    var items = PreparedMemory(3, 128)
    var buffers = PreparedMemory(16, 256)
    var domain = TransactionDomain.prepare(
        memory, memory, memory, memory, domain_capacity
    )
    var queue = TxQueue[Int].prepare(domain, items, buffers, 2)
    var first = item(queue, 11)
    var second = item(queue, 22)
    var initial = Journal(domain)
    queue.offer_now(initial, first)
    queue.offer_now(initial, second)
    var before = queue.snapshot_now(initial)
    assert_equal(len(before.value()), 2)
    assert_true(initial.commit())
    _ = initial^
    var cancelled = Journal(domain)
    var removed = queue.take_now(cancelled)
    assert_equal(removed.value(), 11)
    _ = removed^
    _ = cancelled^
    var committed = Journal(domain)
    assert_equal(queue.len_now(committed), 2)
    var a = queue.take_now(committed)
    var b = queue.take_now(committed)
    assert_equal(a.value(), 11)
    assert_equal(b.value(), 22)
    assert_true(committed.commit())
    _ = committed^
    assert_equal(len(before.value()), 2)
    assert_equal(before.value().get(0).value(), 11)
    var empty = Journal(domain)
    var retried = False
    try:
        _ = queue.take_now(empty)
    except error:
        retried = error.code == JournalError.Retry
    assert_true(retried)
    _ = empty^
    _ = before^
    _ = first^
    _ = second^
    _ = a^
    _ = b^
    _ = queue^
    _ = domain^
    assert_equal(memory.usage().active, 0)
    assert_equal(items.usage().active, 0)
    assert_equal(buffers.usage().active, 0)
    print(
        "transactional queue: prepared items, FIFO staged snapshots, rollback,"
        " committed empty retry and retained ownership passed"
    )
