#![cfg(test)]
use super::*;
use crate::memory::{Bytes, MemoryPlan, Partition, RunFrames};
use crate::{
    Cancellation, Effect, HasCancellation, PanicMessageOverflow, PreparedCancellationPool,
    PreparedCleanupPool, PreparedPanicConfig, PreparedScopeLimits,
};
use std::cell::Cell;
use std::marker::PhantomPinned;
use std::pin::pin;
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::task::Waker;

/// Number of invocations that actually enter the suspended-body factory.
static FACTORIES: AtomicUsize = AtomicUsize::new(0);
/// Number of pinned body locals destroyed.
static LOCALS: AtomicUsize = AtomicUsize::new(0);
/// Number of emitted items destroyed.
static ITEMS: AtomicUsize = AtomicUsize::new(0);
/// Decimal digits recording the order of destructor events.
static ORDER: AtomicUsize = AtomicUsize::new(0);
/// Number of user error payloads destroyed.
static ERROR_DROPS: AtomicUsize = AtomicUsize::new(0);
#[derive(Debug)]
/// Fixture error distinguishing regional capacity failures from owned user failures.
enum Error {
    /// Capacity failure routed through the selected mapper.
    Memory(/** The underlying refusal from regional memory. */ MemoryError),
    /// Owned user failure that exposes destruction without a clone.
    User(/** Marker used to identify the user error. */ Cell<usize>),
}
impl Drop for Error {
    /// Counts the retirement of user failure payloads.
    fn drop(&mut self) {
        if matches!(self, Self::User(_)) {
            ERROR_DROPS.fetch_add(1, Ordering::Relaxed);
        }
    }
}
/// Preserves the exact capacity refusal as the fixture's typed failure.
fn capacity(error: MemoryError) -> Error {
    Error::Memory(error)
}
/// Move-only emitted item whose destruction is observable.
struct Item(/** Item value asserted after a pull returns it. */ Cell<usize>); // Send, deliberately neither Clone nor Sync.
impl Drop for Item {
    /// Records final destruction of the emitted item.
    fn drop(&mut self) {
        ITEMS.fetch_add(1, Ordering::Relaxed);
    }
}
/// Pinned body local that checks emission state remains accessible on destruction.
struct Local {
    /// Regional emission owner retained to probe its metadata gate.
    probe: Emission<Item>,
    /// Nonzero ordering marker to publish when this local is destroyed.
    event: usize,
    /// Keeps the local pinned across suspensions between emitted values.
    _pin: PhantomPinned,
}
impl Drop for Local {
    /// Verifies destruction runs outside the emission gate and records local retirement.
    fn drop(&mut self) {
        // This reenters the real emission gate. Local destruction must occur
        // outside it, including abandonment of a suspended producer.
        let probe = self.probe.value().slot.try_lock();
        assert!(probe.is_some(), "local dropped under emission gate");
        drop(probe);
        LOCALS.fetch_add(1, Ordering::Relaxed);
        if self.event != 0 {
            note(self.event);
        }
    }
}
/// Appends an event digit to the destruction-order trace.
fn note(event: usize) {
    ORDER.store(
        ORDER.load(Ordering::Relaxed) * 10 + event,
        Ordering::Relaxed,
    );
}
/// Run environment with a fixture-controlled interruption token.
struct Environment {
    /// Token supplied to each cancellable fixture run.
    cancellation: Cancellation,
}
impl HasCancellation for Environment {
    /// Returns the fixture's cancellation token.
    fn cancellation(&self) -> &Cancellation {
        &self.cancellation
    }
}
/// Polls a cancellable run with the selected frames to a terminal outcome.
fn drive<A: Send + 'static>(
    program: &Effect<A, Error, Environment>,
    environment: &Arc<Environment>,
    frames: &RunFrames,
) -> Result<Exit<A, Error>, Box<dyn std::error::Error>> {
    let mut future =
        pin!(program.run_cancellable_with_frames(Arc::clone(environment), frames.try_clone()?));
    for _ in 0..16384 {
        if let Poll::Ready(outcome) = future
            .as_mut()
            .poll(&mut Context::from_waker(Waker::noop()))
        {
            return Ok(outcome);
        }
    }
    Err("body fixture exceeded cooperative poll bound".into())
}
/// Extracts the success value and returns the actual terminal category on unexpected failure.
fn success<A>(outcome: Exit<A, Error>) -> Result<A, Box<dyn std::error::Error>> {
    match outcome {
        Exit::Success(value) => Ok(value),
        Exit::Fail(error) => Err(format!("body fixture failed: {error:?}").into()),
        Exit::Die(defect) => Err(format!("body fixture defect: {defect:?}").into()),
        Exit::Interrupted => Err("body fixture interrupted".into()),
        Exit::FinalizationFailed(details) => {
            Err(format!("body fixture cleanup failed: {details:?}").into())
        }
    }
}
/// Emits two items while verifying its pinned body local remains at the same address between pulls.
fn basic(
    storage: &EffectConstruction<Environment, Error>,
    memory: &StreamBodyMemory<Item, Error>,
) -> Stream<Item, Error, Environment> {
    crate::stream! { body; storage: storage, memory: memory, factory: |context: StreamContext<Item, Error, Environment>| {
        FACTORIES.fetch_add(1, Ordering::Relaxed);
        async move {
            let local = pin!(Local { probe: context.slot.try_clone().map_err(|error| Exit::Fail(capacity(error)))?, event: 0, _pin: PhantomPinned });
            let address = std::ptr::from_ref(&*local).addr();
            context.emit(Item(Cell::new(1))).await?;
            assert_eq!(address, std::ptr::from_ref(&*local).addr(), "suspended local moved between pulls");
            context.emit(Item(Cell::new(2))).await?;
            Ok(())
        }
    }, }
}

