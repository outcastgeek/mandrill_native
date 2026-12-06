//! Claiming and executing accepted Cluster messages.

use super::{
    ClaimOptions, ClaimToken, ClusterExecutor, ClusterMessageStore, ClusterRequestId,
    CompletedReply, DurableClusterMessageStore, HasClusterExecutor, HasClusterMessageStore,
    PreparedClusterClaim, StoreCompletion,
};
use crate::{Effect, HasTaskSpawner, HasWallClock, UtcMillis, WallClock};
use crate::{
    effect, effect_map, effect_map_error, effect_provide_some, effect_try_sync,
    effect_uninterruptible, service,
};
use std::num::NonZeroUsize;
use std::sync::{Arc, Mutex};

/// Type alias for cluster run result in cluster runner.
///
/// # Type parameters
/// - `Store`: Backing store provider type.
/// - `Execution`: Execution provider or mode type.
/// - `Clock`: Clock provider type.
pub type ClusterRunResult<Store, Execution, Clock> =
    Result<ClusterRunOutcome, ClusterRunnerError<Store, Execution, Clock>>;
/// Type alias for cluster run effect in cluster runner.
///
/// # Type parameters
/// - `Store`: Backing store provider type.
/// - `Execution`: Execution provider or mode type.
/// - `Clock`: Clock provider type.
/// - `R`: Environment type.
pub type ClusterRunEffect<Store, Execution, Clock, R> = Effect<
    Vec<ClusterRunResult<Store, Execution, Clock>>,
    ClusterRunnerError<Store, Execution, Clock>,
    R,
>;

#[derive(Debug)]
/// A failure while claiming, dispatching, or settling accepted cluster messages.
///
/// # Type parameters
/// - `Store`: Backing store provider type.
/// - `Execution`: Execution provider or mode type.
/// - `Clock`: Clock provider type.
pub enum ClusterRunnerError<Store, Execution, Clock> {
    /// The claim may have committed; ownership could not be confirmed. Retains the `Store` detail.
    UncertainClaim(Store),
    /// Execution failed after a claim; the handler may have performed an
    /// external effect. Inspect the request before deciding to run it again.
    Execution {
        /// Fencing token used to reject stale owners or claims. Type: `ClaimToken`.
        token: ClaimToken,
        /// The underlying failure or provider cause. Type: `Execution`.
        source: Execution,
    },
    /// The handler returned a reply, but the completion timestamp could not
    /// be obtained; its external effects may already have occurred.
    UncertainCompletionClock {
        /// Fencing token used to reject stale owners or claims. Type: `ClaimToken`.
        token: ClaimToken,
        /// The underlying failure or provider cause. Type: `Clock`.
        source: Clock,
    },
    /// Handler side effects may have occurred before completion was stored.
    /// A later claim may run the body again; inspect by request identity.
    UncertainCompletion {
        /// Fencing token used to reject stale owners or claims. Type: `ClaimToken`.
        token: ClaimToken,
        /// The underlying failure or provider cause. Type: `Store`.
        source: Store,
    },
    /// An owned input was already consumed.
    InputConsumed,
    /// A retained request owner could not be admitted.
    Memory(crate::memory::MemoryError),
}

/// The result of one runner attempt, including whether work was claimed or settled.
pub struct ClusterRunOutcome {
    /// The request being handled. Type: `ClusterRequestId`.
    pub request: ClusterRequestId,
    /// Store decision after attempting to settle the claimed message. Type: `StoreCompletion`.
    pub completion: StoreCompletion,
}

/// One bounded local delivery pass.
///
/// Store acceptance, execution and recorded
/// completion remain separate phases. Scheduling comes only from R, and each
/// claim's failure is reported independently without concealing other work.
pub struct ClusterRunner;

