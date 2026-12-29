use effect::{
    effect, effect_future, effect_map, effect_resource, effect_sandbox, effect_scope, effect_sync,
    effect_try_future, effect_uninterruptible,
};
extern crate effect as fx;

use effect::{
    Cancellation, CleanupFailure, Defect, DefectKind, Effect, Exit, FiberStatus, Finalization,
    HasTaskSpawner, LibraryDefect, PrimaryOutcome, ScheduledTask, TaskSpawner,
};
use futures_executor::block_on;
use futures_util::FutureExt;
use std::cell::Cell;
use std::sync::{Arc, Barrier, mpsc};
use std::time::Duration;

#[path = "support/drive.rs"]
mod drive;
#[path = "support/suspended.rs"]
mod suspension;
#[path = "support/scope_owned.rs"]
mod scope_owned;
#[path = "support/task_cases.rs"]
mod tasks;
use tasks::{Environment, Marker, Payload};

/// Provisions a bounded scope and run frames for the fiber payload used by these tests.
fn memory() -> Result<tasks::scope_memory::ScopeMemory<Payload>, effect::memory::MemoryError> {
    tasks::scope_memory::ScopeMemory::prepare_parallel(8, 4)
}

// A fixture deadline detects deadlocks; it is not Effect scheduling policy or
// a production latency target. Signals/barriers determine execution order.
const DEADLOCK_DEADLINE: Duration = Duration::from_secs(5);

// Intentional harness failure; a deadlock must fail without inventing an Exit.

/// Drives one effect with the supplied frames and times out if the child does not settle.
fn run<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static>(
    program: Effect<A, E, R>,
    env: Arc<R>,
    frames: effect::memory::RunFrames,
) -> Result<Exit<A, E>, String> {
    let (send, receive) = mpsc::channel();
    let owner = std::thread::spawn(move || {
        assert!(
            send.send(block_on(program.run_with_frames(env, frames)))
                .is_ok()
        );
    });
    let outcome = receive
        .recv_timeout(DEADLOCK_DEADLINE)
        .map_err(|error| format!("child ownership/observation did not settle: {error}"))?;
    assert!(owner.join().is_ok());
    Ok(outcome)
}

#[test]
/// Checks that a task provider can transfer an owned payload and expose shared views without requiring `Clone` or `Sync`.
fn external_provider_transfers_and_shares_non_clone_non_sync_payloads()
-> Result<(), Box<dyn std::error::Error>> {
    block_on(tasks::task_cases())?;
    Ok(())
}

