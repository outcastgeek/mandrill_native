extern crate effect as fx;
use effect::LibraryDefect;
use effect::{
    Cancellation, CleanupFailure, Defect, Effect, Exit, Finalization, PrimaryOutcome, Release,
    ResourceValue, Scope, ScopeCloseStatus, effect,
};
use effect::{
    effect_finalizer, effect_future, effect_map, effect_provided, effect_resource, effect_scope,
    effect_scope_acquire, effect_sync, effect_try_future, effect_try_sync, service,
};
use futures_executor::block_on;
use futures_util::future::join;
use std::future::Future;
use std::pin::Pin;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Barrier, Mutex, mpsc};
use std::task::{Context, Wake, Waker};

#[path = "support/suspended.rs"]
mod drive;

// Intentionally neither Clone nor Sync: shared close cannot copy these errors.
#[derive(Debug, PartialEq, Eq)]
enum Error {
    Capacity(effect::memory::MemoryError),
    Body(std::cell::Cell<usize>),
    Release(std::cell::Cell<usize>),
}

#[path = "support/scope_memory.rs"]
mod scope_memory;
#[path = "support/scope_owned.rs"]
mod scope_owned;
/// Prepares the bounded scope memory used by the fixture.
fn memory() -> Result<scope_memory::ScopeMemory<Error>, effect::memory::MemoryError> {
    scope_memory::ScopeMemory::prepare(32, 4)
}

#[test]
/// Verify mapped RPC child admission refuses before acquisition and admitted resources release once in reverse order.
fn mapped_rpc_child_refuses_before_acquisition_then_releases_lifo_once()
-> Result<(), Box<dyn std::error::Error>> {
    use effect::rpc::{RpcServiceMiddleware, RpcServiceMiddlewareError as Mapped};
    let child_memory = scope_memory::ScopeMemory::<Error>::prepare(4, 1)?;
    let child_storage = child_memory.construction(Error::Capacity)?;
    let parent_memory = scope_memory::ScopeMemory::<Mapped<Error, Error>>::prepare(4, 1)?;
    let parent_storage = parent_memory.construction(|error| Mapped::Acquire(Error::Capacity(error)))?;
    let entered = Arc::new(AtomicUsize::new(0));
    let releases = Arc::new(Mutex::new(Vec::new()));
    let entries = entered.clone();
    let release_log = releases.clone();
    let middleware: RpcServiceMiddleware<ResourceValue<i64>, Error, ()> = effect::rpc_middleware! { acquire {
        let log_handle = release_log.clone();
        let entries = entries.clone();
        entries.fetch_add(1, Ordering::SeqCst);
        let first_log = log_handle.clone();
        let _first = effect_resource! { binding; acquire: effect_sync! { body: || 1_i64, },
            release: move |_, _| {
                let target_log = first_log.clone();
                effect_try_sync! { body: move || { target_log.lock().unwrap_or_else(std::sync::PoisonError::into_inner).push(1); Err(Error::Release(std::cell::Cell::new(1))) }, on_error: std::convert::identity, }
            },
        }?;
        effect_resource! { binding; acquire: effect_sync! { body: || 42_i64, },
            release: move |_, _| {
                let target_log = log_handle.clone();
                effect_try_sync! { body: move || { target_log.lock().unwrap_or_else(std::sync::PoisonError::into_inner).push(2); Err(Error::Release(std::cell::Cell::new(2))) }, on_error: std::convert::identity, }
            },
        }?
    }};
    let program = middleware.apply(
        &effect::rpc::RpcServiceMiddlewareExecution {
            storage: &parent_storage,
            execution: &parent_memory.execution,
            acquisition_storage: &child_storage,
            acquisition_execution: &child_memory.execution,
        },
        |service, (): &()| { assert_eq!(service.with(|value| *value), Ok(42)); },
        |(): ()| effect_try_sync! { body: || Err::<(), _>(Error::Body(std::cell::Cell::new(7))), on_error: std::convert::identity, },
        (),
    );
    assert_eq!(entered.load(Ordering::SeqCst), 0);
    let held = child_memory.scopes.checkout()?;
    let refused =
        block_on(program.run_with_frames(Arc::new(()), parent_memory.frames.try_clone()?));
    assert!(
        matches!(
            refused,
            Exit::Fail(Mapped::Acquire(Error::Capacity(
                effect::memory::MemoryError::NoSlot
            )))
        ),
        "child refusal: {refused:?}"
    );
    assert_eq!(entered.load(Ordering::SeqCst), 0);
    assert!(
        releases
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .is_empty()
    );
    assert_eq!(parent_memory.scopes.active(), 0);
    drop(held);
    let actual =
        block_on(program.run_with_frames(Arc::new(()), parent_memory.frames.try_clone()?));
    let Exit::FinalizationFailed(details) = actual else {
        return Err(format!("mapped middleware did not preserve both error channels: {actual:?}").into());
    };
    assert!(
        matches!(details.primary, PrimaryOutcome::Failed(Mapped::Handler(Error::Body(ref value))) if value.get() == 7)
    );
    assert!(
        matches!(details.first, CleanupFailure::ReleaseFailure(Mapped::Acquire(Error::Release(ref value))) if value.get() == 2)
    );
    assert!(
        matches!(details.rest.iter().next(), Some(CleanupFailure::ReleaseFailure(Mapped::Acquire(Error::Release(value)))) if value.get() == 1)
    );
    assert_eq!(details.rest.len(), 1);
    assert_eq!(entered.load(Ordering::SeqCst), 1);
    assert_eq!(
        releases
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .as_slice(),
        &[2, 1]
    );
    assert_eq!(parent_memory.scopes.active(), 0);
    assert_eq!(child_memory.scopes.active(), 0);
    Ok(())
}

