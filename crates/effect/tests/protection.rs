use effect::{
    Cancellation, CleanupFailure, Defect, Effect, Exit, Finalization, PrimaryOutcome,
    PrimaryOutcomeRef,
};
use effect::{
    effect_die, effect_future, effect_map, effect_on_interrupt, effect_resource, effect_sync,
    effect_try_sync, effect_uninterruptible,
};
use futures_executor::block_on;
use futures_util::future::{join, poll_fn};
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::task::Poll;

#[path = "support/drive.rs"]
mod drive;

#[derive(Debug, PartialEq, Eq)]
struct Error(&'static str);

#[test]
/// Checks that ensuring runs for each started exit and borrows a primary error without cloning it.
fn ensuring_runs_for_each_started_outcome_and_borrows_non_clone_primary_error() {
    let cleanups = Arc::new(AtomicUsize::new(0));
    let witness = Arc::clone(&cleanups);
    let program = effect_resource! { ensuring_release; program: { let __dsl_program: Effect < () , Error > = effect_try_sync! { body: { let __dsl_error = || Error("body"); move || Err(__dsl_error()) }, on_error: ::core::convert::identity, }; __dsl_program }, release: move |reason| {
        assert!(matches!(reason, PrimaryOutcomeRef::Failed(Error("body"))));
        let witness = Arc::clone(&witness);
        effect_resource! { release_try_sync; body: move || {
            let _ = witness.fetch_add(1, Ordering::SeqCst);
            Err(Error("cleanup"))
        }, }
    }, };
    assert_eq!(
        block_on(program.run(Arc::new(()))),
        Exit::FinalizationFailed(Finalization {
            primary: PrimaryOutcome::Failed(Error("body")),
            first: CleanupFailure::ReleaseFailure(Error("cleanup")),
            rest: effect::CleanupFailures::default(),
        })
    );
    assert_eq!(cleanups.load(Ordering::SeqCst), 1);
    let witness = Arc::clone(&cleanups);
    let finalizer = {
        let __dsl_program: Effect<(), Error> = effect_sync! { body: move || {
            let _ = witness.fetch_add(1, Ordering::SeqCst);
        }, };
        __dsl_program
    };
    for body in [
        effect_sync! { body: { let __dsl_value = (); move || __dsl_value }, },
        effect_die! { defect: Defect::new("defect"), },
    ] {
        let outcome = block_on(effect_resource! {
ensuring; program: body, release: { let __dsl_cleanup = finalizer.clone(); move |_| __dsl_cleanup.clone() },
}.run(Arc::new(())));
        assert!(matches!(outcome, Exit::Success(()) | Exit::Die(_)));
    }
    assert_eq!(cleanups.load(Ordering::SeqCst), 3);
}

#[test]
/// Checks that active cancellation waits for masked cleanup and pre-cancellation prevents acquisition from starting.
fn ensuring_awaits_masked_cleanup_after_cancellation_but_skips_pre_cancelled_start()
-> Result<(), Box<dyn std::error::Error>> {
    let token = Arc::new(Cancellation::try_new()?);
    let count = Arc::new(AtomicUsize::new(0));
    let witness = Arc::clone(&count);
    let finalizer = {
        let __dsl_program: Effect<(), Error, Cancellation> = effect_future! { body: move |masked| {
            let witness = Arc::clone(&witness);
            async move {
                assert!(!masked.is_requested());
                let _ = witness.fetch_add(1, Ordering::SeqCst);
            }
        }, };
        __dsl_program
    };
    let entered = Cancellation::try_new()?;
    let entered_witness = entered.try_clone().expect("test clone");
    let program = effect_resource! {
    ensuring; program: effect_future! { body: move |cancel| {
            assert!(entered_witness.request());
            async move {
                let _ = cancel.cancelled().await;
            }
        }, }, release: { let __dsl_cleanup = finalizer; move |_| __dsl_cleanup.clone() },
    };
    let mut pending = Box::pin(program.run_cancellable(Arc::clone(&token)));
    drive::until(pending.as_mut(), || entered.is_requested());
    assert!(token.request());
    assert_eq!(block_on(pending), Exit::Interrupted);
    assert_eq!(count.load(Ordering::SeqCst), 1);
    assert_eq!(block_on(program.run_cancellable(token)), Exit::Interrupted);
    assert_eq!(count.load(Ordering::SeqCst), 1);
    Ok(())
}

#[test]
/// Checks that masking cannot start protected work for a run already cancelled.
fn pre_cancelled_run_does_not_start_protected_work() -> Result<(), Box<dyn std::error::Error>> {
    let cancellation = Arc::new(Cancellation::try_new()?);
    assert!(cancellation.request());
    let calls = Arc::new(AtomicUsize::new(0));
    let witness = Arc::clone(&calls);
    let program: Effect<(), (), Cancellation> = effect_uninterruptible! { program: effect_sync! { body: move || {
        let _ = witness.fetch_add(1, Ordering::SeqCst);
    }, }, };
    assert_eq!(
        block_on(program.run_cancellable(cancellation)),
        Exit::Interrupted
    );
    assert_eq!(calls.load(Ordering::SeqCst), 0);
    Ok(())
}

#[test]
/// Checks that the parent waits for its masked body before publishing interruption.
fn masked_body_completes_before_parent_publishes_interruption()
-> Result<(), Box<dyn std::error::Error>> {
    let cancellation = Arc::new(Cancellation::try_new()?);
    let request = Arc::clone(&cancellation);
    let continued = Arc::new(AtomicUsize::new(0));
    let witness = Arc::clone(&continued);
    let program: Effect<bool, (), Cancellation> = effect_uninterruptible! { program: effect_map! { program: effect_future! { body: move |masked| {
        assert!(request.request());
        async move { masked.is_requested() }
    }, }, map: move |requested| {
        let _ = witness.fetch_add(1, Ordering::SeqCst);
        assert!(!requested);
        requested
    }, }, };
    assert_eq!(
        block_on(program.run_cancellable(cancellation)),
        Exit::Interrupted
    );
    assert_eq!(continued.load(Ordering::SeqCst), 1);
    Ok(())
}

/// Signals that the child entered, then waits for its cancellation token.
fn wait_for_cancel(entered: Cancellation) -> Effect<(), Error, Cancellation> {
    effect_future! { body: move |cancel| {
        let _ = entered.request();
        async move {
            let _ = cancel.cancelled().await;
        }
    }, }
}

#[test]
/// Checks that interruption waits for one masked cleanup even when cancellation remains requested.
fn interruption_cleanup_is_masked_awaited_and_runs_once() -> Result<(), Box<dyn std::error::Error>>
{
    let cancellation = Arc::new(Cancellation::try_new()?);
    let request = Arc::clone(&cancellation);
    let settled = Arc::new(AtomicUsize::new(0));
    let witness = Arc::clone(&settled);
    let finalizer = effect_future! { body: move |masked| {
        assert!(!masked.is_requested());
        let witness = Arc::clone(&witness);
        let mut suspended = false;
        poll_fn(move |cx| {
            if suspended {
                let _ = witness.fetch_add(1, Ordering::SeqCst);
                Poll::Ready(())
            } else {
                suspended = true;
                cx.waker().wake_by_ref();
                Poll::Pending
            }
        })
    }, };
    let entered = Cancellation::try_new()?;
    let program = effect_on_interrupt! { program: wait_for_cancel(entered.try_clone().expect("test clone")), finalizer: finalizer, };
    let (outcome, ()) = block_on(join(program.run_cancellable(cancellation), async move {
        let _ = entered.cancelled().await;
        assert!(request.request());
    }));
    assert_eq!(outcome, Exit::Interrupted);
    assert_eq!(settled.load(Ordering::SeqCst), 1);
    Ok(())
}

#[test]
/// Checks that nested cleanup retains the interrupted primary and release order without cloning failures.
fn nested_cleanup_failures_retain_interruption_and_release_order_without_clone()
-> Result<(), Box<dyn std::error::Error>> {
    let cancellation = Arc::new(Cancellation::try_new()?);
    let request = Arc::clone(&cancellation);
    let entered = Cancellation::try_new()?;
    let program = effect_on_interrupt! { program: effect_on_interrupt! { program: wait_for_cancel(entered.try_clone().expect("test clone")), finalizer: effect_try_sync! { body: { let __dsl_error = || Error("inner"); move || Err(__dsl_error()) }, on_error: ::core::convert::identity, }, }, finalizer: effect_try_sync! { body: { let __dsl_error = || Error("outer"); move || Err(__dsl_error()) }, on_error: ::core::convert::identity, }, };
    let (outcome, ()) = block_on(join(program.run_cancellable(cancellation), async move {
        let _ = entered.cancelled().await;
        assert!(request.request());
    }));
    assert_eq!(
        outcome,
        Exit::FinalizationFailed(Finalization {
            primary: PrimaryOutcome::WasInterrupted,
            first: CleanupFailure::ReleaseFailure(Error("inner")),
            rest: vec![CleanupFailure::ReleaseFailure(Error("outer"))].into(),
        })
    );
    Ok(())
}

#[test]
/// Checks that a panic during finalization appears as a release defect in the exit.
fn finalizer_panic_is_retained_as_a_release_defect() -> Result<(), Box<dyn std::error::Error>> {
    let cancellation = Arc::new(Cancellation::try_new()?);
    let request = Arc::clone(&cancellation);
    let entered = Cancellation::try_new()?;
    let program = effect_on_interrupt! { program: wait_for_cancel(entered.try_clone().expect("test clone")), finalizer: effect_sync! { body: || {
        std::panic::resume_unwind(Box::new("cleanup"))
    }, }, };
    let (outcome, ()) = block_on(join(program.run_cancellable(cancellation), async move {
        let _ = entered.cancelled().await;
        assert!(request.request());
    }));
    assert_eq!(
        outcome,
        Exit::FinalizationFailed(Finalization {
            primary: PrimaryOutcome::WasInterrupted,
            first: CleanupFailure::ReleaseDefect(Defect::from_panic(Box::new("cleanup"))),
            rest: effect::CleanupFailures::default(),
        })
    );
    Ok(())
}

#[test]
/// Checks that interruption-specific cleanup is skipped for non-interrupted exits.
fn other_outcomes_do_not_run_interruption_cleanup() {
    let calls = Arc::new(AtomicUsize::new(0));
    let witness = Arc::clone(&calls);
    let cleanup: Effect<(), Error> = effect_sync! { body: move || {
        let _ = witness.fetch_add(1, Ordering::SeqCst);
    }, };
    for program in [
        effect_sync! { body: { let __dsl_value = (); move || __dsl_value }, },
        effect_try_sync! { body: { let __dsl_error = || Error("expected"); move || Err(__dsl_error()) }, on_error: ::core::convert::identity, },
        effect_die! { defect: Defect::new("defect"), },
    ] {
        let _outcome = block_on(
            effect_on_interrupt! { program: program, finalizer: cleanup.clone(), }
                .run(Arc::new(())),
        );
    }
    assert_eq!(calls.load(Ordering::SeqCst), 0);
}
