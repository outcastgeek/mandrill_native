# Event-log replication

Replication uses the caller's `R` capabilities and selected memory. The cold
`EventReplicator.export`, `import_batch`, and `import_and_ack` operations reuse
`EventJournal`; the last also uses `ReplicaCursorStore`. Construct them with an
`EffectConstruction` for their declared error and environment roles. The mapped
variants accept a target construction and a consuming error mapper, preserving
the original journal or cursor error without manufacturing one for allocation
failure. Physical refusal uses the selected construction's memory policy.

`ReplicaId`, `JournalStream`, `JournalCursor`, and `ReplicaSessionId` have distinct
roles. A stream contains both a journal identity and an aggregate identity.
`ReplicaLimit` requires a positive count. `ReplicaBatch.new` owns its source,
stream, predecessor cursor, and shared entry inventory. It rejects a count above
the selected maximum, entries from another journal or aggregate, noncontiguous
sequences, and sequence overflow. The first entry must immediately follow
`after`; an empty batch is valid. `try_clone` retains these owners and can refuse
through `MemoryError`.

Export reads after the supplied cursor and validates the provider's page before
constructing a batch. It checks the page count, stream identities, contiguous
positions, final cursor, and the invalid combination of an empty page with
`has_more`. `ReplicaExport` distinguishes `Batch` with `has_more`,
`HistoryTruncated` with the first available cursor, and `CursorAhead` with the
head. The latter two are successful boundary results. `ReplicaExportError`
retains the original journal error, a `JournalReadViolation`, or a
`ReplicaBatchError`.

`ReplicaImportPermit.authorize` runs the supplied check against the source and
stream and retains those exact identities only on success. A permit authorizes
that pair; it does not authenticate bytes or authorize another pair. Import
checks the permit before journal or cursor access and revalidates batch
positions. Applications supply their authorization decision. The protected path
creates its internal permit only after the selected protection provider opens
the payload and the supplied codec decodes a validated batch.

Import appends entries sequentially with each entry's predecessor as the expected
cursor. A committed or duplicate entry must match both the complete expected
event and its sequence. An accepted append is inspected: only a present matching
entry permits progress. A still-pending acceptance returns `AcceptedPending`
with the cursor reached so far. Import also returns `Gap`, `Diverged`,
`ConflictingEvent`, `CompactedEvent`, or `InvalidBatch` as appropriate. Earlier
successful appends are retained if a later entry stops the import;
`import_batch` itself does not acknowledge the replica cursor.

`import_and_ack` keys the checkpoint by the batch's source and stream. A checkpoint
already at the batch's final sequence returns `Applied` with count zero. A
checkpoint differing from `after` returns `CursorConflict` before importing.
Otherwise the journal import runs first. Only an `Applied` import attempts the
checkpoint compare-and-swap from `after` to its resulting cursor. An already
advanced checkpoint is accepted; a competing checkpoint becomes
`CursorConflict`. Other import results are returned inside `ReplicaSync.Pending`
and leave acknowledgement unchanged. Append acceptance or publication alone is
therefore insufficient to advance this cursor.

A failed append or inspection retains its original journal error in
`ReplicaImportError.UncertainAppend` or `UncertainInspection`. A failed cursor
advance retains its original cursor error, expected cursor, and proposed next
cursor in `ReplicaSyncError.UncertainCursorAdvance`; reload the checkpoint before
retrying an uncertain acknowledgement. Cursor-read failures remain distinct.
Mojo's fallible identity retention is represented explicitly: uncertain event
identities use `Outcome[EventId, MemoryError]`, and cursor diagnostics use
`Outcome[ReplicaCursorKey, MemoryError]`. A diagnostic retention refusal does not
replace the original provider cause. Native pending adapters preserve complete
failure reasons, including interruption, defects, and cleanup failures.

`ReplicaConflict` represents the reconciliation facts from an import or cursor
conflict. `EventReplicator.handle_conflict` delegates to the handler selected by
`HasReplicaConflictHandler`. A successful handler return acknowledges handling
that notification; it does not append events, reconcile history, or acknowledge
a replica checkpoint on its own.

Optional protection uses `ProtectedReplicaTransfer.new(codec, policy)`, where
`codec` is a supplied `BoxedPureCodec[ReplicaBatch, JsonValue]`. There is no
built-in replica serialization format. `seal` encodes the validated batch,
checks the selected parse limits, writes JSON with selected R-backed storage,
and invokes `R.Protection.Seal`. The returned payload must retain the requested
session. Protected export forwards truncated/ahead boundaries without invoking
protection and retains `has_more` alongside a protected batch.

`open` rejects an outer session mismatch before provider access. It then invokes
`R.Protection.Open`, checks UTF-8, parses under the supplied policy, and decodes
with the supplied codec. Invalid UTF-8 is a JSON syntax issue with an R-backed
diagnostic. Seal and open own affine inputs: evaluating their input-consuming
recipe again reports `InputConsumed`. `ReplicaTransferError` distinguishes
schema, protection, session mismatch, and consumed input; protected export and
import retain their separate journal/export and synchronization causes.

`ReplicaProtection` is a provider boundary, not a cryptographic implementation.
Its associated `Error`, `Seal`, and `Open` preserve the provider's typed cause;
seal produces `ProtectedReplicaPayload` and open produces immutable encoded
bytes. `HasReplicaProtection` selects the provider from `R`. The provider must
authenticate the session, `ProtectionMetadata` (scheme, key ID, and nonce), and
payload together. An outer session comparison alone establishes no
authentication. The library adds no cipher, key management, authentication
algorithm, or transport.

`EventLogRpc.export_handler` wraps export in a supplied typed
`RpcOperation[ReplicaReadRequest, ReplicaExport, ReplicaExportError[J]]`.
`EventLogRpc.handler` wraps import/ack in the corresponding
`ReplicaRpcOperation[R]` and runs the supplied batch authorization callback
before accessing the destination journal or cursor store. Request, result, and
error codecs remain caller-supplied. These handlers reuse the existing RPC
registry and execution paths; they do not establish a transport or authenticate
remote callers themselves.

The source consumers show the actual setup:

- [Replica validation, import, deduplication, acknowledgement, and conflict handling](../tests/eventlog/replica.mojo).
- [Typed export/import RPC handlers and registry selection](../tests/eventlog/event_log_message.mojo).
- [Move-only protection provider roles](../tests/eventlog/replica_protection.mojo).
- [Protected export, open, and import/ack with the real journal and cursor store](../tests/eventlog/replica_transfer.mojo).

These consumers have compile/link evidence; they have not been executed. The
protection fixture supplies a scripted provider to exercise the boundary and
makes no cryptographic claim. Test, example, harness, and emitted-binary execution
remains deferred until the whole-plan source gate opens. In-memory journal and
cursor providers remain process-local and do not establish crash durability.
