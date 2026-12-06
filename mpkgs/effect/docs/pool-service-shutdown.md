# Pool service shutdown

Pool shutdown has two owners: the scoped shutdown finalizer reports the typed
outcome, and the pool service retains the lifecycle needed to settle accepted
work. Dropping an observer does not transfer lifecycle ownership to that
observer.

The behavioral reference is the current Rust
[`pool.rs`](../../../crates/effect/src/pool.rs): `begin_shutdown` closes admission,
`shutdown_start` drains idle resources and accepted population jobs, and
`shutdown_owned` transfers the retained cleanup outcome to the owning scope.
Public `shutdown` observes `PoolEndStatus.Clean` or `PoolEndStatus.Failed`.
These responsibilities also apply to the native Mojo pool.

## Admission before publication

[`_prepare_lazy_policy` and `_prepare_dynamic_policy`](../effect/pool/resource.mojo)
first place `_PoolServices` and `_PoolState` in stable slots from the selected
control memory. The state contains a constructor-paired pointer to the service's
`lifecycle`; it does not own the service.

Before publishing the pool, each constructor retains the state for the service
and calls [`_ServiceDriver.prepare`](../effect/runtime/service_driver.mojo). That
call prepares a startup wake, a separately owned readiness wake in `RunContext`,
and a standard native `Task`. The worker owns the state and wake/context values.
It parks on the startup wake before polling shutdown. All fallible Effect
admission for this driver occurs before publication. No accepted resource has
been created at this construction stage.

The constructor then installs the retained state and driver in the service.
There is no later fallible admission between successful driver preparation and
that installation. A preparation refusal therefore prevents publication instead
of postponing a shutdown-control allocation until final release.

## Final service release

`_PoolServices.__deinit__` closes admission with `begin_shutdown`, consumes the
already prepared driver's `finish`, and only then retires its lifecycle and
state owners. `finish` notifies the startup wake and consumes the existing
nonraising task's `wait`. It creates no new native task and performs no new
Effect storage reservation during this service-drop path.

The parked worker repeatedly calls `_PoolState.poll_shutdown`. When a poll arms
readiness it awaits that prepared wake; otherwise it uses the existing
cooperative native rescheduling path. Its completion has no error-catching
fallback that replaces typed pool cleanup failures with task success. Those
failures remain in the pool's canonical shutdown custody.

The ownership direction is service → driver → state. The state's lifecycle
pointer is a borrow of the stable service cell. Neither the state nor its
intrusive lease/population registries owns the service. Pool and lease handles
retain the service separately while they need its callbacks. Joining the driver
before destroying the lifecycle keeps its raw target valid through the last
callback without a service/driver ownership cycle.

## Accepted work and typed outcomes

`poll_shutdown` first settles returns, accepted population work, and idle
disposal, including outstanding physical claims. It then calls
`_Lifecycle.poll_finish`. For a native lifecycle this reaches
[`_NativeBound._finish`](../effect/pool/native_lifecycle.mojo), which drains the
service-owned native child scope with `NativePoolTasks.poll_shutdown`, transfers
its cleanup custody, and records `finished`.

Accepted disposal has its own admitted frame and protected context. The native
disposal controller retains its command and eagerly constructed business
environment; interpreter cursors retire before that environment. Pending
readiness is forwarded back to the caller. Cancelling or retiring an observer
does not discard the accepted disposer.

The public shutdown operation reports the canonical clean/failed status. The
owning `_ShutdownFinalizer` takes the retained typed shutdown reason. Cleanup
aggregation preserves `FailureReason[E]` and `Finalization[E]`: the primary
outcome and secondary cleanup custody remain distinct. Scope-owner loss is
recorded as `PoolShutdownDriverDropped` and can coexist with retained disposer
failures. A service destructor with no remaining outcome consumer settles work;
it does not synthesize a replacement public outcome.

After canonical native finish, the launcher's child scope is already drained.
`_NativeBound.__deinit__` still calls its idempotent `launcher.shutdown`; that
method first polls the existing scope before considering its asynchronous
fallback. Unfinished/construction rollback remains a separate path; the
prepublished service driver does not establish that every native helper in the
package is free of destructor-time task construction.

## Allocation and native-runtime boundary

Effect-owned service/state slots, retained capabilities, command metadata,
cleanup storage, and the two service-driver wake cells use the selected R-backed
memory authorities. Prepared pool resource, waiter, lease-control, observer,
population, and cleanup roles keep their separate physical budgets. The service
driver's controls are charged to execution control memory, not silently borrowed
from a different prepared role.

The compiler-created coroutine frame and the standard `Task`/AsyncRT chain are
upstream allocation boundaries. `create_task` has no allocator argument in this
adapter; passing R-backed wakes and state does not prove those native allocations
use R. This change supplies no global allocator hook or whole-program allocation
proof. Allocation routing through an application-selected global allocator must
be established at the executable composition root wherever supported; dependency
internals remain subject to the documented runtime boundary.

The service joins through the standard task completion contract. This guide does
not require an internal third-party frame to be destroyed before an
`EffectOutcome` is published, and does not claim that standard task completion
proves that ordering.

This guide describes source ownership and admission behavior. Compilation,
runtime settlement, and allocation measurements require their own evidence.
