#[path = "support/stream_memory.rs"]
mod stream_memory;
use effect::*;
use futures_executor::block_on;
use std::sync::{
    Arc, Mutex,
    atomic::{AtomicUsize, Ordering},
};
#[path = "support/drive.rs"]
mod drive;
/// Creates a resource whose release records its index in the shared trace.
fn resource(index: usize, releases: Arc<Mutex<Vec<usize>>>) -> ResourceBinding<usize, (), ()> {
    effect_resource! { binding; acquire: effect_sync! { body: move || index, }, release: move |index, _| {
        let releases = Arc::clone(&releases);
        effect_resource! { release_sync; body: move || {
            releases
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .push(index);
        }, }
    }, }
}

#[test]
/// Checks that branch selection observes the value returned by the preceding effect bind.
fn direct_branch_input_binds_before_selecting_a_continuation() {
    let calls = Arc::new(AtomicUsize::new(0));
    let observed = calls.clone();
    let select: Effect<u8, &'static str> = effect_sync! { body: move || {
        calls.fetch_add(1, Ordering::SeqCst);
        4
    }, };
    let program: Effect<u8, &'static str> = effect! {
        let select = select.clone();
        match select? {
            value if value == 4 => {
                let condition: Effect<bool, &'static str> = effect_sync! { body: || true, };
                if condition? {
                    effect_sync! { once; body: move || value + 1, }?
                } else {
                    effect_sync! { body: || std::panic::resume_unwind(Box::new("unchosen condition branch")), }?
                }
            }
            _ => effect_sync! { body: || std::panic::resume_unwind(Box::new("unchosen match arm")), }?,
        }
    };
    assert_eq!(observed.load(Ordering::SeqCst), 0);
    assert_eq!(block_on(program.run(Arc::new(()))), Exit::Success(5));
    assert_eq!(observed.load(Ordering::SeqCst), 1);

    let refused: Effect<u8, &'static str> = effect! {
        let input: Effect<u8, &'static str> = effect_fail! { error: "input", };
        match input? {
            _ => effect_sync! { body: || std::panic::resume_unwind(Box::new("refused input entered a branch")), }?,
        }
    };
    assert_eq!(block_on(refused.run(Arc::new(()))), Exit::Fail("input"));
}

#[test]
/// Checks that grouped execution releases lexical resources before continuing the outer bind.
fn grouped_program_releases_lexical_resources_before_outer_bind() {
    let releases = Arc::new(Mutex::new(Vec::new()));
    let observed = releases.clone();
    let program: Effect<usize, ()> = effect! {
        let releases = releases.clone();
        let grouped_releases = releases.clone();
        let value = {
            let handle = resource(11, grouped_releases)?;
            effect_sync! { once; body: move || {
                assert_eq!(handle.with(|value| *value), Err(Defect::from(LibraryDefect::ResourceScopeEnded)));
                7
            }, }
        }?;
        assert_eq!(
            releases
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .as_slice(),
            &[11]
        );
        value
    };
    assert!(
        observed
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .is_empty()
    );
    assert_eq!(block_on(program.run(Arc::new(()))), Exit::Success(7));
    assert_eq!(
        observed
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .as_slice(),
        &[11]
    );
}

