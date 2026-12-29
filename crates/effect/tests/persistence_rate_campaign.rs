use effect::effect_provide_some;
use serde_json::json;
#[path = "support/campaign_report.rs"]
mod campaign_report;

use effect::persistence::{
    AdaptiveFeedback, AdaptiveSignal, AdaptiveWindowPolicy, FeedbackOutcome, MemoryRateLimitError,
    MemoryRateLimitStore, RateLimitDecision, RateLimitPeriod, RateLimitPolicy, RateLimitStore,
    RateLimitStoreCapacity,
};
use effect::{Cancellation, Effect, Exit, JsonValue, UtcMillis};
use futures_executor::block_on;
use std::io::Write;
use std::num::{NonZeroU64, NonZeroUsize};
use std::sync::{Arc, Barrier};
use std::time::{Duration, Instant};

/// Advances the seeded xorshift generator for rate-limit workload choices.
const fn next(state: &mut u64) -> u64 {
    *state ^= *state << 13;
    *state ^= *state >> 7;
    *state ^= *state << 17;
    *state
}

/// Drives a rate-limit operation and reports any non-success outcome to the fixture.
fn success<A: Send + 'static, E: std::fmt::Debug + Send + 'static>(
    effect: &Effect<A, E>,
) -> Result<A, String> {
    match block_on(effect.run(Arc::new(()))) {
        Exit::Success(value) => Ok(value),
        Exit::Fail(error) => Err(format!("rate-limit failure: {error:?}")),
        Exit::Die(defect) => Err(format!("rate-limit defect: {defect:?}")),
        Exit::Interrupted => Err("rate-limit operation interrupted".into()),
        Exit::FinalizationFailed(error) => Err(format!("rate-limit finalization: {error:?}")),
    }
}

struct FixedModel {
    window: i64,
    used: u64,
}

impl FixedModel {
    fn acquire(
        &mut self,
        now: i64,
        cost: u64,
        capacity: u64,
        period: u64,
    ) -> Result<RateLimitDecision, Box<dyn std::error::Error>> {
        let maximum = NonZeroU64::new(capacity).ok_or("zero configured capacity")?;
        let requested = NonZeroU64::new(cost).ok_or("zero generated cost")?;
        if cost > capacity {
            return Ok(RateLimitDecision::ImpossibleCost { requested, maximum });
        }
        let period = i64::try_from(period)?;
        let observed = now.div_euclid(period);
        if observed != self.window {
            self.window = observed;
            self.used = 0;
        }
        let remaining = capacity - self.used;
        if cost <= remaining {
            self.used += cost;
            Ok(RateLimitDecision::Allowed {
                remaining: remaining - cost,
            })
        } else {
            Ok(RateLimitDecision::Denied {
                remaining,
                retry_after: Duration::from_millis(u64::try_from((observed + 1) * period - now)?),
            })
        }
    }
}

// Rational credit is deliberately distinct from the implementation's token
// count plus remainder representation: one token is `period` credit units.
struct TokenModel {
    credit: u128,
    last: i64,
}

impl TokenModel {
    fn acquire(
        &mut self,
        now: i64,
        cost: u64,
        capacity: u64,
        refill: u64,
        period: u64,
    ) -> Result<RateLimitDecision, Box<dyn std::error::Error>> {
        let maximum = NonZeroU64::new(capacity).ok_or("zero configured capacity")?;
        let requested = NonZeroU64::new(cost).ok_or("zero generated cost")?;
        if cost > capacity {
            return Ok(RateLimitDecision::ImpossibleCost { requested, maximum });
        }
        let period = u128::from(period);
        let elapsed = u128::try_from(now - self.last)?;
        self.credit =
            (self.credit + elapsed * u128::from(refill)).min(u128::from(capacity) * period);
        self.last = now;
        let available = self.credit / period;
        if u128::from(cost) <= available {
            self.credit -= u128::from(cost) * period;
            Ok(RateLimitDecision::Allowed {
                remaining: u64::try_from(available - u128::from(cost))?,
            })
        } else {
            let deficit = u128::from(cost) * period - self.credit;
            let delay = deficit.div_ceil(u128::from(refill));
            Ok(RateLimitDecision::Denied {
                remaining: u64::try_from(available)?,
                retry_after: Duration::from_millis(u64::try_from(delay)?),
            })
        }
    }
}

struct AdaptiveModel {
    window: i64,
    used: u64,
    current: u64,
    last_feedback: Option<(i64, u64)>,
}

