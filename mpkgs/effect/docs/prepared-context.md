# Contextual prepared streams

`with_prepared_context(source^, context^)` wraps an owned `PreparedBatchPull`
with an owned `FutureContext` and infers the source type. The equivalent explicit
entry point is `ContextualPreparedBatches[P].prepare(source^, context^)`.
Preparation reserves a cleanup record through `context.cleanup` before polling
the source. Physical admission failures retain their `MemoryError` facts.

The FutureContext supplies owned work memory, cleanup memory, tracing, and
cancellation. Each source poll uses those selected capabilities while retaining
the caller's existing readiness machinery. After polling, the caller's context
is restored. The wrapper does not replace the source's wake channel, clear
another cancellation source, or introduce an executor. Cancellation forwarding
metadata uses the selected work memory; checked admission can refuse.

Cancellation requested or observed closed before a pull or while it remains
pending closes the source under protected cleanup
before publishing Interrupted. Pending close retains the source and its accepted
work. Close failure preserves complete cleanup custody with the interruption;
a source failure already observed in the same poll remains the primary failure.
After cancellation settles, subsequent batch pulls remain interrupted. Empty
Values and End retain their existing distinct meanings. `poll_close(context)`
uses the same selected cleanup authorities and preserves the caller's context.

`FutureCancellation.is_closed()` observes invocation-scope closure;
`is_ready()` means requested or closed. Fresh `FutureContext._prepare` creates
the scope owner, whose normal/loss/abort retirement closes only after accepted
graph/native settlement and before terminal publication. Normal closure does
not set `is_requested()`. Clones are listeners and cannot close the scope early;
moves and `take_cancellation()` transfer the original ownership. Manually
assembling the four-field FutureContext with a listener creates no additional
scope owner. If closure becomes visible only after a successful source result
was observed, that success is delivered and the next pull interrupts; a late
request can still replace that success with Interrupted.

The wrapper composes with existing batch transforms and consumers.
[`examples/prepared_context.mojo`](../examples/prepared_context.mojo) builds:

1. An owned iterator and `PreparedBatchIterator`.
2. `EffectBatchTransform` and `MapPreparedBatches`, with a real pending
   `Effect[Int,Int,Application]` for each input value.
3. `with_prepared_context`, `FlattenPreparedBatches`, and the existing
   `StreamAdmission`/`CollectOperation` path.

The Application R owns independent work and cleanup banks plus its trace.
The example uses the existing `RunFrames._configure_context` and
`FutureContext._prepare` native preparation helpers to retain those selections;
it does not construct raw wake pointers or another scheduler. It clones the
independent cancellation handle before transferring the FutureContext into the
stream. The success path prints the collected values 10, 20, and 30. The second
path requests cancellation after the first pending poll, observes Interrupted,
and shows that cancellation remains requested while the caller's RunContext
remains uncancelled with its original empty trace.

Effect-local `build-prepared-context` depends only on the compile tasks
`build-prepared-context-values`, `build-prepared-context-close`,
`build-prepared-context-wake`, `build-prepared-context-effect`, and
`build-example-prepared-context`. They use `mojo build` and existing package
preparation, without executing a test or example. `test-prepared-context`
aggregates the four corresponding runtime test tasks;
`test-example-prepared-context` executes the example. Both belong to the runtime
`test` aggregate and remain subject to the whole-plan execution gate.

This documentation and task registration do not establish runtime, cancellation
race, wake, or physical accounting results. Compilation and execution evidence
must identify the actual packaged consumer and artifact separately.
