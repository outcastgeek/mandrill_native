use effect::{Cancellation, Defect, Effect, Exit};
use effect::{
    effect, effect_die, effect_future, effect_map_error, effect_provide_some, effect_recover,
    effect_sandbox, effect_sync, effect_try_future, effect_try_sync,
};
use futures_executor::block_on;
use futures_util::future::{join_all, poll_fn};
use std::pin::pin;
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::task::Poll;

#[test]
/// Verify each run constructs a fresh native future and executes it inline.
fn fresh_futures_per_run_and_inline_execution() {
    let calls = Arc::new(AtomicUsize::new(0));
    let witness = Arc::clone(&calls);
    let program: Effect<usize, ()> = effect_future! { body: move |_| {
        let value = witness.fetch_add(1, Ordering::SeqCst);
        async move { value }
    }, };
    let pending = program.run(Arc::new(()));
    assert_eq!(calls.load(Ordering::SeqCst), 0);
    assert_eq!(block_on(pending), Exit::Success(0));
    assert_eq!(block_on(program.run(Arc::new(()))), Exit::Success(1));
    let thread = std::thread::current().id();
    let inline: Effect<std::thread::ThreadId, ()> =
        effect_sync! { body: || std::thread::current().id(), };
    assert_eq!(block_on(inline.run(Arc::new(()))), Exit::Success(thread));
}

#[test]
/// Verify cancellation reaches all registered waiters and is retained for late waiters.
fn every_registered_waiter_and_late_waiter_observes_cancellation()
-> Result<(), Box<dyn std::error::Error>> {
    let token = Cancellation::try_new()?;
    let witnesses = (0..32)
        .map(|_| token.try_clone().expect("test clone"))
        .collect::<Vec<_>>();
    let waiters = witnesses.iter().map(Cancellation::cancelled);
    let requester = token.try_clone().expect("test clone");
    let (results, ()) = block_on(futures_util::future::join(join_all(waiters), async move {
        assert!(requester.request());
    }));
    assert_eq!(results.len(), 32);
    assert!(!token.request());
    block_on(token.cancelled())?;
    Ok(())
}

#[test]
/// Verify racing cancellation requests and listener registration cannot lose notification.
fn concurrent_request_and_registration_cannot_lose_a_wakeup()
-> Result<(), Box<dyn std::error::Error>> {
    use std::future::Future;
    use std::sync::Barrier;
    use std::task::{Context, Wake, Waker};

    struct Witness(AtomicUsize);
    impl Wake for Witness {
        fn wake(self: Arc<Self>) {
            self.wake_by_ref();
        }
        fn wake_by_ref(self: &Arc<Self>) {
            let _ = self.0.fetch_add(1, Ordering::SeqCst);
        }
    }

    for _ in 0..256 {
        let token = Cancellation::try_new()?;
        let requester = token.try_clone().expect("test clone");
        let start = Arc::new(Barrier::new(2));
        let other = Arc::clone(&start);
        let worker = std::thread::spawn(move || {
            other.wait();
            assert!(requester.request());
        });
        let witness = Arc::new(Witness(AtomicUsize::new(0)));
        let waker = Waker::from(Arc::clone(&witness));
        let mut context = Context::from_waker(&waker);
        let mut wait = pin!(token.cancelled());
        start.wait();
        let first = wait.as_mut().poll(&mut context);
        assert!(worker.join().is_ok());
        if first.is_pending() {
            assert!(witness.0.load(Ordering::SeqCst) > 0);
            assert!(wait.as_mut().poll(&mut context).is_ready());
        }
    }
    Ok(())
}

#[test]
/// Verify cooperative async cancellation publishes interruption after native work settles.
fn cooperative_async_cancellation_waits_for_settlement() -> Result<(), Box<dyn std::error::Error>> {
    let token = Cancellation::try_new()?;
    let requested = token.try_clone().expect("test clone");
    let settled = Arc::new(AtomicUsize::new(0));
    let witness = Arc::clone(&settled);
    let entered = Cancellation::try_new()?;
    let entered_witness = entered.try_clone().expect("test clone");
    let program: Effect<(), ()> = effect_future! { body: move |token| {
        let _ = entered_witness.request();
        let witness = Arc::clone(&witness);
        async move {
            let _ = token.cancelled().await;
            let _ = witness.fetch_add(1, Ordering::SeqCst);
        }
    }, };
    let (outcome, ()) = block_on(futures_util::future::join(
        effect_provide_some! { program: program, project: |_: &Cancellation| (), }
            .run_cancellable(Arc::new(token)),
        async move {
            let _ = entered.cancelled().await;
            assert!(requested.request());
        },
    ));
    assert_eq!(outcome, Exit::Interrupted);
    assert_eq!(settled.load(Ordering::SeqCst), 1);
    Ok(())
}

