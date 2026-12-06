Named callbacks supply the DSL's types. The existing `leaf` and `bind` APIs
infer input, output, E and R when their callback parameters are named:

```mojo
from effect import leaf

comptime receipt = leaf[operation=lookup]().bind[next_step=price]().bind[
    next_step=render
]()
var program = receipt.bind_input[on_memory](ticket, construction)
var result = program.run(shop, policy)
```

No alias or extra Effect parameter is needed. The public result remains
`Effect[A,E,R]`. The descriptor is built at compile time; runtime input and
service values bind later. Describing the program calls no business function.
Named helpers and inline thin lambdas use the same role checks.

Build the package and run its public-facade consumers from the repository root:

```sh
pixi run --manifest-path mpkgs/effect/pixi.toml package
pixi run --manifest-path mpkgs/effect/pixi.toml mojo run -I dist/mojo mpkgs/effect/examples/core_dsl.mojo
pixi run --manifest-path mpkgs/effect/pixi.toml mojo run -I dist/mojo mpkgs/effect/examples/typed_dsl.mojo
pixi run --manifest-path mpkgs/effect/pixi.toml mojo run -I dist/mojo mpkgs/effect/examples/prepared_replay.mojo
pixi run --manifest-path mpkgs/effect/pixi.toml mojo run -I dist/mojo mpkgs/effect/examples/prepared_dsl.mojo
```

`core_dsl.mojo` compares inferred DSL composition with explicit Effect
combinators. A library helper returns `Effect[Delivery,Int,App]`, where
`Delivery` is `SlotLease[Receipt]`. A consumer binds
it with `bind_effect[next_step=finish_receipt]`. Both descriptions stay cold and
produce the same owning values and callback trace. Lookup, continuation
construction, pricing and rendering are recorded as 1, 2, 3 and 4. Success gives
18 and trace 1234; lookup error 11 stops at 1; pricing error 13 stops at 123.
Actual run-storage refusal skips all callbacks, and the same reusable recipes
succeed with funded R. Order, Quote and Receipt are move-only types.

The application also runs both descriptions with a substituted pricing
service and gets a total of 14. Holding either description's result exhausts
the one-slot receipt region for the other. Returning the held result allows
retry with the same recipe. The receipt and work regions belong to the same
application memory plan.

`typed_dsl.mojo` exercises inferred named/inline leaves, selective branches,
10,000 loop iterations, delay, expected-error mapping, chained Effect factories,
and a move-only intermediate. It also fills a real construction region,
observes typed refusal without business work, releases the held slot and retries.

Callbacks are checked before admission:

- `bind[next_step=...]` consumes the previous A and returns `Outcome[B,E]` with
  the same R. It also works after `bind_effect`. Wrong A, E or R fails at the
  bind expression.
- `bind_effect[next_step=...]` describes a callback from A to `Effect[B,E,R]`.
  Chain it again with a callback whose input is B and whose E and R match.
  Binding the input admits the graph. Evaluation calls each factory only after
  its predecessor succeeds.
- `branch[condition=...,when_true=...,when_false=...]` checks both arms while
  executing only the selected arm.
- `loop[condition=...,body=...]` checks its state-preserving body. An Outcome
  body reuses local state. An Effect body uses `iterate` and one admitted child
  cursor: it may suspend, then retire its complete graph and cleanup before
  testing the next state. It yields between iterations and preserves the
  enclosing R and cancellation context. The body must preserve S, E and R.
- `map_error[transform=...]` requires a non-raising E-to-E2 mapper; a raising
  mapper is rejected. After `bind_effect`, also pass `source_on_memory` for
  the prefix's E. The final `bind_input` takes the E2 memory mapper. A
  type-changing map over a child with cleanup declares `cleanup_bound` so
  the runner can admit converted cleanup records before executing the child.
  Later binds use E2.
- `either()` makes `Outcome[A,E]` the successful value. `option()` makes
  `Optional[A]` the successful value, discarding an expected E. Both compose
  further with the resulting value type. They preserve runtime refusal,
  interruption, provider failure, defects and finalization. Static plans
  perform this conversion in their fused segment; dynamic plans use the
  corresponding core Effect combinator.
- `recover[handler=...]` accepts a non-raising E-to-`Outcome[A,E]` callback.
  It handles expected failures in both static segments and plans that use
  `bind_effect`. Runtime failures pass through to the Effect failure policy.
  A subsequent `bind` can use the recovered A.

During execution, fused binds, branches and loops keep the allocation root
selected by R. A callback may select a sibling region within that root.
Replacing the root returns typed `InvalidLayout` before the next callback.

