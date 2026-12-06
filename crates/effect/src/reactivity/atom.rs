//! Typed reactive atom descriptions and dependencies.

use super::{AsyncResult, AtomId, AtomKind, AtomReadContext, AtomRegistry, AtomRegistryError};
use super::{InvalidationBatch, InvalidationError};
use crate::memory::{ErasedSharedFrame, FramePool, MemoryError, RegionAllocator};
use crate::pub_sub::{Subscription, SubscriptionEvent};
use crate::{
    Effect, Exit, Fiber, HasTaskSpawner, PubSubError, PubSubOverflow, PubSubShutdown,
    ResourceValue, Scope, Semaphore, SemaphoreError, SubscriptionRef,
};
use crate::{
    effect, effect_die, effect_map, effect_map_error, effect_resource, effect_scope_acquire,
    effect_sync, effect_try_sync, effect_uninterruptible,
};
use std::marker::PhantomData;
use std::num::NonZeroUsize;
use std::sync::{Arc, Mutex};

type RefreshStart<A> = (
    std::num::NonZeroU64,
    Option<crate::SharedValue<A>>,
    AtomReadContext,
);

/// Live evaluators use Rust trait-object dispatch. Hydration transfers only
/// encoded state, never this callback or its process-local vtable.
///
/// # Type parameters
/// - `A`: Application value type.
/// - `E`: Domain-error type.
/// - `R`: Environment type.
type AtomEvaluator<A, E, R> = dyn Fn(AtomReadContext) -> Effect<A, E, R> + Send + Sync;
/// Type alias for atom read effect in reactivity atom.
///
/// # Type parameters
/// - `A`: Application value type.
/// - `E`: Domain-error type.
/// - `R`: Environment type.
pub type AtomReadEffect<A, E, R> =
    Effect<crate::PubSubValue<AsyncResult<A, AtomError<E>>>, AtomError<E>, R>;

#[derive(Debug)]
/// A typed read, write, or publication failure for an atom.
///
/// # Type parameters
/// - `E`: Domain-error type.
pub enum AtomError<E: Send + 'static> {
    /// Retaining prepared resource ownership exceeded its physical bound.
    Memory(crate::memory::MemoryError),
    /// Evaluating the reactive definition failed. Retains the `E` detail.
    Evaluation(E),
    /// The identity or definition registry rejected the operation. Retains the `AtomRegistryError` detail.
    Registry(AtomRegistryError),
    /// Publishing the committed change failed. Retains the `PubSubError` detail.
    Publication(PubSubError),
    /// The provider rejected work before accepting ownership. Retains the `SemaphoreError` detail.
    Admission(SemaphoreError),
    /// The status publication committed, but dependent invalidation failed.
    CommittedWithoutInvalidation(AtomRegistryError),
    /// A publication failed after observers acquired shared ownership of the evaluator error.
    ///
    /// Inspect the original error with `SharedValue::with`; the non-Clone error is retained
    /// instead of replacing it with an input-consumed failure.
    RetainedFailure(crate::SharedValue<Self>),
    /// An owned input was already consumed.
    InputConsumed,
}

/// Explicit capacities for derived status, evaluator, commit and observation controls.
pub struct AtomMemory<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static> {
    status: crate::SubscriptionRefMemory<AsyncResult<A, AtomError<E>>>,
    commit: crate::SemaphoreMemory,
    evaluators: FramePool<'static>,
    recipes: FramePool<'static>,
    allocator: &'static RegionAllocator<'static>,
    observations: usize,
    execution: crate::PreparedScopedExecution<AtomError<E>>,
    environment: PhantomData<fn() -> R>,
}
impl<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static> AtomMemory<A, E, R> {
    /// Retain caller-provisioned pools; evaluator layout and instance count are
    /// supplied by the evaluator pool, while observation buffers are bounded.
    /// # Errors
    /// Returns actual ownership admission refusal while retaining the selected descriptors.
    pub fn new(
        status: &crate::SubscriptionRefMemory<AsyncResult<A, AtomError<E>>>,
        commit: &crate::SemaphoreMemory,
        evaluators: &FramePool<'static>,
        recipes: &FramePool<'static>,
        allocator: &'static RegionAllocator<'static>,
        observations: usize,
        execution: &crate::PreparedScopedExecution<AtomError<E>>,
    ) -> Result<Self, MemoryError> {
        Ok(Self {
            status: status.try_clone()?,
            commit: commit.try_clone()?,
            evaluators: evaluators.try_clone()?,
            recipes: recipes.try_clone()?,
            allocator,
            observations,
            execution: execution.try_clone()?,
            environment: PhantomData,
        })
    }
    /// Retain this exact descriptor with checked pool owner admission.
    ///
    /// # Errors
    ///
    /// Returns a memory refusal if any retained ownership handle cannot be copied.
    /// The original owner and its stored state remain unchanged.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Self::new(
            &self.status,
            &self.commit,
            &self.evaluators,
            &self.recipes,
            self.allocator,
            self.observations,
            &self.execution,
        )
    }
}

