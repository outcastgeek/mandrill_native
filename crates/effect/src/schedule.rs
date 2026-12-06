//! Composable retry and repeat scheduling decisions.

mod prepared;
pub use prepared::{PreparedSchedule, PreparedScheduleAttempt, PreparedScheduleTransition};

use crate::internal::destruction::FlatDrop;
use crate::internal::outcome;
use crate::internal::runtime::{self, Context, Finish, Step};
use crate::internal::runtime_storage::Once;
use crate::memory::{
    ErasedSharedFrame, FramePool, FrameReservation, MemoryError, SharedFrameValue,
};
use crate::{
    Clock, Defect, Effect, EffectConstruction, Exit, HasClock, HasRandom, LibraryDefect, Random,
    UnitInterval,
};
use std::num::NonZeroU8;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::sync::Arc;
use std::time::Duration;

type IntersectionAdmission<I, O, P, S> = Result<Schedule<I, (O, P), S>, MemoryError>;

#[derive(Clone, Copy, Debug)]
/// Schedule sampling that adds no random jitter.
pub struct Deterministic;
#[derive(Clone, Copy, Debug)]
/// Schedule sampling that draws jitter from an environment random capability.
pub struct Randomized;
/// Supplies values used when a schedule requests randomized sampling.
pub trait ScheduleSampling<R>: Send + Sync + 'static {
    /// # Type parameters
    /// - `R`: Environment type.
    ///
    /// # Parameters
    /// - `env` (`&R`): The environment supplying this operation's capabilities.
    ///
    /// # Returns
    /// Type: `Result<Option<UnitInterval>, Defect>`.
    ///
    /// # Errors
    /// Returns the selected sampling implementation's defect if obtaining its random sample fails.
    fn sample(env: &R) -> Result<Option<UnitInterval>, Defect>;
}
impl<R> ScheduleSampling<R> for Deterministic {
    ///
    /// # Type parameters
    /// - `R`: Environment type.
    ///
    /// # Returns
    /// Type: `Result<Option<UnitInterval>, Defect>`.
    fn sample(_: &R) -> Result<Option<UnitInterval>, Defect> {
        Ok(None)
    }
}
impl<R: HasRandom> ScheduleSampling<R> for Randomized {
    ///
    /// # Type parameters
    /// - `R`: Environment type.
    ///
    /// # Parameters
    /// - `env` (`&R`): The environment supplying this operation's capabilities.
    ///
    /// # Returns
    /// Type: `Result<Option<UnitInterval>, Defect>`.
    fn sample(env: &R) -> Result<Option<UnitInterval>, Defect> {
        env.random().sample().map(Some)
    }
}
/// Combines two schedule sampling requirements into one capability.
pub trait CombineSampling<S> {
    /// Combined sampling capability produced by this composition.
    type Combined: Send + Sync + 'static;
}
impl CombineSampling<Self> for Deterministic {
    /// Type alias for combined in schedule.
    type Combined = Self;
}
impl CombineSampling<Randomized> for Deterministic {
    /// Type alias for combined in schedule.
    type Combined = Randomized;
}
impl CombineSampling<Deterministic> for Randomized {
    /// Type alias for combined in schedule.
    type Combined = Self;
}
impl CombineSampling<Self> for Randomized {
    /// Type alias for combined in schedule.
    type Combined = Self;
}

#[derive(Clone, Copy, Debug, PartialEq)]
/// A validated multiplier for exponential schedule delays.
pub struct GrowthFactor(f64);
impl GrowthFactor {
    /// # Parameters
    /// - `value` (`f64`): Value read, transformed, encoded, or stored by this operation.
    ///
    /// # Returns
    /// Type: `Result<Self, LibraryDefect>`.
    ///
    /// # Errors
    /// Returns `InvalidSchedulePolicy` if the value is non-finite or less than one.
    pub const fn new(value: f64) -> Result<Self, LibraryDefect> {
        if value.is_finite() && value >= NonZeroU8::MIN.get() as f64 {
            Ok(Self(value))
        } else {
            Err(LibraryDefect::InvalidSchedulePolicy)
        }
    }
    #[must_use]
    /// # Returns
    /// Type: `f64`.
    pub const fn get(self) -> f64 {
        self.0
    }
}
#[derive(Clone, Copy, Debug, PartialEq)]
/// A validated nonnegative factor for schedule calculations.
pub struct NonnegativeFactor(f64);
impl NonnegativeFactor {
    /// # Parameters
    /// - `value` (`f64`): Value read, transformed, encoded, or stored by this operation.
    ///
    /// # Returns
    /// Type: `Result<Self, LibraryDefect>`.
    ///
    /// # Errors
    /// Returns `InvalidSchedulePolicy` if the value is non-finite or negative.
    pub const fn new(value: f64) -> Result<Self, LibraryDefect> {
        if value.is_finite() && value >= u8::MIN as f64 {
            Ok(Self(value))
        } else {
            Err(LibraryDefect::InvalidSchedulePolicy)
        }
    }
    #[must_use]
    /// # Returns
    /// Type: `f64`.
    pub const fn get(self) -> f64 {
        self.0
    }
}

