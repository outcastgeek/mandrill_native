"""Prepared immutable frames through the ordinary transaction commit protocol."""
from std.testing import assert_equal, assert_true, assert_false
from effect.transactional import (
    TransactionDomain,
    PreparedTransactionCapacity,
    PreparedTxValuePool,
    Journal,
    TxValue,
)
from effect.transactional.prepared_ref import PreparedTxRef
from effect.core.outcome import Outcome
from effect.memory.storage import PreparedMemory


@fieldwise_init
struct Payload(Movable, TxValue):
    var number: Int

    @staticmethod
    def audit_tx_value():
        pass


def increment(current: Payload) -> Outcome[Tuple[Payload, Int], Int]:
    return .success(Tuple(Payload(current.number + 1), current.number))


def main() raises:
    var memory = PreparedMemory(256, 65536)
    var domain = TransactionDomain.prepare(
        memory,
        memory,
        memory,
        memory,
        PreparedTransactionCapacity(4, 4, 4, 4, 2),
    )
    var pool = PreparedTxValuePool[Payload].prepare(memory, 3)
    var made = PreparedTxRef[Payload].prepare_in(domain, pool, Payload(10))
    var reference: PreparedTxRef[Payload]
    try:
        reference = made^.take()
    except:
        raise Error("prepared reference construction")
    var reader = reference.read[Int](memory)
    var first = Journal(domain)
    var read = reader.evaluate(first)
    var retained = read^.take()
    assert_equal(retained.value().number, 10)
    assert_false(first.commit())

    # The source accepts immutable prepared values from a different pool.
    var other_pool = PreparedTxValuePool[Payload].prepare(memory, 1)
    var other = other_pool.store(Payload(20))
    var write = reference.write[Int](other, memory)
    var second = Journal(domain)
    _ = write.evaluate(second)^.take()
    assert_true(second.commit())
    assert_equal(retained.value().number, 10)
    var third = Journal(domain)
    var updated = reference.update[Int, Int, increment](memory)
    var result = updated.evaluate(third)
    assert_equal(result^.take(), 20)
    assert_true(third.commit())
    var version, current = reference.inspect_committed()
    assert_equal(version, UInt64(2))
    assert_equal(current.value().number, 21)

    var ordinary = TransactionDomain.new(1, memory)
    var incompatible = PreparedTxRef[Payload].prepare_in(
        ordinary, pool, Payload(30)
    )
    assert_true(incompatible.is_failure())
