# Authoring reusable Effects

`Effect[A,E,R]` is the boundary between library code and its consumer. A describes
owned success, E describes expected failure, and R supplies the services and
memory authority selected for that run. `effect.authoring` exposes inferred
entry points over the existing graph, resource, concurrency and scheduling APIs.
It adds authoring forms, not another runtime or allocation policy.

## Static roles and runtime captures

Put callback roles in compile-time parameters and captured values in ordinary
fields or arguments. Named thin functions can be selected with parameters such
as `operation=lookup` or `next_step=finish_receipt`; they cannot silently retain
a closure environment. An owned capture can instead be a struct, including a
move-only lease. Checked constructors recursively validate stored ownership.
For a lexical borrow, use `borrowed_leaf` or `borrowed_pending` with their
origin-carrying consumer boundary; do not erase the borrow into an owned recipe.
See [capture ownership](capture-ownership.md).

`RaisingLeaf` lets a named operation declare A, E and R and implement
`apply(self,mut R) raises E -> A`. Raising E becomes the expected failure arm;
it is not an exhaustive runtime failure policy. The existing `Leaf` form
returning `Outcome[A,E]` remains valid. Both `.effect[on_memory]` constructors
store an owning operation cold and borrow that operation on each run.

For a raising author, `leaf[Author]()` or `Author.plan()` infers the same A/E/R
roles into a static Plan. The following extract is from the concrete
[leaf author consumer](../tests/dsl/leaf_author.mojo), where ReadOwned owns its
input lease and finish is a named continuation:

```mojo
var composed = leaf[ReadOwned]().bind[next_step=finish]()
var once = composed.bind_input_once[on_memory](author(env, 40), storage)
```

A Plan specializes a composition without invoking its callbacks. `leaf` adapts
an Outcome-returning operation; `delay` adapts a typed raising function.
`bind` checks the previous A against the next input and preserves common E and
R. `branch` checks both arms but runs only the selected arm. `loop` preserves
its state type; its effectful-body overload delegates iteration to the same
pending graph machinery. `map_error`, `recover`, `either` and `option` preserve
their existing expected-error roles. Static recovery checks interruption and
allocation-root identity before and after the handler.

Choose input ownership explicitly:

- `bind_input` replays trivial register-passable input by copying it each run.
- `bind_input_once` moves input into an admitted recipe. A run claims it once
  after output admission; runtime output refusal preserves that existing claim.
- `bind_input_with` borrows the stored description and calls a named replay role
  through that run's R to create fresh input. It does not impose an implicit
  copy on a move-only resource.

`prepared[factory=make]()` and `bind_effect` compose existing Effect-returning
factories lazily. A factory runs only after its predecessor succeeds and the
required dynamic boundary is admitted. This permits a library to implement a
service, layer, stream or provider operation once as an Effect and use it from
both explicit composition and the DSL.

## Capabilities remain attached to the operation

Types infer from recipes, captures and named callback signatures. Inference does
not invent a service or choose a provider. An environment must still implement
the capability traits required by the selected operation.

| Authoring operation | Existing behavior it preserves |
| --- | --- |
| `provide_some[project](construction,program,capture)` | Owning environment projection with checked application memory lineage. |
| `provide_layer[on_memory,wrong_memory](layer,program,storage,capacity)` | Build, use and release through the existing scoped layer engine. |
| `scoped[make](construction,capture,capacity,execution)` | A fresh shared scope per run; resources registered there settle before publication. |
| `ensuring[on_memory]` / `on_interrupt[on_memory]` | Protected cleanup always / only on interruption, retaining primary and cleanup failures. |
| `uninterruptible(construction,program)` | Existing cancellation masking with restoration at the boundary. |
| `race(construction,scope,left,right)` | Existing selected task environment/provider, first terminal selection and loser settlement. |
| `all` / `for_each` | Existing ordered fixed-input composition; callback roles and array extent infer. |
| `for_each_sequential` | Fresh owned iterator production and ordered per-item Effect consumption. |
| `all_concurrent` / `for_each_concurrent` and shared/queue forms | Existing checked runtime width, R-selected task provider, ordered outputs and joined cleanup. |
| `retry[on_memory]` / `repeat[on_memory]` | Existing counter, jittered or typed policy runner; expected failures / successes select decisions. |
| `timeout[on_timeout,on_memory]` | Existing prepared-clock timeout and settlement behavior. |

Resource helpers infer both environment roles and the captured type; the named
projector still owns its admission and lifetime obligations. Concurrent helpers
infer A/E/R and collection roles while retaining explicit `project` and
`transform` parameters where required. Scheduling helpers require
ScheduledEnvironment and HasPreparedClock. Randomized policies additionally
require HasRandom; deterministic typed policies do not. These helpers delegate
to their defining operators. [Scopes](scopes.md), [concurrent traversal](concurrent-traversal.md)
and [typed schedules](typed-schedules.md) describe those lifecycle contracts.

## Physical construction and execution

Cold means business work has not run. It does not mean description construction
uses no storage. Captures, graph nodes, output owners, scope registrations and
cleanup records require actual prepared capacity. A layout describes known
geometry; it neither guarantees a free cell nor estimates opaque callback or
provider working sets. Keep construction memory, per-run work/cleanup authority
and returned-output ownership explicit in the application plan.

The DSL preserves the defining operators' cleanup bounds. Static Plan segments
use their zero-cleanup result; dynamic factories retain an explicit
`child_cleanup_bound` when one is known. Ensuring combines the existing body
and finalizer bounds. An unspecified dynamic bound stays unknown; inference
does not turn an opaque callback into a proven capacity estimate.

`run(recipe,env,policy)` and `run_with_frames(recipe,env,frames,policy)` infer the
recipe roles and use the existing interpreter. The policy's E must match. The
runner classifies runtime refusal, interruption, provider failure, defect and
cleanup outcome after settlement. `sandbox` remains available through direct
Effect composition for its defined defect-to-E transformation; an expected-error
mapper is not a substitute for that exhaustive boundary policy.

For a concrete prepared Description, `prepared_recipe_layout(description)` and
`prepared_recipe_slots()` describe the canonical lowerer's maximum single-cell
geometry and construction reservation count. They are not total backing bytes.
`prepared_execution_layout(description)` describes its known execution cursor
and pending-operation geometry. The description already owns its captures;
its own admission, dynamic extensions and provider demands remain separate.
`run_prepared(description,construction,env,frames,policy)` lowers through that
same path and executes with the selected frame banks. These queries admit no
work and do not install a new allocator or executor.

## Source examples and evidence boundary

[core_dsl.mojo](../examples/core_dsl.mojo) compares named DSL and direct Effect
composition and expresses substituted pricing with a held receipt slot, real
refusal and recovery. [prepared_dsl.mojo](../examples/prepared_dsl.mojo) composes
existing service, cleanup and scheduling factories through `prepared`.
The authoring consumers under `tests/dsl` cover the additive leaf, resource,
concurrency, scheduling, execution and role forms. Their assertions are source
artifacts, not a claim that they ran in this pass.

The package's `build-authoring` target is compile-only. Parent integration passed
the refreshed package, all ten linked consumers and five intended compiler
rejections against the final artifact.
Runtime tests, examples and probes remain deferred by the whole-plan gate.
Success/error/cancellation/cleanup comparison, callback-skipping assertions and
physical refusal recovery remain runtime obligations. The
[source/compiler evidence](../../../scratch/plans/mojo-effect-core-2026-12-06/evidence/authoring-source.md)
records this bounded reconciliation; M7 runtime obligations and the full core
remain open.
