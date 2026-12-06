# Reserved gate to scheduled prepared future

The checked `try_bind_reserved_scheduled_in` path sequences a **reserved synchronous gate** with one dependent future on the selected retaining task provider. It is distinct from a checked prepared-graph predecessor bind: an ordinary gate or a stored prepared-graph gate is not the supported source representation for this boundary. Representation refusal preserves the unchanged gate; an already-refused gate retains its original memory error.

## Construction and admission

Construction is cold. Type witnesses and layout queries identify stored shapes without supplying replacement work. They do not run the gate, projection, dependent factory, or future business. Checked construction validates the source representation before selecting composite storage and reserves the composite before transferring the original gate owner. `CompositionRefusal` retains that source and its original `MemoryError`.

Prepared execution admits the graph/provider/native working set and the dependent factory/value pair before predecessor business. The pair owns both the stored factory capture and the gate's successful value until the worker takes them. Pair storage and native future storage are separate roles. Selected callback-storage refusal passes the original memory error through the caller's capacity mapper; native admission and projection failures retain their typed failure channel.

Only gate success transfers its value into that reservation. Non-success preserves the original failure channel and skips dependent work. The selected task worker checks cancellation before entering the future factory. It takes the stored factory/value pair once; there is no second pair checkout and no alternative factory supplied by a witness.

## Typed roles and API sketch

`R` supplies `HasMemory` and `HasMAXTaskProvider`. `G` is an owned `FutureFactory` with `Environment == R` and `Value == Outcome[B, E]`. The native adapter turns its expected `E` into the expected failure channel while preserving native interruption, driver-loss and cleanup failures. The thin `factory` consumes `F` and the gate's `A` to build `G`; it does not borrow the parent's environment for the worker.

These call shapes use application types and thin functions, not a standalone executable:

```mojo
from effect.runtime.prepared.scheduled_bind_api import (
    ReservedScheduledBind,
    reserved_scheduled_bind_recipe_layout,
    reserved_scheduled_bind_recipe_witness,
    scheduled_callback_recipe_layout,
    try_bind_reserved_scheduled_in,
)

var composite_layout = reserved_scheduled_bind_recipe_layout[
    A, B, E, R, F, G, project, callback_pool, factory, on_capacity
]()
var pair_layout = scheduled_callback_recipe_layout[F, A]()
var witness = reserved_scheduled_bind_recipe_witness[
    A, B, E, R, F, G, project, callback_pool, factory, on_capacity
]()
var bound = try_bind_reserved_scheduled_in[
    A, B, E, R, F, G, composite_pool, project, callback_pool,
    factory, on_capacity, on_consumed
](gate^, environment, capture^)
var stored = bound^.into_prepared_graph_with_witness(witness)
```

The public composite alias is `ReservedScheduledBind[A, B, E, R, F, G, project, callback_pool, factory, on_capacity]`. Its `execution_layout()` describes the native working-set geometry and can raise `MemoryError`; the recipe query describes the stored composite, and the pair query describes the actual `F`/`A` cell. These roles are separate from the future's own admitted storage.

| Thin function | Signature |
| --- | --- |
| `project` | `def(R) raises MemoryError -> R`, constructing the owned retaining worker view. |
| `composite_pool` | `def(R) raises MemoryError -> PreparedMemory`, selecting construction storage. |
| `callback_pool` | `def(R) raises MemoryError -> PreparedMemory`, selecting execution pair storage. |
| `factory` | `def(var F, var A) -> G`, entered on the selected task worker after its cancellation check. |
| `on_capacity` | `def(MemoryError) -> E`. |
| `on_consumed` | `def() -> E`. |

The same module separately exposes native description authoring through `bind_scheduled[L, B, E, R, F, G, project, pool, factory, on_capacity](left^, capture^)`, and checked stored-graph composition through `try_bind_stored_scheduled` with an explicit predecessor witness. Their predecessor is a `Description`/stored `D`; this does not broaden the reserved synchronous source check of `try_bind_reserved_scheduled_in`. `ScheduledBind`, `scheduled_bind_recipe_layout` and `scheduled_bind_witness` identify that separate stored-graph form.

## Native progress and custody

The MAX task worker performs the launch step and then returns. Future progress and joining use the existing native async machinery; a MAX worker is not held while synchronously waiting for that future's completion. Factory entry, future completion and worker retirement are separate lifecycle events.

The explicit environment projection supplies an owned retaining view of the same `R` type and allocation root. It shares the selected services without copying the application environment or handing a worker an escaping parent borrow. Retaining environment, factory, pair, native operation and typed outcome owners remain live through their corresponding native completion and settlement boundaries. Move-only values and domain errors transfer through their actual owning cells.

Success, expected failure, interruption, driver loss and cleanup retain their complete typed outcome channels. A rejected checked composition returns the original source rather than consuming it silently. The stored composite is one-shot and uses its supplied consumed mapper for another claim. Ownership and settlement cover the returned future; this path does not establish settlement for work that the supplied future detaches.

## Coverage

This guide concerns the reserved-gate scheduled native-future bind. It does not replace the separate [synchronous callback](prepared-sync-bind.md), [prepared-description successor](prepared-then-bind.md), or [blocking bind](prepared-blocking-bind.md) paths. Source/compile evidence and runtime behavior remain separately recorded. No builds or test/example/harness/binary execution are performed for this documentation task.
