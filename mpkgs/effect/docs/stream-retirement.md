# Prepared stream retirement

The stream/sink reference inspected for this pass is the current Rust source at
revision `41818eeb0383b601f06a63f1ebec79febf1f88c9`:
`crates/effect/src/stream/prepared.rs` and `crates/effect/src/sink/prepared.rs`.
Rust reserves batch output before iterator advancement, mapping callbacks, or
upstream pulls; a refused iterator checkout can be retried without advancement.
Prepared collect retains its output slot, and prepared fold admits the actual
accumulator before initialization. Returned values retain their physical backing.
Rust's contextual pull drops the pending pull on interruption and explicitly
requires a native source's scope or provider to retain and cooperatively settle
accepted asynchronous work. Rust's prepared pull trait has no `poll_close`;
Mojo's close protocol provides that ownership boundary explicitly.

## Lazy admission and accepted ownership

`collect_stream`, `take_stream`, and `fold_stream` construct cold Effects. Running
them obtains output/accumulator storage and `StreamAdmission[P]` from the selected
R memory before source callbacks. Admission reserves the concrete source,
`CleanupRecord[E]`, shared retirement state, native driver payload, wake cells,
and inline Task storage. The standard-library task is created at admission and
waits on its start wake. Failure of Effect's checked physical reservations returns
a structured refusal before the source factory runs. Native task creation retains
the dependency allocation boundary described below.

`take_stream` with capacity zero admits its empty output and never opens a
source. Fold admission precedes both its initializer and source factory. A
successful source factory transfers the initialized source and reserved cleanup
record into the already admitted retirement owner without further admission.
The source owns its service handles and pending work; it cannot retain a borrowed
R through the checked capture interface. A refused direct pull can be retried;
a consuming sink instead records the failure and starts close.

## Close and terminal publication

`begin_close` retains the first primary exit. An already retained failure is
preserved when cancellation or driver loss follows. A successful primary can
become interruption when cancellation is observed before close settles.
`poll_close` polls the retained source with `mask_depth` incremented, then
restores the caller's depth, including pending polls. Cancellation therefore
cannot bypass source retirement. Interruption reaches `request_interrupt` at
most once per stream owner.

The source and cleanup reservation remain live while close is pending. Once
close returns, `finish_cleanup` combines the primary exit and the complete close
failure, including existing cleanup custody, without classifying or replacing
its channels. The source is then destroyed and the report is retained until
consumed. Collect/fold publish only after close; driver loss uses their defect
7101/7201 and preserves a preceding primary plus later cleanup failures.
Abandonment has no remaining consumer: its report is destroyed after settlement.
A consumed report is not delivered twice; subsequent closed observations produce
successful end/unit.

Collect and fold abandonment destructors retain their output/accumulator through
source retirement. Individual failure branches may discard already owned output
items before close; those items are distinct from accepted work still owned by
the source. Returned successful `StreamBatch` and `FoldValue` retain their own
slots independently after the source is gone.

## Native handoff and final ownership

`PreparedStream` owns `_StreamShutdown`; the shutdown owner retains the shared
state and one `_ServiceDriver`. The worker also retains the state through its
payload. The state has no reference back to the driver or stream owner. Direct
source polls occur while the worker is cold. Destruction or driver loss stops
direct access, notifies the start wake, and consumes the existing task through
`wait`; report access resumes after the join. No task retry, replacement task,
synchronous sleep loop, or late Effect-owned allocation is used in this path.
Dropping an unopened admission activates an empty worker and joins it without
calling a source. Explicitly completed sources likewise require no more source
polls when the task is finally joined.

The worker awaits an armed readiness wake between pending close polls. When a
source does not arm a wake it uses the existing native scheduled suspension
fallback. Native waiting may help execute queued work; current source alone does
not prove progress for every selected worker configuration. Sources must provide
a close protocol that eventually settles their accepted work.

## Context boundary

Explicit `poll_close` calls preserve the supplied RunContext and its readiness
channel within each poll. The preadmitted worker has its own protected
RunContext and wake. Abandonment and driver loss use that context; they do not
capture the previous caller's arbitrary poll context, work/cleanup selection, or
trace. This retains the prior fallback's fresh-context boundary. The source must
own the service and storage handles needed to settle accepted work. Its close
protocol must arm readiness for the context supplied to that close poll; it
cannot rely exclusively on a listener associated with an earlier caller's
channel. Masking protects cleanup without replacing source-owned handles.

## Allocation and evidence boundaries

Effect-owned source/control/cleanup/output slots and inline native Task storage
come from the selected prepared memory. The compiler coroutine frame and AsyncRT
chain retain their existing native runtime allocation paths. Preadmitting the
Task's inline storage does not route those internal allocations through R, make
their refusal fallible, or establish whole-program allocation compliance. This
stream change introduces no allocator, executor, custom FFI, dependency, or
native-build change.

The current pass provides source changes and compile-only specialization checks.
Runtime tests, examples and probes remain deferred until all required plan
implementation, test and example code is present. Earlier test executions in the
[stream fixture README](../tests/stream/README.md) remain historical evidence;
they do not qualify this replacement. `native_retirement.mojo` expresses the
same-queue producer, protected-close, exact interruption and driver-loss/report
assertions for eventual runtime qualification. Compiler success does not prove
those assertions or native allocation routing.
