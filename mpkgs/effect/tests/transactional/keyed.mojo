from journal import startup_memory
from std.testing import assert_equal, assert_true, assert_false
from effect.transactional import (
    TransactionDomain,
    PreparedTransactionCapacity,
    PreparedTxValuePool,
    TxHashMap,
    TxHashSet,
    TxPriorityQueue,
    Journal,
    JournalError,
)
from effect.memory.storage import PreparedMemory


def main() raises:
    move_only_owners()
    var domain_capacity = PreparedTransactionCapacity(8, 8, 8, 8, 4)
    var memory = startup_memory(domain_capacity, 96, 4096)
    var buffers = PreparedMemory(24, 1024)
    var entries = PreparedMemory(8, 256)
    var domain = TransactionDomain.prepare(
        memory, memory, memory, memory, domain_capacity
    )
    var pool = PreparedTxValuePool[Int](memory.try_clone())
    var one = pool.store(1)
    var two = pool.store(2)
    var a = pool.store(11)
    var b = pool.store(22)
    var c = pool.store(33)
    var table = TxHashMap[Int, Int].new(domain)
    var insert = table.insert[Int](one, a, memory)
    var get = table.get[Int](one, memory)
    var remove = table.remove[Int](one, memory)
    var length = table.len[Int](memory)
    var initial = Journal(domain)
    var inserted = insert.evaluate(initial)
    assert_false(inserted^.take())
    var replaced = table.insert_now(initial, one, b)
    assert_equal(replaced.value().value(), 11)
    _ = replaced^
    var retrieved = get.evaluate(initial)
    var found = retrieved^.take()
    assert_equal(found.value().value(), 22)
    _ = found^
    assert_false(table.insert_now(initial, two, c))
    var count = length.evaluate(initial)
    assert_equal(count^.take(), 2)
    assert_true(initial.commit())
    _ = initial^
    var abandoned = Journal(domain)
    var removed = remove.evaluate(abandoned)
    var old = removed^.take()
    assert_equal(old.value().value(), 22)
    _ = old^
    _ = abandoned^
    var committed = Journal(domain)
    assert_equal(table.len_now(committed), 2)
    assert_equal(table.get_now(committed, 1).value().value(), 22)
    _ = committed^

    var set = TxHashSet[Int].new(domain)
    var include = set.insert[Int](one, memory)
    var contains = set.contains[Int](one, memory)
    var exclude = set.remove[Int](one, memory)
    var members = Journal(domain)
    var included = include.evaluate(members)
    assert_true(included^.take())
    assert_false(set.insert_now(members, one))
    var present = contains.evaluate(members)
    assert_true(present^.take())
    assert_true(members.commit())
    _ = members^
    var removing = Journal(domain)
    var excluded = exclude.evaluate(removing)
    assert_true(excluded^.take())
    assert_false(set.remove_now(removing, 1))
    assert_true(removing.commit())
    _ = removing^

    var priority = TxPriorityQueue[Int, Int].new(domain)
    var offer = priority.offer[Int](two, a, memory)
    var take = priority.take[Int](memory)
    var ordered = Journal(domain)
    var offered = offer.evaluate(ordered)
    offered^.take()
    priority.offer_now(ordered, one, b)
    priority.offer_now(ordered, two, c)
    assert_true(ordered.commit())
    _ = ordered^
    var draining = Journal(domain)
    var selected = take.evaluate(draining)
    var k, v = selected^.take()
    assert_equal(k.value(), 1)
    assert_equal(v.value(), 22)
    _ = k^
    _ = v^
    var second_key, second_value = priority.take_now(draining)
    assert_equal(second_key.value(), 2)
    assert_equal(second_value.value(), 11)
    _ = second_key^
    _ = second_value^
    var third_key, third_value = priority.take_now(draining)
    assert_equal(third_key.value(), 2)
    assert_equal(third_value.value(), 33)
    _ = third_key^
    _ = third_value^
    var retry = False
    try:
        _ = priority.take_now(draining)
    except error:
        retry = error.code == JournalError.Retry
    assert_true(retry)
    assert_true(draining.commit())
    _ = draining^
    _ = take^
    _ = offer^
    _ = priority^
    _ = exclude^
    _ = contains^
    _ = include^
    _ = set^
    _ = length^
    _ = remove^
    _ = get^
    _ = insert^
    _ = table^
    _ = one^
    _ = two^
    _ = a^
    _ = b^
    _ = c^
    _ = pool^
    _ = domain^
    assert_equal(memory.usage().active, 0)
    assert_equal(buffers.usage().active, 0)
    assert_equal(entries.usage().active, 0)
    print(
        "transactional keyed: replacement/rollback, set duplicate semantics,"
        " minimum priority with FIFO ties and empty retry passed"
    )


from std.hash import Hashable, Hasher
from std.builtin.comparable import Comparable
from effect.transactional.core import TxValue, require_tx_value


@fieldwise_init
struct Key(Comparable, Equatable, Hashable, Movable, TxValue):
    var rank: Int
    var identity: Int

    @staticmethod
    def audit_tx_value():
        require_tx_value[Int]()

    def __eq__(self, other: Self) -> Bool:
        return self.rank == other.rank

    def __lt__(self, other: Self) -> Bool:
        return self.rank < other.rank

    def __hash__(self, mut hasher: Some[Hasher]):
        self.rank.__hash__(hasher)


@fieldwise_init
struct Payload(Movable, TxValue):
    var number: Int

    @staticmethod
    def audit_tx_value():
        require_tx_value[Int]()


def move_only_owners() raises:
    comptime assert not conforms_to(Key, Copyable)
    comptime assert not conforms_to(Payload, Copyable)
    var memory = PreparedMemory(512, 8192)
    var domain = TransactionDomain.prepare(
        memory,
        memory,
        memory,
        memory,
        PreparedTransactionCapacity(4, 4, 4, 4, 4),
    )
    var keys = PreparedTxValuePool[Key](memory.try_clone())
    var values = PreparedTxValuePool[Payload](memory.try_clone())
    var first = keys.store(Key(1, 101))
    var equal = keys.store(Key(1, 202))
    var value = values.store(Payload(7))
    var replacement = values.store(Payload(9))
    var map = TxHashMap[Key, Payload].new(domain)
    var set = TxHashSet[Key].new(domain)
    var queue = TxPriorityQueue[Key, Payload].new(domain)
    var journal = Journal(domain)
    assert_false(map.insert_now(journal, first, value))
    var old = map.insert_now(journal, equal, replacement)
    assert_equal(old.value().value().number, 7)
    assert_equal(map.get_now(journal, first.value()).value().value().number, 9)
    assert_true(set.insert_now(journal, first))
    assert_false(set.insert_now(journal, equal))
    queue.offer_now(journal, first, value)
    queue.offer_now(journal, equal, replacement)
    var first_priority, first_value = queue.take_now(journal)
    assert_equal(first_priority.value().identity, 101)
    assert_equal(first_value.value().number, 7)
    var equal_priority, equal_value = queue.take_now(journal)
    assert_equal(equal_priority.value().identity, 101)
    assert_equal(equal_value.value().number, 9)
    assert_true(journal.commit())
