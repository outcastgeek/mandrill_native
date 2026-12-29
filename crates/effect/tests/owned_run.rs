extern crate effect as fx;

use effect::LibraryDefect;
use effect::{Cancellation, Defect, Effect, Exit};
use effect::{effect_future, effect_on_interrupt, effect_sync};
use futures_executor::block_on;
use futures_util::future::join;
use std::cell::Cell;
use std::future::Future;
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};
#[path = "support/owned_run_frames.rs"]
mod owned_run_frames;

#[path = "support/suspended.rs"]
mod drive;

/// Requires the observed future to implement `Send` at compile time.
const fn send_future<F: Future + Send>(_: &F) {}

#[test]
/// Verify owned-run observation accepts payloads requiring neither `Clone` nor `Sync`.
fn observation_does_not_require_clone_or_sync_payloads() -> Result<(), Box<dyn std::error::Error>> {
    let program: Effect<Cell<usize>, Cell<usize>> = effect_sync! { body: || Cell::new(42), };
    let (driver, observer) = program
        .try_owned_run_with_frames(
            Arc::new(()),
            owned_run_frames::frames()?,
            owned_run_frames::unexpected_capacity,
        )?;
    send_future(&driver);
    send_future(&observer);
    let ((), outcome) = block_on(join(driver, observer));
    assert!(matches!(outcome, Exit::Success(value) if value.get() == 42));
    Ok(())
}

#[test]
/// Verify completion remains observable when it precedes observer registration.
fn completion_before_observer_registration_is_retained() -> Result<(), Box<dyn std::error::Error>> {
    let program: Effect<usize, ()> =
        effect_sync! { body: { let __dsl_value = 42; move || __dsl_value }, };
    let (driver, observer) = program
        .try_owned_run_with_frames(
            Arc::new(()),
            owned_run_frames::frames()?,
            owned_run_frames::unexpected_capacity,
        )?;
    block_on(driver);
    assert_eq!(block_on(observer), Exit::Success(42));
    Ok(())
}

#[test]
/// Verify abandoning an observer leaves execution and cleanup owned by the driver.
fn losing_observer_does_not_drop_execution_or_its_cleanup() -> Result<(), Box<dyn std::error::Error>>
{
    let cancellation = Arc::new(Cancellation::try_new()?);
    let settled = Arc::new(AtomicUsize::new(0));
    let witness = Arc::clone(&settled);
    let program: Effect<(), (), Cancellation> = effect_on_interrupt! { program: effect_future! { body: |token| async move {
        let _ = token.cancelled().await;
    }, }, finalizer: effect_sync! { body: move || {
        let _ = witness.fetch_add(1, Ordering::SeqCst);
    }, }, };
    let (mut driver, observer) = program
        .try_owned_run_cancellable_with_frames(
            Arc::clone(&cancellation),
            owned_run_frames::frames()?,
            owned_run_frames::unexpected_capacity,
        )?;
    drive::suspended(std::pin::Pin::new(&mut driver));
    drop(observer);
    assert!(cancellation.request());
    block_on(driver);
    assert_eq!(settled.load(Ordering::SeqCst), 1);
    Ok(())
}

#[test]
/// Verify execution-owner loss produces a failure outcome.
fn losing_owner_is_reported_as_failure_instead_of_success() -> Result<(), Box<dyn std::error::Error>> {
    let program: Effect<(), ()> = effect_future! { body: |_| std::future::pending(), };
    let (driver, observer) = program
        .try_owned_run_with_frames(
            Arc::new(()),
            owned_run_frames::frames()?,
            owned_run_frames::unexpected_capacity,
        )?;
    drop(driver);
    assert_eq!(
        block_on(observer),
        Exit::Die(Defect::from(LibraryDefect::RunDriverDropped))
    );
    Ok(())
}
