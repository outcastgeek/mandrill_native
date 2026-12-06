# Dependent prepared blocking callbacks

A prepared blocking bind sequences a prepared predecessor `L` with a dependent synchronous callback executed on the selected MAX blocking provider. `L.Value` can differ from the final result `B`; both sides preserve the same `E` and `R`. `PreparedBlockingBind` delegates to the existing `Then`, owned-worker, one-shot channel and MAX machinery. It does not create a nested interpreter or execute an ordinary child Effect.

## Cold construction and admission

Layout and witness queries supply no work. They do not call a pool selector, project an environment, run the predecessor, or invoke the dependent factory. Checked stored composition validates the predecessor's exact stored shape and reserves the composite recipe before moving its owner. Representation or reservation refusal preserves the original Effect and `MemoryError` through `CompositionRefusal`.

Execution admits the successor's physical working set before predecessor business starts. This includes the selected typed callback-cell reservation for `G`, the owned worker-environment and result-channel custody, and MAX job/control metadata. The callback cell uses the actual `MemoryLayout.of[G]`, rather than an estimate or an untyped fallback. The explicit owned projection shares application services and the same allocation root; it does not copy `R` or lend the parent's environment to a worker. This is the native Mojo ownership adaptation of the shared-environment Rust contract, not a user-authored design decision.

Only predecessor success transfers its owned value and the owned factory capture into the admitted successor. The parent-side continuation transfers owners only. The dependent factory runs **on MAX**, after the predecessor succeeds and after the worker's pre-entry cancellation check. It installs `G` into the reserved cell, then invokes `G` against the mutable owned worker view. Neither the factory nor callback business runs during construction, admission, or the parent-side continuation.

## Public API sketches

The canonical functions are in `effect.runtime.prepared.blocking_bind_api`. These are call shapes using application types and thin functions, not a standalone executable.

```mojo
from effect.runtime.prepared.blocking_bind_api import (
    bind_blocking, unsafe_bind_blocking_retiring,
    BlockingBind, RetiringBlockingBind,
    blocking_bind_recipe_layout, blocking_bind_witness,
    try_bind_stored_blocking, unsafe_try_bind_stored_blocking_retiring,
)

var description = bind_blocking[
    L, B, E, R, F, G, project, callback_pool, factory, invoke, on_capacity
](left^, capture^)
```

`unsafe_bind_blocking_retiring` takes the same type/function parameters and arguments, selecting the retiring mode. Each call consumes its own predecessor and capture. The predecessor's `Error`/`Environment` must equal `E`/`R`; `R` supplies `HasMemory` and `HasMAXBlockingProvider`. Captures must satisfy the actual owned-capture audit, so a borrowed factory capture is not accepted as an owned worker input.

| Function role | Signature |
| --- | --- |
| `project` | `def(R) thin raises MemoryError -> R`, constructing the owned worker view. |
| `callback_pool` | `def(R) thin raises MemoryError -> PreparedMemory`, selecting the reserved `G` cell. |
| `factory` | `def(var F, var L.Value) thin -> G`, executed on MAX after successful predecessor completion. |
| `invoke` | `def(G, mut R) thin -> Outcome[B, E]`, borrowing the installed callback and using owned worker `R`. |
| `on_capacity` | `def(MemoryError) thin -> E`. |

For a stored graph predecessor `Effect[A, E, R]`, the checked normal path is:

```mojo
var layout = blocking_bind_recipe_layout[
    D, B, E, R, F, G, project, callback_pool, factory, invoke, on_capacity, False
]()
var witness = blocking_bind_witness[
    D, B, E, R, F, G, project, callback_pool, factory, invoke, on_capacity, False
]()
var bound = try_bind_stored_blocking[
    A, D, B, E, R, F, G, composite_pool, project, callback_pool,
    factory, invoke, on_capacity, on_consumed
](source^, predecessor_witness, environment, capture^)
var stored = bound^.into_prepared_graph_with_witness(witness)
```

Here `D.Value == A`, `D.Error == E`, `D.Environment == R`, and `predecessor_witness` is `PreparedGraphWitness[D]`. `composite_pool` is a thin `def(R) raises MemoryError -> PreparedMemory`, used at construction; `on_consumed` is a thin `def() -> E`. The stored normal alias is `BlockingBind[D, B, E, R, F, G, project, callback_pool, factory, invoke, on_capacity]`.

The checked retiring function is `unsafe_try_bind_stored_blocking_retiring` with the same parameter order and arguments. Use `True` for both its layout and witness query mode, and the corresponding `RetiringBlockingBind[...]` alias. The generated witness identifies the exact stored normal or retiring composite; the two modes are not interchangeable. No query or witness supplies replacement work.

The recipe-layout query sizes the stored composite. The public alias's `execution_layout()` reports its actual sequence/native working set and can raise `MemoryError` on checked geometry failure. The separate callback cell is sized by `MemoryLayout.of[G]()`. These queries describe their respective owners rather than reserving them.

## Failure and custody

A failed predecessor skips the factory and successor business, preserving its complete failure reason. Interruption before worker entry also skips the factory. Callback-cell selection/refusal uses the supplied capacity mapper with the original `MemoryError`; native physical working-set and projection failures retain their typed refusal channel. The callback's expected `E` remains its original typed domain value. Move-only predecessor values, callback captures, results and errors transfer through owning cells without blanket `Copyable` requirements.

MAX settlement and the one-shot result owner preserve worker access until accepted work has joined. The normal mode retains the projected environment in its operation until operation retirement. The retiring mode releases its unique worker-environment cell before delivering the outcome, subject to the mandatory non-escape contract below. Checked stored recipes remain one-shot, and their explicit consumed mapper handles another attempted claim.

## Retiring contract

The unsafe retiring entry requires incoming values and captures to retain their own backing through worker and working-set teardown, including driver abandonment. It does not snapshot the predecessor's output owners. No success value, domain error, retained capture, destructor or side effect may leave a live dependency on the retired worker authority after settlement. There is no implicit provider-output owner that repairs an escaping dependency.

## Geometry and coverage

The callback-cell layout and full native working-set layout are different roles. The latter includes the entire prepared one-shot channel, owned environment, job/MAX metadata, sequence admission and running operation. Checked geometry can fail with `MemoryError`; a layout query does not reserve or execute these owners.

This unit covers the dependent blocking bind and checked stored normal/retiring composition. Scheduled native-future variants remain separate open work. Runtime behavior and compilation evidence are recorded separately. No builds or test/example/harness/binary execution are performed for this documentation task.
