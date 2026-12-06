# Cluster entity declarations

The helpers in [cluster/dsl.mojo](../effect/cluster/dsl.mojo) compose the existing entity, dispatcher, resource-plan, catalog, and singleton APIs. They retain caller-selected construction storage and typed callbacks. Declaring or registering an entity does not acquire application state or invoke a handler.

## Named and inline handlers

`entity(entity_type, resources, dispatch_construction)` starts a declaration. Resources have type `EntityResourcePlan[S, E, R]`; the dispatcher construction has error `EntityDispatchError` and the same `R`.

Each `handler` entry takes an `RpcOperation[Q, A, D]`, a callback with exact role `def(var SharedSlot[S], var Q) -> Effect[A, D, R]`, and its `EffectConstruction[D, R]`. Resource error `E` and operation-domain error `D` remain separate. The callback receives a retained handle to the activation's state; construction does not copy `S`.

The [declaration consumer](../tests/cluster/dsl.mojo) defines the application types used in this composition:

```mojo
var plan = entity_resource_factory(
    resource_storage, PlanFactory(resource_storage.try_clone())
)
var declared = entity(kind^, plan^, dispatch)
var named = declared^.handler(
    operation("account.named", frames),
    Named(frames.try_clone()), handler_storage
)
var inline_frames = frames.try_clone()
def inline(var state: SharedSlot[Int64], var request: Int64) {
    var inline_frames^
} -> Effect[Int64, Int64, Env]:
    try:
        return Handler(state^, inline_frames.try_clone())(request)
    except error:
        return .refused(error^, scalar_memory)
var handlers = named^.handler(
    operation("account.inline", frames), inline^, handler_storage
)
var definition = handlers^.finish()
```

`finish()` requires a typed handler. `addressed_handler` additionally accepts `def(ClusterAddress, Q) -> Bool` and delegates to addressed dispatcher registration. `entity_dispatcher` provides the direct addressed-handler constructor. The [wrong-request-role fixture](../tests/compiler/fail/cluster_entity_handler_role.mojo) rejects a callback whose request differs from its operation before execution.

Register definitions with the selected envelope policy and memory:

```mojo
var registrations = cluster[ResourceError, Env](policy, frames)
var registered = registrations^.entity(definition^)
```

`registered` is an `Outcome[ClusterBuilder[ResourceError, Env], ClusterDefinitionError]`. After handling that outcome, consuming the builder's `finish()` returns `Outcome[ClusterDefinition[ResourceError, Env], ClusterDefinitionError]`. Duplicate identities and empty catalogs retain the existing definition errors; physical retention raises `MemoryError`. The builder also accepts an existing dispatcher through `dispatcher`.

Activating the catalog acquires resources in the supplied owner scope and publishes the existing fenced dispatcher. The [definition consumer](../tests/cluster/entity_definition.mojo) shows acquisition, dispatch, owner checks, and scope closure.

## Checked acceptance policies

`AcceptancePolicy` stores `PositiveAttempts` and the closed two-choice `PayloadConflictPolicy`:

```mojo
var attempts = PositiveAttempts(UInt32(3))
var policy = acceptance_policy(
    Duration(10), Duration(20), attempts,
    PayloadConflictPolicy.report_existing()
)
```

`PositiveAttempts` rejects zero with `ClusterError.CapacityExceeded`. Conflict choices are `PayloadConflictPolicy.reject()` and `.report_existing()`. `AcceptancePolicy.new(...)` takes the same typed arguments as `acceptance_policy`; internal lowering obtains numeric representations through `.value()`.

The compatibility constructor `AcceptancePolicy(dedup, reply, UInt32, Int)` remains checked: zero attempts and unknown conflict integers raise `ClusterError.CapacityExceeded` before publishing a policy. Its legacy constants `AcceptancePolicy.Reject` and `.ReportExisting` remain available. See the [policy consumer](../tests/cluster/acceptance_policy.mojo) and [negative attempt-role fixture](../tests/compiler/fail/cluster_acceptance_attempt_role.mojo).

## Cold resource bodies

`entity_resource_factory` forwards an explicit `def(SharedScope[E], ClusterOwner) -> Effect[A, E, R]` callback to `EntityResourcePlan.new`. `entity_resource_effect` forwards an owned Effect to `EntityResourcePlan.from_effect`.

The native form `entity_resource(construction, factory)` delegates to `EntityResourcePlan.from_body`. Its factory implements [NativeEntityPlanBodyFactory](../effect/cluster/entity_resource_native.mojo), declaring `Value`, `Error`, and `Environment`. `make` borrows the invocation's `EntityPlanContext` and `FutureContext` and returns a coroutine containing the full `Exit[Value, Error]`. Construction retains the factory without running its body.

[EntityPlanContext](../effect/cluster/entity_plan.mojo) exposes the activation owner and supplied scope. `bind` accepts an Effect, a nested `EntityResourcePlan`, or a `ResourceBinding` with the same error and environment roles. Nested resource releases belong to that activation scope. A binding admits its owned request but remains cold until awaited:

```mojo
var pending = context.bind(program^)
__await pending
var outcome = pending.take_exit()
```

Await signals readiness; `take_exit()` transfers the complete result. Expected errors, defects, interruption, and finalization failures retain their separate channels. `context.cooperate()` uses the same binding/await form. These operations retain handles and activation identity rather than copying application `R` or creating another scope or executor. The [native plan consumer](../tests/cluster/entity_plan.mojo) contains the full factory signature and all three bind forms.

## Singleton composition

`singleton(address^)` delegates to `ClusterSingleton.new`. The execution form delegates to its existing `run`:

```mojo
var selected = singleton(address^)
var program = singleton[A, B, R, Body](
    selected, activation^, lease_until, body^, construction
)
```

Construction has error `SingletonError[B, R.ActivationStore.Error, R.WallClockType.Failure]`; `R` supplies the actual activation store, wall clock, and memory. The body has role `def(ClusterOwner) -> Effect[A, B, R]`. Existing live ownership returns a busy lease without invoking the body. Successful bodies attempt passivation; unsuccessful bodies attempt abandonment under protected cleanup. Outstanding claims, store, clock, body, and uncertain release failures retain their typed roles and full Effect finalization custody. See the [singleton consumer](../tests/cluster/singleton.mojo), [DSL consumer](../tests/cluster/dsl.mojo), and [singleton documentation](cluster-singleton.md).

The linked files are permanent source consumers. Tests, examples, harnesses, and emitted binaries remain unexecuted while the whole-goal execution gate is closed; compilation evidence is recorded separately.
