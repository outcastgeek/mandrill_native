# Cluster

`PreparedClusterStore[B,records,addresses]` admits a fixed resident state from
caller-selected `PreparedMemory`. B implements the owned immutable `EncodedValue` role. The public address,
request, owner and claim records require their exact distinct identity types;
only internal fixed tables erase those roles, with checked typed restoration. Encoded payloads retain their original prepared owners;
observed replies remain valid after the store itself is released. Shared store
handles serialize acceptance, activation, claim and reply transitions with one
lock. The provider is volatile and does not implement
`DurableClusterMessageStore`.

Acceptance deduplicates only the same address, request identity, payload,
idempotency key and policy. Reusing an identity with conflicting content either
fails or returns the configured PayloadConflict decision. A completed identity
can be replaced after its retention expires. Sequence and capacity refusal
precede record publication.

Activation remembers ownership generations even after passivation. A live
activation reports AlreadyActive or Busy; takeover advances the generation.
Claiming requires the current owner and a claim lease within the activation
lease. Payload owners and claim tokens are staged before any claim or
attempt-exhaustion transition is published. Reclaim advances the attempt and
claim generation. Completion checks both fences and lease expiry. Exact
completion retries are idempotent; different replies conflict. Passivation
reports outstanding live claims before relinquishing ownership.

`effect.cluster` supplies cold owning `accept`, `activate`, `claim` and
`complete` Effects through `HasClusterMessageStore`. Their request is claimed
once, after output admission. Physical output refusal leaves it available for
retry; another successful invocation reports typed `InputConsumed`. This
matches the owning transaction boundary of the Rust memory provider. The
underlying `_now` methods support explicit idempotent provider operations.

`ClusterEntityId`, `ClusterShardId`, `ClusterRequestId`, `ClusterObserverId` and
`ActivationId` preserve validated StableKey bytes in distinct types.
`ClusterEntityType` validates UTF-8 and nonblank Unicode text. `ClusterAddress` requires an entity type, entity ID and shard ID; requests,
activations and tokens retain their separately typed identities. Lease and
acceptance instants use `UtcMillis`; retention uses the actual checked
`Duration` arithmetic. Ownership and claim generations use UInt64 and attempts
use UInt32. The generic store remains an implementation layer.

Chunk and observer dimensions are explicit optional parameters:
`PreparedClusterStore[B,records,addresses,chunks=records,observers=records]`.
They reserve fixed tables in the shared state; no growing collection is used.
`save_chunk` accepts a checked nonzero UInt64 `ChunkSequence`, enforces
contiguous order and verifies the current activation and claim fences.
Equivalent retained chunks replay as AlreadyStored; conflicts, gaps and full
tables reject before publication.

`observe` reserves an owned bounded `StoreObservation`, stages retained chunk
and reply owners, then installs the distinct `ClusterObserverId` cursor.
Its optional `after` filters delivery without advancing acknowledgement.
`acknowledge_chunk` advances that observer's cursor monotonically;
`acknowledge_reply` requires terminal state and acknowledgement through the
last chunk. `detach_observer` removes that cursor. `cleanup` reclaims only
expired terminal records whose current observers all acknowledged the reply.
Outstanding observation owners keep their bytes alive after reclamation.
These cold operations preserve the owning one-shot boundary used by the
existing Cluster transaction operations.

[Store verification](../tests/cluster/store.mojo) exercises deduplication,
payload conflicts, busy activation, takeover and stale completion rejection,
claim recovery, idempotent replies, passivation, cold one-shot invocation,
physical output refusal, real record saturation and retained reply ownership.
[Typed facade verification](../tests/cluster/typed.mojo) exercises the supported
address/accept/activate/claim/complete path, chunk ordering and repeat,
observation filtering, acknowledgement gating, expiry reclamation and retained
reply ownership. [Identity verification](../tests/workflow/identity.mojo) covers the shared
stable-byte and text validation boundary.

## Client-to-runner walkthrough

[The standalone service source](../examples/cluster_service.mojo) defines its
application environment and quote handler locally. Startup partitions one
`MemoryPlan` into controls, callback frames, cleanup frames and identifier
storage. `Application` owns one native `MAXCPUProvider[1]`, the selected clock,
a canonical `MemoryClusterMessageStore[4,1]` and a registered
`EntityDispatcher[Application]`. The store is prepared from the same plan using
`PreparedClusterStoreCapacity`, including its actual payload, snapshot/page and
claim inventories. Message operations retain `PreparedClusterStoreError`; the
separate activation capability uses `store.base` and its exact `ClusterError`.

The two quantities use the same submission and observation sites:

1. `ClusterClient.submit` encodes the typed quantity and accepts its frame into
   that store under distinct request and call identities.
2. `ClusterRunner.run_once` claims the accepted message under the active owner,
   invokes the registered dispatcher through the native provider, and records
   its fenced completion before returning the per-claim outcome.
3. `ClusterClient.poll` observes the recorded reply from the same store and
   decodes `ClusterPoll[Int64,Int64]`. A completed poll contains an
   `Outcome[Int64,Int64]`: quantity `3` selects the quote `375`, while quantity
   `0` selects the typed business rejection `422`.

The handler retains physical admission refusal as a runtime reason rather than
turning it into a business quote. Client/store failures and runner failures
remain separate from the completed business outcome. The application supplies
its own clock readings, activation and claim lease bounds, and runner width;
no extra provider or executor is implemented by the example.

The canonical-provider example compiled and linked at `-O1`. It has not been
executed; whole-goal test and example execution remains deferred. This volatile prepared store does
not establish restart durability.

This family remains incomplete against the current Rust crate. Outstanding
work includes scans and retained paged inspection/history/cursor bounds; async external provider operations; typed
entity registration/activation resources and RPC dispatch; prepared
client/runner submission and settlement; schedules, singleton ownership and
the ClusterWorkflowEngine adapter. The implemented store does not establish
those contracts or distributed/process-loss guarantees.

Source contracts: [message store](../../../crates/effect/src/cluster/message_store.rs),
[prepared volatile transitions](../../../crates/effect/src/cluster/memory_store/prepared.rs),
[activation](../../../crates/effect/src/cluster/activation.rs),
[volatile owner transitions](../../../crates/effect/src/cluster/memory_store.rs).
