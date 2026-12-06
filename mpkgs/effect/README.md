# Mojo Effect

This package is being implemented against the current Rust Effect contracts. The public computation boundary is `Effect[A, E, R]`. A recipe describes delayed work. The running environment R supplies services, execution and memory. Application code receives a terminal success or typed failure and owns any delivered lease until it finishes using it.

**Current status: compile-only checking is required; the global execution gate
remains closed.** The user requires the code for everything to compile. Tests,
examples, compiler harnesses and probes must not execute until the entire plan's
implementation, test and example source is present. Test command blocks and
task names below describe deferred execution. Current behavior remains
unverified; historical ledger results do not qualify current edits.

## Toolchain and targeted builds

The package manifest pins Mojo `1.3.0.dev2026120405` and matching
`max-core 26.8.0.dev2026120405`. Build references below run from the repository
root. Set `EFFECT_TARGET` to one exact target name from `default_targets` in
`native_build/mojo.zig` before selecting a native build:

```sh
pixi run --manifest-path mpkgs/effect/pixi.toml zig build -p dist packages -Dlibrary=effect -j1
pixi run --manifest-path mpkgs/effect/pixi.toml build "$EFFECT_TARGET"
pixi run --manifest-path mpkgs/effect/pixi.toml build-shared "$EFFECT_TARGET"
```

The first command produces the full generic `dist/mojo/effect.mojoc` for Mojo
consumers. The native tasks supply `-j1` and build concrete exports into
`dist/<target>/` through Effect-local static/shared steps. Select one command
and one explicit target at a time; the native tasks retain an `all` default.
The [native packaging guide](docs/native-build.md) documents filenames,
compiler-runtime linkage, generic versus concrete instantiations, source
refresh and unresolved qualification. These are command references, not
current build or runtime evidence; runtime execution remains deferred.

The [implementation plan](../../scratch/plans/mojo-effect-core-2026-12-06/plan.md), [ledger](../../scratch/plans/mojo-effect-core-2026-12-06/ledger.md) and [coverage map](../../scratch/plans/mojo-effect-core-2026-12-06/coverage.md) record the work in progress and verified contracts.

## Source layout

Start at `effect/__init__.mojo` for the public API. Typed composition and outcomes live in `effect/core/`, physical storage and admission in `effect/memory/`, resource ownership and layers in `effect/scope/`, and async and parallel execution in `effect/runtime/`. Tests are grouped by responsibility under `tests/`. External compiler consumers live in `tests/compiler/` and combined runtime scenarios in `tests/integration/`.

## Package verification

```sh
pixi run --manifest-path mpkgs/effect/pixi.toml test
```

The test task runs the focused compiler and runtime checks, including receipt memory, graph depth, scope cancellation, async settlement, worker race, and latch admission. The compiler suite builds a fresh package and checks independent consumers in a temporary directory. A negative fixture requires a diagnostic at its marked expression. The recipe memory test uses the built package. It constructs a reusable recipe in one region, runs it against two independent environments, and verifies that physical refusal skips the first callback. The owned-run case carves recipe, execution, and receipt regions from one standard-runtime allocation and holds the receipt after closing the plan and retiring the driver and observer. A second scenario holds an output lease to occupy the application's receipt pool, observes `NoSlot` from another run, returns the lease, and retries the same recipe.

The [typed composition example](examples/typed_dsl.md) explains delayed input binding, fixed and data-dependent continuations, and typed capacity refusal. The [coverage map](../../scratch/plans/mojo-effect-core-2026-12-06/coverage.md) records which contracts have been verified.

The clock examples use environment-selected monotonic and UTC sources. The MAX runtime tests exercise typed preflight refusal and verify that a race waits for loser cleanup before publishing. [Clock and deadlines](docs/clock.md) · [Parallel execution](docs/parallel.md)

