//! Owned row failure transfer and generic validation-step execution contracts.
#![cfg(feature = "turso")]
#![expect(
    clippy::result_large_err,
    reason = "integration tests retain unboxed native SqlError and RowError"
)]
#![expect(
    clippy::significant_drop_tightening,
    reason = "integration tests retain prepared memory and database handles until close"
)]
#[path = "support/database.rs"]
mod database;
#[path = "support/row_execution.rs"]
mod row_execution;
use database::Database;
use effect::{Exit, effect_sync, effect_try_sync};
use effect_sql::{RowDecoder, RowError, SqlClient, SqlError, row, sql};
use std::sync::Arc;

fn failure<A, E: std::fmt::Debug>(exit: &Exit<A, E>) -> String {
    match exit {
        Exit::Success(_) => "Success".into(),
        Exit::Fail(error) => format!("Fail({error:?})"),
        Exit::Die(defect) => format!("Die({defect:?})"),
        Exit::Interrupted => "Interrupted".into(),
        Exit::FinalizationFailed(details) => format!("FinalizationFailed({details:?})"),
    }
}

fn decoder_memory() -> Result<effect::memory::PreparedMemory<'static>, SqlError> {
    use effect::memory::{Bytes, MemoryPlan, Partition, RegionId};
    let region = RegionId(0);
    let bytes = Bytes::new(1024 * 1024);
    MemoryPlan::new(
        bytes,
        &[Partition {
            id: region,
            capacity: bytes,
        }],
    )
    .and_then(|plan| plan.metadata(region))
    .and_then(|plan| plan.alignment(std::mem::align_of::<u128>()))
    .and_then(MemoryPlan::prepare)
    .map_err(SqlError::Memory)
}

/// Drive an asynchronous row-step test on an explicit current-thread Tokio reactor.
fn run_async<T>(
    future: impl std::future::Future<Output = Result<T, SqlError>>,
) -> Result<T, SqlError> {
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(|error| SqlError::Configuration(error.to_string()))?;
    runtime.block_on(future)
}

/// Row validation failures retain their original channel and await acquired resources.
#[test]
fn row_effect_failure_awaits_scoped_resource_release() -> Result<(), SqlError> {
    run_async(async {
        use std::sync::atomic::{AtomicUsize, Ordering};
        let memory = decoder_memory()?;
        let frames = row_execution::client_frames(&memory, 16).map_err(SqlError::Memory)?;
        let database = Database::open(
            memory
                .frames(
                    effect::memory::RegionId(0),
                    8,
                    std::alloc::Layout::from_size_align(4096, 8)
                        .map_err(|_| SqlError::Memory(effect::memory::MemoryError::InvalidLayout))?,
                )
                .map_err(SqlError::Memory)?,
        )
        .await?;
        let released = Arc::new(AtomicUsize::new(0));
        let witness = released.clone();
        let resource = effect::effect_resource! {
            binding_native;
            acquire: effect_sync! { body: || 7_u8, },
            release: move |_, _| {
                let released = released.clone();
                effect::effect_resource! { release_sync; body: move || { released.fetch_add(1, Ordering::SeqCst); }, }
            },
        };
        let callbacks = memory
            .frames(
                effect::memory::RegionId(0),
                2,
                std::alloc::Layout::from_size_align(4096, 8)
                    .map_err(|_| SqlError::Memory(effect::memory::MemoryError::InvalidLayout))?,
            )
            .map_err(SqlError::Memory)?;
        let execution = row_execution::prepare(&memory, 1, callbacks).map_err(SqlError::Memory)?;
        let decoder: RowDecoder<u8, SqlClient> = row! {
            capacity(memory, effect::memory::RegionId(0), 1, execution);
            let resource = resource.clone();
            let _held = resource?;
            effect_try_sync! {
                body: || Err::<(), RowError>(RowError::InvalidDecoder),
                on_error: core::convert::identity,
            }?;
            0_u8
        }
        .map_err(SqlError::Memory)?;
        let result = sql! { first; client: database.client, statement: || sql! { text: "SELECT 1 AS value", }, decoder: decoder, }
            .run_with_frames(Arc::new(database.client.clone()),frames.try_clone().map_err(SqlError::Memory)?).await;
        assert!(
            matches!(
                &result,
                Exit::Fail(SqlError::Decode(RowError::InvalidDecoder))
            ),
            "{}",
            failure(&result)
        );
        assert_eq!(witness.load(Ordering::SeqCst), 1);
        database.close().await
    })
}