#[test]
/// Checks that shared observation preserves the original payload until it can be transferred and dropped once.
fn shared_views_reuse_payload_then_allow_owned_transfer_and_exact_destruction() -> Result<(), String>
{
    struct Owned(Arc<std::sync::atomic::AtomicUsize>, Cell<Marker>);
    impl Drop for Owned {
        fn drop(&mut self) {
            let _ = self.0.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        }
    }
    let scope_memory = memory().map_err(|error| error.to_string())?;
    let scope_storage = scope_memory
        .construction(|error| Payload(Cell::new(Marker::Capacity(error))))
        .map_err(|error| error.to_string())?;
    let destroyed = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let witness = Arc::clone(&destroyed);
    let env = Arc::new(Environment::try_default().map_err(|error| error.to_string())?);
    let program: Effect<Owned, Payload, Environment> = effect_scope! { storage: &scope_storage, execution: &scope_memory.execution,
    body: move |scope| {
            let witness = Arc::clone(&witness);
            effect! {
     bind;
     program: scope
                .fork(effect_sync! { body: move || {
                    Owned(Arc::clone(&witness), Cell::new(Marker::Value))
                }, }),
     body: |fiber| {
                    effect! {
                        let fiber = effect::effect_from_result! { once; result: fiber.try_clone().map_err(|error| Payload(Cell::new(Marker::Capacity(error)))), }?;
                        let view = fiber.await_exit_shared()?;
                        let rejected = effect_sandbox! { program: fiber.join(), defect: |defect| {
                            assert_eq!(defect.kind(), DefectKind::Library(LibraryDefect::FiberOutcomeShared));
                            Payload(Cell::new(Marker::Error))
                        }, }.either()?;
                        assert!(rejected.is_err());
                        assert_eq!(view.with(|exit| matches!(exit, Exit::Success(value) if value.1.get() == Marker::Value)), Ok(true));
                        let repeated = effect::effect_from_result! { once; result: view.try_clone().map_err(|error| Payload(Cell::new(Marker::Capacity(error)))), }?; // Shared ownership, no payload clone.
                        assert_eq!(view.with(|exit| match exit {
                            Exit::Success(value) => Some(std::ptr::from_ref(value)),
                            Exit::Fail(_) | Exit::Die(_) | Exit::Interrupted | Exit::FinalizationFailed(_) => None,
                        }), repeated.with(|exit| match exit {
                            Exit::Success(value) => Some(std::ptr::from_ref(value)),
                            Exit::Fail(_) | Exit::Die(_) | Exit::Interrupted | Exit::FinalizationFailed(_) => None,
                        }));
                        drop(view);
                        drop(repeated);
                        fiber.join()?
                    }
                },
     }
        },
    };
    let outcome = run(
        program,
        Arc::clone(&env),
        scope_memory.frames.try_clone().map_err(|error| error.to_string())?,
    )?;
    assert!(matches!(outcome, Exit::Success(ref value) if value.1.get() == Marker::Value));
    assert_eq!(destroyed.load(std::sync::atomic::Ordering::SeqCst), 0);
    drop(outcome);
    env.tasks.finish();
    assert_eq!(destroyed.load(std::sync::atomic::Ordering::SeqCst), 1);
    Ok(())
}

#[test]
/// Checks that releasing the shared handle makes the original result available to an owning join.
fn shared_handle_release_restores_unique_owned_join() -> Result<(), String> {
    let scope_memory = memory().map_err(|error| error.to_string())?;
    let scope_storage = scope_memory
        .construction(|error| Payload(Cell::new(Marker::Capacity(error))))
        .map_err(|error| error.to_string())?;
    let env = Arc::new(Environment::try_default().map_err(|error| error.to_string())?);
    let program: Effect<Payload, Payload, Environment> = effect_scope! { storage: &scope_storage, execution: &scope_memory.execution,
    body: |scope| {
            effect! {
     bind;
     program: scope
                .fork(effect_sync! { body: || Payload(Cell::new(Marker::Value)), }),
     body: |fiber| {
                    effect! {
                        let fiber = effect::effect_from_result! { once; result: fiber.try_clone().map_err(|error| Payload(Cell::new(Marker::Capacity(error)))), }?;
                        let view = fiber.await_exit_shared()?;
                        assert_eq!(view.with(|exit| matches!(exit, Exit::Success(_))), Ok(true));
                        drop(view);
                        fiber.join()?
                    }
                },
     }
        },
    };
    assert_eq!(
        run(
            program,
            Arc::clone(&env),
            scope_memory.frames.try_clone().map_err(|error| error.to_string())?
        )?,
        Exit::Success(Payload(Cell::new(Marker::Value)))
    );
    env.tasks.finish();
    Ok(())
}

