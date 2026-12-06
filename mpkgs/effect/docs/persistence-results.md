# Typed result storage

[The standalone records example](../examples/persistence_records.mojo) uses the
public `effect.persistence` facade to write a typed order receipt, read its
recorded storage revision, and conditionally update that same record. Its input,
success and domain-error types are distinct move-only values. The environment
selects the actual store; the definition selects the key and record codecs.

`Persistable[I, A, E, D]` retains no store or environment. Its key callback borrows
an `I`, and its record codec borrows a complete `StoredOutcome[A, E]`. Complete
outcomes include successful values, expected domain failures, defects,
interruption and ordered finalization failures. See [record definitions and wire
format](persistence-records.md) for the strict versioned representation.

The example chooses `RecordPolicy.new(version, limits)`, with application
compatibility identity `receipt-v1`. That identity is separate from the positive
`StoreRevision` issued by the backing store. Reading bytes written under a
different record version reports `PersistenceError.VersionMismatch`; changing a
version string does not silently migrate a stored record.

## Cold operations and ownership

Each operation receives an explicit
`EffectConstruction[PersistenceError[R.Store.Error], R]`. This selects actual
backing storage and the application's construction-refusal policy. The example
maps a physical construction refusal to a codec diagnostic retaining its
`MemoryError`; that is its explicit policy, not a fabricated backend error.

- `write` invokes owned input and complete-outcome factories when the Effect is
  evaluated. Identity and encoding failures occur before submission. A successful
  acknowledgement has a positive revision.
- `read` invokes its input factory for each evaluation. `StoredLookup[A, E]`
  distinguishes missing, expired metadata and a found complete outcome.
  Expiration reports the recorded revision and expiry instant without decoding
  the expired value as a current result. Corruption and backend errors use the
  Effect error channel.
- `remove` returns whether a record was removed. Backend failure after submission
  is an uncertain mutation, rather than a claim that removal did not happen.
- `compare_exchange` requires the actual `ConditionalKeyValueStore` capability.
  It compares the expected absence/revision and returns written or conflict with
  the actual revision. Its owned replacement is affine. A plain store cannot
  acquire conditional-write authority through an operation name.
- `read_many` preserves request order and key association. Identity, per-item
  backend and decode failures stay in their corresponding result slots. A batch
  with the wrong number or order of keys is an outer `BatchMismatch`; an outer
  backend failure remains distinct from those per-item outcomes. An all-invalid
  input batch does not call the provider.

Application inputs, stored outcomes and the environment need no `Copyable`
conformance. Factories create their owned inputs for an evaluation. The ordinary
and durable entrypoints select a provider through static accessors in that same
`R`; they share the result-store algorithms rather than copying or retaining a
borrowed environment. Providers own the operations that remain pending.

Encoded values retain their selected-memory byte owners. The example adopts the
encoded record's actual storage into `StoredValue`, and copies the canonical
stable-key bytes into a store byte owner using the explicitly selected memory.
It introduces no separate allocator, persistence engine or I/O loop.

## Exact error distinctions

`PersistenceError[Backend]` has the current source's nine closed cases:

| Case | Preserved information |
|---|---|
| `Identity` | Original stable-key `KeyError`. Physical key-construction refusal remains a runtime refusal, not a manufactured identity failure. |
| `Codec` | Original `SchemaIssue` from encoding or the explicit caller-selected construction policy. |
| `Backend` | The provider's original concrete error. |
| `Unavailable` | The original backend cause of an unavailable value/capability. |
| `Uncertain` | Write/remove/compare-exchange operation, addressed-key diagnostic and original backend error. Submission may have committed before acknowledgement failed. |
| `VersionMismatch` | Stored record compatibility version differs from the selected definition. |
| `Corrupt` | Original `SchemaIssue` from invalid stored data, including malformed expiry/revision metadata. |
| `BatchMismatch` | Batch cardinality or key association differs from the requests. |
| `InvalidAcknowledgement` | Mutation operation and addressed-key diagnostic for an invalid acknowledgement. |

The uncertain and invalid-acknowledgement key diagnostics use
`Outcome[SharedPreparedBytes, MemoryError]`. Rust's shared-byte clone is
infallible; Mojo's retain is checked. A failed key retain therefore remains
explicit alongside the original backend cause instead of replacing it or
inventing a new backend error. `take_uncertain()` transfers the operation, key
diagnostic and complete original backend value. Checked consuming accessors
raise the intact original error when called on another case.

These expected errors do not flatten the surrounding Effect cause. Existing
runtime interruption, refusal, defect and ordered cleanup/finalization custody
continue through the canonical provider and error-mapping operations.

## Provider guarantees and compile evidence

The example uses `MemoryKeyValueStore` with application-selected unbounded
logical capacity and caller-selected memory. It is volatile process-local
storage. The `*_durable` counterparts require an actual
`DurableKeyValueStore`; the memory provider does not claim crash durability.

The existing full result-store consumer compiled and linked at `-O1`, including
all five operations through the actual ordinary provider and the shared accessor
path (PASS54460). The durable-only provider consumer also compiled and linked
through those same algorithms (PASS31940). The standalone public-facade example
compiled and linked at `-O1` against the current source (PASS65438), with no test
imports or helpers. That is compilation evidence, not a runtime result or a test
harness.

Test, example and emitted-binary execution remains deferred across the whole
implementation goal. Assertions in consumer source and the example's printed
messages are intended behavior, not observations from execution.