/// A schedule step that either continues with its next delay or stops.
///
/// # Type parameters
/// - `I`: Input type. Bound or type: `'static`.
/// - `O`: Output type. Bound or type: `'static`.
/// - `S`: Service or storage type. Bound or type: `'static = Deterministic`.
pub enum ScheduleDecision<I: 'static, O: 'static, S: 'static = Deterministic> {
    /// End the schedule without producing another step. Contains `O`.
    Stop(O),
    /// Continue with the next schedule or workflow step.
    Continue {
        /// The output produced by this operation. Type: `O`.
        output: O,
        /// Time to wait before the next schedule decision. Type: `Duration`.
        delay: Duration,
        /// Next position after the current record. Type: `Schedule<I, O, S>`.
        next: Schedule<I, O, S>,
    },
    /// The  failed validation. Carries `Defect`.
    Invalid(Defect),
}
/// Type alias for policy in schedule.
///
/// # Type parameters
/// - `I`: Input type.
/// - `O`: Output type.
/// - `S`: Service or storage type.
type Policy<I, O, S> =
    Arc<dyn Fn(&I, Duration, Option<UnitInterval>) -> ScheduleDecision<I, O, S> + Send + Sync>;
type StoredStep<I, O, S> = fn(
    &ErasedSharedFrame,
    &FramePool<'static>,
    &I,
    Duration,
    Option<UnitInterval>,
) -> Result<ScheduleDecision<I, O, S>, MemoryError>;

enum PolicyOwner<I: 'static, O: 'static, S: 'static> {
    Ordinary(FlatDrop<Policy<I, O, S>>),
    Counter {
        state: CounterPolicy,
        step: fn(CounterPolicy) -> ScheduleDecision<I, O, S>,
    },
    Stored {
        owner: ErasedSharedFrame,
        frames: FramePool<'static>,
        step: StoredStep<I, O, S>,
    },
    Refused(MemoryError),
}

#[derive(Clone, Copy)]
struct CounterPolicy {
    index: usize,
    timing: CounterTiming,
}

#[derive(Clone, Copy)]
enum CounterTiming {
    Limit(usize),
    Spaced(Duration),
    Exponential {
        delay: Duration,
        factor: GrowthFactor,
    },
}

struct StoredUnfold<State, F: Send + Sync + 'static> {
    state: State,
    transition: SharedFrameValue<F>,
}
/// Type alias for transition in schedule.
///
/// # Type parameters
/// - `State`: Stored state type.
/// - `I`: Input type.
/// - `O`: Output type.
type Transition<State, I, O> = Arc<
    dyn Fn(
            &State,
            &I,
            Duration,
            Option<UnitInterval>,
        ) -> Result<(O, Option<(Duration, State)>), Defect>
        + Send
        + Sync,
