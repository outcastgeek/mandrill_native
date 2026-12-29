//! Child scope lifetime is retained by the parent's existing resource engine.
use super::{PreparedScopeClose, Scope};
use crate::internal::{destruction::MetadataLock, runtime};
use crate::memory::{MemoryError, SharedFrameValue};
use crate::{Effect, EffectConstruction, Exit, NativeContext, PreparedScopedExecution};
use std::sync::Arc;

/// Pre-admitted child-close evaluation, terminal, and error-mapping authority.
struct Controls<E: Send + 'static, F: Send + 'static> {
    /// Execution context retained for cleanup dispatch and outcome publication.
    context: runtime::Context,
    /// Pre-reserved terminal evaluation or continuation storage for this operation.
    terminal: runtime::PreparedNestedReservation<(), E>,
    /// Canonical child-close authority or its pre-admitted completion state.
    close: PreparedScopeClose<(), E, ()>,
    /// Pre-admitted mapper preserving primary and accumulated cleanup failure channels.
    errors: crate::PreparedExitMapper<F>,
}
/// Parent-owned resource retaining a child scope and its canonical close controls.
struct Child<E: Send + 'static, F: Send + 'static, Map: Send + Sync + 'static> {
    /// Retained identity of the scope whose lifecycle governs this operation.
    scope: Scope<E>,
    /// Pre-admitted transition chain retained until dispatch or abandonment.
    controls: MetadataLock<Option<Controls<E, F>>>,
    /// Counted callback captures used to map child errors into the parent error type.
    map: SharedFrameValue<Map>,
}
impl<E: Send + 'static> Scope<E> {
    /// Acquire a child from caller-selected scope rows and register its canonical
    /// close in the existing parent before publishing the child to acquisition.
    pub(crate) fn make_child<F, R, Map>(
        storage: &EffectConstruction<R, E>,
        target: &EffectConstruction<R, F>,
        execution: &PreparedScopedExecution<E>,
        parent: impl std::borrow::Borrow<Scope<F>>,
        map: Map,
    ) -> Effect<Self, F, R>
    where
        F: Send + 'static,
        R: Send + Sync + 'static,
        Map: Fn(E) -> F + Send + Sync + 'static,
    {
        let parent: &Scope<F> = std::borrow::Borrow::borrow(&parent);
        let prepare = (|| {
            let cleanup = parent
                .prepared_handle()
                .ok_or(MemoryError::MissingRuntimeStorage)?
                .cleanup_config()?
                .try_clone()?;
            crate::PreparedExitMapper::<F>::validate_bound(
                &cleanup,
                execution.cleanup_config()?.retained_entries(),
            )?;
            Ok::<_, MemoryError>((
                storage.try_clone()?,
                execution.try_clone()?,
                cleanup,
                target.capture(map)?,
            ))
        })();
        let (selected, execution, cleanup, map) = match prepare {
            Ok(prepared) => prepared,
            Err(error) => return Effect::construction_refused(target, error),
        };
        let on_capacity = target.on_capacity;
        let acquisition_cleanup = match cleanup.try_clone() {
            Ok(cleanup) => cleanup,
            Err(error) => return Effect::construction_refused(target, error),
        };
        let acquisition = crate::effect_future! {exit_with_context;storage:target,body:move|_,native:NativeContext| {
            let admitted=(|| {
                let selected=selected.try_clone()?;
                let map=map.try_clone()?;
                let context=native.admitted()?.with_run_frames(execution.frames.try_clone()?)?.try_protected()?;
                let frames=context.frames().ok_or(MemoryError::MissingRuntimeStorage)?;
                let terminal=runtime::PreparedNestedReservation::reserve(frames)?;
                let errors = crate::effect_future! { exit_mapper_admit; cleanup: &acquisition_cleanup, }?;
                let owner=execution.scopes.checkout()?;
                let scope=crate::effect_scope!{from_prepared;scope:owner.handle()?,storage:&selected,}?;
                let close=owner.reserve_close_ordinary(frames,&context)?;
                Ok::<_,MemoryError>(Child{scope,controls:MetadataLock::new(Some(Controls{context,terminal,close,errors})),map})
            })();
            async move {match admitted{Ok(child)=>Exit::Success(child),Err(error)=>runtime::capacity_failure(on_capacity,error)}}
        },};
        let acquired = crate::effect_scope_acquire! {future;scope:parent,storage:target,cleanup:&cleanup,acquire:acquisition,
        release:move|child:Child<E,F,Map>,_,_:Arc<R>,_:NativeContext|async move {
            let Some(controls)=child.controls.lock().take() else{return Exit::Die(crate::LibraryDefect::WorkflowConsumed.into())};
            let closed=runtime::evaluate_raw_reserved(&controls.context,controls.terminal,|finish|
                controls.close.dispatch(Exit::Success(()),runtime::prepared_graph::Continuation(finish)).0).await;
            crate::effect_future! { exit_mapper_map; mapper: controls.errors, outcome: closed, on_error: |error| (child.map.value())(error), }
        },};
        let selected = match target.try_clone() {
            Ok(selected) => selected,
            Err(error) => return Effect::construction_refused(target, error),
        };
        crate::effect_future! {exit_with_context;storage:target,body:move|environment,native:NativeContext| {
            let admitted=(|| {
                let acquired=acquired.try_clone_preserving_refusal()?;
                let frames=native.admitted()?.frames().ok_or(MemoryError::MissingRuntimeStorage)?;
                let terminal=runtime::PreparedNestedReservation::<crate::ResourceValue<Child<E,F,Map>>,F>::reserve(frames)?;
                Ok::<_,MemoryError>((acquired,terminal,native.admitted()?.try_capture()?,native.admitted()?.try_capture()?))
            })();
            async move {
                let (acquired,terminal,execution,context)=match admitted{Ok(admitted)=>admitted,Err(error)=>return runtime::capacity_failure(on_capacity,error)};
                let outcome=runtime::evaluate_context_reserved(&context,terminal,
                    |finish|acquired.execute(environment,execution,finish)).await;
                let child=match outcome.into_failure(){Ok(child)=>child,Err(failure)=>return failure};
                match child.with(|child|child.scope.try_clone()) {
                    Ok(Ok(scope))=>Exit::Success(scope),
                    Ok(Err(error))=>runtime::capacity_failure(selected.on_capacity,error),
                    Err(defect)=>Exit::Die(defect),
                }
            }
        },}
    }
}

