extern crate effect as fx;

use effect::LibraryDefect;
use effect::effect;
use effect::{
    Cancellation, CleanupFailure, Defect, Effect, Exit, Finalization, PrimaryOutcome,
    PrimaryOutcomeRef, Release, ResourceBinding, ResourceValue,
};
use effect::{effect_future, effect_resource, effect_sync, effect_try_sync};
use futures_executor::block_on;
use futures_util::future::{join, poll_fn};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::task::Poll;

#[path = "support/owned_run_frames.rs"]
mod owned_run_frames;

#[path = "support/drive.rs"]
mod drive;

#[derive(Debug, PartialEq, Eq)]
enum Error {
    Body,
    Release(usize),
    Memory(effect::memory::MemoryError),
}

struct ResourceEnvironment {
    cancellation: Cancellation,
    recipes: effect::memory::FramePool<'static>,
    frames: effect::memory::RunFrames,
}
impl effect::HasCancellation for ResourceEnvironment {
    fn cancellation(&self) -> &Cancellation {
        &self.cancellation
    }
}
impl ResourceEnvironment {
    fn new() -> Result<Self, effect::memory::MemoryError> {
        use effect::memory::{Bytes, MemoryPlan, Partition, RegionId};
        let bytes = Bytes::new(1024 * 1024);
        let region = RegionId(0);
        let memory = MemoryPlan::new(
            bytes,
            &[Partition {
                id: region,
                capacity: bytes,
            }],
        )?
        .metadata(region)?
        .prepare()?;
        let layout = std::alloc::Layout::from_size_align(4096, 8)
            .map_err(|_| effect::memory::MemoryError::InvalidLayout)?;
        let frames = effect::memory::RunFrames::new(
            memory.frames(region, 64, layout)?,
            memory.frames(region, 32, layout)?,
        )?
        .with_cancellation(&memory, region, 4, 0)?;
        Ok(Self {
            cancellation: Cancellation::try_new()?,
            recipes: memory.frames(region, 32, layout)?,
            frames,
        })
    }
    fn request(&self) -> bool {
        self.cancellation.request()
    }
    fn storage(
        &self,
    ) -> Result<effect::EffectConstruction<Self, Error>, effect::memory::MemoryError> {
        effect! {construction;environment: self,select: |env| &env.recipes,on_capacity: Error::Memory,}
    }
}

struct Native {
    id: usize,
}

#[test]
/// Verify owner abandonment invalidates resource handles without claiming awaited release completed.
fn abandoned_resource_owner_invalidates_handles_without_claiming_awaited_release()
-> Result<(), effect::memory::MemoryError> {
    struct Owned(Arc<AtomicUsize>);
    impl Drop for Owned {
        fn drop(&mut self) {
            let _ = self.0.fetch_add(1, Ordering::SeqCst);
        }
    }
    let drops = Arc::new(AtomicUsize::new(0));
    let releases = Arc::new(AtomicUsize::new(0));
    let slot = Arc::new(Mutex::new(None::<ResourceValue<Owned>>));
    let owned = Arc::clone(&drops);
    let released = Arc::clone(&releases);
    let witness = Arc::clone(&slot);
    let program: Effect<(), Error, ResourceEnvironment> = effect_resource! {
    acquire: effect_sync! { body: move || Owned(Arc::clone(&owned)), }, release: move |resource, _| {
                let released = Arc::clone(&released);
                effect_resource! { release_future; body: move |_| async move {
                    drop(resource);
                    let _ = released.fetch_add(1, Ordering::SeqCst);
                }, }
            }, body: move |handle| {
            *witness
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner) = Some(handle);
            effect_future! { body: |_| std::future::pending(), }
        },
    };
    let (mut driver, observer) = program.try_owned_run_with_frames(
        Arc::new(ResourceEnvironment::new()?),
        owned_run_frames::frames(),
        Error::Memory,
    )?;
    drive::until(std::pin::Pin::new(&mut driver), || {
        slot.lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .is_some()
    });
    drop(driver);
    assert!(matches!(block_on(observer), Exit::Die(_)));
    let handle = slot
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .take();
    assert!(handle.is_some());
    if let Some(handle) = handle {
        assert_eq!(
            handle.with(|_| ()),
            Err(Defect::from(LibraryDefect::ResourceScopeEnded))
        );
    }
    assert_eq!(drops.load(Ordering::SeqCst), 1);
    assert_eq!(releases.load(Ordering::SeqCst), 0);
    Ok(())
}

/// Constructs a resource binding with separate acquisition and release counters.
fn binding(
    acquires: Arc<AtomicUsize>,
    releases: Arc<AtomicUsize>,
) -> ResourceBinding<Native, Error, ResourceEnvironment> {
    effect_resource! { binding; acquire: effect_sync! { body: move || Native {
        id: acquires.fetch_add(1, Ordering::SeqCst),
    }, }, release: move |_native, _reason| {
        let releases = Arc::clone(&releases);
        effect_resource! { release_sync; body: move || {
            let _ = releases.fetch_add(1, Ordering::SeqCst);
        }, }
    }, }
}