#[test]
/// Checks that continuing or breaking a loop waits for releases in the scopes being exited.
fn loop_continue_and_labelled_break_await_each_lexical_release()
-> Result<(), effect::memory::MemoryError> {
    let scope_memory = stream_memory::StreamMemory::<(), ()>::prepare(
        std::num::NonZeroUsize::MIN,
        PreparedScopeLimits {
            finalizers: 8,
            segments: 8,
        },
    )?;
    let storage = scope_memory.construction(|_| ())?;
    let stream_memory::StreamMemory {
        scopes, ..
    } = &scope_memory;
    let releases = Arc::new(Mutex::new(Vec::new()));
    let observed = Arc::clone(&releases);
    let program: Effect<(), ()> = effect! { storage: &storage; scopes: scopes;
        let releases = Arc::clone(&releases);
        'outer: for index in 0..3 {
            let _outer = resource(index, Arc::clone(&releases))?;
            if index == 0 { continue; }
            loop {
                let _inner = resource(10, Arc::clone(&releases))?;
                break 'outer;
            }
        }
        assert_eq!(releases.lock().unwrap_or_else(std::sync::PoisonError::into_inner).as_slice(), &[0,10,1]);
    };
    assert_eq!(
        block_on(program.run_with_frames(Arc::new(()), scope_memory.frames.try_clone()?)),
        Exit::Success(())
    );
    assert_eq!(
        observed
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .as_slice(),
        &[0, 10, 1]
    );
    Ok(())
}
#[test]
/// Checks that nested returns, pattern exits, and mutations of non-cloneable state follow Rust control flow.
fn nested_returns_let_else_branch_mutation_and_nonclone_state_follow_rust_flow()
-> Result<(), effect::memory::MemoryError> {
    struct Owned(String);
    let scope_memory = stream_memory::StreamMemory::<(), ()>::prepare(
        std::num::NonZeroUsize::MIN,
        PreparedScopeLimits {
            finalizers: 8,
            segments: 8,
        },
    )?;
    let storage = scope_memory.construction(|_| ())?;
    let stream_memory::StreamMemory {
        scopes, ..
    } = &scope_memory;
    let program: Effect<String, ()> = effect! { storage: &storage; scopes: scopes;
        let mut owned = Owned(String::new());
        for index in 0..3 {
            let value = effect_sync! { body: move || if index == 2 { None } else { Some(index) }, }?;
            let Some(value) = value else { return owned.0; };
            if value == 0 { owned.0.push('a'); } else { owned.0.push('b'); }
        }
        owned.0
    };
    for _ in 0..2 {
        assert_eq!(
            block_on(program.run_with_frames(Arc::new(()), scope_memory.frames.try_clone()?)),
            Exit::Success(String::from("ab"))
        );
    }
    Ok(())
}
#[test]
/// Checks that returning retains the expected primary exit and each release failure.
fn return_keeps_expected_primary_and_all_release_failures()
-> Result<(), effect::memory::MemoryError> {
    let scope_memory = stream_memory::StreamMemory::<(), usize>::prepare(
        std::num::NonZeroUsize::MIN,
        PreparedScopeLimits {
            finalizers: 8,
            segments: 8,
        },
    )?;
    let storage = scope_memory.construction(|_| usize::MAX)?;
    let stream_memory::StreamMemory {
        scopes, ..
    } = &scope_memory;
    let program: Effect<(), usize> = effect! { storage: &storage; scopes: scopes;
        for index in 0..2 {
            let _resource = effect_resource! { binding; acquire: effect_sync! { body: move || index, }, release: |index,_| effect_resource! { release_try_sync; body: move || Err(index), }, }?;
            if index == 0 { effect_try_sync! { body: { let __dsl_error = || 99; move || Err(__dsl_error()) }, on_error: ::core::convert::identity, }?; }
        }
    };
    assert_eq!(
        block_on(program.run_with_frames(Arc::new(()), scope_memory.frames.try_clone()?)),
        Exit::FinalizationFailed(Finalization {
            primary: PrimaryOutcome::Failed(99),
            first: CleanupFailure::ReleaseFailure(0),
            rest: effect::CleanupFailures::default()
        })
    );
    Ok(())
}
#[test]
/// Checks that pure macro loops cooperate and observe cancellation through the scheduler.
fn pure_macro_loops_cooperate_and_observe_cancellation_without_a_magic_batch()
-> Result<(), Box<dyn std::error::Error>> {
    let scope_memory = stream_memory::StreamMemory::<(), ()>::prepare(
        std::num::NonZeroUsize::MIN,
        PreparedScopeLimits {
            finalizers: 8,
            segments: 8,
        },
    )?;
    let storage = scope_memory.construction(|_| ())?;
    let stream_memory::StreamMemory {
        scopes, ..
    } = &scope_memory;
    let count = Arc::new(AtomicUsize::new(0));
    let observed = Arc::clone(&count);
    let env = Arc::new(Cancellation::try_new()?);
    let program: Effect<(), (), Cancellation> = effect! { storage: &storage; scopes: scopes;
        let count = Arc::clone(&count);
        loop { count.fetch_add(1,Ordering::SeqCst); }
    };
    let mut run =
        Box::pin(program.run_cancellable_with_frames(
            Arc::clone(&env),
            scope_memory.frames.try_clone()?,
        ));
    drive::until(run.as_mut(), || observed.load(Ordering::SeqCst) > 0);
    assert!(env.request());
    assert_eq!(block_on(run), Exit::Interrupted);
    Ok(())
}

/// Native bodies remain delayed; once input ownership and Result propagation stay native.
#[test]
fn named_native_roles_preserve_delayed_once_ownership() {
    struct Owned(String);
    let calls = Arc::new(AtomicUsize::new(0));
    let observed = Arc::clone(&calls);
    let input = Owned(String::from("Maya"));
    let program: Effect<String, &'static str> = effect_try_sync! {
        once;
        body {
            observed.fetch_add(1, Ordering::SeqCst);
            Ok(input.0)
        },
    };
    assert_eq!(calls.load(Ordering::SeqCst), 0);
    assert_eq!(
        block_on(program.run(Arc::new(()))),
        Exit::Success(String::from("Maya"))
    );
    assert_eq!(calls.load(Ordering::SeqCst), 1);
    assert!(matches!(block_on(program.run(Arc::new(()))), Exit::Die(_)));
    assert_eq!(calls.load(Ordering::SeqCst), 1);
}