impl AdaptiveModel {
    fn acquire(
        &mut self,
        now: i64,
        cost: u64,
        maximum: u64,
        period: u64,
    ) -> Result<RateLimitDecision, Box<dyn std::error::Error>> {
        let requested = NonZeroU64::new(cost).ok_or("zero generated cost")?;
        if cost > maximum {
            return Ok(RateLimitDecision::ImpossibleCost {
                requested,
                maximum: NonZeroU64::new(maximum).ok_or("zero adaptive maximum")?,
            });
        }
        if cost > self.current {
            return Ok(RateLimitDecision::AdaptationRequired {
                requested,
                current: NonZeroU64::new(self.current).ok_or("zero current limit")?,
            });
        }
        let period = i64::try_from(period)?;
        let observed = now.div_euclid(period);
        if observed != self.window {
            self.window = observed;
            self.used = 0;
        }
        let remaining = self.current.saturating_sub(self.used);
        if cost <= remaining {
            self.used += cost;
            Ok(RateLimitDecision::Allowed {
                remaining: remaining - cost,
            })
        } else {
            Ok(RateLimitDecision::Denied {
                remaining,
                retry_after: Duration::from_millis(u64::try_from((observed + 1) * period - now)?),
            })
        }
    }

    fn feedback(
        &mut self,
        report: AdaptiveFeedback,
        minimum: u64,
        maximum: u64,
        increase: u64,
        decrease: u64,
    ) -> Result<FeedbackOutcome, &'static str> {
        let order = (report.instant.value(), report.ordinal.get());
        if self.last_feedback.is_some_and(|previous| order <= previous) {
            return Ok(FeedbackOutcome::IgnoredStale {
                current: NonZeroU64::new(self.current).ok_or("zero current limit")?,
            });
        }
        self.current = match report.signal {
            AdaptiveSignal::Healthy => (self.current + increase).min(maximum),
            AdaptiveSignal::Overloaded => self.current.saturating_sub(decrease).max(minimum),
        };
        self.last_feedback = Some(order);
        Ok(FeedbackOutcome::Applied {
            current: NonZeroU64::new(self.current).ok_or("zero current limit")?,
        })
    }
}

struct RatePolicyConfig {
    seeds: u64,
    transitions: u64,
    base_seed: u64,
    capacity: u64,
    refill: u64,
    period: u64,
    minimum: u64,
    initial: u64,
    maximum: u64,
    increase: u64,
    decrease: u64,
    simultaneous: usize,
    seconds: u64,
    interval: RateLimitPeriod,
    fixed: RateLimitPolicy,
    token: RateLimitPolicy,
    adaptive: AdaptiveWindowPolicy,
}

/// Converts a validated positive campaign integer into a `NonZeroU64`.
fn positive(value: u64) -> NonZeroU64 {
    assert!(value > 0, "zero campaign policy");
    NonZeroU64::MIN.saturating_add(value - 1)
}

/// Loads and validates rate-limit campaign settings from the configured JSON file.
fn load_rate_config() -> Result<RatePolicyConfig, Box<dyn std::error::Error>> {
    let configured = std::env::var_os("EFFECT_CAMPAIGN_CONFIG").map_or_else(
        || std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/feature_campaigns.json"),
        std::path::PathBuf::from,
    );
    let config: JsonValue = std::fs::read_to_string(configured)?.parse()?;
    let number = |path: &[&str]| -> Result<u64, String> {
        path.iter()
            .try_fold(&config, |value, field| {
                value
                    .get(*field)
                    .ok_or_else(|| format!("missing campaign field {field}"))
            })?
            .as_u64()
            .ok_or_else(|| format!("campaign integer: {path:?}"))
    };
    let seeds = number(&["campaigns", "persistence", "seeds"])?;
    let transitions = number(&["campaigns", "persistence", "transitions"])?;
    let base_seed = number(&["seed"])?;
    let rate = |field| number(&["campaigns", "persistence", "rate_limit", field]);
    let capacity = rate("capacity")?;
    let refill = rate("refill")?;
    let period = rate("period_millis")?;
    let minimum = rate("adaptive_minimum")?;
    let initial = rate("adaptive_initial")?;
    let maximum = rate("adaptive_maximum")?;
    let increase = rate("adaptive_increase")?;
    let decrease = rate("adaptive_decrease")?;
    let simultaneous = usize::try_from(rate("simultaneous_callers")?)?;
    let seconds = number(&["budgets", "seconds"])?;
    assert!(seeds >= 1_000 && transitions >= 100 && seconds > 0);
    assert!(capacity > 0 && refill > 0 && period > 0);
    assert!(minimum > 0 && minimum <= initial && initial <= maximum);
    assert!(simultaneous > usize::try_from(capacity)?);
    let interval = RateLimitPeriod::from_millis(positive(period));
    let fixed = RateLimitPolicy::FixedWindow {
        capacity: positive(capacity),
        period: interval,
    };
    let token = RateLimitPolicy::TokenBucket {
        capacity: positive(capacity),
        refill: positive(refill),
        period: interval,
    };
    let adaptive = AdaptiveWindowPolicy::new(
        interval,
        positive(minimum),
        positive(maximum),
        positive(initial),
        positive(increase),
        positive(decrease),
    )
    .map_err(|error| format!("adaptive bounds: {error:?}"))?;
    assert!(
        AdaptiveWindowPolicy::new(
            interval,
            positive(maximum),
            positive(minimum),
            positive(initial),
            positive(increase),
            positive(decrease),
        )
        .is_err()
    );
    Ok(RatePolicyConfig {
        seeds,
        transitions,
        base_seed,
        capacity,
        refill,
        period,
        minimum,
        initial,
        maximum,
        increase,
        decrease,
        simultaneous,
        seconds,
        interval,
        fixed,
        token,
        adaptive,
    })
}

