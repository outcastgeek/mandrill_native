use fx::{
    Cancellation, Defect, DefectKind, Effect, Exit, HasCancellation, LibraryDefect, ResourceValue,
    effect, effect_die, effect_future, effect_resource, effect_scope, effect_scope_acquire,
    effect_sync, effect_try_sync, service,
};
use std::future::{Future, poll_fn};
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::task::Poll;

use super::tasks::scope_memory::ScopeMemory;

/// Portable workflow environment with an explicit offset and cancellation capability.
pub struct Environment {
    /// Value added to the native result by the shared workflow.
    pub offset: usize,
    /// Cancellation token selected independently for this fixture environment.
    pub cancellation: Cancellation,
}
impl Environment {
    /// Create the zero-offset environment with a fresh cancellation token.
    pub fn try_default() -> Result<Self, fx::memory::MemoryError> {
        Ok(Self { offset: 0, cancellation: Cancellation::try_new()? })
    }
}


impl HasCancellation for Environment {
    fn cancellation(&self) -> &Cancellation {
        &self.cancellation
    }
}

/// Construct the shared environment-access and native-suspension workflow.
pub fn workflow() -> Effect<String, String, Environment> {
    effect! {
        let offset = service! { env: |env: &Environment| env.offset, }?;
        let value = effect_future! { body: |_| {
            let mut suspended = false;
            poll_fn(move |cx| {
                if suspended { Poll::Ready(7) }
                else { suspended = true; cx.waker().wake_by_ref(); Poll::Pending }
            })
        }, }?;
        format!("result-{}", value + offset)
    }
}

/// Verify portable outcome and resource scenarios using the supplied process backing.
pub async fn portable_cases(backing: &'static fx::memory::RegionAllocator<'static>) -> Result<(), fx::memory::MemoryError> {
    let memory = ScopeMemory::<String>::prepare_in(8, 4, true, backing).unwrap();
    let storage = memory.construction(|error| format!("portable scope storage: {error:?}")).unwrap();
    let program = workflow();
    let env = Arc::new(Environment {
        offset: 3,
        ..Environment::try_default()?
    });
    assert_eq!(
        program.run(Arc::clone(&env)).await,
        Exit::Success(String::from("result-10"))
    );
    assert_eq!(
        program.run(Arc::clone(&env)).await,
        Exit::Success(String::from("result-10"))
    );
    assert!(env.cancellation.request());
    assert_eq!(program.run_cancellable(env).await, Exit::Interrupted);
    let failure: Effect<String, String> = effect_try_sync! { body: { let error = String::from("expected"); move || Err(error.clone()) }, on_error: ::core::convert::identity, };
    assert_eq!(
        failure.run(Arc::new(())).await,
        Exit::Fail(String::from("expected"))
    );
    let defect: Effect<String, String> = effect_die! { defect: Defect::new("unexpected"), };
    assert_eq!(
        defect.run(Arc::new(())).await,
        Exit::Die(Defect::new("unexpected"))
    );
    let releases = Arc::new(AtomicUsize::new(0));
    let witness = Arc::clone(&releases);
    let access_storage = storage.try_clone().unwrap();
    let resource_program: Effect<usize, String, Environment> = effect! {
        let witness = Arc::clone(&witness);
        let access_storage = access_storage.try_clone().unwrap();
        let resource = effect_resource! { binding; acquire: effect_sync! { body: || String::from("owned"), }, release: move |value, _reason| {
            let witness = Arc::clone(&witness);
            effect_resource! { release_future; body: move |masked| async move {
                assert!(!masked.is_requested());
                drop(value);
                let _ = witness.fetch_add(1, Ordering::SeqCst);
            }, }
        }, }?;
        let length = resource.access(&access_storage, String::len)?;
        length
    };
    let env = Arc::new(Environment {
        offset: 3,
        ..Environment::try_default()?
    });
    let (driver, observer) = resource_program.try_owned_run_cancellable_with_frames(
        env,
        memory.frames.try_clone()?,
        |error| {
            std::panic::resume_unwind(Box::new(format!(
                "scope fixture exhausted owned-run storage: {error:?}"
            )))
        },
    )?;
    driver.await;
    assert_eq!(observer.await, Exit::Success(5));
    assert_eq!(releases.load(Ordering::SeqCst), 1);

    let count = Arc::new(AtomicUsize::new(0));
    let witness = Arc::clone(&count);
    let access_storage = storage.try_clone().unwrap();
    let scoped: Effect<usize, String, Environment> = effect_scope! {
        storage: &storage, execution: &memory.execution, body: move |scope| {
        let witness = Arc::clone(&witness);
        let access_storage = access_storage.try_clone().unwrap();
        let acquired = effect_scope_acquire! { scope: scope, acquire: effect_sync! { body: || String::from("portable"), }, release: move |value| {
            let witness = Arc::clone(&witness);
            effect_resource! { release_future; body: move |masked| async move {
                assert!(!masked.is_requested());
                drop(value);
                let _ = witness.fetch_add(1, Ordering::SeqCst);
            }, }
        }, };
        effect! {
            let acquired = acquired.clone();
            let access_storage = access_storage.try_clone().unwrap();
            let handle = acquired?;
            let size = handle.access(&access_storage, String::len)?;
            if size > 0 { effect_sync! { body: move || size, }? } else { 0 }
        }
    }, };
    let env = Arc::new(Environment::try_default()?);
    for _ in 0..2 {
        assert_eq!(
            scoped.run_cancellable_with_frames(Arc::clone(&env), memory.frames.try_clone().unwrap()).await,
            Exit::Success(8)
        );
    }
    assert_eq!(count.load(Ordering::SeqCst), 2);

    // Every host exposes the same typed failure for an escaped scoped handle;
    // diagnostic text is not a matching contract or a substitute identity.
    let unit_storage = memory.construction(|error| format!("portable scope storage: {error:?}")).unwrap();
    let escaped: Effect<ResourceValue<String>, String> = effect_scope! {
        storage: &unit_storage, execution: &memory.execution, body: |scope| {
        effect_scope_acquire! { scope: scope, acquire: effect_sync! { body: String::new, }, release: |value| {
            effect_resource! { release_sync; body: move || drop(value), }
        }, }
    }, };
    let actual = escaped.run_with_frames(Arc::new(()), memory.frames.try_clone().unwrap()).await;
    assert!(matches!(actual, Exit::Success(_)));
    if let Exit::Success(handle) = actual {
        let failure = handle.with(String::len);
        assert_eq!(
            failure,
            Err(Defect::from(LibraryDefect::ResourceScopeEnded))
        );
        if let Err(defect) = failure {
            assert_eq!(
                defect.kind(),
                DefectKind::Library(LibraryDefect::ResourceScopeEnded)
            );
            assert_ne!(defect, Defect::new(defect.message()));
        }
    }
    Ok(())
}

/// Require at compile time that the supplied workflow future is transferable between threads.
pub fn assert_send_future(_: impl Future + Send) {}