[Calendar scheduling](docs/cron.md) covers explicit zones, static and runtime
policies, growing R-backed results and reusable prepared pages. [Stable keys](docs/primary-key.md)
describes canonical domain identities and prepared byte ownership.
[Console output](docs/console.md) describes the R-selected shared output service,
retained I/O failures and prepared formatting. Their focused Pixi tasks are
`test-cron-calendar`, `test-cron-expression`, `test-cron-search`, `test-cron-pool`,
`test-primary-key`, `test-primary-key-prepared` and `test-console`.
The [Metric API](docs/metric.md) provides ordinary and prepared recorders,
R-backed snapshots and the `record_metric` Effect operation; its task is `test-metric`.
The [Config API](docs/config.md) provides ordinary and prepared sources, typed
codecs and validated missing-only defaults; its task is `test-config`.
The [Telemetry API](docs/telemetry.md) provides typed logger/tracer capabilities,
immutable context, diagnostics and prepared storage; its task is `test-telemetry`.
The [Encoding API](docs/encoding.md) covers ordinary and prepared bytes, framing,
NDJSON and schema binary codecs, including growing R-backed ordinary operations;
its task is `test-encoding`.
The [Schema API](docs/schema.md) covers typed codec directions, immutable ASTs,
JSON Schema export and checked ordinary/prepared/sink writers. Its
[caller-R workflow source](examples/schema_workflow.mojo) uses selected memory,
scalar and collection codecs, cold decoding and bounded structural output.
The [numeric workflow](examples/schema_numbers_workflow.mojo) and
[collection workflow](examples/schema_collections_workflow.mojo) show their
selected ordinary/prepared authorities. The
[declaration factory](examples/schema_derive_workflow.mojo) and
[decoding description](examples/schema_decoder_workflow.mojo) examples cover
those separate Schema entrypoints.
Compile checks and execution evidence remain separate; execution is deferred
while the global gate is closed.
The [Cache API](docs/cache.md) documents shared ownership, retention policies,
caller-planned storage and scoped loader operations; its focused tasks are
`test-cache-shared`, `test-cache` and `test-cache-prepared`.
The [DependencyCache API](docs/dependency-cache.md) covers dependency-driven
invalidation, retained and coalescing policies, prepared identity writers and
independent value storage. Its [native workflow source](examples/dependency_cache_workflow.mojo)
uses caller-selected R services and ordinary/prepared cache facades. Runtime
verification remains deferred under the global execution gate.
The [WeakCache API](docs/weak-cache.md) describes exact default/named partitions,
shared key-owner identity, consumer-held weak associations and prepared storage.
Its [native workflow source](examples/weak_cache_workflow.mojo) uses explicit
R-selected service and key ownership. Compile checks do not qualify runtime
behavior, which remains unverified while execution is deferred.
The [HTTP capability API](docs/http.md) covers selected transports, prepared
requests/headers/bodies, owned responses, read/close settlement and scoped Effect
operations. Its [native workflow source](examples/http_workflow.mojo) supplies a
bounded reference transport through the public capability traits; applications
can select their own provider. Compilation and runtime qualification are
reported separately; test and example execution remains deferred.
The [WebSocket capability API](docs/websocket.md) covers owned messages and
metadata, selected native transports, bounded assembly, prepared FIFO controls,
timed close and scoped disposal. Its [native workflow source](examples/websocket_workflow.mojo)
uses a regional mock provider and caller-selected storage/clock capabilities.
Compile-only checks remain separate from deferred runtime qualification.
The [Request and RequestResolver API](docs/request-resolver.md) documents stable
request identity, pending-work sharing, ordinary and prepared loaders, physical
inventories, ordered results and scoped native retirement. The
[RequestResolver workflow source](examples/request_resolver_workflow.mojo)
shows caller-selected R services, move-only array inputs and both loader forms.
The deferred `test-request` aggregate includes these focused task groups:

| Responsibility | Registered tasks |
| --- | --- |
| Identity and batch ownership | `test-request-roles`, `test-request-batch` |
| Index and physical inventories | `test-request-index`, `test-request-prepared-storage` |
| Mapping, cleanup and publication | `test-request-mapping`, `test-request-projection`, `test-request-publication`, `test-request-observation` |
| Loader and lifetime custody | `test-request-loader`, `test-request-lifetime`, `test-request-runners`, `test-request-scoped-loader` |
| Public resolver flows | `test-request-resolver`, `test-request-resolver-prepared`, `test-request-resolver-cancellation` |

These registered checks and the workflow source remain unexecuted for the
current source phase. A configured resolver's capacity callback handles
resolver-owned admission; generic Effect recipe, frame and output admission
still uses the Effect capacity policy. The API page describes that boundary.

The [Latch API](docs/latch.md) covers ordinary and prepared persistent signals.
The [prepared cleanup API](docs/prepared-cleanup.md) covers independent outcome
and frame quotas, bounded reports, preadmitted mapping and return notifications.
The [prepared oneshot API](docs/oneshot.md) transfers unique move-only payloads
through polling, native await or an Effect driver; its task is `test-oneshot`.
[Defects](docs/defect.md) preserve typed identities and owned diagnostics.
[External cancellation](docs/cancellation.md) selects R's request source while
preserving an already published host handle.

### Ownership across the driver boundary

Call `start_effect(policy, recipe, environment)` to move a recipe and its R into an admitted driver. The start step reserves a pending operation, a completion record and a context through R before business work starts. A construction or start admission refusal returns E through the recipe's capacity mapper. A successful admission returns a driver and a single-consumer observer. The driver holds the environment, recipe and graph cursor until settlement. The policy classifies structured failures at publication. A terminal result can transfer a lease that keeps its region alive after both driver and observer retire.

`test-recipe-memory` covers admission refusal and receipt delivery after driver and observer retirement. `test-pending-effect` covers an Effect that suspends, retains its graph cursor, then wakes a native Mojo observer. Native coroutine lowering on the pinned compiler still allocates its own frame. The stable admitted graph state and the consumer's native coroutine frame therefore have separate allocation evidence.

### Integrated scoped execution

The integration prepares its sealed work and receipt regions inside
`ProgramAllocator.active_region()`. The outer region reports the application
plan and a separate live lease while the observer owns its receipt. When
the application retires, the outer report shows only the separate lease.
Host coroutine and MAX allocation routing have separate evidence.

`test-scoped-timer-workers` compares explicit composition and the DSL using the same timer, worker, delivery, and cleanup callbacks. Each run builds two scoped resources and suspends on an R-selected timer before submitting work. Two independent MAX jobs complete out of order, and the receipt preserves input order. While the first receipt occupies the only delivery cell, both versions finish their jobs and release both resources before returning typed `NoSlot`. Releasing the held receipt allows both versions to succeed on retry. Cancellation after submission waits for accepted jobs and skips delivery in both versions. The test also fills the work region and verifies that submission stays cold. The work and receipt regions share one backing allocation. Releases happen in reverse order, and retiring both recipes returns active slots to zero. The native allocation evidence and its limits are documented in [Async execution](docs/async-run.md) and [Parallel execution](docs/parallel.md).

```sh
pixi run --manifest-path mpkgs/effect/pixi.toml test-scoped-timer-workers
```
