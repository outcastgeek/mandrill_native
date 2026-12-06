# Cooperative polling and explicit joins

This guide distinguishes pending work, synchronous joins and serialized borrowed
callbacks. It reconciles review 1 C2/C5/H5 and review 2 CRIT-1/HIGH-2 against the
current implementation. Historical sleep-loop counts are findings about those
snapshots, not a functional quota or proof of current progress.

A PendingOperation poll performs one step and returns None while accepted work
or cleanup remains. It propagates the supplied RunContext readiness when the
operation can register a wake. A native driver awaits that readiness; an unarmed
pending operation uses the existing scheduled-resumption fallback. Replacing an
OS-thread sleep with native suspension allows other queued work to run. It does
not prove that an arbitrary external provider eventually completes.

Explicit `join`, shutdown and driver-loss boundaries can remain synchronous:
callers require accepted work to settle before an explicit join returns. Such a
join keeps its operation, result, context and backing alive through actual
settlement. Losing an observer is a distinct boundary: it can leave accepted
custody with an independently retained owner, without claiming settlement. An
explicit native Task.wait joins its cooperative drain while blocking the calling
thread. The drain yields or awaits readiness on the existing queue; this
is not an arbitrary worker-donation guarantee. A transport exception or advisory
synchronization error is not evidence that accepted callbacks stopped accessing their data.
Returning an owner early or dropping its backing would not be a valid wait fix.

## Polling outside bookkeeping gates

Scoped child polls use `_CellCheckout` to remove the child from its metadata
cell temporarily. They read/update metadata under the gate, release it, then
poll or invoke the provider's explicit blocking wait. `_poll_child` likewise
checks out state and propagates readiness without holding the metadata gate
across child code. Returning the checkout restores custody. Interrupt and close
can record their requests without waiting for a user callback under that gate.

`ResourceView.with_value` pins an initialized resource outside the cell gate.
`PoolLease.with_value` similarly increments a reader pin, unlocks metadata and
runs inspection while retaining the resource. Reentrant release invalidates new
access and defers actual retirement until those pins return. Neither callback's
result may borrow its temporary input. This preserves resource lifetime while
allowing metadata reentry; it is distinct from weakening ownership or copying T.

Not every callback under a gate is a defect. Current Rust `reference.rs`
explicitly defines AtomicRef's compound operations as synchronous gated access
and forbids reentering that same reference. A needs no Clone or Sync bound.
Mojo's `AtomicRef.with_now` preserves that contract; it is not a lock-free API.
User callbacks must obey its nonreentry rule.

Current Rust `fiber.rs` also borrows `SharedExit` under an outcome gate, supporting
non-Sync payloads without cloning them. Mojo pins its canonical outcome through
the SharedExit owner and uses a separate inspection gate to serialize those
borrows. Its metadata gate is free for share/clone/consumption-refusal queries.
Recursive inspection of the same payload remains unsupported; removing that
serialization would change the reference's payload-sharing contract.

Scoped-run loss prepares its close driver before the body factory. On loss it
activates that admitted driver, preserves the canonical report, and waits for a
checked-out close poll to return before invoking the existing acknowledged loss
roles. Normal close polling still uses the caller's supplied context. Explicit
ScopedFiber/OwnedFiber joins instead bridge a borrowed fiber to a native
cooperative polling task and synchronously wait for it. These are distinct
contracts, not a conversion of every poll into a blocking join.

## Callback completion and ownership loss

MAX callback retirement uses `CPUCallbackCompletion`, an admitted Effect control
around the existing native AsyncRT chain. Submission owns a sentinel, adds each
callback before enqueue and refunds definitive rejection. An accepted callback
signals completion as its final Effect-data access. Joining that chain therefore
protects Effect-owned state before its records retire; MAX still owns later
native closure/frame reclamation.

After callback settlement, synchronization errors are recorded without an
unbounded retry loop. A missing application outcome after acknowledged completion
can become a typed worker-loss result. This is different from assuming a silently
missing native callback has settled. Accepted native custody and original
allocation owners must remain valid until their actual final-use boundary.
Native runtime internals retain their documented dependency allocation boundary;
a thin cooperative adapter does not establish global allocation routing.

## Remaining reviewed paths

Pool launch, preparation and commit use the existing SharedScope authority's
metadata facade over the same canonical scope records. The facade does not own
scope cleanup. These admission paths neither wait on a checked-out scope owner
nor introduce Task.wait, a new Busy refusal or a retry quota. Shutdown and command
loss remain explicit synchronous joins of nonraising cooperative drains. A queued
child's native transport-error path retains its accepted state through its actual
drain and join.

Cache entry joining first waits cooperatively for a loaned receipt to return,
then moves the original receipt into the synchronous caller's owning slot. The
caller joins it outside metadata gates before clearing checkout state. Rejected
scope acquisition preadmits its rejection driver and selected cleanup context
before acquisition; loss activates that retained driver and preserves the full
primary/cleanup report. Retirement loss joins real receipts before any pending
metadata handoff. A raw cache-root drop still has no observer for its discarded
root report; this pass introduces no new error policy for that limitation, which
remains in broader RV20 reconciliation.

`NoticeDrainer.poll_close` is nonblocking: it closes/notifies the queue and reads
an inline atomic acknowledgment of the notice worker's final Effect-data access.
Cache shutdown leaves its close phase pending until that acknowledgment, rather
than joining a native task inside a poll. The separate drainer owner still joins
its task on explicit close/destruction to retain the physical native frame.
Effect-data settlement and native-frame retirement are distinct frontiers.

Request lifetime loss uses canonical scope close and preserves its report.
Resolver coordinator cleanup polls once, then synchronously joins a cooperative
native helper only if cleanup remains pending, with its retained root alive.

HTTP's independent read operations can outlive a close observer. Current Rust's
owned read futures and asynchronous drain do not imply a synchronous Drop-close
guarantee. If a composite close is lost before retained reads drain, abort and
cleanup custody park in the retained response; the close phase is not marked
closed and no successful drain is fabricated. If the provider's native close
already began, loss targets that exact operation's acknowledgment role, then
uses canonical finish. It does not recursively poll the composite forever or
release storage still owned by independent reads.

Runtime parallel transport loss requests cancellation and publishes the accepted
operation's acknowledged loss outcome, preserving driver/observer custody through
that role. A generic native transport error is not itself final-use evidence.
The standard native coroutine/Task frame allocation routes remain subject to
RV03; replacing these wait loops does not establish R routing for upstream
runtime internals.

## Qualification boundary

The pinned upstream [Task.wait implementation](https://github.com/modular/modular/blob/ef5ce7a4dd1523b7e3beaac244717a7fe64527dd/Mojo/stdlib/std/runtime/_asyncrt.mojo#L249-L260)
documents a blocking synchronous boundary. A cooperative helper body does not
turn its caller into a suspended coroutine or prove worker availability.

The accompanying [source/compiler evidence](../../../scratch/plans/mojo-effect-core-2026-12-06/evidence/cooperative-waits-source.md)
records the replacements, current Rust dispositions and successful package plus
twelve-consumer build. Source and compile-only checks cannot prove
single-worker progress, wake races, cancellation/close ordering or final cleanup
publication. Runtime tests, examples and probes remain deferred by the whole-plan
gate. There is no new stock-runtime qualification requirement or permission to
retire accepted ownership merely to make a wait terminate.
