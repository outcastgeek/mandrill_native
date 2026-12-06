"""Ordinary domains enforce their selected cell bound without prepared quotas."""
from std.testing import assert_equal, assert_true, assert_false
from effect.transactional.core import (
    TransactionDomain,
    TxRef,
    Journal,
    JournalError,
    TransactionDomainError,
)
from effect.memory.storage import PreparedMemory


def reference(domain: TransactionDomain, number: Int) raises -> TxRef[Int]:
    var made = domain.reference(number)
    try:
        return made^.take()
    except:
        raise Error("ordinary reference refused")


def main() raises:
    var memory = PreparedMemory(128, 4096)
    var domain = TransactionDomain.new(3, memory)
    assert_false(domain.is_prepared())
    var first = reference(domain, 10)
    var second = reference(domain, 20)
    var third = reference(domain, 30)
    var refused = domain.reference(40)
    var limited = False
    try:
        _ = refused^.take()
    except error:
        limited = error.reason.code == TransactionDomainError.Capacity
    assert_true(limited)
    # More than one simultaneous journal/read/write is legal: these are not
    # bounded by an invented ordinary PreparedTransactionCapacity.
    var reading = Journal(domain)
    var current = first.read(reading)
    var updating = Journal(domain)
    first.write(updating, 11)
    second.write(updating, 21)
    third.write(updating, 31)
    assert_true(updating.commit())
    assert_equal(current.value(), 10)
    var stale = False
    try:
        _ = reading.commit()
    except error:
        stale = error.code == JournalError.Conflict
    assert_true(stale)
    _ = updating^
    _ = reading^
    var check = Journal(domain)
    var a = first.read(check)
    var b = second.read(check)
    var c = third.read(check)
    assert_equal(a.value(), 11)
    assert_equal(b.value(), 21)
    assert_equal(c.value(), 31)
    assert_false(check.commit())
