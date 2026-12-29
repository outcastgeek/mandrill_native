use super::*;
use crate::internal::destruction::MetadataLock;
use crate::internal::runtime::{self, Finish, Step};
use crate::internal::runtime_storage::{Consume, FutureReservation, Once};
use crate::memory::{
    Bytes, FramePool, MemoryError, MemoryPlan, Partition, RegionId, RunFrames, RuntimeFrame,
};
use crate::{
    Effect, EffectConstruction, Exit, LibraryDefect, PreparedCleanupConfig, PreparedCleanupPool,
    PreparedScopeLimits, PreparedScopeOwner, ScopeCloseStatus,
};
use std::alloc::Layout;
use std::cell::Cell;
use std::future::Future;
use std::pin::{Pin, pin};
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::task::{Context, Poll, Waker};
/// Shared observation trace used to assert finalizer registration and cleanup order.
static ORDER: AtomicUsize = AtomicUsize::new(0);
#[derive(Debug)]
/// Test error separating capacity refusal from an application cleanup failure.
enum Failure {
    /// Physical storage or retained-owner admission refused before the protected business operation.
    Memory(/** Owned payload whose lifetime is retained by this variant or adapter. */ MemoryError),
    /// Fixture application error returned by a cleanup callback.
    Release(/** Owned payload whose lifetime is retained by this variant or adapter. */ Cell<u8>),
}
/// Records one release-order observation in the shared test trace.
fn note(id: usize) {
    ORDER.store(ORDER.load(Ordering::Relaxed) * 10 + id, Ordering::Relaxed);
}
/// One-shot finalizer fixture recording release order and selected failures.
struct Action(/** Owned payload whose lifetime is retained by this variant or adapter. */ usize);
impl Consume<Finish<(), Failure>, Step> for Action {
    /// Consumes this one-shot transition and transfers its admitted captures into the next cleanup or terminal step.
    fn consume(self, finish: Finish<(), Failure>) -> Step {
        note(self.0);
        finish.call(Exit::Success(())).unwrap_or(Step::Done)
    }
}
/// Terminal fixture retaining callback storage until its cleanup continuation completes.
struct FinishAction {
    /// Consumed callback frame kept alive through the terminal continuation or abandonment.
    _retained: Option<RuntimeFrame>,
}
impl Consume<Exit<(), Failure>, Step> for FinishAction {
    /// Consumes this one-shot transition and transfers its admitted captures into the next cleanup or terminal step.
    fn consume(self, outcome: Exit<(), Failure>) -> Step {
        assert!(matches!(outcome, Exit::Success(())));
        Step::Done
    }
}
/// Test future that yields once before allowing cleanup settlement.
struct Deferred {
    /// Whether the test future has already yielded its first pending poll.
    yielded: bool,
}
impl Future for Deferred {
    /// Terminal `Exit<(), Failure>` value produced when this future becomes ready.
    type Output = Exit<(), Failure>;
    /// Polls the retained future or close observation without replacing its physical reservation.
    fn poll(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Self::Output> {
        let this = self.get_mut();
        if !this.yielded {
            this.yielded = true;
            cx.waker().wake_by_ref();
            return Poll::Pending;
        }
        note(2);
        Poll::Ready(Exit::Fail(Failure::Release(Cell::new(15))))
    }
}
/// One-shot fixture starting the deferred cleanup future.
struct DeferredAction(
    /** Owned payload whose lifetime is retained by this variant or adapter. */
    FutureReservation<Deferred, (), Failure>,
);
impl Consume<Finish<(), Failure>, Step> for DeferredAction {
    /// Consumes this one-shot transition and transfers its admitted captures into the next cleanup or terminal step.
    fn consume(self, finish: Finish<(), Failure>) -> Step {
        self.0.start(|| Deferred { yielded: false }, finish)
    }
}
/// Creates the test's one-shot release action with its selected failure behavior.
fn action(
    frames: &FramePool<'static>,
    id: usize,
    tag: usize,
) -> Result<crate::scope::Registered<Failure>, MemoryError> {
    let mut action = crate::scope::Registered::from_prepared(frames.reserve()?, Action(id));
    action.set_retirement_tag(tag);
    Ok(action)
}
/// Polls the contract-check interpreter until its expected terminal step is reached.
fn drive<A: Send + 'static>(
    program: &Effect<A, Failure, ()>,
    frames: &RunFrames,
    environment: &Arc<()>,
) -> Result<Exit<A, Failure>, Box<dyn std::error::Error>> {
    let mut future =
        pin!(program.run_with_frames(Arc::clone(environment), frames.try_clone()?));
    for _ in 0..4096 {
        if let Poll::Ready(outcome) = future
            .as_mut()
            .poll(&mut Context::from_waker(Waker::noop()))
        {
            return Ok(outcome);
        }
    }
    Err("scope regression exceeded cooperative poll bound".into())
}
/// Extracts the canonical cleanup outcome for assertions without changing registration order.
fn canonical(
    owner: PreparedScopeOwner<Failure>,
    storage: &EffectConstruction<(), Failure>,
) -> Effect<(), Failure, ()> {
    let pending = MetadataLock::new(Some(owner));
    crate::effect_future! {exit_with_context;storage:storage,body:move|_,native:crate::NativeContext| {
        let owner=pending.lock().take();
        async move {
            let context=match native.into_admitted(){Ok(context)=>context,Err(error)=>return Exit::Fail(Failure::Memory(error))};
            let Some(owner)=owner else {return Exit::Die(LibraryDefect::FutureFactoryConsumed.into())};
            let prepare=(|| {
                let pool=context.frames().ok_or(MemoryError::MissingRuntimeStorage)?;
                let terminal=runtime::PreparedNestedReservation::<(),Failure>::reserve(pool)?;
                let protected=context.try_protected()?;
                let close=owner.reserve_close_ordinary::<()>(pool,&protected)?;
                Ok::<_,MemoryError>((terminal,close))
            })();
            let (terminal,close)=match prepare{Ok(prepared)=>prepared,Err(error)=>return Exit::Fail(Failure::Memory(error))};
            runtime::evaluate_raw_reserved(&context,terminal,|finish|close.dispatch(Exit::Success(()),runtime::prepared_graph::Continuation(finish)).0).await
        }
    },}
}
/// Fixture pools retained across prepared scope retirement checks.
struct PreparedFixture {
    /// Sealed memory backing kept alive for the test duration.
    memory: crate::memory::Memory<'static>,
    /// Frame pool supplying recipe construction storage.
    recipes: FramePool<'static>,
    /// Frame pool supplying runtime work frames.
    work: FramePool<'static>,
    /// Frame pool supplying finalizer callback frames.
    callbacks: FramePool<'static>,
    /// Cleanup configuration shared by scopes in this fixture.
    cleanup: PreparedCleanupConfig<Failure>,
    /// Run frames shared across test executions.
    frames: RunFrames,
    /// Prepared scope pool with capacity one.
    pool: crate::PreparedScopePool<Failure>,
    /// Effect construction handle backed by `recipes`.
    storage: EffectConstruction<(), Failure>,
}
/// Builds a prepared scope fixture for retirement and generation tests.
fn prepare_fixture() -> Result<PreparedFixture, MemoryError> {
    /// Region identifier used by the fixture's explicitly provisioned memory.
    const REGION: RegionId = RegionId(184);
    let bytes = Bytes::new(16 * 1024 * 1024);
    let memory = MemoryPlan::new(
        bytes,
        &[Partition {
            id: REGION,
            capacity: bytes,
        }],
    )?
    .metadata(REGION)?
    .alignment(64)?
    .prepare()?;
    let layout = Layout::from_size_align(32768, 64).map_err(|_| MemoryError::InvalidLayout)?;
    let recipes = memory.frames(REGION, 64, layout)?;
    let work = memory.frames(REGION, 160, layout)?;
    let cleanup_work = memory.frames(REGION, 48, layout)?;
    let frames = RunFrames::new(work.try_clone()?, cleanup_work.try_clone()?)?
        .with_cancellation(&memory, REGION, 8, 8)?;
    let callbacks = memory.frames(REGION, 24, layout)?;
    let cleanup = PreparedCleanupConfig::new(
        PreparedCleanupPool::<Failure>::prepare(&memory, REGION, 16, 8)?,
        memory.frames(REGION, 16, PreparedCleanupPool::<Failure>::frame_layout())?,
    );
    let pool = crate::effect_scope! {prepare_pool;memory:&memory,metadata:REGION,scopes:1,
    limits:PreparedScopeLimits{finalizers:4,segments:1},callbacks:callbacks.try_clone()?,cleanup:cleanup.try_clone()?,}?;
    let storage: EffectConstruction<(), Failure> =
        crate::effect! {construction;pool:&recipes,on_capacity:Failure::Memory,}?;
    let memory = memory.seal();
    Ok(PreparedFixture {
        memory,
        recipes,
        work,
        callbacks,
        cleanup,
        frames,
        pool,
        storage,
    })
}
/// Checks that two concurrent closes join one deferred drain without allocating.
fn check_concurrent_close(
    fixture: &PreparedFixture,
    scope: &crate::Scope<Failure>,
    environment: &Arc<()>,
) -> Result<(), Box<dyn std::error::Error>> {
    let first = scope.close::<()>();
    let second = scope.close::<()>();
    let (outcomes, allocations) = crate::telemetry::counted_test_allocations(|| {
        let mut first = pin!(first.run_with_frames(
            Arc::clone(environment),
            fixture.frames.try_clone()?,
        ));
        let mut second = pin!(second.run_with_frames(
            Arc::clone(environment),
            fixture.frames.try_clone()?,
        ));
        let mut a = None;
        let mut b = None;
        for _ in 0..4096 {
            if a.is_none()
                && let Poll::Ready(outcome) =
                    first.as_mut().poll(&mut Context::from_waker(Waker::noop()))
            {
                a = Some(outcome);
            }
            if b.is_none()
                && let Poll::Ready(outcome) = second
                    .as_mut()
                    .poll(&mut Context::from_waker(Waker::noop()))
            {
                b = Some(outcome);
            }
            if a.is_some() && b.is_some() {
                return Ok::<_, MemoryError>((a, b));
            }
        }
        Err(MemoryError::Busy)
    });
    let outcomes = outcomes?;
    assert_eq!(allocations, 0);
    assert!(matches!(
        outcomes,
        (
            Some(Exit::Success(ScopeCloseStatus::Failed)),
            Some(Exit::Success(ScopeCloseStatus::Failed))
        )
    ));
    drop(first);
    drop(second);
    Ok(())
}
/// Checks that a stale weak retirement cannot remove a reused generation's tag.
fn check_stale_retirement(
    fixture: &PreparedFixture,
    stale: crate::scope::UnitRetirement<Failure>,
    environment: &Arc<()>,
) -> Result<(), Box<dyn std::error::Error>> {
    let owner = fixture.pool.checkout()?;
    let prepared = owner.handle()?;
    let scope = crate::effect_scope! {from_prepared;scope:prepared.try_clone()?,storage:&fixture.storage,}?;
    scope
        .try_register(action(&fixture.callbacks, 4, 2)?)
        .map_err(|_| MemoryError::NoSlot)?;
    stale.retire();
    assert_eq!(
        scope.inner.state.lock().finalizers.len(),
        1,
        "stale weak retirement removed the reused generation's tag"
    );
    assert!(matches!(
        drive(&scope.close(), &fixture.frames, environment)?,
        Exit::Success(ScopeCloseStatus::Clean)
    ));
    assert!(matches!(
        drive(&canonical(owner, &fixture.storage), &fixture.frames, environment)?,
        Exit::Success(())
    ));
    drop(scope);
    drop(prepared);
    assert_eq!(fixture.pool.active(), 0);
    assert_eq!(ORDER.load(Ordering::Relaxed), 324);
    Ok(())
}
/// Checks that a pending native promise reserves sequence headroom as well as a slot.
fn check_sequence_headroom(
    fixture: &PreparedFixture,
    environment: &Arc<()>,
) -> Result<(), Box<dyn std::error::Error>> {
    let owner = fixture.pool.checkout()?;
    let prepared = owner.handle()?;
    let scope = crate::effect_scope! {from_prepared;scope:prepared.try_clone()?,storage:&fixture.storage,}?;
    {
        let mut scope_state = scope.inner.state.lock();
        let FinalizerBatch::Prepared(batch) = &mut scope_state.finalizers else {
            return Err("expected regional batch".into());
        };
        batch.next_sequence = usize::MAX - 1;
        drop(scope_state);
    }
    let promise = prepared.reserve_entry_preflight()?;
    let rejected = scope.try_register(action(&fixture.callbacks, 9, 9)?);
    assert!(rejected.is_err());
    drop(rejected);
    let acquired = Arc::new(AtomicUsize::new(0));
    let observed = Arc::clone(&acquired);
    let attempt = crate::effect_scope_acquire! {future;storage:&fixture.storage,cleanup:&fixture.cleanup,scope:&scope,
    acquire:crate::effect_sync!{storage:&fixture.storage,body:move||{observed.fetch_add(1,Ordering::Relaxed);},},
    release:|(),_,_,_|std::future::ready(Exit::Success(())),};
    assert!(matches!(
        drive(&attempt, &fixture.frames, environment)?,
        Exit::Fail(Failure::Memory(MemoryError::NoSlot))
    ));
    assert_eq!(acquired.load(Ordering::Relaxed), 0);
    promise
        .commit_prepared(action(&fixture.callbacks, 5, 5)?)
        .map_err(|_| MemoryError::NoSlot)?;
    assert!(matches!(
        prepared.reserve_entry_preflight(),
        Err(MemoryError::NoSlot)
    ));
    assert!(matches!(
        drive(&scope.close(), &fixture.frames, environment)?,
        Exit::Success(ScopeCloseStatus::Clean)
    ));
    assert!(matches!(
        drive(&canonical(owner, &fixture.storage), &fixture.frames, environment)?,
        Exit::Success(())
    ));
    drop(scope);
    drop(prepared);
    Ok(())
}
#[test]
/// Verifies prepared retirement preserves checkpoint sequence generation and canonical error.
fn prepared_retirement_preserves_checkpoint_sequence_generation_and_canonical_error()
-> Result<(), Box<dyn std::error::Error>> {
    let fixture = prepare_fixture()?;
    let _ = &fixture.memory;
    let _ = &fixture.recipes;
    let environment = Arc::new(());
    ORDER.store(0, Ordering::Relaxed);
    let owner = fixture.pool.checkout()?;
    let prepared = owner.handle()?;
    let scope = crate::effect_scope! {from_prepared;scope:prepared.try_clone()?,storage:&fixture.storage,}?;
    scope
        .try_register(action(&fixture.callbacks, 1, 1)?)
        .map_err(|_| MemoryError::NoSlot)?;
    let mut delayed = crate::scope::Registered::from_prepared(
        fixture.callbacks.reserve()?,
        DeferredAction(FutureReservation::reserve(&fixture.work)?),
    );
    delayed.set_retirement_tag(2);
    scope
        .try_register(delayed)
        .map_err(|_| MemoryError::NoSlot)?;
    let checkpoint = prepared.checkpoint()?;
    let stale = scope.unit_retirement(2)?;
    scope.unit_retirement(1)?.retire();
    scope
        .try_register(action(&fixture.callbacks, 3, 3)?)
        .map_err(|_| MemoryError::NoSlot)?;
    let mut suffix = checkpoint.take_suffix().map_err(|_| MemoryError::Closed)?;
    assert_eq!(
        suffix.len(),
        1,
        "retiring A shifted the B/C checkpoint boundary"
    );
    let finish = fixture.work.reserve::<FinishAction>()?;
    let step = suffix
        .pop()
        .ok_or(MemoryError::NoSlot)?
        .execute_prepared_with(|retained| {
            Once::prepared(
                finish,
                FinishAction {
                    _retained: retained,
                },
            )
        });
    assert!(matches!(step, Step::Done));
    drop(suffix);
    assert_eq!(ORDER.load(Ordering::Relaxed), 3);
    assert_eq!(scope.inner.state.lock().finalizers.len(), 1);
    check_concurrent_close(&fixture, &scope, &environment)?;
    assert_eq!(ORDER.load(Ordering::Relaxed), 32);
    let outcome = drive(&canonical(owner, &fixture.storage), &fixture.frames, &environment)?;
    assert!(
        matches!(outcome,Exit::FinalizationFailed(details) if matches!(&details.first,crate::CleanupFailure::ReleaseFailure(Failure::Release(value)) if value.get()==15)&&details.rest.is_empty())
    );
    drop(scope);
    drop(prepared);
    assert_eq!(fixture.pool.active(), 0);
    check_stale_retirement(&fixture, stale, &environment)?;
    check_sequence_headroom(&fixture, &environment)?;
    assert_eq!(ORDER.load(Ordering::Relaxed), 3245);
    assert_eq!(fixture.pool.active(), 0);
    assert_eq!(fixture.work.active(), 0);
    assert_eq!(fixture.callbacks.active(), 0);
    Ok(())
}
