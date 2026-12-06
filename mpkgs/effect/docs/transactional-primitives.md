# Transactional permits and one-shot values

`TxSemaphore` and `TxDeferred[T]` read and write the same optimistic `Journal`
as other transactions. They introduce no separate wait loop, scheduler or
semaphore runtime. A transaction that retries observes its cells through that
journal; atomic execution uses the existing transaction-domain retry machinery.

`TxSemaphore.new(domain, permits)` selects the domain's actual cell and value
storage. Zero initial availability is valid. `available[E](construction)` returns
a transaction reading the unsigned count. `TxPermits(UInt(...))` checks the
nonzero acquisition/release precondition before constructing a transaction. It
accepts the full `UInt` range, corresponding to Rust's `NonZeroUsize`, and raises
`TxPermitsError` for zero. The existing unsigned overloads remain checked
compatibility adapters.

`acquire[E](permits, construction)` reads the count and retries if insufficient
permits are available; otherwise it stages the subtraction in the journal.
`release(permits, construction)` stages a checked addition or returns the sole
expected `TxSemaphoreError.Overflow` case. Overflow does not write a wrapped or
saturated count. Dropping an uncommitted journal discards a staged acquisition or
release along with its other writes.

`acquire_scoped[R](scope, permits, policy, construction, cleanup=None)` delegates
to the canonical transaction resource path. The scope owns the permit from
successful acquisition through its final transactional release, including
cancellation racing the acquisition commit. The existing release journal and
scope registration are admitted before acquisition runs. The optional explicit
cleanup configuration uses that same resource engine; the semaphore adds no
separate release scheduler or environment copy.

`TxDeferred[T].new(domain)` starts incomplete. `T` needs the immutable `TxValue`
evidence used by all transaction values; it does not need `Copyable`.
`complete[E](prepared_value, construction)` returns a transaction whose first
completion stages the supplied immutable owner and returns true. A later
completion returns false without replacing it. `await_value[E](construction)`
retries while incomplete and otherwise returns a retained `PreparedTxValue[T]`.
An observer can retain that value after the deferred handle and its original
publisher have been dropped. A completion discarded with an uncommitted journal
never becomes the completed value.

The primitive consumer source compiled and linked at `-O1` (PASS30634), covering
rollback, commit, insufficient-permit
retry, overflow, nonzero-count validation, one-shot completion and an immutable
move-only deferred payload. These are compiler-specialized source checks, not
reported runtime observations. Test, example and emitted-binary execution remains
deferred across the whole implementation goal.

The concrete `scoped_semaphore` entrypoint in that same consumer compiled and
linked at `-O1` (PASS77538), specializing the semaphore adapter, actual scoped
transaction acquisition/release path and original move-only environment. This
is compilation evidence, not an observed scope-close or cancellation result.
