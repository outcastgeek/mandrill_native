# Prepared blocking description

The prepared blocking description submits an owned `ParallelJob` through the caller's `HasMAXBlockingProvider`. It reuses `MAXParallelOperation` and its worker settlement; it is not a second executor or interpreter. Its result and expected-error roles are the declared `B` and `E`, and execution keeps the same caller environment `R`.

## Admission, start and queueing

Describing the operation is cold. Admission preallocates the typed MAX job storage, metadata and inherited cancellation ownership required by that invocation. It neither executes business work nor claims a blocking execution lane. A busy provider therefore does not turn description admission into a lane-capacity failure. The admitted work memory must share the allocation root of `R.memory()`; a mismatch is a typed `MemoryError.InvalidLayout` refusal. Physical admission failures retain their original memory cause in the native refusal channel rather than fabricating an application `E`.

After admission, `start` consumes the capture into the nonraising `prepare(var C, R) -> J` function. That function assembles an owned job using services selected from the actual environment; business execution belongs to `J.execute`. The worker receives that owned job and the existing cancellation view, rather than a borrowed `R` or an implicit copy of the application environment. Application captures and results need ownership evidence, not blanket `Copyable` conformance.

The first poll queues the admitted work until a MAX blocking lane is available, then launches it through the existing provider. The invocation's job storage, cancellation state and provider owners remain live while queued and running. The existing MAX operation joins and settles accepted workers before publishing their outcome or retiring the backing they can access.

## Public API sketch

These call shapes use an application-owned capture `C`, owned job `J: ParallelJob`, result `B`, error `E`, environment `R`, and thin application functions. They are not a standalone executable.

```mojo
from effect.runtime.prepared_graph import blocking

var layout = Effect[B, E, R].prepared_blocking_execution_layout[
    C, J, prepare, finish, cleanup
]()
var description = blocking[
    C, J, B, E, R, prepare, finish, cleanup
](capture^)
```

`R` must supply `HasMemory` and `HasMAXBlockingProvider`. The canonical `blocking` function returns `PreparedBlocking[C, J, B, E, R, prepare, finish, cleanup]`, an ordinary prepared `Description`; callers use the existing prepared graph construction/lowering boundary to run that description. The `Effect.prepared_blocking_execution_layout` query combines the outer pending frame and the description's real job/MAX admission layouts. Provider startup control geometry has its separate provider layout query. Both queries are cold and supply no job or business work.

| Callback | Native signature |
| --- | --- |
| `prepare` | `def(var C, R) thin -> J`, nonraising and called at start rather than admission. |
| `finish` | `def(var SlotLease[Array[J, 1]], ParallelReport) thin -> Outcome[B, E]`. |
| `cleanup` | `def(mut SlotLease[Array[J, 1]], ParallelReport) thin -> CleanupCustody[E]`. |

The owned job's `execute(mut self, cancellation)` follows the existing `ParallelJob` contract. It runs at most once, stores its typed output in owned admitted storage, and uses the provider's `TaskStatus`/`ParallelReport` protocol for completion. The preparation function must create an owned job; returning a worker borrow into the caller's environment is not this API.

## Outcomes and retirement

The job records its typed result in its admitted owning storage. `finish` consumes the actual job-array lease together with `ParallelReport` to produce `Outcome[B, E]`; `cleanup` receives the mutable job lease and report to return `CleanupCustody[E]`. Provider completion, expected application failure, interruption, driver loss and cleanup use the same MAX settlement machinery. Cancellation is cooperative: an owned job polls its cancellation view and completes required cleanup before returning.

A failed or abandoned invocation does not free job or callback storage while a worker can still access it. Describing or admitting work does not itself establish business success. Source and compilation evidence remain separate from runtime results.

## Coverage boundary

This guide covers the owned-job prepared blocking `Description`. [Reserved-callback conversion and explicit retiring custody](prepared-blocking-callbacks.md) use the canonical `blocking_reserved` and `unsafe_retiring_blocking_reserved` module functions. The [dependent blocking-bind and checked literal retiring paths](prepared-blocking-bind.md) compose those owners through the existing prepared sequence. Scheduled native-future variants remain open; these entries do not imply full blocking-family coverage. Stdlib and MAX facilities provide the native execution path; this work adds no dependency or runtime hook.
