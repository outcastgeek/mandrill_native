from journal import startup_memory
from std.testing import assert_equal, assert_true
from effect.transactional.transaction import (
    Transaction,
    TransactionBody,
    TransactionContext,
    TransactionFailure,
    TransactionError,
    TransactionPolicy,
    HasTransactionDomain,
    atomically_in,
)
from effect.transactional.core import (
    TransactionDomain,
    PreparedTransactionCapacity,
    Journal,
    JournalError,
)
from effect.memory.storage import PreparedMemory, MemoryError
from effect.core.outcome import Outcome


def checked_policy(value: Int) raises -> TransactionPolicy:
    try:
        return TransactionPolicy.new(value)
    except:
        raise Error("positive transaction policy")


@fieldwise_init
struct Number(Movable):
    var value: Int


@fieldwise_init
struct Expected(Movable):
    var value: Int


@fieldwise_init
struct Other(Movable):
    var value: Int


@fieldwise_init
struct Environment(HasTransactionDomain):
    var controls: PreparedMemory
    var domain: TransactionDomain

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.controls

    def transaction_domain(ref self) -> ref[self] TransactionDomain:
        return self.domain


def on_memory(error: MemoryError) -> TransactionError[Expected]:
    return .refused(error.copy())


def initial(
    value: Int, mut journal: Journal
) raises JournalError -> Outcome[Number, Expected]:
    journal.checkpoint()
    return .success(Number(value))


def doubled(var value: Number) -> Number:
    return Number(value.value * 2)


def mapped_error(var error: Expected) -> Other:
    return Other(error.value + 1)


def add(offset: Int, var value: Number) -> Number:
    return Number(value.value + offset)


def add_error(offset: Int, var error: Expected) -> Other:
    return Other(error.value + offset)


def next_value(
    controls: PreparedMemory, var value: Number
) raises JournalError -> Transaction[Number, Expected]:
    try:
        return Transaction[Number, Expected].from_body[Int, initial](
            value.value + 1, controls
        )
    except error:
        raise JournalError(JournalError.Memory, error^)


def failed(
    unused: NoneType, mut journal: Journal
) raises JournalError -> Outcome[Number, Expected]:
    return .failure(Expected(7))


@fieldwise_init
struct Body(TransactionBody):
    comptime A = Number
    comptime E = Expected
    var first: Transaction[Number, Expected]
    var second: Transaction[Number, Expected]

    def evaluate[
        origin: MutOrigin
    ](
        self, mut context: TransactionContext[Self.E, origin]
    ) raises TransactionFailure[Self.E] -> Self.A:
        var first = context.bind(self.first)
        context.checkpoint()
        var second = context.bind(self.second)
        return Number(first.value + second.value)


def main() raises:
    var domain_capacity = PreparedTransactionCapacity(8, 8, 8, 8, 8)
    var memory = startup_memory(domain_capacity, 48, 4096)
    var domain = TransactionDomain.prepare(
        memory, memory, memory, memory, domain_capacity
    )
    var source = Transaction[Number, Expected].from_body[Int, initial](
        4, memory
    )
    var mapped = source.map[Number, doubled](memory)
    var captured = mapped.map_with[Int, Number, add](3, memory)
    var dependent = captured.flat_map_with[PreparedMemory, Number, next_value](
        memory.try_clone(), memory
    )
    var waiting = Transaction[Number, Expected].retry(memory)
    var alternative = waiting.or_else(mapped, memory)
    var program = Transaction[Number, Expected].from_body(
        Body(source.try_clone(), alternative.try_clone()), memory
    )
    # Construct both cold recipes; only source compilation/linking is permitted
    # during the implementation gate, and these descriptions do no journal I/O.
    var atomic = program.atomically[Environment, on_memory](
        checked_policy(4), memory
    )
    var selected_atomic = atomically_in[
        Number, Expected, Environment, on_memory
    ](program, domain, checked_policy(4), memory)
    var journal = Journal(domain)
    var result = program.evaluate(journal)
    var total = 0
    try:
        total = result^.take().value
    except error:
        total = -error.value
    assert_equal(total, 12)
    var dependent_result = dependent.evaluate(journal)
    var dependent_total: Int
    try:
        dependent_total = dependent_result^.take().value
    except error:
        dependent_total = -error.value
    assert_equal(dependent_total, 12)
    var failure = Transaction[Number, Expected].from_body[NoneType, failed](
        None, memory
    )
    var transformed = failure.map_error[Other, mapped_error](memory)
    var captured_error = failure.map_error_with[Int, Other, add_error](
        2, memory
    )
    var captured_outcome = captured_error.evaluate(journal)
    var captured_observed: Int
    try:
        _ = captured_outcome^.take()
        captured_observed = 0
    except error:
        captured_observed = error.value
    assert_equal(captured_observed, 9)
    var outcome = transformed.evaluate(journal)
    var observed = 0
    try:
        _ = outcome^.take()
    except error:
        observed = error.value
    assert_equal(observed, 8)
    var failed_body = Transaction[Number, Expected].from_context_body(
        Body(failure.try_clone(), source.try_clone()), memory
    )
    var body_outcome = failed_body.evaluate(journal)
    var stopped = False
    try:
        _ = body_outcome^.take()
    except error:
        stopped = error.value == 7
    assert_true(stopped)