/// Primary-aware release inspects a borrow then retains owned cleanup failures in order.
#[test]
fn named_resource_factory_retains_primary_and_cleanup() {
    let inspected = Arc::new(AtomicUsize::new(0));
    let observed = Arc::clone(&inspected);
    let program: Effect<(), usize> = effect_resource! {
        acquire: effect_sync! { once; body { String::from("104") } },
        body: |_| effect_try_sync! { body: || Err::<(), usize>(7usize), on_error: ::core::convert::identity, },
        release |ticket: String, primary| {
            assert!(matches!(primary, PrimaryOutcomeRef::Failed(&7)));
            observed.fetch_add(1, Ordering::SeqCst);
            effect_try_sync! { once; body { drop(ticket); Err(9usize) }, }
        },
    };
    assert_eq!(inspected.load(Ordering::SeqCst), 0);
    assert_eq!(
        block_on(program.run(Arc::new(()))),
        Exit::FinalizationFailed(Finalization {
            primary: PrimaryOutcome::Failed(7),
            first: CleanupFailure::ReleaseFailure(9),
            rest: effect::CleanupFailures::default(),
        })
    );
    assert_eq!(inspected.load(Ordering::SeqCst), 1);
}

/// Mapping a stream's error channel maps retained cleanup without copying the primary.
#[test]
fn named_stream_mapping_retains_cleanup_owner() -> Result<(), Box<dyn std::error::Error>> {
    let opened = Arc::new(AtomicUsize::new(0));
    let opening = opened.clone();
    let released = Arc::new(AtomicUsize::new(0));
    let observed = Arc::clone(&released);
    let source: Stream<usize, usize, ()> = stream! {
        pull: effect_sync! { body { opening.fetch_add(1, Ordering::SeqCst); String::from("104") } },
        read: |_| effect_try_sync! { body: || Err::<Chunk<usize>, usize>(7usize), on_error: ::core::convert::identity, },
        release: move |ticket: String| {
            let observed = observed.clone();
            effect_try_sync! { once; body: move || {
                drop(ticket);
                observed.fetch_add(1, Ordering::SeqCst);
                Err::<(), usize>(9)
            }, }
        },
    };
    assert_eq!(released.load(Ordering::SeqCst), 0);
    let memory = stream_memory::StreamMemory::prepare(
        std::num::NonZeroUsize::MIN,
        effect::PreparedScopeLimits {
            finalizers: 1,
            segments: 0,
        },
    )?;
    let storage = memory.construction(|_| String::from("stream storage refused"))?;
    let source_memory = stream_memory::StreamMemory::<usize, usize>::prepare(
        std::num::NonZeroUsize::MIN,
        effect::PreparedScopeLimits {
            finalizers: 1,
            segments: 0,
        },
    )?;
    let source_storage = source_memory.construction(|_| usize::MAX)?;
    let stream_memory::StreamMemory {
        scopes: memory_scopes,
        ..
    } = &memory;
    let stream_memory::StreamMemory {
        scopes: source_scopes,
        ..
    } = &source_memory;
    let mapped = stream! { stream: source, storage: &source_storage, target: &storage, execution: &source_memory.execution,
    map_error |error| { format!("ticket-{error}") }, };
    let collected = mapped.run_collect(&storage, &memory.execution, &memory.output, None);
    let held_child = source_scopes.checkout()?;
    assert_eq!(source_scopes.active(), 1);
    let refused =
        block_on(collected.run_with_frames(Arc::new(()), memory.frames.try_clone()?))
            .into_failure::<()>()
            .map(drop);
    assert!(
        matches!(refused, Err(Exit::Fail(ref error)) if error == "stream storage refused"),
        "child admission outcome: {refused:?}"
    );
    assert_eq!(
        opened.load(Ordering::SeqCst),
        0,
        "source acquired before child scope admission"
    );
    assert_eq!(released.load(Ordering::SeqCst), 0);
    assert_eq!(
        memory_scopes.active(),
        0,
        "refused child retained its parent"
    );
    drop(held_child);
    assert_eq!(source_scopes.active(), 0);
    let actual = block_on(collected.run_with_frames(Arc::new(()), memory.frames.try_clone()?));
    let Exit::FinalizationFailed(actual) = actual else {
        return Err("expected mapped primary and cleanup failure".into());
    };
    assert_eq!(
        actual,
        Finalization {
            primary: PrimaryOutcome::Failed(String::from("ticket-7")),
            first: CleanupFailure::ReleaseFailure(String::from("ticket-9")),
            rest: effect::CleanupFailures::default(),
        }
    );
    assert_eq!(released.load(Ordering::SeqCst), 1);
    assert_eq!(opened.load(Ordering::SeqCst), 1);
    assert_eq!(source_scopes.active(), 0);
    assert_eq!(memory_scopes.active(), 0);
    Ok(())
}
