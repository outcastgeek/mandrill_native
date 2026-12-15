//! Typed reactive query descriptions and refresh behavior.

use super::{
    AsyncResult, InvalidationBatch, InvalidationError, InvalidationKey, InvalidationKeys,
    InvalidationRegistry,
};
use crate::internal::runtime;
use crate::pub_sub::{Subscription, SubscriptionEvent};
use crate::{Chunk, Effect, Exit, ResourceValue, SharedValue, Stream};
use std::num::NonZeroU64;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
/// A source, dependency, or evaluation failure in a reactive query.
pub enum ReactiveQueryError {
    /// Retaining prepared resource ownership exceeded its physical bound.
    Memory(crate::memory::MemoryError),
    /// The ation failed validation. Carries `InvalidationError`.
    Invalidation(InvalidationError),
    /// Another stream pull is already in progress.
    ConcurrentPull,
    /// No further generation can be allocated without exceeding its range.
    GenerationExhausted,
    /// The subscriber’s owning source has closed.
    SubscriptionEnded,
}

#[derive(Clone, Copy)]
/// Variants of query stage used by reactivity query.
enum QueryStage {
    Initial,
    NeedEvaluation,
    Evaluating,
    EvaluationActive,
    Waiting,
}

/// Typed query state used by reactivity query.
///
/// # Type parameters
/// - `A`: Application value type. Bound or type: `Send + 'static`.
struct QueryState<A: Send + 'static> {
    stage: QueryStage,
    generation: Option<NonZeroU64>,
    previous_success: Option<SharedValue<A>>,
    seen_revision: Option<NonZeroU64>,
}