#[test]
/// Verify lazy per-run acquisition releases each non-`Clone` resource exactly once.
fn acquisition_is_lazy_fresh_and_releases_non_clone_values_once_per_run()
-> Result<(), effect::memory::MemoryError> {
    let construction = ResourceEnvironment::new()?;
    let storage = Arc::new(construction.storage()?);
    let acquires = Arc::new(AtomicUsize::new(0));
    let releases = Arc::new(AtomicUsize::new(0));
    let program = effect_resource! { use; binding: binding(Arc::clone(&acquires), Arc::clone(&releases)), body: move |handle| handle.access(&storage, |native| native.id), };
    assert_eq!(acquires.load(Ordering::SeqCst), 0);
    assert_eq!(
        block_on(program.run_with_frames(
            Arc::new(ResourceEnvironment::new()?),
            construction.frames.try_clone()?
        )),
        Exit::Success(0)
    );
    assert_eq!(
        block_on(program.run_with_frames(
            Arc::new(ResourceEnvironment::new()?),
            construction.frames.try_clone()?
        )),
        Exit::Success(1)
    );
    assert_eq!(acquires.load(Ordering::SeqCst), 2);
    assert_eq!(releases.load(Ordering::SeqCst), 2);
    Ok(())
}

#[test]
/// Verify escaped resource handles reject access after their owner releases the value.
fn escaped_handle_is_invalid_after_release_and_cannot_invoke_access()
-> Result<(), effect::memory::MemoryError> {
    let construction = ResourceEnvironment::new()?;
    let storage = Arc::new(construction.storage()?);
    let releases = Arc::new(AtomicUsize::new(0));
    let program = effect_resource! { use; binding: binding(Arc::new(AtomicUsize::new(0)), Arc::clone(&releases)), body: |value| effect_try_sync! { body: move || value.try_clone(), on_error: Error::Memory, }, };
    let handle = match block_on(program.run_with_frames(
        Arc::new(ResourceEnvironment::new()?),
        construction.frames.try_clone()?,
    )) {
        Exit::Success(handle) => Some(handle),
        Exit::Fail(_) | Exit::Die(_) | Exit::Interrupted | Exit::FinalizationFailed(_) => None,
    };
    assert_eq!(releases.load(Ordering::SeqCst), 1);
    assert!(handle.is_some());
    if let Some(handle) = handle {
        assert_eq!(
            handle.with(|native| native.id),
            Err(Defect::from(LibraryDefect::ResourceScopeEnded))
        );
        let invalid: Effect<usize, Error, ResourceEnvironment> = handle.access(&storage, |_| 42);
        assert_eq!(
            block_on(invalid.run_with_frames(
                Arc::new(ResourceEnvironment::new()?),
                construction.frames.try_clone()?
            )),
            Exit::Die(Defect::from(LibraryDefect::ResourceScopeEnded))
        );
    }
    Ok(())
}

#[test]
/// Verify macro resource bindings scope the remaining workflow and release in reverse order.
fn macro_resource_bindings_scope_the_remaining_workflow_and_release_in_reverse_order()
-> Result<(), effect::memory::MemoryError> {
    let construction = ResourceEnvironment::new()?;
    let storage = Arc::new(construction.storage()?);
    let released = Arc::new(Mutex::new(Vec::new()));
    let make = |id| {
        let released = Arc::clone(&released);
        {
            let __dsl_program: ResourceBinding<Native, Error, ResourceEnvironment> = effect_resource! { binding; acquire: effect_sync! { body: move || Native { id }, }, release: move |native, _| {
                let released = Arc::clone(&released);
                effect_resource! { release_sync; body: move || {
                    released
                        .lock()
                        .unwrap_or_else(std::sync::PoisonError::into_inner)
                        .push(native.id);
                }, }
            }, };
            __dsl_program
        }
    };
    let first = make(1);
    let second = make(2);
    let program: Effect<usize, Error, ResourceEnvironment> = effect! {
        let storage = Arc::clone(&storage);
        let first = first.clone();
        let second = second.clone();
        let first_handle = first?;
        let second_handle = second?;
        let first_id = first_handle.access(&storage, |native| native.id)?;
        let second_id = second_handle.access(&storage, |native| native.id)?;
        first_id + second_id
    };
    assert_eq!(
        block_on(program.run_with_frames(
            Arc::new(ResourceEnvironment::new()?),
            construction.frames.try_clone()?
        )),
        Exit::Success(3)
    );
    assert_eq!(
        *released
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner),
        vec![2, 1]
    );
    assert_eq!(
        block_on(program.run_with_frames(
            Arc::new(ResourceEnvironment::new()?),
            construction.frames.try_clone()?
        )),
        Exit::Success(3)
    );
    assert_eq!(
        *released
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner),
        vec![2, 1, 2, 1]
    );
    Ok(())
}