enum Evaluator<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static> {
    Ordinary(Arc<AtomEvaluator<A, E, R>>),
    Regional {
        owner: ErasedSharedFrame,
        invoke: fn(&ErasedSharedFrame, AtomReadContext) -> Effect<A, E, R>,
    },
}
impl<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static> Evaluator<A, E, R> {
    fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(match self {
            Self::Ordinary(owner) => Self::Ordinary(Arc::clone(owner)),
            Self::Regional { owner, invoke } => Self::Regional {
                owner: owner.try_clone()?,
                invoke: *invoke,
            },
        })
    }
    fn call(&self, context: AtomReadContext) -> Effect<A, E, R> {
        match self {
            Self::Ordinary(owner) => owner(context),
            Self::Regional { owner, invoke } => invoke(owner, context),
        }
    }
    fn regional<F>(evaluate: F, pool: &FramePool<'static>) -> Result<Self, MemoryError>
    where
        F: Fn(AtomReadContext) -> Effect<A, E, R> + Send + Sync + 'static,
    {
        fn invoke<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static, F>(
            owner: &ErasedSharedFrame,
            context: AtomReadContext,
        ) -> Effect<A, E, R>
        where
            F: Fn(AtomReadContext) -> Effect<A, E, R> + Send + Sync + 'static,
        {
            // SAFETY: this private dispatcher is installed only with a frame
            // initialized from the identical concrete F in regional::<F>.
            let evaluate = unsafe { owner.typed_ref_unchecked::<F>() };
            evaluate(context)
        }
        let owner = pool
            .reserve::<F>()?
            .initialize_shared(evaluate)
            .into_erased();
        Ok(Self::Regional {
            owner,
            invoke: invoke::<A, E, R, F>,
        })
    }
}

/// A typed derived atom.
///
/// The evaluator reads sources through `AtomReadContext`,
/// so the graph records only dependencies used by that evaluation. Each atom
/// owns its status and commit gate; registries share neither values nor R.
///
/// # Type parameters
/// - `A`: Application value type.
/// - `E`: Domain-error type.
/// - `R`: Environment type.
pub struct Atom<A, E, R>
where
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    id: AtomId,
    registry: AtomRegistry,
    owner: std::num::NonZeroU64,
    status: SubscriptionRef<AsyncResult<A, AtomError<E>>>,
    evaluate: Evaluator<A, E, R>,
    context_memory: Option<(&'static RegionAllocator<'static>, usize)>,
    recipes: Option<FramePool<'static>>,
    execution: Option<crate::PreparedScopedExecution<AtomError<E>>>,
    commit: Semaphore,
}

impl<A, E, R> Atom<A, E, R>
where
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
{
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
            id: self.id.clone(),
            registry: self.registry.try_clone()?,
            owner: self.owner,
            status: self.status.try_clone()?,
            evaluate: self.evaluate.try_clone()?,
            context_memory: self.context_memory,
            recipes: self
                .recipes
                .as_ref()
                .map(FramePool::try_clone)
                .transpose()?,
            execution: self
                .execution
                .as_ref()
                .map(crate::PreparedScopedExecution::try_clone)
                .transpose()?,
            commit: self.commit.try_clone()?,
        })
    }
}