#[test]
/// Checks that inspecting a value uses a different gate from reading completion status.
fn shared_inspection_uses_separate_gate_from_completion_status() -> Result<(), String> {
    let scope_memory = memory().map_err(|error| error.to_string())?;
    let scope_storage = scope_memory
        .construction(|error| Payload(Cell::new(Marker::Capacity(error))))
        .map_err(|error| error.to_string())?;
    let env = Arc::new(Environment::try_default().map_err(|error| error.to_string())?);
    let program: Effect<(), Payload, Environment> = effect_scope! { storage: &scope_storage, execution: &scope_memory.execution,
    body: |scope| {
            effect! {
     bind;
     program: scope
                .fork(effect_sync! { body: || Payload(Cell::new(Marker::Value)), }),
     body: |fiber| {
                    let witness = fiber
                        .try_clone()
                        .map_err(|error| Payload(Cell::new(Marker::Capacity(error))));
                    let awaited = fiber.await_exit_shared();
                    effect! {
                        bind;
                        program: effect::effect_from_result! { once; result: witness, },
                        body: move |witness| {
                            let awaited = awaited.clone();
                            effect! {
                                bind;
                                program: awaited,
                                body: move |view| {
                                    let status = witness
                                        .settled()
                                        .now_or_never()
                                        .and_then(Result::ok);
                                    effect_sync! { body: move || {
                                        assert_eq!(
                                            view.with(|_| status),
                                            Ok(Some(FiberStatus::Succeeded))
                                        );
                                    }, }
                                },
                            }
                        },
                    }
                },
     }
        },
    };
    assert_eq!(
        run(
            program,
            Arc::clone(&env),
            scope_memory.frames.try_clone().map_err(|error| error.to_string())?
        )?,
        Exit::Success(())
    );
    env.tasks.finish();
    Ok(())
}

#[test]
/// Checks that scoped children can advance synchronous work independently on separate workers.
fn scoped_children_drive_synchronous_work_on_independent_workers() -> Result<(), String> {
    // Two children are the two actual barrier participants: on a serial worker
    // they cannot both enter this callback, even with cooperative Future polls.
    const PARTICIPANTS: usize = 2;
    let scope_memory = memory().map_err(|error| error.to_string())?;
    let scope_storage = scope_memory
        .construction(|error| Payload(Cell::new(Marker::Capacity(error))))
        .map_err(|error| error.to_string())?;
    let barrier = Arc::new(Barrier::new(PARTICIPANTS));
    let env = Arc::new(Environment::try_default().map_err(|error| error.to_string())?);
    let program: Effect<Vec<std::thread::ThreadId>, Payload, Environment> = effect_scope! { storage: &scope_storage, execution: &scope_memory.execution,
    body: move |scope| {
                let barrier = Arc::clone(&barrier);
                let child: Effect<std::thread::ThreadId, Payload, Environment> =
                    effect_sync! { body: move || {
                        let _ = barrier.wait();
                        std::thread::current().id()
                    }, };
                let second = scope.fork(child.clone());
                effect! {
     bind;
     program: scope.fork(child),
     body: move |first| {
                    let second = second.clone();
                    effect! {
                        bind;
                        program: effect::effect_from_result! { once; result: first.try_clone().map_err(|error| Payload(Cell::new(Marker::Capacity(error)))), },
                        body: move |first| {
                            let second = second.clone();
                            effect! {
                                bind;
                                program: second,
                                body: move |second| {
                                    let left_program = first.join();
                                    let right_program = second.join();
                                    effect! {
                                        bind;
                                        program: left_program,
                                        body: move |left| {
                                            let right_program = right_program.clone();
                                            effect! {
                                                bind;
                                                program: right_program,
                                                body: move |right| {
                                                    effect_sync! { body: move || vec![left, right], }
                                                },
                                            }
                                        },
                                    }
                                },
                            }
                        },
                    }
                },
     }
            },
    };
    let outcome = run(
        program,
        Arc::clone(&env),
        scope_memory.frames.try_clone().map_err(|error| error.to_string())?,
    )?;
    assert!(
        matches!(outcome, Exit::Success(ref workers) if workers.len() == PARTICIPANTS && workers.first() != workers.last())
    );
    env.tasks.finish();
    Ok(())
}

