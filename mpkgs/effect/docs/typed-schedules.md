# Typed schedule policies and prepared series

The functional reference is the current `crates/effect/src/schedule.rs` and
`schedule/prepared.rs` at revision
`41818eeb0383b601f06a63f1ebec79febf1f88c9`. Mojo's
`effect.time.policies` provides one uniform `TypedSchedule[I,O,S]` carrier for
borrowed input I, owned output O and sampling requirement S. Existing counter
`Schedule`, jitter, retry/repeat and timeout entry points remain available.

`TypedScheduleDecision[I,O,S]` is a nominal owner wrapping the same Outcome
semantics: success `(output,None)` is Stop; success
`(output,Some((delay,next_policy)))` is Continue; failure Defect is Invalid.
`stop(output)` constructs Stop directly; `take` transfers its owned payload or
raises the Invalid defect, and `visit` borrows the selected arm. The nominal
carrier keeps recursive next-policy types representable without a box or extra
allocation.
`step_checked(input,elapsed,sample)` keeps physical MemoryError distinct from
logical Invalid. `step` is the compatibility observation that maps a physical
refusal to the ProviderCapacityFull defect. Neither interface copies its input.

`new_checked[C,step](memory,capture)` validates C and retains its policy owner and
selected next-state bank before erasure. `new_with_storage` retains an exact
construction refusal in the returned description instead of throwing it. Clones
share the checked owner/shim and bank fallibly. Internally, the constructor-paired
synchronous shim writes the exact live Optional-decision stack slot supplied by
the caller. The user callback never receives that raw result pointer, and an
exception leaves the initialized empty slot to unwind normally. This private ABI
boundary does not weaken the public I/O/S types or add allocation. Counter policies adapt existing
recurs/spaced/exponential state without replacing the legacy counter API.

`unfold` and `unfold_with_storage` retain the transition capture once. Each
transition borrows its current state and input, returns an owned output and
optional next state, and admits a continuing state's new policy in the selected
bank before publishing Continue. State and output need no Copyable conformance.
The policy's handle size does not infer transitive application allocation demand.

`intersect` supplies the same input, elapsed duration and sample to both checked
steps before inspecting their logical decision arms. A left physical refusal
still short-circuits, as in Rust. A logical Invalid wins over Stop/Continue;
otherwise either Stop stops the pair with both outputs. Both continuing policies
produce tuple output, the maximum delay and a continuing intersection admitted
from the selected composition bank.

`up_to` retains the current output. Continue is allowed when
`elapsed+delay <= limit`, including equality; a larger deadline becomes Stop.
Duration overflow becomes ClockDeadlineOverflow Invalid rather than wrapping.

`Deterministic` requires no random capability and supplies no sample.
`Randomized` requires R's random provider. The default `CombinedSampling` uses
the logical OR of its components. A custom marker can override
`ScheduleSampling.sample` to obtain its decision sample from R; `intersect`'s
explicit `S` parameter selects a custom combined marker and retains it through
every continuing policy. This is the Mojo adaptation of Rust's associated
`CombineSampling::Combined` type. The typed retry/repeat runner obtains one sample
per selected decision and passes that same value through a composed policy.
Deterministic overloads do not require HasRandom. Typed jitter validates finite
nonnegative factors and their ordering, requires the supplied sample, and scales
only a continuing delay. It forwards the same sample to its inner policy and
never makes another random draw itself; Stop still belongs to that one sampled
decision. New continuing wrappers use the same policy bank.

Retry selects only plain expected E outcomes; repeat selects only successful A.
They borrow the actual previous payload while evaluating the policy. Defects,
interruption and compound cleanup outcomes are terminal and do not become retry
inputs. Stop returns the previous attempt's outcome. Invalid appends a decision
defect while preserving that previous primary and cleanup structure. A physical
policy refusal follows the existing typed capacity mapping. Source attempts and
waits continue through the existing runner and R-selected clock authority.

`PreparedSchedule[State,I,O,Transition]` prepares positive concurrent-series
capacity as actual optional-State pool cells and one shared transition owner.
Its checked `storage_bytes` covers those partition geometries; surrounding plan
storage and state/capture pointees remain separate. `retry` requires I to match
the attempt's expected E, while `repeat` requires I to match A. The attempt role
creates an owned PendingOperation from the supplied RunContext and must settle
its accepted work and cleanup before returning.

Each prepared series retains its selected clock, controls and transition owner.
It admits cleanup-report storage before business callbacks and checks out its
exclusive state slot before calling the initializer or first attempt factory.
Construction stores any startup owner/clock refusal as an inline error, without
calling the capacity mapper. First poll checks pre-start cancellation before
mapping those stored errors or admitting initial state. Cancellation before
initial checkout starts neither initializer nor attempt factory. A real admission
refusal uses the supplied capacity mapper only when polled. The series audit
explicitly checks the stored attempt A and E payload types as well as the
operation, initializer, transition and capacity captures. State remains in that same slot through all
attempts and waits, and is cleared before the lease returns.

A completed attempt's previous outcome stays owned across its scheduled wait.
A transition Invalid preserves that primary and adds its defect through admitted
cleanup storage. Wait refusal/interruption/clock failure discards the previous
outcome and returns the actual wait reason. Cancellation during an accepted
attempt still waits for its own settlement; cancellation observed after a
settled attempt preserves that attempt's outcome at the enclosing boundary.
A nonzero clock frontier remains retained until the next attempt first becomes
pending, or another nonzero wait is successfully admitted. A failed sleep
admission does not clear it prematurely. An immediate wait does not replace
that frontier. Driver loss settles accepted attempt/wait ownership before state
and previous outcomes retire, preserving the actual cleanup reason.

Current qualification is source and compile-only work. Runtime tests, examples
and probes remain deferred by the whole-plan gate. Compiler acceptance checks
concrete policy/attempt roles and intended borrowing constraints; it does not
prove sample counts, timing, cleanup order, frontier progress or allocator
routing. This change makes no stock SDK qualification claim and adds no runtime,
provider or custom FFI.
