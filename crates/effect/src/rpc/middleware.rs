//! Service-aware client and handler middleware.

use super::{
    HasRpcChannel, RpcCallId, RpcChannel, RpcClient, RpcClientError, RpcHandler, RpcProduced,
    RpcStreamHandler, RpcStreamProducer,
};
use crate::{Effect, JsonValue, PureCodec};
use std::collections::BTreeMap;
use std::sync::Arc;
/// Client transform callbacks retained in the caller's construction frames.
mod client_callback;
use client_callback::ClientCallback;

#[derive(Debug)]
/// A client transform failure distinguished from transport and domain errors.
///
/// # Type parameters
/// - `DomainError`: Expected domain-error type.
/// - `Backend`: Backend-specific error or provider type.
/// - `MiddlewareError`: Error produced by the middleware layer.
pub enum RpcClientMiddlewareError<DomainError, Backend, MiddlewareError> {
    /// The requested state lies before the retained range. Retains the `MiddlewareError` detail.
    Before(MiddlewareError),
    /// The client could not complete or decode the call. Retains the `RpcClientError<DomainError, Backend>` detail.
    Client(RpcClientError<DomainError, Backend>),
    /// The requested state lies after the current range. Retains the `MiddlewareError` detail.
    After(MiddlewareError),
}

/// Caller-funded controls for middleware and its nested normal RPC call.
pub struct RpcClientMiddlewareMemory<DomainError, Backend, MiddlewareError, R>
where
    DomainError: Send + 'static,
    Backend: Send + 'static,
    MiddlewareError: Send + 'static,
    R: Send + Sync + 'static,
{
    construction: crate::EffectConstruction<
        R,
        RpcClientMiddlewareError<DomainError, Backend, MiddlewareError>,
    >,
    cleanup: crate::PreparedCleanupConfig<
        RpcClientMiddlewareError<DomainError, Backend, MiddlewareError>,
    >,
    client: crate::EffectConstruction<R, RpcClientError<DomainError, Backend>>,
    execution: crate::PreparedScopedExecution<RpcClientError<DomainError, Backend>>,
    channel_environment: Arc<()>,
}
impl<DomainError, Backend, MiddlewareError, R>
    RpcClientMiddlewareMemory<DomainError, Backend, MiddlewareError, R>
where
    DomainError: Send + 'static,
    Backend: Send + 'static,
    MiddlewareError: Send + 'static,
    R: Send + Sync + 'static,
{
    ///
    /// # Errors
    /// Returns the actual selected frame reservation refusal before retaining the callback.
    pub fn try_new(
        construction: &crate::EffectConstruction<
            R,
            RpcClientMiddlewareError<DomainError, Backend, MiddlewareError>,
        >,
        cleanup: &crate::PreparedCleanupConfig<
            RpcClientMiddlewareError<DomainError, Backend, MiddlewareError>,
        >,
        client: &crate::EffectConstruction<R, RpcClientError<DomainError, Backend>>,
        execution: &crate::PreparedScopedExecution<RpcClientError<DomainError, Backend>>,
        channel_environment: Arc<()>,
    ) -> Result<Self, crate::memory::MemoryError> {
        Ok(Self {
            construction: construction.try_clone()?,
            cleanup: cleanup.try_clone()?,
            client: client.try_clone()?,
            execution: execution.try_clone()?,
            channel_environment,
        })
    }
    ///
    /// # Errors
    /// Returns the actual ownership refusal if the existing regional controls cannot be retained.
    pub fn try_clone(&self) -> Result<Self, crate::memory::MemoryError> {
        Self::try_new(
            &self.construction,
            &self.cleanup,
            &self.client,
            &self.execution,
            Arc::clone(&self.channel_environment),
        )
    }
}

/// Request/response transformations retain all client failure channels. The
/// R parameter statically carries middleware and transport requirements;
/// no hidden executor or global service map is consulted.
///
/// # Type parameters
/// - `Q`: Request type.
/// - `A`: Application value type.
/// - `B`: Transformed value type.
/// - `DomainError`: Expected domain-error type.
/// - `Backend`: Backend-specific error or provider type.
/// - `MiddlewareError`: Error produced by the middleware layer.
/// - `R`: Environment type.
pub struct RpcClientMiddleware<Q, A, B, DomainError, Backend, MiddlewareError, R>
where
    Q: Send + 'static,
    A: Send + 'static,
    B: Send + 'static,
    DomainError: Send + 'static,
    Backend: Send + 'static,
    MiddlewareError: Send + 'static,
    R: Send + Sync + 'static,
{
    client: RpcClient<Q, A, DomainError, Backend>,
    before: ClientCallback<Q, Q, MiddlewareError, R>,
    after: ClientCallback<A, B, MiddlewareError, R>,
}

