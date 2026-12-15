//! Safe provider-neutral SQL completion observation selected through R.

use crate::{PreparedSqlOperationDemand, PreparedSqlRecipeDemand, demand_math, effect_future};
use effect::memory::{ErasedSharedFrame, MemoryError};
use effect::{Clock, Defect, Effect, EffectConstruction, Exit, HasClock, NativeContext};
use std::{alloc::Layout, sync::Arc, time::Duration};

/// SQL categories carry no raw SQL, parameter data or connection strings.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SqlOperation {
    /// A native statement returns affected-row metadata.
    Execute,
    /// Buffered native row decoding.
    Query,
    /// Optional first-row decoding.
    First,
    /// Required native scalar decoding.
    Scalar,
    /// Incremental scoped row fold.
    Fold,
    /// Ordered nontransactional native batch.
    Batch,
    /// Operation-owned transaction and cleanup.
    Transaction,
    /// Nested native savepoint and cleanup.
    Savepoint,
    /// Locked schema/history operation.
    Migration,
}
/// Independent classifications of the business result before cleanup observation.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct SqlBusinessCompletion {
    /// Whether the business result completed successfully.
    pub succeeded: bool,
    /// Whether a defect rather than an expected SQL error occurred.
    pub defected: bool,
    /// Whether cooperative interruption ended the business operation.
    pub interrupted: bool,
}

/// Redacted terminal metadata for one observed operation, including cleanup classification.
pub struct SqlCompletion {
    /// Caller-selected semantic operation category; no SQL text is included.
    pub operation: SqlOperation,
    /// Monotonic duration in Duration units supplied by R's clock provider.
    pub duration: Duration,
    /// Independent classifications of the business result.
    pub business: SqlBusinessCompletion,
    /// Whether ordered cleanup failed.
    pub cleanup_failed: bool,
    /// Optional explicit count projected from a successful result, never a payload serialization.
    pub result_count: Option<u64>,
    /// Original Effect trace for native OTel/subscriber bridges; local IDs are not `OTel` IDs.
    pub trace: effect::TraceContext,
}
/// Provider-neutral observer selected from the same application environment R.
pub trait SqlObservation: Send + Sync {
    /// Record safe completion metadata; best-effort failures cannot replace a business exit.
    fn completed(&self, completion: SqlCompletion);
    /// Record an observer defect through the selected diagnostic provider.
    fn diagnostic(&self, defect: Defect);
}
/// Erased regional capture of observation selector and result-count hooks (zero global-heap `Arc`).
struct CapturedObserveHooks<A: Send + 'static, R: Send + Sync + 'static> {
    /// Regional frame owning `(select, count)`.
    owner: ErasedSharedFrame,
    /// Project the observer from `&R`.
    select: fn(&ErasedSharedFrame, &R) -> Option<Arc<dyn SqlObservation>>,
    /// Project an optional redacted result count from `&A`.
    count: fn(&ErasedSharedFrame, &A) -> Option<u64>,
}

impl<A: Send + 'static, R: Send + Sync + 'static> CapturedObserveHooks<A, R> {
    /// Capture `(select, count)` inside caller-selected recipe storage.
    fn capture<E, Select, Count>(
        storage: &EffectConstruction<R, E>,
        select: Select,
        count: Count,
    ) -> Result<Self, MemoryError>
    where
        Select: Fn(&R) -> Arc<dyn SqlObservation> + Send + Sync + 'static,
        Count: Fn(&A) -> Option<u64> + Send + Sync + 'static,
    {
        /// Invoke the erased selector closure stored in the regional frame.
        fn invoke_select<R, Select, Count>(
            owner: &ErasedSharedFrame,
            env: &R,
        ) -> Option<Arc<dyn SqlObservation>>
        where
            Select: Fn(&R) -> Arc<dyn SqlObservation> + Send + Sync + 'static,
            Count: Send + Sync + 'static,
        {
            owner
                .downcast_ref::<(Select, Count)>()
                .map(|(select, _)| select(env))
        }
        /// Invoke the erased count closure stored in the regional frame.
        fn invoke_count<A, Select, Count>(owner: &ErasedSharedFrame, value: &A) -> Option<u64>
        where
            Select: Send + Sync + 'static,
            Count: Fn(&A) -> Option<u64> + Send + Sync + 'static,
        {
            owner
                .downcast_ref::<(Select, Count)>()
                .and_then(|(_, count)| count(value))
        }
        let owner = storage.capture((select, count))?.into_erased();
        Ok(Self {
            owner,
            select: invoke_select::<R, Select, Count>,
            count: invoke_count::<A, Select, Count>,
        })
    }