#[test]
/// Verify mapped entity child refusal precedes acquisition and admitted execution preserves cleanup.
fn mapped_entity_child_refuses_before_acquisition_then_preserves_cleanup()
-> Result<(), Box<dyn std::error::Error>> {
    use effect::cluster::*;
    #[derive(Debug)]
    enum Mapped {
        Capacity(effect::memory::MemoryError),
        Source(Error),
    }
    struct Domain;
    impl effect::KeyDomain for Domain {
        const TAG: &'static str = "mapped-scope-lifecycle";
    }
    fn mapped_owner() -> Result<ClusterOwner, Box<dyn std::error::Error>> {
        let namespace = effect::KeyNamespace::<Domain>::new("entity")?;
        let key = |name: &'static str| {
            effect::StableKey::new(&namespace, [effect::KeySegment::Text(name.into())])
        };
        Ok(ClusterOwner {
            address: ClusterAddress {
                entity_type: ClusterEntityType::new("mapped").map_err(|error| format!("{error:?}"))?,
                entity: ClusterEntityId::from_stable(key("entity")?),
                shard: ClusterShardId::from_stable(key("shard")?),
            },
            activation: ActivationId::from_stable(key("activation")?),
            generation: OwnershipGeneration::new(std::num::NonZeroU64::MIN),
        })
    }
    let owner = mapped_owner()?;
    let child_memory = scope_memory::ScopeMemory::<Error>::prepare(4, 1)?;
    let child_storage = child_memory.construction(Error::Capacity)?;
    let parent_memory = scope_memory::ScopeMemory::<Mapped>::prepare(4, 1)?;
    let parent_storage = parent_memory.construction(Mapped::Capacity)?;
    let entered = Arc::new(AtomicUsize::new(0));
    let releases = Arc::new(AtomicUsize::new(0));
    let entries = entered.clone();
    let release_count = releases.clone();
    let source: EntityResourcePlan<(), Error, ()> = effect::entity_resource! {
        let entries = entries.clone();
        let tally = release_count.clone();
        entries.fetch_add(1, Ordering::SeqCst);
        let _resource = effect_resource! { binding; acquire: effect_sync! { body: || (), },
            release: move |(), _| {
                let count_ref = tally.clone();
                effect_try_sync! { body: move || { count_ref.fetch_add(1, Ordering::SeqCst); Err(Error::Release(std::cell::Cell::new(9))) }, on_error: std::convert::identity, }
            },
        }?;
        effect_try_sync! { body: || Err::<(), _>(Error::Body(std::cell::Cell::new(7))), on_error: std::convert::identity, }?;
    };
    let mapper_owner = Arc::new(AtomicUsize::new(0));
    let mapper_witness = Arc::downgrade(&mapper_owner);
    let mapped = source.map_error(
        &child_storage,
        &parent_storage,
        &child_memory.execution,
        move |error| {
            mapper_owner.fetch_add(1, Ordering::SeqCst);
            Mapped::Source(error)
        },
    );
    let program = effect_scope! { storage: &parent_storage,
            execution: &parent_memory.execution,
        body: move |scope| mapped.acquire(scope, owner.clone()),
    };
    let held = child_memory.scopes.checkout()?;
    let refused =
        block_on(program.run_with_frames(Arc::new(()), parent_memory.frames.try_clone()?));
    assert!(matches!(refused, Exit::Fail(Mapped::Capacity(effect::memory::MemoryError::NoSlot))), "child refusal: {refused:?}");
    assert_eq!(entered.load(Ordering::SeqCst), 0);
    assert_eq!(releases.load(Ordering::SeqCst), 0);
    assert_eq!(parent_memory.scopes.active(), 0);
    assert_eq!(mapper_witness.upgrade().ok_or("mapper dropped before admission")?.load(Ordering::SeqCst), 0);
    drop(held);
    let actual =
        block_on(program.run_with_frames(Arc::new(()), parent_memory.frames.try_clone()?));
    let Exit::FinalizationFailed(details) = actual else {
        return Err(format!("mapped entity did not preserve both error channels: {actual:?}").into());
    };
    assert!(matches!(details.primary, PrimaryOutcome::Failed(Mapped::Source(Error::Body(ref value))) if value.get() == 7));
    assert!(matches!(details.first, CleanupFailure::ReleaseFailure(Mapped::Source(Error::Release(ref value))) if value.get() == 9));
    assert!(details.rest.is_empty());
    assert_eq!(entered.load(Ordering::SeqCst), 1);
    assert_eq!(releases.load(Ordering::SeqCst), 1);
    assert_eq!(parent_memory.scopes.active(), 0);
    assert_eq!(child_memory.scopes.active(), 0);
    assert_eq!(mapper_witness.upgrade().ok_or("mapper dropped before execution")?.load(Ordering::SeqCst), 2);
    let last_alias = program.clone();
    drop(program);
    assert!(mapper_witness.upgrade().is_some());
    drop(last_alias);
    assert!(mapper_witness.upgrade().is_none());
    Ok(())
}