>;
/// A reusable policy for retries, repeats, and time-based recurrence.
///
/// # Type parameters
/// - `I`: Input type. Bound or type: `'static`.
/// - `O`: Output type. Bound or type: `'static`.
/// - `S`: Service or storage type. Bound or type: `'static = Deterministic`.
pub struct Schedule<I: 'static, O: 'static, S: 'static = Deterministic> {
    policy: PolicyOwner<I, O, S>,
}
impl<I: 'static, O: 'static, S: 'static> Clone for Schedule<I, O, S> {
    ///
    /// # Returns
    /// Type: `Self`.
    fn clone(&self) -> Self {
        let policy = match &self.policy {
            PolicyOwner::Ordinary(policy) => PolicyOwner::Ordinary(policy.clone()),
            PolicyOwner::Counter { state, step } => PolicyOwner::Counter {
                state: *state,
                step: *step,
            },
            PolicyOwner::Stored {
                owner,
                frames,
                step,
            } => match owner
                .try_clone()
                .and_then(|owner| Ok((owner, frames.try_clone()?)))
            {
                Ok((owner, frames)) => PolicyOwner::Stored {
                    owner,
                    frames,
                    step: *step,
                },
                Err(error) => PolicyOwner::Refused(error),
            },
            PolicyOwner::Refused(error) => PolicyOwner::Refused(*error),
        };
        Self { policy }
    }
}
impl<I: 'static, O: 'static, S: Send + Sync + 'static> Schedule<I, O, S> {
    #[must_use]
    /// Construct a `Schedule` from its required inputs and explicit policies.
    ///
    /// # Type parameters
    /// - `I`: Input type.
    /// - `O`: Output type.
    /// - `S`: Service or store type.
    ///
    /// # Parameters
    /// - `policy` (`impl Fn(&I, Duration, Option<UnitInterval>) -> ScheduleDecision<I, O, S> + Send + Sync + 'static`): The caller-supplied behavior policy.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn new(
        policy: impl Fn(&I, Duration, Option<UnitInterval>) -> ScheduleDecision<I, O, S>
        + Send
        + Sync
        + 'static,
    ) -> Self {
        Self {
            policy: PolicyOwner::Ordinary(FlatDrop::new(Arc::new(policy))),
        }
    }

    /// Retain a policy callback in the supplied construction bank.
    pub fn new_with_storage<R, E>(
        storage: &EffectConstruction<R, E>,
        policy: impl Fn(&I, Duration, Option<UnitInterval>) -> ScheduleDecision<I, O, S>
        + Send
        + Sync
        + 'static,
    ) -> Self {
        Self::policy_in(Some(&storage.recipes), move |_, input, elapsed, sample| {
            Ok(policy(input, elapsed, sample))
        })
        .unwrap_or_else(Self::refused)
    }

    const fn refused(error: MemoryError) -> Self {
        Self {
            policy: PolicyOwner::Refused(error),
        }
    }

    fn policy_in<F>(frames: Option<&FramePool<'static>>, policy: F) -> Result<Self, MemoryError>
    where
        F: Fn(
                Option<&FramePool<'static>>,
                &I,
                Duration,
                Option<UnitInterval>,
            ) -> Result<ScheduleDecision<I, O, S>, MemoryError>
            + Send
            + Sync
            + 'static,
    {
        let Some(frames) = frames else {
            return Ok(Self::new(move |input, elapsed, sample| {
                policy(None, input, elapsed, sample).unwrap_or_else(|_| {
                    ScheduleDecision::Invalid(LibraryDefect::ProviderCapacityFull.into())
                })
            }));
        };
        let owner = frames.reserve()?.initialize_shared(policy).into_erased();
        Ok(Self {
            policy: PolicyOwner::Stored {
                owner,
                frames: frames.try_clone()?,
                step: |owner, frames, input, elapsed, sample| {
                    let policy = owner
                        .downcast_ref::<F>()
                        .ok_or(MemoryError::UnsupportedRunContract)?;
                    policy(Some(frames), input, elapsed, sample)
                },
            },
        })
    }

    const fn policy_frames(&self) -> Result<Option<&FramePool<'static>>, MemoryError> {
        match &self.policy {
            PolicyOwner::Stored { frames, .. } => Ok(Some(frames)),
            PolicyOwner::Ordinary(_) | PolicyOwner::Counter { .. } => Ok(None),
            PolicyOwner::Refused(error) => Err(*error),
        }
    }
    /// Evaluate one scheduling decision from the current state and input.
    ///
    /// # Type parameters
    /// - `I`: Input type.
    /// - `O`: Output type.
    /// - `S`: Service or store type.
    ///
    /// # Parameters
    /// - `input` (`&I`): The input value or factory consumed by this operation.
    /// - `elapsed` (`Duration`): The elapsed supplied to this operation.
    /// - `sample` (`Option<UnitInterval>`): The sample supplied to this operation.
    ///
    /// # Returns
    /// Type: `ScheduleDecision<I, O, S>`.
    pub fn step(
        &self,
        input: &I,
        elapsed: Duration,
        sample: Option<UnitInterval>,
    ) -> ScheduleDecision<I, O, S> {
        self.step_checked(input, elapsed, sample)
            .unwrap_or_else(|_| {
                ScheduleDecision::Invalid(LibraryDefect::ProviderCapacityFull.into())
            })
    }

    fn step_checked(
        &self,
        input: &I,
        elapsed: Duration,
        sample: Option<UnitInterval>,
    ) -> Result<ScheduleDecision<I, O, S>, MemoryError> {
        match &self.policy {
            PolicyOwner::Ordinary(policy) => Ok(policy.as_ref().map_or_else(
                || ScheduleDecision::Invalid(LibraryDefect::MissingScheduleRecipe.into()),
                |policy| policy(input, elapsed, sample),
            )),
            PolicyOwner::Counter { state, step } => Ok(step(*state)),
            PolicyOwner::Stored {
                owner,
                frames,
                step,
            } => step(owner, frames, input, elapsed, sample),
            PolicyOwner::Refused(error) => Err(*error),
        }
    }

    /// Store the transition once and admit each next state from the same recipe bank.
    /// A stored retry or repeat reports exhaustion through its typed capacity policy.
    pub fn unfold_with_storage<R, E, State, F>(
        storage: &EffectConstruction<R, E>,
        state: State,
        transition: F,
    ) -> Self
    where
        State: Send + Sync + 'static,
        F: Fn(&State, &I, Duration, Option<UnitInterval>) -> PreparedScheduleTransition<State, O>
            + Send
            + Sync
            + 'static,
    {
        let schedule = storage
            .capture(transition)
            .and_then(|transition| Self::stored_unfold(&storage.recipes, state, transition));
        schedule.unwrap_or_else(Self::refused)
    }

    fn stored_unfold<State, F>(
        frames: &FramePool<'static>,
        state: State,
        transition: SharedFrameValue<F>,
    ) -> Result<Self, MemoryError>
    where
        State: Send + Sync + 'static,
        F: Fn(&State, &I, Duration, Option<UnitInterval>) -> PreparedScheduleTransition<State, O>
            + Send
            + Sync
            + 'static,
    {
        let owner = frames
            .reserve()?
            .initialize_shared(StoredUnfold { state, transition })
            .into_erased();
        Ok(Self {
            policy: PolicyOwner::Stored {
                owner,
                frames: frames.try_clone()?,
                step: |owner, frames, input, elapsed, sample| {
                    let current = owner
                        .downcast_ref::<StoredUnfold<State, F>>()
                        .ok_or(MemoryError::UnsupportedRunContract)?;
                    let decision =
                        (current.transition.value())(&current.state, input, elapsed, sample);
                    Ok(match decision {
                        Ok((output, None)) => ScheduleDecision::Stop(output),
                        Ok((output, Some((delay, state)))) => ScheduleDecision::Continue {
                            output,
                            delay,
                            next: Self::stored_unfold(
                                frames,
                                state,
                                current.transition.try_clone()?,
                            )?,
                        },
                        Err(defect) => ScheduleDecision::Invalid(defect),
                    })
                },
            },
        })
    }
    #[must_use]
    /// Build a schedule by repeatedly applying the supplied state transition.
    ///
    /// # Type parameters
    /// - `S`: Service or storage type. Bound: `Send + Sync + 'static`.
    /// - `State`: Bounds: `Send + Sync + 'static`.
    /// - `I`: Input type.
    /// - `O`: Output type.
    ///
    /// # Parameters
    /// - `state` (`State`): Current or replacement state owned by this operation.
    /// - `next` (`impl Fn( &State, &I, Duration, Option<UnitInterval>, ) -> Result<(O, Option<(Duration, State)>), Defect> + Send + Sync + 'static`): Next value or state produced by the transition.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn unfold<State: Send + Sync + 'static>(
        state: State,
        next: impl Fn(
            &State,
            &I,
            Duration,
            Option<UnitInterval>,
        ) -> Result<(O, Option<(Duration, State)>), Defect>
        + Send
        + Sync
        + 'static,
    ) -> Self {
        Self::unfold_shared(state, Arc::new(next))
    }
    ///
    /// # Type parameters
    /// - `State`: Bounds: `Send + Sync + 'static`.
    /// - `I`: Input type.
    /// - `O`: Output type.
    ///
    /// # Parameters
    /// - `state` (`State`): Current or replacement state owned by this operation.
    /// - `next` (`Transition<State, I, O>`): Next value or state produced by the transition.
    ///
    /// # Returns
    /// Type: `Self`.
    fn unfold_shared<State: Send + Sync + 'static>(
        state: State,
        next: Transition<State, I, O>,
    ) -> Self {
        Self::new(
            move |input, elapsed, sample| match next(&state, input, elapsed, sample) {
                Ok((output, None)) => ScheduleDecision::Stop(output),
                Ok((output, Some((delay, state)))) => ScheduleDecision::Continue {
                    output,
                    delay,
                    next: Self::unfold_shared(state, Arc::clone(&next)),
                },
                Err(defect) => ScheduleDecision::Invalid(defect),
            },
        )
    }
    #[must_use]
    /// Stop this schedule once its elapsed-time bound is reached.
    ///
    /// # Type parameters
    /// - `I`: Input type. Bound: `'static`.
    /// - `O`: Output type. Bound: `'static`.
    /// - `S`: Service or storage type. Bound: `Send + Sync + 'static`.
    ///
    /// # Parameters
    /// - `limit` (`Duration`): The caller-supplied limit.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn up_to(self, limit: Duration) -> Self {
        let frames = self
            .policy_frames()
            .and_then(|frames| frames.map(FramePool::try_clone).transpose());
        frames
            .and_then(|frames| self.up_to_in(limit, frames.as_ref()))
            .unwrap_or_else(Self::refused)
    }

    fn up_to_in(
        self,
        limit: Duration,
        frames: Option<&FramePool<'static>>,
    ) -> Result<Self, MemoryError> {
        Self::policy_in(frames, move |frames, input, elapsed, sample| {
            Ok(match self.step_checked(input, elapsed, sample)? {
                ScheduleDecision::Continue {
                    output,
                    delay,
                    next,
                } => match elapsed.checked_add(delay) {
                    Some(deadline) if deadline <= limit => ScheduleDecision::Continue {
                        output,
                        delay,
                        next: match frames {
                            Some(frames) => next.up_to_in(limit, Some(frames))?,
                            None => next.up_to(limit),
                        },
                    },
                    Some(_) => ScheduleDecision::Stop(output),
                    None => ScheduleDecision::Invalid(Defect::from(
                        LibraryDefect::ClockDeadlineOverflow,
                    )),
                },
                other @ (ScheduleDecision::Stop(_) | ScheduleDecision::Invalid(_)) => other,
            })
        })
    }
    /// Add environment-supplied random variation to the schedule delays.
    ///
    /// # Type parameters
    /// - `S`: Service or storage type. Bound: `Send + Sync + 'static`.
    /// - `I`: Input type.
    /// - `O`: Output type.
    ///
    /// # Parameters
    /// - `minimum` (`NonnegativeFactor`): Lower bound enforced by this policy.
    /// - `maximum` (`NonnegativeFactor`): Upper bound enforced by this policy.
    ///
    /// # Returns
    /// Type: `Result<Schedule<I, O, Randomized>, LibraryDefect>`.
    ///
    /// # Errors
    /// Returns `InvalidSchedulePolicy` if the minimum jitter factor exceeds the maximum.
    pub fn jitter(
        self,
        minimum: NonnegativeFactor,
        maximum: NonnegativeFactor,
    ) -> Result<Schedule<I, O, Randomized>, LibraryDefect> {
        if minimum.get() > maximum.get() {
            return Err(LibraryDefect::InvalidSchedulePolicy);
        }
        Ok(self.jitter_validated(minimum, maximum))
    }
    ///
    /// # Type parameters
    /// - `I`: Input type.
    /// - `O`: Output type.
    ///
    /// # Parameters
    /// - `minimum` (`NonnegativeFactor`): Lower bound enforced by this policy.
    /// - `maximum` (`NonnegativeFactor`): Upper bound enforced by this policy.
    ///
    /// # Returns
    /// Type: `Schedule<I, O, Randomized>`.
    /// Returns `Schedule<I, O, Randomized>`.
    fn jitter_validated(
        self,
        minimum: NonnegativeFactor,
        maximum: NonnegativeFactor,
    ) -> Schedule<I, O, Randomized> {
        let frames = self
            .policy_frames()
            .and_then(|frames| frames.map(FramePool::try_clone).transpose());
        frames
            .and_then(|frames| self.jitter_in(minimum, maximum, frames.as_ref()))
            .unwrap_or_else(Schedule::refused)
    }

    fn jitter_in(
        self,
        minimum: NonnegativeFactor,
        maximum: NonnegativeFactor,
        frames: Option<&FramePool<'static>>,
    ) -> Result<Schedule<I, O, Randomized>, MemoryError> {
        Schedule::policy_in(frames, move |frames, input, elapsed, sample| {
            let Some(sample) = sample else {
                return Ok(ScheduleDecision::Invalid(Defect::from(
                    LibraryDefect::InvalidSchedulePolicy,
                )));
            };
            Ok(match self.step_checked(input, elapsed, Some(sample))? {
                ScheduleDecision::Continue {
                    output,
                    delay,
                    next,
                } => {
                    let factor =
                        f64::mul_add(sample.get(), maximum.get() - minimum.get(), minimum.get());
                    match Duration::try_from_secs_f64(delay.as_secs_f64() * factor) {
                        Ok(delay) => ScheduleDecision::Continue {
                            output,
                            delay,
                            next: match frames {
                                Some(frames) => next.jitter_in(minimum, maximum, Some(frames))?,
                                None => next.jitter_validated(minimum, maximum),
                            },
                        },
                        Err(_) => ScheduleDecision::Invalid(Defect::from(
                            LibraryDefect::ClockDeadlineOverflow,
                        )),
                    }
                }
                ScheduleDecision::Stop(output) => ScheduleDecision::Stop(output),
                ScheduleDecision::Invalid(defect) => ScheduleDecision::Invalid(defect),
            })
        })
    }
    #[must_use]
    /// Continue only while both schedules continue, combining their delays.
    ///
    /// # Type parameters
    /// - `P`: Payload type. Bounds: `'static`.
    /// - `T`: Value or item type. Bounds: `Send + Sync + 'static`.
    /// - `I`: Input type.
    /// - `O`: Output type.
    /// - `S`: Service or store type.
    ///
    /// # Parameters
    /// - `right` (`Schedule<I, P, T>`): Right-hand operation composed with this one.
    ///
    /// # Returns
    /// Type: `Schedule<I, (O, P), S::Combined>`.
    pub fn intersect<P: 'static, T: Send + Sync + 'static>(
        self,
        right: Schedule<I, P, T>,
    ) -> Schedule<I, (O, P), S::Combined>
    where
        S: CombineSampling<T>,
    {
        let frames = self.policy_frames().and_then(|left| {
            left.or(right.policy_frames()?)
                .map(FramePool::try_clone)
                .transpose()
        });
        frames
            .and_then(|frames| self.intersect_in(right, frames.as_ref()))
            .unwrap_or_else(Schedule::refused)
    }

    fn intersect_in<P: 'static, T: Send + Sync + 'static>(
        self,
        right: Schedule<I, P, T>,
        frames: Option<&FramePool<'static>>,
    ) -> IntersectionAdmission<I, O, P, S::Combined>
    where
        S: CombineSampling<T>,
    {
        Schedule::policy_in(frames, move |frames, input, elapsed, sample| {
            let left = self.step_checked(input, elapsed, sample)?;
            let right = right.step_checked(input, elapsed, sample)?;
            Ok(match (left, right) {
                (ScheduleDecision::Invalid(defect), _) | (_, ScheduleDecision::Invalid(defect)) => {
                    ScheduleDecision::Invalid(defect)
                }
                (
                    ScheduleDecision::Stop(a) | ScheduleDecision::Continue { output: a, .. },
                    ScheduleDecision::Stop(b),
                )
                | (ScheduleDecision::Stop(a), ScheduleDecision::Continue { output: b, .. }) => {
                    ScheduleDecision::Stop((a, b))
                }
                (
                    ScheduleDecision::Continue {
                        output: a,
                        delay: ad,
                        next: an,
                    },
                    ScheduleDecision::Continue {
                        output: b,
                        delay: bd,
                        next: bn,
                    },
                ) => ScheduleDecision::Continue {
                    output: (a, b),
                    delay: ad.max(bd),
                    next: match frames {
                        Some(frames) => an.intersect_in(bn, Some(frames))?,
                        None => an.intersect(bn),
                    },
                },
            })
        })
    }
}
impl<I: 'static> Schedule<I, usize> {
    #[must_use]
    /// Continue for the caller-specified number of recurrences.
    ///
    /// # Type parameters
    /// - `I`: Input type. Bound: `'static`.
    ///
    /// # Parameters
    /// - `count` (`usize`): Caller-selected number of iterations, values, or permits.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn recurs(count: usize) -> Self {
        Self::counter(CounterPolicy {
            index: 0,
            timing: CounterTiming::Limit(count),
        })
    }
    #[must_use]
    /// Continue with the caller-specified delay between decisions.
    ///
    /// # Type parameters
    /// - `I`: Input type. Bound: `'static`.
    ///
    /// # Parameters
    /// - `delay` (`Duration`): The delay supplied to this operation.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn spaced(delay: Duration) -> Self {
        Self::counter(CounterPolicy {
            index: 0,
            timing: CounterTiming::Spaced(delay),
        })
    }
    #[must_use]
    /// Grow each delay by a validated factor until the schedule stops.
    ///
    /// # Type parameters
    /// - `I`: Input type. Bound: `'static`.
    ///
    /// # Parameters
    /// - `initial` (`Duration`): Initial value used before any state transition.
    /// - `factor` (`GrowthFactor`): The factor supplied to this operation.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn exponential(initial: Duration, factor: GrowthFactor) -> Self {
        Self::counter(CounterPolicy {
            index: 0,
            timing: CounterTiming::Exponential {
                delay: initial,
                factor,
            },
        })
    }

    fn counter(state: CounterPolicy) -> Self {
        Self {
            policy: PolicyOwner::Counter {
                state,
                step: Self::counter_step,
            },
        }
    }

    fn counter_step(state: CounterPolicy) -> ScheduleDecision<I, usize> {
        if let CounterTiming::Limit(limit) = state.timing
            && state.index >= limit
        {
            return ScheduleDecision::Stop(state.index);
        }
        let Some(index) = state.index.checked_add(1) else {
            return ScheduleDecision::Invalid(LibraryDefect::ScheduleCountOverflow.into());
        };
        let (delay, timing) = match state.timing {
            CounterTiming::Limit(_) => (Duration::ZERO, state.timing),
            CounterTiming::Spaced(delay) => (delay, state.timing),
            CounterTiming::Exponential { delay, factor } => {
                let Ok(next) = Duration::try_from_secs_f64(delay.as_secs_f64() * factor.get())
                else {
                    return ScheduleDecision::Invalid(LibraryDefect::ClockDeadlineOverflow.into());
                };
                (
                    delay,
                    CounterTiming::Exponential {
                        delay: next,
                        factor,
                    },
                )
            }
        };
        ScheduleDecision::Continue {
            output: state.index,
            delay,
            next: Self::counter(CounterPolicy { index, timing }),
        }
    }
}