/// Reserves result mapping and nested-evaluation controls before executing the program, preserving primary and cleanup error channels.
pub fn map_program<A, E, F, R, Map>(
    program: impl std::borrow::Borrow<Effect<A, E, R>>,
    storage: &EffectConstruction<R, F>,
    cleanup: &crate::PreparedCleanupConfig<F>,
    map: Map,
) -> Effect<A, F, R>
where
    A: Send + 'static,
    E: Send + 'static,
    F: Send + 'static,
    R: Send + Sync + 'static,
    Map: Fn(E) -> F + Send + Sync + 'static,
{
    let program: &Effect<A, E, R> = std::borrow::Borrow::borrow(&program);
    let admitted = (|| {
        Ok::<_, MemoryError>((
            program.try_clone_preserving_refusal()?,
            cleanup.try_clone()?,
            storage.capture(map)?,
        ))
    })();
    let (program, cleanup, map) = match admitted {
        Ok(admitted) => admitted,
        Err(error) => return Effect::construction_refused(storage, error),
    };
    let on_capacity = storage.on_capacity;
    crate::effect_future! {exit_with_context;storage:storage,body:move|environment,native:NativeContext| {
        let admitted=(|| {
            let program=program.try_clone_preserving_refusal()?;
            let map=map.try_clone()?;
            let errors = crate::effect_future! { exit_mapper_admit; cleanup: &cleanup, }?;
            let frames=native.admitted()?.frames().ok_or(MemoryError::MissingRuntimeStorage)?;
            let terminal=runtime::PreparedNestedReservation::<A,E>::reserve(frames)?;
            Ok::<_,MemoryError>((program,map,errors,terminal,native.admitted()?.try_capture()?,native.admitted()?.try_capture()?))
        })();
        async move {
            let (program,map,errors,terminal,execution,context)=match admitted{Ok(admitted)=>admitted,Err(error)=>return runtime::capacity_failure(on_capacity,error)};
            let result=runtime::evaluate_context_reserved(&context,terminal,
                |finish|program.execute(environment,execution,finish)).await;
            crate::effect_future! { exit_mapper_map; mapper: errors, outcome: result, on_error: |error| (map.value())(error), }
        }
    },}
}

/// Retained construction/execution authority for existing reusable combinators.
/// Sharing these handles has only the universal reference-count overflow limit.
pub struct Authority<R, E: Send + 'static> {
    /// Retained construction storage used to build descriptions without changing their domain.
    pub(crate) storage: EffectConstruction<R, E>,
    /// Retained scope-pool and frame authority for admitted executions.
    pub(crate) execution: PreparedScopedExecution<E>,
}
impl<R, E: Send + 'static> Authority<R, E> {
    /// Fallibly retains the supplied construction and scoped-execution owners without changing their backing identity.
    pub(crate) fn retain(
        storage: &EffectConstruction<R, E>,
        execution: &PreparedScopedExecution<E>,
    ) -> Result<Self, MemoryError> {
        Ok(Self {
            storage: storage.try_clone()?,
            execution: execution.try_clone()?,
        })
    }
}
impl<R, E: Send + 'static> Authority<R, E> {
    /// Fallibly retains the same backing owners without creating a new scope or resource generation.
    pub(crate) fn try_clone(&self) -> Result<Self, MemoryError> {
        Self::retain(&self.storage, &self.execution)
    }
}
