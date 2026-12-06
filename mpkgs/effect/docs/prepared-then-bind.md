# Prepared graph to dependent prepared successor

This path composes a checked one-shot prepared graph predecessor with a dependent prepared description `N`. The predecessor produces `A`; `N` produces `B`. Both retain the same error `E` and execution environment `R`. `PreparedThenBind` delegates to the existing `Then` description and cursor; it introduces no ordinary child run, nested interpreter, transport, or executor.

## Cold construction

A predecessor witness identifies the exact stored description `D`. Layout and witness queries do not execute selectors, factories, descriptions, or business work. Checked composition first validates the stored predecessor identity, then reserves the composite recipe from the caller's construction selector. Only after those steps succeed does it transfer the predecessor owner. `CompositionRefusal` retains both the original `MemoryError` and the unchanged source Effect; `into_parts()` moves both back to the caller.

The dependent factory consumes its capture and the successful predecessor value to assemble `N`. It must assemble a description rather than run it. It is not called during construction or admission. The composite remains one-shot, with the supplied `on_consumed` mapper handling attempts to claim an already-consumed stored recipe.

## Execution and ownership

The execution sequence admits both description shapes before starting predecessor business. Its successor adapter reserves an actual typed recipe cell for `N` from execution `R`, together with `N.Admission`. Neither reservation is a logical counter or a guessed frame size. Successor admission does not require constructing `N` first.

Only predecessor success enters the factory. The returned description is installed in the already-reserved cell and started with its already-admitted `N.Admission`; there is no second recipe-cell reservation or second admission after the predecessor has run. The recipe-cell owner remains live throughout the successor's operation and retires after that operation. Application values and captures transfer ownership without requiring `Copyable`, and `R` is not copied.

A predecessor's expected error or complete failure reason bypasses the factory unchanged. Interruption before successor entry skips construction. `N.admit` failures preserve their typed failure reason. Successor-cell selection or reservation refusal passes the original `MemoryError` through the caller's capacity mapper. Both paths skip both business operations. Driver loss settles the currently active description through the existing sequence operation; unused reservations, captures and descriptions retire through their actual owners. The successor preserves its own typed expected error and complete failure channels.

## Public API sketch

These are call shapes, not a standalone executable. `D` is the stored predecessor description, `N` is the successor description, `F` is the owned factory capture, and the named functions are application-supplied thin functions.

```mojo
var composite_layout = Effect[A, E, R].prepared_graph_then_recipe_layout[
    B, D, N, F, successor_pool, factory, on_capacity
]()
var successor_layout = Effect[B, E, R].prepared_successor_recipe_layout[N]()
var composite_witness = Effect[A, E, R].prepared_graph_then_recipe_witness[
    B, D, N, F, successor_pool, factory, on_capacity
]()
var bound = predecessor^.try_bind_prepared_graph_then_in[
    B, D, N, F, composite_pool, successor_pool,
    factory, on_capacity, on_consumed
](predecessor_witness, environment, capture^)
var stored = bound^.into_prepared_graph_with_witness(composite_witness)
```

`predecessor_witness` has type `PreparedGraphWitness[D]`. The composite witness describes `PreparedThenBind[StoredPreparedGraphDescription[D], N, F, successor_pool, factory, on_capacity]`; it can identify this stored composite as a later predecessor without providing replacement work.

| Role | Actual contract |
| --- | --- |
| `D` | `Description` with `Value == A`, `Error == E`, `Environment == R`. |
| `N` | `Description` with `Value == B`, and the same `E`/`R`. |
| `factory` | Thin `def(var F, var D.Value) -> N`. |
| `composite_pool` | Thin `def(R) raises MemoryError -> PreparedMemory`, used during checked construction. |
| `successor_pool` | Thin `def(N.Environment) raises MemoryError -> PreparedMemory`, used for the execution recipe cell. |
| `on_capacity` | Thin `def(MemoryError) -> N.Error`. |
| `on_consumed` | Thin `def() -> E`. |

The composite layout sizes its stored graph recipe. The separate successor layout query sizes the real reserved successor cell; these are separate roles and neither query invokes the factory.

## Coverage boundary

This is the prepared-description successor path, alongside the distinct [synchronous callback bind](prepared-sync-bind.md). It does not implement or close prepared blocking-worker or scheduled-provider binds. Source and compilation evidence remain separate from runtime results. No builds or executions are performed for this documentation task.
