# Scoped sinks and prepared folds

The functional reference is the current `crates/effect/src/sink.rs` and
`sink/prepared.rs` at revision `41818eeb0383b601f06a63f1ebec79febf1f88c9`.
Ordinary sinks return cold Effects over scoped readers. Prepared folds instead
borrow an existing prepared source and retain their accumulator in a reusable
physical slot. These are distinct public workflows.

`Sink[A,B,E,R].new[C,consume](capture, construction)` stores an owning reusable C
and a matching thin consumer callback. The callback borrows C, consumes one
`StreamReader[A,E,R]`, and returns `Effect[B,E,R]`. `from_factory` is the same
typed construction path. Construction checks A, B, E, R and C before erasing the
capture; it invokes no consumer or stream factory. `try_clone` retains that same
owner fallibly; `clone` retains an exact refusal if retaining it fails.

`sink.run(storage, execution, stream)` returns `Effect[B,E,R]`. Each run uses a
fresh scope from `PreparedScopedExecution[E]`, opens the stream in that scope,
and invokes the consumer only after opening succeeds. The consumer's result
waits for scope cleanup. A stream factory must register its owned releases in
the supplied scope, as in Rust's scoped stream model; merely possessing a reader
is not a substitute for registering its resource ownership. Reusing a sink
shares its checked capture and does not reuse a previous reader or accumulator.

`fold_sink[A,B,E,R,C,initial,step](capture, construction)` supplies the reusable
effectful fold consumer. `initial` borrows C and returns a fresh B only when the
consumer Effect executes. `step` borrows C, consumes B and one A, and returns
`Effect[B,E,R]` using the supplied construction policy. Each child Effect settles
before the next item is taken. A retained chunk drains in order before another
pull; an empty `Chunk.Values` continues pulling, while `Chunk.End` returns the
accumulator. A step failure stops consumption and the enclosing run still closes
its scope. The existing iteration kernel drives the sequence; no nested executor
or synchronous child run is introduced.

`collect_sink[A,E,R](limit, construction)` returns a sink producing owning
`PreparedValues[A]`. `Some(n)` accepts at most n items: an empty source succeeds
at zero, and the first item beyond the limit produces
`StreamCollectionLimitExceeded` as a defect. This is collection, not early take;
it must pull that extra item to detect overflow. Negative limits produce an
InvalidRange construction refusal. `None` imposes no arbitrary item quota:
output grows geometrically through the executing R's prepared memory, subject to
real capacity and checked arithmetic. Physical growth refusal retains its
structured refusal channel. Holding the result retains its actual backing.

`for_each_sink[A,E,R,C,consume](capture, construction)` is the unit accumulator
variant. Its callback consumes one item and returns `Effect[NoneType,E,R]`;
each callback finishes before the next starts, and failure preserves normal
scoped cleanup. All three builders retain reusable owned capture descriptions;
the move-only per-run accumulator and items are consumed only by that run.

`PreparedFoldPool[S].prepare(plan, folds)` prepares empty optional accumulator
cells. The Region overload consumes an explicitly selected region instead.
`layout()` describes the actual optional-S cell; `storage_bytes(folds, alignment)`
uses the prepared-memory sizing path for its physical slots and metadata.
Captured pointees and a callback's transitive working set are not inferred from
S's size. `try_clone` shares the prepared pool; `usage` reports that pool.

`fold_prepared_stream(source, pool, context, initial, step, on_capacity)` builds
a cold borrowed awaitable. It is an ordinary function returning that awaitable,
not a native async function call. Bind it before awaiting and destroy it when
finished to end its source/context/pool borrows:

```mojo
var folding = fold_prepared_stream(source, pool, context, initial^, step, on_capacity)
var result = __await folding
_ = folding^
```

The awaitable retains pointers with the exact named origins of its borrowed
source, RunContext and pool, and owns its callbacks. It provides no unsafe
ownership-audit bypass for storing those borrows in an Effect. Creating it does
not check out accumulator storage or call the initializer. Its first poll checks
out a physical accumulator slot before initialization or source work. An occupied
pool returns the caller-mapped expected error without advancing or closing the
source, so that source can be retried after a slot returns and the first
awaitable's borrows end.

Each step receives mutable S and one owned item, and returns full
`Exit[NoneType,P.Error]`. Steps run in source order. Source or step failures keep
their structured reason; a step failure releases the accumulator and leaves
source retirement to its caller. Dropping a pending borrowed awaitable also
leaves source ownership with its caller. Awaiting an already consumed result
returns the typed `FiberOutcomeConsumed` defect rather than driving it again.

A successful `PreparedFoldValue[S]` owns that exact pool lease. `value` borrows S
with the owner's origin; `with_value` supplies a borrowed callback input;
`into_value` moves S out, empties the cell, and returns its lease. Destruction
also clears S before the cell becomes reusable. Holding a returned value thus
continues to occupy pool capacity, independently of the source owner.

The prepared awaitable's inline `__await__` awaits an armed RunContext wake or
uses the existing scheduled suspension fallback, matching the existing native
suspension boundary. It introduces no task, executor, allocation or extra error
channel for driving the fold. Its source is the
existing Mojo singleton prepared-pull protocol: successful end already waits
for that source's close. Rust's prepared interface instead returns admitted
chunks and has no explicit close method. The Mojo fold consumes items serially
through its existing source protocol rather than claiming to implement a second
Rust batch representation. The older `fold_stream` remains a separate cold
Effect builder that owns source/accumulator retirement and permits early stop.

Current work is implementation and compile-only qualification. Source fixtures
express refusal/retry, order, output retention and cleanup assertions; runtime
execution remains deferred by the whole-plan gate. Compilation checks concrete
generic consumers and ownership roles, but cannot establish runtime progress,
retirement order or allocation routing.
