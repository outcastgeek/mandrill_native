//! Parent-child workflow identities and propagation.

use super::{
    ChildWait, Durable, HasWorkflowEngine, RecordedChild, WorkflowCodecError, WorkflowDefinition,
    WorkflowEngine, WorkflowHandle, WorkflowRunError, WorkflowRunId, WorkflowRunResult,
};
use crate::{
    Effect, effect, effect_fail, effect_map_error, effect_provide_some, effect_try_sync, service,
};
use std::sync::Mutex;

/// Type alias for engine error in workflow durable child.
///
/// # Type parameters
/// - `R`: Environment type.
type EngineError<R> = <<R as HasWorkflowEngine>::Engine as WorkflowEngine>::Error;
/// Type alias for durable child run in workflow durable child.
///
/// # Type parameters
/// - `A`: Application value type.
/// - `E`: Domain-error type.
/// - `BodyError`: Error produced by the registered workflow body.
/// - `R`: Environment type.
pub type DurableChildRun<A, E, BodyError, R> =
    Durable<WorkflowRunResult<A, E>, DurableChildError<EngineError<R>, BodyError>, R>;

#[derive(Debug)]
/// A typed failure while starting or joining a durable child workflow.
///
/// # Type parameters
/// - `EngineError`: Error returned by the workflow engine.
/// - `BodyError`: Error produced by the registered workflow body.
pub enum DurableChildError<EngineError, BodyError> {
    /// Encoding or decoding the typed value failed. Retains the `WorkflowCodecError` detail.
    Codec(WorkflowCodecError),
    /// The workflow engine rejected or could not complete the operation. Retains the `EngineError` detail.
    Engine(EngineError),
    /// Executing or recording the workflow run failed. Retains the `WorkflowRunError<EngineError, BodyError>` detail.
    Run(WorkflowRunError<EngineError, BodyError>),
    /// The recorded child differs from the value produced during replay.
    RecordedChildMismatch,
    /// An owned input was already consumed.
    InputConsumed,
    /// Caller-provided construction or execution storage refused the operation.
    Memory(crate::memory::MemoryError),
}

/// Persist the parent-child relation before attempting the child. A repeated
/// evaluation must present the same child identity, definition and input.
pub struct DurableChild;

impl DurableChild {
    #[must_use]
    /// Wait for the represented condition or owned work to settle.
    ///
    /// # Type parameters
    /// - `R`: Environment type. Additional bound: `HasWorkflowEngine + Send + Sync + 'static`.
    ///
    /// # Parameters
    /// - `parent` (`WorkflowRunId`): Parent scope, span, or workflow identity.
    /// - `child` (`WorkflowRunId`): Child workflow or scope-owned task being observed.
    ///
    /// # Returns
    /// Type: `Durable<ChildWait, <R::Engine as WorkflowEngine>::Error, R>`.
    pub fn wait<R>(
        parent: WorkflowRunId,
        child: WorkflowRunId,
    ) -> Durable<ChildWait, <R::Engine as WorkflowEngine>::Error, R>
    where
        R: HasWorkflowEngine + Send + Sync + 'static,
    {
        Durable::from_effect({
            let __dsl_program = service! { env: |env: &R| env.workflow_engine(), };
            effect! { let child = child.clone(); let parent = parent.clone(); let engine = __dsl_program.clone()?; {
                effect_provide_some! { program: engine
                    .wait_child(parent.clone(), child), project: |_: &R| (), }
            }? }
        })
    }