/// Selects the failure for retry or the success for repetition from an exit.
trait Selection<A, E> {
    /// Type alias for input in schedule.
    type Input;
    ///
    /// # Type parameters
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    ///
    /// # Parameters
    /// - `outcome` (`&Exit<A, E>`): Complete terminal outcome, including expected errors and cleanup failures.
    ///
    /// # Returns
    /// Type: `Option<&Self::Input>`.
    /// Returns the value when present, or `None`.
    fn selected(outcome: &Exit<A, E>) -> Option<&Self::Input>;
}
/// Typed retry used by schedule.
struct Retry;
/// Typed repeat used by schedule.
struct Repeat;
impl<A, E> Selection<A, E> for Retry {
    /// Type alias for input in schedule.
    type Input = E;
    ///
    /// # Type parameters
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    ///
    /// # Parameters
    /// - `outcome` (`&Exit<A, E>`): Complete terminal outcome, including expected errors and cleanup failures.
    ///
    /// # Returns
    /// Type: `Option<&E>`.
    /// Returns the value when present, or `None`.
    fn selected(outcome: &Exit<A, E>) -> Option<&E> {
        match outcome {
            Exit::Fail(error) => Some(error),
            Exit::Success(_) | Exit::Die(_) | Exit::Interrupted | Exit::FinalizationFailed(_) => {
                None
            }
        }
    }
}
impl<A, E> Selection<A, E> for Repeat {
    /// Type alias for input in schedule.
    type Input = A;
    ///
    /// # Type parameters
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    ///
    /// # Parameters
    /// - `outcome` (`&Exit<A, E>`): Complete terminal outcome, including expected errors and cleanup failures.
    ///
    /// # Returns
    /// Type: `Option<&A>`.
    /// Returns the value when present, or `None`.
    fn selected(outcome: &Exit<A, E>) -> Option<&A> {
        match outcome {
            Exit::Success(value) => Some(value),
            Exit::Fail(_) | Exit::Die(_) | Exit::Interrupted | Exit::FinalizationFailed(_) => None,
        }
    }
}
struct Series<Schedule, R, E> {
    schedule: Schedule,
    storage: Option<EffectConstruction<R, E>>,
}

