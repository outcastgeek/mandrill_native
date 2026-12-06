# Runtime-length bounded traversal

The reference is the current `crates/effect/src/parallel.rs` traversal APIs,
source tickets, coordinator, worker admission and join paths at revision
`41818eeb0383b601f06a63f1ebec79febf1f88c9`. The Mojo API is in
`effect.runtime.traversal.api` and uses the existing scoped MAX task provider.

These functions accept runtime-length collections. Input length N is not a
compile-time array extent. `PositiveWidth(value)` validates the positive runtime
worker bound and raises `InvalidWidth` for zero or negative values. At most
`min(N,width)` jobs are independently active. Empty input returns an empty owning
result without launching workers. All results have type
`Effect[PreparedValues[A],E,R]` and preserve input index order, even when workers
finish in another order. Input, A and E need no Clone conformance. A bound larger
than the selected MAX provider's lane count queues admitted launch records;
claiming an available lane precedes reserving that job's input index. Temporary
lane occupancy does not itself reject the traversal. Closed or otherwise refused
providers still report their typed failure.

Each API takes `EffectConstruction[E,R]`, `PreparedScopedExecution[E]`, and the
checked width before its inputs. R supplies `HasMemory` and
`HasMAXTaskProvider` and is Deinitable; the compile-time `project` role explicitly
constructs each child's owning R from the parent R and may raise `MemoryError`.
Selected execution work and the projected child's memory must share an
allocation root, as required by the existing MAX child-start path. Distinct
partitions of that root are allowed; unrelated roots return typed
`MemoryError.InvalidLayout` rather than launching the child.

| Entry point | Input ownership and factory role |
| --- | --- |
| `all_concurrent` | Consumes `PreparedValues[Effect[A,E,R]]`, shares that description collection once and selects descriptions by ticket. |
| `all_concurrent_shared` | Consumes a retaining `SharedSlot` handle to an existing description collection; does not copy its elements into a second collection. |
| `for_each_concurrent` | Consumes `PreparedValues[T]` and owned capture C, shares inputs once, and borrows T when invoking its transform. |
| `for_each_concurrent_shared` | Retains an existing `SharedSlot[PreparedValues[T]]` allocation and owned capture C; transform borrows both C and the selected T. |
| `for_each_concurrent_queue` | Consumes a declared count, an `EffectIterator`, and capture C. Reservation removes one owned item for the worker transform. |

Both program-collection variants retain the actual immutable collection owner
and selected index. A program view drives that description through the existing
`_GraphState`; it does not copy the collection, promote/mutate its recipes, or
require callers to prepare a separate shared recipe root. The child pending
cursor retains its selected owning R at a stable address through graph teardown,
and the view retains the shared description owner through every poll and
settlement. The internal untracked environment pointer relies on that explicit
owner/cursor lifetime, rather than claiming a compiler-proved independent borrow.

Borrowed transforms have role
`def(C,T,EffectConstruction[E,R]) thin -> Effect[A,E,R]`. The queue transform
instead consumes `var It.Item`. Returned reusable Effects must own their retained
dependencies; a borrowed callback input cannot simply escape into deferred work.
The queue cursor is one-use even though its description is shared: rerunning a
consumed cursor does not reconstruct its items. Its declared count funds result
indices; exhausting the iterator before that count produces
`ParallelResultMissing`. It does not silently resize traversal or copy payloads.

Construction retains recipes and checked source owners without invoking business
factories. Running selects work memory from the actual RunContext and R. Before
initial tickets are reserved, the coordinator admits ordered result storage,
worker slots, completion metadata, child scope/context ownership and native
provider launch controls for its initial worker cohort. Every replacement worker
is admitted before its ticket reservation. A physical refusal remains a typed
reason and accepted children still settle. This is physical admission, not an
assumption that a callback's working set fits its handle size.

Input-index claims and terminal-stop publication share a short bookkeeping
gate. Source reservation occurs after that gate is released: an index claimed
before failure may finish producing its ticket afterward, but no new index is
claimed after stop publication. The queue takes its iterator out under its own
gate, calls nonraising `next` outside the gate, then restores the iterator under
the gate. A reentrant reservation while the cursor is lent reports typed Busy.
The retained cursor owner stays alive through restoration. Neither iterator code
nor business transforms execute under those gates. Transforms run lazily in the
admitted child after the ticket leaves source reservation.

Children execute through the R-selected task provider and inherited scoped frame
authority, with explicit owning environment projection. No nested executor is
introduced. On interruption, unstarted admissions release any claimed lanes
before accepted children join, so retained lane ownership does not obstruct
those children's cleanup.

On failure the coordinator stops new input-index claims, requests interruption
of accepted children, and waits for their settlement before returning. Completed
successes occupy their input-index cells until all results are assembled or a
failure discards the partial output. Later ordinary application primaries do
not replace the selected first failure; later cleanup failures retain their
structured channels and completion ordering. Later infrastructure failures,
including reported worker/receipt loss and scope-registration retirement failure,
retain their primary reason as cleanup as well. Their cleanup records are
physically reserved before launch from selected cleanup memory; preserving a
later infrastructure reason requires no late failure-path admission. A stamped
earlier completion that is still publishing its native result holds later reports pending, so report
observation cannot overtake that completion. Settled child scope records retire
before their worker slots are reused. Driver loss also requests
interruption and joins accepted fibers. The enclosing scope settles its owned
children and releases before terminal publication. Output owns its prepared
backing after the coordinator retires.

Current work is source and compile-only qualification. Runtime tests, examples
and probes remain deferred by the whole-plan gate. Compiler acceptance can check
actual public generic consumers and ownership roles; it does not establish
parallel overlap, maximum live work, first-failure timing, cleanup completion
order, refusal recovery or allocator routing.
