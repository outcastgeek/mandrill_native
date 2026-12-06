from std.testing import assert_equal, assert_true, assert_false
from effect.transactional import (
    TransactionDomain,
    TxRef,
    Journal,
    JournalError,
    Transaction,
    TransactionError,
    TransactionPolicy,
    HasTransactionDomain,
    atomically,
    PreparedTransactionCapacity,
)
from effect.core.outcome import (
    Outcome,
    FailurePolicy,
    FailureReason,
    Refusal,
    Defect,
    ProviderFailure,
    Finalization,
)
from effect.core.computation import _GraphState
from effect.memory.storage import PreparedMemory, MemoryError
from effect.runtime.poll import RunContext
from effect.runtime.async_run import start_effect
from journal import reference, startup_memory


@fieldwise_init
struct Environment(HasTransactionDomain):
    var frames: PreparedMemory
    var domain: TransactionDomain

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames

    def transaction_domain(ref self) -> ref[self] TransactionDomain:
        return self.domain


struct Policy(FailurePolicy):
    comptime E = TransactionError[Int]

    def __init__(out self):
        pass

    def refusal(self, var reason: Refusal) -> Self.E:
        return Self.E.refused(
            MemoryError(
                reason.code, reason.requested_bytes, reason.available_bytes
            )
        )

    def interruption(self) -> Self.E:
        return Self.E.cancelled()

    def defect(self, var reason: Defect) -> Self.E:
        return Self.E.missing_cell()

    def provider_failure(self, reason: ProviderFailure) -> Self.E:
        return Self.E.wrong_value_type()

    def finalization(self, var reason: Finalization[Self.E]) -> Self.E:
        return Self.E.conflict_limit()


def checked_policy(value: Int) raises -> TransactionPolicy:
    try:
        return TransactionPolicy.new(value)
    except:
        raise Error("positive transaction policy")


def on_memory(error: MemoryError) -> TransactionError[Int]:
    return TransactionError[Int].refused(error.copy())


@fieldwise_init
struct Transfer(Movable):
    var first: TxRef[Int]
    var second: TxRef[Int]
    var fail: Bool


def transfer(
    capture: Transfer, mut journal: Journal
) raises JournalError -> Outcome[Int, Int]:
    var first = capture.first.read(journal)
    var second = capture.second.read(journal)
    var total = first.value() + second.value()
    capture.first.write(journal, first.value() - 2)
    capture.second.write(journal, second.value() + 2)
    if capture.fail:
        return Outcome[Int, Int].failure(7)
    return Outcome[Int, Int].success(total)


def awaiting(
    reference: TxRef[Int], mut journal: Journal
) raises JournalError -> Outcome[Int, Int]:
    var value = reference.read(journal)
    if value.value() == 0:
        journal.retry()
    return Outcome[Int, Int].success(value.value())


def retry_without_reads(
    unused: NoneType, mut journal: Journal
) raises JournalError -> Outcome[Int, Int]:
    journal.retry()
    return Outcome[Int, Int].success(0)


def increment(var value: Int) -> Int:
    return value + 1


def main() raises:
    var domain_capacity = PreparedTransactionCapacity(16, 8, 8, 8, 4)
    var frames = startup_memory(domain_capacity, 96, 4096)
    var domain = TransactionDomain.prepare(
        frames, frames, frames, frames, domain_capacity
    )
    var env = Environment(frames.try_clone(), domain.try_clone())
    var construction = PreparedMemory(24, 4096)
    var first = reference(domain, 10)
    var second = reference(domain, 20)
    var rejected = Transaction[Int, Int].from_body[Transfer, transfer](
        Transfer(first.try_clone(), second.try_clone(), True), construction
    )
    var rollback = atomically[Int, Int, Environment, on_memory](
        rejected, checked_policy(2), construction
    )
    var code = -1
    try:
        _ = rollback.run(env, Policy()).take()
    except error:
        code = error.code
        assert_equal(error.domain.value(), 7)
    assert_equal(code, TransactionError[Int].Domain)
    assert_equal(domain.epoch(), 0)
    var successful = Transaction[Int, Int].from_body[Transfer, transfer](
        Transfer(first.try_clone(), second.try_clone(), False), construction
    )
    var mapped = successful.map[Int, increment](construction)
    var commit = atomically[Int, Int, Environment, on_memory](
        mapped, checked_policy(2), construction
    )
    assert_equal(commit.run(env, Policy()).take(), 31)
    assert_equal(domain.epoch(), 1)
    var journal = Journal(domain)
    var a = first.read(journal)
    var b = second.read(journal)
    assert_equal(a.value(), 8)
    assert_equal(b.value(), 22)
    _ = a^
    _ = b^
    _ = journal^

    var observed = reference(domain, 0)
    var waiting = Transaction[Int, Int].from_body[TxRef[Int], awaiting](
        observed.try_clone(), construction
    )
    var atomic_wait = atomically[Int, Int, Environment, on_memory](
        waiting, checked_policy(2), construction
    )
    var state = _GraphState[Int, TransactionError[Int], Environment]()
    var context = RunContext()
    assert_false(Bool(state._unsafe_poll(atomic_wait, env, context)))
    assert_false(Bool(state._unsafe_poll(atomic_wait, env, context)))
    var writer = Journal(domain)
    observed.write(writer, 5)
    assert_true(writer.commit())
    _ = writer^
    assert_false(Bool(state._unsafe_poll(atomic_wait, env, context)))
    var ready = state._unsafe_poll(atomic_wait, env, context)
    assert_true(Bool(ready))
    var completed = ready.take()
    var number: Int
    try:
        number = completed^.take()
    except error:
        _ = error^
        raise Error("retry did not produce its observed value")
    assert_equal(number, 5)
    _ = state^

    var invalid = Transaction[Int, Int].from_body[
        NoneType, retry_without_reads
    ](None, construction)
    var bad_wait = atomically[Int, Int, Environment, on_memory](
        invalid, checked_policy(1), construction
    )
    try:
        _ = bad_wait.run(env, Policy()).take()
    except error:
        code = error.code
    assert_equal(code, TransactionError[Int].RetryWithoutReads)

    _ = rollback^
    _ = commit^
    _ = atomic_wait^
    _ = bad_wait^
    _ = rejected^
    _ = successful^
    _ = mapped^
    _ = waiting^
    _ = invalid^
    _ = first^
    _ = second^
    _ = observed^
    _ = domain^
    _ = env^
    assert_equal(frames.usage().active, 0)
    print(
        "atomic Effect: typed rollback, multi-cell commit, mapped value,"
        " observed retry and no-read rejection passed"
    )