/// Caller-selected simultaneous query descriptions and open readers.
#[derive(Clone, Copy, Debug)]
pub struct ReactiveQueryMemoryCapacity {
    /// Maximum query instances admitted by the selected memory.
    pub queries: usize,
    /// Maximum dependency keys retained by each query.
    pub keys_per_query: usize,
    /// Maximum simultaneously retained query-reader records.
    pub readers: usize,
    /// Cells retained by current successes, escaped observers and pending evaluations.
    pub results: usize,
    /// Cells retained by expected errors, cleanup errors and pending evaluations.
    pub errors: usize,
    /// Simultaneously retained compound outcomes, including active evaluations.
    pub cleanup_outcomes: usize,
    /// Later cleanup failures retained per outcome, plus an overflow summary.
    pub cleanup_entries: usize,
    /// Concrete evaluator frame layout selected before constructing query work.
    pub evaluator_layout: std::alloc::Layout,
}
/// Startup-provisioned payload, cursor and operation authority.
pub struct ReactiveQueryMemory<A: Send + 'static, E: Send + 'static> {
    keys: crate::memory::SlotPool<'static, crate::memory::FixedVector<'static, InvalidationKey>>,
    evaluators: crate::memory::FramePool<'static>,
    operations: crate::memory::SharedFrameValue<QueryOperations<A, E>>,
}
struct QueryOperations<A: Send + 'static, E: Send + 'static> {
    states: crate::memory::FramePool<'static>,
    outcomes: crate::cache::PreparedOutcomePool<A, E>,
    recipes: crate::memory::FramePool<'static>,
    cleanup: crate::PreparedCleanupConfig<ReactiveQueryError>,
    execution: crate::PreparedScopedExecution<ReactiveQueryError>,
}
impl<A: Send + 'static, E: Send + 'static> QueryOperations<A, E> {
    fn construction<R>(
        &self,
    ) -> Result<crate::EffectConstruction<R, ReactiveQueryError>, crate::memory::MemoryError> {
        crate::effect! {construction;pool:&self.recipes,on_capacity:ReactiveQueryError::Memory,}
    }
    fn subscription<R>(
        &self,
    ) -> Result<crate::EffectConstruction<R, crate::PubSubError>, crate::memory::MemoryError> {
        crate::effect! {construction;pool:&self.recipes,on_capacity:crate::PubSubError::Memory,}
    }
}
impl<A: Send + 'static, E: Send + 'static> ReactiveQueryMemory<A, E> {
    /// Checked regional storage demand for `ReactiveQueryMemory::prepare`, excluding allocator
    /// headers, alignment padding, and caller-supplied recipe/cleanup/execution pools.
    ///
    /// # Errors
    /// Returns a memory error if any query, reader, outcome, key-vector, or evaluator layout overflows.
    pub fn storage_bytes(
        limits: ReactiveQueryMemoryCapacity,
    ) -> Result<crate::memory::Bytes, crate::memory::MemoryError> {
        use std::alloc::Layout;

        crate::memory::FramePool::storage_bytes(1, Layout::new::<QueryOperations<A, E>>())?
            .checked_add(crate::memory::FramePool::storage_bytes(
                limits.readers,
                Layout::new::<crate::internal::destruction::MetadataLock<QueryState<A>>>(),
            )?)?
            .checked_add(crate::cache::PreparedOutcomePool::<A, E>::storage_bytes(
                &crate::cache::PreparedOutcomeCapacity {
                    active: limits.readers,
                    values: limits.results,
                    errors: limits.errors,
                    cleanup: limits.cleanup_outcomes,
                    retained: limits.cleanup_entries,
                },
            )?)?
            .checked_add(crate::memory::SlotPool::<
                crate::memory::FixedVector<'static, InvalidationKey>,
            >::storage_bytes(limits.queries)?)?
            .checked_add(
                crate::memory::FixedVector::<'_, InvalidationKey>::storage_bytes(
                    limits.keys_per_query,
                )?
                .checked_mul(limits.queries)?,
            )?
            .checked_add(crate::memory::FramePool::storage_bytes(
                limits.queries,
                limits.evaluator_layout,
            )?)
    }
    ///
    /// # Errors
    ///
    /// Propagates selected-region allocation, layout and capacity failures, or
    /// refusal to retain the selected recipe, cleanup or execution storage.
    pub fn prepare(
        memory: &crate::memory::PreparedMemory<'static>,
        region: crate::memory::RegionId,
        limits: ReactiveQueryMemoryCapacity,
        recipes: &crate::memory::FramePool<'static>,
        cleanup: &crate::PreparedCleanupConfig<ReactiveQueryError>,
        execution: &crate::PreparedScopedExecution<ReactiveQueryError>,
    ) -> Result<Self, crate::memory::MemoryError> {
        use std::alloc::Layout;

        let control = memory.frames(region, 1, Layout::new::<QueryOperations<A, E>>())?;
        let states = memory.frames(
            region,
            limits.readers,
            Layout::new::<crate::internal::destruction::MetadataLock<QueryState<A>>>(),
        )?;
        let outcomes = crate::cache::PreparedOutcomePool::prepare(
            memory,
            region,
            &crate::cache::PreparedOutcomeCapacity {
                active: limits.readers,
                values: limits.results,
                errors: limits.errors,
                cleanup: limits.cleanup_outcomes,
                retained: limits.cleanup_entries,
            },
        )?;
        let operations = control.reserve()?.initialize_shared(QueryOperations {
            states,
            outcomes,
            recipes: recipes.try_clone()?,
            cleanup: cleanup.try_clone()?,
            execution: execution.try_clone()?,
        });
        Ok(Self {
            keys: memory.slots(region, limits.queries, |_| {
                crate::memory::FixedVector::prepare(
                    memory.allocator(region)?,
                    limits.keys_per_query,
                )
            })?,
            evaluators: memory.frames(region, limits.queries, limits.evaluator_layout)?,
            operations,
        })
    }
    ///
    /// # Errors
    ///
    /// Returns a memory refusal if any retained ownership handle cannot be copied.
    /// The original owner and its stored state remain unchanged.
    pub fn try_clone(&self) -> Result<Self, crate::memory::MemoryError> {
        Ok(Self {
            keys: self.keys.try_clone()?,
            evaluators: self.evaluators.try_clone()?,
            operations: self.operations.try_clone()?,
        })
    }
}
type QueryStateOwner<A> =
    crate::memory::SharedFrameValue<crate::internal::destruction::MetadataLock<QueryState<A>>>;

