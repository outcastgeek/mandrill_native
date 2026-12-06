# Atom recipes and derived state

See the [Reactivity family guide](reactivity.md) for query, source, RPC, hydration and persistence contracts.

`AtomProgram[A,E,R]` retains a typed recipe. `evaluate(context)` builds a cold Effect; running that Effect admits tracking storage before it calls the recipe. `succeed_with` creates a fresh move-only value on each run. `map`, `flat_map`, and `map_error` reuse the Effect graph and keep the same dependency context. Error mapping receives an explicit cleanup configuration and preserves structural failures.

`Atom.new` accepts a registry, stable identity, publication policy, owned evaluator and selected `PreparedMemory`. Its Mojo constructor reports `AtomError[E]`, retaining the actual registry, publication, semaphore or memory cause when R-backed admission fails. `AtomMemory` supplies independent prepared status, commit, evaluator, recipe, observation and scoped-execution authorities for `new_with_memory`.

`refresh` returns a cold Effect. It publishes Running, evaluates without holding the commit permit, and commits only a current generation whose observed dependency versions still match. Rejected evaluator failures retain their complete outcome. `read` returns an immutable status snapshot with `AtomError[E]`; `stream` retains the separate `PubSubError` channel. `dispose` shuts down status and removes only this handle's registration owner.

`AtomProgram.from_body` supports typed graph recipes through `AtomProgramContext.bind`. Its native overload accepts an owned `NativeAtomBodyFactory` with associated `Value`, `Error` and `Environment`, an `EffectConstruction` and `PreparedScopedExecution`. The factory's `make` method returns the native coroutine and receives a borrowed `NativeAtomProgramContext` plus `FutureContext`.

Inside a native body, `context.bind` consumes an Effect, a tracked AtomProgram or a ResourceBinding into a cold, typed Binding. The request is submitted on its first await. Await borrows that Binding and signals readiness; `take_exit()` then transfers the complete `Exit[A,E]`. Cooperation uses the same protocol:

```mojo
var bound = context.bind(program^)
__await bound
var outcome = bound.take_exit()
var value: Reading
try: value = outcome^.take()
except reason: return .failure(reason^)

var yielded = context.cooperate()
__await yielded
var ready = yielded.take_exit()
try: _ = ready^.take()
except reason: return .failure(reason^)
```

The factory returns its user coroutine directly. The internal driver pins the invocation context until that coroutine settles. Bound work executes against the caller's original mutable R through the parent graph lane; the native factory receives no R borrow or replacement environment. Each evaluation creates its own lane and tracking context. Resource finalizers use that invocation's prepared scope execution, including on failure and cancellation. Factory captures must satisfy the owned-capture contract. Each binding retains the invocation’s native cancellation handle and forwards a request into its local child context; it does not request cancellation of the shared parent token. The child graph still applies its lexical interruption masks. Effect-owned request, wake, output and scope records use the selected authorities; the compile/link evidence does not establish allocation provenance for compiler or runtime internals.

[`examples/reactivity_native_atom_workflow.mojo`](../examples/reactivity_native_atom_workflow.mojo) constructs a source, an owned factory and prepared scope execution. Its body awaits an Effect that advances application state, an AtomProgram source read, a ResourceBinding and cooperation. `evaluate_twice` reuses the program with fresh tracking contexts, preserves typed failures, and mutates the same Application. The companion fixture contains source assertions for both readings, application progression, independently collected dependencies and exactly one resource release per evaluation.

The native fixture and complete native example have compiled and linked. Validation remains compile-only: no runtime assertion or example output has been executed. The fixture and example have separate build-only tasks included in `build-reactivity`; those tasks do not execute their outputs.

[`examples/reactivity_atom_workflow.mojo`](../examples/reactivity_atom_workflow.mojo) shows the graph recipe and derived Atom constructor.