impl<Q, A, B, DomainError, Backend, MiddlewareError, R>
    RpcClientMiddleware<Q, A, B, DomainError, Backend, MiddlewareError, R>
where
    Q: Send + 'static,
    A: Send + 'static,
    B: Send + 'static,
    DomainError: Send + 'static,
    Backend: Send + 'static,
    MiddlewareError: Send + 'static,
    R: Send + Sync + 'static,
{
    ///
    /// # Returns
    /// Type: `Self`.
    ///
    /// # Errors
    /// Returns the actual ownership refusal if the existing regional controls cannot be retained.
    pub fn try_clone(&self) -> Result<Self, crate::memory::MemoryError> {
        Ok(Self {
            client: self.client.try_clone()?,
            before: self.before.try_clone()?,
            after: self.after.try_clone()?,
        })
    }
}

impl<Q, A, B, DomainError, Backend, MiddlewareError, R>
    RpcClientMiddleware<Q, A, B, DomainError, Backend, MiddlewareError, R>
where
    Q: Send + 'static,
    A: Send + 'static,
    B: Send + 'static,
    DomainError: Send + 'static,
    Backend: Send + 'static,
    MiddlewareError: Send + 'static,
    R: HasRpcChannel + Send + Sync + 'static,
    R::Channel: RpcChannel<Error = Backend>,
{
    /// Construct a `RpcClientMiddleware` from its required inputs and explicit policies.
    ///
    /// # Type parameters
    /// - `DomainError`: Expected domain-error type.
    /// - `Backend`: Backend-specific error or provider type.
    /// - `MiddlewareError`: Error produced by the middleware layer.
    /// - `A`: Success or application-value type.
    /// - `B`: Transformed output type.
    /// - `Q`: Request type.
    /// - `R`: Environment type.
    ///
    /// # Parameters
    /// - `client` (`RpcClient<Q, A, DomainError, Backend>`): Client capability used to submit or observe the remote call.
    /// - `before` (`impl Fn(Q) -> Effect<Q, MiddlewareError, R> + Send + Sync + 'static`): The before supplied to this operation.
    /// - `after` (`impl Fn(A) -> Effect<B, MiddlewareError, R> + Send + Sync + 'static`): Cursor or instant after which results are selected.
    ///
    /// # Returns
    /// Type: `Self`.
    ///
    /// # Errors
    /// Returns the actual callback frame reservation or ownership refusal before installing either middleware stage.
    pub fn new(
        storage: &crate::EffectConstruction<R, MiddlewareError>,
        client: RpcClient<Q, A, DomainError, Backend>,
        before: impl Fn(Q) -> Effect<Q, MiddlewareError, R> + Send + Sync + 'static,
        after: impl Fn(A) -> Effect<B, MiddlewareError, R> + Send + Sync + 'static,
    ) -> Result<Self, crate::memory::MemoryError> {
        Ok(Self {
            client,
            before: ClientCallback::new(storage, before)?,
            after: ClientCallback::new(storage, after)?,
        })
    }

    /// Invoke the typed operation through its selected channel or handler.
    ///
    /// # Type parameters
    /// - `A`: Application value type.
    /// - `DomainError`: Expected domain-error type.
    /// - `Backend`: Backend-specific error or provider type.
    /// - `MiddlewareError`: Error produced by the middleware layer.
    /// - `B`: Transformed output type.
    /// - `Q`: Request type.
    /// - `R`: Environment type.
    ///
    /// # Parameters
    /// - `request` (`Q`): The typed request to process.
    /// - `call` (`RpcCallId`): Identity and contents of the selected RPC call.
    /// - `metadata` (`BTreeMap<Arc<str>, Arc<str>>`): Version, identity, or protection data associated with the payload.
    ///
    /// # Returns
    /// Type: `Effect<B, RpcClientMiddlewareError<DomainError, Backend, MiddlewareError>, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub fn call(
        &self,
        memory: &RpcClientMiddlewareMemory<DomainError, Backend, MiddlewareError, R>,
        request: Q,
        call: RpcCallId,
        metadata: BTreeMap<Arc<str>, Arc<str>>,
    ) -> Effect<B, RpcClientMiddlewareError<DomainError, Backend, MiddlewareError>, R> {
        self.call_with_storage(memory, request, call, metadata)
    }

    /// Run all three normal middleware phases with caller-funded controls.
    /// After-phase capacity is admitted before any before/client work starts.
    pub fn call_with_storage(
        &self,
        memory: &RpcClientMiddlewareMemory<DomainError, Backend, MiddlewareError, R>,
        request: Q,
        call: RpcCallId,
        metadata: BTreeMap<Arc<str>, Arc<str>>,
    ) -> Effect<B, RpcClientMiddlewareError<DomainError, Backend, MiddlewareError>, R> {
        let program = self.call_raw_with_storage(memory, request, call, metadata);
        let cleanup = match memory.cleanup.try_clone() {
            Ok(cleanup) => cleanup,
            Err(error) => return Effect::construction_refused(&memory.construction, error),
        };
        let bound = cleanup.retained_entries();
        let on_capacity = memory.construction.on_capacity;
        let after = match self.after.try_clone() {
            Ok(after) => after,
            Err(error) => return Effect::construction_refused(&memory.construction, error),
        };
        crate::effect_future! {exit_with_context;storage:&memory.construction,
            body:move |environment:Arc<R>,native:crate::NativeContext| {
                let admitted = (|| {
                    let first_context = native.admitted()?.try_capture()?;
                    let second_context = native.admitted()?.try_capture()?;
                    let mapper = crate::effect_future! {exit_mapper_admit;cleanup:&cleanup,}?;
                    let pool = native.admitted()?.frames().ok_or(crate::memory::MemoryError::MissingRuntimeStorage)?;
                    let raw_terminal = crate::internal::runtime::PreparedNestedReservation::<A,RpcClientMiddlewareError<DomainError,Backend,MiddlewareError>>::reserve(pool)?;
                    let after_terminal = crate::internal::runtime::PreparedNestedReservation::<B,MiddlewareError>::reserve(pool)?;
                    Ok::<_,crate::memory::MemoryError>((first_context,second_context,mapper,raw_terminal,after_terminal,program.try_clone_recipe()?,cleanup.try_clone()?,after.try_clone()?))
                })();
                async move {
                    let (first_context,second_context,mapper,raw_terminal,after_terminal,program,cleanup,after) = match admitted {
                        Ok(admitted)=>admitted,
                        Err(error)=>return crate::Exit::Fail(on_capacity(error)),
                    };
                    let origin = match native.admitted() { Ok(context) => context, Err(error) => return crate::Exit::Fail(on_capacity(error)) };
                    let outcome = crate::internal::runtime::evaluate_context_reserved(origin,raw_terminal,
                        |finish|program.execute(Arc::clone(&environment),first_context,finish)).await;
                    let response = match outcome.into_failure() {
                        Ok(response)=>response,Err(failure)=>return failure,
                    };
                    let program = after.call(response);
                    let Some(source_bound) = program.cleanup_bound() else {
                        return crate::Exit::Fail(on_capacity(crate::memory::MemoryError::UnsupportedRunContract));
                    };
                    if let Err(error) = crate::PreparedExitMapper::validate_bound(&cleanup,source_bound) {
                        return crate::Exit::Fail(on_capacity(error));
                    }
                    let outcome = crate::internal::runtime::evaluate_context_reserved(origin,after_terminal,
                        |finish|program.execute(environment,second_context,finish)).await;
                    crate::effect_future! {exit_mapper_map;mapper:mapper,outcome:outcome,on_error:RpcClientMiddlewareError::After,}
                }
            },
        }.with_cleanup_bound(Some(bound))
    }

    /// Run through the same before/client boundary with explicit caller
    /// storage. Both error mappers and nested terminal controls are admitted
    /// before the request is consumed or the before callback is invoked.
    pub(crate) fn call_raw_with_storage(
        &self,
        memory: &RpcClientMiddlewareMemory<DomainError, Backend, MiddlewareError, R>,
        request: Q,
        call: RpcCallId,
        metadata: BTreeMap<Arc<str>, Arc<str>>,
    ) -> Effect<A, RpcClientMiddlewareError<DomainError, Backend, MiddlewareError>, R> {
        let retained = (|| {
            Ok::<_, crate::memory::MemoryError>((
                memory.try_clone()?,
                self.client.try_clone()?,
                self.before.try_clone()?,
            ))
        })();
        let (memory, client_owner, before) = match retained {
            Ok(retained) => retained,
            Err(error) => return Effect::construction_refused(&memory.construction, error),
        };
        let RpcClientMiddlewareMemory {
            construction,
            cleanup,
            client,
            execution,
            channel_environment,
        } = memory;
        let bound = cleanup.retained_entries();
        let on_capacity = construction.on_capacity;
        let pending =
            crate::internal::destruction::MetadataLock::new(Some((request, call, metadata)));
        crate::effect_future! {exit_with_context;storage:&construction,
            body:move |environment:Arc<R>,native:crate::NativeContext| {
                let admitted = (|| {
                    let first_context = native.admitted()?.try_capture()?;
                    let second_context = native.admitted()?.try_capture()?;
                    let before_mapper = crate::effect_future! {exit_mapper_admit;cleanup:&cleanup,}?;
                    let client_mapper = crate::effect_future! {exit_mapper_admit;cleanup:&cleanup,}?;
                    let pool = native.admitted()?.frames().ok_or(crate::memory::MemoryError::MissingRuntimeStorage)?;
                    let before_terminal = crate::internal::runtime::PreparedNestedReservation::<Q,MiddlewareError>::reserve(pool)?;
                    let client_terminal = crate::internal::runtime::PreparedNestedReservation::<A,RpcClientError<DomainError,Backend>>::reserve(pool)?;
                    Ok::<_,crate::memory::MemoryError>((first_context,second_context,before_mapper,client_mapper,before_terminal,client_terminal,client_owner.try_clone()?,client.try_clone()?,execution.try_clone()?,cleanup.try_clone()?,before.try_clone()?))
                })();
                let input = if admitted.is_ok() {pending.lock().take()} else {None};
                let channel_environment = Arc::clone(&channel_environment);
                async move {
                    let (first_context,second_context,before_mapper,client_mapper,before_terminal,client_terminal,client_owner,client,execution,cleanup,before) = match admitted {
                        Ok(admitted)=>admitted,
                        Err(error)=>return crate::Exit::Fail(on_capacity(error)),
                    };
                    let origin = match native.admitted() { Ok(context) => context, Err(error) => return crate::Exit::Fail(on_capacity(error)) };
                    let Some((request,call,metadata)) = input else {
                        return crate::Exit::Fail(RpcClientMiddlewareError::Client(RpcClientError::InputConsumed));
                    };
                    let program = before.call(request);
                    let Some(source_bound) = program.cleanup_bound() else {
                        return crate::Exit::Fail(on_capacity(crate::memory::MemoryError::UnsupportedRunContract));
                    };
                    if let Err(error) = crate::PreparedExitMapper::validate_bound(&cleanup,source_bound) {
                        return crate::Exit::Fail(on_capacity(error));
                    }
                    let outcome = crate::internal::runtime::evaluate_context_reserved(origin,before_terminal,
                        |finish|program.execute(Arc::clone(&environment),first_context,finish)).await;
                    let request = match crate::effect_future! {exit_mapper_map;mapper:before_mapper,outcome:outcome,on_error:RpcClientMiddlewareError::Before,}.into_failure() {
                        Ok(request)=>request,Err(failure)=>return failure,
                    };
                    let program = client_owner.call(&client,&execution,channel_environment,request,call,metadata);
                    let Some(source_bound) = program.cleanup_bound() else {
                        return crate::Exit::Fail(on_capacity(crate::memory::MemoryError::UnsupportedRunContract));
                    };
                    if let Err(error) = crate::PreparedExitMapper::validate_bound(&cleanup,source_bound) {
                        return crate::Exit::Fail(on_capacity(error));
                    }
                    let outcome = crate::internal::runtime::evaluate_context_reserved(origin,client_terminal,
                        |finish|program.execute(environment,second_context,finish)).await;
                    crate::effect_future! {exit_mapper_map;mapper:client_mapper,outcome:outcome,on_error:RpcClientMiddlewareError::Client,}
                }
            },
        }.with_cleanup_bound(Some(bound))
    }

    /// Retain the existing response callback without cloning admission ownership.
    pub(crate) fn after_handler(
        &self,
    ) -> Result<ClientCallback<A, B, MiddlewareError, R>, crate::memory::MemoryError> {
        self.after.try_clone()
    }
}

