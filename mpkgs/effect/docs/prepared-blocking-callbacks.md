# Reserved callbacks on prepared blocking workers

A reserved synchronous Effect leaf can be converted to an owned prepared blocking description. This is an interpreter boundary for the existing frame-backed callback; it does not make arbitrary ordinary combinators eligible for prepared execution. It reuses the same prepared one-shot ownership and MAX worker machinery as the [owned-job blocking description](prepared-blocking.md).

## Conversion API

```mojo
from effect.runtime.prepared.blocking_callbacks import (
    ReservedBlocking,
    RetiringReservedBlocking,
    blocking_reserved,
    unsafe_retiring_blocking_reserved,
)

var description: ReservedBlocking[A, E, R, project] = blocking_reserved[A, E, R, project](source^)
```

`R` supplies `HasMemory`, `HasMAXBlockingProvider`, and `Deinitable`. The thin projection has signature `def(R) raises MemoryError -> R`. Conversion returns the public `ReservedBlocking[A, E, R, project]` alias. It is the canonical `OwnedBlocking` description with the checked `PreparedSyncDescription[A, E, R]` callback and default ownership mode. Its `execution_layout()` raises `MemoryError` on checked geometry overflow and covers the real MAX/job frames, environment cell, admission/operation and full contiguous one-shot channel demand; callers need no private callback tag.

Conversion only performs the existing `into_prepared_sync` representation/ownership check. An unsupported ordinary representation or retained admission refusal raises `CompositionRefusal[Effect[A, E, R]]`, preserving the original source and `MemoryError`. `refusal^.into_parts()` transfers both back. Conversion does not invoke the projection, callback, or worker business code, and does not reserve a replacement callback recipe.

The retiring call shape is identical:

```mojo
var retiring: RetiringReservedBlocking[A, E, R, project] = unsafe_retiring_blocking_reserved[A, E, R, project](source^)
```

These are independent API sketches: each consumes its own source owner. The retiring entry has the non-escape contract below.

## Owned execution environment

The explicit projection constructs an **owned worker view** of the same `R` type, sharing application-selected services and the same allocation root. It does not implicitly copy `R`, and it does not give a MAX worker a borrow into the calling interpreter's environment. This is the Mojo typing/ownership adaptation of the Rust shared-environment callback contract, not a user-selected design change or an additional application policy.

Admission reserves the real MAX metadata, job/result channel and environment cell before invoking the projection or callback business. A physical refusal preserves its typed memory cause. Projection failure also remains a typed refusal; an incompatible allocation root is rejected before callback execution. The nonraising callback then runs against the owned projected environment on the existing blocking provider, preserving its `Outcome[A, E]`. Move-only captures, outputs and domain errors do not require blanket `Copyable` conformance.

MAX queueing, inherited cancellation, worker joining and full failure/cleanup settlement remain the canonical provider path. A callback already executing synchronously is not preemptible; completion and worker settlement precede retirement of storage it can access. The conversion remains one-shot through the original prepared ownership; it does not replay a consumed callback factory.

## Default and retiring custody

The default description keeps the owned worker-environment cell until its operation is destroyed, after worker settlement. It does not use the retiring form's early-release promise.

The `unsafe_retiring_blocking_reserved` caller guarantees that neither the successful result nor an error, retained capture, destructor or side effect leaves a live dependency on the projected worker authority after settlement. Under that non-escape contract, the unique projected-environment cell is released before the outcome is delivered. It does not snapshot or magically retain backing that escapes through application values. Selecting the unsafe retiring entry without that ownership guarantee is invalid.

## Coverage boundary

This unit covers reserved-callback conversion and its explicit retiring variant. The [dependent blocking bind and checked literal retiring composition](prepared-blocking-bind.md) build on these owners. Scheduled native-future variants remain separate open implementation work. No build, test, example, harness or binary is executed for this documentation task; source/compile evidence and runtime behavior remain separately recorded.