/// Creates a synchronous release callback that increments the shared counter once when run.
fn count_release(counter: Arc<AtomicUsize>) -> Release<Error> {
    effect_resource! { release_sync; body: move || {
        let _ = counter.fetch_add(1, Ordering::SeqCst);
    }, }
}

#[test]
/// Verify abandoned scopes invalidate owned resources before notifying closed observers.
fn abandoned_scope_invalidates_owned_resources_before_waking_closed_observers()
-> Result<(), Box<dyn std::error::Error>> {
    struct Witness {
        resource: ResourceValue<String>,
        invalid_when_woken: AtomicBool,
    }
    impl Wake for Witness {
        fn wake(self: Arc<Self>) {
            self.invalid_when_woken
                .store(self.resource.with(String::len).is_err(), Ordering::SeqCst);
        }
    }
    let scope_memory = memory()?;
    let scope_storage = scope_memory.construction(Error::Capacity)?;
    let slot = Arc::new(Mutex::new(None::<(Scope<Error>, ResourceValue<String>)>));
    let witness = Arc::clone(&slot);
    let count = Arc::new(AtomicUsize::new(0));
    let released = Arc::clone(&count);
    let program: Effect<(), Error> = effect_scope! { storage:&scope_storage,execution:&scope_memory.execution,
    body: move |scope| {
            let released = Arc::clone(&released);
            let witness = Arc::clone(&witness);
            effect! {
     bind;
     program: effect_scope_acquire! {
    scope: scope, acquire: effect_sync! { body: || String::from("owned"), }, release: move |resource| {
                    let released = Arc::clone(&released);
                    effect_resource! { release_sync; body: move || {
                        drop(resource);
                        let _ = released.fetch_add(1, Ordering::SeqCst);
                    }, }
                },
    },
     body: move |handle| {
                    if let Ok(cloned_scope) = scope.try_clone() {
                        *witness
                            .lock()
                            .unwrap_or_else(std::sync::PoisonError::into_inner) =
                            Some((cloned_scope, handle));
                    }
                    effect_future! { body: |_| std::future::pending(), }
                },
     }
        },
    };
    let (mut driver, observer) =
        scope_owned::owned(&scope_memory.frames, &program, Arc::new(()))?;
    drive::suspended(Pin::new(&mut driver));
    let handles = slot
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .take();
    assert!(handles.is_some());
    if let Some((scope, resource)) = handles {
        let witness = Arc::new(Witness {
            resource,
            invalid_when_woken: AtomicBool::new(false),
        });
        let wake = Waker::from(Arc::clone(&witness));
        let mut context = Context::from_waker(&wake);
        let mut closed = Box::pin(scope.closed());
        assert!(closed.as_mut().poll(&mut context).is_pending());
        drop(driver);
        assert!(witness.invalid_when_woken.load(Ordering::SeqCst));
        assert!(matches!(block_on(observer), Exit::Die(_)));
        assert_eq!(block_on(closed), ScopeCloseStatus::Failed);
        assert_eq!(
            witness.resource.with(String::len),
            Err(Defect::from(LibraryDefect::ResourceScopeEnded))
        );
    }
    assert_eq!(count.load(Ordering::SeqCst), 0);
    Ok(())
}