fn reserve_continuation<A, E, R, F: Send>(
    context: &Context,
    storage: Option<&EffectConstruction<R, E>>,
) -> Result<Option<FrameReservation<'static, F>>, Exit<A, E>> {
    storage
        .map(|storage| {
            context
                .frames()
                .ok_or(MemoryError::MissingRuntimeStorage)
                .and_then(crate::memory::FramePool::reserve)
                .map_err(|error| runtime::capacity_failure(storage.on_capacity, error))
        })
        .transpose()
}

/// Run an attempt while retaining its full outcome through the next decision and wait.
fn attempt<A, E, R, O, S, T>(
    program: Effect<A, E, R>,
    series: Series<Schedule<T::Input, O, S>, R, E>,
    started: Duration,
    env: Arc<R>,
    context: Context,
    finish: Finish<A, E>,
) -> Step
where
    A: Send + 'static,
    E: Send + 'static,
    R: HasClock + Send + Sync + 'static,
    O: Send + 'static,
    S: ScheduleSampling<R>,
    T: Selection<A, E> + Send + 'static,
    T::Input: 'static,
{
    let Series { schedule, storage } = series;
    let stored = storage.is_some();
    let settle = move |finish: Finish<A, E>, outcome| {
        if stored {
            finish.call(outcome).unwrap_or(Step::Done)
        } else {
            runtime::finish(finish, outcome)
        }
    };
    let repeated = match retain_repeated_recipe(&program, stored) {
        Ok(repeated) => repeated,
        Err(error) => return settle(finish, schedule_capacity_failure(storage.as_ref(), error)),
    };
    let frame = match reserve_continuation(&context, storage.as_ref()) {
        Ok(frame) => frame,
        Err(failure) => return settle(finish, failure),
    };
    let program_env = Arc::clone(&env);
    let program_context = match context.try_capture() {
        Ok(context) => context,
        Err(error) => return settle(finish, schedule_capacity_failure(storage.as_ref(), error)),
    };
    let completed = move |raw| {
        let previous = runtime::publish(raw, &context);
        let Some(input) = T::selected(&previous) else {
            return settle(finish, previous);
        };
        let decision = match decide_schedule(&schedule, input, env.as_ref(), started, stored) {
            Ok(decision) => decision,
            Err(DecisionFailure::Capacity(error)) => {
                let failure = schedule_capacity_failure(storage.as_ref(), error);
                return settle(finish, discard_previous_on_failure(previous, failure));
            }
            Err(DecisionFailure::Defect(defect)) => {
                return settle(finish, outcome::append_cleanup(previous, Exit::Die(defect)));
            }
        };
        match decision {
            ScheduleDecision::Stop(output) => {
                settle(finish, discard_schedule_output(output, previous))
            }
            ScheduleDecision::Invalid(defect) => {
                settle(finish, outcome::append_cleanup(previous, Exit::Die(defect)))
            }
            ScheduleDecision::Continue {
                output,
                delay,
                next,
            } => {
                if let Err(panic) = catch_unwind(AssertUnwindSafe(|| drop(output))) {
                    return settle(
                        finish,
                        outcome::append_cleanup(previous, Exit::Die(Defect::from_panic(panic))),
                    );
                }
                let frame = match reserve_continuation(&context, storage.as_ref()) {
                    Ok(frame) => frame,
                    Err(failure) => {
                        return settle(finish, discard_previous_on_failure(previous, failure));
                    }
                };
                let sleep = storage
                    .as_ref()
                    .map(|storage| crate::effect! { sleep; storage: storage, duration: delay, });
                let sleep_env = Arc::clone(&env);
                let sleep_context = match context.try_capture() {
                    Ok(context) => context,
                    Err(error) => {
                        let failure = schedule_capacity_failure(storage.as_ref(), error);
                        return settle(finish, discard_previous_on_failure(previous, failure));
                    }
                };
                let next = Series {
                    schedule: next,
                    storage,
                };
                let slept = move |slept: Exit<(), E>| match discard_after_sleep(previous, slept)
                    .into_failure()
                {
                    Ok(()) => {
                        attempt::<A, E, R, O, S, T>(repeated, next, started, env, context, finish)
                    }
                    Err(failure) => settle(finish, failure),
                };
                let continuation = match frame {
                    Some(frame) => Once::prepared(frame, slept),
                    None => runtime::continuation(slept),
                };
                dispatch_schedule_sleep(sleep, sleep_env, sleep_context, continuation, delay)
            }
        }
    };
    let continuation = match frame {
        Some(frame) => Once::prepared(frame, completed),
        None => runtime::continuation(completed),
    };
    program.execute(program_env, program_context, continuation)
}