struct RowCancellation(effect::Cancellation);
impl effect::HasCancellation for RowCancellation {
    fn cancellation(&self) -> &effect::Cancellation {
        &self.0
    }
}

/// Loop checkpoints stop at the same boundary before the second iteration.
#[test]
fn row_loop_observes_cancellation_before_the_next_iteration() -> Result<(), SqlError> {
    run_async(async {
        use std::sync::atomic::{AtomicUsize, Ordering};
        let memory = decoder_memory()?;
        let frames = row_execution::client_frames(&memory, 16).map_err(SqlError::Memory)?;
        let database = Database::open(
            memory
                .frames(
                    effect::memory::RegionId(0),
                    8,
                    std::alloc::Layout::from_size_align(4096, 8)
                        .map_err(|_| SqlError::Memory(effect::memory::MemoryError::InvalidLayout))?,
                )
                .map_err(SqlError::Memory)?,
        )
        .await?;
        let cancellation = effect::Cancellation::try_new().map_err(SqlError::Memory)?;
        let env = Arc::new(RowCancellation(
            cancellation.try_clone().map_err(SqlError::Memory)?,
        ));
        let visits = Arc::new(AtomicUsize::new(0));
        let observed = visits.clone();
        let execution = row_execution::empty(&memory).map_err(SqlError::Memory)?;
        let decoder: RowDecoder<(), RowCancellation> = row! {
            capacity(memory, effect::memory::RegionId(0), 1, execution);
            let cancellation = cancellation.try_clone();
            let visits = visits.clone();
            let cancellation = effect::effect_from_result! { once; result: cancellation.map_err(RowError::Memory), }?;
            for _ in 0..2 {
                visits.fetch_add(1, Ordering::SeqCst);
                let _requested = cancellation.request();
            }
        }
        .map_err(SqlError::Memory)?;
        let operation = sql! { first; client: database.client, statement: || sql! { text: "SELECT 1 AS value", }, decoder: decoder, };
        let result = operation
            .run_cancellable_with_frames(env, frames.try_clone().map_err(SqlError::Memory)?)
            .await;
        assert!(matches!(&result, Exit::Interrupted), "{}", failure(&result));
        assert_eq!(observed.load(Ordering::SeqCst), 1);
        database.close().await
    })
}

/// Run admission failure reaches the owning SQL Effect without entering user code.
#[test]
fn decoder_run_refusal_is_a_typed_effect_failure() -> Result<(), SqlError> {
    run_async(async {
        use std::sync::atomic::{AtomicUsize, Ordering};
        let memory = decoder_memory()?;
        let frames = row_execution::client_frames(&memory, 16).map_err(SqlError::Memory)?;
        let database = Database::open(
            memory
                .frames(
                    effect::memory::RegionId(0),
                    8,
                    std::alloc::Layout::from_size_align(4096, 8)
                        .map_err(|_| SqlError::Memory(effect::memory::MemoryError::InvalidLayout))?,
                )
                .map_err(SqlError::Memory)?,
        )
        .await?;
        let execution = row_execution::empty(&memory).map_err(SqlError::Memory)?;
        let calls = Arc::new(AtomicUsize::new(0));
        let observed = calls.clone();
        let decoder: RowDecoder<u8, SqlClient> = row! {
            capacity(memory, effect::memory::RegionId(0), 0, execution);
            factory: move |_context| {
                calls.fetch_add(1, Ordering::Relaxed);
                async { Ok(7) }
            },
        }
        .map_err(SqlError::Memory)?;
        let _sealed = memory.seal();
        let result = sql! { first; client: database.client, statement: || sql! { text: "SELECT 1 AS value", }, decoder: decoder, }
            .run_with_frames(Arc::new(database.client.clone()),frames.try_clone().map_err(SqlError::Memory)?).await;
        assert!(
            matches!(
                &result,
                Exit::Fail(SqlError::Decode(RowError::Memory(
                    effect::memory::MemoryError::NoSlot
                )))
            ),
            "{}",
            failure(&result)
        );
        assert_eq!(observed.load(Ordering::Relaxed), 0);
        database.close().await
    })
}