const fn initial_state<A: Send + 'static>() -> QueryState<A> {
    QueryState {
        stage: QueryStage::Initial,
        generation: None,
        previous_success: None,
        seen_revision: None,
    }
}
enum QueryStep<A: Send + 'static, E: Send + 'static> {
    Immediate(Chunk<AsyncResult<A, E>>),
    Evaluate(NonZeroU64),
    Wait,
}
fn advance<A: Send + 'static, E: Send + 'static>(
    state: &QueryStateOwner<A>,
) -> Result<QueryStep<A, E>, ReactiveQueryError> {
    let mut state = state.value().lock();
    match state.stage {
        QueryStage::Initial => {
            state.stage = QueryStage::NeedEvaluation;
            Ok(QueryStep::Immediate(Chunk::One(AsyncResult::Initial)))
        }
        QueryStage::NeedEvaluation => {
            let generation = state
                .generation
                .map_or(Some(NonZeroU64::MIN), |value| {
                    value.get().checked_add(1).and_then(NonZeroU64::new)
                })
                .ok_or(ReactiveQueryError::GenerationExhausted)?;
            let previous_success = state
                .previous_success
                .as_ref()
                .map(SharedValue::try_clone)
                .transpose()
                .map_err(ReactiveQueryError::Memory)?;
            state.generation = Some(generation);
            state.stage = QueryStage::Evaluating;
            Ok(QueryStep::Immediate(Chunk::One(AsyncResult::Running {
                generation,
                refreshing: previous_success.is_some(),
                previous_success,
            })))
        }
        QueryStage::Evaluating => {
            let generation = state.generation.ok_or(ReactiveQueryError::ConcurrentPull)?;
            state.stage = QueryStage::EvaluationActive;
            Ok(QueryStep::Evaluate(generation))
        }
        QueryStage::EvaluationActive => Err(ReactiveQueryError::ConcurrentPull),
        QueryStage::Waiting => Ok(QueryStep::Wait),
    }
}
fn settle<A: Send + 'static, E: Send + 'static>(
    state: &QueryStateOwner<A>,
    generation: NonZeroU64,
    before: Option<NonZeroU64>,
    after: Option<NonZeroU64>,
    outcome: Exit<SharedValue<A>, SharedValue<E>>,
) -> Result<Chunk<AsyncResult<A, E>>, ReactiveQueryError> {
    let mut state = state.value().lock();
    if state.generation != Some(generation) || !matches!(state.stage, QueryStage::EvaluationActive)
    {
        return Ok(Chunk::Values(Vec::new()));
    }
    let previous_success = state
        .previous_success
        .as_ref()
        .map(SharedValue::try_clone)
        .transpose()
        .map_err(ReactiveQueryError::Memory)?;
    let success = match &outcome {
        Exit::Success(value) => Some(value.try_clone().map_err(ReactiveQueryError::Memory)?),
        Exit::Fail(_) | Exit::Die(_) | Exit::Interrupted | Exit::FinalizationFailed(_) => None,
    };
    if let Some(value) = success {
        state.previous_success = Some(value);
    }
    state.seen_revision = after;
    state.stage = if after == before {
        QueryStage::Waiting
    } else {
        QueryStage::NeedEvaluation
    };
    Ok(Chunk::One(AsyncResult::Settled {
        generation,
        outcome,
        previous_success,
    }))
}
fn observe<A: Send + 'static>(
    dependencies: &InvalidationKeys,
    state: &QueryStateOwner<A>,
    event: SubscriptionEvent<InvalidationBatch>,
) -> Result<(), ReactiveQueryError> {
    let relevant = match event {
        SubscriptionEvent::Item(batch) => {
            let seen = state.value().lock().seen_revision;
            Some(batch.revision) > seen
                && batch
                    .keys
                    .iter()
                    .any(|key| dependencies.binary_search(key).is_ok())
        }
        SubscriptionEvent::Lagged(_) => true,
        SubscriptionEvent::End => return Err(ReactiveQueryError::SubscriptionEnded),
    };
    if relevant {
        state.value().lock().stage = QueryStage::NeedEvaluation;
    }
    Ok(())
}
struct EvaluationReset<'a, A: Send + 'static> {
    state: &'a QueryStateOwner<A>,
    generation: NonZeroU64,
}
impl<A: Send + 'static> Drop for EvaluationReset<'_, A> {
    fn drop(&mut self) {
        let mut state = self.state.value().lock();
        if state.generation == Some(self.generation)
            && matches!(state.stage, QueryStage::EvaluationActive)
        {
            state.stage = QueryStage::NeedEvaluation;
        }
    }
}
struct QueryCursor<A: Send + 'static> {
    subscription: Subscription<InvalidationBatch>,
    state: QueryStateOwner<A>,
}