#[test]
/// Verify scopes construct lazily per run and drain releases in reverse order after primary failure.
fn scopes_are_lazy_fresh_and_drain_reverse_order_after_primary_failure()
-> Result<(), Box<dyn std::error::Error>> {
    let scope_memory = memory()?;
    let scope_storage = scope_memory.construction(Error::Capacity)?;

    let started = Arc::new(AtomicUsize::new(0));
    let order = Arc::new(Mutex::new(Vec::new()));
    let started_witness = Arc::clone(&started);
    let order_witness = Arc::clone(&order);
    let program = effect_scope! { storage:&scope_storage,execution:&scope_memory.execution,
    body: move |scope| {
            let _ = started_witness.fetch_add(1, Ordering::SeqCst);
            let order = Arc::clone(&order_witness);
            let make = |id| {
                let order = Arc::clone(&order);
                effect_finalizer! { release; scope: scope, release: move || {
                    let order = Arc::clone(&order);
                    effect_resource! { release_try_sync; body: move || {
                        order
                            .lock()
                            .unwrap_or_else(std::sync::PoisonError::into_inner)
                            .push(id);
                        Err(Error::Release(std::cell::Cell::new(id)))
                    }, }
                }, }
            };
            let first = make(1);
            let second = make(2);
            effect! {
                let first = first.clone();
                let second = second.clone();
                first?;
                second?;
                { let __dsl_program: Effect < () , Error > = effect_try_sync! { body: { let __dsl_error = || Error::Body(std::cell::Cell::new(42)); move || Err(__dsl_error()) }, on_error: ::core::convert::identity, }; __dsl_program }?
            }
        },
    };
    assert_eq!(started.load(Ordering::SeqCst), 0);
    let held = (0..scope_memory.scopes.capacity())
        .map(|_| scope_memory.scopes.checkout())
        .collect::<Result<Vec<_>, _>>()?;
    assert_eq!(
        block_on(program.run_with_frames(Arc::new(()), scope_memory.frames.try_clone()?)),
        Exit::Fail(Error::Capacity(effect::memory::MemoryError::NoSlot)),
    );
    assert_eq!(
        started.load(Ordering::SeqCst),
        0,
        "body entered without a scope row"
    );
    assert!(
        order
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .is_empty()
    );
    drop(held);
    assert_eq!(scope_memory.scopes.active(), 0);
    for _ in 0..2 {
        assert_eq!(
            block_on(
                program.run_with_frames(Arc::new(()), scope_memory.frames.try_clone()?)
            ),
            Exit::FinalizationFailed(Finalization {
                primary: PrimaryOutcome::Failed(Error::Body(std::cell::Cell::new(42))),
                first: CleanupFailure::ReleaseFailure(Error::Release(std::cell::Cell::new(2))),
                rest: vec![CleanupFailure::ReleaseFailure(Error::Release(
                    std::cell::Cell::new(1)
                ))]
                .into(),
            })
        );
    }
    assert_eq!(started.load(Ordering::SeqCst), 2);
    assert_eq!(
        *order
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner),
        vec![2, 1, 2, 1]
    );
    Ok(())
}

#[test]
/// Verify native close transfers cleanup ownership once to the lexical scope owner.
fn native_close_transfers_cleanup_once_to_lexical_scope_owner()
-> Result<(), Box<dyn std::error::Error>> {
    let memory = scope_memory::ScopeMemory::prepare(2, 1)?;
    let storage = memory.construction(Error::Capacity)?;
    let releases = Arc::new(AtomicUsize::new(0));
    let release_count = Arc::clone(&releases);
    let program: Effect<(), Error> = effect_scope! {
        storage: &storage, execution: &memory.execution,
        body: move |scope| {
            let tally = Arc::clone(&release_count);
            let registration = effect_finalizer! {
                release; scope: scope,
                release: move || {
                    let count_ref = Arc::clone(&tally);
                    Release::try_future(move |_| async move {
                        count_ref.fetch_add(1, Ordering::SeqCst);
                        Err(Error::Release(std::cell::Cell::new(9)))
                    })
                },
            };
            let closing = effect_scope! { close_owned; scope: scope, };
            effect! {
                let registration = registration.clone();
                let closing = closing.clone();
                registration?;
                closing?;
            }
        },
    };
    let exit = block_on(program.run_with_frames(Arc::new(()), memory.frames.try_clone()?));
    assert_eq!(
        exit,
        Exit::FinalizationFailed(Finalization {
            primary: PrimaryOutcome::Succeeded,
            first: CleanupFailure::ReleaseFailure(Error::Release(std::cell::Cell::new(9))),
            rest: Vec::new().into(),
        })
    );
    assert_eq!(releases.load(Ordering::SeqCst), 1);
    assert_eq!(memory.scopes.active(), 0);
    Ok(())
}

