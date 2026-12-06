# Native pool task ownership

`pool.native.NativePoolTasks[ServiceR,E]` is a service-owned launcher for cold
Effect jobs. It uses the existing MAX CPU provider, Effect child driver, and
scope child records. It does not implement a separate scheduler or complete
the pool lifecycle policy by itself.

`ServiceR` owns the selected prepared memory and MAX task provider. The `now`
method additionally requires its actual clock capability.
`prepare` admits a shared root record with an internal suspending scope.
`try_clone` retains that same checked root authority. `now` reads its selected
clock. Scope checkout moves only the scope authority and retains a lexical
anchor to the stable root; metadata locks are released before factory or
native callbacks run.

`launch[A,ChildR,make_child](recipe,context)` admits the owning scope child and
MAX worker storage before calling the explicit child-environment factory.
That factory only retains independently owned services. The supplied Effect
holds business work cold until admission. The existing raw Effect operation
retains child R, recipe, graph, native task, and selected worker contexts
through actual settlement. A refused worker does not invoke the child factory.
No application failure policy is fabricated or invoked.

The returned `NativePoolTask` is an independent observer. Its interrupt method
cancels local observation, leaving the root-owned child running. Dropping an
observer has the same ownership property. A checked observer clone can still
observe that child's shared exit. Consuming observation follows the existing
owning-fiber completion rules.

`poll_shutdown(report,context)` stops new admission, interrupts actual children,
and drains the internal scope. The caller retains the same report across
pending polls, including any cleanup records already transferred into it.
`shutdown()` supplies the synchronous native wait bridge and returns its own
complete scope report. The root and child environments remain retained until
settlement. Last-owner destruction settles the scope before releasing service
R; unobserved destructor reports are discarded after settlement.

The native task bridge uses the upstream coroutine/runtime allocation boundary
already used by Effect forks. Complete whole-program R routing is not claimed.
An accepted native operation that does not cooperate can prevent shutdown;
there is no timeout that returns its admitted owners early.

`tests/pool/native.mojo` runs with three configured runtime threads. It accepts
two held jobs, refuses a third before its child factory, proves observer
cancellation is local, forwards root shutdown cancellation, and verifies both
child environments retire only after their work settles. Both prepared memory
backings finish with zero occupied records.

`prepare_launch` holds the scope registration, native coroutine, MAX callbacks,
child result, cancellation, and graph storage without invoking the child factory.
The returned `PreparedNativePoolTask` registers and starts only on `commit`.
Dropping a cold token joins its cancellation path and refunds its records.
`tests/pool/native_prepared.mojo` verifies a later preparation refusal rolls back
the entire prefix with zero factory calls, and three prepared children complete
through a width-two provider after all preparation succeeds.

`pool.native_lifecycle` pairs typed create, validation, and disposal recipes
with independent business environments. Ordinary acquisition, validation, and
disposal poll the existing graph inline, matching the Rust lifecycle; they do
not submit task-provider jobs. Only background population uses native jobs.
Creation remains cancellable while preserving ownership of an actual terminal
resource; accepted disposal uses an isolated context. A dedicated disposer frame
holds its command storage, isolated context, cleanup diagnostic, typed terminal
result, and an evaluator cell with the caller-selected slab geometry before
resource creation. The graph checks the later concrete pending frame against
that accepted cell. Additional graph intermediates still require their normal
admission; this does not preflight arbitrary callback topology. Invocation retargets its trace before taking the resource; a refused
retarget preserves the admitted context and is appended to the actual disposal
outcome. Dropping an unused cold frame refunds all its records.

`tests/pool/native_lifecycle.mojo` verifies disposer admission before creation,
cold-frame refund, operation with a closed task provider, and a pending disposal
that starts and settles after the work authority closes, with zero final
occupancy. The public population adapter below reuses these operations; these helper
proofs alone do not establish every prepared policy boundary.

The lifecycle population hooks prepare all command/task owners without entering
business factories, commit accepted jobs afterward, and abort uncommitted rows
without publishing children. A `_PopulationTarget` owns the complete raw resource
result. Its masked poll can install the resource or continue a rejected-resource
disposition; the worker retains that target until it settles, then publishes its
native completion. A root-owned registry must continue polling the native receipt
before reusing a command row. Observer cancellation does not cancel the independent
population operation.

`tests/pool/native_population.mojo` verifies two cold preparations and complete
abort/refund, then two native jobs whose owning publication deliberately remains
pending. Both targets retain their resources after actual native joins despite a
cancelled observer, and all prepared memory returns to zero occupancy. The public Pool registry and ensure-size adapter use those same hooks; the
end-to-end fixture below exercises their ownership and settlement.

`pool.population.ensure_size[T,E,R,on_memory](pool,target,construction)` is a cold
Effect. Its operation admits the call token, observation/preparation/retirement
buffers, cleanup owners, physical entries, independent disposers, and native
prepared jobs before dispatch. Commit rechecks the current target, existing jobs,
and actual held capacity under the pool gate. A refusal rolls back the entire
cold prefix outside that gate. Every committed row is dispatched or handed its
actual rejection; a rejected prefix does not strand later rows.

Population targets retain metadata and standalone disposer authority. They do
not retain the host lifecycle or its native scope. An admitted disposer contains
its independent business R, selected clock, graph memory, terminal/evaluator
cells, and configured disposal callback before T exists. It remains callable
after the host lifecycle retires. Host service teardown marks metadata closed,
drains accepted jobs and rejected resources through the upstream donating wait,
then retires lifecycle services. This avoids joining a worker from its own
last-owner destructor.

`tests/pool/population.mojo` exercises the cold Effect, cancelled observation
followed by a second observer of the same jobs, pending pool close that receives
and disposes actual rejected resources, and refusal of both committed jobs by the
selected provider. It checks first/cleanup failure custody and zero final
occupancy. Prepared per-outcome cleanup accumulation and the prepared public
factory are still being integrated with the shared cleanup implementation.