struct QueryEvaluator<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static> {
    owner: crate::memory::ErasedSharedFrame,
    invoke: fn(&crate::memory::ErasedSharedFrame) -> Effect<A, E, R>,
}
impl<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static> QueryEvaluator<A, E, R> {
    fn try_clone(&self) -> Result<Self, crate::memory::MemoryError> {
        Ok(Self {
            owner: self.owner.try_clone()?,
            invoke: self.invoke,
        })
    }
    fn call(&self) -> Effect<A, E, R> {
        (self.invoke)(&self.owner)
    }
    fn new<F: Fn() -> Effect<A, E, R> + Send + Sync + 'static>(
        frame: crate::memory::FrameReservation<'static, F>,
        evaluate: F,
    ) -> Self {
        fn invoke<
            A: Send + 'static,
            E: Send + 'static,
            R: Send + Sync + 'static,
            F: Fn() -> Effect<A, E, R> + Send + Sync + 'static,
        >(
            owner: &crate::memory::ErasedSharedFrame,
        ) -> Effect<A, E, R> {
            // SAFETY: construction stamps precisely F into this retained frame.
            unsafe { owner.typed_ref_unchecked::<F>()() }
        }
        Self {
            owner: frame.initialize_shared(evaluate).into_erased(),
            invoke: invoke::<A, E, R, F>,
        }
    }
}

/// An inert description of a query and its stable invalidation dependencies.
///
/// Each stream open creates independent state and subscribes before the first
/// evaluation. The evaluation itself remains an Effect in R.
///
/// # Type parameters
/// - `A`: Application value type. Bound or type: `Send + 'static`.
/// - `E`: Domain-error type. Bound or type: `Send + 'static`.
/// - `R`: Environment type. Bound or type: `Send + Sync + 'static`.
pub struct ReactiveQuery<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static> {
    registry: InvalidationRegistry,
    dependencies: InvalidationKeys,
    evaluate: QueryEvaluator<A, E, R>,
    memory: crate::memory::SharedFrameValue<QueryOperations<A, E>>,
}

impl<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static> ReactiveQuery<A, E, R> {
    ///
    /// # Returns
    /// Type: `Self`.
    ///
    /// # Errors
    ///
    /// Returns a memory refusal if any retained ownership handle cannot be copied.
    /// The original owner and its stored state remain unchanged.
    pub fn try_clone(&self) -> Result<Self, crate::memory::MemoryError> {
        Ok(Self {
            registry: self.registry.try_clone()?,
            dependencies: self.dependencies.try_clone()?,
            evaluate: self.evaluate.try_clone()?,
            memory: self.memory.try_clone()?,
        })
    }
}

impl<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static> ReactiveQuery<A, E, R> {
    /// Admit a fresh query in startup-provisioned storage before normalizing
    /// dependency input. The registry also needs prepared subscription and
    /// revision storage. The evaluator stays inert until the evaluation stage.
    ///
    /// # Errors
    ///
    /// Returns a memory error if stored invalidation is missing, query admission
    /// is refused, or dependency keys exceed the selected storage.
    pub fn new<F>(
        registry: InvalidationRegistry,
        dependencies: impl IntoIterator<Item = InvalidationKey>,
        evaluate: F,
        memory: &ReactiveQueryMemory<A, E>,
    ) -> Result<Self, ReactiveQueryError>
    where
        F: Fn() -> Effect<A, E, R> + Send + Sync + 'static,
    {
        if !registry.has_stored_invalidation() {
            return Err(ReactiveQueryError::Memory(
                crate::memory::MemoryError::MissingRuntimeStorage,
            ));
        }
        let operations = memory
            .operations
            .try_clone()
            .map_err(ReactiveQueryError::Memory)?;
        let frame = memory
            .evaluators
            .reserve::<F>()
            .map_err(ReactiveQueryError::Memory)?;
        let buffer = memory.keys.checkout().map_err(ReactiveQueryError::Memory)?;
        let dependencies = InvalidationKeys::from_iter_in(dependencies, buffer)
            .map_err(ReactiveQueryError::Memory)?;
        Ok(Self {
            registry,
            dependencies,
            evaluate: QueryEvaluator::new(frame, evaluate),
            memory: operations,
        })
    }

