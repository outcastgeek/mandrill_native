use effect::{Cancellation, Defect, Effect, Exit, HasCancellation, effect};
use effect::{effect_future, effect_provide_some, effect_sync, service};
use futures_executor::block_on;
use futures_util::future::join;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};

struct Environment {
    value: usize,
    cancellation: Cancellation,
    accesses: Arc<AtomicUsize>,
}

impl HasCancellation for Environment {
    fn cancellation(&self) -> &Cancellation {
        let _ = self.accesses.fetch_add(1, Ordering::SeqCst);
        &self.cancellation
    }
}

/// Prepares an environment containing the supplied value and a fresh service-access counter.
fn environment(value: usize) -> Result<Arc<Environment>, effect::memory::MemoryError> {
    Ok(Arc::new(Environment {
        value,
        cancellation: Cancellation::try_new()?,
        accesses: Arc::new(AtomicUsize::new(0)),
    }))
}

#[test]
/// Verify each run resolves its cancellation capability lazily and exactly once.
fn cancellation_capability_is_read_lazily_once_per_run() -> Result<(), Box<dyn std::error::Error>> {
    let env = environment(7)?;
    let calls = Arc::new(AtomicUsize::new(0));
    let witness = Arc::clone(&calls);
    let program: Effect<usize, (), Environment> = effect_sync! { body: move || {
        let _ = witness.fetch_add(1, Ordering::SeqCst);
        42
    }, };
    let pending = program.run_cancellable(Arc::clone(&env));
    assert_eq!(env.accesses.load(Ordering::SeqCst), 0);
    assert_eq!(calls.load(Ordering::SeqCst), 0);
    assert!(env.cancellation.request());
    assert_eq!(block_on(pending), Exit::Interrupted);
    assert_eq!(env.accesses.load(Ordering::SeqCst), 1);
    assert_eq!(calls.load(Ordering::SeqCst), 0);
    Ok(())
}

#[test]
/// Verify concurrent executions share the recipe while retaining independent cancellation state.
fn concurrent_runs_share_recipe_without_sharing_cancellation()
-> Result<(), Box<dyn std::error::Error>> {
    let entered = Cancellation::try_new()?;
    let entered_witness = entered.try_clone().expect("test clone");
    let program: Effect<usize, (), Environment> = effect! {
        let entered_witness = entered_witness.try_clone().expect("test clone");
        let value = service! { env: |env: &Environment| env.value, }?;
        effect_future! { body: move |cancel| {
            let entered_witness = entered_witness.try_clone().expect("test clone");
            async move {
                if value == 1 {
                    let _ = entered_witness.request();
                    let _ = cancel.cancelled().await;
                }
                value
            }
        }, }?
    };
    let first = environment(1)?;
    let second = environment(2)?;
    let request = first.cancellation.try_clone().expect("test clone");
    let ((cancelled, successful), ()) = block_on(join(
        join(
            program.run_cancellable(Arc::clone(&first)),
            program.run_cancellable(Arc::clone(&second)),
        ),
        async move {
            let _ = entered.cancelled().await;
            assert!(request.request());
        },
    ));
    assert_eq!(cancelled, Exit::Interrupted);
    assert_eq!(successful, Exit::Success(2));
    assert!(!second.cancellation.is_requested());
    assert_eq!(first.accesses.load(Ordering::SeqCst), 1);
    assert_eq!(second.accesses.load(Ordering::SeqCst), 1);
    Ok(())
}

#[test]
/// Verify environment projection preserves the active run cancellation token.
fn projection_preserves_the_current_run_token_instead_of_restarting_it()
-> Result<(), Box<dyn std::error::Error>> {
    let root = environment(7)?;
    let other = Cancellation::try_new()?;
    assert!(other.request());
    let projected_accesses = Arc::new(AtomicUsize::new(0));
    let accesses = Arc::clone(&projected_accesses);
    let initially_cancelled = Arc::new(AtomicBool::new(true));
    let witnessed = Arc::clone(&initially_cancelled);
    let settled = Arc::new(AtomicBool::new(false));
    let finished = Arc::clone(&settled);
    let entered = Cancellation::try_new()?;
    let entered_witness = entered.try_clone().expect("test clone");
    let program: Effect<usize, (), Environment> = effect! {
        let entered_witness = entered_witness.try_clone().expect("test clone");
        let witnessed = Arc::clone(&witnessed);
        let finished = Arc::clone(&finished);
        let value = service! { env: |env: &Environment| env.value, }?;
        effect_future! { body: move |cancel| {
            let witnessed = Arc::clone(&witnessed);
            let finished = Arc::clone(&finished);
            let entered_witness = entered_witness.try_clone().expect("test clone");
            async move {
                witnessed.store(cancel.is_requested(), Ordering::SeqCst);
                let _ = entered_witness.request();
                let _ = cancel.cancelled().await;
                finished.store(true, Ordering::SeqCst);
                value
            }
        }, }?
    };
    let projected = effect_provide_some! { program: program, project: move |env: &Environment| Environment {
        value: env.value + 1,
        cancellation: other.try_clone().expect("test clone"),
        accesses: Arc::clone(&accesses),
    }, };
    let request = root.cancellation.try_clone().expect("test clone");
    let (outcome, ()) = block_on(join(
        projected.run_cancellable(Arc::clone(&root)),
        async move {
            let _ = entered.cancelled().await;
            assert!(request.request());
        },
    ));
    assert_eq!(outcome, Exit::Interrupted);
    assert!(!initially_cancelled.load(Ordering::SeqCst));
    assert!(settled.load(Ordering::SeqCst));
    assert_eq!(root.accesses.load(Ordering::SeqCst), 1);
    assert_eq!(projected_accesses.load(Ordering::SeqCst), 0);
    Ok(())
}

#[test]
/// Verify an uncancellable native boundary executes without accessing cancellation capability.
fn uncancellable_boundary_requires_no_capability_and_does_not_probe_one()
-> Result<(), Box<dyn std::error::Error>> {
    struct Config {
        value: usize,
    }
    let plain: Effect<usize, (), Config> = service! { env: |config: &Config| config.value, };
    assert_eq!(
        block_on(plain.run(Arc::new(Config { value: 42 }))),
        Exit::Success(42)
    );

    let env = environment(7)?;
    assert!(env.cancellation.request());
    let program: Effect<usize, (), Environment> = service! { env: |env: &Environment| env.value, };
    assert_eq!(block_on(program.run(Arc::clone(&env))), Exit::Success(7));
    assert_eq!(env.accesses.load(Ordering::SeqCst), 0);
    Ok(())
}

#[test]
/// Verify capability accessor panics are returned as effect defects.
fn accessor_panics_are_reported_as_defects() {
    struct Broken;
    impl HasCancellation for Broken {
        fn cancellation(&self) -> &Cancellation {
            std::panic::resume_unwind(Box::new("broken accessor"))
        }
    }
    let program: Effect<usize, (), Broken> =
        effect_sync! { body: { let __dsl_value = 42; move || __dsl_value }, };
    assert_eq!(
        block_on(program.run_cancellable(Arc::new(Broken))),
        Exit::Die(Defect::from_panic(Box::new("broken accessor")))
    );
}