#[test]
/// Verify concurrent closers share one drain and the owner retains non-`Clone` errors.
fn concurrent_closers_join_one_drain_and_owner_retains_non_clone_errors()
-> Result<(), Box<dyn std::error::Error>> {
    let scope_memory = memory()?;
    let scope_storage = scope_memory.construction(Error::Capacity)?;

    let releases = Arc::new(AtomicUsize::new(0));
    let entered = Arc::new(Cancellation::try_new()?);
    let release_gate = Arc::new(Cancellation::try_new()?);
    let body_gate = Arc::new(Cancellation::try_new()?);
    let slot = Arc::new(Mutex::new(None::<Scope<Error>>));
    let slot_witness = Arc::clone(&slot);
    let release_count = Arc::clone(&releases);
    let entered_witness = Arc::clone(&entered);
    let release_witness = Arc::clone(&release_gate);
    let body_witness = Arc::clone(&body_gate);
    let program: Effect<(), Error> = effect_scope! { storage:&scope_storage,execution:&scope_memory.execution,
    body: move |scope| {
            if let Ok(cloned_scope) = scope.try_clone() {
                *slot_witness
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner) = Some(cloned_scope);
            }
            let tally = Arc::clone(&release_count);
            let entered = Arc::clone(&entered_witness);
            let release_gate = Arc::clone(&release_witness);
            let registration = effect_finalizer! { release; scope: scope, release: move || {
                let count_ref = Arc::clone(&tally);
                let entered = Arc::clone(&entered);
                let release_gate = Arc::clone(&release_gate);
                Release::try_future(move |masked| async move {
                    assert!(!masked.is_requested());
                    let _ = count_ref.fetch_add(1, Ordering::SeqCst);
                    assert!(entered.request());
                    let _ = release_gate.cancelled().await;
                    assert!(!masked.is_requested());
                    Err(Error::Release(std::cell::Cell::new(7)))
                })
            }, };
            let body_gate = Arc::clone(&body_witness);
            effect! {
     bind;
     program: registration,
     body: move |()| {
                let body_gate = Arc::clone(&body_gate);
                effect_try_future! { body: move |_| {
                        let body_gate = Arc::clone(&body_gate);
                        async move {
                            let _ = body_gate.cancelled().await;
                            Err::<(), _>(Error::Body(std::cell::Cell::new(42)))
                        }
                    }, on_error: |error| error, }
            },
     }
        },
    };
    let (mut driver, observer) =
        scope_owned::owned(&scope_memory.frames, &program, Arc::new(()))?;
    drive::suspended(Pin::new(&mut driver));
    let scope = slot
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .take();
    assert!(scope.is_some());
    if let Some(scope) = scope {
        let mut first = Box::pin(
            scope
                .close::<()>()
                .run_with_frames(Arc::new(()), scope_memory.frames.try_clone()?),
        );
        drive::suspended(first.as_mut());
        assert!(entered.is_requested());
        let second_program = scope.close::<()>();
        let mut second = Box::pin(
            second_program.run_with_frames(Arc::new(()), scope_memory.frames.try_clone()?),
        );
        drive::suspended(second.as_mut());
        assert_eq!(releases.load(Ordering::SeqCst), 1);
        assert!(release_gate.request());
        assert_eq!(
            block_on(join(first, second)),
            (
                Exit::Success(ScopeCloseStatus::Failed),
                Exit::Success(ScopeCloseStatus::Failed)
            )
        );
        assert_eq!(block_on(scope.closed()), ScopeCloseStatus::Failed);
        assert!(body_gate.request());
        let ((), outcome) = block_on(join(driver, observer));
        assert_eq!(outcome, Exit::FinalizationFailed(Finalization { primary: PrimaryOutcome::Failed(Error::Body(std::cell::Cell::new(42))), first: CleanupFailure::ReleaseFailure(Error::Release(std::cell::Cell::new(7))), rest: effect::CleanupFailures::default() }));
        assert_eq!(block_on(scope.close::<()>().run_with_frames(Arc::new(()), scope_memory.frames.try_clone()?)), Exit::Success(ScopeCloseStatus::Failed));
    }
    Ok(())
}

#[test]
/// Verify scoped handles become invalid after release and failed acquisition installs no obligation.
fn scoped_handles_are_invalidated_and_failed_acquisition_installs_no_release()
-> Result<(), Box<dyn std::error::Error>> {
    let scope_memory = memory()?;
    let scope_storage = scope_memory.construction(Error::Capacity)?;

    let count = Arc::new(AtomicUsize::new(0));
    let witness = Arc::clone(&count);
    let program: Effect<_, Error> = effect_scope! { storage:&scope_storage,execution:&scope_memory.execution,
    body: move |scope| {
            let witness = Arc::clone(&witness);
            effect_scope_acquire! {
    scope: scope, acquire: effect_sync! { body: || String::from("scoped"), }, release: move |value| {
                let witness = Arc::clone(&witness);
                effect_resource! { release_sync; body: move || {
                    assert_eq!(value, "scoped");
                    let _ = witness.fetch_add(1, Ordering::SeqCst);
                }, }
            },
    }
        },
    };
    let handle = match block_on(
        program.run_with_frames(Arc::new(()), scope_memory.frames.try_clone()?),
    ) {
        Exit::Success(handle) => Some(handle),
        Exit::Fail(_) | Exit::Die(_) | Exit::Interrupted | Exit::FinalizationFailed(_) => None,
    };
    assert!(handle.is_some());
    if let Some(handle) = handle {
        assert_eq!(
            handle.with(String::len),
            Err(Defect::from(LibraryDefect::ResourceScopeEnded))
        );
    }
    assert_eq!(count.load(Ordering::SeqCst), 1);
    let witness = Arc::clone(&count);
    let failed: Effect<_, Error> = effect_scope! { storage:&scope_storage,execution:&scope_memory.execution,
    body: move |scope| {
            let witness = Arc::clone(&witness);
            effect_scope_acquire! {
    scope: scope, acquire: { let __dsl_program: Effect < String , Error > = effect_try_sync! { body: { let __dsl_error = || Error::Body(std::cell::Cell::new(1)); move || Err(__dsl_error()) }, on_error: ::core::convert::identity, }; __dsl_program }, release: move |_| count_release(Arc::clone(&witness)),
    }
        },
    };
    assert!(matches!(
        block_on(failed.run_with_frames(Arc::new(()), scope_memory.frames.try_clone()?)),
        Exit::Fail(_)
    ));
    assert_eq!(count.load(Ordering::SeqCst), 1);
    Ok(())
}