fn retain_repeated_recipe<A, E, R>(
    program: &Effect<A, E, R>,
    stored: bool,
) -> Result<Effect<A, E, R>, MemoryError>
where
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    if stored {
        program.try_clone_recipe()
    } else {
        Ok(program.clone())
    }
}

fn dispatch_schedule_sleep<E, R>(
    sleep: Option<Effect<(), E, R>>,
    env: Arc<R>,
    context: Context,
    continuation: Finish<(), E>,
    delay: Duration,
) -> Step
where
    E: Send + 'static,
    R: HasClock + Send + Sync + 'static,
{
    match sleep {
        Some(sleep) => sleep.execute(env, context, continuation),
        None => runtime::operation_entry(context, continuation, move |context, finish| {
            crate::clock::start_ordinary_sleep(delay, env, context, finish)
        }),
    }
}

enum DecisionFailure {
    Capacity(MemoryError),
    Defect(Defect),
}

fn decide_schedule<I: 'static, O: 'static, S: ScheduleSampling<R>, R: HasClock>(
    schedule: &Schedule<I, O, S>,
    input: &I,
    env: &R,
    started: Duration,
    stored: bool,
) -> Result<ScheduleDecision<I, O, S>, DecisionFailure> {
    match catch_unwind(AssertUnwindSafe(|| {
        let elapsed = env
            .clock()
            .now()
            .checked_sub(started)
            .ok_or_else(|| Defect::from(LibraryDefect::ClockDeadlineOverflow))?;
        let sample = S::sample(env)?;
        Ok::<_, Defect>(if stored {
            schedule.step_checked(input, elapsed, sample)
        } else {
            Ok(schedule.step(input, elapsed, sample))
        })
    })) {
        Ok(Ok(Ok(decision))) => Ok(decision),
        Ok(Ok(Err(error))) => Err(DecisionFailure::Capacity(error)),
        Ok(Err(defect)) => Err(DecisionFailure::Defect(defect)),
        Err(panic) => Err(DecisionFailure::Defect(Defect::from_panic(panic))),
    }
}