#[test]
/// Checks that repeated interruption observations refer to the same terminal exit.
fn repeated_interrupt_observations_share_the_same_interrupted_exit() -> Result<(), String> {
    let scope_memory = memory().map_err(|error| error.to_string())?;
    let scope_storage = scope_memory
        .construction(|error| Payload(Cell::new(Marker::Capacity(error))))
        .map_err(|error| error.to_string())?;
    let entered = Cancellation::try_new().map_err(|error| error.to_string())?;
    let witness = entered.try_clone().map_err(|error| error.to_string())?;
    let env = Arc::new(Environment::try_default().map_err(|error| error.to_string())?);
    let child: Effect<(), Payload, Environment> = effect_future! { body: move |token| {
        let _ = witness.request();
        async move { let _ = token.cancelled().await; }
    }, };
    let program: Effect<(), Payload, Environment> = effect_scope! { storage: &scope_storage, execution: &scope_memory.execution,
    body: move |scope| {
            let child = child.clone();
            let entered = entered.try_clone().ok();
            effect! {
     bind;
     program: scope.fork(child),
     body: move |fiber| {
                let entered = entered.as_ref().and_then(|token| token.try_clone().ok());
                effect! {
                    bind;
                    program: effect::effect_from_result! { once; result: fiber.try_clone().map_err(|error| Payload(Cell::new(Marker::Capacity(error)))), },
                    body: move |fiber| {
                        let entered = entered.as_ref().and_then(|token| token.try_clone().ok());
                        effect! {
                            bind;
                            program: effect_future! { body: move |_| {
                                let entered = entered.as_ref().and_then(|token| token.try_clone().ok());
                                async move {
                                    if let Some(entered) = entered {
                                        let _ = entered.cancelled().await;
                                    }
                                }
                            }, },
                            body: move |()| {
                                let first_interrupt = fiber.interrupt_shared();
                                let second_interrupt = fiber.interrupt_shared();
                                let await_exit = fiber.await_exit_shared();
                                effect! {
                                    bind;
                                    program: first_interrupt,
                                    body: move |first| {
                                        assert_eq!(first.with(|exit| matches!(exit, Exit::Interrupted)), Ok(true));
                                        let second_interrupt = second_interrupt.clone();
                                        let await_exit = await_exit.clone();
                                        effect! {
                                            bind;
                                            program: second_interrupt,
                                            body: move |second| {
                                                assert_eq!(second.status(), FiberStatus::Interrupted);
                                                let await_exit = await_exit.clone();
                                                effect! {
                                                    bind;
                                                    program: await_exit,
                                                    body: move |last| {
                                                        assert_eq!(last.status(), FiberStatus::Interrupted);
                                                        effect_sync! { body: || (), }
                                                    },
                                                }
                                            },
                                        }
                                    },
                                }
                            },
                        }
                    },
                }
            },
     }
        },
    };
    assert_eq!(
        run(
            program,
            Arc::clone(&env),
            scope_memory.frames.try_clone().map_err(|error| error.to_string())?
        )?,
        Exit::Success(())
    );
    env.tasks.finish();
    Ok(())
}

#[test]
/// Checks that parent cancellation waits for protected child work and retains a child failure nobody joined.
fn parent_cancellation_joins_protected_child_and_retains_unobserved_error()
-> Result<(), Box<dyn std::error::Error>> {
    let scope_memory = memory()?;
    let scope_storage = scope_memory
        .construction(|error| Payload(Cell::new(Marker::Capacity(error))))?;
    let entered = Cancellation::try_new()?;
    let finish = Cancellation::try_new()?;
    let witness = entered.try_clone()?;
    let gate = finish.try_clone()?;
    let env = Arc::new(Environment::try_default()?);
    let child: Effect<(), Payload, Environment> = effect_uninterruptible! { program: effect_try_future! { body: move |_| {
        let _ = witness.request();
        let gate = gate.try_clone().ok();
        async move {
            if let Some(gate) = gate {
                let _ = gate.cancelled().await;
            }
            Err::<(), _>(Payload(Cell::new(Marker::Error)))
        }
    }, on_error: |error| error, }, };
    let program: Effect<(), Payload, Environment> = effect_scope! { storage: &scope_storage, execution: &scope_memory.execution,
    body: move |scope| {
            effect! {
     bind;
     program: scope
                .fork(child.clone()),
     body: |_| effect_future! { body: |token| async move { let _ = token.cancelled().await; }, },
     }
        },
    };
    let (mut driver, observer) =
        scope_owned::owned_cancellable(&scope_memory.frames, &program, Arc::clone(&env))?;
    drive::until(std::pin::Pin::new(&mut driver), || entered.is_requested());
    assert!(env.cancellation.request());
    suspension::suspended(std::pin::Pin::new(&mut driver));
    assert!(finish.request());
    block_on(driver);
    assert_eq!(
        block_on(observer),
        Exit::FinalizationFailed(Finalization {
            primary: PrimaryOutcome::WasInterrupted,
            first: CleanupFailure::ReleaseFailure(Payload(Cell::new(Marker::Error))),
            rest: effect::CleanupFailures::default(),
        })
    );
    env.tasks.finish();
    Ok(())
}