#[test]
/// Verify closed-scope acquisition awaits cancellation-masked release before rejection.
fn acquisition_into_closed_scope_awaits_masked_release_before_rejection()
-> Result<(), Box<dyn std::error::Error>> {
    let scope_memory = memory()?;
    let scope_storage = scope_memory.construction(Error::Capacity)?;

    let count = Arc::new(AtomicUsize::new(0));
    let witness = Arc::clone(&count);
    let program: Effect<(), Error> = effect_scope! { storage:&scope_storage,execution:&scope_memory.execution,
    body: move |scope| {
            let witness = Arc::clone(&witness);
            let acquisition = effect_map! { program: effect_scope_acquire! {
    scope: scope, acquire: effect_sync! { body: || String::from("late"), }, release: move |value| {
                    let witness = Arc::clone(&witness);
                    effect_resource! { release_try_future; body: move |masked| async move {
                        assert!(!masked.is_requested());
                        assert_eq!(value, "late");
                        let mut yielded = false;
                        std::future::poll_fn(move |cx| {
                            if yielded {
                                std::task::Poll::Ready(())
                            } else {
                                yielded = true;
                                cx.waker().wake_by_ref();
                                std::task::Poll::Pending
                            }
                        })
                        .await;
                        let _ = witness.fetch_add(1, Ordering::SeqCst);
                        Err(Error::Release(std::cell::Cell::new(1)))
                    }, }
                },
    }, map: |_| (), };
            effect! {
     bind;
     program: scope.close::<()>(),
     body: move |_| acquisition.clone(),
     }
        },
    };
    assert_eq!(
        block_on(program.run_with_frames(Arc::new(()), scope_memory.frames.try_clone()?)),
        Exit::FinalizationFailed(Finalization {
            primary: PrimaryOutcome::Defected(Defect::from(LibraryDefect::ScopeRegistrationClosed)),
            first: CleanupFailure::ReleaseFailure(Error::Release(std::cell::Cell::new(1))),
            rest: effect::CleanupFailures::default(),
        })
    );
    assert_eq!(count.load(Ordering::SeqCst), 1);
    Ok(())
}

#[test]
/// Verify registered finalizers retain their original environment across scoped provision.
fn registered_finalizers_keep_their_environment_across_scoped_provision()
-> Result<(), Box<dyn std::error::Error>> {
    struct Environment(&'static str);
    let scope_memory = memory()?;
    let scope_storage = scope_memory.construction(Error::Capacity)?;

    let seen = Arc::new(Mutex::new(Vec::new()));
    let witness = Arc::clone(&seen);
    let program: Effect<(), Error> = effect_scope! { storage:&scope_storage,execution:&scope_memory.execution,
    body: move |scope| {
            let make = |name| {
                let witness = Arc::clone(&witness);
                let finalizer: Effect<(), Error, Environment> =
                    service! { env: move |env: &Environment| {
                        witness
                            .lock()
                            .unwrap_or_else(std::sync::PoisonError::into_inner)
                            .push(env.0);
                    }, };
                effect_provided! { program: effect_finalizer! {
    scope: scope, body: finalizer,
    }, environment: Arc::new(Environment(name)), }
            };
            effect_map! { program: { let __dsl_left_program = make("first"); let __dsl_right_program = make("second"); effect! { let __dsl_right_program = __dsl_right_program.clone(); let __dsl_left_program = __dsl_left_program.clone(); let __dsl_left = __dsl_left_program?; let __dsl_right = __dsl_right_program?; (__dsl_left, __dsl_right) } }, map: |_| (), }
        },
    };
    assert_eq!(
        block_on(program.run_with_frames(Arc::new(()), scope_memory.frames.try_clone()?)),
        Exit::Success(())
    );
    assert_eq!(
        *seen
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner),
        vec!["second", "first"]
    );
    Ok(())
}

#[test]
/// Verify a release factory defect does not prevent remaining finalizers from running.
fn release_factory_defect_does_not_skip_remaining_finalizers()
-> Result<(), Box<dyn std::error::Error>> {
    let scope_memory = memory()?;
    let scope_storage = scope_memory.construction(Error::Capacity)?;

    let count = Arc::new(AtomicUsize::new(0));
    let witness = Arc::clone(&count);
    let program: Effect<(), Error> = effect_scope! { storage:&scope_storage,execution:&scope_memory.execution,
    body: move |scope| {
            let witness = Arc::clone(&witness);
            let first = effect_finalizer! { release; scope: scope, release: move || count_release(Arc::clone(&witness)), };
            let last = effect_finalizer! { release; scope: scope, release: || std::panic::resume_unwind(Box::new("scope release factory")), };
            effect_map! { program: { let __dsl_left_program = first; let __dsl_right_program = last; effect! { let __dsl_right_program = __dsl_right_program.clone(); let __dsl_left_program = __dsl_left_program.clone(); let __dsl_left = __dsl_left_program?; let __dsl_right = __dsl_right_program?; (__dsl_left, __dsl_right) } }, map: |_| (), }
        },
    };
    assert_eq!(
        block_on(program.run_with_frames(Arc::new(()), scope_memory.frames.try_clone()?)),
        Exit::FinalizationFailed(Finalization {
            primary: PrimaryOutcome::Succeeded,
            first: CleanupFailure::ReleaseDefect(Defect::from_panic(Box::new(
                "scope release factory"
            ))),
            rest: effect::CleanupFailures::default(),
        })
    );
    assert_eq!(count.load(Ordering::SeqCst), 1);
    Ok(())
}