    /// Retain another counted owner of the regional hook capture.
    fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            owner: self.owner.try_clone()?,
            select: self.select,
            count: self.count,
        })
    }
}

/// State retained by [`build_observe_factory`].
type ObserveState<A, E, R> = (Effect<A, E, R>, SqlOperation, CapturedObserveHooks<A, R>);

/// Run an observed Effect and emit its redacted completion or diagnostic metadata.
async fn run_observed<A, E, R>(
    program: Effect<A, E, R>,
    operation: SqlOperation,
    hooks: CapturedObserveHooks<A, R>,
    env: Arc<R>,
    context: NativeContext,
) -> Exit<A, E>
where
    A: Send + 'static,
    E: Send + 'static,
    R: HasClock + Send + Sync + 'static,
{
    let observer = match std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        (hooks.select)(&hooks.owner, &env)
    })) {
        Ok(observer) => observer,
        Err(payload) => {
            effect::__private::retire_panic_payload(payload);
            None
        }
    };
    let pre = observer.is_some().then(|| {
        let started = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| env.clock().now()))
            .map_err(|payload| {
                std::mem::DropGuard::new(payload, effect::__private::retire_panic_payload)
            });
        let trace = context.trace().and_then(effect::TraceContext::try_clone);
        (started, trace)
    });
    let outcome = effect::effect! { run_in_context; context: context, program: program, environment: env.clone(), }.await;
    let (Some(observer), Some((started, trace))) = (observer, pre) else {
        return outcome;
    };
    let started = match started {
        Ok(started) => started,
        Err(panic) => {
            report_diagnostic(
                &observer,
                Defect::from_panic(std::mem::DropGuard::dismiss(panic)),
            );
            return outcome;
        }
    };
    let trace = match trace {
        Ok(trace) => trace,
        Err(error) => {
            report_diagnostic(&observer, Defect::from(error));
            return outcome;
        }
    };
    let completed =
        match std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| env.clock().now())) {
            Ok(completed) => completed,
            Err(panic) => {
                report_diagnostic(&observer, Defect::from_panic(panic));
                return outcome;
            }
        };
    let result_count = match &outcome {
        Exit::Success(value) => {
            match std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                (hooks.count)(&hooks.owner, value)
            })) {
                Ok(count) => count,
                Err(panic) => {
                    report_diagnostic(&observer, Defect::from_panic(panic));
                    None
                }
            }
        }
        Exit::Fail(_) | Exit::Die(_) | Exit::Interrupted | Exit::FinalizationFailed(_) => None,
    };
    let completion = SqlCompletion {
        operation,
        duration: completed.saturating_sub(started),
        business: SqlBusinessCompletion {
            succeeded: matches!(outcome, Exit::Success(_)),
            defected: matches!(outcome.primary(), effect::PrimaryOutcomeRef::Defected(_)),
            interrupted: matches!(outcome.primary(), effect::PrimaryOutcomeRef::WasInterrupted),
        },
        cleanup_failed: matches!(outcome, Exit::FinalizationFailed(_)),
        result_count,
        trace,
    };
    if let Err(panic) = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        observer.completed(completion);
    })) {
        report_diagnostic(&observer, Defect::from_panic(panic));
    }

    outcome
}

