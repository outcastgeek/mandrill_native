# Prepared provider admission

The reference is the current `crates/effect/src/prepared_admission.rs` at revision
`41818eeb0383b601f06a63f1ebec79febf1f88c9`. Generic Mojo controls live in
`effect.runtime.admission`. They extract the existing HTTP admission mechanism
into reusable provider controls; they do not introduce an executor or a second
capacity system.

`PreparedProviderAdmission.prepare(plan, maximum, listeners)` physically prepares
one shared admission state and its bounded latch/listener backing. Maximum must
be positive and listener count nonnegative. The PreparedMemory overload funds a
nested plan from the supplied R storage. `storage_bytes(listeners)` describes the
actual state and latch-backing partitions; `nested_storage_bytes` also includes
the enclosing nested-plan root. These use compiler layouts and existing prepared
memory accounting, not a count of logical permits or an inferred business
working set. `try_clone` retains the same controls and limits.

`admit()` first retains both required state owners, then commits both counters
under the state gate. It raises `PreparedAdmissionError` with a memory arm for a physical owner/storage
refusal or a logical-admission arm for Closed, Full or Overflow.
`visit` distinguishes those channels without replacing the original memory
facts. Refusal changes neither count. `is_open` and `active` inspect the shared
state; accepted capacity and live driver counts are distinct.

`PreparedAdmissionPermit.split()` transfers two affine authorities. The capacity
permit belongs to accepted work until that work actually settles. The driver
permit belongs to its execution wrapper until that wrapper retires. Each
`retire()` clears its own optional owner before decrementing its count and is
harmless when repeated; destruction also retires once. Retiring capacity can
allow another operation while an old driver wrapper still exists. Conversely,
driver drain says nothing about whether separately held capacity permits have
retired. Providers must attach each authority to its actual responsible owner.

`admit_drain()` retains the observed state and acquires a listener from startup
inventory before waiting or accepting work requiring that observer. Exhaustion
returns MemoryError; no late listener allocation is hidden in polling.
`stop_now()` closes admission independently of listener availability and needs
no drain observer to succeed. Readiness requires **closed admission and zero live
drivers**. Zero drivers while still open is pending. The last driver, or stop
when no drivers remain, opens the latch outside the count gate while retaining
the state owner through notification. These are readiness notifications, not
synthesized settlement or early publication of driver completion.

Drain interruption does not cancel the retained listener or turn an unsettled
provider into a ready result. Each context-based readiness path protects the
listener from cancellation and restores the caller's mask depth. The paths have
different observation contracts:

- `poll_ready(context)` returns only a readiness Boolean and does not arm the
  Effect driver's wake. Native service drivers can use their existing cooperative
  scheduled resumption to poll it again.
- `poll(context)` registers through the latch's Effect wake path before the final
  count check. A checked wake-owner retention refusal returns
  `Outcome.failure(Defect.from_memory(error))`. That fails this observation; it
  does not claim accepted work settled or release another owner's permits.
  Successful observation still requires closed admission and zero live drivers.
- Native `__await__` suspends directly on the already admitted latch listener.
  It introduces no additional listener admission or separate executor.

Dropping an observer unregisters its listener before releasing its admission-state
owner. Capacity and driver owners remain responsible for their actual work and
wrapper lifetimes even when an observation fails or disappears.

`reset_idle()` requires unique shared-state ownership and zero active/driver
counts. Live permits, cloned controls, observers and notifier owners therefore
prevent reset with Busy. The exclusive mutable reset clears the latch outside
the count gate, then reopens admission. It does not erase live obligations or
replenish a competing generation's controls. Checked preparation establishes the
positive capacity and matched listener state; explicitly unsafe raw constructors
remain responsible for valid counter/owner pairing. Capture audits recursively
check the closed state, permit and listener representations rather than treating
raw erased fields as safe ownership evidence.

HTTP's `HttpReadAdmission` is now a thin wrapper over these same controls;
`HttpAdmissionPermit`, `HttpCapacityPermit`, `HttpDriverPermit` and
`HttpProviderDrain` are compatibility import aliases to the generic types.
HTTP preparation and sizing delegate to the same plan geometry. The legacy
HTTP `admit` signature still raises MemoryError: physical errors retain their
original fields, while logical Closed maps to Closed, Full to NoSlot, and
Overflow to ArithmeticOverflow. Generic callers retain the separate typed
logical-admission arm. HTTP reset requires a mutable checked-out control, and
HTTP lifecycle drivers keep their explicit Boolean readiness polling contract.

## Ordinary provider admission

`ProviderAdmission` uses the same counter and notification machinery with explicit
caller-selected `PreparedMemory` or `MemoryPlan` backing. Choose
`AdmissionCapacity.bounded(maximum)` for a positive active-work bound, or
`AdmissionCapacity.unbounded()` for no explicit active-work bound. Unbounded
admission still obeys physical storage and representable counter limits.

