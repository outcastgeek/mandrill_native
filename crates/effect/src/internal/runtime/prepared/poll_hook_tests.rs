#![cfg(test)]
//! Invalid native poll hooks report through ordinary and prepared outputs.
use super::super::{
    ClockFrontier, Context, FailureOrigin, FailureOriginOwner, OwnedPollInstrumentation,
    evaluate_context_with,
};
use super::*;
use futures_executor::block_on;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};

/// Test instrumentation that deliberately violates the callback contract.
struct InvalidHook {
    /// Description or callback used to construct the next iteration.
    repeat: bool,
    /// Value or flag recording entry into the operation.
    entered: Arc<AtomicBool>,
}
impl crate::PollInstrumentation for InvalidHook {
    /// Run the callback under the selected scope or instrumentation.
    fn with_scope(&self, _: &TraceContext, poll: &mut dyn FnMut()) -> Result<(), Defect> {
        self.entered.store(true, Ordering::Relaxed);
        if self.repeat {
            poll();
            poll();
        }
        self.entered.store(false, Ordering::Relaxed);
        Ok(())
    }
}
/// Test output recording whether the hook retires the value exactly once.
struct Output(#[doc = "Shared count of output drops."] Arc<AtomicUsize>);
impl Drop for Output {
    /// Retire any resources or registrations still held by this owner.
    fn drop(&mut self) {
        self.0.fetch_add(1, Ordering::Relaxed);
    }
}
/// Exercise malformed hook invocation and check the resulting transition and output behavior.
fn verify_invalid_hook(repeat: bool) -> Result<(), Box<dyn std::error::Error>> {
    let expected = if repeat {
        "poll hook invoked its callback more than once"
    } else {
        "poll hook did not invoke its callback"
    };
    let calls = Arc::new(AtomicUsize::new(0));
    let drops = Arc::new(AtomicUsize::new(0));
    let entered = Arc::new(AtomicBool::new(false));
    let hook = || {
        OwnedPollInstrumentation::Native(Arc::new(InvalidHook {
            repeat,
            entered: Arc::clone(&entered),
        }))
    };
    let context = Context {
        cancellation: crate::Cancellation::try_new()?,
        origin: FailureOriginOwner::try_ordinary(FailureOrigin::root())?,
        trace: TraceContext::default(),
        instrumentation: Some(hook()),
        clock_frontier: ClockFrontier::Own,
        storage_override: None,
        cleanup: false,
    };
    let ordinary = block_on(evaluate_context_with(&context, |finish| {
        let calls = Arc::clone(&calls);
        let drops = Arc::clone(&drops);
        let entered = Arc::clone(&entered);
        Step::More(Once::system(move |()| {
            assert!(entered.load(Ordering::Relaxed));
            calls.fetch_add(1, Ordering::Relaxed);
            super::super::finish(finish, Exit::<Output, ()>::Success(Output(drops)))
        }))
    }));
    assert!(matches!(ordinary, Exit::Die(defect) if defect.message() == expected));
    assert_eq!(calls.load(Ordering::Relaxed), usize::from(repeat));
    assert_eq!(drops.load(Ordering::Relaxed), usize::from(repeat));

    // Drive the actual prepared owner/output path with an admitted transition.
    // A prior success must be retired even when the hook never calls the driver.
    let memory = crate::memory! {
        total: 256 KiB, mode: prepared, metadata: work, alignment: 64,
        partition work: 256 KiB,
    }?
    .prepare()?;
    let plan = crate::effect_prepare! {
        plan;
        body: |_: Arc<()>, _: PreparedRunContext<Output, ()>, _: PreparedCancellationWait<Output, ()>| async {
            Exit::Die(Defect::static_message("unexpected test native body"))
        },
        reserve: |_: &Arc<()>, context: &PreparedRunContext<Output, ()>| context.cancelled(),
        contract: DynamicRunContract::ConcreteFuture { clock_ticks: 0, contexts: 1, listeners: 1, bridges: 0 },
    };
    let demand = plan.demand(1)?;
    // One extra caller-funded transition belongs only to this regression fixture.
    let frames = memory.frames(
        RegionId::named("work"),
        demand.frames_per_run + 1,
        demand.frame_layout,
    )?;
    let transition = frames.reserve()?;
    let run = crate::effect_prepare! {
        prepare; plan: plan, memory: memory, region: RegionId::named("work"), capacity: 1, frames: frames,
    }?;
    let _memory = memory.seal();
    let mut invocation = crate::effect_prepare! { admit; run: &run, environment: Arc::new(()), }?;
    let prepared_calls = Arc::new(AtomicUsize::new(0));
    let prepared_drops = Arc::new(AtomicUsize::new(0));
    let counted = Arc::clone(&prepared_calls);
    let active = Arc::clone(&entered);
    invocation.step = Step::More(Once::prepared(transition, move |()| {
        assert!(active.load(Ordering::Relaxed));
        counted.fetch_add(1, Ordering::Relaxed);
        Step::Done
    }));
    invocation
        .output
        .root
        .store(Exit::Success(Output(Arc::clone(&prepared_drops))));
    let mut driver = invocation.into_driver();
    driver.poll_context.instrumentation = Some(hook());
    let output = block_on(driver);
    assert!(matches!(
        output.with(|exit| matches!(exit, Exit::Die(defect) if defect.message() == expected)),
        Ok(true)
    ));
    assert_eq!(prepared_calls.load(Ordering::Relaxed), usize::from(repeat));
    assert_eq!(prepared_drops.load(Ordering::Relaxed), 1);
    drop(output);
    assert_eq!(prepared_drops.load(Ordering::Relaxed), 1);
    Ok(())
}
/// Verify that a hook that omits its callback reports a defect without running the transition.
#[test]
fn native_hook_omission_reports_defect_without_running_work()
-> Result<(), Box<dyn std::error::Error>> {
    verify_invalid_hook(false)
}
/// Verify that repeated hook invocation never reruns the transition or retires its output twice.
#[test]
fn native_hook_repetition_runs_once_and_retires_output_once()
-> Result<(), Box<dyn std::error::Error>> {
    verify_invalid_hook(true)
}
