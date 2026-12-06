"""Two-account transfer and an expected business rejection in one journal."""
from effect.transactional import (
    TransactionDomain,
    TxRef,
    PreparedTxValue,
    PreparedTxValuePool,
    Journal,
    JournalError,
    Transaction,
    TransactionBody,
    TransactionContext,
    TransactionFailure,
    TransactionError,
    TransactionPolicy,
    HasTransactionDomain,
    read,
    write,
)
from effect.core.computation import Effect
from effect.memory.storage import PreparedMemory, MemoryError


@fieldwise_init
struct Receipt(Movable):
    var debited_balance: Int
    var credited_balance: Int


@fieldwise_init
struct Declined(Movable):
    comptime InsufficientBalance = 1
    comptime CreditLimit = 2
    var code: Int


@fieldwise_init
struct Environment(HasTransactionDomain):
    var storage: PreparedMemory
    var domain: TransactionDomain

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.storage

    def transaction_domain(ref self) -> ref[self] TransactionDomain:
        return self.domain


@fieldwise_init
struct Transfer(TransactionBody):
    comptime A = Receipt
    comptime E = Declined
    var debit: TxRef[Int]
    var credit: TxRef[Int]
    var amount: Int
    var credit_limit: Int
    var storage: PreparedMemory
    var values: PreparedTxValuePool[Int]

    def reading(
        self, reference: TxRef[Int]
    ) raises TransactionFailure[Declined] -> Transaction[
        PreparedTxValue[Int], Declined
    ]:
        try:
            return read[Int, Declined](reference, self.storage)
        except error:
            raise TransactionFailure[Declined].invalid(
                JournalError(JournalError.Memory, error^)
            )

    def writing(
        self, reference: TxRef[Int], value: Int
    ) raises TransactionFailure[Declined] -> Transaction[NoneType, Declined]:
        try:
            return write[Int, Declined](
                reference, self.values.store(value), self.storage
            )
        except error:
            raise TransactionFailure[Declined].invalid(
                JournalError(JournalError.Memory, error^)
            )

    def evaluate[
        origin: MutOrigin
    ](
        self, mut context: TransactionContext[Declined, origin]
    ) raises TransactionFailure[Declined] -> Receipt:
        var from_balance = context.bind(self.reading(self.debit))
        var into_balance = context.bind(self.reading(self.credit))
        if from_balance.value() < self.amount:
            raise TransactionFailure[Declined].failed(
                Declined(Declined.InsufficientBalance)
            )
        var next_debit = from_balance.value() - self.amount
        # This write is staged. A later expected failure discards it with the
        # rest of this attempt; it is not an independent partial transfer.
        context.bind(self.writing(self.debit, next_debit))
        var next_credit = into_balance.value() + self.amount
        if next_credit > self.credit_limit:
            raise TransactionFailure[Declined].failed(
                Declined(Declined.CreditLimit)
            )
        context.bind(self.writing(self.credit, next_credit))
        return Receipt(next_debit, next_credit)


def reference(domain: TransactionDomain, balance: Int) raises -> TxRef[Int]:
    var made = domain.reference(balance)
    try:
        return made^.take()
    except:
        raise Error("account cell admission failed")


def on_memory(error: MemoryError) -> TransactionError[Declined]:
    return .refused(error.copy())


def program(
    debit: TxRef[Int], credit: TxRef[Int], amount: Int, storage: PreparedMemory
) raises -> Transaction[Receipt, Declined]:
    var body = Transfer(
        debit.try_clone(),
        credit.try_clone(),
        amount,
        100,
        storage.try_clone(),
        PreparedTxValuePool[Int](storage.try_clone()),
    )
    return Transaction[Receipt, Declined].from_body(body^, storage)


def main() raises:
    # Ordinary cell capacity is selected independently of prepared journal
    # quotas. All account values and descriptions use this owning allocation.
    var storage = PreparedMemory(512, 8192)
    var domain = TransactionDomain.new(2, storage)
    var debit = reference(domain, 200)
    var credit = reference(domain, 10)
    var environment = Environment(storage.try_clone(), domain.try_clone())
    var policy: TransactionPolicy
    try:
        policy = TransactionPolicy.new(4)
    except:
        raise Error("invalid conflict policy")
    var transfer = program(debit, credit, 25, storage)
    var first = transfer.atomically[Environment, on_memory](policy, storage)
    # This example is compiled, not executed, while whole-goal execution is
    # deferred. These calls show the application's chosen evaluation boundary.
    var completed = first._unsafe_run_exit(environment)
    var receipt: Receipt
    try:
        receipt = completed^.take()
    except:
        raise Error("initial transfer failed")
    print(
        "Committed balances:", receipt.debited_balance, receipt.credited_balance
    )

    var over_limit = program(debit, credit, 80, storage)
    var second = over_limit.atomically[Environment, on_memory](policy, storage)
    var rejected = second._unsafe_run_exit(environment)
    var expected: Optional[TransactionError[Declined]] = None
    try:
        _ = rejected^.take()
    except cause:
        try:
            expected = cause^.take_expected()
        except:
            raise Error("transfer ended with a runtime cause")
    if not expected:
        raise Error("expected the credit-limit rejection")
    var failure = expected.take()
    if failure.code != TransactionError[Declined].Domain:
        raise Error("transfer ended with a non-domain transaction error")
    var declined = failure.domain.take()
    print("Declined transfer, reason:", declined.code)
    var snapshot = Journal(domain)
    var after_debit = debit.read(snapshot)
    var after_credit = credit.read(snapshot)
    print("Balances after rollback:", after_debit.value(), after_credit.value())
