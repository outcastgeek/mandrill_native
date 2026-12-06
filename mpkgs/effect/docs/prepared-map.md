# Prepared batch mapping

`MapPreparedBatches[P, F, Mapper]` maps an owned `PreparedBatchPull` through a
serial `PreparedBatchTransform`. The source item must match `F.Input`, and both
roles must use the same error type. The mapped item is `F.Output`.

Construct it with
`MapPreparedBatches.prepare(source^, output_pool^, transform^, on_capacity, storage)`.
Preparation admits a cleanup record through the selected storage before mapping
starts. A checked-out output batch is admitted before pulling upstream. If no
output slot is available, the capacity mapper receives the physical refusal and
the source has not advanced. The complete input batch must fit the output batch;
an insufficient width returns a capacity failure while retaining untouched input
for retry. Both pools and all retained application payloads require owning
capture evidence.

The mapper starts one item at a time in source order and retains its operation
across pending polls. It publishes a Values chunk only after the whole input
batch maps successfully. An item failure preserves its complete failure reason
and retires the partial output and unread input. Empty Values remains an empty
Values chunk; only End terminates the batch source.

`PreparedBatchTransform` exposes `start(input^)`, `poll_value(context)`,
`request_interrupt()`, and `poll_close(context)`. Polling returns full typed
`Exit` values, preserving interruption, defects, provider failures, and
finalization custody. `NativeBatchTransform` adapts an owned native operation
factory. `EffectBatchTransform[A, B, E, R, transform](environment^)` instead owns
the selected R and executes the `Effect[B,E,R]` returned by
`transform(input^, environment)`. Construction remains cold until value polling.
The Effect cursor receives the caller's existing RunContext, including selected
work/cleanup storage and readiness; the adapter does not create an allocator or
scheduler.

The engine calls `start` only after the preceding value has settled and before
close. Direct protocol implementations must preserve that serial ownership
contract. Polling resumes the same accepted item rather than starting it again.

Close interrupts the transform and source, polls transform settlement before
upstream close, and retains both input and partial output until settlement.
Both close exits participate in the existing ordered cleanup combination using
the record admitted at construction. A bare transform interruption acknowledges
close; structured cleanup failures remain available to the enclosing consumer.
Active transform close polling temporarily exposes the close cancellation at
base mask zero, while an Effect graph retains its own cleanup mask. The adapters
restore the caller's mask and cancellation flag after each poll and retain its
work, cleanup, and readiness authorities.

[`examples/prepared_map.mojo`](../examples/prepared_map.mojo) constructs an owned
number iterator, `PreparedBatchIterator`, an Effect mapper that allocates its
recipe through application-selected R memory, and `FlattenPreparedBatches`.
`StreamAdmission` and `CollectOperation` then consume the actual mapped stream,
close it, and publish collected values. Its output values are 10, 20, 30, and 40;
printing reads the collected result rather than bypassing the pipeline.

Effect-local `build-prepared-map` depends on four compile-only tasks:

- `build-prepared-map-values`: `tests/stream/prepared_map.mojo`
- `build-prepared-map-close`: `tests/stream/prepared_map_close.mojo`
- `build-prepared-map-effect`: `tests/stream/prepared_map_effect.mojo`
- `build-example-prepared-map`: `examples/prepared_map.mojo`

Each uses `mojo build` and depends on package preparation, with no program run in
the build alias. `test-prepared-map` aggregates the three matching runtime test
tasks; `test-example-prepared-map` executes the example. They belong to the
runtime `test` aggregate. These tasks are registered for the whole-plan runtime
gate; this change does not execute them or establish runtime behavior.
