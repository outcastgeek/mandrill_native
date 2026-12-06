# Expected error mapping

Ordinary `Effect.map_error[E2, transform, on_memory](storage)` maps every
expected error in the primary outcome and ordered cleanup report. It accepts
an unknown cleanup bound. `map_error_with[C, E2, transform, on_memory](capture,
storage)` retains an audited runtime capture; its callback receives the capture
by immutable borrow and each expected error by owned transfer.

Both ordinary methods default `cleanup_bound` to `-1`. A same-type map can reuse
its existing cleanup cells. A type-changing map admits target cleanup records
from the run's selected cleanup memory using the actual completed report count.
All target reservations exist before the first mapper callback. Mapping then
runs synchronously and eagerly in primary, first-cleanup, remaining-cleanup
order, exactly once per expected error. Defects, interruption, provider failures
and admission refusals retain their separate channels. There is no callback
replay when observing, cloning or classifying a mapped report.

A real target-admission refusal invokes no mapper. The already admitted target
exit carries a `Refusal` owning the complete unchanged source exit cell. No
original error or cleanup owner is discarded. `FailurePolicy.refusal(self,
var reason: Refusal)` receives consuming access to that custody and may retain
it inside the application's E. Numeric facts and the four-argument constructor
remain available. `has_source_cause()` reports retained custody, checked
`try_clone()` retains it, and consuming `take_source_cause()` transfers its
opaque owner. The existing constructor-paired destructor retires the original
payloads when the last owner is released. Reading an erased payload still
requires the memory module's explicit unsafe, exact-type contract.

An explicit nonnegative `cleanup_bound` selects the prepared preadmission path:
its complete source demand must be known and fit before source work starts.
`map_error_with_storage` also defaults to actual-count admission; supplying an
explicit nonnegative `cleanup_bound` selects its prepared path. Same-type
mapping can reuse its existing custody. These bounds do not restrict ordinary
mapping.

Rust's ordinary `Exit::map_error` eagerly maps the primary, first cleanup and
remaining collected cleanup errors (`crates/effect/src/exit.rs`). Its ordinary
Vec allocation uses the native allocator. This implementation routes actual
Effect target admission through selected R controls and delivers typed refusal
with original-source custody; it does not introduce an ambient fallback or a
native allocation/panic catcher.

`tests/graph/ordinary_error_mapping.mojo` checks unknown-demand reports, larger
move-only target errors, thin and runtime-captured callbacks, eager exact order,
and actual target exhaustion. Its consuming policy retains the whole unmapped
source through a checked Refusal clone; original payloads retire only after the
last cause owner drops.
