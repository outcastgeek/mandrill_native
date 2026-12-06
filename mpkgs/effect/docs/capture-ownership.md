# Ownership across stored captures

Checked Effect constructors validate ownership before storing captures behind
origin-erased runtime records. `require_owned_capture` recursively checks ordinary
struct fields and recognized exact standard-library containers. Borrowed
references and opaque storage without ownership evidence are rejected. Owning a
handle does not automatically prove that the payload behind it owns its own
retained dependencies.

The current `Effect[A,E,R].audit_capture` checks A, E and R. Checked leaf and
pending constructors also check their stored capture C; pending constructors
check their operation type. This reconciles review 1 C7's earlier no-op Effect
audit with current source rather than treating that historical finding as still
unchanged. Explicit unsafe construction remains the caller's responsibility.

Review 2 HIGH-1 identifies two additional stored boundaries. `_PendingFrame`
retains its concrete operation and a reserved terminal `Exit[Op.A,E]`; its audit
now checks Op, Op.A and the frame's E. Checking Op's stored fields alone does not
check those associated terminal payload types. This proof concerns the actual
stored representation; it does not impose a new audit on unrelated associated
types or derive an allocation quota from a type's size.

`InvalidationCallbacks` retains a shared erased owner and matching thin callback
shims. Its typed constructor and `from_shared` first check C, accept a
`SharedSlot[C]`, and generate both shims for that same C. Cloning accepts an
existing callback owner and preserves that pairing. The former constructor that
accepted an arbitrary erased owner plus callback pointers has been removed.
K, A and E are also checked by its audit. Passing an unrelated erased owner is
therefore not an ordinary construction path.

The three named wrapper cases have concrete, distinct ownership evidence:

| Wrapper | Retained representation and ownership check |
| --- | --- |
| `SocketHandle[S]` | Exact `ArcPointer[S]` or `SharedSlot[S]`; recursively checks S before storing either arm. Socket metadata views borrow the retaining handle. |
| `MetricLabels` | A shared `_OwnedLabels` whose exact dictionary is `Dict[String,String]`, plus an owning empty dictionary. Its hook checks the shared payload and concrete owned String type. |
| `Annotations` | Exact `Dict[String,String]`; its hook relies on the dictionary owning its concrete String keys and values. |

These closed Dict representations contain owned text, not arbitrary unchecked
application payloads. The socket's generic S is recursively checked rather than
accepted merely because an Arc retains its header. Bounded inspection of these
three wrappers found no additional borrowed-payload laundering path through
their ordinary constructors. This is not a review of every audit hook in the
package.

`UnsafeAuditedCapture` is an explicit unsafe opt-in. Its implementor promises
valid owner headers through retirement and recursively owned retained payloads.
The compiler runs that hook; it does not independently prove that the promise
is true. A false hook or misuse of raw pointers/unsafe construction can hide
dangling dependencies. Underscore fields are not language-enforced privacy on
the selected Mojo compiler; direct mutation of erased owners and shims bypasses
the constructor pairing and its obligations. The checked API must not be
understood as validating arbitrary raw field fabrication.

Capture ownership and allocation authority are separate requirements. An Arc,
Dict or String may own its data while its allocation path still needs routing
through the application's R memory policy. The checks above do not route stock
container or runtime allocations, prove allocator provenance, or close RV03.
They also do not infer transitive working sets or silently assign a capacity.

Current qualification is source and compile-only work. Positive and negative
consumers must exercise the intended caller boundary and diagnostic site.
Compiler success checks instantiated ownership guards; it does not establish
runtime retirement, allocator routing, or correctness of a manually asserted
unsafe hook. Runtime tests, examples and probes remain deferred by the
whole-plan execution gate.
