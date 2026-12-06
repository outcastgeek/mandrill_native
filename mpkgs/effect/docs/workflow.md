# Workflow

Workflow's T03 implementation, required test/example source and compilation
milestone is complete, bringing the implementation count to **15/20**.
The reference is the [current Rust export list](../../../crates/effect/src/workflow/mod.rs)
and the operation bodies behind it. Tests, examples and emitted binaries remain
unexecuted under the whole-plan gate; compile/link results are not runtime results.

## Providers and recorded state

The public `MemoryWorkflowEngine[B]` from `effect.workflow` supplies ordinary
and independently prepared volatile storage modes. B implements the owned
`EncodedValue` role; the facade retains the checked distinct identity roles.
Ordinary `new(memory)` / `default(memory)` grows selected-R
definition/run tables and all five histories through `CacheList`, with no
compile-time table/history quotas. `try_clone()` retains the same locked state.
Ordinary reconstruction starts fresh revision/retained-byte accounting while
retaining the actual metadata and byte owners.

The retained `PreparedWorkflowEngine[B,definitions,runs,history]` typed alias is
the older fixed-state layout with a shared history width. The independent path
now has source in
[`PreparedWorkflowCapacity`](../effect/workflow/memory_engine/capacity.mojo) and
[`PreparedWorkflowStorage`](../effect/workflow/memory_engine/prepared_storage.mojo):
definitions/runs, five independent per-run history counts, pages/records-per-page
and three byte bounds. `MemoryWorkflowEngine.prepare(plan,capacity,controls)`
selects actual table/history loans. Direct capacity/storage and the full prepared
provider consumers compiled and linked, including independent history loans, all
three byte bounds, aggregate refusal/retry, revisions and descendant storage.
The public planner is `prepared_workflow_storage_bytes[B](capacity)`, which
delegates the same actual layout calculation. Normal callers do not name the
internal erased key carrier. Ordinary `new` does not acquire prepared quotas.

The providers implement registration, start/inspection, fenced transitions,
completion, cancellation/force interruption, child links/waits, signals,
deadlines, compensation, race records, resume and shutdown. Full snapshot
methods use caller-selected output memory. `snapshot_all(mut output,memory)` and
`definitions(mut output,memory)` now delegate to
[catalog](../effect/workflow/catalog.mojo): output capacity is preflighted and all
retained rows are staged before append. Run output follows canonical key order;
definitions follow identity then version. The both-provider catalog consumer
compiled and linked; its output-preservation assertions remain unexecuted.
The new public typed overloads accept
`PreparedValues[WorkflowSnapshot[B]]` and
`PreparedValues[WorkflowRegistration[B]]`, respectively, using the types from
`effect.workflow`. They raise `Variant[WorkflowError,MemoryError]` and stage all
checked projections before appending. They require no erased IDs or casts from
normal consumers. The current typed catalog consumer compiled and linked for
both ordinary and fixed providers, including unchanged-prefix refusal and all
five history projections. No assertion was executed.

Registration compares identity, nonzero version and compatibility bytes. An
identical start requires the same handle, input and compatibility. Running
claims advance the checked UInt64 execution fence; stale checkpoints fail before
mutation. Recorded attempts retain their original input and complete encoded
domain outcome. Identical repeats are idempotent. Memory providers are
process-local and do not imply the warranty expressed by `DurableWorkflowEngine`.

`WorkflowDefinitionId` uses role-distinct `TextIdentity`.
`IdentityTextError.Empty` supplies the Rust `WorkflowIdentityError::Empty`
validation, including Unicode whitespace-only names. Native byte input also
checks UTF-8; the shared error name does not omit the validation. The current
`WorkflowOutcomeKind` source is a closed two-value discriminator, and
`EncodedWorkflowOutcome.kind` uses it rather than arbitrary Int tags. Its
positive consumer compiled, and its integer-tag companion was rejected at the
intended constructor call; no executable was run.

## Definitions, activities and composition

