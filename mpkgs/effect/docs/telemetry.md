# Telemetry

Telemetry is selected through `R`: `HasLogger.LoggerType` and
`HasTracer.TracerType` identify typed services, and `HasClock.ClockType`
provides monotonic span timestamps. Effects remain cold until run. The existing
Effect cursor drives pending work; telemetry creates no executor.

`Logger[B]` stores an audited owning `Logging` backend in caller-selected shared
storage. `Tracer[B]` does the same for `Tracing`. This generic backend is a Mojo
implementation choice: an origin-generic `write_prepared` method keeps a borrowed
message and its prepared context valid for exactly the callback. No erased
callback strips those origins. Constructors infer `B` from the backend argument.
A backend containing a local pointer is rejected at construction; an owning
`SharedSlot` capture is accepted.

## Records and services

`Annotations` owns a stock `Dict[String, String]`. `SharedAnnotations` provides
immutable canonical `count`, `entry`, `get`, checked `try_clone`, and
`from_prepared_owner`. Ordinary annotation construction takes selected controls.
Annotation overlays retain immutable owners in an R-admitted merge cell rather
than allocating copied strings. Later overlay values replace inherited values.
Empty overlays return the original Effect.

`SpanId` supports selected-control owned text, allocation-free `from_u64`
(16 lowercase hexadecimal digits), borrowed `as_str`, equality, hashing, and
checked aliases. `TraceContext` contains annotations and an optional span.
`TraceSnapshot` retains either the complete context or the exact retention
refusal; failed capture never becomes an empty successful context. Context
and prepared snapshot display exposes counts, not annotation secrets.

`TelemetryText` holds static text, an R-admitted owned `String`, or checked UTF-8
`SharedPreparedBytes`. `LogEvent` owns its message and context;
`PreparedLogEvent` borrows both. Levels are `debug`, `info`, `warn`, and `error`.
`Logger.new`, `new_with_storage`, and `new_prepared` accept the backend and selected
controls. `prepared_layout()` reports the exact admitted backend payload layout;
its pool and diagnostics retain their separately selected storage.

Ordinary `Logging` implements `redact(SharedAnnotations) raises Defect ->
Annotations` and `write(LogEvent) raises Defect`. Prepared backends set
`prepared = True`, implement `redact_prepared(source, mut output)`, and implement
origin-generic `write_prepared(PreparedLogEvent[message_origin, context_origin])`.
`enabled` checks the minimum level. `emit_prepared` on an ordinary backend returns
`UnsupportedRunContract`, including for a filtered level. On a prepared backend,
filtered events acquire no snapshots. Accepted prepared emission needs two free
snapshot slots: captured input and redacted output. A refused output or ignored
append failure prevents the writer from running. `emit` isolates storage refusal
as `LibraryDefect.ProviderCapacityFull`; `emit_prepared` returns the exact
`MemoryError` to its caller.

`Tracing` implements `start(SpanStart) raises Defect -> Optional[SpanId]` and
`finish(SpanFinish) raises Defect`. Set `redacts = True` and implement `redact` to
select separate redaction; `new_with_start` delegates that responsibility to
`start`. Both ordinary and selected-storage constructors are available, with
checked aliases and diagnostic getters. An annotation frame is admitted before
calling a separate redactor and retained through the start/write callback even
when the returned map is empty. Redaction failure skips start. `None` from start
legitimately suppresses a span.

`SpanStart` owns its name, parent, annotations, and start time. `SpanFinish` owns
its ID and records `succeeded`, `failed`, `defected`, `interrupted`, or `abandoned`,
plus `cleanup_failed` and the settlement timestamp.

## Diagnostics and physical preparation

`Diagnostics(capacity, overflow, controls, values)` shares an ordinary owning FIFO
of complete `Defect` values. Its logical capacity is `unbounded()` or positive
`bounded(n)`; its actual growing `PreparedValues` storage is selected explicitly.
`discard_oldest` and `discard_newest` increment a saturating loss counter once per
discard. `drain()` moves the queue into independently owned R-backed storage;
`discarded()` is cumulative. Physical ordinary queue growth refusal also drops
the incoming diagnostic and increments loss; it does not affect the application
outcome.

`PreparedDiagnostics.prepare(states, message_region, text_backing,
snapshot_region, table_backing, controls, capacity, overflow)` provisions message
bytes, the live queue, and complete drain pages before use.
`PreparedDiagnosticCapacity(entries, messages, bytes_per_message, snapshots)`
requires positive entries/messages/snapshots and permits zero text capacity.
`storage_bytes()` reports the matching component storage geometry, excluding
external plan bookkeeping.