    /// Execute or describe one run using the supplied environment and inputs.
    ///
    /// # Type parameters
    /// - `I`: Input type. Additional bound: `Send + 'static`.
    /// - `A`: Application value type. Additional bound: `Send + 'static`.
    /// - `E`: Domain-error type. Additional bound: `Send + 'static`.
    /// - `BodyError`: Error produced by the registered workflow body. Additional bound: `Send + 'static`.
    /// - `R`: Environment type. Additional bound: `HasWorkflowEngine + Send + Sync + 'static`.
    ///
    /// # Parameters
    /// - `storage`: Caller-selected storage for the input, body and constructed recipes.
    /// - `parent` (`WorkflowRunId`): Parent scope, span, or workflow identity.
    /// - `child_run` (`WorkflowRunId`): The child run supplied to this operation.
    /// - `definition` (`WorkflowDefinition<I, A, E>`): The typed definition used by this operation.
    /// - `input` (`I`): The input value or factory consumed by this operation.
    /// - `body` (`impl Fn(I) -> Durable<Result<A, E>, BodyError, R> + Send + Sync + 'static`): Application callback or effect executed inside the owning scope.
    ///
    /// # Returns
    /// Type: `DurableChildRun<A, E, BodyError, R>`.
    pub fn run<I, A, E, BodyError, R>(
        storage: &crate::EffectConstruction<R, DurableChildError<EngineError<R>, BodyError>>,
        parent: WorkflowRunId,
        child_run: WorkflowRunId,
        definition: WorkflowDefinition<I, A, E>,
        input: I,
        body: impl Fn(I) -> Durable<Result<A, E>, BodyError, R> + Send + Sync + 'static,
    ) -> DurableChildRun<A, E, BodyError, R>
    where
        I: Send + 'static,
        A: Send + 'static,
        E: Send + 'static,
        BodyError: Send + 'static,
        R: HasWorkflowEngine + Send + Sync + 'static,
    {
        let retained = (|| {
            let state = storage.capture((Mutex::new(Some(input)), body))?;
            Ok::<_, crate::memory::MemoryError>((state.try_clone()?, state, storage.try_clone()?))
        })();
        let (encoding_state, state, selected) = match retained {
            Ok(retained) => retained,
            Err(error) => {
                return Durable::from_effect(Effect::construction_refused(storage, error));
            }
        };
        let handle = WorkflowHandle {
            run: child_run,
            definition: definition.id.clone(),
            version: definition.version,
        };
        let definition_for_encoding = definition.clone();
        let encode = effect_try_sync! {
            storage: storage,
            body: move || {
                let input = encoding_state.value().0.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
                definition_for_encoding
                    .encode_input_bytes(input.as_ref().ok_or(DurableChildError::InputConsumed)?)
                    .map_err(DurableChildError::Codec)
            },
            on_error: std::convert::identity,
        };
        Durable::from_effect(effect! {
            bind; storage: storage, program: encode,
            body: move |encoded_input| {
                let (state, link_storage) = match state.try_clone().and_then(|state| Ok((state, selected.try_clone()?))) {
                    Ok(retained) => retained,
                    Err(error) => return Effect::construction_refused(&selected, error),
                };
                let child = RecordedChild { handle: handle.clone(), encoded_input };
                let parent = parent.clone();
                let definition = definition.clone();
                let engine = service! { storage: &selected, env: |env: &R| env.workflow_engine(), };
                effect! {
                    bind; storage: &selected, program: engine,
                    body: move |engine| {
                        let (state, finish_storage) = match state.try_clone().and_then(|state| Ok((state, link_storage.try_clone()?))) {
                            Ok(retained) => retained,
                            Err(error) => return Effect::construction_refused(&link_storage, error),
                        };
                        let expected = child.clone();
                        let definition = definition.clone();
                        let link = effect_provide_some! {
                            program: effect_map_error! {
                                program: engine.link_child(parent.clone(), child.clone()),
                                map: DurableChildError::Engine,
                            },
                            project: |_: &R| (),
                        };
                        effect! {
                            bind; storage: &link_storage, program: link,
                            body: move |recorded| {
                                if recorded != expected {
                                    return effect_fail! { storage: &finish_storage, error: DurableChildError::RecordedChildMismatch, };
                                }
                                let body = match state.try_clone() {
                                    Ok(body) => body,
                                    Err(error) => return Effect::construction_refused(&finish_storage, error),
                                };
                                let input = state.value().0.lock().unwrap_or_else(std::sync::PoisonError::into_inner).take();
                                if let Some(input) = input { effect_map_error! {
                                    program: definition.execute(expected.handle.run.clone(), input, move |value| (body.value().1)(value)),
                                    map: DurableChildError::Run,
                                } } else { effect_fail! { storage: &finish_storage, error: DurableChildError::InputConsumed, } }
                            },
                        }
                    },
                }
            },
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::memory::{Bytes, FramePool, Memory, MemoryPlan, Partition, RegionId, RunFrames};
    use crate::workflow::{
        MemoryWorkflowEngine, WorkflowDefinitionId, WorkflowRegistration, WorkflowVersion,
    };
    use crate::{
        Exit, KeyDomain, KeyNamespace, KeySegment, ParseLimits, StableKey, json_string, workflow,
        workflow_definition,
    };
    use futures_executor::block_on;
    use std::alloc::Layout;
    use std::num::{NonZeroU32, NonZeroUsize};
    use std::sync::Arc;
    use std::sync::atomic::{AtomicUsize, Ordering};

    struct Domain;
    impl KeyDomain for Domain {
        const TAG: &'static str = "durable-child";
    }

    struct Environment(Arc<MemoryWorkflowEngine>);
    impl HasWorkflowEngine for Environment {
        type Engine = MemoryWorkflowEngine;

        fn workflow_engine(&self) -> Arc<Self::Engine> {
            Arc::clone(&self.0)
        }
    }

    struct ChildPools {
        _sealed: Memory<'static>,
        recipes: FramePool<'static>,
        frames: RunFrames,
    }

    fn prepare_child_pools() -> Result<ChildPools, Box<dyn std::error::Error>> {
        let region = RegionId::named("durable-child");
        let bytes = Bytes::new(2 * 1024 * 1024);
        let memory = MemoryPlan::new(
            bytes,
            &[Partition {
                id: region,
                capacity: bytes,
            }],
        )?
        .metadata(region)?
        .alignment(64)?
        .prepare()?;
        let layout = Layout::from_size_align(8192, 64)?;
        let recipes = memory.frames(region, 32, layout)?;
        let frames = RunFrames::new(
            memory.frames(region, 128, layout)?,
            memory.frames(region, 16, layout)?,
        )?
        .with_cancellation(&memory, region, 16, 16)?;
        Ok(ChildPools {
            _sealed: memory.seal(),
            recipes,
            frames,
        })
    }

    fn register_and_start_parent(
        engine: &Arc<MemoryWorkflowEngine>,
        parent: &WorkflowRunId,
        id: &WorkflowDefinitionId,
        version: WorkflowVersion,
        compatibility: &Arc<[u8]>,
    ) {
        assert!(matches!(
            block_on(
                engine
                    .register(WorkflowRegistration {
                        id: id.clone(),
                        version,
                        compatibility: Arc::clone(compatibility),
                    })
                    .run(Arc::new(()))
            ),
            Exit::Success(())
        ));
        assert!(matches!(
            block_on(
                engine
                    .start(
                        WorkflowHandle {
                            run: parent.clone(),
                            definition: id.clone(),
                            version,
                        },
                        Arc::from(&b"\"parent\""[..])
                    )
                    .run(Arc::new(()))
            ),
            Exit::Success(_)
        ));
    }

    #[test]
    fn durable_child_refusal_preserves_parent_and_admitted_input_moves_once()
    -> Result<(), Box<dyn std::error::Error>> {
        let namespace = KeyNamespace::<Domain>::new("child")
            .map_err(|error| format!("child namespace: {error:?}"))?;
        let run = |id| -> Result<WorkflowRunId, Box<dyn std::error::Error>> {
            Ok(WorkflowRunId::from_stable(
                StableKey::new(&namespace, [KeySegment::Unsigned(id)])
                    .map_err(|error| format!("child run key: {error:?}"))?,
            ))
        };
        let parent = run(1)?;
        let child = run(2)?;
        let id = WorkflowDefinitionId::new("child")
            .map_err(|error| format!("child definition id: {error:?}"))?;
        let version = WorkflowVersion::new(NonZeroU32::MIN);
        let compatibility = Arc::from(&b"v1"[..]);
        let engine = Arc::new(MemoryWorkflowEngine::new());
        register_and_start_parent(&engine, &parent, &id, version, &compatibility);

        let pools = prepare_child_pools()?;
        let storage = effect! {
            construction;
            pool: &pools.recipes,
            on_capacity: DurableChildError::Memory,
        }?;
        let maximum = NonZeroUsize::new(128).ok_or("nonzero limit")?;
        let definition = workflow_definition! {
            id: id, version: version, input: json_string(), success: json_string(), error: json_string(),
            compatibility: compatibility,
            limits: ParseLimits { bytes: maximum, depth: maximum, nodes: maximum, collection: maximum, issues: maximum },
        };
        let env = Arc::new(Environment(Arc::clone(&engine)));
        let calls = Arc::new(AtomicUsize::new(0));
        let make_child = || {
            let calls = Arc::clone(&calls);
            workflow! {
                child; storage: &storage, parent: parent.clone(), run: child.clone(),
                definition: definition.clone(), input: String::from("supplied"),
                body: move |input: String| {
                    calls.fetch_add(1, Ordering::SeqCst);
                    workflow! { result; value: Ok::<_, ()>(Ok(input)), }
                },
            }
            .into_effect()
        };
        let mut retained = Vec::with_capacity(32);
        for _ in 0..32 {
            retained.push(pools.recipes.reserve::<()>()?);
        }
        assert!(matches!(
            block_on(
                make_child().run_with_frames(Arc::clone(&env), pools.frames.try_clone()?)
            ),
            Exit::Fail(DurableChildError::Memory(
                crate::memory::MemoryError::NoSlot
            ))
        ));
        assert_eq!(calls.load(Ordering::SeqCst), 0);
        assert!(
            matches!(block_on(engine.inspect(parent.clone()).run(Arc::new(()))),
            Exit::Success(Some(snapshot)) if snapshot.children.is_empty())
        );
        drop(retained);

        let operation = make_child();
        match block_on(operation.run_with_frames(Arc::clone(&env), pools.frames.try_clone()?)) {
            Exit::Success(WorkflowRunResult::Completed(Ok(value))) => assert_eq!(value, "supplied"),
            Exit::Fail(error) => return Err(format!("child run failed: {error:?}").into()),
            Exit::Die(defect) => {
                return Err(format!(
                    "child run defect: {defect:?}; recipes: {:?}; run pools: {:?}",
                    pools.recipes.usage(),
                    pools.frames.usage()
                )
                .into());
            }
            Exit::Success(_) | Exit::Interrupted | Exit::FinalizationFailed(_) => {
                return Err("child run did not complete successfully".into());
            }
        }
        assert!(matches!(
            block_on(operation.run_with_frames(env, pools.frames)),
            Exit::Fail(DurableChildError::InputConsumed)
        ));
        assert_eq!(calls.load(Ordering::SeqCst), 1);
        assert!(matches!(block_on(engine.inspect(parent).run(Arc::new(()))),
            Exit::Success(Some(snapshot)) if matches!(snapshot.children.as_slice(), [record] if record.handle.run == child)));
        Ok(())
    }
}