impl ClusterRunner {
    /// Run a delivery pass only with a message store that warrants recovery
    /// of accepted and unacknowledged work after its restart boundary.
    ///
    /// # Type parameters
    /// - `R`: Environment type. Additional bound: `HasClusterMessageStore + HasClusterExecutor + HasTaskSpawner + HasWallClock + Send + Sync + 'static`. Additional bound: `:Store: DurableClusterMessageStore<Error = StoreError>`. Additional bound: `:Executor: ClusterExecutor<R, Error = ExecutionError>`. Additional bound: `:Clock: WallClock<Error = ClockError>`.
    /// - `StoreError`: Error returned by the backing store. Additional bound: `Send + 'static`.
    /// - `ExecutionError`: Error produced during execution. Additional bound: `Send + 'static`.
    /// - `ClockError`: Error returned by the clock capability. Additional bound: `Send + 'static`.
    ///
    /// # Parameters
    /// - `options` (`ClaimOptions`): Caller-selected bounds and behavior for this operation.
    /// - `parallelism` (`NonZeroUsize`): The parallelism supplied to this operation.
    ///
    /// # Returns
    /// Type: `ClusterRunEffect<StoreError, ExecutionError, ClockError, R>`.
    pub fn run_once_durable<R, StoreError, ExecutionError, ClockError>(
        storage: &crate::EffectConstruction<
            R,
            ClusterRunnerError<StoreError, ExecutionError, ClockError>,
        >,
        execution: &crate::PreparedScopedExecution<
            ClusterRunnerError<StoreError, ExecutionError, ClockError>,
        >,
        options: ClaimOptions,
        parallelism: NonZeroUsize,
    ) -> ClusterRunEffect<StoreError, ExecutionError, ClockError, R>
    where
        R: HasClusterMessageStore
            + HasClusterExecutor
            + HasTaskSpawner
            + HasWallClock
            + Send
            + Sync
            + 'static,
        R::Store: DurableClusterMessageStore<Error = StoreError>,
        R::Executor: ClusterExecutor<R, Error = ExecutionError>,
        R::Clock: WallClock<Error = ClockError>,
        StoreError: Send + 'static,
        ExecutionError: Send + 'static,
        ClockError: Send + 'static,
    {
        Self::run_once(storage, execution, options, parallelism)
    }

    /// Claim and process one bounded batch of accepted cluster messages.
    ///
    /// # Type parameters
    /// - `R`: Environment type. Additional bound: `HasClusterMessageStore + HasClusterExecutor + HasTaskSpawner + HasWallClock + Send + Sync + 'static`. Additional bound: `:Store: ClusterMessageStore<Error = StoreError>`. Additional bound: `:Executor: ClusterExecutor<R, Error = ExecutionError>`. Additional bound: `:Clock: WallClock<Error = ClockError>`.
    /// - `StoreError`: Error returned by the backing store. Additional bound: `Send + 'static`.
    /// - `ExecutionError`: Error produced during execution. Additional bound: `Send + 'static`.
    /// - `ClockError`: Error returned by the clock capability. Additional bound: `Send + 'static`.
    ///
    /// # Parameters
    /// - `options` (`ClaimOptions`): Caller-selected bounds and behavior for this operation.
    /// - `parallelism` (`NonZeroUsize`): The parallelism supplied to this operation.
    ///
    /// # Returns
    /// Type: `ClusterRunEffect<StoreError, ExecutionError, ClockError, R>`.
    pub fn run_once<R, StoreError, ExecutionError, ClockError>(
        storage: &crate::EffectConstruction<
            R,
            ClusterRunnerError<StoreError, ExecutionError, ClockError>,
        >,
        execution: &crate::PreparedScopedExecution<
            ClusterRunnerError<StoreError, ExecutionError, ClockError>,
        >,
        options: ClaimOptions,
        parallelism: NonZeroUsize,
    ) -> ClusterRunEffect<StoreError, ExecutionError, ClockError, R>
    where
        R: HasClusterMessageStore
            + HasClusterExecutor
            + HasTaskSpawner
            + HasWallClock
            + Send
            + Sync
            + 'static,
        R::Store: ClusterMessageStore<Error = StoreError>,
        R::Executor: ClusterExecutor<R, Error = ExecutionError>,
        R::Clock: WallClock<Error = ClockError>,
        StoreError: Send + 'static,
        ExecutionError: Send + 'static,
        ClockError: Send + 'static,
    {
        let authority = match crate::scope::child::Authority::retain(storage, execution) {
            Ok(authority) => authority,
            Err(error) => return Effect::construction_refused(storage, error),
        };
        let options = Mutex::new(Some(options));
        effect! {
        bind;
        program: service! { env: |env: &R| env.cluster_message_store(), },
        body: move |store| {
                   let authority=match authority.try_clone(){Ok(authority)=>authority,Err(error)=>return Effect::construction_refused(&authority.storage,error)};
                   let construction=match authority.storage.try_clone(){Ok(storage)=>storage,Err(error)=>return Effect::construction_refused(&authority.storage,error)};
                   let options = options
                       .lock()
                       .unwrap_or_else(std::sync::PoisonError::into_inner)
                       .take();
                   let Some(options) = options else {
                       return effect_try_sync! {
                           once;
                           body: || Err(()),
                           on_error: |()| ClusterRunnerError::InputConsumed,
                       };
                   };
                   {
                       let __dsl_program = effect_provide_some! {
                       program: effect_map_error! {
                       program: store
                       .claim(options), map: ClusterRunnerError::UncertainClaim, }, project: |_: &R| (), }; crate::effect! { bind;
                           storage: &construction,
                           program: __dsl_program,
                           body: move |claims| crate::parallel::for_each_concurrent_queue(
                               &authority.storage, &authority.execution, parallelism, claims.into_dispatch(),
                               |claim| crate::effect! { either; program: run_claim::<R, StoreError, ExecutionError, ClockError>(claim), },
                           ),
                       } }
               },
        }
    }
}

