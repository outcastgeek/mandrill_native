# Prepared graph to dependent synchronous callback

The supported path composes a checked one-shot prepared graph predecessor with a dependent synchronous callback. It keeps the same error `E` and execution environment `R`, producing a new value type `B`. It uses the existing prepared `Description`, `Then`, pending-operation and graph cursor machinery; it is not a prepared implementation of ordinary dynamic `flat_map`.

A stored predecessor's witness identifies its exact description type. Witness/layout queries describe storage and supply no work: they do not evaluate the predecessor, construct the dependent callback, or call application business code. Construction first checks the stored predecessor representation and reserves the composite recipe frame from the selected construction authority. Only after both succeed may it transfer the original predecessor owner. A checked composition refusal returns the original Effect together with the original `MemoryError` through `CompositionRefusal.into_parts()`.

## Public API sketch

The following call shapes use application-defined types `A`, `B`, `E`, `R`, description `D`, capture `F`, callback `G`, and the thin functions described below. They are API sketches, not a standalone executable. The predecessor APIs are selected on `Effect[A, E, R]`, even though the composite produces `B`.

```mojo
var layout = Effect[A, E, R].prepared_graph_sync_bind_recipe_layout[
    B, D, F, G, callback_pool, factory, invoke, on_capacity
]()
var composite_witness = Effect[A, E, R].prepared_graph_sync_bind_recipe_witness[
    B, D, F, G, callback_pool, factory, invoke, on_capacity
]()
var bound = predecessor^.try_bind_prepared_graph_sync_in[
    B, D, F, G, composite_pool, callback_pool,
    factory, invoke, on_capacity, on_consumed
](predecessor_witness, environment, capture^)
var stored = Effect[A, E, R].into_prepared_graph_sync_bind[
    B, D, F, G, callback_pool, factory, invoke, on_capacity
](bound^)
```

`predecessor_witness` is `PreparedGraphWitness[D]`. `composite_pool` is a thin `def(R) raises MemoryError -> PreparedMemory`; `callback_pool` has the same role through `D.Environment`. The composition call and final lowering can raise `CompositionRefusal` containing their exact original source owner. The layout is the real `_PreparedGraphRecipe` composite layout. The composite witness can identify this description as another checked predecessor; neither witness can replace its stored work.

For an already owned `Description` named `left`, the direct constructor is:

```mojo
var description = Effect[B, E, R].bind_prepared_sync[
    L, F, G, callback_pool, factory, invoke, on_capacity
](left^, capture^)
```

A checked `into_prepared_sync()` result is also a `Description` and can be this direct constructor's predecessor. Its implementation delegates the synchronous leaf to the existing `Ready` description. It introduces no additional interpreter. This direct description path is distinct from transferring a stored prepared-graph Effect through the checked composition facade above.

## Execution admission and ownership

After graph admission, `PreparedSyncBind` delegates sequence admission to `Then`. Before predecessor business starts, `PreparedCallback.admit` selects callback storage from the actual execution `R` and reserves a typed `Reservation[G]`. This is a separate authority from the composite's construction storage. Refusal calls the supplied capacity mapper with the original `MemoryError`, produces an expected `E`, and skips both predecessor and dependent business operations.

Only predecessor success can consume the factory capture and the owned predecessor value to create `G`. Starting the callback initializes that already-admitted cell; its synchronous operation retains the actual `SlotLease[G]` throughout invocation. The native thin invoke callback borrows `G` and receives the same pinned `mut R`, returning `Outcome[B, E]`. There is no copied environment, borrowed-to-owned application-value conversion, or new executor. Payloads and captures need ownership evidence, not blanket `Copyable` conformance.

Expected failure and complete failure reasons from the predecessor bypass the factory unchanged. Interruption before dependent entry also skips it. Once entered, the synchronous callback's expected error remains `E`. Driver loss settles the active predecessor or successor through the existing sequence operation and retires unused reservations and captures. A checked stored recipe is one-shot; reevaluation follows its supplied consumed mapper rather than invoking a consumed factory again.

## Description components

The current source defines `runtime.prepared_bind.PreparedSyncBind` and `runtime.prepared_callback.PreparedCallback`. The bind's native roles are:

| Role | Contract |
| --- | --- |
| `L` | A prepared `Description` whose associated value, error and environment identify the predecessor. |
| `F`, `factory` | Owned factory capture and thin `def(var F, var L.Value) -> G`. |
| `G`, `invoke` | Owned callback and thin `def(G, mut L.Environment) -> Outcome[B, L.Error]`. |
| `select` | Thin `def(L.Environment) raises MemoryError -> PreparedMemory`, selecting the real execution callback authority. |
| `on_capacity` | Thin `def(MemoryError) -> L.Error`, preserving the caller's error domain. |

`PreparedCallback`'s associated admission is the actual reservation for `G`; it is not a logical counter or a callback-size estimate. The bind's admission and operation are the existing `Then` sequence's admission and operation.

## Coverage boundary

This guide covers the synchronous dependent callback path. Prepared blocking-worker binds, scheduled-provider binds, and other prepared then/bind variants remain separate open work; synchronous support does not imply those implementations. Source and compile evidence must be recorded separately from runtime results. No test, example, harness or binary execution is performed for this documentation task.