[`WorkflowDefinition[I,A,E]`](../effect/workflow/definition.mojo) owns identity,
version, compatibility, input/success/error codecs and ParseLimits. Its JSON and
byte operations reuse Schema's codecs, writer and parser. Codec errors retain
schema/malformed-JSON details separately from byte-limit, identity and version
mismatches.

[`TypedWorkflowDefinition`](../effect/workflow/execution.mojo) supplies typed body
execution; `ResumableWorkflowDefinition` accepts a `WorkflowStep` that completes
or suspends. Results distinguish completed domain outcomes from ready, busy,
suspended, cancelled and abandoned states. Execution retains claim/reset guards
and original body error/cleanup custody. Mapped execution selects the caller's
target error while retaining the original source capacity policy.

[`WorkflowActivity`](../effect/workflow/activity_definition.mojo) and
[`run_activity`/`TypedWorkflowActivity`](../effect/workflow/typed_activity.mojo)
record named nonzero attempts. Recorded outcomes decode without calling the
body again. An external action that finishes before an unacknowledged journal
append may run again on recovery; its stable identity/attempt is the application's
idempotency key. Engine, codec and body errors remain distinct.

[`Durable`](../effect/workflow/durable.mojo) is the restricted workflow carrier.
It supplies lazy factories, affine result/success producers, map/map_error and
flat_map, plus the [DSL](../effect/workflow/durable_dsl.mojo) for traversal,
activity, signal, deadline, child wait, retry, parallelism and race. Native bodies
use the supported graph-aware coroutine adapter: bind returns cold readiness,
`__await binding` suspends, and `binding.take_exit()` transfers the complete typed
result afterward. Selected storage and actual owning task environments remain
in use; no implicit application R copy is imposed.

[`DurableDeferred`](../effect/workflow/durable_deferred.mojo) implements typed
complete/wait/inspect. A logical wait records suspension rather than starting a
polling worker. [`DurableClock`](../effect/workflow/durable_clock.mojo) supplies
wait_until, schedule, clear, wake_due and wake_one, using R's clock.
[`DurableChild`](../effect/workflow/children.mojo) links identity/input before
execution and retains child-domain, body and engine channels.

[`WorkflowCompensation`](../effect/workflow/compensation.mojo) registers identity
and order before invoking its body, replays completed outcomes and verifies the
completion acknowledgement. `on_failure` retains the original together with
compensation domain/execution/defect/interruption or full ordered finalization.
Bare native infrastructure reasons retain original and unchanged reason in
admitted source-cause custody.

[`DurableBranch`/`DurableRetry`](../effect/workflow/durable_retry.mojo) replay named
activity attempts and retry configured domain failures.
[`DurableParallel`](../effect/workflow/durable_parallel.mojo) uses bounded MAX
fan-out and input-ordered results. [`DurableRace.first`](../effect/workflow/durable_race.mojo)
uses the canonical scoped terminal race, settles the loser and records the
winning activity/attempt before returning its outcome. Reconstruction runs only
the recorded winner. Mapped entry points select caller error types; checked
identity-retention refusals retain the original branch error.
Parallel and race environments supply `HasTaskEnvironment` and
`HasMAXTaskProvider`; `task_environment()` returns an owning task context
retaining the selected services. This does not impose `Copyable` on R or its
application payloads.

## Reconstruction, pages and integrations

Public ordinary reconstruction uses
[`restore_memory_workflow[B]`](../effect/workflow/memory_engine/typed_replay.mojo)
from `effect.workflow`. It consumes
`PreparedValues[WorkflowRegistration[B]]` and
`PreparedValues[WorkflowSnapshot[B]]`, followed by selected memory, optional
`TypedWorkflowReplayPolicy[B]` and optional `UtcMillis`. The default policy is
Strict. `TypedWorkflowMigration[B].new(source,target,transform,memory)` retains
an owned transform from public `WorkflowSnapshot[B]` to the same public type;
`TypedWorkflowReplayPolicy[B].migrate(migrations,memory)` retains its owned
migration collection. Normal Strict and Migrate callers need no erased IDs,
internal projection methods or casts. The current typed consumer compiled and
linked both Strict reconstruction and a real typed migration callback.