    /// Admit a query using the selected memory authority.
    ///
    /// # Errors
    ///
    /// Returns the same missing-storage or admission failures as [`Self::new`].
    pub fn new_with_memory<F>(
        registry: InvalidationRegistry,
        dependencies: impl IntoIterator<Item = InvalidationKey>,
        evaluate: F,
        memory: &ReactiveQueryMemory<A, E>,
    ) -> Result<Self, ReactiveQueryError>
    where
        F: Fn() -> Effect<A, E, R> + Send + Sync + 'static,
    {
        Self::new(registry, dependencies, evaluate, memory)
    }

    /// The first pull publishes Initial, the second Running, and the third
    /// evaluates. Later pulls wait for relevant invalidations. A lagged bounded
    /// subscription forces resnapshot/reload rather than losing an update.
    #[must_use]
    /// # Type parameters
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    /// - `R`: Environment type.
    ///
    /// # Returns
    /// Type: `Stream<AsyncResult<A, E>, ReactiveQueryError, R>`.
    /// Returns a scoped stream with the declared item, error, and environment types.
    pub fn stream(&self) -> Stream<AsyncResult<A, E>, ReactiveQueryError, R> {
        regional_stream(self, self.memory.value())
    }
}

fn regional_stream<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static>(
    query: &ReactiveQuery<A, E, R>,
    memory: &QueryOperations<A, E>,
) -> Stream<AsyncResult<A, E>, ReactiveQueryError, R> {
    let storage = match memory.construction() {
        Ok(storage) => storage,
        Err(error) => {
            return Stream::capacity_refused(error, ReactiveQueryError::Memory);
        }
    };
    let query = match query.try_clone() {
        Ok(query) => query,
        Err(error) => {
            return Stream::capacity_refused(error, storage.on_capacity);
        }
    };
    let reads = match query.try_clone() {
        Ok(query) => query,
        Err(error) => {
            return Stream::capacity_refused(error, storage.on_capacity);
        }
    };
    let acquire = crate::effect_future! {exit_with_context;storage:&storage,body:move |environment,native| {
        let admitted=query.try_clone().and_then(|query| {
            let frame=query.memory.value().states.reserve::<crate::internal::destruction::MetadataLock<QueryState<A>>>()?;
            Ok((query,frame))
        });
        async move {
            let (query,frame)=match admitted {Ok(value)=>value,Err(error)=>return Exit::Fail(ReactiveQueryError::Memory(error))};
            match native.run(query.registry.subscribe(),environment).await.into_failure::<QueryCursor<A>>() {
                Ok(subscription)=>Exit::Success(QueryCursor {subscription,state:frame.initialize_shared(crate::internal::destruction::MetadataLock::new(initial_state()))}),
                Err(failure)=>failure.map_error(ReactiveQueryError::Invalidation),
            }
        }
    },};
    crate::stream! {pull_future;storage:&storage,cleanup:&memory.cleanup,pull:acquire,
        read:move |resource| regional_pull(&reads,resource),
        release:|cursor,_,_,_|{cursor.subscription.close_now();drop(cursor);std::future::ready(Exit::Success(()))},
    }
}
fn regional_pull<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static>(
    query: &ReactiveQuery<A, E, R>,
    resource: ResourceValue<QueryCursor<A>>,
) -> Effect<Chunk<AsyncResult<A, E>>, ReactiveQueryError, R> {
    enum AdmissionError {
        Memory(crate::memory::MemoryError),
        Defect(crate::Defect),
    }
    let memory = query.memory.value();
    let storage = match memory.construction() {
        Ok(storage) => storage,
        Err(error) => return Effect::capacity_refused(error, ReactiveQueryError::Memory),
    };
    let query = match query.try_clone() {
        Ok(query) => query,
        Err(error) => return Effect::construction_refused(&storage, error),
    };
    crate::effect_future! {exit_with_context;storage:&storage,body:move |environment,native| {
        let admitted=(|| {
            let query=query.try_clone().map_err(AdmissionError::Memory)?;
            let resource=resource.try_clone().map_err(AdmissionError::Memory)?;
            let state=resource.with(|cursor|cursor.state.try_clone()).map_err(AdmissionError::Defect)?.map_err(AdmissionError::Memory)?;
            let memory = query.memory.value();
            let execution=memory.execution.try_clone().map_err(AdmissionError::Memory)?;
            let subscription=memory.subscription().map_err(AdmissionError::Memory)?;
            Ok::<_,AdmissionError>((query,resource,state,execution,subscription))
        })();
        async move {
            let (query,resource,state,execution,subscription)=match admitted {
                Ok(value)=>value,
                Err(AdmissionError::Memory(error))=>return Exit::Fail(ReactiveQueryError::Memory(error)),
                Err(AdmissionError::Defect(defect))=>return Exit::Die(defect),
            };
            native.run_scoped(&execution,ReactiveQueryError::Memory,move |_,native|async move {
                let memory = query.memory.value();
                loop {
                    let masked = match native.cancellation_is_masked() { Ok(masked) => masked, Err(error) => return Exit::Fail(ReactiveQueryError::Memory(error)) };
                            let cancellation = match native.cancellation() { Ok(token) => token, Err(error) => return Exit::Fail(ReactiveQueryError::Memory(error)) };
                            if !masked && cancellation.is_requested() { return Exit::Interrupted; }
                    if let Err(defect)=resource.with(|_|()){return Exit::Die(defect);}
                    match advance(&state) {
                        Ok(QueryStep::Immediate(chunk))=>return Exit::Success(chunk),
                        Err(error)=>return Exit::Fail(error),
                        Ok(QueryStep::Evaluate(generation))=>{
                            let _reset=EvaluationReset {state:&state,generation};
                            let publication = match memory.outcomes.reserve() {
                                Ok(publication) => publication,
                                Err(error) => return Exit::Fail(ReactiveQueryError::Memory(error)),
                            };
                            let before_keys=match query.dependencies.try_clone(){Ok(keys)=>keys,Err(error)=>return Exit::Fail(ReactiveQueryError::Memory(error))};
                            let after_keys=match query.dependencies.try_clone(){Ok(keys)=>keys,Err(error)=>return Exit::Fail(ReactiveQueryError::Memory(error))};
                            let before=match native.run(query.registry.revision_of(before_keys),environment.clone()).await.into_failure::<Chunk<AsyncResult<A,E>>>() {Ok(value)=>value,Err(failure)=>return failure.map_error(ReactiveQueryError::Invalidation)};
                            let evaluation = query.evaluate.call();
                            let on_capacity = evaluation.capacity_mapper();
                            let outcome = match native.try_run(evaluation, environment.clone()).await {
                                Ok(outcome) => outcome,
                                Err(error) => match on_capacity {
                                    Some(mapper) => runtime::capacity_failure(mapper, error),
                                    None => return Exit::Fail(ReactiveQueryError::Memory(error)),
                                },
                            };
                            let after=match native.run(query.registry.revision_of(after_keys),environment.clone()).await.into_failure::<Chunk<AsyncResult<A,E>>>() {Ok(value)=>value,Err(failure)=>return failure.map_error(ReactiveQueryError::Invalidation)};
                            let masked = match native.cancellation_is_masked() { Ok(masked) => masked, Err(error) => return Exit::Fail(ReactiveQueryError::Memory(error)) };
                            let cancellation = match native.cancellation() { Ok(token) => token, Err(error) => return Exit::Fail(ReactiveQueryError::Memory(error)) };
                            if !masked && cancellation.is_requested() { return Exit::Interrupted; }
                            let outcome=publication.publish(outcome,None);
                            return match resource.with(|_| settle(&state, generation, before, after, outcome)) {
                                Ok(Ok(chunk)) => Exit::Success(chunk),
                                Ok(Err(error)) => Exit::Fail(error),
                                Err(defect) => Exit::Die(defect),
                            };
                        }
                        Ok(QueryStep::Wait)=>{
                            let next=match resource.with(|cursor|cursor.subscription.take_with_storage(&subscription)){Ok(next)=>next,Err(defect)=>return Exit::Die(defect)};
                            let event=match native.run(next,environment.clone()).await.into_failure::<Chunk<AsyncResult<A,E>>>() {Ok(event)=>event,Err(failure)=>return failure.map_error(|error|ReactiveQueryError::Invalidation(InvalidationError::PubSub(error)))};
                            if let Err(error)=observe(&query.dependencies,&state,event){return Exit::Fail(error);}
                        }
                    }
                }
            }).await
        }
    },}
}