#[derive(Debug)]
/// A server middleware failure before or after typed handler execution.
///
/// # Type parameters
/// - `DomainError`: Expected domain-error type.
/// - `MiddlewareError`: Error produced by the middleware layer.
pub enum RpcServerMiddlewareError<DomainError, MiddlewareError> {
    /// The requested state lies before the retained range. Retains the `MiddlewareError` detail.
    Before(MiddlewareError),
    /// The application’s expected domain operation failed. Retains the `DomainError` detail.
    Domain(DomainError),
    /// The requested state lies after the current range. Retains the `MiddlewareError` detail.
    After(MiddlewareError),
}

/// A composable wrapper around typed RPC server dispatch.
pub struct RpcServerMiddleware;

impl RpcServerMiddleware {
    /// The caller supplies the codec for the combined error sum. The wrapped
    /// operation keeps the original request constructor and idempotency key.
    ///
    /// # Type parameters
    /// - `Q`: Request type. Additional bound: `Send + 'static`.
    /// - `A`: Application value type. Additional bound: `Send + 'static`.
    /// - `DomainError`: Expected domain-error type. Additional bound: `Send + 'static`.
    /// - `MiddlewareError`: Error produced by the middleware layer. Additional bound: `Send + 'static`.
    /// - `R`: Environment type. Additional bound: `Send + Sync + 'static`.
    ///
    /// # Parameters
    /// - `handler` (`RpcHandler<Q, A, DomainError, R>`): The handler invoked for the matching request or event.
    /// - `error_codec` (`PureCodec<RpcServerMiddlewareError<DomainError, MiddlewareError>, JsonValue>`): The error codec supplied to this operation.
    /// - `before` (`impl Fn(Q) -> Effect<Q, MiddlewareError, R> + Send + Sync + 'static`): The before supplied to this operation.
    /// - `after` (`impl Fn(A) -> Effect<A, MiddlewareError, R> + Send + Sync + 'static`): Cursor or instant after which results are selected.
    ///
    /// # Returns
    /// Type: `RpcHandler<Q, A, RpcServerMiddlewareError<DomainError, MiddlewareError>, R>`.
    pub fn wrap<Q, A, DomainError, MiddlewareError, R>(
        handler: RpcHandler<Q, A, DomainError, R>,
        error_codec: PureCodec<RpcServerMiddlewareError<DomainError, MiddlewareError>, JsonValue>,
        before: impl Fn(Q) -> Effect<Q, MiddlewareError, R> + Send + Sync + 'static,
        after: impl Fn(A) -> Effect<A, MiddlewareError, R> + Send + Sync + 'static,
    ) -> RpcHandler<Q, A, RpcServerMiddlewareError<DomainError, MiddlewareError>, R>
    where
        Q: Send + 'static,
        A: Send + 'static,
        DomainError: Send + 'static,
        MiddlewareError: Send + 'static,
        R: Send + Sync + 'static,
    {
        let operation = handler.operation().with_error_codec(error_codec);
        let handler = Arc::new(handler);
        let before = Arc::new(before);
        let after = Arc::new(after);
        RpcHandler::new(operation, move |request| {
            let handler = Arc::clone(&handler);
            let after = Arc::clone(&after);
            let program = crate::effect! {
                bind;
                program: crate::effect_map_error! { program: before(request), map: RpcServerMiddlewareError::Before, },
                body: move |request| crate::effect_map_error! {
                    program: handler.call(request), map: RpcServerMiddlewareError::Domain,
                },
            };
            crate::effect! {
                bind;
                program: program,
                body: move |response| crate::effect_map_error! {
                    program: after(response), map: RpcServerMiddlewareError::After,
                },
            }
        })
    }
}

