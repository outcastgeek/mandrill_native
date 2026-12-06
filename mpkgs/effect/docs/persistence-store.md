# Key-value memory stores

`MemoryKeyValueStore.new(capacity, memory)` creates an ordinary, process-local
store. Choose `StoreCapacity.unbounded()` or `StoreCapacity.bounded(positive)`;
that logical bound is separate from physical admission by the selected memory
service. Rows grow from that service. The store retains the immutable key and
`StoredValue` byte owners supplied to each write.

`MemoryKeyValueStore.layer[E, R, on_memory](capacity, memory)` admits a cold,
reusable service constructor with the existing `Layer` machinery. Each build
creates a fresh store using the actual input `R.memory()`. The explicit
`on_memory` callback selects the application's construction error; it does not
add an allocation-error variant to `MemoryStoreError`. The supplied `memory`
also funds the layer description. See
[the layer consumer](../tests/persistence/store_layer.mojo).

Ordinary native operations implement `ConditionalKeyValueStore` through owning
pending requests. The environment selects its provider through `HasKeyValueStore`.
Mapped request helpers preserve the backend error role and physical failure
reasons separately. Constructing a request description does not mutate the store.

Reads distinguish `Missing`, `Found(entry)` and `Expired(entry)`. Expiry occurs
at `now >= expires_at`; an expired record remains present until removal or
cleanup, still occupies logical capacity, and still supplies its actual revision
to CAS. Batch reads hold one metadata gate, preserve request order and duplicate
keys, and retain each requested key. Each ordinary memory-store item contains a
successful `StoreRead`; an outer physical failure publishes no partial batch.
Escaped entries and batches retain their original immutable bytes after writes,
removal or cleanup.

Writes allocate a positive, store-wide revision. A CAS conflict reports the
actual revision or absence without changing state. A matching CAS allocates a
revision even when its replacement is absent and the key was already missing.
Ordinary remove and expiry cleanup do not advance the revision. Capacity checks,
revision checks and all required physical admission finish before publication;
replaced records retire after the metadata gate releases.

The closed ordinary `MemoryStoreError` cases are `CapacityExceeded`,
`RevisionOverflow` and `InputConsumed`. Physical refusal retains its original
`MemoryError` facts through the native failure channel. It is not reclassified as
one of those domain errors.

The physical prepared provider is
`persistence.prepared_store.PreparedMemoryKeyValueStore`. It exposes
`prepare(plan, PreparedStoreCapacity(...))` and a matching `storage_bytes()`
calculator. Its seven independent capacity fields select entries, key slots,
bytes per key, value slots, bytes per value, batch rows and keys per batch.
Borrowed input bytes are copied into those selected inventories; returned reads
and batches retain the actual checked-out owners. Retained values can therefore
keep physical capacity occupied after a logical record is removed.

Prepared reads and batch reads raise `MemoryError` on physical refusal. Prepared
put and CAS use closed `PreparedStoreError.Memory(original)` or
`RevisionOverflow`. The prepared provider's synchronous inherent API is distinct
from the ordinary native capability. The older fixed-parameter prototype remains
available for compatibility; it is not the canonical runtime-capacity provider.
Neither memory provider warrants restart durability or implements
`DurableKeyValueStore`.

The generic owned-request helpers rebuild get, remove and cleanup requests for each execution from retained immutable request fields. Reusing the same Effect therefore observes current store state; mutation/batch requests with owned inputs retain their explicit one-shot custody. Both ordinary and durable selectors use the same request-reconstruction helper. The ordinary consumer compiled and linked with `-O1` (proof 36177), including same-description get after put, repeated remove, and repeated cleanup. The all-five durable result-store consumer also compiled and linked against those helpers (proof 31940). Their assertions remain unexecuted.

The focused ordinary, legacy and layer consumers have been compiled and linked.
No test or example binaries have been executed during this implementation phase.