/// Shared factory builder used by both [`observe`] and its upfront demand calculators so closure
/// and future layouts match byte-for-byte with zero runtime probing.
fn build_observe_factory<A, E, R>(
    state: Option<ObserveState<A, E, R>>,
) -> impl demand_math::ContextFutureFactory<A, E, R>
where
    A: Send + 'static,
    E: Send + 'static,
    R: HasClock + Send + Sync + 'static,
{
    move |env: Arc<R>, context: NativeContext| {
        let prepared = state.as_ref().and_then(|(program, operation, hooks)| {
            hooks
                .try_clone()
                .ok()
                .map(|hooks| (program.clone(), *operation, hooks))
        });
        async move {
            let Some((program, operation, hooks)) = prepared else {
                return Exit::Die(Defect::from(MemoryError::InvalidLayout));
            };
            run_observed(program, operation, hooks, env, context).await
        }
    }
}

/// Exact upfront outer `(pending, completion)` work-frame layouts for [`observe`] with zero allocations.
#[must_use]
pub fn observe_frame_demand<A, E, R>() -> (Layout, Layout)
where
    A: Send + 'static,
    E: Send + 'static,
    R: HasClock + Send + Sync + 'static,
{
    let factory = build_observe_factory::<A, E, R>(None);
    Effect::<A, E, R>::stored_exit_future_with_context_layouts(&factory)
}

/// Exact upfront recipe-pool demand for [`observe`] with zero allocations.
///
/// # Errors
/// Returns `MemoryError::InvalidLayout` if the combined capture/recipe layout overflows.
pub fn observe_recipe_demand<A, E, R, Select, Count>()
-> Result<PreparedSqlRecipeDemand, MemoryError>
where
    A: Send + 'static,
    E: Send + 'static,
    R: HasClock + Send + Sync + 'static,
    Select: Fn(&R) -> Arc<dyn SqlObservation> + Send + Sync + 'static,
    Count: Fn(&A) -> Option<u64> + Send + Sync + 'static,
{
    let factory = build_observe_factory::<A, E, R>(None);
    let recipe_layout = demand_math::context_future_recipe_layout::<_, E>(&factory);
    let capture_layout = Layout::new::<(Select, Count)>();
    Ok(PreparedSqlRecipeDemand::new(
        2,
        demand_math::max_layout(capture_layout, recipe_layout)?,
    ))
}

/// Exact combined upfront work-frame and recipe-frame demand for [`observe`] with zero allocations.
///
/// # Errors
/// Returns `MemoryError::InvalidLayout` if the combined capture/recipe layout overflows.
pub fn observe_demand<A, E, R, Select, Count>() -> Result<PreparedSqlOperationDemand, MemoryError>
where
    A: Send + 'static,
    E: Send + 'static,
    R: HasClock + Send + Sync + 'static,
    Select: Fn(&R) -> Arc<dyn SqlObservation> + Send + Sync + 'static,
    Count: Fn(&A) -> Option<u64> + Send + Sync + 'static,
{
    let (outer_pending, outer_completion) = observe_frame_demand::<A, E, R>();
    let recipe = observe_recipe_demand::<A, E, R, Select, Count>()?;
    Ok(PreparedSqlOperationDemand {
        outer_pending,
        outer_completion,
        recipe,
    })
}

/// Observe one SQL Effect using R's monotonic clock and selected service; no exporter is mandatory.
/// Result-count projection runs only on success and must not expose values or identifiers.
pub fn observe<A, E, R>(
    storage: &EffectConstruction<R, E>,
    program: Effect<A, E, R>,
    operation: SqlOperation,
    select: impl Fn(&R) -> Arc<dyn SqlObservation> + Send + Sync + 'static,
    count: impl Fn(&A) -> Option<u64> + Send + Sync + 'static,
) -> Effect<A, E, R>
where
    A: Send + 'static,
    E: Send + 'static,
    R: HasClock + Send + Sync + 'static,
{
    let hooks = match CapturedObserveHooks::capture(storage, select, count) {
        Ok(hooks) => hooks,
        Err(error) => return Effect::construction_refused(storage, error),
    };
    let factory = build_observe_factory(Some((program, operation, hooks)));
    effect_future! { exit_with_context; storage: storage, body: factory, }
}

/// Isolate observer diagnostic failures as best effort; neither channel may replace the business exit.
fn report_diagnostic(observer: &Arc<dyn SqlObservation>, defect: Defect) {
    if let Err(payload) =
        std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| observer.diagnostic(defect)))
    {
        effect::__private::retire_panic_payload(payload);
    }
}