impl<A, E, R> Atom<A, E, R>
where
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    /// Register a fresh derived owner and describe its evaluator; evaluation starts only when refresh executes.
    /// # Errors
    /// Returns registry refusal if this atom cannot be registered under the supplied identity.
    pub fn new(
        registry: AtomRegistry,
        id: AtomId,
        capacity: NonZeroUsize,
        overflow: PubSubOverflow,
        evaluate: impl Fn(AtomReadContext) -> Effect<A, E, R> + Send + Sync + 'static,
    ) -> Result<Self, AtomRegistryError> {
        let owner = registry.register_owned(id.clone(), AtomKind::Derived)?;
        Ok(Self {
            id,
            registry,
            owner,
            status: SubscriptionRef::new(AsyncResult::Initial, capacity, overflow),
            evaluate: Evaluator::Ordinary(Arc::new(evaluate)),
            context_memory: None,
            recipes: None,
            execution: None,
            commit: Semaphore::full(NonZeroUsize::MIN),
        })
    }

    /// Admit callback and controls before the final graph registration.
    /// # Errors
    /// Returns memory, publication, semaphore or registry refusal before returning the registered atom.
    pub fn new_with_memory<F>(
        registry: AtomRegistry,
        id: AtomId,
        evaluate: F,
        storage: &AtomMemory<A, E, R>,
    ) -> Result<Self, AtomError<E>>
    where
        F: Fn(AtomReadContext) -> Effect<A, E, R> + Send + Sync + 'static,
    {
        let recipes = storage.recipes.try_clone().map_err(AtomError::Memory)?;
        let execution = storage.execution.try_clone().map_err(AtomError::Memory)?;
        let evaluate =
            Evaluator::regional(evaluate, &storage.evaluators).map_err(AtomError::Memory)?;
        let status = SubscriptionRef::new_with_memory(AsyncResult::Initial, &storage.status)
            .map_err(AtomError::Publication)?;
        let commit =
            Semaphore::new_with_memory(1, &storage.commit).map_err(AtomError::Admission)?;
        // Preflight context storage before publishing the definition. Each later
        // refresh admits fresh observations before starting its generation.
        let preflight = AtomReadContext::new_with_memory(
            registry.try_clone().map_err(AtomError::Memory)?,
            storage.allocator,
            storage.observations,
        )
        .map_err(AtomError::Memory)?;
        drop(preflight);
        let owner = registry
            .register_owned(id.clone(), AtomKind::Derived)
            .map_err(AtomError::Registry)?;
        Ok(Self {
            id,
            registry,
            owner,
            status,
            evaluate,
            commit,
            recipes: Some(recipes),
            context_memory: Some((storage.allocator, storage.observations)),
            execution: Some(execution),
        })
    }
    fn read_context(&self) -> Result<AtomReadContext, MemoryError> {
        let registry = self.registry.try_clone()?;
        match self.context_memory {
            Some((allocator, observations)) => {
                AtomReadContext::new_with_memory(registry, allocator, observations)
            }
            None => AtomReadContext::new(registry),
        }
    }

    #[must_use]
    /// Return the stable identity associated with this value.
    ///
    /// # Type parameters
    /// - `A`: Application value type.
    /// - `E`: Domain-error type.
    /// - `R`: Environment type.
    ///
    /// # Returns
    /// Type: `&AtomId`.
    pub const fn id(&self) -> &AtomId {
        &self.id
    }

    /// Share the registration identity for owner-checked dependency reads; does not borrow or inspect payload state.
    #[must_use]
    pub(crate) const fn registration_owner(&self) -> std::num::NonZeroU64 {
        self.owner
    }

    pub(crate) const fn registry(&self) -> &AtomRegistry {
        &self.registry
    }

    /// Read the selected state without assuming it has been modified.
    ///
    /// # Type parameters
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    /// - `R`: Environment type.
    ///
    /// # Returns
    /// Type: `AtomReadEffect<A, E, R>`.
    pub fn read(&self) -> AtomReadEffect<A, E, R> {
        effect_map_error! { program: self.status.read(), map: AtomError::Publication, }
    }

    #[must_use]
    /// Return the stream associated with this value.
    ///
    /// # Type parameters
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    /// - `R`: Environment type.
    ///
    /// # Returns
    /// Type: `crate::Stream<crate::PubSubValue<AsyncResult<A, AtomError<E>>>, PubSubError, R>`.
    pub fn stream(
        &self,
    ) -> crate::Stream<crate::PubSubValue<AsyncResult<A, AtomError<E>>>, PubSubError, R> {
        self.status.stream()
    }

    /// Lazily evaluate and publish a current derived generation using tracked dependency versions.
    ///
    /// Rejects a stale registration owner before calling the evaluator. Successful
    /// builds commit dependency edges and status atomically against observed versions;
    /// a raced/stale build cannot publish its value. A published evaluator failure is
    /// stored in settled status; publication rejection retains evaluator defects,
    /// interruption and cleanup outcomes in the refresh result. Notifications run
    /// outside graph locks and committed notification failures remain distinguishable.
    pub fn refresh(&self) -> Effect<(), AtomError<E>, R> {
        let atom = match (self).try_clone() {
            Ok(owner) => owner,
            Err(error) => return crate::effect_fail! { error: (AtomError::Memory)(error), },
        };
        {
            let __dsl_program = self.begin_refresh(atom);
            let atom = match (self).try_clone() {
                Ok(owner) => owner,
                Err(error) => return crate::effect_fail! { error: (AtomError::Memory)(error), },
            };
            effect! {
                           let __dsl_program = __dsl_program.clone(); let checked_atom = (atom).try_clone().map_err(AtomError::Memory); let atom = crate::effect_from_result! { once; result: checked_atom, }?; let (generation , previous, context) = __dsl_program?; {
                               let checked_atom = (atom).try_clone().map_err(AtomError::Memory); let atom = crate::effect_from_result! { once; result: checked_atom, }?;

                               {
                                   let selected_context = context.try_clone().map_err(AtomError::Memory);
                                   let selected_context = crate::effect_from_result! { once; result: selected_context, }?;
                                   let __dsl_program = effect_map_error! {
                                   program: atom.evaluate.call(selected_context)
                                   .materialize_exit(), map: |never: std::convert::Infallible| match never {}, }; effect! {
                                       let __dsl_program = __dsl_program.clone(); let checked_context = context.try_clone().map_err(AtomError::Memory); let checked_previous = previous.as_ref().map(crate::SharedValue::try_clone).transpose().map_err(AtomError::Memory); let checked_atom = (atom).try_clone().map_err(AtomError::Memory); let context = crate::effect_from_result! { once; result: checked_context, }?; let previous = crate::effect_from_result! { once; result: checked_previous, }?; let atom = crate::effect_from_result! { once; result: checked_atom, }?; let outcome = __dsl_program?; {
                                       let pending = Arc::new(Mutex::new(Some((outcome, previous))));
                                       let checked_atom = (atom).try_clone().map_err(AtomError::Memory); let atom = crate::effect_from_result! { once; result: checked_atom, }?;
                                       {
                                           let __dsl_program = effect_map_error! {
                                           program: atom.commit
                                           .acquire(NonZeroUsize::MIN), map: AtomError::Admission, }; effect! {
                                               let __dsl_program = __dsl_program.clone(); let checked_context = context.try_clone().map_err(AtomError::Memory); let pending = pending.clone(); let checked_atom = (atom).try_clone().map_err(AtomError::Memory); let context = crate::effect_from_result! { once; result: checked_context, }?; let atom = crate::effect_from_result! { once; result: checked_atom, }?; let permit = __dsl_program.clone()?; {
                                               let checked_atom = (atom).try_clone().map_err(AtomError::Memory); let atom = crate::effect_from_result! { once; result: checked_atom, }?;
                                                       let pending = Arc::clone(&pending);
                                               let commit = {
                                                   let __dsl_factory = move || {
                                                   let pending = pending
                                                       .lock()
                                                       .unwrap_or_else(std::sync::PoisonError::into_inner)
                                                       .take();
                                                   let Some((outcome, previous)) = pending else {
                                                       return crate::effect_from_result! { once; result: Err(
                                                           AtomError::InputConsumed,
                                                       ), };
                                                   };
                                                   if !atom.registry.is_current(&atom.id, generation) {
                                                       return crate::effect! { from_exit_once; exit: discard_value(outcome.map_error(AtomError::Evaluation)), };
                                                   }
                                                   let outcome=outcome.map_error(AtomError::Evaluation);
                                                   let observed=if matches!(&outcome,Exit::Success(_)) {
                                                       match context.collected() { Ok(observed)=>Some(observed), Err(error)=>return crate::effect_fail!{error:AtomError::Memory(error),}, }
                                                   }else{None};
                                                   let previous_for_stale=match previous.as_ref().map(crate::SharedValue::try_clone).transpose() {Ok(previous)=>previous,Err(error)=>return Effect::capacity_refused(error,AtomError::Memory)};
                                                   let status=AsyncResult::settle(generation,outcome,previous);
                                                   let rejected_status=match status.try_clone(){Ok(status)=>status,Err(error)=>return Effect::capacity_refused(error,AtomError::Memory)};
                                                   let rejected=Arc::new(Mutex::new(Some(rejected_status)));
                                                   let decision=Arc::new(Mutex::new(None));let captured=Arc::clone(&decision);let registry=match (atom.registry).try_clone() { Ok(owner) => owner, Err(error) => return crate::effect_fail! { error: (AtomError::Memory)(error), }, };let id=atom.id.clone();let commit_registry=match (registry).try_clone() { Ok(owner) => owner, Err(error) => return crate::effect_fail! { error: (AtomError::Memory)(error), }, };let commit_id=id.clone();let atom_for_stale=match (atom).try_clone() { Ok(owner) => owner, Err(error) => return crate::effect_fail! { error: (AtomError::Memory)(error), }, };
                                                   {
                                                       let __dsl_program = effect_map_error! { program: effect_map_error! { program: atom.status.set_with_guard(status,move|_|{let result=commit_registry.commit_evaluation(&commit_id,generation,observed.as_ref());let accepted=matches!(&result,Ok((true,_)));*captured.lock().unwrap_or_else(std::sync::PoisonError::into_inner)=Some(result);accepted}), map: AtomError::Publication, }.materialize_exit(), map: |never:std::convert::Infallible|match never{}, }; effect! {
                                                       let __dsl_program = __dsl_program.clone(); let decision = decision.clone(); let id = id.clone(); let checked_previous_for_stale = previous_for_stale.as_ref().map(crate::SharedValue::try_clone).transpose().map_err(AtomError::Memory); let rejected = rejected.clone(); let checked_registry = (registry).try_clone().map_err(AtomError::Memory); let checked_atom_for_stale = (atom_for_stale).try_clone().map_err(AtomError::Memory); let previous_for_stale = crate::effect_from_result! { once; result: checked_previous_for_stale, }?; let atom_for_stale = crate::effect_from_result! { once; result: checked_atom_for_stale, }?; let registry = crate::effect_from_result! { once; result: checked_registry, }?; let publication = __dsl_program?; (move || {
                                                       let retained=rejected.lock().unwrap_or_else(std::sync::PoisonError::into_inner).take();
                                                       let decision=decision.lock().unwrap_or_else(std::sync::PoisonError::into_inner).take();
                                                       if !matches!(&publication,Exit::Success(_)){let outcome=rejected_outcome(retained);let result={ let __dsl_program = crate::effect! { from_exit_once; exit: outcome, }; let __dsl_cleanup = crate::effect! { from_exit_once; exit: discard_value(publication), }; effect_resource! { acquire: effect_sync! { body: || (), }, release: move |(), _| __dsl_cleanup.clone(), body: move |_| __dsl_program.clone(), } };return match decision{Some(Ok((true,keys)))=>{ let __dsl_cleanup = effect_map_error! { program: registry.notify(keys), map: AtomError::CommittedWithoutInvalidation, }; effect_resource! { acquire: effect_sync! { body: || (), }, release: move |(), _| __dsl_cleanup.clone(), body: move |_| result.clone(), } },Some(Err(error))=>{ let __dsl_cleanup = crate::effect_from_result! { once; result: Err(AtomError::Registry(error)), }; effect_resource! { acquire: effect_sync! { body: || (), }, release: move |(), _| __dsl_cleanup.clone(), body: move |_| result.clone(), } },Some(Ok((false,_)))|None=>result};}
                                                       match decision{
                                                           Some(Ok((true,keys)))=>effect_map_error! { program: registry.notify(keys), map: AtomError::CommittedWithoutInvalidation, },
                                                           Some(Ok((false,keys)))=>{
                                                               let outcome=rejected_outcome(retained);
                                                               if !registry.owns_evaluation(&id,generation){return crate::effect! { from_exit_once; exit: outcome, };}
                                                               let registry=match (registry).try_clone() { Ok(owner) => owner, Err(error) => return crate::effect_fail! { error: (AtomError::Memory)(error), }, };let previous=previous_for_stale;
                                                               {
                                                                   let __dsl_program = crate::effect! { from_exit_once; exit: outcome, }; let __dsl_cleanup = effect! {
            bind;
            program: effect_map_error! { program: atom_for_stale.status.set(AsyncResult::settle(generation,Exit::Interrupted,previous)), map: AtomError::Publication, },
            body: move|_| {
                let keys = match keys.try_clone() {
                    Ok(keys) => keys,
                    Err(error) => return crate::effect_fail! { error: AtomError::Memory(error), },
                };
                effect_map_error! { program: registry.notify(keys), map: AtomError::CommittedWithoutInvalidation, }
            },
            }; effect_resource! { acquire: effect_sync! { body: || (), }, release: move |(), _| __dsl_cleanup.clone(), body: move |_| __dsl_program.clone(), } }
                                                           },
                                                           Some(Err(error))=>{
                                                               let error=AtomError::Registry(error);let previous=previous_for_stale;
                                                               // Preserve evaluator failures and append registry/settlement failures.
                                                               { let __dsl_program = { let __dsl_program = crate::effect! { from_exit_once; exit: rejected_outcome(retained), }; let __dsl_cleanup = crate::effect_from_result! { once; result: Err(error), }; effect_resource! { acquire: effect_sync! { body: || (), }, release: move |(), _| __dsl_cleanup.clone(), body: move |_| __dsl_program.clone(), } }; let __dsl_cleanup = effect_map! { program: effect_map_error! { program: atom_for_stale.status.set(AsyncResult::settle(generation,Exit::Interrupted,previous)), map: AtomError::Publication, }, map: |_|(), }; effect_resource! { acquire: effect_sync! { body: || (), }, release: move |(), _| __dsl_cleanup.clone(), body: move |_| __dsl_program.clone(), } }
                                                           },
                                                           None=>crate::effect_from_result! { once; result: Err(AtomError::InputConsumed), },
                                                       }
                                                   })()? } }
                                               }; effect! { __dsl_factory()? } };
                                               { let __dsl_program = effect_uninterruptible! { program: commit, }; let __dsl_cleanup = effect_sync! { once; body: move || drop(permit), }; effect_resource! { acquire: effect_sync! { body: || (), }, release: move |(), _| __dsl_cleanup.clone(), body: move |_| __dsl_program.clone(), } }
                                           }? } }
                                   }? } }
                           }? }
        }
    }

    fn begin_refresh(&self, atom: Self) -> Effect<RefreshStart<A>, AtomError<E>, R> {
        {
            let __dsl_program = effect_map_error! {
            program: crate::effect_permit! { acquire; semaphore: &self.commit, count: NonZeroUsize::MIN, }, map: AtomError::Admission, };
            effect! {
                let __dsl_program = __dsl_program.clone(); let checked_atom = (atom).try_clone().map_err(AtomError::Memory); let atom = crate::effect_from_result! { once; result: checked_atom, }?; let permit = __dsl_program?; {
                let checked_atom = (atom).try_clone().map_err(AtomError::Memory); let atom = crate::effect_from_result! { once; result: checked_atom, }?;
                let beginning = {
                    let checked_atom_for_beginning = (atom).try_clone().map_err(AtomError::Memory); let atom_for_beginning = crate::effect_from_result! { once; result: checked_atom_for_beginning, }?;
                    let __dsl_program = effect_try_sync! {
                    body: {
                        let atom = atom_for_beginning;
                        move || {
                            let context=atom.read_context().map_err(AtomError::Memory)?;
                            atom.registry
                                .begin_evaluation_owned(&atom.id, atom.owner)
                                .map(|generation| (generation,context))
                                .map_err(AtomError::Registry)
                        }
                    }, on_error: std::convert::identity, }; effect! {
                        let __dsl_program = __dsl_program.clone(); let checked_atom = (atom).try_clone().map_err(AtomError::Memory); let atom = crate::effect_from_result! { once; result: checked_atom, }?; let (generation, context) = __dsl_program?; {
                    let checked_atom = atom.try_clone().map_err(AtomError::Memory);
                    let atom = crate::effect_from_result! { once; result: checked_atom, }?;
                    let snapshot = effect_map_error! { program: atom.status.read(), map: AtomError::Publication, };
                    effect! { bind; program: snapshot, body: move |snapshot| {
                        let previous = match snapshot.current_success().map(crate::SharedValue::try_clone).transpose() {
                            Ok(previous) => previous,
                            Err(error) => return Effect::capacity_refused(error, AtomError::Memory),
                        };
                        let previous_success = match previous.as_ref().map(crate::SharedValue::try_clone).transpose() {
                            Ok(previous) => previous,
                            Err(error) => return Effect::capacity_refused(error, AtomError::Memory),
                        };
                        let context = match context.try_clone() {
                            Ok(context) => context,
                            Err(error) => return Effect::capacity_refused(error, AtomError::Memory),
                        };
                        let running = AsyncResult::Running { generation, refreshing: previous.is_some(), previous_success };
                        let settled = crate::internal::destruction::MetadataLock::new(Some((generation, previous, context)));
                        effect! { bind;
                            program: effect_map_error! { program: atom.status.set(running), map: AtomError::Publication, },
                            body: move |_| settled.lock().take().map_or_else(|| { crate::effect_fail! { error: AtomError::InputConsumed, } }, |value| { crate::effect_from_result! { once; result: Ok(value), } }),
                        }
                    }, }
                }? } };
                { let __dsl_cleanup = effect_sync! { once; body: move || drop(permit), }; effect_resource! { acquire: effect_sync! { body: || (), }, release: move |(), _| __dsl_cleanup.clone(), body: move |_| beginning.clone(), } }
            }? }
        }
    }

    /// Lazily shut down this status channel and remove only the registration owned by this handle.
    ///
    /// A replacement ID is preserved. Shutdown and graph notification failures retain
    /// their typed channels, and cleanup is protected from interruption.
    pub fn dispose(&self, mode: PubSubShutdown) -> Effect<(), AtomError<E>, R> {
        let atom = match (self).try_clone() {
            Ok(owner) => owner,
            Err(error) => return crate::effect_fail! { error: (AtomError::Memory)(error), },
        };
        {
            let __dsl_program = effect_map_error! {
            program: self.commit
            .acquire(NonZeroUsize::MIN), map: AtomError::Admission, };
            effect! {
                let __dsl_program = __dsl_program.clone(); let checked_atom = (atom).try_clone().map_err(AtomError::Memory); let atom = crate::effect_from_result! { once; result: checked_atom, }?; let permit = __dsl_program.clone()?; {
                let checked_atom = (atom).try_clone().map_err(AtomError::Memory); let atom = crate::effect_from_result! { once; result: checked_atom, }?;
                let release = {
                    let __dsl_program = effect_map_error! {
                    program: atom
                    .status
                    .shutdown(mode), map: AtomError::Publication, }; effect! {
                        let __dsl_program = __dsl_program.clone(); let checked_atom = (atom).try_clone().map_err(AtomError::Memory); let atom = crate::effect_from_result! { once; result: checked_atom, }?; let _ = __dsl_program?; {
                        effect_map! {
                            program: effect_map_error! {
                            program: atom.registry
                            .remove_owned(atom.id.clone(), Some(atom.owner)), map: AtomError::Registry, }, map: |_| (), }
                    }? } };
                { let __dsl_program = effect_uninterruptible! { program: release, }; let __dsl_cleanup = effect_sync! { once; body: move || drop(permit), }; effect_resource! { acquire: effect_sync! { body: || (), }, release: move |(), _| __dsl_cleanup.clone(), body: move |_| __dsl_program.clone(), } }
            }? }
        }
    }

    /// Register observation before the first refresh. The scope owns the
    /// subscription and the driver fiber; closing it cancels and joins the
    /// driver through the `TaskSpawner` supplied by R.
    ///
    /// # Type parameters
    /// - `A`: Application value type.
    /// - `E`: Domain-error type.
    /// - `R`: Environment type.
    ///
    /// # Parameters
    /// - `scope` (`&Scope<AtomError<E>>`): Owner that joins child work and releases resources at close.
    ///
    /// # Returns
    /// Type: `Effect<Fiber<(), AtomError<E>>, AtomError<E>, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub fn observe(
        &self,
        scope: &Scope<AtomError<E>>,
    ) -> Effect<Fiber<(), AtomError<E>>, AtomError<E>, R>
    where
        R: HasTaskSpawner,
    {
        let atom = match (self).try_clone() {
            Ok(owner) => owner,
            Err(error) => return crate::effect_fail! { error: (AtomError::Memory)(error), },
        };
        let scope = match scope.try_clone() {
            Ok(scope) => scope,
            Err(error) => return crate::effect_fail! { error: AtomError::Memory(error), },
        };
        let invalidations = match self.registry.invalidations() {
            Ok(invalidations) => invalidations,
            Err(error) => return crate::effect_fail! { error: AtomError::Memory(error), },
        };
        let subscription = effect_map_error! {
        program: invalidations.subscribe(), map: |error| AtomError::Registry(AtomRegistryError::Invalidation(error)), };
        {
            let __dsl_program = effect_scope_acquire! {
            scope: scope, acquire: subscription, release: |subscription| {
                            crate::Release::sync(move || {
                                subscription.close_now();
                            })
                        },
            };
            effect! {
            let __dsl_program = __dsl_program.clone(); let checked_atom = (atom).try_clone().map_err(AtomError::Memory); let checked_scope = scope.try_clone().map_err(AtomError::Memory); let scope = crate::effect_from_result! { once; result: checked_scope, }?; let atom = crate::effect_from_result! { once; result: checked_atom, }?; let resource = __dsl_program.clone()?; {
                        let checked_atom = (atom).try_clone().map_err(AtomError::Memory); let atom = crate::effect_from_result! { once; result: checked_atom, }?;
                        let driver = { let __dsl_program = atom.refresh(); let checked_atom = (atom).try_clone().map_err(AtomError::Memory); let atom = crate::effect_from_result! { once; result: checked_atom, }?; effect! { let __dsl_program = __dsl_program.clone(); let resource = resource.try_clone(); let checked_atom = (atom).try_clone().map_err(AtomError::Memory); let atom = crate::effect_from_result! { once; result: checked_atom, }?; let resource = crate::effect_from_result! { once; result: resource.map_err(AtomError::Memory), }?; let () = __dsl_program?; let checked_next_atom = (atom).try_clone().map_err(AtomError::Memory); let next_atom = crate::effect_from_result! { once; result: checked_next_atom, }?; drive_atom(next_atom, resource)? } };
                        crate::effect_scope! { fork; scope: scope, program: driver, }
                    }? }
        }
    }
}