These entry points reuse the same canonical
[ordinary reconstruction](../effect/workflow/memory_engine/replay.mojo): record
validation, all five histories, cross-run child ownership/handles/input and
cycles, activation-local Running/Abandoned reset, and eligible-wait recovery.
Current Rust reconstructs ordinary engines only; no prepared restore API is
inferred.

[Typed pages](../effect/workflow/memory_engine/pages.mojo) use
`read_memory_history_page(engine,run,cursor,limit)`, where engine is the public
`MemoryWorkflowEngine[B]`, run is `WorkflowRunId`, and cursor is an optional
`MemoryWorkflowHistoryCursor[B]`. `MemoryWorkflowHistoryPage[B].records()`
borrows a view with `len()` and checked `get(index)` returning the public
five-arm `WorkflowHistoryRecord[B]`. `into_next_cursor()` transfers the
continuation; the same physical page row remains leased until the page retires.
The focused typed-page consumer compiled and linked, including retained records,
page reuse/exhaustion and revision fencing. Ordinary `new` has no page pool and
returns UnsupportedRunContract for paging an existing run, matching Rust.
[Shutdown](../effect/workflow/journal/shutdown.mojo) distinguishes preserve for
recovery from force interruption.

[`DurableQueue`](../effect/workflow/durable_queue.mojo) composes PersistedQueue
with typed deferred completion: enqueue, claim/decode, retry, dead-letter,
handler, complete and acknowledge-recorded paths are implemented. Completion
records the workflow result before queue acknowledgement. The required wrapper
checks the actual queue/engine physical-durability markers. The closing-wave
inspect, dead_letters and requeue methods now have source on both wrappers;
inspection returns an optional record, scans retain records, and requeue returns
a closed settlement outcome. The current consumer compiled and linked all three
methods on both wrappers, including reusable reads and affine requeue refusal;
its assertions remain unexecuted.

[`WorkflowProxy`](../effect/workflow/proxy.mojo) supplies typed command/reply,
reserved snapshot replies, dispatch/handler/entity registration and the actual
EntityProxy submit/poll/acknowledge transport. It checks the command run against
the entity address. This transport does not make a memory engine crash durable.

## Evidence and current status

Permanent consumers instantiate typed/resumable execution, native Durable
bodies, activities/signals, compensation, children/clock, retry/parallel/race,
snapshots/pages, ordinary reconstruction/migration, shutdown, queue and proxy.
The [named-activity example](../examples/workflow_durable.mojo) supplies a concrete
caller environment. Passes apply to their reported source points; they do not
verify later edits or execute assertions.

Source and focused compile/link results now cover the three confirmed closing
gaps: bulk catalog output, independent prepared capacity/storage and queue
forwarders. Public typed catalog, restore and Migrate boundaries also have
current compile/link passes. The current package also compiled successfully
(verified SHA256 `d56b8cc42ef2e361518ceb224faebeb0f08757175d75f24aeb73fe58e61f1711`).
The final public artifact consumer compiled and linked with `-O0` and only
`-I dist/mojo` (check 76214); the refreshed current race and combined DSL-parallel
consumers also compiled and linked.
The full prepared provider, catalog and closed outcome discriminator checks have
reported compile-only results. These are
existing U14 contracts, not new requirements. Runtime remains deferred, and all
full-plan requirements remain binding; this does not complete the full goal.
RPC is the next sole feature.
The [Workflow closure note](../../../scratch/plans/mojo-effect-core-2026-12-06/evidence/workflow-source-closure.md)
records final package/consumer evidence and cleanup.
The [T03 evidence table](../../../scratch/plans/mojo-effect-core-2026-12-06/ledger.md#t03-current-source-reconciliation)
tracks the corresponding source and compile results.
