use super::tasks::scope_memory::ScopeMemory;
use fx::effect;
use fx::effect_scope;
use fx::{AsyncQueue, Effect, Exit, QueueCapacity, QueueError, QueueShutdown};
use std::cell::Cell;
use std::sync::Arc;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Marker {
    First,
    Second,
}
#[derive(Debug, PartialEq, Eq)]
struct Payload(Cell<Marker>); // Neither Clone nor Sync.

#[allow(
    dead_code,
    reason = "standalone consumers supply their selected process backing"
)]
/// Run shared queue ownership and coordination scenarios using local fixture backing.
pub async fn queue_cases() -> Result<(), fx::memory::MemoryError> {
    exercise(ScopeMemory::prepare_parallel(8, 4)?).await?;
    Ok(())
}

#[allow(
    dead_code,
    reason = "the corresponding integration test uses its own fixture backing"
)]
/// Run shared queue ownership and coordination scenarios using supplied process backing.
pub async fn queue_cases_in(
    backing: &'static fx::memory::RegionAllocator<'static>,
) -> Result<(), fx::memory::MemoryError> {
    exercise(ScopeMemory::prepare_in(8, 4, true, backing)?).await?;
    Ok(())
}

async fn exercise(memory: ScopeMemory<QueueError>) -> Result<(), fx::memory::MemoryError> {
    // Actual const context for the source's zero-capacity rendezvous contract.
    const CAPACITY: QueueCapacity = QueueCapacity::from_limit(Some(0));
    let env = Arc::new(super::tasks::Environment::try_default()?);
    let storage = memory
        .construction(|error| {
            std::panic::resume_unwind(Box::new(format!(
                "queue fixture storage refused: {error:?}"
            )))
        })?;
    let workflow: Effect<Payload, QueueError, super::tasks::Environment> = effect_scope! {
    storage: &storage, execution: &memory.execution,
    body: |scope| {
            let scope = match scope.try_clone() {
                Ok(scope) => Arc::new(scope),
                Err(error) => {
                    return fx::effect_die! { defect: fx::Defect::new(format!("queue scope clone: {error:?}")), };
                }
            };
            effect! {
                let scope = Arc::clone(&scope);
                let queue = AsyncQueue::make(CAPACITY)?;
                let sender = scope.fork(queue.offer(Payload(Cell::new(Marker::First))))?;
                let value = queue.take()?;
                sender.join()?;
                queue.shutdown(QueueShutdown::Drain)?;
                value
            }
        },
    };
    for _ in 0..2 {
        // A fresh queue and moved payload per run; no stored payload copying.
        assert_eq!(
            workflow
                .clone()
                .run_with_frames(Arc::clone(&env), memory.frames.try_clone()?)
                .await,
            Exit::Success(Payload(Cell::new(Marker::First)))
        );
    }
    assert_eq!(env.tasks.submitted(), 2); // One sender for each of the two executions.
    env.tasks.finish();

    // The reference's two committed buffer values, with explicit fixture policy.
    let queue = AsyncQueue::new(QueueCapacity::from_limit(Some(2)));
    for marker in [Marker::First, Marker::Second] {
        assert_eq!(
            queue
                .offer(Payload(Cell::new(marker)))
                .run(Arc::new(()))
                .await,
            Exit::Success(())
        );
    }
    assert_eq!(
        queue.shutdown(QueueShutdown::Drain).run(Arc::new(())).await,
        Exit::Success(())
    );
    for marker in [Marker::First, Marker::Second] {
        assert_eq!(
            queue.take().run(Arc::new(())).await,
            Exit::Success(Payload(Cell::new(marker)))
        );
    }
    assert_eq!(
        queue.take().run(Arc::new(())).await,
        Exit::Fail(QueueError::Shutdown)
    );
    Ok(())
}
