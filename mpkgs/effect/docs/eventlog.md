# Event log

[The orders example](../examples/eventlog_orders.mojo) builds a typed
`EventDefinition`, binds its aggregate selector and handler with `HandledEvent`,
and uses the ordinary `MemoryEventJournal`. Its application selects one
`MemoryPlan`; the journal, schemas, encoded values and cold descriptions retain
that selected memory authority.

Calling `handled.execute(...)` constructs an Effect. Evaluating it inspects the
event ID before invoking the handler. The example commits a successful order at
cursor 1, evaluates the same recipe again, and decodes the recorded result without
calling the handler again. Replay requires the same event identity and intent;
reusing an ID for different intent produces a conflict.

The example explicitly chooses `success_and_domain_failure()`. A nonpositive
quantity is therefore recorded as a domain failure at cursor 2. With
`success_only()`, a domain failure instead returns `Rejected` without appending.
A handler Effect failure remains separate from the handler's domain outcome.
Append acceptance also remains distinct from an authoritative committed or
duplicate decision.

`MemoryJournalCapacity` bounds streams, retained entries per stream and ID
tombstones per stream. Ordinary storage grows from selected memory within those
logical limits. The prepared journal selects its payload, identity and page
inventories in advance. Physical allocation failures retain their original
memory facts separately from closed journal domain errors. The example explicitly
maps construction admission failures into its pre-append application error role.

Read pages own their retained entries and remain valid after later appends or
compaction. Reads report complete pages, truncated history, or a cursor beyond
the head. `JournalReadLimit` checks the ordinary direct read's positive limit.
The native `EventJournal` request adapter exposes cold append, inspection, read
and cursor operations through the caller's environment.

Compaction accepts only permits from that journal's retention authority. It
rechecks the current replay policy and all registered consumer checkpoints while
holding the authority gate, including consumers registered after permit issuance.
It checks the head, next boundary and tombstone capacity before changing history;
removed payload owners retire after the metadata gates release. Compacted event
IDs continue to prevent accidental reapplication. `JournalCompaction` exposes the
same operation through its native pending capability.

The memory journal is process-local storage. A committed in-memory record does
not establish crash durability. Projection snapshots and checkpoints use their
own atomic store capability; remote journal and replica APIs retain their distinct
acceptance and observation results.

Validation during this implementation phase is compilation and linking only.
The example and test binaries have not been executed.
## Journal-backed observation

`EventObservation.new(registry, keys, controls)` retains the existing
invalidation registry and an owned callback from a committed `JournalEntry` to
R-backed invalidation keys. `reconcile` takes a checked `JournalReadLimit`,
reads through the journal capability in the original R, and validates stream,
sequence and continuation before deriving keys.

Publication uses the existing asynchronous invalidation operation. The result
advances the cursor only after publication succeeds. Journal history loss,
cursor-ahead, invalid pages, notification failure and dropped notification
retain their distinct error channels and replay position. Physical refusal
does not invent a journal error. [The consumer source](../tests/eventlog/observation.mojo)
has compiled and linked; execution remains deferred with the whole goal.