`try_record`, both `try_record_format` forms, and `record_defect` publish a complete
message or return `PreparedDiagnosticError.Memory`/`.Formatter`. A physical
formatting refusal takes priority over a simultaneous formatter error. The
callback form raises `DiagnosticFormatError`. Discard-newest checks a full queue
before checking out text or calling the formatter. Every staging/formatting
failure increments loss once. A diagnostic retains its kind, complete selected
message, panic truncation flag, and original panic length. `try_drain()` admits a
whole page before removing anything; a refused drain leaves the queue unchanged.
Dropping the final snapshot clears its initialized entries before returning the
page, so message cells become reusable immediately.

`with_prepared_diagnostics` selects a prepared instrumentation sink for a logger
or tracer. Callback `Defect` values are isolated from the application outcome.
If this selected sink fills, its discard count increases; telemetry does not fall
back to ordinary diagnostics. Native process-aborting Mojo panics are not
recoverable through this typed callback boundary. In particular, the current
nonraising `Clock.now()` contract offers no clock-abort recovery equivalent to
Rust `catch_unwind`; no external runtime shim is used.

`PreparedTracePool.prepare(snapshot_region, backing, controls,
PreparedTraceCapacity(snapshots, annotations, bytes_per_snapshot))` admits fixed
snapshot bytes and publication controls. The public byte budget excludes the
separate eight-byte span-length header. Zero snapshot/annotation capacities are
permitted. `try_capture` copies a borrowed execution context;
`try_store(span, pairs)` sorts keys and keeps the last duplicate;
`try_store_with_context` adds inherited values and later overlays.
`try_write(span, callback)` admits output before the callback and returns its
value beside the snapshot. `PreparedTraceAnnotations.push` preserves callback
order and duplicate entries; its first failure is sticky. No refused output is
published even if the callback ignores that error.

`PreparedTraceContext` offers checked aliases and borrowed span/entry/get views;
`get` returns the first stored match. `to_context()` retains the same immutable
bytes for runtime annotations and span text, without copying strings. Its runtime map view is canonical and keeps the first
stored value for duplicate redactor keys. Keeping any
checked snapshot/context/span alias keeps the original occupied byte cell live.

## Effect composition

`trace_context` captures the current complete context. `log` captures context
before emission; context retention refusal is an application `Defect`, whereas
backend instrumentation defects stay in diagnostics. `annotate` merges child
annotations. `with_span` installs a started span only while polling its child.
Each pending poll restores the parent's context before returning, so siblings and
the caller retain their own facts. Ordinary and protected child contexts inherit
owned tracing facts through the existing `RunContext` fork.

Span settlement runs after body cleanup. Full failure reasons remain unchanged;
status reads the primary reason, and finalization separately sets
`cleanup_failed`. The operation retains the originally selected tracer, including
when the environment subsequently selects another tracer. Cancellation settles
accepted body/cleanup work before finish. Driver loss settles protected work and
finishes once with `abandoned`; dropping an unfinished span has the same terminal
guard behavior. Cleanup bounds propagate from the wrapped recipe.

The same operations are available directly on Effect: consuming
`.annotate[on_memory](annotations, storage)` and
`.with_span[on_memory](name, storage)`, plus static
`Effect[TraceContext,E,R].trace_context[on_memory](storage)` and
`Effect[NoneType,E,R].log[on_memory](level, message, storage)`. Logger/tracer/clock
capabilities remain part of the unchanged static `R`. The prepared methods are
`.annotate_with_storage(construction, annotations)` and
`.with_span_with_storage(construction, name)`.

The ordinary helpers take the existing `on_memory` callback and selected recipe
storage. `annotate_with_storage(body, construction, annotations)` and
`with_span_with_storage(body, construction, name)` also accept a genuine
`EffectConstruction[E,R]`: its capacity mapper is independent of the body mapper,
and the pending terminal frame is admitted before instrumentation starts. These
helpers compose through the existing typed `prepared` DSL factory; no extra
public Effect parameter is introduced.

## Focused verification

Build the package, then run the canonical consumer:

```sh
pixi run --manifest-path mpkgs/effect/pixi.toml package
pixi run --manifest-path mpkgs/effect/pixi.toml mojo run -I dist/mojo -I mpkgs/effect/tests/telemetry mpkgs/effect/tests/telemetry/run.mojo
```

The runner covers context owner/refusal retention, ordinary/prepared diagnostics,
canonical prepared trace merging, real bounded refusal, lazy typed backends,
selected diagnostic routing, parent context restoration, same-tracer settlement,
full body/cleanup failure status, cancellation, and abandonment. The external
`compiler/fail/telemetry_borrowed_backend.mojo` pairs with the owning backend
consumer and rejects capture of a local borrow.
