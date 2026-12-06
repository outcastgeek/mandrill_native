# Transactions

`Transaction[A, E]` owns a reusable description evaluated against one optimistic
journal. `atomically` selects the domain through `R.transaction_domain()` and
runtime storage through `R.memory()`; those memory regions may be disjoint.
`atomically_in` selects the supplied domain explicitly. The domain owns cell
identities, committed versions, the commit gate and observed-cell retry
registrations. Atomic execution uses the existing Effect/runtime machinery.

Reads retain immutable committed or staged snapshots. Writes remain local until
commit validates the observed versions and preflights the writes. Expected
failure, interruption, conflict and abandoned journals retire their staged
values. A conflict starts a fresh attempt according to the checked
`TransactionPolicy`. Retry requires an observed cell and parks on the domain's
native wake list; an unrelated commit can recheck and rearm without evaluating
the body again.

## Synchronous transaction bodies

A custom `TransactionBody` declares its owned `A` and `E` types and implements
`evaluate[origin](self, mut TransactionContext[E, origin]) raises
TransactionFailure[E] -> A`. `Transaction.from_body(body, construction)` and
`from_context_body` build the reusable description. The context borrows only the
current journal attempt; `context.bind` accepts a `Transaction` and returns its
typed result. It does not accept an ordinary `Effect` or an asynchronous body.
Expected failure, retry, conflict and invalid-journal decisions retain their
respective typed channels.

The existing raw journal callback overload of `from_body` remains available.
`map`, `map_error`, `flat_map`, `or_else` and the captured composition helpers use
the same journal. `for_each` owns its capture and rebuilds owned inputs for each
evaluation; its item type need not be copyable. A failure, retry, conflict or
invalid-journal decision stops that attempt.

## Values, memory and prepared execution

`TxValue` is an explicit immutability obligation. Owning storage alone does not
prove that aliases cannot mutate a value. Builtin immutable scalar values are
accepted directly; custom implementations audit their fields through
`audit_tx_value`. `PreparedTxValue[T]` retains an immutable owning alias without
requiring an application payload copy.

`TransactionDomain.new(capacity, memory)` selects the ordinary domain: its cell
bound applies while journal metadata grows from selected memory. The prepared
constructor selects `PreparedTransactionCapacity` and actual physical backing
for cells, reads, writes, concurrent journals and retry registrations. Those
prepared limits do not become hidden limits on the ordinary domain. Prepared
replacement values retain their originating pool, including a pool in another
selected region. An update admits its replacement and journal write capacity
before invoking the transform. See [memory and prepared references](transactional-memory.md).

## Transactional families and scoped ownership

| Family | Composition and guide |
|---|---|
| `TxRef`, `PreparedTxRef` | Immutable snapshots and staged replacement in the same journal; [memory and prepared references](transactional-memory.md) |
| `TxQueue`, `PreparedTxQueue`, `TxChunk` | Ordered owning snapshots; prepared queue entries retain their actual inventory |
| `TxHashMap`, `TxHashSet`, `TxPriorityQueue` | Admitted keyed storage; minimum-priority ordering preserves FIFO order for equal priorities |
| `TxSemaphore`, `TxDeferred` | Transactional permits and one-shot values; [permits and Deferred](transactional-primitives.md) |
| `TxReentrantLock` | Logical execution-owner identity and recursive ownership; [reentrant locks](transactional-locks.md) |
| `TxSubscriptionRef`, `TxSubscription` | Committed snapshots, shared clone cursors, coalesced changes and scoped stream ownership |
| `TxPubSub`, `TxPubSubSubscription` | Bounded committed sequences, independent subscriptions, shared aliases and lag recovery; [transactional publications](transactional-pubsub.md) |

Scoped semaphore and lock acquisitions register release with the existing scope
resource machinery. Release performs the corresponding transaction; it does not
copy an application environment or introduce another semaphore, lock or scope
runtime. Subscription and publication streams use the existing scoped Stream
adapter and dispose their subscription on close. Publication and change waiters
observe committed state and use the same domain wake registrations.

## Source consumers and execution status

`examples/transactional_transfer.mojo` is the standalone synchronous-body example:
it describes a two-account transfer and an expected business rejection in one
journal. Its configured `-O1` compilation/link result is PASS96488. The pub/sub
consumer's ordinary-domain scoped stream and prepared multi-subscriber source
compiled and linked at `-O1`, PASS53117.

The positive consumers under `tests/transactional/` contain assertions for
commit/rollback, typed failures, composition, observed retries, disposal,
disjoint-region ownership, prepared backing, ordering and retirement. These
assertions are source checks prepared for later execution; compiler results do
not establish that they have run. `context_effect_rejected.mojo` remains an
intentional compiler-rejection source outside the positive build aggregate.

`build-transactional` aggregates the granular `build-transactional-*` fixture
builds and `build-example-transactional-transfer`. Each target depends on
`package`, compiles at `-O1` against `dist/mojo`, and emits an artifact without
launching it. The fixture targets include `tests/transactional` for their existing
sibling helpers. No test, example, compiler harness or produced binary is executed
by these registrations. Runtime execution remains deferred until the whole
implementation goal's production, test and example source is in place.