#[test]
/// Verify panics at each native callback boundary become effect defects.
fn unwinding_panics_are_defects_at_each_user_boundary() -> Result<(), Box<dyn std::error::Error>> {
    let factory: Effect<(), ()> = effect_future! { body: |_| -> futures_util::future::Ready<()> {
        std::panic::resume_unwind(Box::new("factory"))
    }, };
    assert_eq!(
        block_on(factory.run(Arc::new(()))),
        Exit::Die(Defect::from_panic(Box::new("factory")))
    );
    let polling: Effect<(), ()> = effect_future! { body: |_| {
        poll_fn(|_| -> Poll<()> { std::panic::resume_unwind(Box::new("poll")) })
    }, };
    assert_eq!(
        block_on(polling.run(Arc::new(()))),
        Exit::Die(Defect::from_panic(Box::new("poll")))
    );
    let mapping: Effect<(), ()> = effect! {
    bind;
    program: effect_sync! { body: { let __dsl_value = (); move || __dsl_value }, },
    body: |()| std::panic::resume_unwind(Box::new("next")),
    };
    assert_eq!(
        block_on(mapping.run(Arc::new(()))),
        Exit::Die(Defect::from_panic(Box::new("next")))
    );
    let token = Cancellation::try_new()?;
    let requester = token.try_clone().expect("test clone");
    let panicking: Effect<(), ()> = effect_sync! { body: move || {
        let _ = requester.request();
        std::panic::resume_unwind(Box::new("cancel and panic"))
    }, };
    assert_eq!(
        block_on(
            effect_provide_some! { program: panicking, project: |_: &Cancellation| (), }
                .run_cancellable(Arc::new(token))
        ),
        Exit::Die(Defect::from_panic(Box::new("cancel and panic")))
    );
    Ok(())
}

#[test]
/// Verify native result mapping and recovery mapper panics preserve defect outcomes.
fn mapped_native_result_and_recovery_mapper_defects() {
    let program: Effect<usize, String> = effect_try_future! { body: |_| async { Err::<usize, _>(7) }, on_error: |value| format!("error-{value}"), };
    assert_eq!(
        block_on(program.run(Arc::new(()))),
        Exit::Fail(String::from("error-7"))
    );
    let sync: Effect<usize, String> = effect_try_sync! { body: || Err::<usize, _>(8), on_error: |value| format!("error-{value}"), };
    assert_eq!(
        block_on(sync.run(Arc::new(()))),
        Exit::Fail(String::from("error-8"))
    );
    let recover: Effect<(), ()> = effect_recover! { program: effect_try_sync! { body: move || Err(()), on_error: ::core::convert::identity, }, recover: |_| std::panic::resume_unwind(Box::new("recover")), };
    assert_eq!(
        block_on(recover.run(Arc::new(()))),
        Exit::Die(Defect::from_panic(Box::new("recover")))
    );
    let mapped: Effect<(), ()> = effect_map_error! { program: { let __dsl_program: Effect < () , () > = effect_try_sync! { body: move || Err(()), on_error: ::core::convert::identity, }; __dsl_program }, map: |_| std::panic::resume_unwind(Box::new("map error")), };
    assert_eq!(
        block_on(mapped.run(Arc::new(()))),
        Exit::Die(Defect::from_panic(Box::new("map error")))
    );
    let sandbox: Effect<(), ()> = effect_sandbox! { program: effect_die! { defect: Defect::new("original"), }, defect: |_| std::panic::resume_unwind(Box::new("sandbox")), };
    assert_eq!(
        block_on(sandbox.run(Arc::new(()))),
        Exit::Die(Defect::from_panic(Box::new("sandbox")))
    );
}