///
/// # Type parameters
/// - `A`: Successful application-value type. Additional bound: `Send + 'static`.
/// - `E`: Expected application-error type. Additional bound: `Send + 'static`.
/// - `R`: Environment type supplying required capabilities. Additional bound: `HasTaskSpawner + Send + Sync + 'static`.
///
/// # Parameters
/// - `atom` (`Atom<A, E, R>`): The atom supplied to this operation.
/// - `subscription` (`ResourceValue<Subscription<InvalidationBatch>>`): The subscription supplied to this operation.
///
/// # Returns
/// Type: `Effect<(), AtomError<E>, R>`.
/// Returns a lazy `Effect` with the declared success, error, and environment types.
fn drive_atom<A, E, R>(
    atom: Atom<A, E, R>,
    subscription: ResourceValue<Subscription<InvalidationBatch>>,
) -> Effect<(), AtomError<E>, R>
where
    A: Send + 'static,
    E: Send + 'static,
    R: HasTaskSpawner + Send + Sync + 'static,
{
    {
        let __dsl_factory = move || {
            let atom = match (atom).try_clone() {
                Ok(owner) => owner,
                Err(error) => return crate::effect_fail! { error: (AtomError::Memory)(error), },
            };
            let subscription = match subscription.try_clone() {
                Ok(subscription) => subscription,
                Err(error) => {
                    return crate::effect_from_result! { once; result: Err(AtomError::Memory(error)), };
                }
            };
            let take = match subscription.with(super::super::pub_sub::Subscription::take::<R>) {
                Ok(take) => effect_map_error! {
                    program: take, map: |error| {
                    AtomError::Registry(AtomRegistryError::Invalidation(InvalidationError::PubSub(
                        error,
                    )))
                }, },
                Err(defect) => return effect_die! { defect: defect, },
            };
            {
                let __dsl_program = take;
                effect! {
                    let __dsl_program = __dsl_program.clone(); let subscription = subscription.try_clone(); let checked_atom = (atom).try_clone().map_err(AtomError::Memory); let atom = crate::effect_from_result! { once; result: checked_atom, }?; let subscription = crate::effect_from_result! { once; result: subscription.map_err(AtomError::Memory), }?; let event = __dsl_program.clone()?; (move || {
                    let relevant = match event {
                        SubscriptionEvent::Item(batch) => {
                            let dependencies = match atom.registry.dependencies_of(&atom.id) {
                                Ok(dependencies) => dependencies,
                                Err(error) => {
                                    return crate::effect_from_result! { once; result: Err(AtomError::Registry(error)), };
                                }
                            };
                            batch.keys.iter().any(|key| {
                                dependencies
                                    .iter()
                                    .any(|dependency| dependency.invalidation_key() == *key)
                            })
                        }
                        SubscriptionEvent::Lagged(_) => true,
                        SubscriptionEvent::End => return effect_sync! { body: || (), },
                    };
                    if relevant {
                        let atom_for_next = match (atom).try_clone() { Ok(owner) => owner, Err(error) => return crate::effect_fail! { error: (AtomError::Memory)(error), }, };
                        let subscription_for_next = subscription;
                        {
                            let __dsl_program = atom.refresh(); effect! {
                            let __dsl_program = __dsl_program.clone(); let subscription_for_next = subscription_for_next.try_clone(); let checked_atom_for_next = (atom_for_next).try_clone().map_err(AtomError::Memory); let atom_for_next = crate::effect_from_result! { once; result: checked_atom_for_next, }?; let subscription_for_next = crate::effect_from_result! { once; result: subscription_for_next.map_err(AtomError::Memory), }?; let () = __dsl_program.clone()?;
                            let checked_next_atom = (atom_for_next).try_clone().map_err(AtomError::Memory); let next_atom = crate::effect_from_result! { once; result: checked_next_atom, }?; drive_atom(next_atom, subscription_for_next)?
                        } }
                    } else {
                        drive_atom(match (atom).try_clone() { Ok(owner) => owner, Err(error) => return crate::effect_fail! { error: (AtomError::Memory)(error), }, }, subscription)
                    }
                })()? }
            }
        };
        effect! { __dsl_factory()? }
    }
}