#[test]
/// Verify abandoning the close driver wakes joiners and publishes its cleanup defect.
fn abandoned_close_driver_wakes_joiners_and_owner_publishes_cleanup_defect()
-> Result<(), Box<dyn std::error::Error>> {
    let scope_memory = memory()?;
    let scope_storage = scope_memory.construction(Error::Capacity)?;

    let slot = Arc::new(Mutex::new(None::<Scope<Error>>));
    let witness = Arc::clone(&slot);
    let body_gate = Arc::new(Cancellation::try_new()?);
    let body_witness = Arc::clone(&body_gate);
    let program: Effect<(), Error> = effect_scope! { storage:&scope_storage,execution:&scope_memory.execution,
    body: move |scope| {
            if let Ok(cloned_scope) = scope.try_clone() {
                *witness
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner) = Some(cloned_scope);
            }
            let body_gate = Arc::clone(&body_witness);
            effect! {
     bind;
     program: effect_finalizer! { release; scope: scope, release: || { let __dsl_program: Release < Error > = effect_resource! { release_future; body: |_| std::future::pending(), }; __dsl_program }, },
     body: move |()| {
                    let body_gate = Arc::clone(&body_gate);
                    effect_future! { body: move |_| {
                        let body_gate = Arc::clone(&body_gate);
                        async move { let _ = body_gate.cancelled().await; }
                    }, }
                },
     }
        },
    };
    let (mut driver, observer) =
        scope_owned::owned(&scope_memory.frames, &program, Arc::new(()))?;
    drive::suspended(Pin::new(&mut driver));
    let scope = slot
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .take();
    assert!(scope.is_some());
    if let Some(scope) = scope {
        let mut closer = Box::pin(
            scope
                .close::<()>()
                .run_with_frames(Arc::new(()), scope_memory.frames.try_clone()?),
        );
        drive::suspended(closer.as_mut());
        let mut joined = Box::pin(scope.closed());
        let mut context = Context::from_waker(Waker::noop());
        assert!(joined.as_mut().poll(&mut context).is_pending());
        drop(closer);
        assert_eq!(block_on(joined), ScopeCloseStatus::Failed);
        assert!(body_gate.request());
        assert_eq!(
            block_on(join(driver, observer)),
            (
                (),
                Exit::FinalizationFailed(Finalization {
                    primary: PrimaryOutcome::Succeeded,
                    first: CleanupFailure::ReleaseDefect(Defect::from(
                        LibraryDefect::ScopeCloseDriverDropped
                    )),
                    rest: effect::CleanupFailures::default(),
                })
            )
        );
    }
    Ok(())
}

#[test]
/// Verify late finalizer registration releases immediately and retains any failure.
fn late_registration_releases_immediately_and_retains_its_failure()
-> Result<(), Box<dyn std::error::Error>> {
    let scope_memory = memory()?;
    let scope_storage = scope_memory.construction(Error::Capacity)?;

    let count = Arc::new(AtomicUsize::new(0));
    let witness = Arc::clone(&count);
    let program: Effect<(), Error> = effect_scope! { storage:&scope_storage,execution:&scope_memory.execution,
    body: move |scope| {
            let late = effect_finalizer! { release; scope: scope, release: {
                let witness = Arc::clone(&witness);
                move || {
                    let witness = Arc::clone(&witness);
                    effect_resource! { release_try_sync; body: move || {
                        let _ = witness.fetch_add(1, Ordering::SeqCst);
                        Err(Error::Release(std::cell::Cell::new(9)))
                    }, }
                }
            }, };
            let close = scope.close::<()>();
            effect! {
     bind;
     program: close,
     body: move |_| late.clone(),
     }
        },
    };
    assert_eq!(
        block_on(program.run_with_frames(Arc::new(()), scope_memory.frames.try_clone()?)),
        Exit::FinalizationFailed(Finalization {
            primary: PrimaryOutcome::Defected(Defect::from(LibraryDefect::ScopeRegistrationClosed)),
            first: CleanupFailure::ReleaseFailure(Error::Release(std::cell::Cell::new(9))),
            rest: effect::CleanupFailures::default(),
        })
    );
    assert_eq!(count.load(Ordering::SeqCst), 1);
    Ok(())
}

