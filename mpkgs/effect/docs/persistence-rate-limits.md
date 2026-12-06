# Persistence rate limits

[The standalone example](../examples/persistence_rate_limits.mojo) constructs a
customer-domain `RateLimiter`, a selected-R `MemoryRateLimitStore`, and a cold
acquisition. Its application explicitly supplies the absolute `UtcMillis`, cost,
policy, backing memory, store capacity, and physical-refusal mapper. There is no
captured clock, background refill task, or retry scheduler.

Use `PositiveRate` for positive UInt64 capacities, refill amounts, costs, adaptive
bounds and feedback ordinals. `RateLimitPeriod.from_millis` accepts a checked
positive value. `from_duration` rejects fractional milliseconds, zero, and a
millisecond count outside UInt64. `AdaptiveWindowPolicy` additionally checks
`minimum <= initial <= maximum`; increase and decrease are explicitly selected
positive amounts. `RateLimitPolicy` is a closed fixed-window, token-bucket, or
adaptive-window sum. A policy change under an existing key reports
`MemoryRateLimitError.PolicyConflict` rather than resetting its state.

Fixed windows are anchored to the Unix epoch and use Euclidean division, including
negative instants. Moving to a later window resets its usage; moving to an earlier
window reports `ClockRegression`. Token buckets start full, carry fractional
refill between calls, and discard any surplus once capacity is reached. Token
refill and retry-delay calculations use checked wide integer arithmetic.
Adaptive windows start at `initial`; healthy feedback increases the allowance up
to `maximum`, while overloaded feedback decreases it no lower than `minimum`.
Reports are ordered by `(instant, ordinal)`. Older and repeated reports return
`FeedbackOutcome.ignored_stale`, retaining the current allowance. Feedback does
not reset the current window's usage.

`RateLimitDecision` has four closed alternatives:

| Decision | Checked inspection |
| --- | --- |
| Allowed | `is_allowed()` and `remaining()` |
| Denied | `is_denied()`, `remaining()`, and `retry_after()` |
| ImpossibleCost | `is_impossible_cost()`, `requested()`, and `maximum()` |
| AdaptationRequired | `is_adaptation_required()`, `requested()`, and `current()` |

Payload accessors return `Optional`; a payload belonging to another alternative
is absent. Costs above the policy's maximum produce `ImpossibleCost` before
looking up or creating store state. A cost above an adaptive window's current
allowance, but within its maximum, requires feedback and produces
`AdaptationRequired`. Ordinary denial reports the remaining units and an exact
whole-millisecond retry duration. The limiter reports this duration; it does not
sleep or retry for the caller.

`RateLimiter[D]` accepts only `StableKey[D]`. `acquire` and `feedback` select
`HasRateLimitStore.Store` from the executing environment and preserve that
provider's error in `RateLimitError.Uncertain`. Feedback on a nonadaptive rule
returns `UnsupportedFeedback` without consulting the store.
`take_uncertain()` consumes the wrapper and returns its original backend cause
when present. Native store adapters retain complete failure reasons, including
interruption, defects, and cleanup failures.

The identity-error methods accept an
`EffectConstruction[RateLimitError[R.Store.Error], R]`, including the caller's
selected physical-refusal policy. When physical memory failures need a distinct
application role, use `acquire_mapped` and `feedback_mapped` with a target
construction and a consuming rate-error mapper. The example's `ApplicationError`
keeps the original `MemoryError` separate from `RateLimitError`; it does not
fabricate a memory failure as a backend policy error.

`MemoryRateLimitStore.new(capacity, controls)` retains the selected memory and
shares one atomic per-key accounting state across checked clones. Storage grows
from that authority. `RateLimitStoreCapacity.bounded` requires a positive number
of keys; `unbounded` imposes no logical key count but still uses fallible selected
memory. Its four backend errors are `CapacityExceeded`, `PolicyConflict`,
`ClockRegression`, and `ArithmeticOverflow`. Each acquire or feedback mutation is
serialized by the same store gate. The store is process-local; it does not claim
distributed rate limiting or crash durability.

`MemoryRateLimitStore.layer[I, E, on_memory](capacity, controls)` uses the existing
`Layer.make` construction path. It admits an owned cold factory with the supplied
memory; every build creates a fresh store. The explicit mapper selects the
layer's physical-memory error role. No acquisition or feedback is performed by
constructing the layer.

The [persistent consumer](../tests/persistence/rate_limiter.mojo) instantiates
all four decision payloads, both feedback outcomes, healthy and overloaded
feedback, unsupported feedback, the identity-wrapper route, and layer
construction. The consumer and example have compile/link evidence at `-O1`.
Neither has been executed: test, example, harness, and emitted-binary execution
remains deferred while the whole-plan source gate is closed.