/// A closed observer holds its physical value slot, and refusal skips both callbacks.
#[test]
fn prepared_resource_value_refusal_skips_acquire_and_release_then_reuses() -> Result<(), SqlError> {
    run_async(async {
        use std::sync::atomic::{AtomicUsize, Ordering};
        let memory = decoder_memory()?;
        let frames = row_execution::client_frames(&memory, 16).map_err(SqlError::Memory)?;
        let database = Database::open(
            memory
                .frames(
                    effect::memory::RegionId(0),
                    8,
                    std::alloc::Layout::from_size_align(4096, 8)
                        .map_err(|_| SqlError::Memory(effect::memory::MemoryError::InvalidLayout))?,
                )
                .map_err(SqlError::Memory)?,
        )
        .await?;
        let acquired = Arc::new(AtomicUsize::new(0));
        let released = Arc::new(AtomicUsize::new(0));
        let acquisitions = acquired.clone();
        let release_counter = released.clone();
        let acquire: effect::Effect<u8, RowError, SqlClient> =
            effect_sync! { body: move || { acquisitions.fetch_add(1, Ordering::Relaxed); 7_u8 }, };
        let plan = effect::effect_resource! {
            plan; acquire: acquire,
            release: move |_, _| { let release_counter = release_counter.clone(); effect::effect_resource! { release_sync; body: move || { release_counter.fetch_add(1, Ordering::Relaxed); }, } },
            on_capacity: RowError::Memory,
        };
        let demand = plan.demand(1).map_err(SqlError::Memory)?;
        let callbacks = memory
            .frames(
                effect::memory::RegionId(0),
                demand.callback_frames,
                demand.callback_layout,
            )
            .map_err(SqlError::Memory)?;
        let binding = effect::effect_resource! { prepare; plan: plan, memory: memory, metadata: effect::memory::RegionId(0), resources: 1, }.map_err(SqlError::Memory)?;
        let execution = row_execution::prepare(&memory, 1, callbacks).map_err(SqlError::Memory)?;
        let decoder: RowDecoder<effect::PreparedResourceValue<u8>, SqlClient> = row! {
            capacity(memory, effect::memory::RegionId(0), 1, execution);
            let binding = binding.try_clone();
            let binding = effect::effect_from_result! { once; result: binding.map_err(RowError::Memory), }?;
            binding?
        }.map_err(SqlError::Memory)?;
        let _sealed = memory.seal();
        let env = Arc::new(database.client.clone());
        let first = sql! { first; client: database.client, statement: || sql! { text: "SELECT 1", }, decoder: decoder.try_clone().map_err(SqlError::Memory)?, }.run_with_frames(env.clone(),frames.try_clone().map_err(SqlError::Memory)?).await;
        let first = match first {
            Exit::Success(Some(value)) => value,
            other @ (Exit::Success(None)
            | Exit::Fail(_)
            | Exit::Die(_)
            | Exit::Interrupted
            | Exit::FinalizationFailed(_)) => {
                return Err(SqlError::Configuration(format!(
                    "first resource row must succeed: {}",
                    failure(&other)
                )));
            }
        };
        assert_eq!(acquired.load(Ordering::Relaxed), 1);
        assert_eq!(released.load(Ordering::Relaxed), 1);
        let refused = sql! { first; client: database.client, statement: || sql! { text: "SELECT 1", }, decoder: decoder.try_clone().map_err(SqlError::Memory)?, }.run_with_frames(env.clone(),frames.try_clone().map_err(SqlError::Memory)?).await;
        assert!(matches!(
            refused,
            Exit::Fail(SqlError::Decode(RowError::Memory(
                effect::memory::MemoryError::NoSlot
            )))
        ));
        assert_eq!(acquired.load(Ordering::Relaxed), 1);
        assert_eq!(released.load(Ordering::Relaxed), 1);
        drop(first);
        let second = sql! { first; client: database.client, statement: || sql! { text: "SELECT 1", }, decoder: decoder, }.run_with_frames(env,frames.try_clone().map_err(SqlError::Memory)?).await;
        assert!(matches!(second, Exit::Success(Some(_))));
        assert_eq!(acquired.load(Ordering::Relaxed), 2);
        assert_eq!(released.load(Ordering::Relaxed), 2);
        database.close().await
    })
}

