Deferred implementation evidence uses Rust revision
`52fa8be5b85cfe2503bdc3c734b0775d76e68260`, particularly
`crates/effect/src/deferred.rs`, `prepared_deferred.rs` and the Deferred cases in
`tests/synchronization.rs`.

The Mojo `Deferred[A,E]` retains `computation.Exit[A,E]`, including unclassified
interruption, refusal, provider failure, defect and finalization reasons.
`publish_now` returns a duplicate's original exit. The explicitly named
`publish_expected_outcome` accepts `Outcome[A,E]`, lifts only success/expected E,
and returns an unchanged domain candidate when publication has already won.
No A/E copy is required. `PreparedDeferred[A,E]` names the same physical backend.

`prepare` checks out the actual state/outcome slot. `wait` separately reserves a
stable listener before linking it. Dropping/cancelling the waiter unlinks it
under the state gate before storage can retire. Native wake extraction shares
that gate with registration, and resumes outside it. `cancellation()` retains
an independent authority before a native coroutine borrows the waiter. A live
cancellation authority retains its record, even after the waiter completes.

`try_share` retains the canonical outcome and counts an observing owner.
`SharedExit.visit` borrows its success or full `FailureReason[E]` under a separate
payload inspection gate. Its observer owner pins the immutable outcome, allowing
metadata sharing, cloning and owned-take refusal inside the callback without
holding the state gate. Recursive inspection of the same payload is unsupported;
inspection remains serialized for non-Sync payloads. `try_take_owned` refuses
while observers exist, then transfers the original exit once. Last ownership
releases the backing even when the producer has already returned.

`DeferredWaitOperation` bridges admitted waits to `PendingOperation` and
`owned_run`. `HasDeferred` selects the state and independent listener capacity
from R. `await_shared_effect` builds a cold `Effect[SharedExit[A,E],RunError,R]`:
the selected run admits its listener, and stored expected E remains observation
data rather than becoming RunError. `DeferredErrors` supplies non-raising
cancellation, driver-loss and observation-error callbacks; the Effect boundary
additionally requires its exhaustive `FailurePolicy`.

To verify an external artifact, from the repository root:

```sh
pixi run --manifest-path mpkgs/effect/pixi.toml mojo precompile mpkgs/effect/effect -o /tmp/effect.mojoc
pixi run --manifest-path mpkgs/effect/pixi.toml mojo -I /tmp mpkgs/effect/tests/deferred/structured.mojo
```

All ten positive files below passed against that artifact on pinned Mojo
`1.3.0.dev2026120405`. Substitute each filename in the consumer command above.

| Fixture | Executable evidence |
| --- | --- |
| `core.mojo` | First write, repeated shared observation, shared/consumed refusals, original owned exit |
| `move_only.mojo` | Original move-only A and original duplicate E; no payload cloning |
| `refusal.mojo` | Actual full waiter pool, local cancellation isolation, listener reuse |
| `retention.mojo` | Actual sharing-owner limit, unchanged canonical outcome, state exhaustion/reuse |
| `lifetime.mojo` | Shared failure survives producer, final observer releases physical state |
| `threads.mojo` | Two independent MAX CPU lanes reach a barrier; exactly one first writer |
| `await.mojo` | Native suspension/resume, independent cancellation and publication-before-registration race |
| `pending.mojo` | Admitted driver/observer delivery and cancellation settlement |
| `effect_bridge.mojo` | Cold selection through R, pending Effect, shared failure data and listener refusal |
| `structured.mojo` | Full interruption, defect, primary/cleanup, refusal/provider identity remain unclassified |

`negative/move_live_wait.mojo` fails compilation with `use of uninitialized
value 'waiter'` at the marked final coroutine use, after moving the borrowed
waiter. Replacing the single expression `waiter^` with `control^` produces a
positive program: the independent control cancels and resumes the live awaiter.
That repaired neighbor was compiled and executed against the same artifact.

Remaining Rust surfaces include lazy completion/producer Effect conveniences,
the owned-await Effect entry point, diagnostic panic conversion and broader
cross-thread wake/cancellation stress. The structured fixture retains primary error 7 and two physically admitted
cleanup errors 9 and 11, observes their order repeatedly, then verifies those
cleanup records retire after owned delivery. It does not establish arbitrary
depth or every concurrent finalization race. Native Mojo
coroutine frames remain compiler-owned outside the prepared slab. The pending
driver bridge uses the existing cooperative driver; this module introduces no
executor or allocator. Application inspection/error callbacks remain responsible
for their own bounded allocation behavior.


A follow-up ownership audit moved canonical installation/extraction into
mut-self state methods to give owned moves a concrete receiver origin.
`lease_payload.mojo` uses an actual SlotLease as A, observes it through two
shared views, transfers the original outcome, drops Deferred and then retires
the last payload. Exact active counts stay one until the last owner drops.
The probe passed before and after this hardening; the clock worker's separate
raw-projection regression was not reproduced in this Deferred path.