#[derive(Clone, Copy)]
enum ProviderBehavior {
    Reject,
    Lose,
}
impl TaskSpawner for ProviderBehavior {
    fn spawn(&self, task: ScheduledTask) -> Result<(), Defect> {
        drop(task);
        match self {
            Self::Reject => Err(Defect::from(LibraryDefect::TaskSubmissionRejected)),
            Self::Lose => Ok(()),
        }
    }
}
struct Controlled(ProviderBehavior);
impl HasTaskSpawner for Controlled {
    type Tasks = ProviderBehavior;
    fn task_spawner(&self) -> &ProviderBehavior {
        &self.0
    }
}

#[test]
/// Checks that rejecting a task submission reports its primary defect only once.
fn provider_rejection_reports_primary_defect_without_duplicate_loss() -> Result<(), String> {
    let scope_memory = memory().map_err(|error| error.to_string())?;
    let scope_storage = scope_memory
        .construction(|error| Payload(Cell::new(Marker::Capacity(error))))
        .map_err(|error| error.to_string())?;
    let program: Effect<(), Payload, Controlled> = effect_scope! { storage: &scope_storage, execution: &scope_memory.execution,
    body: |scope| effect_map! { program: scope.fork(effect_sync! { body: || (), }), map: |_| (), },
    };
    assert_eq!(
        run(
            program,
            Arc::new(Controlled(ProviderBehavior::Reject)),
            scope_memory.frames.try_clone().map_err(|error| error.to_string())?
        )?,
        Exit::Die(Defect::from(LibraryDefect::TaskSubmissionRejected))
    );
    Ok(())
}

#[test]
/// Checks that a provider losing an accepted driver leaves a cleanup defect for the scope owner.
fn accepted_driver_loss_remains_an_unobserved_cleanup_defect() -> Result<(), String> {
    let scope_memory = memory().map_err(|error| error.to_string())?;
    let scope_storage = scope_memory
        .construction(|error| Payload(Cell::new(Marker::Capacity(error))))
        .map_err(|error| error.to_string())?;
    let program: Effect<(), Payload, Controlled> = effect_scope! { storage: &scope_storage, execution: &scope_memory.execution,
    body: |scope| effect_map! { program: scope.fork(effect_sync! { body: || (), }), map: |_| (), },
    };
    assert_eq!(
        run(
            program,
            Arc::new(Controlled(ProviderBehavior::Lose)),
            scope_memory.frames.try_clone().map_err(|error| error.to_string())?
        )?,
        Exit::FinalizationFailed(Finalization {
            primary: PrimaryOutcome::Succeeded,
            first: CleanupFailure::ReleaseDefect(Defect::from(LibraryDefect::ScheduledTaskDropped)),
            rest: effect::CleanupFailures::default(),
        })
    );
    Ok(())
}