///
/// # Type parameters
/// - `R`: Environment type supplying required capabilities. Additional bound: `HasClusterMessageStore + HasClusterExecutor + HasWallClock + Send + Sync + 'static`. Additional bound: `:Store: ClusterMessageStore<Error = StoreError>`. Additional bound: `:Executor: ClusterExecutor<R, Error = ExecutionError>`. Additional bound: `:Clock: WallClock<Error = ClockError>`.
/// - `StoreError`: Error returned by the backing store. Additional bound: `Send + 'static`.
/// - `ExecutionError`: Error produced during execution. Additional bound: `Send + 'static`.
/// - `ClockError`: Error returned by the clock capability. Additional bound: `Send + 'static`.
///
/// # Parameters
/// - `claim` (`PreparedClusterClaim`): Fenced ownership token for the selected message.
///
/// # Returns
/// Type: `Effect<ClusterRunOutcome, ClusterRunnerError<StoreError, ExecutionError, ClockError>, R>`.
/// Returns a lazy `Effect` with the declared success, error, and environment types.
fn run_claim<R, StoreError, ExecutionError, ClockError>(
    claim: PreparedClusterClaim,
) -> Effect<ClusterRunOutcome, ClusterRunnerError<StoreError, ExecutionError, ClockError>, R>
where
    R: HasClusterMessageStore + HasClusterExecutor + HasWallClock + Send + Sync + 'static,
    R::Store: ClusterMessageStore<Error = StoreError>,
    R::Executor: ClusterExecutor<R, Error = ExecutionError>,
    R::Clock: WallClock<Error = ClockError>,
    StoreError: Send + 'static,
    ExecutionError: Send + 'static,
    ClockError: Send + 'static,
{
    let token = claim.token;
    let payload = Mutex::new(Some(claim.payload));
    let payload = effect_try_sync! {
        body: move || payload.lock().unwrap_or_else(std::sync::PoisonError::into_inner).take().ok_or(()),
        on_error: |()| ClusterRunnerError::InputConsumed,
    };
    {
        let __dsl_program =
            service! { env: |env: &R| (env.cluster_executor(), env.cluster_message_store()), };
        effect! {
               let __dsl_program = __dsl_program.clone(); let payload = payload.clone(); let token = token.clone(); let (executor , store) = __dsl_program?; {
                   let token = token.clone();
                   let payload = payload.clone()?;
                   {
                       let __dsl_program = effect_map_error! {
                       program: executor
                       .execute(token.address.clone(), payload), map: {
                           let error_token = token.clone();
                           move |source| ClusterRunnerError::Execution {
                               token: error_token.clone(),
                               source,
                           }
                       }, }; effect! {
                           let __dsl_program = __dsl_program.clone(); let store = store.clone(); let token = token.clone(); let reply = __dsl_program?; {
                           let reply = Mutex::new(Some(reply));
                           let token = token.clone();
                           let store = Arc::clone(&store);
                           effect_uninterruptible! {
                               program: effect! {
        bind;
        program: effect_map_error! {
            program: crate::effect! { wall_now; }, map: {
                                   let error_token = token.clone();
                                   move |source| ClusterRunnerError::UncertainCompletionClock {
                                       token: error_token.clone(),
                                       source,
                                   }
                               }, },
        body: move |completed_at: UtcMillis| {
                                   let reply = reply
                                       .lock()
                                       .unwrap_or_else(std::sync::PoisonError::into_inner)
                                       .take();
                                   let Some(reply) = reply else {
                                       return effect_try_sync! {
                                           once;
                                           body: || Err(()),
                                           on_error: |()| ClusterRunnerError::InputConsumed,
                                       };
                                   };
                                   let completion = CompletedReply {
                                       token: token.clone(),
                                       reply,
                                       completed_at,
                                   };
                                   let error_token = token.clone();
                                   let request = token.request.clone();
                                   effect_map! {
                                       program: effect_provide_some! {
                                       program: effect_map_error! {
                                       program: store
                                       .complete(completion), map: move |source| ClusterRunnerError::UncertainCompletion {
                                           token: error_token.clone(),
                                           source,
                                       }, }, project: |_: &R| (), }, map: move |completion| ClusterRunOutcome {
                                           request: request.clone(),
                                           completion,
                                       }, }
                               },
        }, }
                       }? } }
               }? }
    }
}