/// Shared store, key, and timing context for an adaptive rate-limit step.
struct AdaptiveStepContext<'a> {
    cfg: &'a RatePolicyConfig,
    store: &'a MemoryRateLimitStore,
    adaptive_key: &'a Arc<[u8]>,
    now: i64,
    transition: u64,
}

/// Runs the adaptive acquire or feedback branch for one transition.
fn step_adaptive_branch(
    ctx: &AdaptiveStepContext<'_>,
    adaptive_model: &mut AdaptiveModel,
    generator: &mut u64,
    decisions: &mut [u64; 4],
    feedbacks: &mut [u64; 2],
) -> Result<(), Box<dyn std::error::Error>> {
    let AdaptiveStepContext {
        cfg,
        store,
        adaptive_key,
        now,
        transition,
    } = *ctx;
    if next(generator) & 1 == 0 {
        let adaptive_cost = 1 + next(generator) % (cfg.maximum + 1);
        let actual = success(&store.acquire(
            Arc::clone(adaptive_key),
            RateLimitPolicy::AdaptiveWindow(cfg.adaptive),
            UtcMillis::new(now),
            positive(adaptive_cost),
        ))?;
        assert_eq!(
            actual,
            adaptive_model.acquire(now, adaptive_cost, cfg.maximum, cfg.period)?
        );
        *decisions
            .get_mut(decision_index(actual))
            .ok_or("invalid decision index")? += 1;
    } else {
        let delayed = next(generator) % (cfg.period + 1);
        let report = AdaptiveFeedback {
            instant: UtcMillis::new(now - i64::try_from(delayed)?),
            ordinal: positive(transition + 1),
            signal: if next(generator) & 1 == 0 {
                AdaptiveSignal::Healthy
            } else {
                AdaptiveSignal::Overloaded
            },
        };
        let actual = success(&store.feedback(Arc::clone(adaptive_key), cfg.adaptive, report))?;
        let expected = adaptive_model.feedback(
            report,
            cfg.minimum,
            cfg.maximum,
            cfg.increase,
            cfg.decrease,
        )?;
        assert_eq!(actual, expected);
        *feedbacks
            .get_mut(usize::from(matches!(
                actual,
                FeedbackOutcome::IgnoredStale { .. }
            )))
            .ok_or("invalid feedback index")? += 1;
    }
    Ok(())
}

/// Checks capacity-exceeded and policy-conflict refusals at the end of a rate-limit seed.
fn verify_rate_refusals(
    cfg: &RatePolicyConfig,
    store: &MemoryRateLimitStore,
    fixed_key: Arc<[u8]>,
    now: i64,
    first: NonZeroU64,
) {
    assert!(matches!(
        block_on(
            store
                .acquire(Arc::from(&b"fourth"[..]), cfg.fixed, UtcMillis::new(now), first)
                .run(Arc::new(()))
        ),
        Exit::Fail(MemoryRateLimitError::CapacityExceeded)
    ));
    let incompatible = RateLimitPolicy::FixedWindow {
        capacity: positive(cfg.capacity + 1),
        period: cfg.interval,
    };
    assert!(matches!(
        block_on(
            store
                .acquire(fixed_key, incompatible, UtcMillis::new(now), first)
                .run(Arc::new(()))
        ),
        Exit::Fail(MemoryRateLimitError::PolicyConflict)
    ));
}