fn discard_schedule_output<O, A, E>(output: O, previous: Exit<A, E>) -> Exit<A, E> {
    match catch_unwind(AssertUnwindSafe(|| drop(output))) {
        Ok(()) => previous,
        Err(panic) => outcome::append_cleanup(previous, Exit::Die(Defect::from_panic(panic))),
    }
}

fn discard_after_sleep<A, E>(previous: Exit<A, E>, slept: Exit<(), E>) -> Exit<(), E> {
    let discarded = catch_unwind(AssertUnwindSafe(|| drop(previous)));
    match slept.into_failure() {
        Ok(()) => match discarded {
            Ok(()) => Exit::Success(()),
            Err(panic) => Exit::Die(Defect::from_panic(panic)),
        },
        Err(failure) => match discarded {
            Ok(()) => failure,
            Err(panic) => outcome::append_cleanup(failure, Exit::Die(Defect::from_panic(panic))),
        },
    }
}

fn discard_previous_on_failure<A, E>(previous: Exit<A, E>, failure: Exit<A, E>) -> Exit<A, E> {
    match catch_unwind(AssertUnwindSafe(|| drop(previous))) {
        Ok(()) => failure,
        Err(panic) => outcome::append_cleanup(failure, Exit::Die(Defect::from_panic(panic))),
    }
}