/// Recover a rejected evaluator's full outcome while discarding only its success
/// value. Retain a shared error if publication already transferred ownership.
fn rejected_outcome<A: Send + 'static, E: Send + 'static>(
    status: Option<AsyncResult<A, AtomError<E>>>,
) -> Exit<(), AtomError<E>> {
    match status {
        Some(AsyncResult::Settled { outcome, .. }) => discard_value(outcome).map_error(|error| {
            error
                .try_into_owned()
                .unwrap_or_else(AtomError::RetainedFailure)
        }),
        Some(AsyncResult::Initial | AsyncResult::Running { .. }) | None => {
            Exit::Fail(AtomError::InputConsumed)
        }
    }
}

fn discard_value<A, E>(outcome: Exit<A, E>) -> Exit<(), E> {
    match outcome {
        Exit::Success(_) => Exit::Success(()),
        Exit::Fail(error) => Exit::Fail(error),
        Exit::Die(defect) => Exit::Die(defect),
        Exit::Interrupted => Exit::Interrupted,
        Exit::FinalizationFailed(details) => Exit::FinalizationFailed(details),
    }
}

#[cfg(test)]
mod correction_tests {
    use crate::{effect_resource, effect_sync, effect_try_sync, reactive_derived};
    use std::pin::pin;