#[derive(Debug)]
/// A middleware failure while establishing or consuming a streaming call.
///
/// # Type parameters
/// - `DomainError`: Expected domain-error type.
/// - `MiddlewareError`: Error produced by the middleware layer.
pub enum RpcStreamMiddlewareError<DomainError, MiddlewareError> {
    /// The requested state lies before the retained range. Retains the `MiddlewareError` detail.
    Before(MiddlewareError),
    /// The application’s expected domain operation failed. Retains the `DomainError` detail.
    Domain(DomainError),
    /// Producing or consuming a stream chunk failed. Retains the `MiddlewareError` detail.
    Chunk(MiddlewareError),
    /// The stream terminated before the expected result was available. Retains the `MiddlewareError` detail.
    Terminal(MiddlewareError),
}

/// A composable wrapper around typed RPC streaming dispatch.
pub struct RpcStreamMiddleware;

impl RpcStreamMiddleware {
    /// Each stream pull remains typed and lazy. Middleware runs once before
    /// handler creation and separately for every emitted chunk or terminal.
    ///
    /// # Type parameters
    /// - `Q`: Request type. Additional bound: `Send + 'static`.
    /// - `C`: Stream chunk or item type. Additional bound: `Send + 'static`.
    /// - `T`: Value or item type. Additional bound: `Send + 'static`.
    /// - `DomainError`: Expected domain-error type. Additional bound: `Send + 'static`.
    /// - `MiddlewareError`: Error produced by the middleware layer. Additional bound: `Send + 'static`.
    /// - `R`: Environment type. Additional bound: `Send + Sync + 'static`.
    ///
    /// # Parameters
    /// - `handler` (`RpcStreamHandler<Q, C, T, DomainError, R>`): The handler invoked for the matching request or event.
    /// - `error_codec` (`PureCodec<RpcStreamMiddlewareError<DomainError, MiddlewareError>, JsonValue>`): The error codec supplied to this operation.
    /// - `before` (`impl Fn(Q) -> Effect<Q, MiddlewareError, R> + Send + Sync + 'static`): The before supplied to this operation.
    /// - `chunk` (`impl Fn(C) -> Effect<C, MiddlewareError, R> + Send + Sync + 'static`): The chunk supplied to this operation.
    /// - `terminal` (`impl Fn(T) -> Effect<T, MiddlewareError, R> + Send + Sync + 'static`): The terminal supplied to this operation.
    ///
    /// # Returns
    /// Type: `RpcStreamHandler<Q, C, T, RpcStreamMiddlewareError<DomainError, MiddlewareError>, R>`.
    pub fn wrap<Q, C, T, DomainError, MiddlewareError, R>(
        handler: RpcStreamHandler<Q, C, T, DomainError, R>,
        error_codec: PureCodec<RpcStreamMiddlewareError<DomainError, MiddlewareError>, JsonValue>,
        before: impl Fn(Q) -> Effect<Q, MiddlewareError, R> + Send + Sync + 'static,
        chunk: impl Fn(C) -> Effect<C, MiddlewareError, R> + Send + Sync + 'static,
        terminal: impl Fn(T) -> Effect<T, MiddlewareError, R> + Send + Sync + 'static,
    ) -> RpcStreamHandler<Q, C, T, RpcStreamMiddlewareError<DomainError, MiddlewareError>, R>
    where
        Q: Send + 'static,
        C: Send + 'static,
        T: Send + 'static,
        DomainError: Send + 'static,
        MiddlewareError: Send + 'static,
        R: Send + Sync + 'static,
    {
        let operation = handler.operation().with_error_codec(error_codec);
        let handler = Arc::new(handler);
        let before = Arc::new(before);
        let chunk = Arc::new(chunk);
        let terminal = Arc::new(terminal);
        RpcStreamHandler::new(operation, move |request, context| {
            let handler = Arc::clone(&handler);
            let chunk = Arc::clone(&chunk);
            let terminal = Arc::clone(&terminal);
            let opened = crate::effect! {
                bind;
                program: crate::effect_map_error! { program: before(request), map: RpcStreamMiddlewareError::Before, },
                body: move |request| crate::effect_map_error! {
                    program: handler.call(request, context.clone()), map: RpcStreamMiddlewareError::Domain,
                },
            };
            crate::effect_map! {
                program: opened,
                map: move |producer| {
                    let chunk = Arc::clone(&chunk);
                    let terminal = Arc::clone(&terminal);
                    RpcStreamProducer::new(move || {
                        let chunk = Arc::clone(&chunk);
                        let terminal = Arc::clone(&terminal);
                        crate::effect! {
                            bind;
                            program: crate::effect_map_error! {
                                program: producer.pull(), map: RpcStreamMiddlewareError::Domain,
                            },
                            body: move |produced| match produced {
                                RpcProduced::Chunk(value) => crate::effect_map_error! {
                                    program: crate::effect_map! { program: chunk(value), map: RpcProduced::Chunk, },
                                    map: RpcStreamMiddlewareError::Chunk,
                                },
                                RpcProduced::Terminal(value) => crate::effect_map_error! {
                                    program: crate::effect_map! { program: terminal(value), map: RpcProduced::Terminal, },
                                    map: RpcStreamMiddlewareError::Terminal,
                                },
                            },
                        }
                    })
                },
            }
        })
    }
}