#[test]
/// Checks that observing a lost driver's defect consumes the scope's obligation to report it.
fn observing_accepted_driver_loss_handles_it_once() -> Result<(), String> {
    let scope_memory = memory().map_err(|error| error.to_string())?;
    let scope_storage = scope_memory
        .construction(|error| Payload(Cell::new(Marker::Capacity(error))))
        .map_err(|error| error.to_string())?;
    let program: Effect<(), Payload, Controlled> = effect_scope! { storage: &scope_storage, execution: &scope_memory.execution,
    body: |scope| {
            effect! {
     bind;
     program: scope.fork(effect_sync! { body: || (), }),
     body: |fiber| {
                effect_map! { program: fiber.await_exit(), map: |exit| {
                    assert_eq!(
                        exit,
                        Exit::Die(Defect::from(LibraryDefect::ScheduledTaskDropped))
                    );
                }, }
            },
     }
        },
    };
    assert_eq!(
        run(
            program,
            Arc::new(Controlled(ProviderBehavior::Lose)),
            scope_memory.frames.try_clone().map_err(|error| error.to_string())?
        )?,
        Exit::Success(())
    );
    Ok(())
}

#[test]
/// Checks that a closed scope rejects a fork before evaluating the child or looking up the provider.
fn late_fork_rejects_before_child_callbacks_or_provider_access() -> Result<(), String> {
    let scope_memory = memory().map_err(|error| error.to_string())?;
    let scope_storage = scope_memory
        .construction(|error| Payload(Cell::new(Marker::Capacity(error))))
        .map_err(|error| error.to_string())?;
    let env = Arc::new(Environment::try_default().map_err(|error| error.to_string())?);
    let started = Arc::new(std::sync::atomic::AtomicBool::new(false));
    let witness = Arc::clone(&started);
    let child: Effect<(), Payload, Environment> =
        effect_sync! { body: move || witness.store(true, std::sync::atomic::Ordering::SeqCst), };
    let program = effect_scope! { storage: &scope_storage, execution: &scope_memory.execution,
    body: move |scope| {
            let child = child.clone();
            effect_map! { program: effect! {
     bind;
     program: scope
                .close(),
     body: move |_| scope.fork(child.clone()),
     }, map: |_| (), }
        },
    };
    assert_eq!(
        run(
            program,
            Arc::clone(&env),
            scope_memory.frames.try_clone().map_err(|error| error.to_string())?
        )?,
        Exit::Die(Defect::from(LibraryDefect::ScopeRegistrationClosed))
    );
    assert!(!started.load(std::sync::atomic::Ordering::SeqCst));
    env.tasks.finish();
    Ok(())
}

#[test]
/// Checks that interruption is observable only after the child's release work completes.
fn interruption_waits_for_child_release_before_observation()
-> Result<(), Box<dyn std::error::Error>> {
    let scope_memory = memory()?;
    let scope_storage = scope_memory
        .construction(|error| Payload(Cell::new(Marker::Capacity(error))))?;
    let releasing = Cancellation::try_new()?;
    let finish = Cancellation::try_new()?;
    let entered = Cancellation::try_new()?;
    let env = Arc::new(Environment::try_default()?);
    let started = entered.try_clone()?;
    let witness = releasing.try_clone()?;
    let gate = finish.try_clone()?;
    let child: Effect<(), Payload, Environment> = effect_resource! {
    ensuring; program: effect_future! { body: move |token| {
            let _ = started.request();
            async move { let _ = token.cancelled().await; }
        }, }, release: { let __dsl_cleanup = effect_future! { body: move |_| {
            let witness = witness.try_clone().ok();
            let gate = gate.try_clone().ok();
            async move {
                if let Some(witness) = witness {
                    let _ = witness.request();
                }
                if let Some(gate) = gate {
                    let _ = gate.cancelled().await;
                }
            }
        }, }; move |_| __dsl_cleanup.clone() },
    };
    let program = effect_scope! { storage: &scope_storage, execution: &scope_memory.execution,
    body: move |scope| {
            let entered = entered.try_clone().ok();
            effect! {
     bind;
     program: scope.fork(child.clone()),
     body: move |fiber| {
                let entered = entered.as_ref().and_then(|token| token.try_clone().ok());
                effect! {
     bind;
     program: effect_future! { body: move |_| {
                    let entered = entered.as_ref().and_then(|token| token.try_clone().ok());
                    async move {
                        if let Some(entered) = entered {
                            let _ = entered.cancelled().await;
                        }
                    }
                }, },
     body: move |()| fiber.interrupt(),
     }
            },
     }
        },
    };
    let (mut driver, observer) =
        scope_owned::owned(&scope_memory.frames, &program, Arc::clone(&env))?;
    drive::until(std::pin::Pin::new(&mut driver), || releasing.is_requested());
    suspension::suspended(std::pin::Pin::new(&mut driver));
    assert!(finish.request());
    block_on(driver);
    assert_eq!(block_on(observer), Exit::Success(Exit::Interrupted));
    env.tasks.finish();
    Ok(())
}