#[test]
/// Verify late acquisition success installs resource ownership before pending cancellation.
fn late_success_installs_ownership_before_pending_cancellation()
-> Result<(), effect::memory::MemoryError> {
    let cancellation = Arc::new(ResourceEnvironment::new()?);
    let request = Arc::clone(&cancellation);
    let entered = Cancellation::try_new()?;
    let entered_witness = entered.try_clone().expect("test clone");
    let releases = Arc::new(AtomicUsize::new(0));
    let witness = Arc::clone(&releases);
    let bodies = Arc::new(AtomicUsize::new(0));
    let body_witness = Arc::clone(&bodies);
    let resource: ResourceBinding<Native, Error, ResourceEnvironment> = effect_resource! { binding; acquire: effect_future! { body: move |cancel| {
        assert!(entered_witness.request());
        async move {
            let _ = cancel.cancelled().await;
            Native { id: 42 }
        }
    }, }, release: move |native, reason| {
        assert_eq!(native.id, 42);
        assert!(matches!(reason, PrimaryOutcomeRef::WasInterrupted));
        let witness = Arc::clone(&witness);
        effect_resource! { release_sync; body: move || {
            let _ = witness.fetch_add(1, Ordering::SeqCst);
        }, }
    }, };
    let program = effect_resource! { use; binding: resource, body: move |_| {
        let _ = body_witness.fetch_add(1, Ordering::SeqCst);
        effect_sync! { body: { let __dsl_value = (); move || __dsl_value }, }
    }, };
    let (driver, observer) = program
        .try_owned_run_cancellable_with_frames(
            cancellation,
            owned_run_frames::frames(),
            owned_run_frames::unexpected_capacity,
        )
        .expect("owned-run handles");
    let (((), outcome), ()) = block_on(join(join(driver, observer), async move {
        let _ = entered.cancelled().await;
        assert!(request.request());
    }));
    assert_eq!(outcome, Exit::Interrupted);
    assert_eq!(bodies.load(Ordering::SeqCst), 0);
    assert_eq!(releases.load(Ordering::SeqCst), 1);
    Ok(())
}

#[test]
/// Verify nested release failures preserve the primary error and reverse cleanup order.
fn nested_release_failures_preserve_primary_error_and_reverse_order()
-> Result<(), effect::memory::MemoryError> {
    let order = Arc::new(Mutex::new(Vec::new()));
    let make = |id| {
        let order = Arc::clone(&order);
        {
            let __dsl_program: ResourceBinding<Native, Error, ResourceEnvironment> = effect_resource! { binding; acquire: effect_sync! { body: move || Native { id }, }, release: move |native, reason| {
                assert!(matches!(reason, PrimaryOutcomeRef::Failed(Error::Body)));
                let order = Arc::clone(&order);
                effect_resource! { release_try_sync; body: move || {
                    order
                        .lock()
                        .unwrap_or_else(std::sync::PoisonError::into_inner)
                        .push(native.id);
                    Err(Error::Release(native.id))
                }, }
            }, };
            __dsl_program
        }
    };
    let inner = effect_resource! { use; binding: make(2), body: |_| { let __dsl_program: Effect < () , Error, ResourceEnvironment > = effect_try_sync! { body: { let __dsl_error = || Error::Body; move || Err(__dsl_error()) }, on_error: ::core::convert::identity, }; __dsl_program }, };
    let program = effect_resource! { use; binding: make(1), body: move |_| inner.clone(), };
    assert_eq!(
        block_on(program.run(Arc::new(ResourceEnvironment::new()?))),
        Exit::FinalizationFailed(Finalization {
            primary: PrimaryOutcome::Failed(Error::Body),
            first: CleanupFailure::ReleaseFailure(Error::Release(2)),
            rest: vec![CleanupFailure::ReleaseFailure(Error::Release(1))].into(),
        })
    );
    assert_eq!(
        *order
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner),
        vec![2, 1]
    );
    Ok(())
}

