# Reactive state sources

`ReactiveStateSource` separates `Snapshot`, `ReadError`, and `StreamError`.
Its `Environment` is a type parameter, never an environment retained by the
source. `AtomRefSource[A,R]` supplies the corresponding view of an `AtomRef[A]`.
The read recipe and change-stream recipe retain their own selected construction
memory and failure policies.

`EffectStreamSource.new(read, changes, controls)` owns two checked factory
captures in `controls`. Construction evaluates neither factory. `read()` asks the
read factory for an Effect; `changes()` asks the stream factory for its already
assembled Stream. The contract overload `changes(construction, cleanup)` does
not replace that factory's authority. Reading and then subscribing is not an
atomic observation: a producer promising an initial snapshot must subscribe and
obtain that snapshot within its stream opener's own boundary.

The cold `Stream[A,E,R]` uses the existing Effect interpreter. Its typed
`EffectStreamReader` owns cursor and service handles; it does not own or borrow an
escaping `R`. `read(construction)` returns an `Effect[Chunk[A],E,R]`, so the
interpreter supplies the actual environment separately for every pull. `Chunk.one`
emits one item, `Chunk.values` emits admitted values, and `Chunk.end` terminates.
An empty values chunk does not terminate the stream.

`Stream.from_effect_factory[Reader,Capture,make](capture, construction)` admits
its checked factory owner. `open(scope)` remains cold and reusable: every
execution creates independent reader state. Before invoking the factory, the
adapter admits reader storage and the reusable pull/close recipes. The factory
receives the actual `SharedScope[E]`; it registers subscriptions and other
resources there through the existing scope resource adapters before exposing its
reader. The factory owns this scoped release boundary, matching the underlying
Stream factory contract. `StreamReader.pull()` and `close()` return lazy Effects.
All physical admission failures retain their original construction mapper.

See `examples/reactivity_source_workflow.mojo` for a source with different read
and stream errors. Its main builds descriptions; it does not execute them.

Derived `AtomSource[A,E,R]` reads `PayloadView[AsyncResult[A,AtomError[E]]]`;
its change stream still fails with `PubSubError`, independently of evaluator
failures stored in that status value. Atom and AtomRef source views forward to
the same SubscriptionRef stream boundary. Ordinary subscriptions retain the
initial snapshot result while opening; prepared subscriptions retain the snapshot
and clone its view on the first pull, leaving that first pull retryable if the
checked clone is refused. Later lag is a typed PubSub error so a consumer can
resnapshot instead of mistaking dropped changes for a complete history.

`Atom.observe(scope, construction)` requires `HasTaskSpawner`, the canonical
`runtime.shared_fork` alias of `HasTaskEnvironment` and `HasMAXTaskProvider`.
`HasTaskEnvironment` supplies an owning child
service context through `task_environment()`; it does not require that R is
Copyable or automatically clone an arbitrary environment. The MAX provider and
canonical scope engine admit the worker and child before requesting this context.
The observation first registers its invalidation subscription, then starts a
scope-owned driver. The driver performs initial refresh, refreshes on relevant
current dependencies or lag, and finishes on subscription end. Scope closure
cancels and joins accepted driver work and releases the subscription through the
existing native scope machinery. The selected provider must supply its supported
native Effect callback route; this adapter does not add a task executor.

`TxSubscriptionSource[A,R]` is the corresponding view of `TxSubscriptionRef[A]`.
Its snapshot is `PreparedTxValue[A]`, and both error roles are
`TxSubscriptionError`. Its change stream uses the supplied construction and
cleanup configuration. Cursor disposal is registered in the caller scope.
Opening invokes the existing atomic committed
version/value subscription; the first pull transfers that initial value and
later pulls use the existing native transaction-version waiter. Scope release
disposes the same subscription and wakes its outstanding waiters. No transaction
interpreter or separate notification queue is introduced.

Resource-backed source openers pass their selected `PreparedCleanupConfig` into
the canonical scoped acquisition adapter. The adapter reserves its real cleanup
ledger before acquisition. Acquisition failures pass through unchanged; after
acquisition, failed registration and driver-loss cleanup use that bounded ledger
and preserve the original primary. Once registration succeeds, the caller scope
owns the release and its report. `SubscriptionRefMemory` retains both recipe and
PubSub cleanup authority; prepared streams select those stored owners, while
ordinary streams use the supplied fallback construction and cleanup configuration.
