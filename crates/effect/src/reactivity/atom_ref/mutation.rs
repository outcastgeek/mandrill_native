//! One source-write transition, selected ordinary or regional resource controls.
use super::super::atom_registry::AtomChanges;
use super::{
    Arc, AtomRef, AtomRefError, AtomRegistry, AtomRegistryError, Effect, Exit, MemoryError,
    MetadataLock, NonZeroUsize, PublishReport, SharedOwner, atom_ref_memory_error, effect,
    effect_map_error, effect_sync,
};
use crate::memory::SharedFrameValue;
use crate::{EffectConstruction, NativeContext};

struct Decision {
    commit: Option<Result<AtomChanges, AtomRegistryError>>,
    cleanup: Cleanup,
}
enum Cleanup {
    None,
    Notify(AtomChanges),
    Publication(Exit<(), AtomRefError>),
}
enum Input<A: Send + Sync + 'static> {
    Ordinary(Arc<MetadataLock<Option<A>>>),
    Regional(SharedFrameValue<MetadataLock<Option<A>>>),
}
impl<A: Send + Sync + 'static> Input<A> {
    fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(match self {
            Self::Ordinary(input) => Self::Ordinary(Arc::clone(input)),
            Self::Regional(input) => Self::Regional(input.try_clone()?),
        })
    }
    fn take(&self) -> Option<A> {
        match self {
            Self::Ordinary(input) => input.lock().take(),
            Self::Regional(input) => input.value().lock().take(),
        }
    }
}

fn publication<A: Send + Sync + 'static, R: Send + Sync + 'static>(
    source: &AtomRef<A>,
    next: A,
    registry: AtomRegistry,
    revision: SharedOwner<MetadataLock<std::num::NonZeroU64>>,
    decision: SharedOwner<MetadataLock<Decision>>,
    storage: Option<(
        &EffectConstruction<R, AtomRefError>,
        &crate::PreparedCleanupConfig<AtomRefError>,
    )>,
) -> Effect<PublishReport, AtomRefError, R> {
    let upcoming = source
        .revision
        .lock()
        .get()
        .checked_add(1)
        .and_then(std::num::NonZeroU64::new);
    let Some(upcoming) = upcoming else {
        return if let Some((storage, _)) = storage {
            crate::effect_fail! {storage:storage,error:AtomRefError::RevisionExhausted,}
        } else {
            crate::effect_fail! {error:AtomRefError::RevisionExhausted,}
        };
    };
    let id = source.id.clone();
    let owner = source.owner;
    let published = source.value.set_with_guard(next, move |_| {
        let result = registry.commit_source(&id, owner);
        let accepted = result.is_ok();
        if accepted {
            *revision.lock() = upcoming;
        }
        decision.lock().commit = Some(result);
        accepted
    });
    if let Some((storage, cleanup)) = storage {
        effect_map_error! {storage:storage,cleanup:cleanup,program:published,map:AtomRefError::Publication,}
    } else {
        effect_map_error! {program:published,map:AtomRefError::Publication,}
    }
}
async fn transition<A: Send + Sync + 'static, R: Send + Sync + 'static>(
    source: AtomRef<A>,
    input: Input<A>,
    decision: SharedOwner<MetadataLock<Decision>>,
    storage: Option<(
        EffectConstruction<R, AtomRefError>,
        crate::PreparedCleanupConfig<AtomRefError>,
    )>,
    environment: Arc<R>,
    native: NativeContext,
) -> Exit<PublishReport, AtomRefError> {
    let captured = match decision.try_clone() {
        Ok(captured) => captured,
        Err(error) => return Exit::Fail(atom_ref_memory_error(error)),
    };
    let revision = match source.revision.try_clone() {
        Ok(revision) => revision,
        Err(error) => return Exit::Fail(atom_ref_memory_error(error)),
    };
    let registry = match source.registry.try_clone() {
        Ok(registry) => registry,
        Err(error) => return Exit::Fail(atom_ref_memory_error(error)),
    };
    let Some(next) = input.take() else {
        return Exit::Fail(AtomRefError::InputConsumed);
    };
    let published = native
        .run(
            publication(
                &source,
                next,
                registry,
                revision,
                captured,
                storage
                    .as_ref()
                    .map(|(storage, cleanup)| (storage, cleanup)),
            ),
            environment,
        )
        .await;
    let committed = decision.lock().commit.take();
    match committed {
        Some(Ok(keys)) => {
            decision.lock().cleanup = Cleanup::Notify(keys);
            published
        }
        Some(Err(error)) => {
            decision.lock().cleanup = Cleanup::Publication(match published.into_failure::<()>() {
                Ok(_) => Exit::Success(()),
                Err(failure) => failure,
            });
            Exit::Fail(AtomRefError::Registry(error))
        }
        None => match published {
            Exit::Success(_) => Exit::Fail(AtomRefError::InputConsumed),
            other @ (Exit::Fail(_)
            | Exit::Die(_)
            | Exit::Interrupted
            | Exit::FinalizationFailed(_)) => other,
        },
    }
}
async fn notify<R: Send + Sync + 'static>(
    registry: AtomRegistry,
    decision: SharedOwner<MetadataLock<Decision>>,
    storage: Option<(
        EffectConstruction<R, AtomRefError>,
        crate::PreparedCleanupConfig<AtomRefError>,
    )>,
    environment: Arc<R>,
    native: NativeContext,
) -> Exit<(), AtomRefError> {
    let cleanup = {
        let mut decision = decision.lock();
        match std::mem::replace(&mut decision.cleanup, Cleanup::None) {
            Cleanup::None => match decision.commit.take() {
                Some(Ok(keys)) => Cleanup::Notify(keys),
                _ => Cleanup::None,
            },
            cleanup @ (Cleanup::Notify(_) | Cleanup::Publication(_)) => cleanup,
        }
    };
    match cleanup {
        Cleanup::None => Exit::Success(()),
        Cleanup::Publication(outcome) => outcome,
        Cleanup::Notify(keys) => {
            let program = if let Some((storage, cleanup)) = storage.as_ref() {
                registry.notify_with_storage(
                    keys,
                    storage,
                    cleanup,
                    AtomRefError::CommittedWithoutInvalidation,
                )
            } else {
                effect_map_error! {program:registry.notify(keys),map:AtomRefError::CommittedWithoutInvalidation,}
            };
            native.run(program, environment).await
        }
    }
}