/// Interrupted row work still joins the acquired resource's one protected release.
#[test]
fn prepared_resource_is_released_once_after_row_interruption() -> Result<(), SqlError> {
    run_async(async {
        use std::sync::atomic::{AtomicUsize, Ordering};
        let memory = decoder_memory()?;
        let frames = row_execution::client_frames(&memory, 16).map_err(SqlError::Memory)?;
        let database = Database::open(
            memory
                .frames(
                    effect::memory::RegionId(0),
                    8,
                    std::alloc::Layout::from_size_align(4096, 8)
                        .map_err(|_| SqlError::Memory(effect::memory::MemoryError::InvalidLayout))?,
                )
                .map_err(SqlError::Memory)?,
        )
        .await?;
        let cancellation = effect::Cancellation::try_new().map_err(SqlError::Memory)?;
        let env = Arc::new(RowCancellation(
            cancellation.try_clone().map_err(SqlError::Memory)?,
        ));
        let released = Arc::new(AtomicUsize::new(0));
        let witness = released.clone();
        let acquire: effect::Effect<u8, RowError, RowCancellation> = effect_sync! { body: || 7_u8, };
        let plan = effect::effect_resource! {
            plan; acquire: acquire,
            release: move |_, _| { let released = released.clone(); effect::effect_resource! { release_sync; body: move || { released.fetch_add(1, Ordering::Relaxed); }, } },
            on_capacity: RowError::Memory,
        };
        let demand = plan.demand(1).map_err(SqlError::Memory)?;
        let callbacks = memory
            .frames(
                effect::memory::RegionId(0),
                demand.callback_frames,
                demand.callback_layout,
            )
            .map_err(SqlError::Memory)?;
        let binding = effect::effect_resource! { prepare; plan: plan, memory: memory, metadata: effect::memory::RegionId(0), resources: 1, }.map_err(SqlError::Memory)?;
        let execution = row_execution::prepare(&memory, 1, callbacks).map_err(SqlError::Memory)?;
        let decoder: RowDecoder<(), RowCancellation> = row! {
            capacity(memory, effect::memory::RegionId(0), 1, execution);
            let binding = binding.try_clone();
            let cancellation = cancellation.try_clone();
            let binding = effect::effect_from_result! { once; result: binding.map_err(RowError::Memory), }?;
            let cancellation = effect::effect_from_result! { once; result: cancellation.map_err(RowError::Memory), }?;
            let _held = binding?;
            let _requested = cancellation.request();
            for _ in 0..1 { }
        }.map_err(SqlError::Memory)?;
        let _sealed = memory.seal();
        let result = sql! { first; client: database.client, statement: || sql! { text: "SELECT 1", }, decoder: decoder, }.run_cancellable_with_frames(env,frames.try_clone().map_err(SqlError::Memory)?).await;
        assert!(matches!(&result, Exit::Interrupted), "{}", failure(&result));
        assert_eq!(witness.load(Ordering::Relaxed), 1);
        database.close().await
    })
}