#[test]
/// Verify cancellation is masked during awaited release and published after settlement.
fn cancellation_during_awaited_release_is_masked_and_published_after_settlement()
-> Result<(), effect::memory::MemoryError> {
    let construction = ResourceEnvironment::new()?;
    let storage = Arc::new(construction.storage()?);
    let cancellation = Arc::new(ResourceEnvironment::new()?);
    let request = Arc::clone(&cancellation);
    let releases = Arc::new(AtomicUsize::new(0));
    let witness = Arc::clone(&releases);
    let binding: ResourceBinding<Native, Error, ResourceEnvironment> = effect_resource! { binding; acquire: effect_sync! { body: || Native { id: 42 }, }, release: move |native, reason| {
        assert!(matches!(reason, PrimaryOutcomeRef::Succeeded));
        let request = Arc::clone(&request);
        let witness = Arc::clone(&witness);
        Release::try_future(move |masked| {
            assert!(!masked.is_requested());
            assert!(request.request());
            let mut suspended = false;
            poll_fn(move |cx| {
                if suspended {
                    assert!(!masked.is_requested());
                    let _ = witness.fetch_add(1, Ordering::SeqCst);
                    Poll::Ready(Err(Error::Release(native.id)))
                } else {
                    suspended = true;
                    cx.waker().wake_by_ref();
                    Poll::Pending
                }
            })
        })
    }, };
    let program = effect_resource! { use; binding: binding, body: move |handle| handle.access(&storage, |native| native.id), };
    assert_eq!(
        block_on(
            program.run_cancellable_with_frames(cancellation, construction.frames.try_clone()?)
        ),
        Exit::FinalizationFailed(Finalization {
            primary: PrimaryOutcome::WasInterrupted,
            first: CleanupFailure::ReleaseFailure(Error::Release(42)),
            rest: effect::CleanupFailures::default(),
        })
    );
    assert_eq!(releases.load(Ordering::SeqCst), 1);
    Ok(())
}

#[test]
/// Verify body and release factory panics preserve release obligations and resulting outcomes.
fn body_and_release_factory_panics_preserve_release_obligations_and_outcomes()
-> Result<(), effect::memory::MemoryError> {
    let construction = ResourceEnvironment::new()?;
    let storage = Arc::new(construction.storage()?);
    let releases = Arc::new(AtomicUsize::new(0));
    let program: Effect<(), Error, ResourceEnvironment> = effect_resource! { use; binding: binding(Arc::new(AtomicUsize::new(0)), Arc::clone(&releases)), body: |_| std::panic::resume_unwind(Box::new("body factory")), };
    assert_eq!(
        block_on(program.run_with_frames(
            Arc::new(ResourceEnvironment::new()?),
            construction.frames.try_clone()?
        )),
        Exit::Die(Defect::from_panic(Box::new("body factory")))
    );
    assert_eq!(releases.load(Ordering::SeqCst), 1);

    let resource: ResourceBinding<Native, Error, ResourceEnvironment> = effect_resource! { binding_native; acquire: effect_sync! { body: || Native { id: 42 }, }, release: |_, _| {
        std::panic::resume_unwind(Box::new("release factory"))
    }, };
    let program = effect_resource! { use; binding: resource, body: move |handle| handle.access(&storage, |native| native.id), };
    assert_eq!(
        block_on(program.run_with_frames(
            Arc::new(ResourceEnvironment::new()?),
            construction.frames.try_clone()?
        )),
        Exit::FinalizationFailed(Finalization {
            primary: PrimaryOutcome::Succeeded,
            first: CleanupFailure::ReleaseDefect(Defect::from_panic(Box::new("release factory"))),
            rest: effect::CleanupFailures::default(),
        })
    );
    Ok(())
}

#[test]
/// Verify observer abandonment leaves resource release owned by the execution driver.
fn losing_observer_keeps_resource_release_owned_by_the_driver()
-> Result<(), effect::memory::MemoryError> {
    let cancellation = Arc::new(ResourceEnvironment::new()?);
    let releases = Arc::new(AtomicUsize::new(0));
    let witness = Arc::clone(&releases);
    let binding: ResourceBinding<Native, Error, ResourceEnvironment> = effect_resource! { binding; acquire: effect_sync! { body: || Native { id: 42 }, }, release: move |_, _| {
        let witness = Arc::clone(&witness);
        effect_resource! { release_sync; body: move || {
            let _ = witness.fetch_add(1, Ordering::SeqCst);
        }, }
    }, };
    let entered = Cancellation::try_new()?;
    let entered_witness = entered.try_clone().expect("test clone");
    let program = effect_resource! { use; binding: binding, body: move |_| {
        let entered_witness = entered_witness.try_clone().expect("test clone");
        effect_future! { body: move |cancel| {
            assert!(entered_witness.request());
            async move {
                let _ = cancel.cancelled().await;
            }
        }, }
    }, };
    let (mut driver, observer) = program
        .try_owned_run_cancellable_with_frames(
            Arc::clone(&cancellation),
            owned_run_frames::frames(),
            owned_run_frames::unexpected_capacity,
        )
        .expect("owned-run handles");
    drive::until(std::pin::Pin::new(&mut driver), || entered.is_requested());
    drop(observer);
    assert!(cancellation.request());
    block_on(driver);
    assert_eq!(releases.load(Ordering::SeqCst), 1);
    Ok(())
}