/// Checks initial acquire outcomes for fixed, token-bucket, and adaptive limiters.
fn seed_initial_rate_acquires(
    cfg: &RatePolicyConfig,
    store: &MemoryRateLimitStore,
    fixed_key: &Arc<[u8]>,
    token_key: &Arc<[u8]>,
    adaptive_key: &Arc<[u8]>,
    first: NonZeroU64,
) -> Result<(), String> {
    assert_eq!(
        success(&store.acquire(Arc::clone(fixed_key), cfg.fixed, UtcMillis::new(0), first))?,
        RateLimitDecision::Allowed {
            remaining: cfg.capacity - 1
        }
    );
    assert_eq!(
        success(&store.acquire(Arc::clone(token_key), cfg.token, UtcMillis::new(0), first))?,
        RateLimitDecision::Allowed {
            remaining: cfg.capacity - 1
        }
    );
    assert_eq!(
        success(&store.acquire(
            Arc::clone(adaptive_key),
            RateLimitPolicy::AdaptiveWindow(cfg.adaptive),
            UtcMillis::new(0),
            first
        ))?,
        RateLimitDecision::Allowed {
            remaining: cfg.initial - 1
        }
    );
    Ok(())
}

/// Executes one seeded history across fixed-window, token-bucket, and adaptive limiters.
fn run_rate_seed(
    cfg: &RatePolicyConfig,
    seed: u64,
    started: Instant,
    decisions: &mut [u64; 4],
    feedbacks: &mut [u64; 2],
) -> Result<(), Box<dyn std::error::Error>> {
    let store = MemoryRateLimitStore::new(RateLimitStoreCapacity::Bounded(
        NonZeroUsize::MIN.saturating_add(2),
    ));
    let fixed_key: Arc<[u8]> = Arc::from(&b"fixed"[..]);
    let token_key: Arc<[u8]> = Arc::from(&b"token"[..]);
    let adaptive_key: Arc<[u8]> = Arc::from(&b"adaptive"[..]);
    let first = positive(1);
    seed_initial_rate_acquires(cfg, &store, &fixed_key, &token_key, &adaptive_key, first)?;
    let mut fixed_model = FixedModel { window: 0, used: 1 };
    let mut token_model = TokenModel {
        credit: u128::from(cfg.capacity - 1) * u128::from(cfg.period),
        last: 0,
    };
    let mut adaptive_model = AdaptiveModel {
        window: 0,
        used: 1,
        current: cfg.initial,
        last_feedback: None,
    };
    let mut generator = cfg.base_seed.wrapping_add(seed).max(1);
    let mut now = 0_i64;
    for transition in 0..cfg.transitions {
        now += i64::try_from(next(&mut generator) % (cfg.period + 2))?;
        let fixed_cost = 1 + next(&mut generator) % (cfg.capacity + 1);
        let fixed_actual = success(&store.acquire(
            Arc::clone(&fixed_key),
            cfg.fixed,
            UtcMillis::new(now),
            positive(fixed_cost),
        ))?;
        assert_eq!(
            fixed_actual,
            fixed_model.acquire(now, fixed_cost, cfg.capacity, cfg.period)?
        );
        *decisions
            .get_mut(decision_index(fixed_actual))
            .ok_or("invalid decision index")? += 1;
        let token_cost = 1 + next(&mut generator) % (cfg.capacity + 1);
        let token_actual = success(&store.acquire(
            Arc::clone(&token_key),
            cfg.token,
            UtcMillis::new(now),
            positive(token_cost),
        ))?;
        assert_eq!(
            token_actual,
            token_model.acquire(now, token_cost, cfg.capacity, cfg.refill, cfg.period)?
        );
        *decisions
            .get_mut(decision_index(token_actual))
            .ok_or("invalid decision index")? += 1;
        let adaptive_ctx = AdaptiveStepContext {
            cfg,
            store: &store,
            adaptive_key: &adaptive_key,
            now,
            transition,
        };
        step_adaptive_branch(
            &adaptive_ctx,
            &mut adaptive_model,
            &mut generator,
            decisions,
            feedbacks,
        )?;
        assert!(
            started.elapsed().as_secs() <= cfg.seconds,
            "rate campaign timed out"
        );
    }
    verify_rate_refusals(cfg, &store, fixed_key, now, first);
    Ok(())
}

