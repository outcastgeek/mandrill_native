"""Move-only FIFO/chunk operations and physically leased queue versions."""
from std.testing import assert_true, assert_equal
from effect.transactional.collections import (
    TxQueue,
    TxChunk,
    PreparedTxQueue,
    PreparedTxQueueStorage,
    PreparedTxQueueCapacity,
)
from effect.transactional.core import (
    TransactionDomain,
    PreparedTransactionCapacity,
    PreparedTxValue,
    TxValue,
    require_tx_value,
    Journal,
    JournalError,
)
from effect.memory.storage import PreparedMemory, MemoryPlan, MemoryError


@fieldwise_init
struct Item(TxValue):
    var number: Int

    @staticmethod
    def audit_tx_value():
        require_tx_value[Int]()


def ordinary_item(
    queue: TxQueue[Item], number: Int
) raises -> PreparedTxValue[Item]:
    var result = queue.prepare_item(Item(number))
    try:
        return result^.take()
    except:
        raise Error("ordinary item")


def prepared_item(
    queue: PreparedTxQueue[Item], number: Int
) raises -> PreparedTxValue[Item]:
    var result = queue.prepare_item(Item(number))
    try:
        return result^.take()
    except:
        raise Error("prepared item")


def main() raises:
    comptime assert not conforms_to(Item, Copyable)
    var memory = PreparedMemory(256, 65536)
    var domain = TransactionDomain.prepare(
        memory,
        memory,
        memory,
        memory,
        PreparedTransactionCapacity(16, 16, 16, 16, 8),
    )
    var queue: TxQueue[Item]
    var chunk: TxChunk[Item]
    try:
        queue = TxQueue[Item].new(domain)
        chunk = TxChunk[Item].new(domain)
    except:
        raise Error("ordinary collections")
    var first = ordinary_item(queue, 11)
    var second = ordinary_item(queue, 22)
    var offer = queue.offer[Int](first, memory)
    var next = queue.offer[Int](second, memory)
    var journal = Journal(domain)
    var offered = offer.evaluate(journal)
    var added = next.evaluate(journal)
    try:
        _ = offered^.take()
        _ = added^.take()
    except:
        raise Error("ordinary offer")
    var size = queue.len[Int](memory)
    var measured = size.evaluate(journal)
    try:
        assert_equal(measured^.take(), 2)
    except:
        raise Error("length")
    assert_true(journal.commit())
    _ = journal^
    var take = queue.take[Int](memory)
    var reading = Journal(domain)
    var taken = take.evaluate(reading)
    var taken_item: PreparedTxValue[Item]
    try:
        taken_item = taken^.take()
    except:
        raise Error("FIFO take")
    assert_equal(taken_item.value().number, 11)
    assert_true(reading.commit())
    _ = reading^
    var append = chunk.append[Int](first, memory)
    var append2 = chunk.append[Int](second, memory)
    var building = Journal(domain)
    var appended = append.evaluate(building)
    var appended2 = append2.evaluate(building)
    try:
        _ = appended^.take()
        _ = appended2^.take()
    except:
        raise Error("chunk append")
    var snapshot = chunk.snapshot[Int](memory)
    var held = snapshot.evaluate(building)
    var chunk_snapshot: type_of(chunk.queue.snapshot_now(building))
    try:
        chunk_snapshot = held^.take()
    except:
        raise Error("chunk snapshot")
    assert_equal(len(chunk_snapshot.value()), 2)
    assert_true(building.commit())
    _ = building^
    var popping = Journal(domain)
    var pop = chunk.pop[Int](memory)
    var popped = pop.evaluate(popping)
    var value: Optional[PreparedTxValue[Item]]
    try:
        value = popped^.take()
    except:
        raise Error("chunk pop")
    assert_equal(value.value().value().number, 22)
    assert_true(popping.commit())
    _ = popping^
    assert_equal(chunk_snapshot.value().get(1).value().number, 22)
    var emptied = Journal(domain)
    _ = chunk.pop_now(emptied)
    assert_true(emptied.commit())
    _ = emptied^
    var prior = domain.epoch()
    var empty_pop = Journal(domain)
    assert_true(not chunk.pop_now(empty_pop))
    assert_true(empty_pop.commit())
    assert_equal(domain.epoch(), prior + 1)
    _ = empty_pop^
    var capacity = PreparedTxQueueCapacity(3, 6, 2)
    var plan = MemoryPlan(PreparedTxQueueStorage[Item].storage_bytes(capacity))
    var storage = PreparedTxQueueStorage[Item].prepare(plan, capacity)
    var prepared: PreparedTxQueue[Item]
    try:
        prepared = PreparedTxQueue[Item].new(domain, storage^)
    except:
        raise Error("prepared queue")
    _ = plan^
    var a = prepared_item(prepared, 31)
    var b = prepared_item(prepared, 32)
    var rejected = False
    try:
        _ = prepared.offer[Int](first, memory)
    except error:
        rejected = error.code == MemoryError.UnsupportedRunContract
    assert_true(rejected)
    var staged = Journal(domain)
    var offer_a = prepared.offer[Int](a, memory)
    var offer_b = prepared.offer[Int](b, memory)
    var offered_a = offer_a.evaluate(staged)
    var offered_b = offer_b.evaluate(staged)
    try:
        _ = offered_a^.take()
        _ = offered_b^.take()
    except:
        raise Error("prepared offer")
    var retained = prepared.snapshot_now(staged)
    assert_true(staged.commit())
    _ = staged^
    var full = Journal(domain)
    rejected = False
    try:
        prepared.offer_now(full, a)
    except error:
        rejected = error.code == JournalError.Memory
    assert_true(rejected)
    _ = full^
    var dequeue = prepared.take[Int](memory)
    var removing = Journal(domain)
    var output = dequeue.evaluate(removing)
    var removed: PreparedTxValue[Item]
    try:
        removed = output^.take()
    except:
        raise Error("prepared take")
    assert_equal(removed.value().number, 31)
    assert_true(removing.commit())
    _ = removing^
    assert_equal(len(retained.value()), 2)
    assert_equal(retained.value().get(0).value().number, 31)
    assert_equal(retained.value().get(1).value().number, 32)
    var last = Journal(domain)
    var remaining = prepared.take_now(last)
    assert_equal(remaining.value().number, 32)
    assert_true(last.commit())
    _ = last^
    var empty = Journal(domain)
    var retry = False
    try:
        _ = prepared.take_now(empty)
    except error:
        retry = error.code == JournalError.Retry
    assert_true(retry)
    _ = empty^
    _ = prepared^
    assert_equal(retained.value().get(0).value().number, 31)
