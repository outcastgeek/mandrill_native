# Calendar scheduling

`effect.time.cron` evaluates numeric five- or six-field cron expressions using
explicit Gregorian dates and a caller-selected zone. Five fields select second
zero. Lists, ranges and positive steps follow the Rust parser, including Sunday
alias seven and Unicode whitespace. `Cron[DayMatch.Either]` and
`Cron[DayMatch.Both]` select the rule when both day fields constrain the date.
Complete wildcard day fields delegate to the remaining constraint.
[Rust reference](../../../crates/effect/src/cron.rs)

```mojo
from effect.time.cron import (
    Cron, DayMatch, FixedOffsetZone, CalendarTransitionPolicy,
    CronSearchBudget, occurrences_between,
)
from effect.time import UtcMillis
from effect.memory import PreparedMemory

def main() raises:
    var cron = Cron[DayMatch.Either].parse("0 * * * *")
    var memory = PreparedMemory(2, 4096)
    var occurrences = occurrences_between[capacity=4](
        cron, UtcMillis(0), UtcMillis(7200000), FixedOffsetZone(0),
        CalendarTransitionPolicy(), CronSearchBudget(4, 100), memory,
    )
    print(occurrences.at(0).instant.value())  # 3600000
```

The capacity-selected result above owns physical storage reserved from the
supplied application partition before the first zone call. Its lifetime retains
that partition. Capacity refusal and every calendar failure retire the whole
result before returning a typed `PreparedCronError[Zone.Error]`. The error
preserves a provider error or a `MemoryError`, with the civil value when relevant.
Callers pass their R-selected memory partition directly.

The search covers `(after, through]`, enumerates local candidates within one day
of each endpoint, and validates each realized offset as an integral second with
magnitude below one day. Results use the standard library's in-place sort.
Duplicate UTC instants produce `InvalidZoneResolution`. Day and candidate
budgets report incomplete searches as typed errors. Equal endpoints produce an
empty admitted page. Reversed endpoints fail before output admission.

`CalendarZone` exposes a typed `Error` and a pure `resolve(CivilDateTime)` method.
A resolver returns `LocalResolution.unique`, `.gap`, or `.overlap`. Fixed offsets
use `FixedOffsetZone.east_seconds`. The application supplies its logical zone and
version for replay.

`CalendarTransitionPolicy[GapPolicy.Skip, OverlapPolicy.Earlier]()` is the default.
Choose `GapPolicy.Reject` and one of `OverlapPolicy.Earlier`, `.Later`, `.Both`,
or `.Reject` at compilation. Unsupported overlap choices fail specialization.
`due[capacity=4, missed=MissedOccurrencePolicy.Latest](...)` selects the latest
completed occurrence. `.All` keeps the full page and `.Skip` keeps occurrences
whose instant equals the supplied `now`.

For configuration selected at runtime, use `Cron.parse_dynamic(expression,
both_days)`, `RuntimeTransitionPolicy(reject_gap, overlap_code)`, and
`RuntimeMissedPolicy(missed_code)`. The policy constructors validate their
inputs. `due_dynamic` shares the same occurrence and retention kernels with
the static entry points.

`CivilDateTime` validates Gregorian components and the Rust calendar year range.
Conversion, parsing and policies use inline values. Application memory funds the
result page. The pinned standard `time` package supplies clocks and timing
operations. Calendar-domain evaluation is implemented here from the Rust
contracts. [Pinned standard time exports](https://github.com/modular/modular/blob/ef5ce7a4dd1523b7e3beaac244717a7fe64527dd/Mojo/stdlib/std/time/__init__.mojo)

Run `test-cron-calendar`, `test-cron-expression`, `test-cron-search` and
`test-cron-pool` through
the Effect Pixi manifest. Implementation status and outstanding evidence remain
in the [ledger](../../../scratch/plans/mojo-effect-core-2026-12-06/ledger.md).

Use `occurrences_between_runtime(..., capacity, memory)` and `due_runtime`
when output capacity is selected at runtime. They return the same owning result
interface and use the shared `PreparedValues` storage. Both static and runtime
entry points allocate physical output storage from the selected R partition.

Omit the capacity parameter for ordinary `occurrences_between(...)`. That path
starts empty and grows the shared `PreparedValues` buffer from the supplied
memory as occurrences are produced. Replacement storage is admitted before
moving the previous contents. An allocation refusal returns a typed error and
retires the partial result. An empty result needs no payload allocation.
`due[missed=...]` and the capacity-free `due_runtime` apply their policy after
the same complete search.

For repeated evaluation with storage allocated before searching, prepare a
`PreparedOccurrencePool` from a typed control region and R-selected payload
memory. `occurrences_between_prepared(..., pool)` checks out an initialized
page before the first zone call. `due_prepared[missed=...](..., pool)` requires
that page to fit the complete result before filtering. Evaluation does not
allocate replacement payload storage. Dropping a result clears its contents
and returns its page for reuse; a failed search also returns a cleared page.
Pool exhaustion therefore rejects before invoking the zone. Closing the pool
preserves live result pages until their final owners retire.