struct BodyFixture {
    _memory: crate::memory::Memory<'static>,
    work: crate::memory::FramePool<'static>,
    cleanup_work: crate::memory::FramePool<'static>,
    frames: RunFrames,
    scopes: crate::PreparedScopePool<Error>,
    execution: crate::PreparedScopedExecution<Error>,
    children: crate::PreparedScopePool<Error>,
    panics: PreparedPanicPool,
    bodies: StreamBodyMemory<Item, Error>,
    one_child: StreamBodyMemory<Item, Error>,
    two_bodies: StreamBodyMemory<Item, Error>,
    output: crate::PreparedChunkPool<Item>,
    storage: EffectConstruction<Environment, Error>,
    environment: Arc<Environment>,
}

fn prepare_body_fixture() -> Result<BodyFixture, MemoryError> {
    /// Selected region providing both suspended body and runtime fixture storage.
    const REGION: RegionId = RegionId(187);
    let bytes = Bytes::new(32 * 1024 * 1024);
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
    let layout = Layout::from_size_align(65536, 64).map_err(|_| MemoryError::InvalidLayout)?;
    let recipes = memory.frames(REGION, 64, layout)?;
    let work = memory.frames(REGION, 256, layout)?;
    let cleanup_work = memory.frames(REGION, 48, layout)?;
    let frames = RunFrames::new(work.try_clone()?, cleanup_work.try_clone()?)?
        .with_cancellation(&memory, REGION, 16, 32)?;
    let cleanup = PreparedCleanupConfig::new(
        PreparedCleanupPool::<Error>::prepare(&memory, REGION, 64, 16)?,
        memory.frames(REGION, 64, PreparedCleanupPool::<Error>::frame_layout())?,
    );
    let scopes = crate::effect_scope! { prepare_pool; memory: &memory, metadata: REGION, scopes: 1,
    limits: PreparedScopeLimits { finalizers: 6, segments: 2 }, callbacks: memory.frames(REGION, 32, layout)?, cleanup: cleanup.try_clone()?, }?;
    let execution = crate::effect_scope! { prepare_execution; scopes: &scopes, frames: &frames, }?;
    let children = crate::effect_scope! { prepare_pool; memory: &memory, metadata: REGION, scopes: 2,
    limits: PreparedScopeLimits { finalizers: 2, segments: 0 }, callbacks: memory.frames(REGION, 16, layout)?, cleanup: cleanup.try_clone()?, }?;
    let panics = PreparedPanicPool::prepare(
        &memory,
        REGION,
        PreparedPanicConfig {
            slots: 32,
            bytes_per_message: Bytes::new(256),
            overflow: PanicMessageOverflow::Utf8Prefix,
        },
    )?;
    let body_layout =
        Layout::from_size_align(131_072, 64).map_err(|_| MemoryError::InvalidLayout)?;
    let bodies = StreamBodyMemory::prepare(
        &memory,
        REGION,
        NonZeroUsize::MIN,
        body_layout,
        &cleanup,
        &children,
        &panics,
    )?;
    let one_child_pool = crate::effect_scope! { prepare_pool; memory: &memory, metadata: REGION, scopes: 1,
    limits: PreparedScopeLimits { finalizers: 2, segments: 0 }, callbacks: memory.frames(REGION, 8, layout)?, cleanup: cleanup.try_clone()?, }?;
    let one_child = StreamBodyMemory::prepare(
        &memory,
        REGION,
        NonZeroUsize::MIN,
        body_layout,
        &cleanup,
        &one_child_pool,
        &panics,
    )?;
    let two_bodies = StreamBodyMemory::prepare(
        &memory,
        REGION,
        NonZeroUsize::MIN.saturating_add(1),
        body_layout,
        &cleanup,
        &children,
        &panics,
    )?;
    let output = crate::PreparedChunkPool::prepare(
        &memory,
        REGION,
        NonZeroUsize::MIN,
        NonZeroUsize::MIN.saturating_add(3),
    )?;
    let storage = crate::effect! { construction; pool: &recipes, on_capacity: capacity, }?;
    let cancellations = PreparedCancellationPool::prepare(&memory, REGION, 1, 32)?;
    let environment = Arc::new(Environment {
        cancellation: cancellations.reserve()?,
    });
    let sealed = memory.seal();
    Ok(BodyFixture {
        _memory: sealed,
        work,
        cleanup_work,
        frames,
        scopes,
        execution,
        children,
        panics,
        bodies,
        one_child,
        two_bodies,
        output,
        storage,
        environment,
    })
}

