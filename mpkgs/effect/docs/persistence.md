# Persistence

The current source follows `crates/effect/src/persistence`. Application environments select native providers; the typed adapters retain their original backend errors and complete Effect failure channels. Descriptions remain cold until runtime admission. Caller-selected memory funds operation captures, encoded owners, and output collections.

| Public family | Guide |
| --- | --- |
| Ordinary and prepared key-value providers, ordered batches, revisions, expiry and conditional writes | [Key-value stores](persistence-store.md) |
| Stable input identities, application record versions and complete stored-outcome codecs | [Typed records](persistence-records.md) |
| Typed read/read-many/write/remove/CAS, including explicitly durable provider selection | [Result storage](persistence-results.md), [durable selection](persistence-records.md#durable-result-store-selection) |
| Scoped in-memory cache composed with persisted records | [Persisted cache](persistence-cache.md) |
| Provider-backed rate limits and GCRA policy | [Rate limits](persistence-rate-limits.md) |

`HasKeyValueStore` selects an ordinary provider. `ConditionalKeyValueStore` separately supplies atomic per-key compare-exchange. `DurableKeyValueStore` is an external provider's acknowledged-state recovery contract; `HasDurableKeyValueStore` selects that same provider for every durable result-store operation. A durable CAS requires both capabilities. Neither ordinary nor prepared memory providers implement the durable marker.

`MemoryKeyValueStore` grows its table from selected memory, with an explicit logical capacity policy. `PreparedMemoryKeyValueStore` uses independently planned record/key/value/batch inventories. Immutable returned byte owners can keep physical cells occupied after a record is replaced or removed. Reads distinguish missing, found, and expired records; expiry does not silently remove the authoritative revision. Ordered asynchronous batches retain repeated keys and per-slot outcomes through the selected provider's native operation.

The persisted queue family also provides typed request/response operations and a process-local `MemoryPersistedQueueStore`. Claims and settlement retain owner/generation/expiry fencing, retries, dead letters and requeue policy; the memory implementation makes no restart-durability claim. See the [queue consumer](../tests/persistence/queue.mojo) and [descriptor consumer](../tests/persistence/queue_descriptor.mojo).

Focused source consumers have been compiled and linked. These are implementation and compilation milestones: test, example, harness and binary execution remains deferred under the whole-goal gate. Compilation of an injectable external-provider contract does not establish disk durability.
