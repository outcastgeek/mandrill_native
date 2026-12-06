# EventLog projections

Projections replay journal entries into a state and checkpoint that the projection store publishes atomically. Folds run before compare-exchange, outside the store's publication gate. A failed decode, fold, or write does not publish the proposed state/checkpoint pair.

## Typed ordinary projections

Create `ProjectionCases[S, F].new(memory)`, then call `register(view, fold)` for each event definition or handled-event view. Registration retains the exact typed `EventDefinition` and callback in caller-selected memory. It rejects a duplicate group/tag, including a second registration with another version. `finish(key, version, initial)` consumes the nonempty case set and returns `Projection[S, ProjectionCaseError[F]]`.

Each case decodes both the payload and recorded success/domain outcome through its definition's matching binary identities and codecs. Its callback receives borrowed `S`, owned payload, and owned `Outcome[A, D]`, and returns `Outcome[S, F]`. State, payload, success, and domain-error types need no `Copyable` conformance. A recorded event without an outcome is a decode failure; it is not silently folded as success.

`projection.advance(construction, limit)` is a cold Effect. The caller's `R` supplies `HasMemory`, `HasEventJournal`, and `HasProjectionStore`; the store's associated state must equal `S`. The explicit `EffectConstruction` selects graph admission and capacity-error handling. The algorithm loads the current snapshot, checks its key/version, reads after its checkpoint, validates the returned stream positions and page bounds, and folds entries in order. It then compare-exchanges against the loaded checkpoint, publishing the complete new snapshot once.

`JournalReadLimit(value)` checks that the `Int` is positive and raises `InvalidJournalReadLimit` otherwise. It is required by both ordinary and prepared `advance`; an unchecked integer is not the public limit API.

| Result | Meaning |
| --- | --- |
| `Current` | The validated page is empty. Return the existing snapshot, or the initial state at the current checkpoint, without writing it. |
| `Advanced` | Compare-exchange committed the folded state and page checkpoint. `has_more()` reports the journal page's continuation flag. |
| `Conflict` | Another writer changed the expected checkpoint. The result retains the store's optional current snapshot; the caller decides whether to retry. |

Use `is_current()`/`is_advanced()` before `current_snapshot()`/`advanced_snapshot()`. These accessors raise `ProjectionAccessError` on the wrong result arm and return lifetime-tied immutable snapshot borrows. Ordinary snapshot state is an owning `SharedSlot[S]`.

`ProjectionAdvanceError[J, P, F]` distinguishes original journal/store/fold errors, truncated history, cursor-ahead, invalid journal reads, projection-key mismatch, unexpected event group/tag, event-version mismatch, and projection-version mismatch. The typed cases further distinguish unregistered cases, version mismatch, codec failure, and the original application fold error. Conflicting checkpoints are results; incompatible projection versions are errors.

Ordinary runtime storage is `MemoryProjectionStore[S].new(limit, memory)`. Its selected-R table grows as needed up to the runtime limit; fixed-capacity `MemoryProjectionStore[S, capacity].prepare(memory)` remains available. `MemoryProjectionStore[S].restore(limit, memory, snapshots)` retains and validates supplied snapshots through the same compare-exchange path, rejecting duplicate keys and preserving typed storage failures. `snapshots(output_memory)` returns caller-funded owning snapshots sorted by projection ID, then journal ID, then aggregate ID, using their canonical byte ordering. Runtime constructor/restore source compiled and linked with `-O1` (proof 71429); this is compilation evidence only.

## Prepared byte projections

`PreparedProjection[F].new(key, version, accepted, initial, fold, memory)` uses the same acceptance rules and atomic checkpoint contract over encoded snapshot state. The initial callback writes a `PreparedProjectionReservation`; the fold implements `PreparedProjectionFold`, receiving the previous immutable byte span, a borrowed `PreparedJournalEntry`, and a mutable output reservation. It returns `Outcome[NoneType, F]` and preserves the original application error.

`advance(journal, store, limit)` is a synchronous fallible prepared operation using `PreparedMemoryEventJournal` and `PreparedMemoryProjectionStore[projections]`. It retains the actual journal page throughout validation, folding, and store publication. For a nonempty page it reserves two snapshot byte loans before invoking folds, alternates them as input/output scratch, and publishes the final owner through compare-exchange. It does not copy journal entries into a second journal or release the page while entry borrows remain live.

Prepare the store with `PreparedProjectionCapacity(projections, snapshots, bytes_per_snapshot, identity_bytes_per_key)` and `prepare(plan, capacity, controls)`. Counts, byte storage, immutable snapshot publication cells, and metadata are funded by the supplied `MemoryPlan` and controls. Retained snapshots keep their actual byte loans; allow capacity for those owners as well as the two scratch reservations. Exhaustion remains a typed physical refusal rather than an implicit allocation fallback. Prepared results expose the same checked current/advanced snapshot access and continuation flag.

## Source and compilation evidence

The existing consumers are [projection.mojo](../tests/eventlog/projection.mojo), [projection_advance.mojo](../tests/eventlog/projection_advance.mojo), and [prepared_projection_store.mojo](../tests/eventlog/prepared_projection_store.mojo). The ordinary typed-case/full-advance consumer compiled and linked with `-O1`, including the retention-only definition clone chain. The prepared replay implementation is [prepared_projection.mojo](../effect/eventlog/prepared_projection.mojo). Its dedicated [prepared_projection_advance.mojo](../tests/eventlog/prepared_projection_advance.mojo) consumer compiled and linked with `-O1` (proof 16820), specializing real journal replay, two scratch byte loans, Advanced then Current results, page reuse, and retained page/snapshot owners after original handles retire. Those assertions remain unexecuted.

Compilation evidence does not establish runtime results. Test, example, and binary execution remains deferred under the whole-goal gate.