The isolated external compiler suite contains `pass/dsl_bind.mojo` and its
single-change invalid neighbors: `dsl_wrong_input`, `dsl_wrong_error`,
`dsl_wrong_environment` and `dsl_raising_mapper`. They use those same inferred
callback spellings. `dsl_missing_memory` rejects an R without its required
capability. `dsl_dynamic_roles` checks all three mismatches at the second
Effect-returning bind. A successful package import precedes each intended
diagnostic.

`bind_input` stores a trivially register-passable input and replays its cheap
copy per run. `bind_input_once` moves one owned input after output admission;
a pre-output refusal preserves the claim, and a later second claim reports a
consumed-callback defect. For explicit replay, `bind_input_with` accepts
`replay: def(I,mut R)->Outcome[I,E]`. Replay failure skips the business body.
If replay changes the region selected by R, that region must share the
original allocation root. A foreign root produces typed `InvalidLayout`
before the business body runs.

Fused plans use the enclosing run's interruption context. They check it before
starting the next bind callback, selecting a branch body, or advancing a loop.
An interrupted run skips the remaining callbacks and publishes through the
same failure policy and cleanup path as an unfused Effect.

`prepared_replay.mojo` uses an actual move-only `SlotLease[Int]` input. It fills
a one-slot replay pool selected from R, receives typed NoSlot while retaining
the original input and skipping the body, releases the held slot, then runs the
same recipe twice. Its one-shot path verifies refusal, a successful transfer
and the consumed-callback defect on a second claim. The replay and run regions
share one allocation plan.

## Existing Effect constructors

`prepared[factory=...]()` starts a plan from a named factory with the role
`def(var I, mut R) -> Effect[A,E,R]`. It infers all four roles and uses the same
`bind`, `bind_effect`, recovery and error mapping as a plan that starts with
`leaf`. The factory runs only after input admission and only with the run's R.
The returned Effect uses the existing constructor's scope, cleanup, provider
and scheduling machinery.

```mojo
comptime plan = prepared[factory=service_recipe]().bind[next_step=render]()
var program = plan.bind_input[on_memory](request, construction)
```

`prepared_dsl.mojo` wraps existing `service`, `ensuring` and `repeat`
constructors. It verifies cold factory selection, reusable service reads,
cleanup after success and expected body failure, and a three-call schedule in
retained R. Holding real R reservations refuses a run before its factory;
returning those reservations allows the same recipe to run again. Scheduling
recipe-retention refusal remains an internal refusal until the outer policy.
`typed_dsl.mojo` also starts named factories that call `from_result`,
`from_option` and their `_once` counterparts. It binds owned outcome/optional
inputs once, then observes expected failure through `either` or `option`.
The copying constructors retain their reusable payload rules; the `_once`
constructors keep their single-claim input and output-admission rules. Actual
construction refusal remains a failure outside both adapters.
`pass/dsl_bind` exercises inferred factory entry with repeated dynamic binds;
`fail/dsl_dynamic_roles` rejects mismatched A, E and R after that entry.
`dsl_prepared_raising_factory` rejects an uncaptured exception from a factory;
`dsl_captured_outcome_roles` checks that later callbacks consume the resulting
Outcome or Optional rather than the old A.

## Scoped, asynchronous composition

The [scoped receipt consumer](../tests/integration/scoped_timer_workers.mojo)
uses `Layer.make_context` to acquire two resources and provide `Services` to
the receipt body. After a timer fires, the DSL describes the worker and
delivery steps at compile time and binds the owned tick once at runtime:

```mojo
def after_tick_dsl(var tick: ClockTick, mut services: Services) -> Effect[Receipt, Int, Services]:
    comptime plan = prepared[factory=after_tick]()
    return plan.bind_effect[next_step=deliver]().bind_input_once[on_memory](tick^, services.memory())
```

`after_tick` selects the CPU provider through `Services`. `deliver` admits
the receipt from the same application plan. `provide_layer` produces the
outer `Effect[Receipt, Int, Application]` for `start_effect`. The fixture
compares this DSL with explicit binds. Both settle accepted workers and
release both resources before publishing. Both skip delivery on cancellation
and return typed `NoSlot` while an observer holds the only receipt cell.

Every run supplies an exhaustive `FailurePolicy`. Expected E passes through.
The policy classifies refusal, interruption, provider failure, defects and
finalization after required settlement. Stored captures use the shared
ownership checks. Borrowed local data uses an origin-carrying API. Callback
code remains responsible for declaring its working storage requirements.

The focused `tests/dsl/effect_loop.mojo` consumer runs 10,000 suspending Effect
bodies with 32 runtime cells. Its state is an actual `SlotLease[Int]`. It checks
cleanup before successor construction, expected failure, interruption and slot
reclamation; the final lease remains readable after the cursor and recipe
retire. `dsl_effect_loop_roles` rejects a changed state or environment and a
subsequent continuation with incompatible E/R. An error type is inferred from
the Effect body; a pure guard does not independently declare E.
