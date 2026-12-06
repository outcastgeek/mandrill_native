//! The first provider poll must replay a request made before wake registration.
use super::*;
use std::sync::Arc;
use std::sync::atomic::AtomicUsize;
use std::sync::mpsc::{SyncSender, sync_channel};
use std::time::Duration;

#[path = "../../tests/fixtures/shared/prepared_provider.rs"]
/// Shared provider test storage and diagnostic fixture.
mod fixture;

/// Test future that requests cancellation before installing its first worker wake registration.
struct EarlyCancellation {
    /// Cooperative cancellation capability passed to the admitted job.
    cancellation: PreparedCancellation,
    /// Shared poll count used to verify wake replay and cancellation handoff.
    polls: Arc<AtomicUsize>,
    /// First captured failure or first-poll state retained by this test/notification driver.
    first: SyncSender<()>,
    /// Shared completion flag used to observe progress after wake handoff.
    completed: SyncSender<()>,
}
impl Future for EarlyCancellation {
    /// Terminal `bool` value produced when this future becomes ready.
    type Output = bool;
    /// Polls the retained future or close observation without replacing its physical reservation.
    fn poll(self: Pin<&mut Self>, _: &mut Context<'_>) -> Poll<Self::Output> {
        if self.polls.fetch_add(1, Ordering::SeqCst) == 0 {
            if self.first.send(()).is_err() {
                return Poll::Ready(false);
            }
            return Poll::Pending;
        }
        if self.completed.send(()).is_err() {
            return Poll::Ready(false);
        }
        Poll::Ready(self.cancellation.is_requested())
    }
}

#[test]
/// Verifies cancel before first worker registration replays wake after pending.
fn cancel_before_first_worker_registration_replays_wake_after_pending()
-> Result<(), Box<dyn std::error::Error>> {
    let memory = fixture::memory()?;
    let diagnostics = fixture::Diagnostics::prepare(&memory)?;
    let mut provider = PreparedProvider::<EarlyCancellation, bool, fixture::ScalarWork>::prepare(
        &memory,
        fixture::REGION,
        1,
        fixture::NATIVE,
    )
    .map_err(|error| format!("provider startup: {error:?}"))?;
    let submitter = provider.submitter()?;
    let _memory = memory.seal();
    let submission = submitter
        .reserve()
        .map_err(|error| format!("provider reservation: {error:?}"))?;
    // Retain a real admitted signal for cleanup if the regression fails; it
    // must not supply the wake used to satisfy the positive assertion.
    let recovery = submission.poll_wake.try_clone()?.into_waker();
    let (first, first_receive) = sync_channel(1);
    let (completed, completion_receive) = sync_channel(1);
    let polls = Arc::new(AtomicUsize::new(0));
    let factories = AtomicUsize::new(0);
    let observed_polls = Arc::clone(&polls);
    let mut receipt = submission
        .submit(
            || diagnostics.budget(fixture::ScalarWork),
            |_, cancellation| {
                factories.fetch_add(1, Ordering::SeqCst);
                assert!(lock(&cancellation.record.worker).is_none());
                cancellation.request();
                EarlyCancellation {
                    cancellation,
                    polls: observed_polls,
                    first,
                    completed,
                }
            },
        )
        .map_err(|error| format!("provider submission: {error:?}"))?;
    first_receive.recv_timeout(Duration::from_secs(5))?;
    let automatically_woken = completion_receive
        .recv_timeout(Duration::from_secs(5))
        .is_ok();
    if !automatically_woken {
        recovery.wake_by_ref();
        completion_receive.recv_timeout(Duration::from_secs(5))?;
    }
    futures_executor::block_on(std::future::poll_fn(|cx| {
        receipt.poll_execution_settled(cx)
    }));
    provider.join();
    assert!(
        automatically_woken,
        "early cancellation must schedule the second poll without a test wake"
    );
    assert_eq!(factories.load(Ordering::SeqCst), 1);
    assert_eq!(polls.load(Ordering::SeqCst), 2);
    assert!(matches!(
        receipt.result().and_then(|result| result
            .settlement()
            .map(|settlement| matches!(settlement, ProviderSettlement::Returned(true)))),
        Some(true)
    ));
    assert!(provider.worker_panics().payloads().is_empty());
    assert_eq!(diagnostics.deliveries(), 0);
    drop((recovery, receipt));
    assert_eq!(submitter.active(), 0);
    drop(submitter);
    Ok(())
}