#[test]
/// Verify scoped acquisition installs ownership of late success before observing cancellation.
fn scoped_acquisition_owns_late_success_before_cancellation()
-> Result<(), Box<dyn std::error::Error>> {
    let scope_memory = memory()?;
    let scope_storage = scope_memory.construction(Error::Capacity)?;

    let releases = Arc::new(AtomicUsize::new(0));
    let witness = Arc::clone(&releases);
    let bodies = Arc::new(AtomicUsize::new(0));
    let body_witness = Arc::clone(&bodies);
    let token = Arc::new(Cancellation::try_new()?);
    let program: Effect<(), Error, Cancellation> = effect_scope! { storage:&scope_storage,execution:&scope_memory.execution,
    body: move |scope| {
            let witness = Arc::clone(&witness);
            let body_witness = Arc::clone(&body_witness);
            effect! {
     bind;
     program: effect_scope_acquire! {
    scope: scope, acquire: effect_future! { body: |cancel| async move {
                        let _ = cancel.cancelled().await;
                        String::from("owned")
                    }, }, release: move |value| {
                        let witness = Arc::clone(&witness);
                        effect_resource! { release_sync; body: move || {
                            assert_eq!(value, "owned");
                            let _ = witness.fetch_add(1, Ordering::SeqCst);
                        }, }
                    },
    },
     body: move |_| {
                    let _ = body_witness.fetch_add(1, Ordering::SeqCst);
                    effect_sync! { body: { let __dsl_value = (); move || __dsl_value }, }
                },
     }
        },
    };
    let (mut driver, observer) =
        scope_owned::owned_cancellable(&scope_memory.frames, &program, Arc::clone(&token))?;
    drive::suspended(Pin::new(&mut driver));
    assert!(token.request());
    let ((), outcome) = block_on(join(driver, observer));
    assert_eq!(outcome, Exit::Interrupted);
    assert_eq!(bodies.load(Ordering::SeqCst), 0);
    assert_eq!(releases.load(Ordering::SeqCst), 1);
    Ok(())
}

#[test]
/// Verify racing registration and scope closure release every obligation exactly once.
fn registration_close_races_release_each_obligation_once() -> Result<(), Box<dyn std::error::Error>>
{
    let scope_memory = memory()?;
    let scope_storage = scope_memory.construction(Error::Capacity)?;

    let body_gate = Arc::new(Cancellation::try_new()?);
    let witness = Arc::clone(&body_gate);
    let slot = Arc::new(Mutex::new(None::<Scope<Error>>));
    let slot_witness = Arc::clone(&slot);
    let program: Effect<(), Error> = effect_scope! { storage:&scope_storage,execution:&scope_memory.execution,
    body: move |scope| {
            *slot_witness
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner) = Some(scope);
            let witness = Arc::clone(&witness);
            effect_future! { body: move |_| {
                let witness = Arc::clone(&witness);
                async move { let _ = witness.cancelled().await; }
            }, }
        },
    };
    let (mut driver, observer) =
        scope_owned::owned(&scope_memory.frames, &program, Arc::new(()))?;
    drive::suspended(Pin::new(&mut driver));
    let scope = slot
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .take()
        .ok_or("missing scope")?;
    let barrier = Arc::new(Barrier::new(33));
    let count = Arc::new(AtomicUsize::new(0));
    let (sent, received) = mpsc::channel();
    let mut workers = Vec::new();
    for _ in 0..32 {
        let scope = scope.try_clone()?;
        let barrier = Arc::clone(&barrier);
        let count = Arc::clone(&count);
        let sent = sent.clone();
        let worker_frames = scope_memory.frames.try_clone()?;
        workers.push(std::thread::spawn(move || {
            barrier.wait();
            let result = block_on(
                effect_finalizer! { release; scope: scope, release: move || count_release(Arc::clone(&count)), }
                    .run_with_frames(Arc::new(()), worker_frames),
            );
            let _ = sent.send(matches!(result, Exit::Success(()) | Exit::Die(_)));
        }));
    }
    let closer = scope.try_clone()?;
    let worker_frames = scope_memory.frames.try_clone()?;
    workers.push(std::thread::spawn(move || {
        barrier.wait();
        let result = block_on(closer.close::<()>().run_with_frames(Arc::new(()), worker_frames));
        let _ = sent.send(result == Exit::Success(ScopeCloseStatus::Clean));
    }));
    let mut outcomes = Vec::new();
    for _ in 0..33 {
        outcomes.push(received.recv_timeout(std::time::Duration::from_secs(5))?);
    }
    for worker in workers {
        assert!(worker.join().is_ok());
    }
    assert!(outcomes.into_iter().all(std::convert::identity));
    assert_eq!(count.load(Ordering::SeqCst), 32);
    assert!(body_gate.request());
    assert_eq!(block_on(join(driver, observer)), ((), Exit::Success(())));
    Ok(())
}

#[test]
/// Verify owner abandonment notifies closed observers with a failure outcome.
fn abandoned_owner_wakes_closed_observers_with_failure()
-> Result<(), Box<dyn std::error::Error>> {
    let scope_memory = memory()?;
    let scope_storage = scope_memory.construction(Error::Capacity)?;

    let slot = Arc::new(Mutex::new(None::<Scope<Error>>));
    let witness = Arc::clone(&slot);
    let program: Effect<(), Error> = effect_scope! { storage:&scope_storage,execution:&scope_memory.execution,
    body: move |scope| {
            *witness
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner) = Some(scope);
            effect_future! { body: |_| std::future::pending(), }
        },
    };
    let (mut driver, observer) =
        scope_owned::owned(&scope_memory.frames, &program, Arc::new(()))?;
    drive::suspended(Pin::new(&mut driver));
    let scope = slot
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .take();
    drop(driver);
    assert_eq!(
        block_on(observer),
        Exit::Die(Defect::from(LibraryDefect::RunDriverDropped))
    );
    assert!(scope.is_some());
    if let Some(scope) = scope {
        assert_eq!(block_on(scope.closed()), ScopeCloseStatus::Failed);
    }
    Ok(())
}
