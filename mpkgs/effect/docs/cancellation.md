# External cancellation

`HasCancellation` selects an external `RunCancellation` through
`cancellation(ref self) -> ref[self] RunCancellation`. It requires no clock,
executor or task provider. `RunCancellation.prepare(memory)` admits a persistent
request source in application memory; `try_clone()` retains it, `request()`
returns true for the first request, and `is_requested()` observes its flag.

`start_effect_cancellable(policy, recipe, environment)` returns the existing
owned driver/observer pair. Construction and driver admission happen before
the environment's cancellation accessor runs. Selection occurs once on the
first operation poll. Construction refusal skips the accessor. Selector
retention and notification-registration refusal are delivered through the
recipe's memory mapper before business work starts.

The run keeps its own readiness channel. A host may obtain
`driver.cancellation_handle()` before driving it; selecting an external source
preserves that handle. Requesting either source interrupts the run. A host
request leaves the environment's external source unchanged. An already
requested external source skips business work. Several runs can share one
external source and receive independent readiness notifications.

Each external-to-driver registration owns one actual R-funded record. The
source stores only synchronized intrusive links. Notification detaches each
record under the source gate and moves its already retained target owner before
notifying outside the gate. No allocation or fallible retain occurs while
requesting cancellation. Driver retirement unlinks its registration and returns
the record. The external flag is shared before notifications, so every retained
context observes the request even before its driver resumes.

Masking still defers interruption. Unprotected children inherit the external
flag; children forked under protection retain the existing protected-context
behavior. Native driver readiness and completion notifications use the stock
AsyncRT execution queue. Continue driving or awaiting after a request to settle
accepted work and preserve cleanup failures.

The complete consumer is
[external_cancellation.mojo](../tests/async_run/external_cancellation.mojo).
Run `test-external-cancellation` through the Effect Pixi manifest. It covers
lazy selection, two parked drivers, an already requested source, the original
host handle and actual registration-capacity refusal. Existing async and wake
fixtures cover the shared driver and context behavior.

Framed bank selection is integrated separately through `RunFrames`; the token
and bank contracts below also operate independently of a run driver.

## Tokens, observers and prepared trees

`runtime.cancellation.Cancellation` owns the independent sticky flag.
`RunCancellation` is the same type; closing a completed driver's readiness
channel does not close or reset an escaped cancellation token. `try_child(memory)`
links an ordinary child using explicit selected controls; `try_child()` reuses
the ordinary token's retained controls. Child requests affect their subtree;
parent requests affect every linked descendant. `unlink()` detaches only the
parent connection. Dropping an ancestor variable does not break an escaped
child's link. Last-child retirement walks the retained ancestor chain iteratively. An atomic
last-owner transfer claims reset custody before a persistent state can return;
concurrent alias drops cannot bypass its generation reset.

`reserve_wait_owned()` retains the token and an admitted listener.
`reserve_prepared_wait_owned()` requires prepared listener backing, including
when already requested; ordinary tokens return `MissingRuntimeStorage`.
Prepared listener exhaustion returns `NoSlot` without silently allocating a
replacement. `wait()` consumes an owned wait and `wait_ref()` borrows it; one
native await may use a registration at a time. Borrowed `try_cancelled()` and
`cancelled()` return an origin-bound `CancellationWait` without retaining the
token. `cancelled(fallback_memory)` explicitly selects ordinary fallback
listener storage after selected-listener refusal. Listener admission can raise
`MemoryError`; this is the explicit R-funded counterpart of Rust's ordinary
ambient event-listener allocation, not an ambient Mojo allocator fallback.

`PreparedCancellationPool.prepare(plan, states, listeners_per_state)` provisions
independent reusable state generations and their listener cells. `reserve()`
checks out one token; its last token or owned-wait alias returns the state, with
the request bit reset for the next generation. `storage_bytes` measures its
state/listener partitions; `usage()` reports actual state-slot occupancy.

`PreparedCancellationBank.prepare(plan, nodes, listeners)` also provisions one
child-link group sized for all nodes. `prepare_groups` accepts explicit group
and per-group link counts; `prepare_detached` omits parent-link groups.
`reserve_linked(parent)` admits a child and its weak generation link before
publication; physical state/link metadata contention returns `Busy` on the
nonblocking path. `reserve_linked_ordinary` waits only for those short metadata
gates. State or link exhaustion returns `NoSlot`. The first direct child leases
a link group, and the last direct child returns an empty group. A supplied
loader group remains owned by its root until propagation or root retirement.
`bind(parent, roots)` admits an ordinary anchor from explicit root controls and
returns a `PreparedCancellationTree`; configured bank nodes remain available
for its `child()` calls. Escaped children retain that anchor. `LoaderCancellation`
also supplies ordinary and linked-bank root/child authority.

Request propagation consumes already retained weak links into live owners;
it performs no new storage admission or fallible owner retain. All reachable
request flags are published before notifying any observer. Observer and driver
forwarding records unlink under the source gate, then transfer their preheld
notification target outside it. Native notification uses the existing upstream
AsyncRT queue. Compiler coroutine-frame and upstream queue allocation retain
the documented native-runtime boundary.

Focused consumers are `tests/cancellation/runtime.mojo`, `prepared.mojo`,
`await.mojo` and `frames.mojo`. They exercise independent generations, real listener/link
exhaustion, no request-time admission, deep iterative ancestor retirement,
native request/registration races, subtree flags before wake and ordinary
fallback ownership. The framed consumer covers selected root/child banks,
protected independent roots, child-only bank selection, request while work is
full, and escaped host handles. Failed wake admission releases staged token and
forwarding custody before retry. `tests/compiler/fail/cancellation_borrow_rejected.mojo`
checks that consuming the token invalidates its borrowed wait. No invalid
post-retirement read is executed.