#[test]
/// Checks that a cancelled waiter does not consume a protected failure the scope still owns.
fn cancelled_external_waiter_leaves_protected_failure_for_the_scope_owner()
-> Result<(), Box<dyn std::error::Error>> {
    let scope_memory = memory()?;
    let scope_storage = scope_memory
        .construction(|error| Payload(Cell::new(Marker::Capacity(error))))?;
    let entered = Cancellation::try_new()?;
    let finish_child = Cancellation::try_new()?;
    let finish_body = Cancellation::try_new()?;
    let slot = Arc::new(std::sync::Mutex::new(None));
    let published = Arc::clone(&slot);
    let witness = entered.try_clone()?;
    let child_gate = finish_child.try_clone()?;
    let body_gate = finish_body.try_clone()?;
    let child: Effect<(), Payload, Environment> = effect_uninterruptible! { program: effect_try_future! { body: move |_| {
        let _ = witness.request();
        let gate = child_gate.try_clone().ok();
        async move {
            if let Some(gate) = gate {
                let _ = gate.cancelled().await;
            }
            Err::<(), _>(Payload(Cell::new(Marker::Error)))
        }
    }, on_error: |error| error, }, };
    let env = Arc::new(Environment::try_default()?);
    let program: Effect<(), Payload, Environment> = effect_scope! { storage: &scope_storage, execution: &scope_memory.execution,
    body: move |scope| {
            let published = Arc::clone(&published);
            let body_gate = body_gate.try_clone().ok();
            effect! {
     bind;
     program: scope.fork(child.clone()),
     body: move |fiber| {
                *published
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner) = Some(fiber);
                let gate = body_gate.as_ref().and_then(|token| token.try_clone().ok());
                effect_future! { body: move |_| {
                    let gate = gate.as_ref().and_then(|token| token.try_clone().ok());
                    async move {
                        if let Some(gate) = gate {
                            let _ = gate.cancelled().await;
                        }
                    }
                }, }
            },
     }
        },
    };
    let (mut driver, observer) =
        scope_owned::owned(&scope_memory.frames, &program, Arc::clone(&env))?;
    drive::until(std::pin::Pin::new(&mut driver), || {
        entered.is_requested()
            && slot
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .is_some()
    });
    let fiber = slot
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .take();
    assert!(fiber.is_some());
    if let Some(fiber) = fiber {
        let cancellation = Arc::new(Cancellation::try_new()?);
        let (mut waiter, wait_observer) =
            scope_owned::owned_cancellable(
                &scope_memory.frames,
                &fiber.await_exit(),
                Arc::clone(&cancellation),
            )?;
        suspension::suspended(std::pin::Pin::new(&mut waiter));
        assert!(cancellation.request());
        block_on(waiter);
        assert_eq!(block_on(wait_observer), Exit::Interrupted);
    }
    assert!(finish_child.request());
    assert!(finish_body.request());
    block_on(driver);
    assert_eq!(
        block_on(observer),
        Exit::FinalizationFailed(Finalization {
            primary: PrimaryOutcome::Succeeded,
            first: CleanupFailure::ReleaseFailure(Payload(Cell::new(Marker::Error))),
            rest: effect::CleanupFailures::default(),
        })
    );
    env.tasks.finish();
    Ok(())
}