fn schedule_capacity_failure<A, R, E>(
    storage: Option<&EffectConstruction<R, E>>,
    error: MemoryError,
) -> Exit<A, E> {
    storage.map_or_else(
        || Exit::Die(LibraryDefect::ProviderCapacityFull.into()),
        |storage| runtime::capacity_failure(storage.on_capacity, error),
    )
}

///
/// # Type parameters
/// - `A`: Successful application-value type. Additional bound: `Send + 'static`.
/// - `E`: Expected application-error type. Additional bound: `Send + 'static`.
/// - `R`: Environment type supplying required capabilities. Additional bound: `HasClock + Send + Sync + 'static`.
/// - `O`: Output or terminal value type. Additional bound: `Send + 'static`.
/// - `S`: State or store value type. Additional bound: `ScheduleSampling<R>`.
/// - `T`: Stored or transferred value type. Additional bound: `Selection<A, E> + Send + 'static`. Additional bound: `:Input: 'static`.
///
/// # Parameters
/// - `program` (`Effect<A, E, R>`): Lazy Effect description executed or transformed here.
/// - `schedule` (`Schedule<T::Input, O, S>`): The schedule supplied to this operation.
///
/// # Returns
/// Type: `Effect<A, E, R>`.
/// Returns a lazy `Effect` with the declared success, error, and environment types.
fn iterate<A, E, R, O, S, T>(
    program: Effect<A, E, R>,
    schedule: Schedule<T::Input, O, S>,
    storage: Option<&EffectConstruction<R, E>>,
) -> Effect<A, E, R>
where
    A: Send + 'static,
    E: Send + 'static,
    R: HasClock + Send + Sync + 'static,
    O: Send + 'static,
    S: ScheduleSampling<R>,
    T: Selection<A, E> + Send + 'static,
    T::Input: 'static,
{
    let retained = match storage {
        Some(storage) => match storage.try_clone() {
            Ok(retained) => Some(retained),
            Err(error) => return Effect::construction_refused(storage, error),
        },
        None => None,
    };
    let start = move |env: Arc<R>, context, finish: Finish<A, E>| {
        let schedule = schedule.clone();
        if let PolicyOwner::Refused(error) = &schedule.policy {
            return finish
                .call(schedule_capacity_failure(retained.as_ref(), *error))
                .unwrap_or(Step::Done);
        }
        let (program, storage) = if let Some(storage) = &retained {
            match program
                .try_clone_recipe()
                .and_then(|program| Ok((program, Some(storage.try_clone()?))))
            {
                Ok(admitted) => admitted,
                Err(error) => {
                    return runtime::finish(
                        finish,
                        runtime::capacity_failure(storage.on_capacity, error),
                    );
                }
            }
        } else {
            (program.clone(), None)
        };
        let started = match catch_unwind(AssertUnwindSafe(|| env.clock().now())) {
            Ok(started) => started,
            Err(panic) => return runtime::finish(finish, Exit::Die(Defect::from_panic(panic))),
        };
        attempt::<A, E, R, O, S, T>(
            program,
            Series { schedule, storage },
            started,
            env,
            context,
            finish,
        )
    };
    match storage {
        Some(storage) => Effect::new_in(storage, start),
        None => Effect::new(start),
    }
}
impl<A: Send + 'static, E: Send + 'static, R: HasClock + Send + Sync + 'static> Effect<A, E, R> {
    /// Re-execute typed failures while the supplied schedule permits, using R's clock.
    ///
    /// A schedule failure retains the previous primary failure and ordered cleanup
    /// failures rather than replacing them. Interruption and defects keep their effect
    /// channels. The underlying program must be reusable or create fresh owned inputs;
    /// a schedule does not make a consumed one-shot input replayable.
    pub fn retry<O: Send + 'static, S: ScheduleSampling<R>>(
        self,
        schedule: Schedule<E, O, S>,
    ) -> Self {
        iterate::<A, E, R, O, S, Retry>(self, schedule, None)
    }

    /// Retry using caller-selected recipe and continuation storage.
    pub fn retry_with_storage<O: Send + 'static, S: ScheduleSampling<R>>(
        self,
        storage: &EffectConstruction<R, E>,
        schedule: Schedule<E, O, S>,
    ) -> Self {
        iterate::<A, E, R, O, S, Retry>(self, schedule, Some(storage))
    }
    /// Re-execute successful results while the schedule continues, using R's clock.
    ///
    /// Schedule evaluation and waiting remain cancellation-aware. Failure preserves
    /// existing primary/cleanup information; supply a reusable program because repeat
    /// does not clone consumed captures or choose an executor.
    pub fn repeat<O: Send + 'static, S: ScheduleSampling<R>>(
        self,
        schedule: Schedule<A, O, S>,
    ) -> Self {
        iterate::<A, E, R, O, S, Repeat>(self, schedule, None)
    }

    /// Repeat using caller-selected recipe and continuation storage.
    pub fn repeat_with_storage<O: Send + 'static, S: ScheduleSampling<R>>(
        self,
        storage: &EffectConstruction<R, E>,
        schedule: Schedule<A, O, S>,
    ) -> Self {
        iterate::<A, E, R, O, S, Repeat>(self, schedule, Some(storage))
    }
}