    use super::*;
    use crate::{
        CleanupFailure, KeyDomain, KeyNamespace, KeySegment, PrimaryOutcome, PubSubOptions,
        ReplayPolicy, StableKey,
    };
    struct Domain;
    impl KeyDomain for Domain {
        const TAG: &'static str = "rejected-atom-test";
    }
    #[derive(Debug)]
    struct OwnedError(String);
    #[test]
    fn publication_rejection_preserves_owned_evaluator_and_cleanup_failures() -> Result<(), String>
    {
        futures_executor::block_on(async {
            let capacity = NonZeroUsize::MIN;
            let registry = AtomRegistry::new(PubSubOptions {
                capacity,
                overflow: PubSubOverflow::DropOldest,
                replay: ReplayPolicy::None,
            })
            .map_err(|error| format!("atom registry: {error:?}"))?;
            let namespace = KeyNamespace::<Domain>::new("atom")
                .map_err(|error| format!("atom namespace: {error:?}"))?;
            let id = AtomId::from_stable(
                StableKey::new(&namespace, [KeySegment::Text("derived".into())])
                    .map_err(|error| format!("derived atom identity: {error:?}"))?,
            );
            let evaluate = |_| {
                let __dsl_program = effect_try_sync! { body: { let __dsl_error = || OwnedError(String::from("evaluation")); move || Err(__dsl_error()) }, on_error: ::core::convert::identity, };
                let __dsl_cleanup = effect_try_sync! { body: { let __dsl_error = || OwnedError(String::from("cleanup")); move || Err(__dsl_error()) }, on_error: ::core::convert::identity, };
                effect_resource! { acquire: effect_sync! { body: || (), }, release: move |(), _| __dsl_cleanup.clone(), body: move |_| __dsl_program.clone(), }
            };
            let atom: Atom<(), OwnedError, ()> = reactive_derived! {
                registry: registry.try_clone().map_err(|error| error.to_string())?,
                id: id.clone(),
                capacity: capacity,
                overflow: PubSubOverflow::Backpressure,
                evaluate: evaluate,
            }
            .map_err(|error| format!("atom construction: {error:?}"))?;
            let Exit::Success(snapshot) = atom.status.subscribe().run(Arc::new(())).await else {
                return Err(String::from("atom status subscription must succeed"));
            };
            let subscription = snapshot.subscription;
            let future = atom.refresh().run(Arc::new(()));
            let future = pin!(future);
            let drain = async {
                let first = subscription.take::<()>().run(Arc::new(())).await;
                assert!(matches!(first, Exit::Success(_)));
                registry
                    .begin_evaluation(&id)
                    .map_err(|error| format!("begin evaluation: {error:?}"))?;
                while matches!(
                    subscription.take::<()>().run(Arc::new(())).await,
                    Exit::Success(SubscriptionEvent::Item(_))
                ) {}
                Ok::<(), String>(())
            };
            let drain = pin!(drain);
            let outcome = match futures_util::future::select(future, drain).await {
                futures_util::future::Either::Left((outcome, _)) => outcome,
                futures_util::future::Either::Right((result, _)) => {
                    result?;
                    return Err(String::from("drain cannot finish first"));
                }
            };
            assert!(
                matches!(outcome,Exit::FinalizationFailed(ref details) if matches!(&details.primary,PrimaryOutcome::Failed(AtomError::Evaluation(OwnedError(message))) if message=="evaluation")&&matches!(&details.first,CleanupFailure::ReleaseFailure(AtomError::Evaluation(OwnedError(message))) if message=="cleanup"))
            );
            Ok(())
        })
    }
    #[test]
    fn publication_failure_after_sharing_retains_the_original_typed_failure() -> Result<(), String>
    {
        let status = AsyncResult::<(), AtomError<OwnedError>>::settle(
            std::num::NonZeroU64::MIN,
            Exit::Fail(AtomError::Evaluation(OwnedError(String::from("published")))),
            None,
        );
        let published = status.try_clone().map_err(|error| error.to_string())?;
        let outcome = rejected_outcome(Some(status));
        let Exit::Fail(AtomError::RetainedFailure(error)) = outcome else {
            return Err(String::from(
                "shared publication must retain its typed failure",
            ));
        };
        assert!(error
            .with(|error| matches!(error, AtomError::Evaluation(OwnedError(message)) if message == "published"))
            .map_err(|error| format!("retained failure: {error:?}"))?);
        assert!(matches!(
            published,
            AsyncResult::Settled {
                outcome: Exit::Fail(_),
                ..
            }
        ));
        Ok(())
    }
}
