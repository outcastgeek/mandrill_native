# Prepared event journal

`PreparedMemoryEventJournal` is a volatile, process-local journal with selected stream, payload, and replay-page inventories. It implements the current prepared journal's synchronous methods. The ordinary journal supplies the native `EventJournal` and `JournalCompaction` capability adapters; the prepared Rust type has no such trait implementations.

The implementation is in [memory_journal_parts/prepared.mojo](../effect/eventlog/memory_journal_parts/prepared.mojo), with [owned metadata and closed decisions](../effect/eventlog/memory_journal_parts/prepared_types.mojo) and [stream state](../effect/eventlog/memory_journal_parts/prepared_state.mojo). The earlier fixed prototype in `memory_journal.mojo` remains a compatibility implementation; it is not the runtime-capacity constructor described here.

## Capacity and selected memory

Import the delivered constructor and capacity types directly:

```mojo
from effect.eventlog.memory_journal_parts.prepared import (
    PreparedMemoryEventJournal, PreparedMemoryJournalCapacity,
)
from effect.eventlog.memory_journal_parts.types import MemoryJournalCapacity
from effect.eventlog.types import EventOutcomeKind
```

`PreparedMemoryJournalCapacity` has these runtime fields:

| Field | Selected resource |
| --- | --- |
| `journal.streams` | Maximum distinct streams; each has preinitialized entry and identity-index backing. |
| `journal.entries_per_stream` | Maximum live entries in each stream. |
| `journal.tombstones_per_stream` | Maximum retained compacted event IDs in each stream. |
| `payloads` | Physical byte buffers shared by reservations, committed payloads, outcomes, receipts, inspections, and read pages. |
| `bytes_per_payload` | Fixed byte capacity of one payload or outcome buffer. |
| `bytes_per_identity` | Maximum byte length of each journal, aggregate, event, group, or tag identity on a new append. |
| `pages` | Simultaneous leased replay pages. |
| `entries_per_page` | Entry capacity of one replay page. |

Counts are positive. Byte limits may be zero. The identity index has checked capacity `entries_per_stream + tombstones_per_stream`.

`capacity.storage_bytes()` and `PreparedMemoryEventJournal.storage_bytes(capacity)` calculate the selected plan budget from compiler-derived layouts, allocator metadata, and alignment. The plan supplies stream records, per-stream entry/index buffers, the stream directory, payload cells and backing bytes, and replay pages. `prepare(plan, controls, capacity)` consumes regions from that plan.

`controls` is the caller-selected `PreparedMemory` used for shared state, byte-pool control ownership, immutable publication headers, and dynamic retention registration. Stable identity roots remain caller-owned. Those authorities are separate from the plan budget; a byte-limit check does not allocate identity backing. Construction and checked alias retention preserve their actual `MemoryError` refusals.

The constructor creates a dynamic `MemoryRetentionAuthority` with R-backed growth. It introduces no fixed retention-stream or consumer quota.

## Append and replay

This API excerpt assumes the caller has prepared `plan` and `controls`, an owned `PreparedEventHeader`, and encoded byte spans. The complete source consumer is [prepared_journal.mojo](../tests/eventlog/prepared_journal.mojo).

```mojo
var capacity = PreparedMemoryJournalCapacity(
    MemoryJournalCapacity(2, 2, 2),
    6, 64, 64, 1, 2,
)
var journal = PreparedMemoryEventJournal.prepare(plan, controls, capacity)
var append = journal.reserve_append(True)
append.extend_payload(payload_bytes)
append.extend_outcome(outcome_bytes)
var decision = journal.append_prepared(
    header^, expected, append^, Optional(EventOutcomeKind.Succeeded),
)
```

`PreparedEventHeader` owns `journal`, `aggregate`, `id`, `group`, `tag`, `version`, and `occurred_at`. The encoded payload and optional outcome accompany that header. `EventOutcomeKind` distinguishes succeeded and failed domain outcomes.

