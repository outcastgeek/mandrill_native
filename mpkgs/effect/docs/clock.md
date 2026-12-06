# Clock through the environment

`MonotonicClock` observes platform-monotonic time using Mojo's `std.time.perf_counter_ns`. Construct it at the application boundary or substitute `TestClock` for deterministic tests. Both implement the same `Clock` capability. Supply the selected clock by implementing `HasClock` on R.

`clock_now` constructs a reusable `Effect[Duration, E, R]`. Construction admits the recipe. Running admits its output before reading `R.clock()`. The time source is therefore determined by the actual R at execution, and output exhaustion reaches the application failure policy. The result stores seconds and nanoseconds using exact integer conversion.

Use elapsed time or checked deadline differences within one clock's epoch. Timer registration and cooperative wakeup are separate from reading time.

The runtime fixture verifies positive elapsed platform time, nanosecond normalization, deterministic substitution between two environments, and a typed refusal with an exhausted run region.

```sh
pixi run --manifest-path mpkgs/effect/pixi.toml test-clock
```

## Wall-clock deadlines

`UtcMillis` represents a signed millisecond instant from the Unix epoch. `Deadline.at` accepts that type, and `Deadline.after` calculates an instant from an exact millisecond offset. Checked arithmetic returns a typed `TimeError` for a fractional millisecond or a result outside the signed range. `Deadline.remaining` returns `None` at or after expiry and can represent the full distance between the earliest and latest signed instants.

Persist the UTC instant with `to_be_bytes` and `from_be_bytes`. A monotonic reading has the type `Duration`, so the compiler rejects passing it as the instant to `Deadline.at`.

Supply a `WallClock` through `HasWallClock` on R. `wall_now` selects the provider during execution, after admitting the parent continuation and output. It calls the provider's `now_effect[R](construction)` operation and interprets the returned Effect with the current R and run context. A provider may suspend and return expected failures, defects, interruption, provider failures or structured finalization without first classifying them into E. Its associated failure type is the Effect's E. The existing `now()` operation is an immediate snapshot interface for callers that require that role.

`TestWallClock` stores its shared atomic timestamp in an admitted application slot. `clock.now_effect[R](construction)` retains that specific clock's storage and creates a reusable lazy reading: later `set` or `advance` calls affect subsequent executions. Running the direct recipe with another environment does not substitute that environment's clock. In contrast, `wall_now` selects the provider from each executing R. The construction argument is `EffectConstruction[Clock.Failure, R]`, retaining the selected recipe region and capacity mapper. Retaining the provider and admitting recipe storage can fail through that configured mapper; output refusal skips the atomic read. If a checked advance fails, the timestamp stays as it was.

The [wall-provider fixture](../tests/clock/wall_provider.mojo) supplies an actual pending provider, verifies selection at execution and distinct internal exit channels, and checks direct retained-provider reads. Fixture source and compiler acceptance are separate from runtime verification under the whole-goal execution gate.

```sh
pixi run --manifest-path mpkgs/effect/pixi.toml test-wall-deadline
```

## Random samples and jitter

`random_sample` describes a cold `Effect[UnitInterval, E, R]`. Implement `HasRandom` on R to select the provider. `PhiloxRandom` holds a caller-seeded instance of Mojo's standard library generator. `RandomFn` pairs a typed function with explicit state for deterministic runs. Output admission precedes the draw. Invalid samples and provider defects reach the failure policy. [Mojo Philox API](https://mojolang.org/docs/std/random/philox/)

Construct `JitteredSchedule` from a schedule and finite ordered nonnegative bounds. `step_in` requires both `HasClock` and `HasRandom`, checks elapsed time first, and scales the delay using the selected sample. Each continuation retains the same jitter bounds. The checked decision reports arithmetic failure and the provider returns its typed defect. [Rust jitter implementation](../../../crates/effect/src/schedule.rs#L588)

The existing `retry` and `repeat` constructors also accept `JitteredSchedule`.
The retained R supplies both clock and random capability. Only an expected
failure selects retry; only success selects repeat. Source completion precedes
sampling, and a decision/provider defect preserves that source primary with an
admitted cleanup reason. An interruption reaches the active source or wait
before its next poll. A continuing decision never starts a new wait after
interruption; a stopped decision preserves its prior outcome.

`time.timeout.timeout` uses the same retained environment and `PreparedClock`
waits. It polls the source before the timer, selects one winner, interrupts the
loser and waits for accepted source work and cleanup to settle. Timeout produces
the callback's E. Losing ordinary program outcomes retire; existing ordered
cleanup records are transferred to the winner, following Rust `parallel::race`.
Timer admission refusal leaves the source cold. Source success wins a same-poll
tie, including a zero-duration timer. This adapter uses existing cooperative
polling and cannot preempt a synchronous callback that does not return.

```sh
pixi run --manifest-path mpkgs/effect/pixi.toml test-random
```
