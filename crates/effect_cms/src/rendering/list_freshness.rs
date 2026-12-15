//! Resource freshness classification.
//!
//! Freshness classification compares a created UNIX timestamp against an explicit
//! reference instant (or a wall-clock reading obtained from `R: HasWallClock`) using
//! consumer-supplied week and month duration thresholds.

use std::fmt;
use std::sync::Arc;

use chrono::{DateTime, Duration, FixedOffset, TimeZone, Utc};
use effect::{
    Effect, HasWallClock, WallClock, effect, effect_map_error, effect_provide_some,
    effect_try_sync, service,
};

/// Consumer-supplied duration boundaries for resource freshness classification.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct FreshnessPolicy {
    /// Positive elapsed duration below which a non-same-day resource is classified as `"week"`.
    pub week_threshold: Duration,
    /// Elapsed duration (`>= week_threshold`) below which an older resource is classified as `"month"`.
    pub month_threshold: Duration,
}

/// Typed errors returned when freshness classification receives an invalid policy or timestamp.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum FreshnessError {
    /// `week_threshold` was non-positive or `month_threshold` was shorter than `week_threshold`.
    InvalidPolicy,
    /// The `created_at` UNIX timestamp was outside representable UTC bounds.
    InvalidTimestamp,
    /// The wall-clock reading could not be converted to a UTC timestamp.
    InvalidNow,
}

impl fmt::Display for FreshnessError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::InvalidPolicy => formatter.write_str(
                "freshness policy requires positive week_threshold and month_threshold >= week_threshold",
            ),
            Self::InvalidTimestamp => formatter.write_str("created_at timestamp is out of range"),
            Self::InvalidNow => formatter.write_str("wall clock timestamp is out of range"),
        }
    }
}

impl std::error::Error for FreshnessError {}

/// Classify the freshness of a created instant using the wall clock in `R` with explicit offset and policy.
pub fn resource_freshness_kind<E, R>(
    created_at: i64,
    offset: FixedOffset,
    policy: FreshnessPolicy,
    on_clock_error: impl Fn(<R::Clock as WallClock>::Error) -> E + Send + Sync + 'static,
    on_freshness_error: impl Fn(FreshnessError) -> E + Send + Sync + 'static,
) -> Effect<String, E, R>
where
    E: Send + 'static,
    R: HasWallClock + Send + Sync + 'static,
{
    let on_clock_error: Arc<dyn Fn(<R::Clock as WallClock>::Error) -> E + Send + Sync> =
        Arc::new(on_clock_error);
    let on_freshness_error: Arc<dyn Fn(FreshnessError) -> E + Send + Sync> =
        Arc::new(on_freshness_error);
    effect! {
        let on_clock_error = on_clock_error.clone();
        let on_freshness_error = on_freshness_error.clone();
        let clock = service! {
            env |env: &R| {
                let map = on_clock_error.clone();
                effect_provide_some! {
                    program: effect_map_error! {
                        program: env.wall_clock().now(),
                        map |error| { map(error) },
                    },
                    project |_: &R| { () },
                }
            },
        }?;
        let millis = clock?;
        let map_freshness = on_freshness_error.clone();
        effect_try_sync! {
            once;
            body: move || {
                let now = Utc
                    .timestamp_millis_opt(millis.value())
                    .single()
                    .ok_or(FreshnessError::InvalidNow)?
                    .with_timezone(&offset);
                resource_freshness_kind_at(created_at, &now, policy)
            },
            on_error: move |error| map_freshness(error),
        }?
    }
}

/// Classify the freshness of a created instant against a supplied reference instant and policy.
///
/// # Errors
///
/// Returns [`FreshnessError::InvalidPolicy`] when `policy.week_threshold <= Duration::zero()` or
/// `policy.month_threshold < policy.week_threshold`, or [`FreshnessError::InvalidTimestamp`] when
/// `created_at` is outside representable UTC bounds.
pub fn resource_freshness_kind_at(
    created_at: i64,
    now: &DateTime<FixedOffset>,
    policy: FreshnessPolicy,
) -> Result<String, FreshnessError> {
    if policy.week_threshold <= Duration::zero() || policy.month_threshold < policy.week_threshold {
        return Err(FreshnessError::InvalidPolicy);
    }
    let created = Utc
        .timestamp_opt(created_at, 0)
        .single()
        .ok_or(FreshnessError::InvalidTimestamp)?
        .with_timezone(now.offset());
    if now.date_naive() == created.date_naive() {
        return Ok("today".to_owned());
    }
    let elapsed = now.signed_duration_since(created);
    if elapsed < policy.week_threshold {
        return Ok("week".to_owned());
    }
    if elapsed < policy.month_threshold {
        return Ok("month".to_owned());
    }
    Ok(String::new())
}
