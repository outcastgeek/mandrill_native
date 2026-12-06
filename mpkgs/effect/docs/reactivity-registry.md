# Atom registry storage

See the [Reactivity family guide](reactivity.md) for the other public families.

`effect.reactivity.registry` exposes `AtomId`, `AtomKind`, `AtomRegistry`,
`AtomRegistryMemory`, and the separate `PreparedAtomRegistry` family. An
`AtomId` retains the immutable encoded owner of a typed `StableKey`; identity
comparison and invalidation use those same bytes.

Ordinary registries grow ordered metadata through the selected `PreparedMemory`
authority. `AtomRegistryMemory.prepare(plan, capacity, controls)` instead
preprovisions graph instances, node records, reverse-edge records, dependency
sets, and shared graph-owner cells. A graph instance returns to its pool only
after its last registry, dependency snapshot, or change owner retires. Its
metadata resets before reuse. `storage_bytes` counts those actual regions.

Registration produces an owner stamp. Owner-checked removal cannot remove a
replacement registration. Derived evaluations receive globally fresh generation
stamps; `owns_evaluation` checks ownership of the generation, while `is_current`
also checks invalidation. Dependency snapshots preserve ordered identity owners.
Observed evaluation commits compare the first recorded version of each source.
A raced commit installs the proposed dependency edges and leaves the derived
atom invalidated, so subsequent changes still reach it.

`InvalidationRegistry.new(options, controls)` selects ordinary R-backed storage
and honors the supplied capacity, overflow and replay policy. The convenience
`new(buffer, overflow, controls)` selects no replay. `new_with_memory(memory)`
uses the inventories retained by `InvalidationMemory`; cloning the descriptor
retains those same inventories with checked ownership admission.

`InvalidationMemory.prepare(plan, options, limits, recipes, cleanup)` provisions
these nine independent capacity fields:

| `InvalidationMemoryCapacity` field | Selected role |
| --- | --- |
| `instances` | Registry, hub and ordering-semaphore instances |
| `keys` | Revision records in each registry |
| `keys_per_batch` | Keys in one published or pending batch |
| `batches` | Independently retained published batch buffers |
| `pending_writes` | Pending input buffers and revision-update records |
| `order_waiters` | Waiters for ordered invalidation |
| `hub` | Subscription owners, publication listeners and take listeners per subscription |
| `publications` | Concurrent publishers, subscriber scratch and retained values |
| `shutdown` | Concurrent shutdowns, subscriber scratch and retired values |

`hub`, `publications` and `shutdown` use `PubSubMemoryCapacity`,
`PubSubPublicationCapacity` and `PubSubShutdownCapacity`. Their counts remain
independent. Publication `retained_values` counts actual shared payload frames,
including values held by current/replay state, subscriber buffers and escaped
views. Per-publisher recipient scratch has its separate `subscribers + 2` bound;
it does not consume or redefine the retained-payload count. Bound subscription,
publication and shutdown storage retain the
same hub identity and its event and overflow policy. The separate `recipes`
authority funds Effect recipes and operation controls; the supplied
`PreparedCleanupConfig[InvalidationError]` is retained for scoped subscription
release. These authorities are not inferred from subscriber capacity. `InvalidationError` retains the distinct PubSub, Admission, RevisionExhausted and InputConsumed cases; selected memory refusal remains the original nested PubSub memory cause.

The existing explicit constructor also remains available with nine selected
`PreparedMemory` authorities, in order: `control`, `records`, `batches`, `hub`,
`payloads`, `subscribers`, `links`, `operations`, and `recipes`, followed by
`PreparedInvalidationCapacity`, the buffer capacity and overflow policy. It is
distinct from the capacity-based preparation API above.

A compact API sketch, with all capacities and authorities supplied by the caller:

```mojo
var memory = InvalidationMemory.prepare(plan, options, limits, recipes, cleanup)
var invalidations = InvalidationRegistry.new_with_memory(memory)
var registry = AtomRegistry.from_invalidations(invalidations^, controls)
var changed = registry.changed[Application](id.try_clone())
```

Constructing `changed` does not mutate or publish. `notify`,
`changed`, `remove`, and `remove_owned` return cold Effects. Notification
normalizes its owned key snapshot only when run, retains the graph epoch through
publication, and enters the invalidation service's ordering permit before
revision and delivery work. `changed` and removal commit metadata before their
notification child runs and protect that transition from interruption. Metadata
gates are released before publication waits or wakes subscribers. A removal
whose notification fails reports `RemovalCommittedWithoutInvalidation`, preserving that the
registration was already removed; a missing or stale owner returns `false`.

`notify_with_storage[E, R, map_error](keys, construction, cleanup)` accepts an
explicit `EffectConstruction[E, R]` and `PreparedCleanupConfig[E]`. It admits the
typed full-outcome mapper before publication and preserves cleanup failures
through error mapping. This caller-error cleanup authority is separate from the
stored invalidation subscription cleanup configuration.

`PreparedAtomRegistry.prepare(plan, capacity, invalidations)` uses finite node,
edge, operation-workspace, evaluation, and dependency-snapshot inventories.
Identity byte width, dependency counts, and edge space are checked explicitly.
Operations retain proposed edge aliases and publication keys before mutation.
The guarded invalidation callback applies graph metadata and releases the graph
gate before publication wakes subscribers.

Focused source consumers include `tests/reactivity/registry.mojo` and the
invalidation consumers. Recorded compile/link checks are not runtime validation
or a claim that the whole Reactivity family is complete. Tests, examples and
emitted binaries remain unexecuted under the existing implementation gate.