fn assert_body_no_slot_refusal<A: Send + 'static>(
    program: &Effect<A, Error, Environment>,
    f: &BodyFixture,
) -> Result<(), Box<dyn std::error::Error>> {
    let (outcome, allocations) =
        crate::telemetry::counted_test_allocations(|| drive(program, &f.environment, &f.frames));
    assert_eq!(allocations, 0);
    assert!(matches!(
        outcome?,
        Exit::Fail(Error::Memory(MemoryError::NoSlot))
    ));
    assert_eq!(FACTORIES.load(Ordering::Relaxed), 0);
    Ok(())
}

fn check_basic_body_runs(f: &BodyFixture) -> Result<(), Box<dyn std::error::Error>> {
    let ((source, program), allocations) = crate::telemetry::counted_test_allocations(|| {
        let source = basic(&f.storage, &f.bodies);
        let program = crate::stream! { collect; stream: &source, storage: &f.storage, execution: &f.execution, output: &f.output, limit: None, };
        (source, program)
    });
    assert_eq!(allocations, 0);
    assert_eq!(FACTORIES.load(Ordering::Relaxed), 0);
    let held = f.bodies.bodies.reserve::<()>()?;
    assert_body_no_slot_refusal(&program, f)?;
    drop(held);
    let held = f.panics.try_reserve_group::<32>()?;
    assert!(held.iter().all(Option::is_some));
    assert_body_no_slot_refusal(&program, f)?;
    drop(held);
    for expected in 1..=2 {
        let (outcome, allocations) = crate::telemetry::counted_test_allocations(|| {
            drive(&program, &f.environment, &f.frames)
        });
        assert_eq!(allocations, 0);
        let values = success(outcome?)?;
        assert_eq!(values.len(), 2);
        assert_eq!(values.first().ok_or("missing first value")?.0.get(), 1);
        assert_eq!(values.get(1).ok_or("missing second value")?.0.get(), 2);
        assert_eq!(FACTORIES.load(Ordering::Relaxed), expected);
        assert_eq!(LOCALS.load(Ordering::Relaxed), expected);
        drop(values);
        assert_eq!(ITEMS.load(Ordering::Relaxed), expected * 2);
        assert_eq!(f.bodies.bodies.active(), 0);
        assert_eq!(f.bodies.emissions.active(), 0);
        assert_eq!(f.scopes.active(), 0);
        assert_eq!(f.children.active(), 0);
        assert_eq!(f.work.active(), 0);
        assert_eq!(f.cleanup_work.active(), 0);
    }
    drop(program);
    drop(source);
    Ok(())
}