#[test]
/// Checks that provider lookup panic and pre-cancellation settle without starting user callbacks.
fn provider_getter_panic_and_pre_cancel_are_owned_without_starting_user_work() -> Result<(), String>
{
    struct Panicking {
        cancellation: Cancellation,
        called: std::sync::atomic::AtomicBool,
    }
    impl HasTaskSpawner for Panicking {
        type Tasks = tasks::Threads;
        fn task_spawner(&self) -> &tasks::Threads {
            self.called.store(true, std::sync::atomic::Ordering::SeqCst);
            std::panic::resume_unwind(Box::new("intentional provider access panic"))
        }
    }
    impl effect::HasCancellation for Panicking {
        fn cancellation(&self) -> &Cancellation {
            &self.cancellation
        }
    }
    let scope_memory = memory().map_err(|error| error.to_string())?;
    let scope_storage = scope_memory
        .construction(|error| Payload(Cell::new(Marker::Capacity(error))))
        .map_err(|error| error.to_string())?;
    let started = Arc::new(std::sync::atomic::AtomicBool::new(false));
    let witness = Arc::clone(&started);
    let program: Effect<(), Payload, Panicking> = effect_scope! { storage: &scope_storage, execution: &scope_memory.execution,
    body: move |scope| {
            let witness = Arc::clone(&witness);
            effect_map! { program: scope
                .fork(effect_sync! { body: move || {
                    witness.store(true, std::sync::atomic::Ordering::SeqCst);
                }, }), map: |_| (), }
        },
    };
    let env = Arc::new(Panicking {
        cancellation: Cancellation::try_new().map_err(|error| error.to_string())?,
        called: std::sync::atomic::AtomicBool::new(false),
    });
    assert!(
        matches!(run(program.clone(), Arc::clone(&env), scope_memory.frames.try_clone().map_err(|error| error.to_string())?)?, Exit::Die(ref defect) if defect.kind() == DefectKind::CallbackPanic)
    );
    assert!(env.called.swap(false, std::sync::atomic::Ordering::SeqCst));
    assert!(!started.load(std::sync::atomic::Ordering::SeqCst));
    assert!(env.cancellation.request());
    assert_eq!(
        block_on(program.run_cancellable_with_frames(
            Arc::clone(&env),
            scope_memory.frames.try_clone().map_err(|error| error.to_string())?
        )),
        Exit::Interrupted
    );
    assert!(!env.called.load(std::sync::atomic::Ordering::SeqCst));
    assert!(!started.load(std::sync::atomic::Ordering::SeqCst));
    Ok(())
}

#[test]
/// Checks that a panic in a shared inspection does not consume the stored result.
fn shared_inspection_panic_leaves_data_available_to_later_inspections() -> Result<(), String> {
    let scope_memory = memory().map_err(|error| error.to_string())?;
    let scope_storage = scope_memory
        .construction(|error| Payload(Cell::new(Marker::Capacity(error))))
        .map_err(|error| error.to_string())?;
    let env = Arc::new(Environment::try_default().map_err(|error| error.to_string())?);
    let program: Effect<(), Payload, Environment> = effect_scope! { storage: &scope_storage, execution: &scope_memory.execution,
    body: |scope| {
            effect! {
     bind;
     program: scope.fork(effect_sync! { body: || Payload(Cell::new(Marker::Value)), }),
     body: |fiber| {
                effect_map! { program: fiber.await_exit_shared(), map: |view| {
                    let failure = view.with::<()>(|_| std::panic::resume_unwind(Box::new("intentional inspection panic")));
                    assert!(matches!(failure, Err(ref defect) if defect.kind() == DefectKind::CallbackPanic));
                    assert_eq!(view.with(|exit| matches!(exit, Exit::Success(value) if value.0.get() == Marker::Value)), Ok(true));
                }, }
            },
     }
        },
    };
    assert_eq!(
        run(
            program,
            Arc::clone(&env),
            scope_memory.frames.try_clone().map_err(|error| error.to_string())?
        )?,
        Exit::Success(())
    );
    env.tasks.finish();
    Ok(())
}