pub(super) fn set<A: Send + Sync + 'static, R: Send + Sync + 'static>(
    source: &AtomRef<A>,
    next: A,
) -> Effect<PublishReport, AtomRefError, R> {
    if let (Some(recipes), Some(execution), Some(allocator)) =
        (&source.recipes, &source.execution, source.allocator)
    {
        let storage = match effect! {construction;pool:recipes,on_capacity:atom_ref_memory_error,} {
            Ok(storage) => storage,
            Err(error) => return Effect::capacity_refused(error, atom_ref_memory_error),
        };
        let admitted = (|| {
            let source = source.try_clone()?;
            let execution = execution.try_clone()?;
            let input = Input::Regional(
                recipes
                    .reserve::<MetadataLock<Option<A>>>()?
                    .initialize_shared(MetadataLock::new(Some(next))),
            );
            let decision = SharedOwner::try_new_in(
                MetadataLock::new(Decision {
                    commit: None,
                    cleanup: Cleanup::None,
                }),
                allocator,
            )?;
            let retained = storage.try_clone()?;
            Ok::<_, MemoryError>((source, execution, input, decision, retained))
        })();
        let (source, execution, input, decision, retained) = match admitted {
            Ok(value) => value,
            Err(error) => return Effect::construction_refused(&storage, error),
        };
        return crate::effect_future! {exit_with_context;storage:&storage,body:move|environment,native:NativeContext| {
            let admitted=(||Ok::<_,MemoryError>((source.try_clone()?,input.try_clone()?,decision.try_clone()?,retained.try_clone()?,execution.try_clone()?)))();
            async move {
                let (source,input,decision,storage,execution)=match admitted {Ok(value)=>value,Err(error)=>return Exit::Fail(atom_ref_memory_error(error))};
                let cleanup=match execution.cleanup_config().and_then(crate::PreparedCleanupConfig::try_clone){Ok(cleanup)=>cleanup,Err(error)=>return Exit::Fail(atom_ref_memory_error(error))};
                native.run_scoped(&execution,atom_ref_memory_error,move|scope,native|async move {
                    let cleanup_for_release=match cleanup.try_clone(){Ok(cleanup)=>cleanup,Err(error)=>return Exit::Fail(atom_ref_memory_error(error))};
                    let registry=match source.registry.try_clone(){Ok(registry)=>registry,Err(error)=>return Exit::Fail(atom_ref_memory_error(error))};
                    let captured=match decision.try_clone(){Ok(captured)=>captured,Err(error)=>return Exit::Fail(atom_ref_memory_error(error))};
                    let cleanup_storage=match effect! {construction;pool:&storage.recipes,on_capacity:committed_memory_error,} {Ok(storage)=>storage,Err(error)=>return Exit::Fail(atom_ref_memory_error(error))};
                    let cleanup_authority=MetadataLock::new(Some((registry,captured,cleanup_storage,cleanup_for_release)));
                    let binding=crate::effect_resource!{binding_future;storage:&storage,
                        acquire:effect_sync!{storage:&storage,body:||(),},
                        release:move|(),_,environment,native| {
                            let admitted=cleanup_authority.lock().take();
                            async move {match admitted {Some((registry,decision,storage,cleanup))=>notify(registry,decision,Some((storage,cleanup)),environment,native).await,None=>Exit::Fail(AtomRefError::InputConsumed)}}
                        },};
                    let acquire=effect_map_error!{storage:&storage,cleanup:&cleanup,program:crate::effect_permit!{acquire;semaphore:&source.mutation,count:NonZeroUsize::MIN,},map:AtomRefError::Admission,};
                    let permit=crate::effect_resource!{binding_future;storage:&storage,acquire:acquire,
                        release:|mut permit,_,_,_|std::future::ready(match permit.release_now(){Ok(_)=>Exit::Success(()),Err(error)=>Exit::Fail(AtomRefError::Admission(error))}),};
                    let permit=match crate::effect_resource!{admit_prepared_in_context;binding:permit,scope:&scope,environment:Arc::clone(&environment),context:&native,on_capacity:atom_ref_memory_error,} {
                        Ok(admitted)=>admitted,Err(error)=>return admission_failure(error),
                    };
                    let notification=match crate::effect_resource!{admit_prepared_in_context;binding:binding,scope:&scope,environment:Arc::clone(&environment),context:&native,on_capacity:atom_ref_memory_error,} {
                        Ok(admitted)=>admitted,Err(error)=>return admission_failure(error),
                    };
                    match permit.run().await.into_failure() {
                        Ok(_)=>(),Err(failure)=>return failure,
                    }
                    match notification.run().await.into_failure() {
                        Ok(_)=>transition(source,input,decision,Some((storage,cleanup)),environment,native).await,
                        Err(failure)=>failure,
                    }
                }).await
            }
        },};
    }
    // Ordinary controls feed the identical publication and notification engine.
    let source = match source.try_clone() {
        Ok(source) => source,
        Err(error) => return Effect::capacity_refused(error, atom_ref_memory_error),
    };
    let input = Input::Ordinary(Arc::new(MetadataLock::new(Some(next))));
    let decision = SharedOwner::Ordinary(Arc::new(MetadataLock::new(Decision {
        commit: None,
        cleanup: Cleanup::None,
    })));
    let acquire = effect_map_error! {program:crate::effect_permit!{acquire;semaphore:&source.mutation,count:NonZeroUsize::MIN,},map:AtomRefError::Admission,};
    let binding = crate::effect_resource! {binding_native;acquire:acquire,
    release:|mut permit,_|crate::effect_resource!{release_try_sync;body:move||permit.release_now().map(|_|()).map_err(AtomRefError::Admission),},};
    crate::effect_resource! {use;binding:binding,body:move|_permit| {
        let registry=match source.registry.try_clone(){Ok(registry)=>registry,Err(error)=>return Effect::capacity_refused(error,atom_ref_memory_error)};
        let captured=match decision.try_clone(){Ok(captured)=>captured,Err(error)=>return Effect::capacity_refused(error,atom_ref_memory_error)};
        let cleanup_authority=MetadataLock::new(Some((registry,captured)));
        let cleanup=crate::effect_resource!{binding_native;acquire:effect_sync!{body:||(),},
            release:move|(),_| {
                let admitted=MetadataLock::new(cleanup_authority.lock().take());
                crate::effect_resource!{release_effect;program:crate::effect_future!{exit_with_context;body:move|environment,native| {
                    let admitted=admitted.lock().take();
                    async move {match admitted {Some((registry,decision))=>notify(registry,decision,None,environment,native).await,None=>Exit::Fail(AtomRefError::InputConsumed)}}
                },},}
            },};
        let admitted=(||Ok::<_,MemoryError>((source.try_clone()?,input.try_clone()?,decision.try_clone()?)))();
        crate::effect_resource!{use;binding:cleanup,body:move|_notification| {
            let admitted=admitted.as_ref().map_err(|error|*error).and_then(|(source,input,decision)|Ok((source.try_clone()?,input.try_clone()?,decision.try_clone()?)));
            crate::effect_future!{exit_with_context;body:move|environment,native| {
                let admitted=admitted.as_ref().map_err(|error|*error).and_then(|(source,input,decision)|Ok((source.try_clone()?,input.try_clone()?,decision.try_clone()?)));
                async move {match admitted {Ok((source,input,decision))=>transition(source,input,decision,None,environment,native).await,Err(error)=>Exit::Fail(atom_ref_memory_error(error))}}
            },}
        },}
    },}
}

const fn committed_memory_error(error: MemoryError) -> AtomRefError {
    AtomRefError::CommittedWithoutInvalidation(AtomRegistryError::Memory(error))
}

fn admission_failure<A>(error: crate::PreparedScopeAdmissionError) -> Exit<A, AtomRefError> {
    match error {
        crate::PreparedScopeAdmissionError::Memory(error) => {
            Exit::Fail(atom_ref_memory_error(error))
        }
        crate::PreparedScopeAdmissionError::Defect(defect) => Exit::Die(defect),
    }
}