`ProviderAdmission.reserve(memory_or_plan, listeners)` returns an owning
`ProviderAdmissionReservation` after admitting the state record and notification
backing. Later, `reservation^.initialize(capacity)` transfers that storage into
the initialized controller without allocating or admitting additional storage.
`prepare(memory_or_plan, capacity, listeners)` combines these phases;
`try_new(memory, capacity, listeners)` is the ordinary convenience entry point.
Storage preparation and checked retention can raise the original `MemoryError`.
`admit()` preserves physical and logical failure channels in
`PreparedAdmissionError`; `visit` distinguishes its `MemoryError` and
`AdmissionError` arms before any business callback runs.

Ordinary permits use the same affine capacity/driver split described above.
`stop()` and `try_stop()` retain the drain owner before closing admission, so a
retention refusal leaves admission open. `stop_owned()` consumes the controller
and transfers its existing owner into `ProviderDrain`. Closing itself does not
admit a listener. `drain.wait()` admits a `ProviderDrainWait` only when outstanding
drivers require observation; an already drained controller needs no listener.
A listener refusal preserves the original `MemoryError` and leaves the provider
closed. The wait supports `poll_ready(context)`, `poll(context)`, and native
`__await__`, retaining the same interruption and driver-settlement obligations
as the underlying prepared drain.

[`examples/provider_admission_ordinary.mojo`](../examples/provider_admission_ordinary.mojo)
reserves through application-selected storage before choosing a bound of one.
It rejects a second admission, releases accepted capacity while retaining the
earlier driver, accepts another request, then closes and observes drain only
after both driver authorities retire. The example uses existing native AsyncRT
awaiting; its explicit driver permits represent the corresponding wrapper
lifetimes.

## Admitted tasks and jobs

`admit_task(memory, permit^, operation^)` reserves through selected memory and
returns `(AdmittedTask[Op], RunObserver[Op.A, Op.E])`. Construction does not poll
the operation. `task.poll()` uses the existing `RunDriver`; the same task also
implements `ParallelJob.execute` through `DriverJob`, allowing an existing
provider to drive it. `request_cancel()` forwards to that driver, and native
`__await__` delegates to the existing `RunDriver` readiness path. The independent
observer retains the complete typed outcome after the task retires. On normal
terminal polling, the body releases capacity before the driver destroys the
operation and publishes its outcome; the task releases driver authority after
that settlement. Dropping an unfinished task uses the existing transport-loss
settlement path before retiring driver authority.

Before the first pending poll on the native-await path, call
`task.enable_wakes(memory)` with the same R-selected storage; this raises Closed
after retirement, while `ParallelJob.execute` remains the existing alternative.

`admit_job(permit^, job^)` returns `AdmittedJob[J]` for an existing synchronous
`ParallelJob`. Execution retains the returned `TaskStatus`, destroys the owned
job, and then retires capacity and driver authorities. Dropping an unexecuted
wrapper performs the same ownership retirement without executing business work.
The plain wrapper cannot intercept publication performed inside `J.execute`.
Typed job results need independent observation custody, such as the observer
already supplied with `DriverJob`.

`Settlement.prepare(memory)` provides a counted, selected-memory holder for one
capacity permit. `set_permit(permit^)` refuses replacement with Busy, while
`release()` atomically takes the shared permit and retires it outside the lock.
Aliases share that one release obligation.

For release before task termination or publication inside a job, prepare an empty
`Settlement`, checked-clone it into the operation or job body, then transfer the
original with `admit_task_with_settlement(memory, permit^, operation^, settlement^)`
or `admit_job_with_settlement(permit^, job^, settlement^)`. These helpers install
the permit before execution. The body calls its shared `release()` at actual
capacity settlement, allowing the task to remain pending or the job to publish
after capacity returns. Task terminal settlement and wrapper destruction retain
fallback release; the job wrapper's fallback runs after job destruction and
before driver retirement. These wrappers use the existing operation driver and
native job roles; they add no executor.

The effect-local Pixi tasks `build-provider-admission-ordinary`,
`build-provider-admission-tasks`, and `build-example-provider-admission-ordinary`
compile the corresponding consumers without running them and belong to
`build-provider-admission`. The corresponding `test-provider-admission-ordinary`,
`test-provider-admission-tasks`, and `test-example-provider-admission-ordinary`
tasks execute those sources and belong to the runtime `test` aggregate.

Current qualification is source and compile-only work. Runtime tests, examples
and probes remain deferred by the whole-plan gate. Compilation checks concrete
consumers and ownership roles, but does not establish counter transitions,
listener reuse, cancellation/wake races, drain progress or physical accounting.
