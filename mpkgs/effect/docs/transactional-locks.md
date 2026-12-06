# Transactional reentrant locks

`TxReentrantLock.prepare(domain)` reserves its ownership cell in the selected
transaction domain. `TxExecutionId.from_stable` consumes a typed `StableKey` and
retains its exact canonical bytes. An execution ID represents the application's
logical owner across suspension and thread migration; the lock does not inspect
physical thread IDs.

`acquire(owner, construction)`, `release(owner, construction)`, and
`held_by[E](owner, construction)` construct reusable transactions with selected
R-backed descriptions. Their `_now` counterparts use the supplied `Journal`
directly. They read and stage ownership in that same journal; they do not create
a second lock runtime or commit independently of the surrounding transaction.

An unowned lock can be acquired, and the same execution ID can reenter it. Each
acquire adds one checked native-width depth. A different owner requests
`journal.retry()` after observing the ownership cell. The canonical transaction
runner registers that observation and resumes when a relevant committed change
permits another attempt. This is the existing transactional retry mechanism,
not a separate FIFO lock scheduler.

Release requires the recorded owner. It decrements the staged depth and clears
ownership only at zero. The closed `TxLockError` alternatives are `NotHeld`,
`WrongOwner`, and `DepthExhausted`; inspect them with `code()`, or construct them
with the corresponding named factories. Journal/domain, conflict, interruption,
and memory failures remain separate from these ownership errors. `held_by`
reports the journal-visible owner, including earlier staged writes in the same
attempt.

A successful journal commit publishes the staged transition and wakes relevant
retry observations. Discarding or abandoning an uncommitted journal leaves the
lock unchanged. Acquiring a lock therefore has the same atomicity and rollback
semantics as other cells used by that transaction.

The [lock consumer](../tests/transactional/lock.mojo) instantiates stable logical
owners, reentry, ownership inspection, contention retry, wrong-owner fencing,
rollback, and final release through the actual journal engine. It has compile/link
evidence at `-O1`; its assertions have not been executed. Test, example, harness,
and emitted-binary execution remains deferred while the whole-plan source gate
is closed.

`acquire_scoped` delegates to the canonical transaction helper. Pass the parent
`SharedScope[TransactionError[TxLockError]]`, owner, transaction policy, and
selected `EffectConstruction`; an explicit `PreparedCleanupConfig` is optional.
The shared helper reserves release-journal storage before acquisition and
registers the release obligation before publishing `ResourceValue[NoneType]`.
Release uses protected scope cleanup and the same transaction domain. The lock
adds no separate scope or finalization engine. Execution IDs also support
byte-based equality, ordering, and hashing without changing their identity
representation.

The same consumer now includes a concrete scoped entrypoint using an actual
`HasTransactionDomain` environment. Its current unscoped and scoped source
specializations both compiled and linked at `-O1`; neither was executed.