`reserve_append(with_outcome)` checks out the actual payload buffer and, when requested, a second outcome buffer. It also preadmits their immutable publication headers before an encoder runs. `payload_mut()` and `outcome_mut()` expose the admitted `PreparedBytes` to writers; check `has_outcome()` before using the latter. `extend_outcome` returns `UnsupportedRunContract` if no outcome buffer was selected.

The reservation carries weak, generation-checked journal provenance. It does not keep the journal state alive. A foreign reservation, or a supplied outcome kind without an admitted outcome buffer, is rejected as `PreparedJournalError.Memory(UnsupportedRunContract)`. `append_prepared` consumes the header and reservation. Publishing bytes uses the preheld headers, without another publication allocation.

The append decision is closed: committed, duplicate, conflicting event ID, compacted event ID, or stale cursor. Existing ID checks precede the expected-cursor check. A duplicate retains the original entry; changed header, payload, or outcome contents produce a conflict. New-entry identity checks, receipt retention, and destination checks finish before the stream is changed.

Use `inspect_prepared(stream, event_id)` to obtain missing, compacted, or present. A present entry retains the same encoded payload and outcome owners; it does not copy their bytes. `cursor_prepared(stream)` reads the head without checking out a page.

`read_prepared(stream, after, limit)` returns a closed complete-page, cursor-ahead, or history-truncated result. A positive `limit` exceeding `entries_per_page` is a physical collection-reservation refusal. Ahead/truncated decisions precede page checkout. A complete page exposes `entries()`, `next`, and `has_more` and owns a real page lease. Dropping it clears its retained entries before returning the page to the pool.

Receipts, inspections, and pages can keep payload buffers occupied after the journal removes an entry. The physical buffer becomes reusable only when its last retained owner retires. An unused append reservation returns its selected buffers when dropped.

## Retention and compaction

Obtain the authority from the journal itself:

```mojo
from effect.eventlog.memory_journal_parts.retention import ReplayRetention

var authority = journal.retention_authority()
authority.replay_policy(stream.try_clone(), ReplayRetention.discard_history())
authority.register(stream.try_clone(), consumer.try_clone(), checkpoint)
var permit = authority.permit(stream.try_clone(), through)
var compacted = journal.compact_prepared(permit)
```

`ReplayRetention` and `CompactionPermit` come from [memory_journal_parts/retention.mojo](../effect/eventlog/memory_journal_parts/retention.mojo). Registration and replay-policy updates preserve their retention-domain or physical-memory error channels.

Compaction checks the actual authority identity, locks that authority, validates the current replay and consumer checkpoints, and then locks the journal. A permit does not snapshot or bypass later retention updates. A foreign authority is rejected even if its stream and cursor match.

Head, boundary-overflow, and tombstone-capacity checks finish before mutation. Successful compaction retires live entries through the selected cursor, keeps their event IDs as tombstones, and advances the first available sequence. Retained inspections and pages remain valid. Subsequent reads distinguish truncated history from an ahead-of-head cursor; retrying a compacted event ID produces the compacted-ID decision. Repeated compaction of the same boundary makes no change.

`PreparedJournalError` keeps journal-domain failures and the original physical `MemoryError` in separate arms. `MemoryJournalError.Retention` retains the exact `RetentionError`. Capacity refusals do not become cursor, conflict, or success decisions.

## Typed prepared execution and evidence

[PreparedEventLog](../effect/eventlog/prepared_event_log.mojo) uses this journal with a `PreparedEventCodec`. Its writers borrow the admitted payload/outcome buffers. `execute` uses the caller's `EffectConstruction`, retains the original handler error role, and decodes a recorded outcome for duplicate replay. See the [real prepared execution consumer](../tests/eventlog/prepared_event_log.mojo).

Recorded compile/link checks used the Effect Pixi environment and `mojo build -O1`: the focused journal consumer passed after the retained-read and compaction implementations, and the prepared-event-log consumer passed against the real journal. These checks include the implementation and source assertions; they are not runtime verification. Tests, examples, and emitted binaries remain unexecuted under the whole-goal execution gate. Final package integration is tracked separately by the parent task.