/// Checks pre-cancellation and concurrent contention behavior for fixed-window limiting.
fn verify_cancellation_and_contention(
    cfg: &RatePolicyConfig,
) -> Result<(), Box<dyn std::error::Error>> {
    let cancelled_store = MemoryRateLimitStore::new(RateLimitStoreCapacity::Unbounded);
    let cancellation = Arc::new(Cancellation::try_new()?);
    assert!(cancellation.request());
    let cancellation_key: Arc<[u8]> = Arc::from(&b"precancel"[..]);
    let pre_cancelled = effect_provide_some! { program: cancelled_store
    .acquire(
        Arc::clone(&cancellation_key),
        cfg.fixed,
        UtcMillis::new(0),
        positive(1),
    ), project: |_: &Cancellation| (), };
    assert_eq!(
        block_on(pre_cancelled.run_cancellable(cancellation)),
        Exit::Interrupted
    );
    assert_eq!(
        success(&cancelled_store.acquire(
            cancellation_key,
            cfg.fixed,
            UtcMillis::new(0),
            positive(1),
        ))?,
        RateLimitDecision::Allowed {
            remaining: cfg.capacity - 1
        }
    );

    let contended = Arc::new(MemoryRateLimitStore::new(RateLimitStoreCapacity::Unbounded));
    let barrier = Arc::new(Barrier::new(cfg.simultaneous));
    let hot_key: Arc<[u8]> = Arc::from(&b"hot-window"[..]);
    let outcomes = std::thread::scope(|scope| {
        let mut threads = Vec::with_capacity(cfg.simultaneous);
        for _ in 0..cfg.simultaneous {
            let store = Arc::clone(&contended);
            let barrier = Arc::clone(&barrier);
            let key = Arc::clone(&hot_key);
            threads.push(scope.spawn(move || {
                barrier.wait();
                success(&store.acquire(key, cfg.fixed, UtcMillis::new(0), positive(1)))
            }));
        }
        threads
            .into_iter()
            .map(std::thread::ScopedJoinHandle::join)
            .collect::<Vec<_>>()
    });
    let mut allowed_remaining = Vec::new();
    let mut denied = 0_usize;
    for outcome in outcomes {
        let outcome = outcome
            .map_err(|panic| format!("native caller: {:?}", effect::Defect::from_panic(panic)))??;
        match outcome {
            RateLimitDecision::Allowed { remaining } => allowed_remaining.push(remaining),
            RateLimitDecision::Denied {
                remaining,
                retry_after,
            } => {
                assert_eq!(remaining, 0);
                assert_eq!(retry_after, Duration::from_millis(cfg.period));
                denied += 1;
            }
            RateLimitDecision::ImpossibleCost { .. }
            | RateLimitDecision::AdaptationRequired { .. } => {
                return Err(
                    "unit cost under a fixed policy has only allowed/denied outcomes".into(),
                );
            }
        }
    }
    allowed_remaining.sort_unstable();
    assert_eq!(allowed_remaining, (0..cfg.capacity).collect::<Vec<_>>());
    assert_eq!(denied, cfg.simultaneous - usize::try_from(cfg.capacity)?);
    Ok(())
}

#[test]
/// Compares configured rate-limit histories against independent reference models.
fn configured_rate_histories_match_independent_models() -> Result<(), Box<dyn std::error::Error>> {
    let cfg = load_rate_config()?;
    let started = Instant::now();
    let mut decisions = [0_u64; 4];
    let mut feedbacks = [0_u64; 2];
    for seed in 0..cfg.seeds {
        run_rate_seed(&cfg, seed, started, &mut decisions, &mut feedbacks)?;
    }
    verify_cancellation_and_contention(&cfg)?;
    assert!(decisions.into_iter().all(|count| count > 0));
    assert!(feedbacks.into_iter().all(|count| count > 0));
    campaign_report::completed(
        "persistence_rate",
        &json!({
            "seeds": cfg.seeds, "transitions": cfg.transitions,
            "decisions": decisions, "feedbacks": feedbacks,
        }),
    )?;
    writeln!(
        std::io::stderr().lock(),
        "rate model completed {} seeds x {} transitions; decisions={decisions:?}; feedbacks={feedbacks:?}",
        cfg.seeds,
        cfg.transitions
    )?;
    Ok(())
}

/// Assigns a stable count index to each kind of rate-limit decision.
const fn decision_index(decision: RateLimitDecision) -> usize {
    match decision {
        RateLimitDecision::Allowed { .. } => 0,
        RateLimitDecision::Denied { .. } => 1,
        RateLimitDecision::ImpossibleCost { .. } => 2,
        RateLimitDecision::AdaptationRequired { .. } => 3,
    }
}