fn check_yield_error_and_panic_bodies(f: &BodyFixture) -> Result<(), Box<dyn std::error::Error>> {
    let source: Stream<Item, Error, Environment> = crate::stream! { body; storage: &f.storage, memory: &f.bodies, body: {
        for value in 1..=2 { yield Item(Cell::new(value)); }
    }, };
    let program = crate::stream! { collect; stream: &source, storage: &f.storage, execution: &f.execution, output: &f.output, limit: None, };
    let (outcome, allocations) =
        crate::telemetry::counted_test_allocations(|| drive(&program, &f.environment, &f.frames));
    assert_eq!(allocations, 0);
    let values = success(outcome?)?;
    assert_eq!(values.len(), 2);
    assert_eq!(values.first().ok_or("missing first value")?.0.get(), 1);
    assert_eq!(values.get(1).ok_or("missing second value")?.0.get(), 2);
    drop(values);
    drop(program);
    drop(source);
    let source: Stream<Item, Error, Environment> = crate::stream! { body; storage: &f.storage, memory: &f.bodies,
    factory: |_context| async { Err(Exit::Fail(Error::User(Cell::new(7)))) }, };
    let program = crate::stream! { collect; stream: &source, storage: &f.storage, execution: &f.execution, output: &f.output, limit: None, };
    let outcome = drive(&program, &f.environment, &f.frames)?;
    assert!(matches!(&outcome, Exit::Fail(Error::User(value)) if value.get() == 7));
    assert_eq!(ERROR_DROPS.load(Ordering::Relaxed), 0);
    drop(outcome);
    assert_eq!(ERROR_DROPS.load(Ordering::Relaxed), 1);
    drop(program);
    drop(source);
    let source: Stream<Item, Error, Environment> = crate::stream! { body; storage: &f.storage, memory: &f.bodies,
    factory: |_context| -> std::future::Ready<Result<(), Exit<(), Error>>> { std::panic::resume_unwind(Box::new("bounded producer factory diagnostic")) }, };
    let program = crate::stream! { collect; stream: &source, storage: &f.storage, execution: &f.execution, output: &f.output, limit: None, };
    let outcome = drive(&program, &f.environment, &f.frames)?;
    assert!(
        matches!(&outcome, Exit::Die(defect) if defect.message().contains("bounded producer factory diagnostic"))
    );
    drop(outcome);
    drop(program);
    drop(source);
    Ok(())
}

#[test]
/// Checks cold refusal, pinned local destruction, and append interleavings on selected storage.
fn production_bodies_preflight_and_keep_suspended_locals_in_selected_storage()
-> Result<(), Box<dyn std::error::Error>> {
    let f = prepare_body_fixture()?;
    FACTORIES.store(0, Ordering::Relaxed);
    LOCALS.store(0, Ordering::Relaxed);
    ITEMS.store(0, Ordering::Relaxed);
    ORDER.store(0, Ordering::Relaxed);
    ERROR_DROPS.store(0, Ordering::Relaxed);
    check_basic_body_runs(&f)?;
    check_yield_error_and_panic_bodies(&f)?;
    assert_eq!(f.scopes.active(), 0);
    assert_eq!(f.work.active(), 0);
    assert_eq!(f.cleanup_work.active(), 0);
    interleaving::verify(&interleaving::InterleavingFixture {
        storage: &f.storage,
        bodies: &f.bodies,
        one_child: &f.one_child,
        two_bodies: &f.two_bodies,
        scopes: &f.scopes,
        execution: &f.execution,
        output: &f.output,
        environment: &f.environment,
        frames: &f.frames,
    })?;
    assert_eq!(f.work.active(), 0);
    assert_eq!(f.cleanup_work.active(), 0);
    Ok(())
}
#[path = "interleaving_tests.rs"]
/// Drives deterministic pull and close races through manual barriers.
mod interleaving;
